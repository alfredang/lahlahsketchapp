import Combine
import UIKit

/// Persists `SketchDocument`s to the user's **iCloud Documents** container so
/// sketches sync across their iPad / iPhone. Falls back to the app's local
/// Documents directory when iCloud is unavailable (e.g. signed-out simulator);
/// those sketches move to iCloud once it is available. File access is in
/// `SketchFiles`.
@MainActor
final class DocumentStore: ObservableObject {
    @Published private(set) var documents: [SketchDocument] = []
    @Published private(set) var usingICloud: Bool = false

    @Published var recoveryNotice: String?
    @Published private(set) var saveWarning: String?
    private var warnedSketchID: UUID?

    private func warn(_ message: String, for id: UUID) {
        warnedSketchID = id
        saveWarning = message
    }
    private let recovery = SketchRecovery()
    private var checkedRecovery = false

    func checkpoint(_ doc: SketchDocument) {
        let id = doc.id
        recovery.schedule(doc) { [weak self] in
            Task { @MainActor in
                self?.warn("Automatic recovery could not save a local copy. Check the available storage.", for: id)
            }
        }
    }

    /// Sketches in iCloud that are still on their way to this device.
    @Published private(set) var downloading = 0

    /// nil until the container has been looked up (or the iCloud account changed).
    private var files: SketchFiles?
    private var stamps: [String: SketchFiles.Stamp] = [:]
    /// Goes up with every local write, so a scan that started earlier can't
    /// put an older version back.
    private var writes = 0
    private var scanTask: Task<Void, Never>?
    private var rescan = false
    private var query: NSMetadataQuery?
    private var queryGathered = false
    private var adoptedLocal = false
    private var observers: [NSObjectProtocol] = []

    init() {
        observe(.NSUbiquityIdentityDidChange) { store in
            store.stopQuery()
            store.files = nil
            store.adoptedLocal = false
            store.stamps = [:]
            store.refresh()
        }
        refresh()
    }

    /// For tests: a fixed folder.
    init(files: SketchFiles) {
        self.files = files
        usingICloud = files.isCloud
    }

    deinit { observers.forEach(NotificationCenter.default.removeObserver) }

    private func observe(_ name: Notification.Name, object: Any? = nil,
                         _ action: @escaping @MainActor (DocumentStore) -> Void) {
        observers.append(NotificationCenter.default.addObserver(forName: name, object: object, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { if let self { action(self) } }
        })
    }

    // MARK: - Location

    /// A save can come before the first lookup has finished.
    private func currentFiles() -> SketchFiles {
        if let files { return files }
        let found = SketchFiles.resolve()
        use(found)
        return found
    }

    private func use(_ found: SketchFiles) {
        files = found
        usingICloud = found.isCloud
        if found.isCloud { startQuery() }
    }

    // MARK: - iCloud changes

    /// Reports sketches added, changed or deleted on the user's other devices.
    private func startQuery() {
        guard query == nil else { return }
        let q = NSMetadataQuery()
        q.searchScopes = [NSMetadataQueryUbiquitousDocumentsScope]
        q.predicate = NSPredicate(format: "%K LIKE %@", NSMetadataItemFSNameKey, "*.\(SketchFiles.fileExtension)")
        q.notificationBatchingInterval = 1
        observe(.NSMetadataQueryDidFinishGathering, object: q) { $0.queryGathered = true; $0.refresh() }
        observe(.NSMetadataQueryDidUpdate, object: q) { $0.refresh() }
        query = q
        q.start()
    }

    private func stopQuery() {
        query?.stop()
        query = nil
        queryGathered = false
    }

    private func cloudNames() -> Set<String> {
        guard let query else { return [] }
        query.disableUpdates()
        defer { query.enableUpdates() }
        return Set((0..<query.resultCount).compactMap {
            (query.result(at: $0) as? NSMetadataItem)?.value(forAttribute: NSMetadataItemFSNameKey) as? String
        })
    }

    // MARK: - Loading

    /// Load what changed. Calls during a scan are folded into one more scan.
    func refresh() {
        guard scanTask == nil else { rescan = true; return }
        scanTask = Task { [weak self] in
            repeat {
                self?.rescan = false
                await self?.scanOnce()
            } while self?.rescan == true
            self?.scanTask = nil
        }
    }

    func reload() async {
        refresh()
        await scanTask?.value
    }

