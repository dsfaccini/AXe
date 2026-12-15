import Darwin
import Foundation

/// One viewer this Mac has been paired with. `id` is the viewer's iroh endpoint ID, the public half
/// of a key that never leaves the viewer; iroh proves it on every connection, so a viewer cannot
/// claim an ID that is not its own.
struct MirrorViewer: Codable, Equatable, Sendable {
    var id: String
    var name: String
    var paired: Date
}

/// The list of paired viewers, kept in a file beside the host key and readable by the user alone.
///
/// The host reads the file again for every incoming connection, so a viewer paired or removed by
/// another `axe remote` command takes effect at once, without restarting the host. Changes are made
/// under a lock file and written by replacing the file, so a reader never sees half a list and two
/// commands changing it at the same moment do not lose each other's change.
struct MirrorViewers: Sendable {
    let url: URL

    static var defaultURL: URL { MirrorIdentity.keyURL.deletingLastPathComponent().appendingPathComponent("viewers.json") }
    static let maximumBytes = 4 * 1024 * 1024
    private static let sizeError = "the list exceeds \(maximumBytes) bytes"

    init(url: URL = MirrorViewers.defaultURL) { self.url = url }

    private struct File: Codable {
        var version = 1
        var viewers: [MirrorViewer]
    }

    fileprivate struct Revision: Equatable {
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int
        let changedSeconds: Int
        let changedNanoseconds: Int

        init(_ info: stat) {
            device = info.st_dev
            inode = info.st_ino
            size = info.st_size
            modifiedSeconds = info.st_mtimespec.tv_sec
            modifiedNanoseconds = info.st_mtimespec.tv_nsec
            changedSeconds = info.st_ctimespec.tv_sec
            changedNanoseconds = info.st_ctimespec.tv_nsec
        }
    }

