import CoreImage.CIFilterBuiltins
import SwiftUI

/// Connect this device with another one: the Mac shows a QR code, the iPad
/// or iPhone scans it.
struct LinkSheet: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Group {
                if Platform.isMac { LinkHostView() } else { CastConnectView() }
            }
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        .presentationDetents([.large])
    }
}

/// The Mac's side: the QR code, then who is connected.
struct LinkHostView: View {
    @ObservedObject var link = LinkSession.shared
    @Environment(\.openURL) private var openURL

    var body: some View {
        Form {
            switch link.status {
            case .linked, .lost: LinkStatusSection()
            case .off, .waiting: codeSection
            }
            Section {
                Button("Show an Older App Instead") { openURL(URL(string: LinkInvite.page)!) }
            } footer: {
                Text("LahLah Sketch 1.17 and earlier can only show its page on this screen, over the internet.")
            }
        }
        .navigationTitle("Connect an iPad")
        .navigationBarTitleDisplayMode(.inline)
        .task { if !link.isOn { await link.host() } }
        .onDisappear { if link.status == .waiting { link.stop() } }
    }

    private var codeSection: some View {
        Section {
            VStack(spacing: 14) {
                if let invite = link.invite, let image = Self.qr(invite.url) {
                    Image(uiImage: image).interpolation(.none).resizable().scaledToFit()
                        .frame(width: 250, height: 250)
                        .padding(14)
                        .background(.white, in: RoundedRectangle(cornerRadius: 12))
                        .accessibilityLabel("QR code to connect an iPad")
                        .accessibilityIdentifier("linkQR")
                } else {
                    ProgressView().frame(width: 278, height: 278)
                }
                Text("On the iPad or iPhone, open LahLah Sketch, tap **Connect to a Computer** and scan this code.")
                    .multilineTextAlignment(.center)
                Text("The two devices then share one sketch, and you can draw on both. They talk directly over Bluetooth, or Wi-Fi when both are on the same network.")
                    .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
                if let note = link.bluetoothNote {
                    Label(note, systemImage: "exclamationmark.triangle").font(.caption)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
        }
    }

    static func qr(_ text: String) -> UIImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let image = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)),
              let cg = CIContext().createCGImage(image, from: image.extent) else { return nil }
        return UIImage(cgImage: cg)
    }
}

/// Who is connected and how, with a button to stop.
struct LinkStatusSection: View {
    @ObservedObject var link = LinkSession.shared

    var body: some View {
        Section {
            Label {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.headline)
                    Text(detail).font(.subheadline).foregroundStyle(.secondary)
                }
            } icon: {
                Image(systemName: link.isLinked ? "checkmark.circle.fill" : "arrow.triangle.2.circlepath")
                    .foregroundStyle(link.isLinked ? .green : .orange)
            }
            .accessibilityIdentifier("linkStatus")
            if let note = link.bluetoothNote, !link.isLinked {
                Label(note, systemImage: "exclamationmark.triangle").font(.caption)
            }
            Button(role: .destructive) { link.stop() } label: {
                Label(link.isLinked ? "Disconnect" : "Stop", systemImage: "stop.circle")
            }
            .accessibilityIdentifier("linkStop")
        }
    }

    private var title: String {
        switch link.status {
        case .linked(let name, _): return "Connected to \(name)"
        case .lost(let name): return "Connection to \(name) lost"
        default: return "Connecting to \(link.invite?.name ?? "the computer")…"
        }
    }

    private var detail: String {
        switch link.status {
        case .linked(_, let over): return "Over \(over). Draw on either device; both show the same sketch."
        case .lost: return "Trying again. Your sketch is safe on both devices."
        default: return "Keep the QR code open on the computer."
        }
    }
}

/// The dot and name over the canvas while a link is on.
struct LinkChip: View {
    @ObservedObject var link = LinkSession.shared
    var onTap: () -> Void

    var body: some View {
        if link.isOn {
            Button(action: onTap) {
                HStack(spacing: 6) {
                    Circle().fill(link.isLinked ? .green : .orange).frame(width: 8, height: 8)
                    Text(label).font(.caption.weight(.semibold)).lineLimit(1)
                }
                .padding(.horizontal, 10).padding(.vertical, 6)
                .background(.ultraThinMaterial, in: Capsule())
            }
            .buttonStyle(.plain)
            .padding(8)
            .accessibilityIdentifier("linkChip")
        }
    }

    private var label: String {
        switch link.status {
        case .linked(let name, let over): return "\(name) · \(over)"
        case .lost: return "Reconnecting…"
        default: return "Connecting…"
        }
    }
}

/// What the other person is drawing right now, over the canvas until the
/// finished stroke arrives.
struct LinkLiveOverlay: View {
    @ObservedObject var link = LinkSession.shared
    let page: UUID?
    let paper: Color
    let canvas: CGSize
    let size: CGSize

    var body: some View {
        if !link.remoteLive.isEmpty {
            Canvas { context, _ in
                let k = size.width / max(canvas.width, 1)
                context.scaleBy(x: k, y: k)
                for (_, stroke) in link.remoteLive.sorted(by: { $0.key < $1.key }) where stroke.page == page {
                    draw(stroke, in: context)
                }
            }
            .frame(width: size.width, height: size.height)
            .accessibilityHidden(true)
        }
    }

    private func draw(_ stroke: LinkStroke, in context: GraphicsContext) {
        guard let first = stroke.points.first else { return }
        // One shape, so a translucent stroke doesn't build up where it overlaps.
        var shape = Path()
        let w = stroke.width
        func dot(_ p: CGPoint, _ f: CGFloat) {
            shape.addEllipse(in: CGRect(x: p.x - w * f / 2, y: p.y - w * f / 2, width: w * f, height: w * f))
        }
        dot(first.0, first.1)
        for (a, b) in zip(stroke.points, stroke.points.dropFirst()) {
            var line = Path()
            line.move(to: a.0)
            line.addLine(to: b.0)
            shape.addPath(line.strokedPath(StrokeStyle(lineWidth: w * (a.1 + b.1) / 2, lineCap: .round)))
        }
        context.fill(shape, with: .color(stroke.erases ? paper : Color(uiColor: stroke.color)))
    }
}
