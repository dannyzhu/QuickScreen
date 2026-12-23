import XCTest
@testable import QuickScreenApp

final class SoftwareUpdateTests: XCTestCase {
    func testCatalog() throws {
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../../scripts/fixtures/update-test.json")
        let data = try Data(contentsOf: fixture)
        let key = try XCTUnwrap((JSONSerialization.jsonObject(with: data) as? [String:String])?["publicKey"])
        XCTAssertThrowsError(try MacPackage.parse(data))
        let item = try MacPackage.parse(data, key: key)
        XCTAssertEqual(item.version, "1.1.82")
        XCTAssertTrue(try item.newer(than: "1.1.9"))
        XCTAssertFalse(try item.newer(than: "1.1.82"))
        XCTAssertFalse(try item.newer(than: "1.10.0"))
        XCTAssertThrowsError(try item.newer(than: "1.1.2-beta"))
        XCTAssertNoThrow(try item.verify(Data("abc".utf8)))
        XCTAssertThrowsError(try item.verify(Data("abd".utf8)))
        XCTAssertThrowsError(try item.verify(Data("abcx".utf8)))
        let forged = String(decoding: data, as: UTF8.self).replacingOccurrences(of: "1.1.82", with: "1.1.99")
        XCTAssertThrowsError(try MacPackage.parse(Data(forged.utf8), key: key))
    }

    func testSignedReleaseDMGInTemporaryDirectory() throws {
        guard let root = ProcessInfo.processInfo.environment["QS_TEST_UPDATE_DIRECTORY"] else {
            throw XCTSkip("Set QS_TEST_UPDATE_DIRECTORY to test a signed release DMG")
        }
        let input = URL(fileURLWithPath: root)
        let item = try MacPackage.parse(Data(contentsOf: input.appendingPathComponent("updates.json")))
        let fm = FileManager.default
        let scratch = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let dest = scratch.appendingPathComponent("QuickScreen.app")
        try fm.createDirectory(at: dest, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: scratch) }
        try Data("old".utf8).write(to: dest.appendingPathComponent("old"))
        let data = try Data(contentsOf: input.appendingPathComponent(item.url.lastPathComponent))
        let staged = try item.stage(data, for: dest)
        defer { try? fm.removeItem(at: staged.deletingLastPathComponent()) }
        try item.replace(dest, with: staged)
        try item.validate(dest)
        XCTAssertFalse(fm.fileExists(atPath: dest.appendingPathComponent("old").path))
    }
}
