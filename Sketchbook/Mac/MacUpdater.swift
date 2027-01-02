import CryptoKit
import SwiftUI
import UIKit

/// Keeps the Mac app up to date. It reads `latest-mac.json` of the newest
/// GitHub release, downloads the new app, checks that it is ours and swaps it
/// in when the app quits or the user presses Restart. (The iPad and iPhone
/// update through the App Store.)
@MainActor
final class MacUpdater: ObservableObject {
    static let shared = MacUpdater()
    static let releases = URL(string: "https://github.com/alfredang/LahLahSketch/releases/latest")!

    enum State: Equatable {
        case idle, checking, upToDate
        case downloading(String)
        case ready(String)
        /// There is a new version, but it can't be installed from here.
        case manual(String, reason: String)
        case failed(String)
    }

    struct Manifest: Decodable, Equatable {
        var version: String
        var build: Int
        var file: String
        var sha256: String
        var size: Int
        var minimumMacOS: String?
    }

    @Published private(set) var state: State = .idle
    @Published var automatic = UserDefaults.standard.object(forKey: "updateAutomatically") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(automatic, forKey: "updateAutomatically")
            if automatic { check() }
        }
    }
    private var timer: Timer?
    private var work: Task<Void, Never>?
    /// The checked new app, waiting to be swapped in.
    private var staged: URL?

    private static var base: URL {
        #if DEBUG
        if let test = ProcessInfo.processInfo.environment["UPDATE_BASE"], let url = URL(string: test) { return url }
        #endif
        return releases.appendingPathComponent("download")
    }

    func start() {
        #if targetEnvironment(macCatalyst)
        guard timer == nil else { return }
        try? FileManager.default.removeItem(at: Self.folder)
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
            MainActor.assumeIsolated { if self?.automatic == true { self?.check() } }
        }
        timer = Timer.scheduledTimer(withTimeInterval: 4 * 3600, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { if self?.automatic == true { self?.check() } }
        }
        NotificationCenter.default.addObserver(forName: UIApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.install(reopen: false) }
        }
        #endif
    }

    /// `asked`: the user pressed Check for Updates, so download even when updates are not automatic.
    func check(asked: Bool = false) {
        guard work == nil, staged == nil else { return }
        state = .checking
        work = Task {
            defer { work = nil }
            do {
                let manifest = try await Self.latest()
                guard manifest.build > Int(Platform.build) ?? 0 else { state = .upToDate; return }
                if let needs = manifest.minimumMacOS, !Self.runs(on: needs) {
                    state = .manual(manifest.version, reason: "It needs macOS \(needs) or later.")
                    return
                }
                if let reason = Self.cannotReplace() { state = .manual(manifest.version, reason: reason); return }
                state = .downloading(manifest.version)
                staged = try await Self.fetch(manifest)
                state = .ready(manifest.version)
            } catch {
                state = .failed((error as? UpdateError)?.text ?? "Could not check for updates. Check the internet connection.")
            }
        }
    }

    func restart() {
        guard staged != nil else { return }
        reopen = true
        MacWindow.quit()
    }
    private var reopen = false

    private struct UpdateError: Error { let text: String }

    nonisolated private static var folder: URL { Platform.supportFolder("Updates") }

    private static func latest() async throws -> Manifest {
        var request = URLRequest(url: base.appendingPathComponent("latest-mac.json"), cachePolicy: .reloadIgnoringLocalCacheData)
        request.timeoutInterval = 20
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw UpdateError(text: "Could not reach the download page.") }
        let manifest = try JSONDecoder().decode(Manifest.self, from: data)
        guard !manifest.file.contains("/"), manifest.file.hasSuffix(".zip") else { throw UpdateError(text: "The update could not be read.") }
        return manifest
    }

    private static func runs(on needed: String) -> Bool {
        let n = needed.split(separator: ".").compactMap { Int($0) }
        guard let major = n.first else { return true }
        // On Catalyst this is the macOS version.
        return ProcessInfo.processInfo.isOperatingSystemAtLeast(
            OperatingSystemVersion(majorVersion: major, minorVersion: n.count > 1 ? n[1] : 0, patchVersion: 0))
    }

    /// Why this copy of the app can't be replaced, or nil.
    private static func cannotReplace() -> String? {
        let app = Bundle.main.bundleURL
        if app.path.contains("/AppTranslocation/") || app.path.hasPrefix("/Volumes/") {
            return "Move LahLah Sketch to the Applications folder, open it from there, and it will update itself."
        }
        let parent = app.deletingLastPathComponent().path
        guard FileManager.default.isWritableFile(atPath: parent), FileManager.default.isWritableFile(atPath: app.path) else {
            return "This Mac account can't change the Applications folder. Download the new version instead."
        }
        return nil
    }

    /// Download, unpack and check. Returns the new app.
    private static func fetch(_ m: Manifest) async throws -> URL {
        let fm = FileManager.default
        try? fm.removeItem(at: folder)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let (temp, response) = try await URLSession.shared.download(from: base.appendingPathComponent(m.file))
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw UpdateError(text: "The update could not be downloaded.") }
        let zip = folder.appendingPathComponent("update.zip")
        try fm.moveItem(at: temp, to: zip)
        return try await Task.detached(priority: .utility) {
            let data = try Data(contentsOf: zip, options: .mappedIfSafe)
            let sum = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            guard data.count == m.size, sum == m.sha256.lowercased() else { throw UpdateError(text: "The update did not arrive whole. It will be tried again.") }
            let out = folder.appendingPathComponent("new", isDirectory: true)
            guard run("/usr/bin/ditto", ["-x", "-k", zip.path, out.path]) == 0,
                  let app = try fm.contentsOfDirectory(at: out, includingPropertiesForKeys: nil).first(where: { $0.pathExtension == "app" })
            else { throw UpdateError(text: "The update could not be unpacked.") }
            // Signed by this team, as this app, and unchanged since.
            let rule = "=anchor apple generic and identifier \"com.tertiaryinfotech.sketchbookapp\" and certificate leaf[subject.OU] = \"GU9WTSTX9M\""
            guard run("/usr/bin/codesign", ["--verify", "--deep", "--strict", "-R", rule, app.path]) == 0 else {
                throw UpdateError(text: "The update is not signed by Tertiary Infotech, so it was not installed.")
            }
            let build = (NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist"))?["CFBundleVersion"] as? String).flatMap(Int.init)
            guard build == m.build else { throw UpdateError(text: "The update could not be read.") }
            try? fm.removeItem(at: zip)
            return app
        }.value
    }

    /// Runs as the app quits: a small script waits for it to end, swaps the
    /// apps and puts the old one back if that fails.
    private func install(reopen: Bool) {
        guard let staged else { return }
        self.staged = nil
        let script = """
        for i in $(seq 1 100); do kill -0 "$1" 2>/dev/null || break; sleep 0.2; done
        kill -0 "$1" 2>/dev/null && exit 1
        old="$4/previous.app"
        rm -rf "$old"
        mv "$3" "$old" || exit 1
        if /usr/bin/ditto "$2" "$3"; then rm -rf "$4"; else rm -rf "$3"; mv "$old" "$3"; fi
        [ "$5" = 1 ] && /usr/bin/open "$3"
        """
        _ = Self.run("/bin/sh", ["-c", script, "update", "\(getpid())", staged.path, Bundle.main.bundlePath,
                                 Self.folder.path, self.reopen || reopen ? "1" : "0"], wait: false)
    }

    @discardableResult
    nonisolated private static func run(_ tool: String, _ arguments: [String], wait: Bool = true) -> Int32 {
        #if targetEnvironment(macCatalyst)
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        // A session of its own, so it outlives the app.
        if !wait { posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID)) }
        var argv: [UnsafeMutablePointer<CChar>?] = ([tool] + arguments).map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) } }
        var env: [UnsafeMutablePointer<CChar>?] = [strdup("PATH=/usr/bin:/bin:/usr/sbin:/sbin"), nil]
        defer { env.forEach { free($0) } }
        var pid: pid_t = 0
        guard posix_spawn(&pid, tool, nil, &attributes, &argv, &env) == 0 else { return -1 }
        guard wait else { return 0 }
        var status: Int32 = 0
        while waitpid(pid, &status, 0) == -1 { if errno != EINTR { return -1 } }
        return status & 0x7f == 0 ? (status >> 8) & 0xff : -1
        #else
        return -1
        #endif
    }
}