    private func scanOnce() async {
        if files == nil {
            let found = await Task.detached(priority: .userInitiated) { SketchFiles.resolve() }.value
            if files == nil { use(found) }
        }
        guard let files else { return }
        if files.isCloud, !adoptedLocal {
            adoptedLocal = true
            // Sketches from before iCloud was on (every version up to 1.16).
            let moved = await Task.detached(priority: .userInitiated) {
                files.adopt(from: SketchFiles.local.directory)
            }.value
            if moved.failed > 0 {
                recoveryNotice = "\(moved.failed) sketch\(moved.failed == 1 ? "" : "es") could not be moved to iCloud. They are safe on this device, and LahLah Sketch will try again."
            }
        }
        let started = writes
        let known = stamps, names = cloudNames()
        let scan = await Task.detached(priority: .userInitiated) { files.scan(known: known, cloudNames: names) }.value
        guard started == writes, files == self.files else { rescan = true; return }
        apply(scan, in: files)
    }

    private func apply(_ scan: SketchFiles.Scan, in files: SketchFiles) {
        let current = Dictionary(documents.map { ($0.fileName, $0) }, uniquingKeysWith: { a, _ in a })
        var loaded: [SketchDocument] = []
        stamps = [:]
        for (name, file) in scan.files {
            if let doc = file.doc ?? current[name] {
                loaded.append(doc)
                if doc.fileName == name { stamps[name] = file.stamp }
            }
        }
        // A newer version is on its way: keep showing the one we have.
        loaded += scan.pending.compactMap { current[$0] }
        downloading = scan.pending.count

        restoreRecovery(into: &loaded, files: files, pending: scan.pending)
        if let title = scan.conflictTitles.first { noteOtherVersion(title) }
        loaded.sort { $0.modifiedAt > $1.modifiedAt }
        if scan.files.values.contains(where: { $0.doc != nil }) || loaded.map(\.id) != documents.map(\.id) {
            documents = loaded
        }
        seedIfNeeded(files: files, pending: scan.pending)
    }

    private func noteOtherVersion(_ title: String) {
        recoveryNotice = "“\(title)” was changed on two devices. Both versions are in your Gallery."
    }

    private func restoreRecovery(into loaded: inout [SketchDocument], files: SketchFiles, pending: Set<String>) {
        guard !checkedRecovery else { return }
        let report = recovery.restore(into: files.directory, originals: loaded, waitingFor: pending,
                                      skippingThisSession: true)
        checkedRecovery = !report.waiting
        loaded.append(contentsOf: report.copies)
        var notices: [String] = []
        if !report.copies.isEmpty {
            notices.append("Restored \(report.copies.count) sketch\(report.copies.count == 1 ? "" : "es") after an interruption. Look for “(Recovered)” in the Gallery. Your originals are unchanged.")
        }
        if report.failures > 0 {
            notices.append("Some recovery files could not be processed. They are kept for another attempt at launch.")
        }
        if !notices.isEmpty { recoveryNotice = notices.joined(separator: " ") }
    }

    private func seedIfNeeded(files: SketchFiles, pending: Set<String>) {
        // Screenshot-only sample seeding (gated by SKETCH_SEED env; no-op in production).
        if documents.isEmpty && pending.isEmpty && SampleArt.seedRequested {
            for s in SampleArt.makeSamples() { save(s) }
        }
        // One-time starter artwork: the layered "Moonlit Night" sketch
        // (skipped under UI tests, which expect a predictable gallery).
        let seedKey = "seededMoonlitNight.v1"
        let env = ProcessInfo.processInfo.environment
        guard !UserDefaults.standard.bool(forKey: seedKey), env["UITEST_DISABLE_ORIENTATION_LOCK"] == nil,
              env["XCTestConfigurationFilePath"] == nil else { return }
        if files.isCloud {
            // Wait to hear what is in iCloud: another device may have added it already.
            guard queryGathered else { return }
            guard documents.isEmpty && pending.isEmpty else {
                UserDefaults.standard.set(true, forKey: seedKey)
                return
            }
        }
        UserDefaults.standard.set(true, forKey: seedKey)
        save(NightScene.makeDocument())
    }

    // MARK: - CRUD

    @discardableResult
    func save(_ document: SketchDocument) -> SketchDocument {
        saveChecked(document) ?? document
    }

