#if DEBUG
import Foundation
import RealmSwift
import XCTest
@testable import RealmSwiftGaps

@objc(RealmSwiftGapsOpenFenceObject)
private final class RealmOpenFenceObject: Object, @unchecked Sendable {
    override class func shouldIncludeInDefaultSchema() -> Bool { false }
    @Persisted(primaryKey: true) var id = ""
}

private actor RealmOpenFenceSpecializedCache: CachedRealmsActor {
    private var realms = [String: Realm]()
    private(set) var openCount = 0

    func getCachedRealm(key: String) async -> Realm? { realms[key] }
    func setCachedRealm(_ realm: Realm, key: String) async { realms[key] = realm }

    func cachedRealm(for configuration: Realm.Configuration) async throws -> Realm {
        openCount += 1
        return try await Realm(configuration: configuration, actor: self)
    }
}

private extension CachedRealmsActor where Self: Actor {
    func realmThroughPortConvenienceAccessor(
        for configuration: Realm.Configuration
    ) async throws -> Realm {
        try await cachedRealm(for: configuration)
    }
}

private actor RealmOpenFenceSuspendedDefaultCache: CachedRealmsActor {
    nonisolated let publicationObserved = XCTestExpectation(
        description: "Default opener reached publication"
    )

    private var realms = [String: Realm]()
    private var lookupCount = 0
    private let suspendAtLookup: Int
    private var continuation: CheckedContinuation<Void, Never>?
    private var released = false

    init(suspendAtLookup: Int = 2) {
        self.suspendAtLookup = suspendAtLookup
    }

    func getCachedRealm(key: String) async -> Realm? {
        // Return the value captured before suspension: the probe must reject
        // an old handle even if its cache entry is retired while it waits.
        let realm = realms[key]
        lookupCount += 1
        if lookupCount == suspendAtLookup, !released {
            publicationObserved.fulfill()
            await withCheckedContinuation { continuation = $0 }
        }
        return realm
    }

    func releaseCachedRealm(for configuration: Realm.Configuration) -> Bool {
        realms.removeValue(forKey: realmCacheKey(for: configuration)) != nil
    }

    func setCachedRealm(_ realm: Realm, key: String) async {
        realms[key] = realm
    }

    func releasePublication() {
        released = true
        continuation?.resume()
        continuation = nil
    }

    func identifiers(
        for configuration: Realm.Configuration
    ) async throws -> [String] {
        let realm = try await cachedRealm(for: configuration)
        return realm.objects(RealmOpenFenceObject.self).map(\.id).sorted()
    }

    func existingIdentifiers(
        for configuration: Realm.Configuration
    ) async -> [String]? {
        guard let realm = await existingCachedRealm(for: configuration) else {
            return nil
        }
        return realm.objects(RealmOpenFenceObject.self).map(\.id).sorted()
    }

    func cachedRealmCount() -> Int { realms.count }
}