/// Version, update state and the switch, for Settings and About on the Mac.
struct MacUpdateRows: View {
    @ObservedObject var updater = MacUpdater.shared
    @Environment(\.openURL) private var openURL

    var body: some View {
        LabeledContent("Version", value: "\(Platform.version) (\(Platform.build))")
        Toggle("Update Automatically", isOn: $updater.automatic)
        HStack {
            Text(text).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
            switch updater.state {
            case .checking, .downloading: ProgressView()
            case .ready: Button("Restart and Update") { updater.restart() }
            case .manual: Button("Download") { openURL(MacUpdater.releases) }
            default: Button("Check for Updates") { updater.check(asked: true) }
            }
        }
    }

    private var text: String {
        switch updater.state {
        case .idle: return updater.automatic ? "New versions install themselves." : "Updates are off."
        case .checking: return "Checking for updates…"
        case .upToDate: return "This is the latest version."
        case .downloading(let v): return "Downloading version \(v)…"
        case .ready(let v): return "Version \(v) is ready. It installs when you quit, or restart now."
        case .manual(let v, let reason): return "Version \(v) is available. \(reason)"
        case .failed(let why): return why
        }
    }
}

/// A new version is ready (shown in the Gallery, never over a drawing).
struct MacUpdateBanner: View {
    @ObservedObject var updater = MacUpdater.shared
    @State private var hidden = false

    var body: some View {
        if case .ready(let version) = updater.state, !hidden {
            HStack(spacing: 12) {
                Image(systemName: "arrow.down.circle.fill").foregroundStyle(Theme.emberInk)
                Text("LahLah Sketch \(version) is ready.").foregroundStyle(Theme.ink)
                Button("Restart and Update") { updater.restart() }.buttonStyle(.borderedProminent)
                Button("Later") { hidden = true }
            }
            .padding(12)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            .padding()
            .accessibilityElement(children: .contain)
        }
    }
}
