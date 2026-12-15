import Foundation
import Testing
@testable import AXe

@Suite("Mirror paired viewers")
struct MirrorViewersTests {
    private let phone = "41f3777e39562ad9d0770a658bab23851932a83ad682d66ac32f87976357e87c"
    private let tablet = "41f3aa0b9d1c2e3f405162738495a6b7c8d9e0f1a2b3c4d5e6f708192a3b4c5d"

    private func store() -> MirrorViewers {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("axe-mirror-tests-\(UUID().uuidString)")
        return MirrorViewers(url: folder.appendingPathComponent("viewers.json"))
    }

    @Test("With no file nobody is paired and nobody is allowed")
    func emptyByDefault() throws {
        let viewers = store()
        #expect(try viewers.all().isEmpty)
        #expect(!viewers.allows(phone))
    }

    @Test("A paired viewer is allowed and others are not")
    func pairedIsAllowed() throws {
        let viewers = store()
        try viewers.add(id: phone, name: "Test iPhone")
        #expect(viewers.allows(phone))
        #expect(!viewers.allows(tablet))
        #expect(try viewers.all().map(\.name) == ["Test iPhone"])
    }

    @Test("Pairing the same viewer again renames it instead of listing it twice")
    func pairingAgain() throws {
        let viewers = store()
        try viewers.add(id: phone, name: "Old name", now: Date(timeIntervalSince1970: 1_000))
        try viewers.add(id: tablet, name: "Tablet", now: Date(timeIntervalSince1970: 2_000))
        try viewers.add(id: phone, name: "New name", now: Date(timeIntervalSince1970: 3_000))
        let all = try viewers.all()
        #expect(all.map(\.name) == ["Tablet", "New name"])
        #expect(all.last?.paired == Date(timeIntervalSince1970: 3_000))
    }

    @Test("Two devices that give the same name are told apart, and each can be removed by its name")
    func sameName() throws {
        // What iOS lets an app say its device is called: "iPhone", on every iPhone.
        let viewers = store()
        let third = "41f3bb0b9d1c2e3f405162738495a6b7c8d9e0f1a2b3c4d5e6f708192a3b4c5d"
        #expect(try viewers.add(id: phone, name: "iPhone").name == "iPhone")
        #expect(try viewers.add(id: tablet, name: "iPhone").name == "iPhone 2")
        #expect(try viewers.add(id: third, name: "iphone").name == "iphone 3")
        #expect(try viewers.all().map(\.name) == ["iPhone", "iPhone 2", "iphone 3"])
        // Paired again, a device keeps the name it had, not a new number.
        #expect(try viewers.add(id: tablet, name: "iPhone").name == "iPhone 2")
        #expect(try viewers.remove(matching: "iPhone 2").map(\.id) == [tablet])
        #expect(try viewers.remove(matching: "iPhone").map(\.id) == [phone])
    }

    @Test("A second store on the same file sees a change at once, as the running host must")
    func sharedBetweenProcesses() throws {
        let viewers = store(), other = MirrorViewers(url: viewers.url)
        #expect(!other.allows(phone))
        try viewers.add(id: phone, name: "Phone")
        #expect(other.allows(phone))
        #expect(try viewers.remove(matching: phone).count == 1)
        #expect(!other.allows(phone))
    }

    @Test("A viewer is removed by ID, by the start of its ID or by its name")
    func removes() throws {
        for text in [phone, String(phone.prefix(8)), "my iphone"] {
            let viewers = store()
            try viewers.add(id: phone, name: "My iPhone")
            try viewers.add(id: "9" + tablet.dropFirst(), name: "Tablet")
            #expect(try viewers.remove(matching: text).map(\.id) == [phone])
            #expect(try viewers.all().map(\.name) == ["Tablet"])
        }
    }

    @Test("Removing what matches nothing removes nothing; an ID start shorter than six characters matches nothing")
    func removesNothing() throws {
        let viewers = store()
        try viewers.add(id: phone, name: "Phone")
        #expect(try viewers.remove(matching: "someone else").isEmpty)
        #expect(try viewers.remove(matching: String(phone.prefix(5))).isEmpty)
        #expect(viewers.allows(phone))
    }