private actor RealmOpenFenceBarrier {
    nonisolated let publicationObserved = XCTestExpectation(
        description: "Realm open reached publication"
    )
    nonisolated let joinObserved = XCTestExpectation(
        description: "Caller joined pending open"
    )
    nonisolated let waiterReturnObserved = XCTestExpectation(
        description: "Waiter resolved pending open"
    )

    private let suspendPublication: Bool
    private let suspendWaiterReturn: Bool
    private var eventCounts = [RealmCacheOpenEvent: Int]()
    private var releasedEvents = Set<RealmCacheOpenEvent>()
    private var suspensions =
        [RealmCacheOpenEvent: [CheckedContinuation<Void, Never>]]()

    init(
        suspendPublication: Bool = true,
        suspendWaiterReturn: Bool = false
    ) {
        self.suspendPublication = suspendPublication
        self.suspendWaiterReturn = suspendWaiterReturn
    }

    func observe(_ event: RealmCacheOpenEvent) async {
        eventCounts[event, default: 0] += 1
        if eventCounts[event] == 1 {
            switch event {
            case .openedBeforePublication:
                publicationObserved.fulfill()
            case .joinedPendingOpen:
                joinObserved.fulfill()
            case .waiterResolvedPendingOpen:
                waiterReturnObserved.fulfill()
            }
        }
        guard !releasedEvents.contains(event) else { return }
        switch event {
        case .openedBeforePublication where suspendPublication:
            await withCheckedContinuation {
                suspensions[event, default: []].append($0)
            }
        case .waiterResolvedPendingOpen where suspendWaiterReturn:
            await withCheckedContinuation {
                suspensions[event, default: []].append($0)
            }
        default:
            break
        }
    }

    func releasePublication() {
        release(.openedBeforePublication)
    }

    func releaseWaiter() {
        release(.waiterResolvedPendingOpen)
    }

    func releaseAll() {
        releasePublication()
        releaseWaiter()
    }

    func count(_ event: RealmCacheOpenEvent) -> Int {
        eventCounts[event, default: 0]
    }

    private func release(_ event: RealmCacheOpenEvent) {
        releasedEvents.insert(event)
        for continuation in suspensions.removeValue(forKey: event) ?? [] {
            continuation.resume()
        }
    }
}

private extension RealmBackgroundActor {
    func openFenceIdentifiers(
        for configuration: Realm.Configuration
    ) async throws -> [String] {
        let realm = try await cachedRealm(for: configuration)
        return realm.objects(RealmOpenFenceObject.self).map(\.id).sorted()
    }

    func createOpenFenceFixture(
        for configuration: Realm.Configuration,
        identifier: String
    ) async throws {
        let realm = try await Realm(configuration: configuration, actor: self)
        let object = RealmOpenFenceObject()
        object.id = identifier
        try realm.write { realm.add(object) }
        realm.invalidate()
    }

    func openFenceCachedRealmCount() -> Int {
        cachedRealms.count
    }
}

