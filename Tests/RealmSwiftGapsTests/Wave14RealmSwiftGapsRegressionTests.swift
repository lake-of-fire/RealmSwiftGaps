import Foundation
import RealmSwift
import XCTest
@testable import RealmSwiftGaps

@objc(Wave14CSVTestObject)
private final class Wave14CSVTestObject: Object, Identifiable {
    @Persisted(primaryKey: true) var id: String = UUID().uuidString
    @Persisted var tags = List<String>()
    override class func shouldIncludeInDefaultSchema() -> Bool { false }
}

private final class Wave14ErrorBox: @unchecked Sendable {
    private let lock = NSLock()
    private var error: Error?
    func set(_ error: Error) { lock.withLock { self.error = error } }
    func get() -> Error? { lock.withLock { error } }
}

private final class Wave14SyncLatch: @unchecked Sendable {
    private let semaphore = DispatchSemaphore(value: 0)
    func signal() { semaphore.signal() }
    func wait() { semaphore.wait() }
}

private extension RealmBackgroundActor {
    func wave14HoldSynchronously(entered: Wave14SyncLatch, release: Wave14SyncLatch) {
        entered.signal()
        release.wait()
    }
}

final class Wave14RealmSwiftGapsRegressionTests: XCTestCase {
    func testR1CancelledCachedRealmOpenBeforePendingTaskStartsDoesNotCreateFileOrAcquireLease() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("Wave14RSG-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let realmURL = root.appendingPathComponent("never-created.realm")
        var config = Realm.Configuration(fileURL: realmURL)
        config.objectTypes = [Wave14CSVTestObject.self]

        let actor = RealmBackgroundActor()
        let lock = NSLock()
        var leaseCount = 0
        let acquisition: @Sendable () throws -> RealmWriteExecutionLease = {
            lock.withLock { leaseCount += 1 }
            return RealmWriteExecutionLease(
                checkpoint: {},
                installInterruptionHandler: { _ in },
                release: {}
            )
        }

        let entered = Wave14SyncLatch()
        let release = Wave14SyncLatch()
        let occupied = Task.detached {
            await actor.wave14HoldSynchronously(entered: entered, release: release)
        }
        await Task.detached { entered.wait() }.value

        let opener = Task {
            try await RealmWriteExecutionProtection.$synchronousAcquisition.withValue(acquisition) {
                try await actor.cachedRealm(for: config)
            }
        }
        let canceller = Task {
            await actor.run {
                opener.cancel()
            }
        }
        // Allow opener and canceller to queue behind occupied.
        try await Task.sleep(nanoseconds: 30_000_000)
        release.signal()
        await occupied.value
        await canceller.value

        do {
            _ = try await opener.value
            XCTFail("Expected CancellationError")
        } catch is CancellationError {
            // Expected
        }
        let finalLeases = lock.withLock { leaseCount }
        XCTAssertEqual(finalLeases, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: realmURL.path))
        let cachedCount = await actor.cachedRealms.count
        XCTAssertEqual(cachedCount, 0)
    }

    @MainActor
    func testR2ApplyCSVValuesReturnsFalseWithoutCrashingWhenDeletedBeforeWriteRefresh() throws {
        let identifier = "wave14-csv-\(UUID().uuidString)"
        var config = Realm.Configuration(inMemoryIdentifier: identifier)
        config.objectTypes = [Wave14CSVTestObject.self]

        let realm1 = try Realm(configuration: config)
        realm1.autorefresh = false
        let object = Wave14CSVTestObject()
        object.id = "row-1"
        object.tags.append(objectsIn: ["alpha", "beta"])
        try realm1.write {
            realm1.add(object)
        }

        // Delete on a guaranteed separate OS thread (never DispatchQueue.sync, which runs on caller thread).
        let done = DispatchSemaphore(value: 0)
        let errorBox = Wave14ErrorBox()
        DispatchQueue.global(qos: .userInitiated).async {
            defer { done.signal() }
            do {
                var bgConfig = Realm.Configuration(inMemoryIdentifier: identifier)
                bgConfig.objectTypes = [Wave14CSVTestObject.self]
                let realm2 = try Realm(configuration: bgConfig)
                guard let copy = realm2.object(ofType: Wave14CSVTestObject.self, forPrimaryKey: "row-1") else {
                    errorBox.set(NSError(domain: "Wave14RealmSwiftGaps", code: 1))
                    return
                }
                try realm2.write {
                    realm2.delete(copy)
                }
            } catch {
                errorBox.set(error)
            }
        }
        done.wait()
        if let backgroundError = errorBox.get() {
            throw backgroundError
        }

        // Because autorefresh is disabled, list looks valid until beginWrite() refreshes realm1.
        XCTAssertFalse(object.tags.isInvalidated)
        let applied = RealmCSVTextField<Wave14CSVTestObject>.applyCSVValues("x,y", to: object.tags)
        XCTAssertFalse(applied)
    }
}
