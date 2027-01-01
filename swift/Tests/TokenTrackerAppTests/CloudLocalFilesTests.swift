import Foundation
import os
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

    func testDeviceIDRejectsSymbolicLinksWithoutAdoptingOrReplacingAnotherIdentity() throws {
        let dir = try directory()
        let files = CloudLocalFiles(directory: dir.path, development: false)
        let other = CloudLocalFiles(directory: try directory().path, development: false)
        let original = try other.deviceID()
        try FileManager.default.createSymbolicLink(atPath: files.devicePath, withDestinationPath: other.devicePath)
        XCTAssertThrowsError(try files.deviceID())
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: files.devicePath), other.devicePath)
        XCTAssertEqual(try other.deviceID(), original)
    }

    func testDeviceIDRejectsUnconnectedFIFOWithoutWaitingForAWriter() throws {
        let files = CloudLocalFiles(directory: try directory().path, development: false)
        XCTAssertEqual(mkfifo(files.devicePath, 0o600), 0)
        let done = expectation(description: "FIFO rejected")
        DispatchQueue.global().async {
            if (try? files.deviceID()) != nil { XCTFail("A FIFO cannot identify this ledger") }
            done.fulfill()
        }
        wait(for: [done], timeout: 2)
        var info = stat()
        XCTAssertEqual(lstat(files.devicePath, &info), 0)
        XCTAssertEqual(info.st_mode & S_IFMT, S_IFIFO)
    }

    func testDeviceIDRejectsOversizedFilesWithoutReplacingThem() throws {
        let files = CloudLocalFiles(directory: try directory().path, development: false)
        let url = URL(fileURLWithPath: files.devicePath)
        let data = Data(UUID().uuidString.utf8) + Data(repeating: 0, count: 4096)
        try data.write(to: url)
        XCTAssertThrowsError(try files.deviceID())
        XCTAssertEqual(try Data(contentsOf: url), data)
    }

    func testConcurrentFirstLaunchesReadTheSameCompletedDeviceID() throws {
        let dir = try directory()
        let results = OSAllocatedUnfairLock(initialState: [String]())
        DispatchQueue.concurrentPerform(iterations: 8) { index in
            let files = CloudLocalFiles(directory: dir.path, development: index.isMultiple(of: 2))
            guard let id = try? files.deviceID() else { return XCTFail("Missing device ID at launch \(index)") }
            results.withLock { $0.append(id) }
        }
        let ids = results.withLock { $0 }
        let stored = try String(contentsOf: dir.appendingPathComponent("cloud_device_id"), encoding: .utf8)
        XCTAssertEqual(ids.count, 8)
        XCTAssertEqual(Set(ids), [stored])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path), ["cloud_device_id"])
    }

    @MainActor
    func testSyncChecksDeviceIDOffMainThreadBeforeAnyNetworkRequest() async throws {
        let dir = try directory()
        let store = CloudAccountStore(path: dir.appendingPathComponent("session.json").path)
        let config = CloudSyncConfiguration(baseURL: URL(string: "https://sync.example.test"))
        let session = CloudAccountSession(userID: "user-1", email: "test@example.test",
                                          accessToken: String(repeating: "a", count: 43),
                                          refreshToken: String(repeating: "b", count: 43),
                                          expiresAtMs: .max, serverID: config.serverID)
        XCTAssertTrue(store.save(session))
        let client = CloudSyncClient(configuration: config, transport: { _ in
            XCTFail("Device ID errors must stop the sync before network activity")
            return (500, nil, nil)
        })
        let model = CloudAccountModel(path: dir.appendingPathComponent("usage.db").path,
                                      store: store, client: client, deviceID: {
            XCTAssertFalse(Thread.isMainThread)
            throw AccountPersistenceError.corrupt
        })
        model.sync()
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while model.phase.busy && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(model.phase, .failed)
        XCTAssertEqual(store.load(for: config), session)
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