final class RealmOpenFencingPortTests: XCTestCase {
    private func diskConfigurations() throws -> (
        current: Realm.Configuration,
        replacement: Realm.Configuration
    ) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "realm-open-fencing-port-\(UUID().uuidString)",
                isDirectory: true
            )
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )
        var current = Realm.Configuration(
            fileURL: directory.appendingPathComponent("current.realm")
        )
        current.objectTypes = [RealmOpenFenceObject.self]
        var replacement = current
        replacement.fileURL = directory.appendingPathComponent("replacement.realm")
        return (current, replacement)
    }

    private func replaceFile(
        current: Realm.Configuration,
        replacement: Realm.Configuration
    ) throws {
        let currentURL = try XCTUnwrap(current.fileURL)
        let replacementURL = try XCTUnwrap(replacement.fileURL)
        try FileManager.default.moveItem(
            at: currentURL,
            to: currentURL.deletingLastPathComponent()
                .appendingPathComponent("retired.realm")
        )
        try FileManager.default.moveItem(
            at: replacementURL,
            to: currentURL
        )
    }

    private func assertFileChanged(
        _ task: Task<[String], Error>,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        do {
            _ = try await task.value
            XCTFail(
                "A Realm from the replaced file was returned",
                file: file,
                line: line
            )
        } catch RealmBackgroundActorError.realmFileChangedDuringOpen {
        } catch {
            XCTFail(
                "Unexpected cache open error: \(error)",
                file: file,
                line: line
            )
        }
    }

    func testConvenienceAccessorDispatchesThroughSpecializedActorOpener() async throws {
        let cache = RealmOpenFenceSpecializedCache()
        var configuration = Realm.Configuration()
        configuration.inMemoryIdentifier = "dispatch-\(UUID().uuidString)"
        configuration.objectTypes = [RealmOpenFenceObject.self]

        _ = try await cache.realmThroughPortConvenienceAccessor(
            for: configuration
        )

        let openCount = await cache.openCount
        XCTAssertEqual(openCount, 1)
    }

    func testMissingFileCreationCoalescesWaiterUnderCreatedIdentity() async throws {
        let configurations = try diskConfigurations()
        let barrier = RealmOpenFenceBarrier()
        defer { Task { await barrier.releaseAll() } }
        let cache = RealmBackgroundActor {
            await barrier.observe($0)
        }

        let missingKey = await cache.realmCacheKey(
            for: configurations.current
        )
        let owner = Task {
            try await cache.openFenceIdentifiers(
                for: configurations.current
            )
        }
        await fulfillment(
            of: [barrier.publicationObserved],
            timeout: 5
        )
        let createdKey = await cache.realmCacheKey(
            for: configurations.current
        )
        let waiter = Task {
            try await cache.openFenceIdentifiers(
                for: configurations.current
            )
        }
        await fulfillment(of: [barrier.joinObserved], timeout: 5)
        await barrier.releasePublication()

        let ownerIdentifiers = try await owner.value
        let waiterIdentifiers = try await waiter.value
        let openCount = await barrier.count(.openedBeforePublication)
        let cacheCount = await cache.openFenceCachedRealmCount()
        let removed = await cache.removeCachedRealm(
            for: configurations.current
        )
        XCTAssertEqual(ownerIdentifiers, [])
        XCTAssertEqual(waiterIdentifiers, [])
        XCTAssertNotEqual(missingKey, createdKey)
        XCTAssertEqual(openCount, 1)
        XCTAssertEqual(cacheCount, 1)
        XCTAssertTrue(removed)
    }

    func testSuspendedExistingFileOpenRejectsReplacementForOwnerAndWaiter() async throws {
        let configurations = try diskConfigurations()
        let fixtureActor = RealmBackgroundActor()
        try await fixtureActor.createOpenFenceFixture(
            for: configurations.current,
            identifier: "original"
        )
        try await fixtureActor.createOpenFenceFixture(
            for: configurations.replacement,
            identifier: "replacement"
        )

        let barrier = RealmOpenFenceBarrier()
        defer { Task { await barrier.releaseAll() } }
        let cache = RealmBackgroundActor {
            await barrier.observe($0)
        }
        let originalKey = await cache.realmCacheKey(
            for: configurations.current
        )
        let owner = Task {
            try await cache.openFenceIdentifiers(
                for: configurations.current
            )
        }
        await fulfillment(
            of: [barrier.publicationObserved],
            timeout: 5
        )
        let waiter = Task {
            try await cache.openFenceIdentifiers(
                for: configurations.current
            )
        }
        await fulfillment(of: [barrier.joinObserved], timeout: 5)

        try replaceFile(
            current: configurations.current,
            replacement: configurations.replacement
        )
        let replacementKey = await cache.realmCacheKey(
            for: configurations.current
        )
        await barrier.releasePublication()

        await assertFileChanged(owner)
        await assertFileChanged(waiter)
        let rejectedCacheCount = await cache.openFenceCachedRealmCount()
        XCTAssertNotEqual(originalKey, replacementKey)
        XCTAssertEqual(rejectedCacheCount, 0)

        let successor = try await cache.openFenceIdentifiers(
            for: configurations.current
        )
        let removed = await cache.removeCachedRealm(
            for: configurations.current
        )
        XCTAssertEqual(successor, ["replacement"])
        XCTAssertTrue(removed)
    }

    func testPendingWaiterCannotRetainRealmAfterScopedEviction() async throws {
        let configurations = try diskConfigurations()
        let barrier = RealmOpenFenceBarrier(
            suspendWaiterReturn: true
        )
        defer { Task { await barrier.releaseAll() } }
        let cache = RealmBackgroundActor {
            await barrier.observe($0)
        }

        let owner = Task {
            try await cache.openFenceIdentifiers(
                for: configurations.current
            )
        }
        await fulfillment(
            of: [barrier.publicationObserved],
            timeout: 5
        )
        let waiter = Task {
            try await cache.openFenceIdentifiers(
                for: configurations.current
            )
        }
        await fulfillment(of: [barrier.joinObserved], timeout: 5)
        await barrier.releasePublication()
        _ = try await owner.value
        await fulfillment(
            of: [barrier.waiterReturnObserved],
            timeout: 5
        )

        let removed = await cache.removeCachedRealm(
            for: configurations.current
        )
        XCTAssertTrue(removed)
        await barrier.releaseWaiter()

        do {
            _ = try await waiter.value
            XCTFail("A completed pending task retained an evicted Realm")
        } catch RealmBackgroundActorError.cachedRealmEvictedDuringOpen {
        }
    }

    func testDefaultProtocolOpenerRejectsReplacementAcrossSuspendedCacheLookup() async throws {
        let configurations = try diskConfigurations()
        let fixtureActor = RealmBackgroundActor()
        try await fixtureActor.createOpenFenceFixture(
            for: configurations.current,
            identifier: "original"
        )
        try await fixtureActor.createOpenFenceFixture(
            for: configurations.replacement,
            identifier: "replacement"
        )

        let cache = RealmOpenFenceSuspendedDefaultCache()
        defer { Task { await cache.releasePublication() } }
        let owner = Task {
            try await cache.identifiers(
                for: configurations.current
            )
        }
        await fulfillment(
            of: [cache.publicationObserved],
            timeout: 5
        )

        try replaceFile(
            current: configurations.current,
            replacement: configurations.replacement
        )
        await cache.releasePublication()

        await assertFileChanged(owner)
        let rejectedCacheCount = await cache.cachedRealmCount()
        let successor = try await cache.identifiers(
            for: configurations.current
        )
        XCTAssertEqual(rejectedCacheCount, 0)
        XCTAssertEqual(successor, ["replacement"])
    }

    func testExistingCacheProbeRejectsReplacementAcrossSuspendedLookup() async throws {
        let configurations = try diskConfigurations()
        let fixtureActor = RealmBackgroundActor()
        try await fixtureActor.createOpenFenceFixture(
            for: configurations.current,
            identifier: "original"
        )
        try await fixtureActor.createOpenFenceFixture(
            for: configurations.replacement,
            identifier: "replacement"
        )

        // The default opener performs two lookups. Suspend the subsequent
        // existing-only probe after its original-file key has been captured.
        let cache = RealmOpenFenceSuspendedDefaultCache(suspendAtLookup: 3)
        defer { Task { await cache.releasePublication() } }
        let original = try await cache.identifiers(for: configurations.current)
        XCTAssertEqual(original, ["original"])
        let probe = Task {
            await cache.existingIdentifiers(for: configurations.current)
        }
        await fulfillment(of: [cache.publicationObserved], timeout: 5)
        // Realm's native coordinator is shared by path while any handle is
        // alive. Retire the cache's reference before replacing the file. The
        // suspended probe still owns its captured handle and must reject it;
        // only after that probe settles may a new open observe the successor.
        let retired = await cache.releaseCachedRealm(for: configurations.current)
        XCTAssertTrue(retired)
        try replaceFile(
            current: configurations.current,
            replacement: configurations.replacement
        )
        await cache.releasePublication()

        let staleResult = await probe.value
        XCTAssertNil(staleResult)
        let successor = try await cache.identifiers(for: configurations.current)
        XCTAssertEqual(successor, ["replacement"])
    }

    func testCancelledWriteAfterSuspendedOpenCannotMutate() async throws {
        let configurations = try diskConfigurations()
        let barrier = RealmOpenFenceBarrier()
        defer { Task { await barrier.releaseAll() } }
        let cache = RealmBackgroundActor { await barrier.observe($0) }
        let owner = Task { () -> Bool in
            do {
                try await cache.write(configuration: configurations.current) { realm in
                    let object = RealmOpenFenceObject()
                    object.id = "must-not-be-written"
                    realm.add(object)
                }
                return false
            } catch is CancellationError {
                return true
            } catch {
                return false
            }
        }
        await fulfillment(of: [barrier.publicationObserved], timeout: 5)
        owner.cancel()
        await barrier.releasePublication()
        let rejected = await owner.value
        let identifiers = try await cache.openFenceIdentifiers(for: configurations.current)
        let removed = await cache.removeCachedRealm(for: configurations.current)
        XCTAssertTrue(rejected)
        XCTAssertEqual(identifiers, [])
        XCTAssertTrue(removed)
    }

    func testActiveVersionLimitParticipatesInConfigurationIdentity() async {
        let cache = RealmOpenFenceSpecializedCache()
        var baseline = Realm.Configuration()
        baseline.inMemoryIdentifier =
            "active-version-key-\(UUID().uuidString)"
        baseline.objectTypes = [RealmOpenFenceObject.self]
        var limited = baseline
        limited.maximumNumberOfActiveVersions = 10

        let baselineKey = await cache.realmCacheKey(for: baseline)
        let limitedKey = await cache.realmCacheKey(for: limited)
        XCTAssertNotEqual(baselineKey, limitedKey)
    }
}


