import Foundation
import XCTest
@testable import GVoiceKit

final class DoorTests: XCTestCase {
    /// A door given as a symlink runs from the real script's folder, and a missing door means no send.
    func testDoorFollowsSymlinkAndMissingDoorIsNil() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("gvoice-door-\(UUID().uuidString)")
        let real = dir.appendingPathComponent("tools/bridge/door.py")
        try fm.createDirectory(at: real.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "print('{}')\n".write(to: real, atomically: true, encoding: .utf8)
        let link = dir.appendingPathComponent("send_door")
        try fm.createSymbolicLink(at: link, withDestinationURL: real)
        defer { try? fm.removeItem(at: dir) }

        let door = try XCTUnwrap(SendDoor.locate(environment: ["GVOICE_SEND_DOOR": link.path]))
        XCTAssertEqual(door.script, real.resolvingSymlinksInPath().path)
        XCTAssertNil(SendDoor.locate(environment: ["GVOICE_SEND_DOOR": dir.appendingPathComponent("missing").path]))
    }

    func testExampleSendDoorHandlesPrettyJSONAndAllowlistComments() throws {
        let fm = FileManager.default
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let doorScript = repoRoot.appendingPathComponent("examples/send_door.py")
        XCTAssertTrue(fm.fileExists(atPath: doorScript.path))

        let home = fm.temporaryDirectory.appendingPathComponent("gvoice-example-door-\(UUID().uuidString)")
        let configDir = home.appendingPathComponent(".config/gvoice")
        let binDir = home.appendingPathComponent("bin")
        try fm.createDirectory(at: configDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: binDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: home) }

        let allowedFile = configDir.appendingPathComponent("allowed_numbers.txt")
        try """
        # Commented out number 555-000-1111
            # Indented comment with number 555-000-2222

        +1 (555) 123-4567   # Inline comment with decoy 555-000-3333
        555.987.6543 # Ten-digit entry with inline comment
        12345
        +44 20 7946 0958
        """.write(to: allowedFile, atomically: true, encoding: .utf8)

        let fakeGVoice = binDir.appendingPathComponent("gvoice")
        try """
        #!/usr/bin/env python3
        import json, sys
        text = ""
        for arg in sys.argv[1:]:
            if arg.startswith("--text="):
                text = arg.split("=", 1)[1]
        if text == "uncertain":
            print(json.dumps({"ok": False, "error": {"code": "SEND_UNCERTAIN", "message": "uncertain"}}, indent=2))
            sys.exit(1)
        if text == "rejected":
            print(json.dumps({"ok": False, "error": {"code": "SEND_REJECTED", "message": "rejected"}}, indent=2))
            sys.exit(1)
        if text == "preamble":
            print("warning: noisy line before json")
        print(json.dumps({"ok": True, "data": {"sent": True, "messageId": "m-pretty"}}, indent=2, sort_keys=True))
        """.write(to: fakeGVoice, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeGVoice.path)

        func runDoor(phone: String, text: String = "hello") throws -> [String: String] {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            p.arguments = [doorScript.path, "--phone", phone, "--text=\(text)"]
            var env = ProcessInfo.processInfo.environment
            env["HOME"] = home.path
            env["PATH"] = "\(binDir.path):/usr/bin:/bin"
            p.environment = env
            let out = Pipe()
            p.standardOutput = out
            p.standardError = FileHandle.nullDevice
            try p.run()
            let data = out.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            XCTAssertEqual(p.terminationStatus, 0)
            let obj = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: String])
            return obj
        }

        // Pretty-printed multi-line JSON from gvoice parses as sent for allowed numbers.
        XCTAssertEqual(try runDoor(phone: "5551234567")["decision"], "sent")
        XCTAssertEqual(try runDoor(phone: "+1 (555) 987-6543")["decision"], "sent")
        XCTAssertEqual(try runDoor(phone: "5551234567", text: "preamble")["decision"], "sent")

        // Multi-line JSON error responses map accurately.
        let uncertain = try runDoor(phone: "5551234567", text: "uncertain")
        XCTAssertEqual(uncertain["decision"], "uncertain")
        XCTAssertEqual(uncertain["reason_code"], "send_uncertain")
        let rejected = try runDoor(phone: "5551234567", text: "rejected")
        XCTAssertEqual(rejected["decision"], "blocked")
        XCTAssertEqual(rejected["reason_code"], "send_rejected")

        // Commented, indented-comment, inline-comment decoy, malformed, and foreign entries are blocked.
        for blocked in ["5550001111", "5550002222", "5550003333", "12345", "+442079460958", "", "   "] {
            let res = try runDoor(phone: blocked)
            XCTAssertEqual(res["decision"], "blocked", "expected \(blocked) to be blocked")
            XCTAssertEqual(res["reason_code"], "number_not_allowed", "unexpected reason for \(blocked)")
        }
    }

    func testStateDirTightensPermissionsAndWritePrivateUses0600() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("gvoice-state-\(UUID().uuidString)")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        defer { try? fm.removeItem(at: dir) }

        setenv("GVOICE_STATE_DIR", dir.path, 1)
        defer { unsetenv("GVOICE_STATE_DIR") }

        let resolved = Paths.stateDir
        XCTAssertEqual(resolved.path, dir.path)
        let dirMode = (try fm.attributesOfItem(atPath: dir.path)[.posixPermissions] as? NSNumber)?.intValue
        XCTAssertEqual(dirMode, 0o700)

        let target = dir.appendingPathComponent("session.json")
        try writePrivate(Data("{\"ok\":true}".utf8), to: target)
        let fileMode = (try fm.attributesOfItem(atPath: target.path)[.posixPermissions] as? NSNumber)?.intValue
        XCTAssertEqual(fileMode, 0o600)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: dir.path), ["session.json"])
    }
}