    @Test("A name or ID start that matches two viewers removes neither")
    func ambiguousRemoval() throws {
        let viewers = store()
        // A list from before same-named devices were told apart: two called "Phone".
        let other = String(phone.prefix(10)) + String(repeating: "0", count: 54)
        try FileManager.default.createDirectory(at: viewers.url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"version":1,"viewers":[{"id":"\#(phone)","name":"Phone","paired":"2026-11-01T10:00:00Z"},{"id":"\#(tablet)","name":"Phone","paired":"2026-11-02T10:00:00Z"},{"id":"\#(other)","name":"Other","paired":"2026-11-03T10:00:00Z"}]}"#.utf8)
            .write(to: viewers.url)
        #expect(throws: CLIError.self) { try viewers.remove(matching: "phone") }
        #expect(throws: CLIError.self) { try viewers.remove(matching: String(phone.prefix(8))) }
        #expect(try viewers.all().count == 3)
    }

    @Test("The file and its folder are readable by the user alone")
    func privateFile() throws {
        let viewers = store()
        try viewers.add(id: phone, name: "Phone")
        let file = try FileManager.default.attributesOfItem(atPath: viewers.url.path)[.posixPermissions] as? NSNumber
        let folder = try FileManager.default.attributesOfItem(atPath: viewers.url.deletingLastPathComponent().path)[.posixPermissions] as? NSNumber
        #expect(file?.intValue == 0o600)
        #expect(folder?.intValue == 0o700)
    }

    @Test("A host immediately finds viewers absent from a readable or missing list")
    func removedAmongConnected() throws {
        let viewers = store()
        defer { try? FileManager.default.removeItem(at: viewers.url.deletingLastPathComponent()) }
        var revocations = MirrorViewerRevocations()
        let known = [phone, tablet]
        #expect(revocations.check(viewers, among: known) == .unpaired(known))
        try viewers.add(id: phone, name: "Phone")
        try viewers.add(id: tablet, name: "Tablet")
        let timestamps: [FileAttributeKey: Date] = [.modificationDate: Date(timeIntervalSince1970: 1_000)]
        try FileManager.default.setAttributes(timestamps, ofItemAtPath: viewers.url.path)
        #expect(revocations.check(viewers, among: known) == .unpaired([]))
        #expect(revocations.check(viewers, among: [phone, "other"]) == .unpaired(["other"]))
        let other = MirrorViewers(url: viewers.url)
        #expect(try other.remove(matching: "Phone").count == 1)
        try FileManager.default.setAttributes(timestamps, ofItemAtPath: viewers.url.path)
        #expect(revocations.check(viewers, among: known) == .unpaired([phone]))
        #expect(try other.remove(matching: "Tablet").count == 1)
        #expect(revocations.check(viewers, among: [tablet]) == .unpaired([tablet]))
        try viewers.add(id: tablet, name: "Tablet")
        try FileManager.default.removeItem(at: viewers.url)
        #expect(revocations.check(viewers, among: [tablet]) == .unpaired([tablet]))
    }

    @Test("An unreadable list expires the grace period even if the file stays the same")
    func unreadableListExpires() throws {
        let viewers = store()
        defer { try? FileManager.default.removeItem(at: viewers.url.deletingLastPathComponent()) }
        try viewers.add(id: phone, name: "Phone")
        try Data().write(to: viewers.url)
        var revocations = MirrorViewerRevocations()
        let start = ContinuousClock.now
        let deadline = start.advanced(by: MirrorViewerRevocations.readGrace)
        #expect(revocations.check(viewers, among: [phone], at: start) == .retry)
        #expect(revocations.check(viewers, among: [phone], at: deadline.advanced(by: .milliseconds(-1))) == .retry)
        #expect(revocations.check(viewers, among: [phone], at: deadline) == .unreadable)
    }