@objc(RealmSwiftGapsAdmissionEmptyObject)
private final class RealmAdmissionEmptyObject: Object, @unchecked Sendable {
    override class func shouldIncludeInDefaultSchema() -> Bool { false }
    @Persisted var value = 0
}

private extension RealmBackgroundActor {
    func cohortHandleIdentity(_ configuration: Realm.Configuration) async throws -> String {
        let realm = try await cachedRealm(for: configuration)
        return String(describing: ObjectIdentifier(ObjectiveCSupport.convert(object: realm)))
    }

    func cohortInsert(_ configuration: Realm.Configuration, identifier: String) async throws {
        let realm = try await cachedRealm(for: configuration)
        try await realm.asyncWrite {
            let object = RealmOpenFenceObject()
            object.id = identifier
            realm.add(object, update: .modified)
        }
    }

    func cohortFacts(_ configuration: Realm.Configuration) async throws -> ([String], Int) {
        let realm = try await cachedRealm(for: configuration)
        await realm.asyncRefresh()
        return (realm.objects(RealmOpenFenceObject.self).map(\.id).sorted(),
                realm.objects(RealmAdmissionEmptyObject.self).count)
    }

    func cohortReleaseAll() { cachedRealms.removeAll() }
}

extension RealmOpenFencingPortTests {
    private func cohortConfiguration() throws -> Realm.Configuration {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("realm-session-cache-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var configuration = Realm.Configuration(fileURL: directory.appendingPathComponent("target.realm"))
        configuration.objectTypes = [RealmAdmissionEmptyObject.self, RealmOpenFenceObject.self]
        configuration.sessionAdmission = try Realm.SessionAdmission(
            identifier: "actor-cache-cohort/v1", emptyObjectTypes: [RealmAdmissionEmptyObject.self])
        return configuration
    }

    private func incompatibleCohortConfigurations(_ configuration: Realm.Configuration) throws -> [Realm.Configuration] {
        var generic = configuration
        generic.sessionAdmission = nil
        var different = configuration
        different.sessionAdmission = try Realm.SessionAdmission(
            identifier: "different-actor-cache-cohort/v1", emptyObjectTypes: [RealmAdmissionEmptyObject.self])
        return [generic, different]
    }

    func testPendingOpenJoinsOnlyEquivalentActualCohort() async throws {
        let configuration = try cohortConfiguration()
        let barrier = RealmOpenFenceBarrier()
        let owner = RealmBackgroundActor(openObserver: { await barrier.observe($0) })
        let first = Task { try await owner.cohortHandleIdentity(configuration) }
        await fulfillment(of: [barrier.publicationObserved], timeout: 5)
        var equivalent = configuration
        equivalent.sessionAdmission = try Realm.SessionAdmission(
            identifier: "actor-cache-cohort/v1", emptyObjectTypes: [RealmAdmissionEmptyObject.self])
        let matching = Task { try await owner.cohortHandleIdentity(equivalent) }
        await fulfillment(of: [barrier.joinObserved], timeout: 5)
        let finished = (0..<2).map { XCTestExpectation(description: "incompatible pending cohort \($0) finished") }
        let incompatible = try incompatibleCohortConfigurations(configuration)
        let rejected = incompatible.enumerated().map { index, config in
            Task { () -> Bool in
                defer { finished[index].fulfill() }
                do { _ = try await owner.cohortHandleIdentity(config); return false }
                catch {
                    return (error as NSError).domain == "io.realm.session-admission"
                        && (error as NSError).code == 1
                }
            }
        }
        // Wrong cache coalescing would wait behind the blocked compatible open.
        // Bound that observation, then always release and join every task.
        await fulfillment(of: finished, timeout: 5)
        await barrier.releaseAll()
        let originalIdentity = try await first.value
        let equivalentIdentity = try await matching.value
        XCTAssertEqual(originalIdentity, equivalentIdentity)
        for task in rejected { let denied = await task.value; XCTAssertTrue(denied) }
        let openCount = await barrier.count(.openedBeforePublication)
        let joins = await barrier.count(.joinedPendingOpen)
        XCTAssertEqual(openCount, 1)
        XCTAssertEqual(joins, 1)
        try await owner.cohortInsert(configuration, identifier: "shared")
        let facts = try await owner.cohortFacts(configuration)
        XCTAssertEqual(facts.0, ["shared"])
        XCTAssertEqual(facts.1, 0)
        await owner.cohortReleaseAll()
    }

    func testCompletedOpenCannotLendActualDBToNilOrDifferentContract() async throws {
        let configuration = try cohortConfiguration()
        let owner = RealmBackgroundActor()
        let original = try await owner.cohortHandleIdentity(configuration)
        for config in try incompatibleCohortConfigurations(configuration) {
            do {
                _ = try await owner.cohortHandleIdentity(config)
                XCTFail("Completed cache lent an admitted DB to an incompatible cohort")
            } catch {
                XCTAssertEqual((error as NSError).domain, "io.realm.session-admission")
                XCTAssertEqual((error as NSError).code, 1)
            }
        }
        let repeated = try await owner.cohortHandleIdentity(configuration)
        XCTAssertEqual(repeated, original)
        try await owner.cohortInsert(configuration, identifier: "still-writable")
        let facts = try await owner.cohortFacts(configuration)
        XCTAssertEqual(facts.0, ["still-writable"])
        XCTAssertEqual(facts.1, 0)
        await owner.cohortReleaseAll()
    }

    func testTwoActualActorCohortsRemainConcurrentAndGenericEntersAfterRelease() async throws {
        let configuration = try cohortConfiguration()
        let app = RealmBackgroundActor()
        let share = RealmBackgroundActor()
        async let appOpen = app.cohortHandleIdentity(configuration)
        async let shareOpen = share.cohortHandleIdentity(configuration)
        _ = try await (appOpen, shareOpen)
        try await app.cohortInsert(configuration, identifier: "app")
        try await share.cohortInsert(configuration, identifier: "share")
        let appFacts = try await app.cohortFacts(configuration)
        let shareFacts = try await share.cohortFacts(configuration)
        XCTAssertEqual(appFacts.0, ["app", "share"])
        XCTAssertEqual(shareFacts.0, appFacts.0)
        XCTAssertEqual(appFacts.1, 0)
        XCTAssertEqual(shareFacts.1, 0)
        await app.cohortReleaseAll()
        var generic = configuration
        generic.sessionAdmission = nil
        let next = RealmBackgroundActor()
        do { _ = try await next.cohortHandleIdentity(generic); XCTFail("Share DB must retain the fence") }
        catch { XCTAssertEqual((error as NSError).domain, "io.realm.session-admission") }
        await share.cohortReleaseAll()
        _ = try await next.cohortHandleIdentity(generic)
        // A retained generic DB cannot be relabelled as admitted either.
        do { _ = try await next.cohortHandleIdentity(configuration); XCTFail("Generic DB was relabelled") }
        catch { XCTAssertEqual((error as NSError).domain, "io.realm.session-admission") }
        await next.cohortReleaseAll()
        _ = try await app.cohortHandleIdentity(configuration)
        await app.cohortReleaseAll()
    }
}

#endif
