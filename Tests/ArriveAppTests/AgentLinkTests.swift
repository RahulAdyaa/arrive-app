import ArriveIPC
import Foundation
import Testing
@testable import Arrive

/// The hooks run Arrive through one link. It has to survive a move.
struct AgentLinkTests {
    private let fm = FileManager.default
    private let home: URL
    private var link: URL { home.appendingPathComponent("Library/Application Support/Arrive/arrivectl") }

    init() throws {
        home = URL(fileURLWithPath: "/private/tmp/ArL-" + UUID().uuidString.prefix(8))
        try fm.createDirectory(at: home.appendingPathComponent("Library/Application Support"), withIntermediateDirectories: true)
    }

    private func app(_ path: String, id: String = "local.rahuladyaa.Arrive") throws -> URL {
        let bundle = home.appendingPathComponent(path), cli = bundle.appendingPathComponent("Contents/MacOS/arrivectl")
        try fm.createDirectory(at: cli.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.copyItem(atPath: "/usr/bin/true", toPath: cli.path)
        try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": id], format: .xml, options: 0)
            .write(to: bundle.appendingPathComponent("Contents/Info.plist"))
        return cli
    }

    private func at(_ cli: URL) -> AgentConnection { AgentConnection(home: home, executable: cli) }
    private func target() -> String? { try? fm.destinationOfSymbolicLink(atPath: link.path) }
    private func point(to path: String) throws {
        try? fm.removeItem(at: link)
        try fm.createSymbolicLink(atPath: link.path, withDestinationPath: path)
    }

    @Test func movedAppRepairsItsLink() throws {
        defer { try? fm.removeItem(at: home) }
        let old = try app("Downloads/Arrive.app")
        try at(old).connect(.claude)
        try fm.createDirectory(at: home.appendingPathComponent("Applications"), withIntermediateDirectories: true)
        try fm.moveItem(at: home.appendingPathComponent("Downloads/Arrive.app"), to: home.appendingPathComponent("Applications/Arrive.app"))
        let new = home.appendingPathComponent("Applications/Arrive.app/Contents/MacOS/arrivectl")
        #expect(at(new).repairLink())
        #expect(target() == new.path)
        #expect(!at(new).repairLink())
        try #expect(fm.contentsOfDirectory(atPath: link.deletingLastPathComponent().path) == ["arrivectl"])
    }

    @Test func connectWorksAfterAMoveAndBesideAnotherCopy() throws {
        defer { try? fm.removeItem(at: home) }
        let first = try app("One/Arrive.app"), second = try app("Two/Arrive.app")
        try at(first).connect(.claude)
        // The first copy still works, whichever one is open.
        try at(second).connect(.codex)
        #expect(target() == first.path)
        try fm.removeItem(at: home.appendingPathComponent("One"))
        try at(second).connect(.zcode)
        #expect(target() == second.path)
    }

    @Test func aCopyNeverTakesTheLinkOfAWorkingArrive() throws {
        defer { try? fm.removeItem(at: home) }
        let installed = try app("Applications/Arrive.app"), backup = try app("backups/Arrive.app.off"), other = try app("Other/Arrive.app")
        try at(installed).connect(.claude)
        for copy in [backup, other] {
            #expect(!at(copy).repairLink())
            #expect(target() == installed.path)
        }
        // A test copy or a backup doesn't step in for a missing one by itself.
        try fm.removeItem(at: home.appendingPathComponent("Applications"))
        #expect(!at(backup).repairLink())
        #expect(target() == installed.path)
    }

    @Test func foreignLinksAndFilesStay() throws {
        defer { try? fm.removeItem(at: home) }
        let mine = try app("Applications/Arrive.app"), foreign = try app("Else/Tool.app", id: "com.example.tool")
        #expect(!at(mine).repairLink() && target() == nil)
        try fm.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        for path in [foreign.path, "/usr/bin/true", "/nowhere/arrivectl", "/nowhere/Tool.app/Contents/MacOS/tool", "../Arrive.app/Contents/MacOS/arrivectl"] {
            try point(to: path)
            #expect(!at(mine).repairLink(), "\(path)")
            #expect(throws: (any Error).self, "\(path)") { try at(mine).connect(.claude) }
            #expect(target() == path)
        }
        try fm.removeItem(at: link)
        try Data("theirs".utf8).write(to: link)
        #expect(!at(mine).repairLink())
        #expect(throws: (any Error).self) { try at(mine).connect(.claude) }
        try #expect(String(contentsOf: link, encoding: .utf8) == "theirs")
    }
}
