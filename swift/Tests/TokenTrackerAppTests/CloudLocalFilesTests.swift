import Foundation
import XCTest
@testable import TokenTrackerApp
@testable import TokenTrackerCore

final class CloudLocalFilesTests: XCTestCase {
    private func directory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: dir) }
        return dir
    }

    func testOneLedgerKeepsTheSameDeviceAndSeparateLoginFilesAcrossBuilds() throws {
        let dir = try directory()
        let prod = CloudLocalFiles(directory: dir.path, development: false)
        let dev = CloudLocalFiles(directory: dir.path, development: true)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: dir.path).isEmpty)
        XCTAssertNotEqual(prod.sessionPath, dev.sessionPath)
        let initial = try prod.deviceID()
        XCTAssertEqual(try dev.deviceID(), initial)
        XCTAssertNotNil(UUID(uuidString: initial))
        let attrs = try FileManager.default.attributesOfItem(atPath: prod.devicePath)
        XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        let separate = CloudLocalFiles(directory: try directory().path, development: false)
        XCTAssertNotEqual(try separate.deviceID(), initial)
        try Data("damaged".utf8).write(to: URL(fileURLWithPath: prod.devicePath))
        XCTAssertThrowsError(try dev.deviceID())
        XCTAssertEqual(try String(contentsOfFile: prod.devicePath, encoding: .utf8), "damaged")
    }

    func testPreviewWithoutExplicitFixtureCannotReuseNormalSessionOrDatabase() throws {
        let home = try directory()
        let fixture = try directory()
        let database = home.appendingPathComponent("usage.db")
        try Data("fixture".utf8).write(to: database)
        let link = fixture.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: home)
        for requested in [nil, database.path, home.appendingPathComponent("other.db").path,
                          link.appendingPathComponent("usage.db").path] {
            let safe = CloudLocalFiles.previewDatabase(requested: requested, productionHome: home.path)
            XCTAssertFalse(safe.hasPrefix(home.path + "/"))
            XCTAssertNotEqual(safe, requested)
            XCTAssertFalse(FileManager.default.fileExists(atPath: safe))
        }
        let selected = fixture.appendingPathComponent("test.db").path
        XCTAssertEqual(CloudLocalFiles.previewDatabase(requested: selected, productionHome: home.path), selected)
        XCTAssertEqual(try Data(contentsOf: database), Data("fixture".utf8))
    }

    func testCustomLedgersUseStableOpaqueIndependentFilesAndKeepLegacyDefaultPaths() throws {
        let dir = try directory()
        let alpha = dir.appendingPathComponent("alpha-usage.db").path
        let beta = dir.appendingPathComponent("beta-usage.db").path
        let alphaProd = CloudLocalFiles(directory: dir.path, development: false, databasePath: alpha)
        let alphaDev = CloudLocalFiles(directory: dir.path, development: true, databasePath: alpha)
        let betaProd = CloudLocalFiles(directory: dir.path, development: false, databasePath: beta)
        XCTAssertNotEqual(alphaProd.sessionPath, betaProd.sessionPath)
        XCTAssertNotEqual(alphaProd.devicePath, betaProd.devicePath)
        XCTAssertNotEqual(alphaProd.sessionPath, alphaDev.sessionPath)
        for path in [alphaProd.sessionPath, alphaProd.devicePath, betaProd.sessionPath, betaProd.devicePath] {
            XCTAssertFalse(path.contains("alpha-usage"))
            XCTAssertFalse(path.contains("beta-usage"))
            XCTAssertTrue(path.hasPrefix(dir.path + "/"))
        }
        let alphaAgain = CloudLocalFiles(directory: dir.path, development: false, databasePath: alpha)
        XCTAssertEqual(alphaAgain.sessionPath, alphaProd.sessionPath)
        XCTAssertEqual(alphaAgain.devicePath, alphaProd.devicePath)
        XCTAssertEqual(try alphaProd.deviceID(), try alphaAgain.deviceID())
        XCTAssertNotEqual(try alphaProd.deviceID(), try betaProd.deviceID())

        // The historical default ledger remains compatible with existing sessions.
        let legacy = CloudLocalFiles(directory: dir.path, development: false)
        let explicitDefault = CloudLocalFiles(directory: dir.path, development: false,
                                              databasePath: dir.appendingPathComponent("usage.db").path)
        XCTAssertEqual(legacy.sessionPath, dir.appendingPathComponent("cloud_account.json").path)
        XCTAssertEqual(legacy.devicePath, dir.appendingPathComponent("cloud_device_id").path)
        XCTAssertEqual(explicitDefault.sessionPath, legacy.sessionPath)
        XCTAssertEqual(explicitDefault.devicePath, legacy.devicePath)
    }
}
