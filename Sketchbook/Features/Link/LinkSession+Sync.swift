import Combine
import PencilKit
import SwiftUI
import UIKit

extension LinkSession {
    // MARK: - Editor

    /// The sketch that is open; called by the editor.
    func attach(_ vm: EditorViewModel, store: DocumentStore) {
        editor = vm
        self.store = store
        watch = vm.$document.dropFirst().sink { [weak self] _ in
            // The new value is in place on the next turn.
            DispatchQueue.main.async { self?.scheduleSync(after: 0.04) }
        }
        guard isLinked else { return }
        guard agreed?.id == vm.sketchID else { share(); return }
        if awaiting == vm.sketchID {
            awaiting = nil
            follow(vm)
            scheduleSync(after: 0)
        } else {
            send(["t": "want"])   // closed for a while: get the other side's state first
        }
    }

    func detach(_ vm: EditorViewModel) {
        guard editor === vm else { return }
        watch = nil
        editor = nil
        remoteLive = [:]
        if let doc = opening { opening = nil; present = doc }
    }

    /// After `hello`: the guest shares first, if it has something open.
    func beginSync() {
        if role == .guest {
            if editor != nil { share() } else { send(["t": "want"]) }
        }
    }

    func endSync(keepAgreed: Bool = false) {
        syncWork?.cancel()
        syncAt = nil
        echoWork?.cancel()
        remoteLive = [:]
        inbox = []
        liveNumber = nil
        peerWants = false
        agreedPixels = [:]
        sendFull = []
        sending = false
        applying = false
        epoch += 1
        editor?.endFollowing(agreed: agreed)
        if !keepAgreed {
            agreed = nil
            awaiting = nil
            sharedByMe = false
        }
    }

    /// When both sides keep their sketches in iCloud, only the side that shared
    /// the sketch saves it: two savers would make conflict copies.
    private func follow(_ vm: EditorViewModel) {
        vm.followsLink = !sharedByMe && peerNative && peerInCloud && store?.usingICloud == true
    }

    // MARK: - Sharing a whole sketch

    func share() {
        guard let vm = editor, isLinked else { return }
        vm.commitPendingShape()
        vm.commitSelection()
        let doc = vm.linkDocument
        sharedByMe = true
        peerWants = false
        inbox = []
        agreedPixels = [:]
        awaiting = nil
        vm.followsLink = false
        agreedMeta = Self.metaData(doc)
        if peerNative {
            agreed = doc
            let id = doc.id.uuidString
            let cloud = store?.usingICloud == true
            sending = true
            let epoch = epoch
            Task.detached(priority: .userInitiated) {
                let body = (try? JSONEncoder().encode(doc))?.deflated
                await MainActor.run {
                    guard self.epoch == epoch else { return }
                    self.sending = false
                    guard let body, self.agreed?.id == doc.id else { return }
                    self.send(["t": "file", "doc": id, "cloud": cloud], body: body)
                    self.scheduleSync(after: 0)
                }
            }
        } else {
            // The other side gets the structure, then every layer that has something on it.
            var empty = doc
            for p in empty.pages.indices {
                for l in empty.pages[p].layers.indices { empty.pages[p].layers[l].clearContent() }
            }
            agreed = empty
            sendFull = Set(doc.pages.flatMap { $0.layers.map(\.id) })
            send(Self.meta(doc))
            scheduleSync(after: 0)
        }
    }

    // MARK: - Sending changes

    /// Nothing is read from the sketch while the user is mid-stroke: the canvas
    /// commits a stroke a moment after the lift.
    private var busyDrawing: Bool {
        liveNumber != nil || Date().timeIntervalSince(lastLift) < 0.3
            || editor?.selection != nil || editor?.smudgeHidesActive == true || editor?.pendingShape != nil
    }