    fileprivate struct Snapshot {
        let viewers: [MirrorViewer]
        let revision: Revision?
    }

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }()

    /// The paired viewers, oldest first. A missing file is an empty list. Other read failures
    /// leave the list unknown.
    func all() throws -> [MirrorViewer] {
        try read()?.viewers ?? []
    }

    /// Returns nil when the open file still matches the last successful read.
    fileprivate func read(ifChangedSince previous: Revision? = nil) throws -> Snapshot? {
        func readError(_ message: String) -> CLIError {
            CLIError(errorDescription: "The list of paired viewers at \(url.path) cannot be read: \(message)", code: .readFailed)
        }
        let descriptor = open(url.path, O_RDONLY | O_CLOEXEC | O_NONBLOCK)
        guard descriptor >= 0 else {
            let error = errno
            if error == ENOENT { return Snapshot(viewers: [], revision: nil) }
            throw readError(String(cString: strerror(error)))
        }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw readError(String(cString: strerror(errno))) }
        guard info.st_mode & S_IFMT == S_IFREG else { throw readError("expected a regular file") }
        guard info.st_size <= Self.maximumBytes else { throw readError(Self.sizeError) }
        let revision = Revision(info)
        guard revision != previous else { return nil }

        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: false)
        var data = Data()
        data.reserveCapacity(Int(info.st_size))
        do {
            // Bound the read even if the file grows after fstat.
            while data.count <= Self.maximumBytes {
                let remaining = Self.maximumBytes + 1 - data.count
                guard let chunk = try file.read(upToCount: min(remaining, 64 * 1024)), !chunk.isEmpty else { break }
                data.append(chunk)
            }
        } catch {
            throw readError(error.localizedDescription)
        }
        guard data.count <= Self.maximumBytes else { throw readError(Self.sizeError) }
        do {
            let viewers = try Self.decoder.decode(File.self, from: data).viewers
            return Snapshot(viewers: viewers, revision: revision)
        } catch {
            throw readError(error.localizedDescription)
        }
    }

    /// The record authorizing this viewer to connect. A list that cannot be read allows nobody.
    func pairedViewer(_ id: String) -> MirrorViewer? { (try? all())?.first { $0.id == id } }

    func allows(_ id: String) -> Bool { pairedViewer(id) != nil }

    /// Adds a viewer, or renames it and refreshes its date if it is already paired.
    ///
    /// iOS tells an app only that its device is called "iPhone" or "iPad", so two phones give the
    /// same name. A name another viewer already has is given a number, "iPhone 2", so that each
    /// can be told from the others in `axe remote devices` and in the host's events, and removed
    /// by its name.
    @discardableResult
    func add(id: String, name: String, now: Date = Date()) throws -> MirrorViewer {
        var viewer = MirrorViewer(id: id, name: Self.clean(name), paired: now)
        try change { viewers in
            viewers.removeAll { $0.id == id }
            viewer.name = Self.unique(viewer.name, among: viewers.map(\.name))
            viewers.append(viewer)
        }
        return viewer
    }

    /// `name`, or `name` with the lowest number from 2 that no name in `taken` has.
    static func unique(_ name: String, among taken: [String]) -> String {
        func isTaken(_ candidate: String) -> Bool { taken.contains { $0.caseInsensitiveCompare(candidate) == .orderedSame } }
        guard isTaken(name) else { return name }
        var number = 2
        while isTaken("\(name) \(number)") { number += 1 }
        return "\(name) \(number)"
    }

    /// Removes the viewers matching `text`: a whole ID, the start of an ID (at least 6 characters), or
    /// a name, ignoring case. Returns what was removed. More than one match by name or prefix is an
    /// error, so a slip cannot remove several devices.
    func remove(matching text: String) throws -> [MirrorViewer] {
        let wanted = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var removed: [MirrorViewer] = []
        try change { viewers in
            var matches = viewers.filter { $0.id == wanted }
            if matches.isEmpty {
                matches = viewers.filter { (wanted.count >= 6 && $0.id.hasPrefix(wanted.lowercased())) || $0.name.caseInsensitiveCompare(wanted) == .orderedSame }
                guard matches.count <= 1 else {
                    throw CLIError(errorDescription: "\"\(wanted)\" matches \(matches.count) paired devices. Use the ID shown by axe remote devices.", code: .commandFailed)
                }
            }
            removed = matches
            viewers.removeAll { viewer in matches.contains { $0.id == viewer.id } }
        }
        return removed
    }

    /// A name as it will be stored and shown: one line, no control characters, at most 60 characters.
    static func clean(_ name: String) -> String {
        let line = name.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) && !CharacterSet.newlines.contains($0) }
        let trimmed = String(String.UnicodeScalarView(line)).trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? "Unnamed viewer" : String(trimmed.prefix(60))
    }

    private func change(_ edit: (inout [MirrorViewer]) throws -> Void) throws {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let lock = open(url.path + ".lock", O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard lock >= 0, flock(lock, LOCK_EX) == 0 else {
            if lock >= 0 { close(lock) }
            throw CLIError(errorDescription: "Could not lock the list of paired viewers at \(url.path).", code: .outputFailed)
        }
        defer { flock(lock, LOCK_UN); close(lock) }
        var viewers = try all()
        try edit(&viewers)
        let data = try Self.encoder.encode(File(viewers: viewers))
        guard data.count <= Self.maximumBytes else {
            throw CLIError(errorDescription: "Could not write the list of paired viewers to \(url.path): \(Self.sizeError).", code: .outputFailed)
        }
        // Written to a private file first and moved into place, so the list is never readable by
        // others and never half written.
        let temporary = url.path + ".new"
        unlink(temporary)
        let descriptor = open(temporary, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else {
            throw CLIError(errorDescription: "Could not write the list of paired viewers to \(url.path).", code: .outputFailed)
        }
        let written = data.withUnsafeBytes { write(descriptor, $0.baseAddress, $0.count) }
        fsync(descriptor)
        close(descriptor)
        guard written == data.count, rename(temporary, url.path) == 0 else {
            unlink(temporary)
            throw CLIError(errorDescription: "Could not write the list of paired viewers to \(url.path).", code: .outputFailed)
        }
    }
}

/// Rechecks the paired viewers for sessions the host has already admitted.
struct MirrorViewerRevocations {
    enum Check: Equatable {
        case unpaired([String])
        case retry
        case unreadable
    }

    static let readGrace: Duration = .seconds(5)
    private var unreadableSince: ContinuousClock.Instant?
    private var revision: MirrorViewers.Revision?
    private var pairedIDs: Set<String> = []

    mutating func check(_ viewers: MirrorViewers, among known: [String], at now: ContinuousClock.Instant = .now) -> Check {
        do {
            if let snapshot = try viewers.read(ifChangedSince: revision) {
                revision = snapshot.revision
                pairedIDs = Set(snapshot.viewers.map(\.id))
            }
            unreadableSince = nil
            return .unpaired(known.filter { !pairedIDs.contains($0) })
        } catch {
            revision = nil
            let since = unreadableSince ?? now
            unreadableSince = since
            return since.duration(to: now) >= Self.readGrace ? .unreadable : .retry
        }
    }
}