    @Test("A recovered list applies revocations immediately and resets the grace period")
    func recoveredListResetsGrace() throws {
        let viewers = store()
        defer { try? FileManager.default.removeItem(at: viewers.url.deletingLastPathComponent()) }
        try viewers.add(id: tablet, name: "Tablet")
        let saved = try Data(contentsOf: viewers.url)
        var revocations = MirrorViewerRevocations()
        let start = ContinuousClock.now
        let deadline = start.advanced(by: MirrorViewerRevocations.readGrace)
        try Data().write(to: viewers.url)
        #expect(revocations.check(viewers, among: [phone, tablet], at: start) == .retry)
        try saved.write(to: viewers.url)
        #expect(revocations.check(viewers, among: [phone, tablet], at: deadline.advanced(by: .milliseconds(-1))) == .unpaired([phone]))
        try Data().write(to: viewers.url)
        #expect(revocations.check(viewers, among: [tablet], at: deadline) == .retry)
    }

    @Test("A damaged file allows nobody and is reported, not replaced")
    func damagedFile() throws {
        let viewers = store()
        defer { try? FileManager.default.removeItem(at: viewers.url.deletingLastPathComponent()) }
        try viewers.add(id: phone, name: "Phone")
        try Data("not a list".utf8).write(to: viewers.url)
        #expect(!viewers.allows(phone))
        #expect(throws: CLIError.self) { try viewers.all() }
        #expect(throws: CLIError.self) { try viewers.add(id: tablet, name: "Tablet") }
        #expect(try Data(contentsOf: viewers.url) == Data("not a list".utf8))
    }

    @Test("A directory at the list path is a read failure")
    func unreadableFile() throws {
        let viewers = store()
        defer { try? FileManager.default.removeItem(at: viewers.url.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(at: viewers.url, withIntermediateDirectories: true)
        #expect(throws: CLIError.self) { try viewers.all() }
        #expect(!viewers.allows(phone))
    }

    @Test("An oversized viewer list denies admission and expires the grace period")
    func oversizedFile() throws {
        let viewers = store()
        defer { try? FileManager.default.removeItem(at: viewers.url.deletingLastPathComponent()) }
        try viewers.add(id: phone, name: "Phone")
        var list = try Data(contentsOf: viewers.url)
        list.append(Data(repeating: 0x20, count: MirrorViewers.maximumBytes - list.count))
        try list.write(to: viewers.url)
        var revocations = MirrorViewerRevocations()
        let start = ContinuousClock.now
        #expect(viewers.allows(phone))
        #expect(revocations.check(viewers, among: [phone], at: start) == .unpaired([]))

        list.append(0x20)
        try list.write(to: viewers.url)
        #expect(throws: CLIError.self) { try viewers.all() }
        #expect(!viewers.allows(phone))
        #expect(revocations.check(viewers, among: [phone], at: start) == .retry)
        #expect(revocations.check(viewers, among: [phone], at: start.advanced(by: MirrorViewerRevocations.readGrace)) == .unreadable)
    }

    @Test("An oversized update preserves the last stored list")
    func oversizedUpdate() throws {
        let viewers = store()
        defer { try? FileManager.default.removeItem(at: viewers.url.deletingLastPathComponent()) }
        try viewers.add(id: phone, name: "Phone")
        let original = try Data(contentsOf: viewers.url)
        let oversizedID = String(repeating: "a", count: MirrorViewers.maximumBytes)
        #expect(throws: CLIError.self) { try viewers.add(id: oversizedID, name: "Tablet") }
        #expect(try Data(contentsOf: viewers.url) == original)
    }

    @Test("Names are stored as one short line", arguments: [
        ("  My iPhone \n", "My iPhone"), ("a\u{0007}b\nc", "abc"), ("", "Unnamed viewer"), ("   ", "Unnamed viewer"),
        (String(repeating: "x", count: 200), String(repeating: "x", count: 60)),
    ])
    func cleansNames(_ given: String, _ stored: String) {
        #expect(MirrorViewers.clean(given) == stored)
    }

    @Test("Many additions at once all land")
    func concurrentAdds() async throws {
        let viewers = store()
        await withTaskGroup(of: Void.self) { group in
            for index in 0..<40 {
                group.addTask { _ = try? MirrorViewers(url: viewers.url).add(id: String(format: "%064x", index), name: "Viewer \(index)") }
            }
        }
        #expect(try viewers.all().count == 40)
    }
}