    func scheduleSync(after delay: TimeInterval) {
        guard isLinked else { return }
        let due = Date().addingTimeInterval(delay)
        if let at = syncAt, at <= due { return }   // sooner already
        syncWork?.cancel()
        syncAt = due
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.syncAt = nil
                if self.busyDrawing { self.scheduleSync(after: 0.15); return }
                self.applyInbox()
                self.sync()
            }
        }
        syncWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// Send the next difference between the open sketch and what the peer has.
    private func sync() {
        guard isLinked, !sending, !applying, inbox.isEmpty, let link, link.pending < 16_384,
              let vm = editor, awaiting == nil, opening == nil, let old = agreed else { return }
        guard old.id == vm.sketchID else { share(); return }   // saved as a sketch of its own
        let doc = vm.linkDocument
        let meta = Self.metaData(doc)
        if meta != agreedMeta {
            agreedMeta = meta
            agreed = Self.merged(old, from: old, to: doc)
            send(Self.meta(doc))
        }
        guard var known = agreed else { return }
        if doc.pages.indices.contains(doc.currentPageIndex),
           let at = known.pages.firstIndex(where: { $0.id == doc.pages[doc.currentPageIndex].id }), at != known.currentPageIndex {
            known.currentPageIndex = at
            agreed = known
            send(["t": "page", "doc": doc.id.uuidString, "id": doc.pages[doc.currentPageIndex].id.uuidString])
        }
        // The page on screen first.
        let order = [doc.currentPageIndex] + doc.pages.indices.filter { $0 != doc.currentPageIndex }
        for p in order where doc.pages.indices.contains(p) {
            for layer in doc.pages[p].layers {
                guard let kp = known.pages.firstIndex(where: { $0.id == doc.pages[p].id }),
                      let kl = known.pages[kp].layers.firstIndex(where: { $0.id == layer.id }) else { continue }
                let theirs = known.pages[kp].layers[kl]
                guard sendFull.contains(layer.id) || !layer.hasSameContent(as: theirs) else { continue }
                let at: [String: Any] = ["doc": doc.id.uuidString, "page": doc.pages[p].id.uuidString, "layer": layer.id.uuidString]
                if peerNative {
                    agreed?.pages[kp].layers[kl].takeContent(of: layer)
                    if let added = layer.strokesAdded(to: theirs) {
                        send(at.merging(["t": "ink"]) { $1 }, body: PKDrawing(strokes: added).dataRepresentation())
                    } else if let body = (try? JSONEncoder().encode(layer))?.deflated {
                        send(at.merging(["t": "layer"]) { $1 }, body: body)
                    }
                    scheduleSync(after: 0.01)
                } else {
                    sendPixels(layer, theirs: theirs, page: kp, index: kl, at: at, size: doc.canvasSize)
                }
                return   // one at a time; the next goes when this one has left
            }
        }
    }

    private func sendPixels(_ layer: Layer, theirs: Layer, page: Int, index: Int, at: [String: Any], size: CGSize) {
        sending = true
        let cached = agreedPixels[layer.id]
        let all = sendFull.contains(layer.id)
        let epoch = epoch
        Task.detached(priority: .userInitiated) {
            let old = cached ?? .render(theirs, size: size)
            let new = LinkPixels.render(layer, size: size)
            let content = new.content
            var header = at
            header["t"] = "px"
            var rect = content.isEmpty ? LinkPixels.Rect() : new.changed(from: old)
            let same = !all && (content.isEmpty ? old.content.isEmpty : rect.isEmpty)
            if all || old.content.isEmpty || content.isEmpty { header["full"] = true; rect = content }
            (header["x"], header["y"], header["w"], header["h"]) = (rect.x, rect.y, rect.w, rect.h)
            let body = rect.isEmpty || same ? Data() : new.png(rect) ?? Data()
            let message = header
            await MainActor.run {
                guard self.epoch == epoch else { return }
                self.sending = false
                guard self.agreed?.pages.indices.contains(page) == true,
                      self.agreed!.pages[page].layers.indices.contains(index),
                      self.agreed!.pages[page].layers[index].id == layer.id else { self.scheduleSync(after: 0); return }
                // Something arrived for this layer meanwhile: compare again with it in place.
                guard self.agreed!.pages[page].layers[index].hasSameContent(as: theirs) else { self.scheduleSync(after: 0); return }
                self.agreed!.pages[page].layers[index].takeContent(of: layer)
                self.sendFull.remove(layer.id)
                self.remember(new, for: layer.id)
                if !same { self.send(message, body: body) }
                self.scheduleSync(after: 0.01)
            }
        }
    }

    /// Bitmaps are big (12 MB for a 2048 × 1536 layer): keep two.
    private func remember(_ pixels: LinkPixels, for id: UUID) {
        if agreedPixels[id] == nil, agreedPixels.count >= 2, let other = agreedPixels.keys.first(where: { $0 != id }) {
            agreedPixels[other] = nil
        }
        agreedPixels[id] = pixels
    }

    // MARK: - Receiving

    func handle(_ m: LinkMessage) {
        switch m.type {
        case "want":
            if editor != nil { share() } else {
                if role == .host, !peerWants { peerWants = true; send(["t": "want"]) }
                peerWants = true
            }
        case "live": receiveLive(m)
        case "file", "meta", "px", "ink", "layer", "page":
            let whole = m.type == "file" || (m.type == "meta" && m.id("doc") != agreed?.id)
            if whole { inbox = [] }   // nothing before it matters any more
            // Closed here: `attach` asks for the sketch again.
            else if editor == nil, awaiting == nil { return }
            inbox.append(m)
            scheduleSync(after: 0)
        default: break   // from a newer version
        }
    }

    func applyInbox() {
        while !applying, !busyDrawing, let m = inbox.first {
            // A change for a sketch that is still opening waits for the editor.
            if m.type != "file", awaiting != nil, editor?.sketchID != awaiting { return }
            inbox.removeFirst()
            apply(m)
        }
    }

    private func apply(_ m: LinkMessage) {
        switch m.type {
        case "file":
            applying = true
            peerInCloud = m.header["cloud"] as? Bool ?? false
            let epoch = epoch
            Task.detached(priority: .userInitiated) {
                let doc = m.body.inflated.flatMap { try? JSONDecoder().decode(SketchDocument.self, from: $0) }
                await MainActor.run {
                    guard self.epoch == epoch else { return }
                    self.applying = false
                    if let doc { self.openShared(doc, complete: true) }
                    self.scheduleSync(after: 0)
                }
            }
        case "meta":
            guard let id = m.id("doc"), let fresh = Self.document(from: m.header) else { return }
            if let old = agreed, old.id == id, let vm = editor, vm.sketchID == id {
                let next = Self.merged(old, from: old, to: fresh)
                agreed = next
                agreedMeta = Self.metaData(next)
                vm.changeFromLink { $0 = Self.merged($0, from: old, to: fresh) }
                if role == .host { echoMeta() }
            } else {
                openShared(fresh, complete: false)
            }
        case "page":
            guard let i = agreed?.pages.firstIndex(where: { $0.id == m.id("id") }) else { return }
            agreed?.currentPageIndex = i
            editor?.goToPageFromLink(id: m.id("id"))
        case "ink":
            guard let drawing = try? PKDrawing(data: m.body), let (p, l) = place(m) else { return }
            let before = agreed!.pages[p].layers[l]
            var after = before
            after.drawing = PKDrawing(strokes: before.drawing.strokes + drawing.strokes)
            agreed!.pages[p].layers[l] = after
            changeLayer(m) { layer in
                if layer.drawingData == before.drawingData { layer.drawingData = after.drawingData }
                else { layer.drawing = PKDrawing(strokes: layer.drawing.strokes + drawing.strokes) }
            }
        case "layer":
            guard let data = m.body.inflated, let layer = try? JSONDecoder().decode(Layer.self, from: data),
                  layer.id == m.id("layer"), let (p, l) = place(m) else { return }
            let before = agreed!.pages[p].layers[l]
            agreed!.pages[p].layers[l].takeContent(of: layer)
            changeLayer(m) { mine in
                if mine.hasSameContent(as: before) { mine.takeContent(of: layer); return }
                // Strokes this side drew (or, in an undo state, had not drawn yet) stay so.
                if let edit = layer.strokeEdit(from: before), mine.hasSameBase(as: before) {
                    mine.drawing = PKDrawing(strokes: edit.applied(to: mine.drawing.strokes))
                    return
                }
                let extra = mine.strokesAdded(to: before) ?? []
                mine.takeContent(of: layer)
                if !extra.isEmpty { mine.drawing = PKDrawing(strokes: mine.drawing.strokes + extra) }
            }
        case "px": applyPixels(m)
        default: break
        }
    }

    private func place(_ m: LinkMessage) -> (Int, Int)? {
        guard agreed?.id == m.id("doc"), let p = agreed?.pages.firstIndex(where: { $0.id == m.id("page") }),
              let l = agreed?.pages[p].layers.firstIndex(where: { $0.id == m.id("layer") }) else { return nil }
        return (p, l)
    }

    private func changeLayer(_ m: LinkMessage, _ edit: (inout Layer) -> Void) {
        guard let page = m.id("page"), let layer = m.id("layer") else { return }
        editor?.changeFromLink(layer: layer) { doc in
            guard let p = doc.pages.firstIndex(where: { $0.id == page }),
                  let l = doc.pages[p].layers.firstIndex(where: { $0.id == layer }) else { return }
            edit(&doc.pages[p].layers[l])
        }
        clearLive(layer: layer)
    }

    private func applyPixels(_ m: LinkMessage) {
        guard let (p, l) = place(m), let doc = agreed, let vm = editor, let layerID = m.id("layer"),
              let mine = vm.linkDocument.pages.first(where: { $0.id == m.id("page") })?.layers.first(where: { $0.id == layerID }),
              let x = m.int("x"), let y = m.int("y"), let w = m.int("w"), let h = m.int("h") else { return }
        let size = doc.canvasSize
        let (cw, ch) = (Int(size.width.rounded()), Int(size.height.rounded()))
        guard x >= 0, y >= 0, w >= 0, h >= 0, x + w <= cw, y + h <= ch else { return }
        let full = m.header["full"] as? Bool ?? false
        let theirs = doc.pages[p].layers[l]
        let cached = agreedPixels[layerID]
        applying = true
        let epoch = epoch
        Task.detached(priority: .userInitiated) {
            var agreed = cached ?? .render(theirs, size: size)
            let untouched = mine.hasSameContent(as: theirs)
            var now = untouched ? agreed : .render(mine, size: size)
            var rect = LinkPixels.Rect(x: x, y: y, w: w, h: h)
            var patch = LinkPixels(w > 0 && h > 0 ? UIImage(data: m.body)?.cgImage : nil, width: max(w, 1), height: max(h, 1))
            if full {
                // Everything outside the patch is now empty: merge a whole-layer patch.
                var all = LinkPixels(width: cw, height: ch)
                for row in 0..<h {
                    let from = row * w * 4, to = ((y + row) * cw + x) * 4
                    all.bytes.replaceSubrange(to..<to + w * 4, with: patch.bytes[from..<from + w * 4])
                }
                patch = all
                rect = .init(x: 0, y: 0, w: cw, h: ch)
            }
            now.merge(patch, at: rect, agreed: &agreed)
            let content = now.content
            let png = content.isEmpty ? nil : now.png(.init(x: 0, y: 0, w: cw, h: ch))
            let agreedPNG = untouched ? png : agreed.content.isEmpty ? nil : agreed.png(.init(x: 0, y: 0, w: cw, h: ch))
            let state = agreed
            await MainActor.run {
                guard self.epoch == epoch else { return }
                self.applying = false
                guard let (p, l) = self.place(m) else { self.scheduleSync(after: 0); return }
                // Drawn on since (it can only be this user): do it again on top of that.
                let latest = vm.linkDocument.pages.first { $0.id == m.id("page") }?.layers.first { $0.id == layerID }
                guard let latest, latest.hasSameContent(as: mine) else {
                    if latest != nil { self.inbox.insert(m, at: 0) }
                    self.scheduleSync(after: 0.05)
                    return
                }
                self.agreed?.pages[p].layers[l].setRaster(agreedPNG)
                self.remember(state, for: layerID)
                self.changeLayer(m) { $0.setRaster(png) }
                self.scheduleSync(after: 0)
            }
        }
    }

    /// Open the sketch the other side shared, or bring the open one up to date
    /// with it. `complete`: with its contents (`file`); otherwise they follow as `px`.
    private func openShared(_ shared: SketchDocument, complete: Bool) {
        let before = agreed?.id == shared.id ? agreed : nil
        let vm = editor?.sketchID == shared.id ? editor : nil
        let mine = vm?.linkDocument ?? store?.documents.first { $0.id == shared.id }
        var doc = shared
        var keepMine = false
        if let mine {
            if complete {
                if let before {   // back after a drop: both may have gone on
                    (doc, keepMine) = Self.combined(mine, since: before, with: shared)
                } else {
                    keepMine = mine.modifiedAt > shared.modifiedAt && !mine.hasSameDrawing(as: shared)
                }
            } else {
                // Keep what is here until the pixels arrive and replace it.
                keepMine = before == nil && mine.modifiedAt > shared.modifiedAt.addingTimeInterval(30)
                doc = Self.merged(mine, from: before ?? mine, to: shared)
            }
        }
        if keepMine, let mine { store?.keepCopy(of: mine) }
        sharedByMe = false
        agreed = complete ? shared : Self.merged(before ?? doc, from: before ?? doc, to: shared)
        agreedMeta = Self.metaData(agreed!)
        agreedPixels = [:]
        sendFull = []
        remoteLive = [:]
        if let vm {
            vm.replaceFromLink(doc)
            follow(vm)
            return
        }
        // Both in iCloud: the side that shared it saves it (`follow`).
        if !(peerNative && peerInCloud && store?.usingICloud == true) { store?.put(doc) }
        awaiting = doc.id
        if editor == nil { present = doc } else { opening = doc }
    }

    /// Two sides that changed the same thing at the same moment would swap it:
    /// the host's version, sent once more when things are quiet, decides.
    private func echoMeta() {
        echoWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.isLinked, let vm = self.editor, self.agreed?.id == vm.sketchID else { return }
                self.agreedMeta = Data()
                self.scheduleSync(after: 0)
            }
        }
        echoWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: work)
    }

    // MARK: - Structure

    static func meta(_ doc: SketchDocument) -> [String: Any] {
        ["t": "meta", "doc": doc.id.uuidString, "title": doc.title, "w": doc.canvasWidth, "h": doc.canvasHeight,
         "dpi": doc.dpi, "bg": doc.backgroundHex, "mod": (doc.modifiedAt.timeIntervalSince1970 * 1000).rounded(), "template": doc.template.rawValue,
         "page": doc.pages[min(doc.currentPageIndex, doc.pages.count - 1)].id.uuidString,
         "pages": doc.pages.map { page in
             ["id": page.id.uuidString,
              "active": page.layers.indices.contains(page.activeLayerIndex) ? page.layers[page.activeLayerIndex].id.uuidString : "",
              "layers": page.layers.map { l -> [String: Any] in
                  ["id": l.id.uuidString, "name": l.name, "v": l.isVisible, "o": l.opacity, "b": l.blend.rawValue,
                   "clip": l.isClipped == true, "alpha": l.isAlphaLocked == true, "lock": l.isLocked, "ref": l.isReference,
                   "g": l.groupID?.uuidString as Any? ?? NSNull()]
              },
              "groups": page.layerGroups.map { g -> [String: Any] in
                  ["id": g.id.uuidString, "name": g.name, "v": g.isVisible, "o": g.opacity, "open": !g.isCollapsed,
                   "p": g.parentID?.uuidString as Any? ?? NSNull()]
              }] as [String: Any]
         }]
    }

    /// For comparing: without the page on screen and the active layers, which each side picks for itself.
    static func metaData(_ doc: SketchDocument) -> Data {
        var m = meta(doc)
        m["page"] = nil
        m["mod"] = nil
        m["pages"] = (m["pages"] as? [[String: Any]])?.map { page in
            var page = page
            page["active"] = nil
            return page
        }
        return (try? JSONSerialization.data(withJSONObject: m, options: .sortedKeys)) ?? Data()
    }

    /// A sketch with this structure and nothing drawn on it.
    static func document(from m: [String: Any]) -> SketchDocument? {
        func uuid(_ v: Any?) -> UUID? { (v as? String).flatMap(UUID.init(uuidString:)) }
        func number(_ v: Any?) -> Double? { (v as? NSNumber)?.doubleValue }
        guard let id = uuid(m["doc"]), let w = number(m["w"]), let h = number(m["h"]),
              w >= 1, h >= 1, max(w, h) <= CanvasLimits.maxSide, w * h <= 64_000_000,
              let pages = m["pages"] as? [[String: Any]], !pages.isEmpty, pages.count <= 2000 else { return nil }
        var doc = SketchDocument(id: id, title: String((m["title"] as? String ?? "Untitled").prefix(200)),
                                 template: (m["template"] as? String).flatMap(TemplateKind.init(rawValue:)) ?? .blank,
                                 size: CGSize(width: w, height: h), backgroundHex: m["bg"] as? String ?? "#FFFFFF",
                                 dpi: min(1200, max(1, number(m["dpi"]) ?? 300)),
                                 modifiedAt: number(m["mod"]).map { Date(timeIntervalSince1970: $0 / 1000) } ?? Date())
        doc.pages = pages.map { p in
            var page = Page()
            page.id = uuid(p["id"]) ?? UUID()
            page.layers = (p["layers"] as? [[String: Any]] ?? []).prefix(999).map { l in
                var layer = Layer(id: uuid(l["id"]) ?? UUID(), name: String((l["name"] as? String ?? "Layer").prefix(200)),
                                  isVisible: l["v"] as? Bool ?? true, isLocked: l["lock"] as? Bool ?? false,
                                  opacity: min(1, max(0, number(l["o"]) ?? 1)), isReference: l["ref"] as? Bool ?? false)
                let blend = (l["b"] as? String).flatMap(LayerBlendMode.init(rawValue:)) ?? .normal
                layer.blendMode = blend == .normal ? nil : blend
                layer.isClipped = l["clip"] as? Bool == true ? true : nil
                layer.isAlphaLocked = l["alpha"] as? Bool == true ? true : nil
                layer.groupID = uuid(l["g"])
                return layer
            }
            if page.layers.isEmpty { page.layers = [Layer(name: "Layer 1")] }
            page.activeLayerIndex = page.layers.firstIndex { $0.id == uuid(p["active"]) } ?? page.layers.count - 1
            page.layerGroups = (p["groups"] as? [[String: Any]] ?? []).compactMap { g in
                guard let id = uuid(g["id"]) else { return nil }
                return LayerGroup(id: id, name: g["name"] as? String ?? "Group", parentID: uuid(g["p"]),
                                  isVisible: g["v"] as? Bool ?? true, isCollapsed: !(g["open"] as? Bool ?? true),
                                  opacity: number(g["o"]) ?? 1)
            }
            return page
        }
        doc.currentPageIndex = doc.pages.firstIndex { $0.id == uuid(m["page"]) } ?? 0
        return doc
    }

    /// `doc` with the changes that turn the structure of `old` into that of
    /// `new` (title, paper, pages, layers, groups). What is drawn, the page on
    /// screen, the active layers and everything changed only in `doc` stay.
    static func merged(_ doc: SketchDocument, from old: SketchDocument, to new: SketchDocument) -> SketchDocument {
        var out = doc
        func take<T, V: Equatable>(_ key: WritableKeyPath<T, V>, _ mine: inout T, _ o: T, _ n: T) {
            if o[keyPath: key] != n[keyPath: key] { mine[keyPath: key] = n[keyPath: key] }
        }
        take(\.title, &out, old, new)
        take(\.template, &out, old, new)
        take(\.backgroundHex, &out, old, new)
        take(\.dpi, &out, old, new)
        take(\.canvasWidth, &out, old, new)
        take(\.canvasHeight, &out, old, new)
        let current = doc.pages.indices.contains(doc.currentPageIndex) ? doc.pages[doc.currentPageIndex].id : nil
        out.pages = mergedList(doc.pages, old.pages, new.pages, added: { page in
            var page = page
            for i in page.layers.indices { page.layers[i].clearContent() }
            return page
        }, change: { page, o, n in
            let active = page.layers.indices.contains(page.activeLayerIndex) ? page.layers[page.activeLayerIndex].id : nil
            page.layers = mergedList(page.layers, o.layers, n.layers, added: { layer in
                var layer = layer
                layer.clearContent()
                return layer
            }, change: { layer, o, n in
                take(\.name, &layer, o, n)
                take(\.isVisible, &layer, o, n)
                take(\.isLocked, &layer, o, n)
                take(\.isReference, &layer, o, n)
                take(\.opacity, &layer, o, n)
                take(\.groupID, &layer, o, n)
                if o.blend != n.blend { layer.blendMode = n.blendMode }
                if (o.isClipped == true) != (n.isClipped == true) { layer.isClipped = n.isClipped }
                if (o.isAlphaLocked == true) != (n.isAlphaLocked == true) { layer.isAlphaLocked = n.isAlphaLocked }
            })
            page.layerGroups = mergedList(page.layerGroups, o.layerGroups, n.layerGroups, added: { $0 }, change: { group, o, n in
                take(\.name, &group, o, n)
                take(\.parentID, &group, o, n)
                take(\.isVisible, &group, o, n)
                take(\.isCollapsed, &group, o, n)
                take(\.opacity, &group, o, n)
            }, mayBeEmpty: true)
            page.activeLayerIndex = page.layers.firstIndex { $0.id == active }
                ?? max(0, min(page.activeLayerIndex, page.layers.count - 1))
        })
        out.currentPageIndex = out.pages.firstIndex { $0.id == current } ?? max(0, min(doc.currentPageIndex, out.pages.count - 1))
        return out
    }

    private static func mergedList<T: Identifiable>(_ mine: [T], _ old: [T], _ new: [T], added: (T) -> T,
                                                    change: (inout T, T, T) -> Void, mayBeEmpty: Bool = false) -> [T] {
        let olds = Dictionary(old.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let news = Dictionary(new.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var out: [T] = mine.compactMap { item in
            guard let o = olds[item.id] else { return item }
            guard let n = news[item.id] else { return nil }
            var item = item
            change(&item, o, n)
            return item
        }
        let have = Set(mine.map(\.id))
        let extra = new.filter { olds[$0.id] == nil && !have.contains($0.id) }.map(added)
        let reordered = old.map(\.id).filter { news[$0] != nil } != new.map(\.id).filter { olds[$0] != nil }
        if reordered {
            // The other side's order; what only this side has stays behind its neighbour.
            let own = out
            let all = Dictionary((out + extra).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            out = new.compactMap { all[$0.id] }
            for (i, item) in own.enumerated() where news[item.id] == nil {
                let after = i > 0 ? out.firstIndex { $0.id == own[i - 1].id } : nil
                out.insert(item, at: after.map { $0 + 1 } ?? 0)
            }
        } else {
            for item in extra {
                let before = new.prefix { $0.id != item.id }.last { n in out.contains { $0.id == n.id } }
                let at = before.flatMap { b in out.firstIndex { $0.id == b.id } }
                out.insert(item, at: at.map { $0 + 1 } ?? 0)
            }
        }
        return out.isEmpty && !mayBeEmpty ? mine : out
    }

    /// After a drop: `mine` and `theirs` both started from `base`.
    /// `lost`: a layer was changed in ways that can't both stay (theirs is taken).
    static func combined(_ mine: SketchDocument, since base: SketchDocument,
                         with theirs: SketchDocument) -> (doc: SketchDocument, lost: Bool) {
        var out = merged(mine, from: base, to: theirs)
        var lost = false
        func layers(_ doc: SketchDocument) -> [UUID: Layer] {
            Dictionary(doc.pages.flatMap(\.layers).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        }
        let olds = layers(base), news = layers(theirs)
        for p in out.pages.indices {
            for l in out.pages[p].layers.indices {
                let here = out.pages[p].layers[l]
                guard let n = news[here.id] else { continue }
                guard let o = olds[here.id] else { out.pages[p].layers[l].takeContent(of: n); continue }
                if n.hasSameContent(as: o) { continue }
                let extra = here.strokesAdded(to: o)
                if extra == nil, !here.hasSameContent(as: o) { lost = true }
                out.pages[p].layers[l].takeContent(of: n)
                if let extra { out.pages[p].layers[l].drawing = PKDrawing(strokes: n.drawing.strokes + extra) }
            }
        }
        return (out, lost)
    }

    // MARK: - Live strokes

    /// Called by the canvas for every new touch sample and on lift.
    func captureChanged(samples: [StrokeSample], tracking: Bool, cancelled: Bool, tool: PKTool) {
        if tracking { lastLift = Date() }
        guard isLinked, let vm = editor, agreed?.id == vm.sketchID else { return }
        if liveNumber == nil {
            guard tracking, !samples.isEmpty, let style = CastSession.style(of: tool) else { return }
            strokeNumber += 1
            liveNumber = strokeNumber
            (liveSent, liveLast, livePoints, liveFlushed) = (0, nil, [], .distantPast)
            let doc = vm.document
            liveStyle = ["t": "live", "doc": vm.sketchID.uuidString, "page": doc.pages[doc.currentPageIndex].id.uuidString,
                         "layer": doc.layers[vm.activeIndex].id.uuidString, "s": strokeNumber,
                         "c": style.hex, "a": style.alpha, "w": style.width, "e": style.eraser ? 1 : 0]
        }
        let feel = PenFeelStore.current
        for (i, s) in samples.enumerated().dropFirst(liveSent) {
            if let last = liveLast, i < samples.count - 1, hypot(s.location.x - last.x, s.location.y - last.y) < 1.5 { continue }
            liveLast = s.location
            let p = feel.pressure(force: s.force, maximumForce: s.maximumForce, isPencil: s.isPencil)
            livePoints.append(String(format: "%.1f,%.1f,%.2f", s.location.x, s.location.y, 0.3 + 0.7 * min(max(p, 0), 1)))
        }
        liveSent = samples.count
        // 30 updates a second, and none while earlier data is still leaving.
        let due = Date().timeIntervalSince(liveFlushed) > 1.0 / 30 && (link?.pending ?? 0) < 4096
        if due || !tracking {
            var m = liveStyle
            m["p"] = livePoints.joined(separator: ";")
            if !tracking { m["end"] = 1 }
            if cancelled { m["x"] = 1 }
            livePoints = []
            liveFlushed = Date()
            send(m)
        }
        if !tracking {
            liveNumber = nil
            lastLift = Date()
            scheduleSync(after: 0.32)
        }
    }

    private func receiveLive(_ m: LinkMessage) {
        guard agreed?.id == m.id("doc"), let n = m.int("s"), let page = m.id("page"), let layer = m.id("layer") else { return }
        if m.int("x") == 1 { remoteLive[n] = nil; return }
        var s = remoteLive[n] ?? LinkStroke(page: page, layer: layer,
                                            color: UIColor(hex: m.string("c") ?? "#000000")
                                                .withAlphaComponent(min(1, max(0.05, m.double("a") ?? 1))),
                                            width: min(400, max(0.5, m.double("w") ?? 3)), erases: m.int("e") == 1)
        for part in (m.string("p") ?? "").split(separator: ";") where s.points.count < 20_000 {
            let v = part.split(separator: ",").compactMap { Double($0) }
            if v.count >= 2, v[0].isFinite, v[1].isFinite {
                s.points.append((CGPoint(x: v[0], y: v[1]), v.count > 2 ? min(1, max(0.1, v[2])) : 1))
            }
        }
        if m.int("end") == 1 { s.ended = Date() }
        remoteLive[n] = s
    }

    private func clearLive(layer: UUID) {
        for (n, s) in remoteLive where s.layer == layer && s.ended != nil { remoteLive[n] = nil }
    }

    /// Previews whose layer never changed (a stroke that was undone at once).
    func expireLive() {
        for (n, s) in remoteLive where (s.ended?.timeIntervalSinceNow ?? 0) < -12 { remoteLive[n] = nil }
    }
}

extension SketchDocument {
    /// The same structure and the same drawing on every layer.
    func hasSameDrawing(as o: SketchDocument) -> Bool {
        let a = pages.flatMap(\.layers), b = o.pages.flatMap(\.layers)
        return a.count == b.count && zip(a, b).allSatisfy { $0.id == $1.id && $0.hasSameContent(as: $1) }
    }
}

extension Layer {
    /// Everything drawn on the layer; not its name, opacity and the like (`meta` has those).
    func hasSameContent(as o: Layer) -> Bool {
        imageData == o.imageData && effects == o.effects && edits == o.edits && text == o.text && placedShapes == o.placedShapes
            && (drawingData == o.drawingData || drawing.hasSameContent(as: o.drawing))
    }

    mutating func takeContent(of o: Layer) {
        (drawingData, imageData, imageModifiedAt) = (o.drawingData, o.imageData, o.imageModifiedAt)
        (effects, edits, text, placedShapes) = (o.effects, o.edits, o.text, o.placedShapes)
    }

    mutating func clearContent() { takeContent(of: Layer(name: "")) }

    mutating func setRaster(_ png: Data?) {
        clearContent()
        imageData = png
        imageModifiedAt = Date()
    }

    /// Equal apart from the strokes.
    func hasSameBase(as o: Layer) -> Bool {
        imageData == o.imageData && effects == o.effects && edits == o.edits && text == o.text && placedShapes == o.placedShapes
    }

    /// What was done to the strokes of `old`, or nil when more than that changed.
    func strokeEdit(from old: Layer) -> StrokeEdit? {
        guard hasSameBase(as: old) else { return nil }
        let mine = drawing.strokes, theirs = old.drawing.strokes
        func same(_ list: [PKStroke]) -> [StrokeEdit.Key: [PKStroke]] { Dictionary(grouping: list, by: StrokeEdit.Key.init) }
        func rest(_ list: [PKStroke], without other: [StrokeEdit.Key: [PKStroke]]) -> [PKStroke] {
            var other = other
            return list.filter { s in
                let k = StrokeEdit.Key(s)
                guard let i = other[k]?.firstIndex(where: { $0.hasSameContent(as: s) }) else { return true }
                other[k]?.remove(at: i)
                return false
            }
        }
        return StrokeEdit(removed: rest(theirs, without: same(mine)), added: rest(mine, without: same(theirs)))
    }

    /// The strokes that turn `old` into this layer by only adding, or nil.
    func strokesAdded(to old: Layer) -> [PKStroke]? {
        guard let edit = strokeEdit(from: old), edit.removed.isEmpty, !edit.added.isEmpty else { return nil }
        return edit.added
    }
}

struct StrokeEdit {
    /// Cheap to compare first; PencilKit keeps the date and seed when it copies a stroke.
    struct Key: Hashable {
        let date: Date, count: Int, seed: UInt32
        init(_ s: PKStroke) { (date, count, seed) = (s.path.creationDate, s.path.count, s.randomSeed) }
    }
    let removed: [PKStroke]
    let added: [PKStroke]

    /// `strokes` with the same edit; a changed stroke (moved, recoloured) keeps its place.
    func applied(to strokes: [PKStroke]) -> [PKStroke] {
        var out = strokes, added = added
        for gone in removed {
            let k = Key(gone)
            guard let i = out.firstIndex(where: { Key($0) == k && $0.hasSameContent(as: gone) }) else {
                added.removeAll { Key($0) == k }   // not in this state at all
                continue
            }
            if let j = added.firstIndex(where: { Key($0) == k }) { out[i] = added.remove(at: j) } else { out.remove(at: i) }
        }
        return out + added
    }
}
