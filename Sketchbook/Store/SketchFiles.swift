import CryptoKit
import Foundation

/// Reads and writes the `.sketch` files of one folder (the iCloud container's
/// Documents, or the app's own Documents). Holds no state and blocks, so scans
/// and migrations run off the main actor.
struct SketchFiles: Equatable, Sendable {
    static let containerID = "iCloud.com.tertiaryinfotech.sketchbookapp"
    static let fileExtension = "sketch"

    let directory: URL
    let isCloud: Bool

    /// Tells a changed file from one already loaded without decoding it.
    struct Stamp: Equatable, Sendable {
        let modified: Date
        let size: Int
    }

    struct Scan {
        /// Every sketch file present, by file name. `doc` is nil when the file
        /// is unchanged since `known` (or could not be read).
        var files: [String: (doc: SketchDocument?, stamp: Stamp)] = [:]
        /// In iCloud, but not on this device yet.
        var pending: Set<String> = []
        /// Sketches changed on two devices at once, whose other version is now a copy.
        var conflictTitles: [String] = []
    }

    struct Migration: Equatable {
        var moved = 0
        var failed = 0
    }

    // MARK: - Location

    static var local: SketchFiles {
        #if targetEnvironment(macCatalyst)
        // The Mac app is not sandboxed: `documentsDirectory` is the user's own
        // Documents folder, which is no place for the app's files.
        let folder = URL.applicationSupportDirectory.appendingPathComponent("LahLah Sketch/Sketches", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return SketchFiles(directory: folder, isCloud: false)
        #else
        return SketchFiles(directory: URL.documentsDirectory, isCloud: false)
        #endif
    }

    /// The iCloud folder, or the local one when iCloud is unavailable. The
    /// first call can take seconds: keep it off the main thread.
    static func resolve() -> SketchFiles {
        let fm = FileManager.default
        guard fm.ubiquityIdentityToken != nil,
              let container = fm.url(forUbiquityContainerIdentifier: containerID) else { return local }
        let docs = container.appendingPathComponent("Documents", isDirectory: true)
        try? fm.createDirectory(at: docs, withIntermediateDirectories: true)
        return SketchFiles(directory: docs, isCloud: true)
    }

    func url(_ name: String) -> URL { directory.appendingPathComponent(name) }

    // MARK: - Single files

    func stamp(_ name: String) -> Stamp? {
        // A fresh URL: URL caches its resource values.
        let url = URL(fileURLWithPath: url(name).path)
        guard let v = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
              let modified = v.contentModificationDate else { return nil }
        return Stamp(modified: modified, size: v.fileSize ?? 0)
    }

    /// False while only a placeholder is here (reading it would wait for the network).
    func isOnDevice(_ name: String) -> Bool {
        guard isCloud else { return true }
        return Self.downloadStatus(url(name)) != .notDownloaded
    }

    private static func downloadStatus(_ url: URL) -> URLUbiquitousItemDownloadingStatus? {
        try? URL(fileURLWithPath: url.path)
            .resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey]).ubiquitousItemDownloadingStatus
    }

    func read(_ name: String) throws -> SketchDocument {
        try coordinate(reading: url(name)) { try Self.decode($0) }
    }

    private static func decode(_ url: URL) throws -> SketchDocument {
        try JSONDecoder().decode(SketchDocument.self, from: Data(contentsOf: url))
    }

    func write(_ doc: SketchDocument) throws {
        let data = try JSONEncoder().encode(doc)
        guard isCloud else { return try data.write(to: url(doc.fileName), options: .atomic) }
        try coordinate(writing: url(doc.fileName), options: .forReplacing) {
            try data.write(to: $0, options: .atomic)
        }
    }

    func remove(_ name: String) throws {
        guard isCloud else { return try FileManager.default.removeItem(at: url(name)) }
        try coordinate(writing: url(name), options: .forDeleting) {
            try FileManager.default.removeItem(at: $0)
        }
    }

    // iCloud's daemon reads and replaces the same files, so access is coordinated.

    private func coordinate<T>(reading url: URL, _ body: (URL) throws -> T) throws -> T {
        guard isCloud else { return try body(url) }
        var failure: NSError?
        var result: Result<T, Error>?
        NSFileCoordinator().coordinate(readingItemAt: url, options: .withoutChanges, error: &failure) { u in
            result = Result { try body(u) }
        }
        if let result { return try result.get() }
        throw failure ?? CocoaError(.fileReadUnknown)
    }

    private func coordinate(writing url: URL, options: NSFileCoordinator.WritingOptions,
                            _ body: (URL) throws -> Void) throws {
        var failure: NSError?
        var result: Result<Void, Error>?
        NSFileCoordinator().coordinate(writingItemAt: url, options: options, error: &failure) { u in
            result = Result { try body(u) }
        }
        if let result { return try result.get() }
        throw failure ?? CocoaError(.fileWriteUnknown)
    }

    // MARK: - Folder scan

    /// `.<name>.icloud` is how older systems list a file that is not downloaded.
    static func sketchName(_ entry: String) -> String? {
        var name = entry
        if name.hasPrefix("."), name.hasSuffix(".icloud") {
            name = String(name.dropFirst().dropLast(".icloud".count))
        }
        return (name as NSString).pathExtension == fileExtension && !name.hasPrefix(".") ? name : nil
    }

    /// Reads new and changed sketches, and asks iCloud for those not here yet.
    /// - Parameters:
    ///   - known: stamps of the sketches already in memory.
    ///   - cloudNames: names the iCloud query reported; may be ahead of the folder.
    func scan(known: [String: Stamp], cloudNames: Set<String> = []) -> Scan {
        let fm = FileManager.default
        var scan = Scan()
        let listed = ((try? fm.contentsOfDirectory(atPath: directory.path)) ?? []).compactMap(Self.sketchName)
        for name in Set(listed).union(cloudNames) {
            let file = url(name)
            if isCloud {
                let status = Self.downloadStatus(file)
                let absent = status == .notDownloaded || !fm.fileExists(atPath: file.path)
                if absent || status == .downloaded {
                    let requested = (try? fm.startDownloadingUbiquitousItem(at: file)) != nil
                    if absent {
                        // A name only the query still knows was just deleted.
                        if requested || listed.contains(name) { scan.pending.insert(name) }
                        continue
                    }
                }
                resolveConflicts(name, into: &scan)
            }
            guard let stamp = stamp(name) else { continue }
            scan.files[name] = (known[name] == stamp ? nil : try? read(name), stamp)
        }
        return scan
    }

    /// iCloud keeps one version when two devices save at once and sets the
    /// others aside. Each becomes its own sketch, so no drawing is lost.
    private func resolveConflicts(_ name: String, into scan: inout Scan) {
        let file = url(name)
        guard let others = NSFileVersion.unresolvedConflictVersionsOfItem(at: file), !others.isEmpty,
              let current = try? read(name) else { return }
        for version in others {
            guard let data = try? coordinate(reading: version.url, { try Data(contentsOf: $0) }),
                  let doc = try? JSONDecoder().decode(SketchDocument.self, from: data) else { continue }
            do {
                if let copy = Self.conflictCopy(of: doc, data: data, current: current) {
                    if stamp(copy.fileName) == nil { try write(copy) }
                    let copyStamp = stamp(copy.fileName)
                    if let copyStamp { scan.files[copy.fileName] = (copy, copyStamp) }
                    scan.conflictTitles.append(doc.title)
                }
                version.isResolved = true
                try? version.remove()
            } catch { continue }   // still unresolved: the next scan retries
        }
    }

    /// nil when both versions hold the same artwork. The ID comes from the
    /// bytes, so two devices resolving the same conflict make the same copy.
    static func conflictCopy(of doc: SketchDocument, data: Data, current: SketchDocument) -> SketchDocument? {
        guard !doc.hasSameArtwork(as: current) else { return nil }
        let b = Array(SHA256.hash(data: data))
        var copy = doc
        copy.id = UUID(uuid: (b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7],
                              b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]))
        copy.title += " (other version)"
        return copy
    }

    // MARK: - Moving local sketches to iCloud

    /// Moves sketches made while iCloud was off. A file only leaves `source`
    /// once it is in this folder, and nothing already here is overwritten.
    func adopt(from source: URL,
               move: (URL, URL) throws -> Void = {
                   try FileManager.default.setUbiquitous(true, itemAt: $0, destinationURL: $1)
               }) -> Migration {
        let fm = FileManager.default
        var report = Migration()
        let names = ((try? fm.contentsOfDirectory(atPath: source.path)) ?? [])
            .filter { ($0 as NSString).pathExtension == Self.fileExtension }
        for name in names {
            let from = source.appendingPathComponent(name)
            do {
                if stamp(name) == nil, !fm.fileExists(atPath: url(".\(name).icloud").path) {
                    try move(from, url(name))
                } else if isOnDevice(name), let mine = try? Self.decode(from), let theirs = try? read(name),
                          mine.hasSameArtwork(as: theirs) {
                    try fm.removeItem(at: from)
                } else {
                    // The same sketch, changed in both places: keep both.
                    var copy = try Self.decode(from)
                    copy.id = UUID()
                    copy.title += " (other version)"
                    try write(copy)
                    try fm.removeItem(at: from)
                }
                report.moved += 1
            } catch {
                report.failed += 1
            }
        }
        return report
    }
}
