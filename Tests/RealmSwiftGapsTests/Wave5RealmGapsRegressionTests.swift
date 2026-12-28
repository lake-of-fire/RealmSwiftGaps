import Foundation
import RealmSwift
import XCTest
@testable import RealmSwiftGaps

@objc(Wave5RealmGapsItemFixture)
private final class Wave5RealmGapsItemFixture: Object {
    @Persisted(primaryKey: true) var id: String = UUID().uuidString
    @Persisted var name: String = ""
    override class func shouldIncludeInDefaultSchema() -> Bool { false }
}

#if DEBUG
private actor Wave5ContendedWriteOwner {
    private var realm: Realm?

    func begin(_ configuration: Realm.Configuration) async throws {
        let realm = try await Realm(configuration: configuration, actor: self)
        realm.beginWrite()
        self.realm = realm
    }

    func release() {
        if let realm, realm.isInWriteTransaction {
            realm.cancelWrite()
        }
    }
}
#endif

final class Wave5RealmGapsRegressionTests: XCTestCase {
    @MainActor
    func testPrimaryKeyHelpersReturnSafeDefaultsForInvalidatedObjects() throws {
        var config = Realm.Configuration(inMemoryIdentifier: "wave5-pk-\(UUID().uuidString)")
        config.objectTypes = [Wave5RealmGapsItemFixture.self]
        let realm = try Realm(configuration: config)

        let first = Wave5RealmGapsItemFixture()
        first.id = "item-1"
        first.name = "First"

        let sameKeyCopy = Wave5RealmGapsItemFixture()
        sameKeyCopy.id = "item-1"
        sameKeyCopy.name = "Copy"

        try realm.write {
            realm.add(first)
        }
        XCTAssertEqual(first.primaryKeyValue, "item-1")
        XCTAssertTrue(first.isSameObjectByPrimaryKey(as: sameKeyCopy))

        try realm.write {
            realm.delete(first)
        }
        XCTAssertTrue(first.isInvalidated)
        XCTAssertNil(first.primaryKeyValue)
        XCTAssertFalse(first.isSameObjectByPrimaryKey(as: sameKeyCopy))
        XCTAssertFalse(sameKeyCopy.isSameObjectByPrimaryKey(as: first))
    }

#if DEBUG
    @RealmBackgroundActor
    func testRemoveCachedRealmDoesNotEvictDuringQueuedAsyncWrite() async throws {
        let actor = RealmBackgroundActor.shared
        var config = Realm.Configuration(inMemoryIdentifier: "wave5-async-evict-\(UUID().uuidString)")
        config.objectTypes = [Wave5RealmGapsItemFixture.self]
        let fixtureConfig = config
        addTeardownBlock {
            await Task { @RealmBackgroundActor in
                _ = await RealmBackgroundActor.shared.removeCachedRealm(for: fixtureConfig)
            }.value
        }

        let realm = try await actor.cachedRealm(for: config)
        let blocker = Wave5ContendedWriteOwner()
        try await blocker.begin(config)

        let submitted = expectation(description: "async write submitted")
        let writeTask = Task { @RealmBackgroundActor in
            try await RealmWriteSubmissionObservation.$willSubmit.withValue({
                submitted.fulfill()
            }) {
                try await realm.asyncWritePreservingOwnership {
                    let item = Wave5RealmGapsItemFixture()
                    item.id = "kept"
                    realm.add(item)
                }
            }
        }

        await fulfillment(of: [submitted], timeout: 5)
        for _ in 0..<50 where !realm.isPerformingAsynchronousWriteOperations {
            await Task.yield()
        }
        XCTAssertFalse(realm.isInWriteTransaction)
        XCTAssertTrue(realm.isPerformingAsynchronousWriteOperations)

        let removedWhileQueued = await actor.removeCachedRealm(for: config)
        XCTAssertFalse(removedWhileQueued)

        await blocker.release()
        try await writeTask.value
        XCTAssertEqual(realm.objects(Wave5RealmGapsItemFixture.self).count, 1)

        let removedAfterFinish = await actor.removeCachedRealm(for: config)
        XCTAssertTrue(removedAfterFinish)
    }
#endif
}