    /// Only publish a new modification date after the sketch is on disk.
    /// - Parameter baseVersion: that version itself: a newer date on the same drawing is no edit.
    /// - Parameter base: `modifiedAt` of the version the edits started from. If
    ///   another device has saved a newer one since, this version becomes a
    ///   sketch of its own (new ID), so neither overwrites the other.
    func saveChecked(_ document: SketchDocument, base: Date? = nil,
                     baseVersion: SketchDocument? = nil) -> SketchDocument? {
        let files = currentFiles()
        var doc = document
        if let base, let other = latest(document, in: files), other.modifiedAt != base,
           baseVersion.map({ other.hasSameDrawing(as: $0) }) != true {
            doc.id = UUID()
            doc.title += " (\(UIDevice.current.model) version)"
        }
        doc.modifiedAt = Date()
        do {
            try files.write(doc)
        } catch {
            do {
                try recovery.checkpointNow(document)
                warn("Sketch save failed. A recovery copy is stored on this device. Check storage and try saving again.", for: document.id)
            } catch {
                warn("Sketch save and local recovery both failed. Keep the sketch open and free up storage before retrying.", for: document.id)
            }
            return nil
        }
        writes += 1
        stamps[doc.fileName] = files.stamp(doc.fileName)
        if warnedSketchID == document.id {
            warnedSketchID = nil
            saveWarning = nil
        }
        do { try recovery.discard(document.id) }
        catch { recoveryNotice = "The sketch was saved, but its local recovery file could not be cleared." }
        if doc.id != document.id { noteOtherVersion(document.title) }
        if let idx = documents.firstIndex(where: { $0.id == doc.id }) {
            documents[idx] = doc
        } else {
            documents.insert(doc, at: 0)
        }
        documents.sort { $0.modifiedAt > $1.modifiedAt }
        return doc
    }

    /// Store a sketch received over the link as it is, with its own date.
    func put(_ document: SketchDocument) {
        let files = currentFiles()
        guard (try? files.write(document)) != nil else {
            warn("The shared sketch could not be saved yet. Check the available storage.", for: document.id)
            return
        }
        writes += 1
        stamps[document.fileName] = files.stamp(document.fileName)
        if let i = documents.firstIndex(where: { $0.id == document.id }) { documents[i] = document }
        else { documents.insert(document, at: 0) }
        documents.sort { $0.modifiedAt > $1.modifiedAt }
    }

    /// This device's version of a sketch that another one is about to replace.
    func keepCopy(of document: SketchDocument) {
        var copy = document
        copy.id = UUID()
        copy.title += " (\(UIDevice.current.model) version)"
        put(copy)
        noteOtherVersion(document.title)
    }

    /// The stored version of a sketch, including one that iCloud delivered
    /// since the last scan.
    private func latest(_ document: SketchDocument, in files: SketchFiles) -> SketchDocument? {
        let name = document.fileName
        let idx = documents.firstIndex { $0.id == document.id }
        if files.isCloud, let stamp = files.stamp(name), stamp != stamps[name], files.isOnDevice(name),
           let fresh = try? files.read(name) {
            writes += 1
            stamps[name] = stamp
            if let idx { documents[idx] = fresh } else { documents.append(fresh) }
            return fresh
        }
        return idx.map { documents[$0] }
    }

    /// The editor closed with nothing to save.
    func discardCheckpoint(_ id: UUID) { try? recovery.discard(id) }

    /// Star / unstar a sketch without bumping its modified date.
    func toggleFavorite(_ document: SketchDocument) {
        guard let idx = documents.firstIndex(where: { $0.id == document.id }) else { return }
        documents[idx].isFavorite.toggle()
        let doc = documents[idx]
        let files = currentFiles()
        guard (try? files.write(doc)) != nil else { return }
        writes += 1
        stamps[doc.fileName] = files.stamp(doc.fileName)
    }

    func delete(_ document: SketchDocument) {
        do {
            try recovery.discard(document.id)
            try currentFiles().remove(document.fileName)
        } catch {
            recoveryNotice = "The sketch could not be deleted. Please try again."
            return
        }
        writes += 1
        stamps[document.fileName] = nil
        documents.removeAll { $0.id == document.id }
    }

    /// Duplicate an existing sketch into a brand-new document.
    @discardableResult
    func duplicate(_ document: SketchDocument) -> SketchDocument {
        var copy = document
        copy.id = UUID()
        copy.title = document.title + " copy"
        copy.createdAt = Date()
        copy.modifiedAt = Date()
        return save(copy)
    }
}
