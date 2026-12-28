import XCTest
import RealmSwift
@testable import RealmSwiftGaps

private actor TestRealmCache: CachedRealmsActor {
    private var realms = [String: Realm]()

    func getCachedRealm(key: String) async -> Realm? { realms[key] }
    func setCachedRealm(_ realm: Realm, key: String) async { realms[key] = realm }
}

private actor SpecializedRealmCache: CachedRealmsActor {
    private var realms = [String: Realm]()
    private(set) var openCount = 0

    func getCachedRealm(key: String) async -> Realm? { realms[key] }
    func setCachedRealm(_ realm: Realm, key: String) async { realms[key] = realm }

    func cachedRealm(for configuration: Realm.Configuration) async throws -> Realm {
        openCount += 1
        return try await Realm(configuration: configuration, actor: self)
    }
}

private actor SuspendedDefaultRealmCache: CachedRealmsActor {
    nonisolated let publicationObserved = XCTestExpectation(description: "Default opener reached publication")
    private var realms = [String: Realm]()
    private var lookupCount = 0
    private var publicationContinuation: CheckedContinuation<Void, Never>?
    private var released = false

    func getCachedRealm(key: String) async -> Realm? {
        lookupCount += 1
        if lookupCount == 2, !released {
            publicationObserved.fulfill()
            await withCheckedContinuation { publicationContinuation = $0 }
        }
        return realms[key]
    }

    func setCachedRealm(_ realm: Realm, key: String) async { realms[key] = realm }

    func releasePublication() {
        released = true
        publicationContinuation?.resume()
        publicationContinuation = nil
    }

    func cachedObjectIdentifiers(for configuration: Realm.Configuration) async throws -> [String] {
        let realm = try await cachedRealm(for: configuration)
        return realm.objects(FirstCachedRealmObject.self).map(\.id).sorted()
    }

    func cachedRealmCount() -> Int { realms.count }
}

private extension CachedRealmsActor where Self: Actor {
    // Mirrors readerRealm/sharedRealm, which invoke the opener from another
    // constrained protocol extension rather than on a concrete actor type.
    func realmThroughConvenienceAccessor(
        for configuration: Realm.Configuration
    ) async throws -> Realm {
        try await cachedRealm(for: configuration)
    }
}

@objc(GapsIntegerIdentityFixture)
private final class IntegerIdentityFixture: Object {
    @Persisted(primaryKey: true) var id: Int64 = 0
    override class func shouldIncludeInDefaultSchema() -> Bool { false }
}

@objc(GapsObjectIdentifierFixture)
private final class ObjectIdentifierFixture: Object {
    @Persisted(primaryKey: true) var id = ObjectId.generate()
    override class func shouldIncludeInDefaultSchema() -> Bool { false }
}

final class FirstCachedRealmObject: Object {
    @Persisted(primaryKey: true) var id = ""
    @Persisted var value = 0
}

final class SecondCachedRealmObject: Object {
    @Persisted(primaryKey: true) var id = ""
}

#if DEBUG
private final class RealmWriteLifecycleRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = [String]()

    func append(_ event: String) { lock.withLock { storage.append(event) } }
    var events: [String] { lock.withLock { storage } }
}
#endif

#if DEBUG
private actor RealmOpenBarrier {
    nonisolated let publicationObserved = XCTestExpectation(description: "Realm open reached publication")
    nonisolated let joinObserved = XCTestExpectation(description: "Caller joined pending open")
    nonisolated let waiterReturnObserved = XCTestExpectation(description: "Waiter resolved pending open")
    private let suspendPublication: Bool
    private let suspendWaiterReturn: Bool
    private var eventCounts = [RealmCacheOpenEvent: Int]()
    private var releasedEvents = Set<RealmCacheOpenEvent>()
    private var suspensions = [RealmCacheOpenEvent: [CheckedContinuation<Void, Never>]]()

    init(suspendPublication: Bool = true, suspendWaiterReturn: Bool = false) {
        self.suspendPublication = suspendPublication
        self.suspendWaiterReturn = suspendWaiterReturn
    }

    func observe(_ event: RealmCacheOpenEvent) async {
        eventCounts[event, default: 0] += 1
        if eventCounts[event] == 1 {
            switch event {
            case .openedBeforePublication: publicationObserved.fulfill()
            case .joinedPendingOpen: joinObserved.fulfill()
            case .waiterResolvedPendingOpen: waiterReturnObserved.fulfill()
            }
        }
        guard !releasedEvents.contains(event) else { return }
        switch event {
        case .openedBeforePublication where suspendPublication:
            await withCheckedContinuation { suspensions[event, default: []].append($0) }
        case .waiterResolvedPendingOpen where suspendWaiterReturn:
            await withCheckedContinuation { suspensions[event, default: []].append($0) }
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

    private func release(_ event: RealmCacheOpenEvent) {
        releasedEvents.insert(event)
        for continuation in suspensions.removeValue(forKey: event) ?? [] {
            continuation.resume()
        }
    }

    func count(_ event: RealmCacheOpenEvent) -> Int { eventCounts[event, default: 0] }
}
#endif

private extension RealmBackgroundActor {
    // Read values on the owning actor; tests never carry a live Realm through Task results.
    func cachedObjectIdentifiers(for configuration: Realm.Configuration) async throws -> [String] {
        let realm = try await cachedRealm(for: configuration)
        return realm.objects(FirstCachedRealmObject.self).map(\.id).sorted()
    }

    func createFixture(for configuration: Realm.Configuration, identifier: String) async throws {
        let realm = try await Realm(configuration: configuration, actor: self)
        let object = FirstCachedRealmObject()
        object.id = identifier
        try realm.write { realm.add(object) }
        realm.invalidate()
    }

    func cachedRealmCount() -> Int { cachedRealms.count }

    func tryEvictionDuringWrite(for configuration: Realm.Configuration) async throws -> Bool {
        let realm = try await cachedRealm(for: configuration)
        try realm.beginWrite()
        defer { realm.cancelWrite() }
        return removeCachedRealm(for: configuration)
    }
}


private actor WriteTransactionBarrier {
    nonisolated let entered = XCTestExpectation(description: "Owner transaction entered")
    private var released = false
    private var continuation: CheckedContinuation<Void, Never>?

    func hold() async {
        entered.fulfill()
        guard !released else { return }
        await withCheckedContinuation { continuation = $0 }
    }

    func release() {
        released = true
        continuation?.resume()
        continuation = nil
    }
}

private enum IndependentWriterEntryPoint: Equatable, Sendable {
    case actorConfiguration, actorReference
    case asynchronousConfiguration, asynchronousReference, asynchronousReferences
    case scheduledConfiguration, scheduledReference
}

@RealmBackgroundActor
private final class IndependentWriteProbe {
    private(set) var submitted = false
    private(set) var executed = false
    private(set) var settled = false
    private var scheduledWrite: Task<Void, Error>?

    func ownScheduledWrite(_ task: Task<Void, Error>) { scheduledWrite = task }

    func cancelScheduledWrite() { scheduledWrite?.cancel() }

    func joinScheduledWrite() async throws {
        try await scheduledWrite?.value
    }

    func mutate(_ object: FirstCachedRealmObject) {
        executed = true
        object.value = 1
    }

    func mutateFirstObject(in realm: Realm) {
        guard let object = realm.object(ofType: FirstCachedRealmObject.self, forPrimaryKey: "first") else {
            executed = true
            XCTFail("Independent writer fixture is missing its seeded object")
            return
        }
        mutate(object)
    }

    func markSettled() { settled = true }
    func markSubmitted() { submitted = true }
    var completedBeforeRelease: Bool { executed || settled }
}

private extension RealmBackgroundActor {
    func seedWriteBoundaryFixture(
        for configuration: Realm.Configuration
    ) async throws -> [ThreadSafeReference<FirstCachedRealmObject>] {
        let realm = try await cachedRealm(for: configuration)
        try await realm.asyncWrite {
            for identifier in ["first", "second"] {
                let object = FirstCachedRealmObject()
                object.id = identifier
                realm.add(object)
            }
        }
        return realm.objects(FirstCachedRealmObject.self).sorted(byKeyPath: "id")
            .map { ThreadSafeReference(to: $0) }
    }

    func holdCancelledTransaction(
        for configuration: Realm.Configuration,
        barrier: WriteTransactionBarrier
    ) async throws {
        let realm = try await cachedRealm(for: configuration)
        try realm.beginWrite()
        defer { realm.cancelWrite() }
        let object = FirstCachedRealmObject()
        object.id = "cancelled-owner"
        realm.add(object)
        await barrier.hold()
    }

    func holdTransactionAndObserveOwnership(
        for configuration: Realm.Configuration,
        barrier: WriteTransactionBarrier
    ) async throws -> Bool {
        let realm = try await cachedRealm(for: configuration)
        try realm.beginWrite()
        let object = FirstCachedRealmObject()
        object.id = "cancelled-owner"
        realm.add(object)
        await barrier.hold()
        let stillOwnsTransaction = realm.isInWriteTransaction
        // Preserve the original failure if a queued caller aborts this owner;
        // unconditional cancellation would raise a second Realm exception.
        if stillOwnsTransaction { realm.cancelWrite() }
        return stillOwnsTransaction
    }

    func waitForIndependentWriteSubmission(
        probe: IndependentWriteProbe,
        observed: XCTestExpectation
    ) async throws -> Bool {
        // Wait for observable admission or premature execution, rather than
        // assuming Task scheduling order or using a negative timed expectation.
        // The task-local hook enqueues markSubmitted on this shared actor just
        // before the helper calls the actor-isolated SDK asyncWrite. The SDK
        // queues synchronously before suspending, so that observation turn
        // cannot run until submission. Its async-status flag instead describes
        // the current transaction and stays false for our synchronous owner.
        while true {
            try Task.checkCancellation()
            let completedBeforeRelease = await probe.completedBeforeRelease
            if await probe.submitted || completedBeforeRelease {
                observed.fulfill()
                return completedBeforeRelease
            }
            await Task.yield()
        }
    }

    func committedWriteBoundaryValues(for configuration: Realm.Configuration) async throws -> [String: Int] {
        let realm = try await cachedRealm(for: configuration)
        // Queue a successor transaction to join scheduled helpers through their
        // commit boundary, including the fire-and-forget entry points.
        try await realm.asyncWrite { }
        return Dictionary(uniqueKeysWithValues:
            realm.objects(FirstCachedRealmObject.self).map { ($0.id, $0.value) }
        )
    }
}

// Supported SDK use: this queue opens and owns a thread-confined Realm, and
// performs its entire synchronous write without a Task or suspension. Only
// configuration, result values, and synchronization primitives leave the queue.
private final class ExternalSynchronousWriter: @unchecked Sendable {
    let entered = XCTestExpectation(description: "External synchronous owner holds write")
    private let queue = DispatchQueue(label: "RealmSwiftGapsTests.external-owner", autoreleaseFrequency: .workItem)
    private let releaseSemaphore = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var released = false
    private var held = false
    private var outcome: Result<[String: Int], Error>?
    private var submissionObservation: Task<Void, Never>?

    func start(configuration: Realm.Configuration) {
        queue.async {
            let result = Result { () throws -> [String: Int] in
                let realm = try Realm(configuration: configuration)
                try realm.write {
                    let owner = FirstCachedRealmObject()
                    owner.id = "external-synchronous-owner"
                    owner.value = 77
                    realm.add(owner)
                    self.lock.lock()
                    self.held = true
                    self.lock.unlock()
                    self.entered.fulfill()
                    // Guaranteed asynchronous XCTest teardown always signals
                    // this task-owned semaphore, including assertion failures.
                    self.releaseSemaphore.wait()
                }
                return Dictionary(uniqueKeysWithValues:
                    realm.objects(FirstCachedRealmObject.self).map { ($0.id, $0.value) }
                )
            }
            self.lock.lock()
            self.held = false
            self.outcome = result
            self.lock.unlock()
        }
    }

    var isHeld: Bool {
        lock.lock()
        defer { lock.unlock() }
        return held
    }

    func release() {
        lock.lock()
        let shouldSignal = !released
        released = true
        lock.unlock()
        if shouldSignal { releaseSemaphore.signal() }
    }

    func retainSubmissionObservation(_ task: Task<Void, Never>) {
        lock.lock()
        submissionObservation = task
        lock.unlock()
    }

    private func observationTask() -> Task<Void, Never>? {
        lock.lock()
        defer { lock.unlock() }
        return submissionObservation
    }

    func joinObservation() async { await observationTask()?.value }

    func join() async -> Result<[String: Int], Error> {
        // A continuation queued after the writer joins all of its queue work.
        // The queue-local Realm has already left scope before this returns.
        await withCheckedContinuation { continuation in
            queue.async {
                self.lock.lock()
                let result = self.outcome!
                self.lock.unlock()
                continuation.resume(returning: result)
            }
        }
    }
}

private extension RealmBackgroundActor {
    func readWriteBoundaryValues(for configuration: Realm.Configuration) async throws -> [String: Int] {
        let realm = try await cachedRealm(for: configuration)
        realm.refresh()
        return Dictionary(uniqueKeysWithValues:
            realm.objects(FirstCachedRealmObject.self).map { ($0.id, $0.value) }
        )
    }
}

private enum WriterTaskContext {
    @TaskLocal static var identifier = "unset"
}

// A separate actor exercises the public Realm primitive without routing through
// the shared background actor. Its generic result intentionally is not Sendable.
private final class OwnedWriteResult {
    let object: FirstCachedRealmObject
    init(object: FirstCachedRealmObject) { self.object = object }
}

private actor IndependentRealmWriteOwner {
    private var operationCount = 0

    func writeReturningOwnedValue(for configuration: Realm.Configuration) async throws
        -> (value: Int, taskPreserved: Bool, context: String, priorityPreserved: Bool, operationCount: Int) {
        let realm = try await Realm(configuration: configuration, actor: self)
        let callerIdentity = withUnsafeCurrentTask { $0?.hashValue }
        let callerPriority = Task.currentPriority
        let result: OwnedWriteResult = try await realm.asyncWritePreservingOwnership {
            self.operationCount += 1
            XCTAssertEqual(withUnsafeCurrentTask { $0?.hashValue }, callerIdentity)
            XCTAssertEqual(Task.currentPriority, callerPriority)
            XCTAssertEqual(WriterTaskContext.identifier, "independent-owner")
            let object = FirstCachedRealmObject()
            object.id = "generic-result"
            object.value = 42
            realm.add(object)
            return OwnedWriteResult(object: object)
        }
        return (
            result.object.value,
            withUnsafeCurrentTask { $0?.hashValue } == callerIdentity,
            WriterTaskContext.identifier,
            Task.currentPriority == callerPriority,
            operationCount
        )
    }

    func commitThenCancelFromOwnedOperation(for configuration: Realm.Configuration) async throws -> Int {
        let realm = try await Realm(configuration: configuration, actor: self)
        let result = try await realm.asyncWritePreservingOwnership {
            let object = FirstCachedRealmObject()
            object.id = "committed-before-cancellation"
            object.value = 73
            realm.add(object)
            try realm.commitWrite()
            withUnsafeCurrentTask { $0?.cancel() }
            return object.value
        }
        XCTAssertFalse(realm.isInWriteTransaction)
        XCTAssertEqual(realm.object(ofType: FirstCachedRealmObject.self,
            forPrimaryKey: "committed-before-cancellation")?.value, 73)
        return result
    }

    func commitThenNotificationStartsSuccessor(
        for configuration: Realm.Configuration
    ) async throws -> (
        result: Int,
        notificationOpenedSuccessor: Bool,
        successorWasOpen: Bool,
        originalValue: Int?,
        provisionalSuccessorValue: Int?,
        committedSuccessorValue: Int?
    ) {
        let realm = try await Realm(configuration: configuration, actor: self)
        var armSuccessor = false
        var notificationOpenedSuccessor = false
        var notificationError: (any Error)?
        let token = realm.observe { notification, observedRealm in
            guard notification == .didChange, armSuccessor,
                  !notificationOpenedSuccessor else { return }
            armSuccessor = false
            do {
                try observedRealm.beginWrite()
                let successor = FirstCachedRealmObject()
                successor.id = "notification-successor"
                successor.value = 88
                observedRealm.add(successor)
                notificationOpenedSuccessor = true
            } catch {
                notificationError = error
            }
        }
        defer {
            token.invalidate()
            if realm.isInWriteTransaction { realm.cancelWrite() }
        }

        let result = try await realm.asyncWritePreservingOwnership {
            let committed = FirstCachedRealmObject()
            committed.id = "committed-before-notification-successor"
            committed.value = 87
            realm.add(committed)
            armSuccessor = true
            try realm.commitWrite()
            return committed.value
        }
        if let notificationError { throw notificationError }

        let successorWasOpen = realm.isInWriteTransaction
        let originalValue = realm.object(
            ofType: FirstCachedRealmObject.self,
            forPrimaryKey: "committed-before-notification-successor"
        )?.value
        let provisionalSuccessorValue = realm.object(
            ofType: FirstCachedRealmObject.self,
            forPrimaryKey: "notification-successor"
        )?.value
        if realm.isInWriteTransaction { realm.cancelWrite() }
        let committedSuccessorValue = realm.object(
            ofType: FirstCachedRealmObject.self,
            forPrimaryKey: "notification-successor"
        )?.value

        return (
            result,
            notificationOpenedSuccessor,
            successorWasOpen,
            originalValue,
            provisionalSuccessorValue,
            committedSuccessorValue
        )
    }

    func cancelFromOwnedOperation(for configuration: Realm.Configuration) async throws -> Bool {
        let realm = try await Realm(configuration: configuration, actor: self)
        do {
            try await realm.asyncWritePreservingOwnership {
                self.operationCount += 1
                XCTAssertEqual(WriterTaskContext.identifier, "independent-cancellation")
                let object = FirstCachedRealmObject()
                object.id = "rolled-back"
                realm.add(object)
                withUnsafeCurrentTask { $0?.cancel() }
                XCTAssertTrue(Task.isCancelled)
                // The primitive itself checks after the operation returns.
            }
            XCTFail("Cancellation in the original task must roll back and throw")
        } catch is CancellationError {
            return realm.object(ofType: FirstCachedRealmObject.self, forPrimaryKey: "rolled-back") == nil
        }
        return false
    }
}

final class RealmSwiftGapsTests: XCTestCase {

    func test_publicOwnedWrite_nonBackgroundActorReturnsGenericResultAndPreservesTaskContext() async throws {
        let owner = IndependentRealmWriteOwner()
        let configuration = Realm.Configuration(
            inMemoryIdentifier: UUID().uuidString,
            objectTypes: [FirstCachedRealmObject.self]
        )
        let report = try await WriterTaskContext.$identifier.withValue("independent-owner") {
            try await owner.writeReturningOwnedValue(for: configuration)
        }
        XCTAssertEqual(report.value, 42)
        XCTAssertTrue(report.taskPreserved)
        XCTAssertEqual(report.context, "independent-owner")
        XCTAssertTrue(report.priorityPreserved)
        XCTAssertEqual(report.operationCount, 1)
    }

    func test_publicOwnedWrite_nonBackgroundActorCancelsOriginalTaskAndRollsBack() async throws {
        let owner = IndependentRealmWriteOwner()
        let configuration = Realm.Configuration(
            inMemoryIdentifier: UUID().uuidString,
            objectTypes: [FirstCachedRealmObject.self]
        )
        let caller = Task {
            try await WriterTaskContext.$identifier.withValue("independent-cancellation") {
                try await owner.cancelFromOwnedOperation(for: configuration)
            }
        }
        let rolledBack = try await caller.value
        XCTAssertTrue(rolledBack)
        XCTAssertTrue(caller.isCancelled)
    }

    func test_publicOwnedWrite_synchronousCommitRetainsResultAfterCallerCancellation() async throws {
        let owner = IndependentRealmWriteOwner()
        let configuration = Realm.Configuration(
            inMemoryIdentifier: UUID().uuidString,
            objectTypes: [FirstCachedRealmObject.self]
        )
        let caller = Task { try await owner.commitThenCancelFromOwnedOperation(for: configuration) }
        let value = try await caller.value
        XCTAssertEqual(value, 73)
        XCTAssertTrue(caller.isCancelled)
    }

#if DEBUG
    @RealmBackgroundActor
    func test_ownedWriteLifecycleObservationTracksRealRealmCommit() async throws {
        let configuration = Realm.Configuration(
            inMemoryIdentifier: UUID().uuidString,
            objectTypes: [FirstCachedRealmObject.self]
        )
        let realm = try await Realm(configuration: configuration, actor: RealmBackgroundActor.shared)
        let recorder = RealmWriteLifecycleRecorder()
        let value = try await RealmWriteLifecycleObservation.$didAdmit.withValue({
            recorder.append("admitted")
        }) {
            try await RealmWriteLifecycleObservation.$didStartBody.withValue({
                recorder.append("body")
            }) {
                try await RealmWriteLifecycleObservation.$didSubmitCommit.withValue({
                    recorder.append("commit-submitted")
                }) {
                    try await RealmWriteLifecycleObservation.$didSettle.withValue({
                        recorder.append("settled")
                    }) {
                        try await realm.asyncWritePreservingOwnership {
                            let object = FirstCachedRealmObject()
                            object.id = "lifecycle-observed"
                            object.value = 17
                            realm.add(object)
                            return object.value
                        }
                    }
                }
            }
        }

        XCTAssertEqual(value, 17)
        XCTAssertEqual(realm.object(
            ofType: FirstCachedRealmObject.self,
            forPrimaryKey: "lifecycle-observed"
        )?.value, 17)
        XCTAssertEqual(recorder.events, ["admitted", "body", "commit-submitted", "settled"])
    }
#endif

    func test_publicOwnedWrite_synchronousCommitPreservesNotificationSuccessorTransaction() async throws {
        let owner = IndependentRealmWriteOwner()
        let configuration = Realm.Configuration(
            inMemoryIdentifier: UUID().uuidString,
            objectTypes: [FirstCachedRealmObject.self]
        )
        let report = try await owner.commitThenNotificationStartsSuccessor(
            for: configuration
        )

        XCTAssertEqual(report.result, 87)
        XCTAssertTrue(
            report.notificationOpenedSuccessor,
            "The local commit must deliver the did-change callback used by this ownership regression"
        )
        XCTAssertTrue(
            report.successorWasOpen,
            "The owned-write helper must not commit or cancel a transaction opened by the commit notification"
        )
        XCTAssertEqual(report.originalValue, 87)
        XCTAssertEqual(report.provisionalSuccessorValue, 88)
        XCTAssertNil(
            report.committedSuccessorValue,
            "Cancelling the notification-owned successor after the helper returns must remove only its provisional write"
        )
    }

    @RealmBackgroundActor
    func test_queuedCancellation_preservesCachedOwnerAndAllowsSuccessor() async throws {
        let configuration = try diskConfigurations().current
        let actor = RealmBackgroundActor.shared
        _ = try await actor.seedWriteBoundaryFixture(for: configuration)
        let realm = try await actor.cachedRealm(for: configuration)
        let ownerGate = WriteTransactionBarrier()
        let owner = Task { @RealmBackgroundActor in
            try realm.beginWrite()
            defer { if realm.isInWriteTransaction { realm.cancelWrite() } }
            let object = FirstCachedRealmObject()
            object.id = "cancelled-owner"
            realm.add(object)
            await ownerGate.hold()
        }
        addTeardownBlock { @RealmBackgroundActor in
            await ownerGate.release()
            _ = await owner.result
            _ = await actor.removeCachedRealm(for: configuration)
        }
        await fulfillment(of: [ownerGate.entered], timeout: 5)
        let probe = IndependentWriteProbe()
        let submitted = XCTestExpectation(description: "Queued caller submitted")
        let settled = XCTestExpectation(description: "Queued cancellation settled")
        let caller = Task { @RealmBackgroundActor in
            defer { settled.fulfill() }
            try await RealmWriteSubmissionObservation.$willSubmit.withValue({
                Task { @RealmBackgroundActor in submitted.fulfill() }
            }) {
                try await actor.write(configuration: configuration) { realm in
                    probe.mutateFirstObject(in: realm)
                }
            }
        }
        addTeardownBlock {
            caller.cancel()
            await ownerGate.release()
            _ = await caller.result
        }
        await fulfillment(of: [submitted], timeout: 5)
        caller.cancel()
        await fulfillment(of: [settled], timeout: 5)
        XCTAssertTrue(realm.isInWriteTransaction)
        XCTAssertFalse(probe.executed)
        switch await caller.result {
        case .success: XCTFail("Queued cancellation must throw")
        case .failure(let error): XCTAssertTrue(error is CancellationError)
        }
        await ownerGate.release()
        try await owner.value
        try await actor.write(configuration: configuration) { realm in
            probe.mutateFirstObject(in: realm)
        }
        XCTAssertEqual(realm.object(ofType: FirstCachedRealmObject.self, forPrimaryKey: "first")?.value, 1)
        XCTAssertNil(realm.object(ofType: FirstCachedRealmObject.self, forPrimaryKey: "cancelled-owner"))
    }

    @RealmBackgroundActor
    func test_admittedOperation_preservesTaskLocalAndRollsBackThrownError() async throws {
        enum FixtureError: Error { case expected }
        let configuration = try diskConfigurations().current
        let actor = RealmBackgroundActor.shared
        _ = try await actor.seedWriteBoundaryFixture(for: configuration)
        addTeardownBlock { @RealmBackgroundActor in _ = await actor.removeCachedRealm(for: configuration) }
        do {
            try await WriterTaskContext.$identifier.withValue("structured-caller") {
                try await actor.write(configuration: configuration) { realm in
                    XCTAssertEqual(WriterTaskContext.identifier, "structured-caller")
                    XCTAssertFalse(Task.isCancelled)
                    realm.object(ofType: FirstCachedRealmObject.self, forPrimaryKey: "first")!.value = 12
                    throw FixtureError.expected
                }
            }
            XCTFail("Operation error must propagate")
        } catch FixtureError.expected { }
        let values = try await actor.readWriteBoundaryValues(for: configuration)
        XCTAssertEqual(values["first"], 0)
    }

    @RealmBackgroundActor
    func test_cancellationDuringOperation_rollsBackAndRetainsCallerContext() async throws {
        let configuration = try diskConfigurations().current
        let actor = RealmBackgroundActor.shared
        _ = try await actor.seedWriteBoundaryFixture(for: configuration)
        let probe = IndependentWriteProbe()
        let caller = Task { @RealmBackgroundActor in
            try await WriterTaskContext.$identifier.withValue("cancelled-caller") {
                try await actor.write(configuration: configuration) { realm in
                    probe.mutateFirstObject(in: realm)
                    probe.cancelScheduledWrite()
                    XCTAssertEqual(WriterTaskContext.identifier, "cancelled-caller")
                    XCTAssertTrue(Task.isCancelled)
                    try Task.checkCancellation()
                }
            }
        }
        probe.ownScheduledWrite(caller)
        addTeardownBlock { @RealmBackgroundActor in
            _ = await caller.result
            _ = await actor.removeCachedRealm(for: configuration)
        }
        switch await caller.result {
        case .success: XCTFail("Cancellation in operation must throw")
        case .failure(let error): XCTAssertTrue(error is CancellationError)
        }
        let values = try await actor.readWriteBoundaryValues(for: configuration)
        XCTAssertEqual(values["first"], 0)
    }

    @RealmBackgroundActor
    func test_cancellationAfterCommitSubmission_returnsDurableSuccess() async throws {
        let configuration = try diskConfigurations().current
        let actor = RealmBackgroundActor.shared
        _ = try await actor.seedWriteBoundaryFixture(for: configuration)
        let probe = IndependentWriteProbe()
        let caller = Task { @RealmBackgroundActor in
            try await RealmWriteCommitObservation.$didSubmit.withValue({
                withUnsafeCurrentTask { $0?.cancel() }
                XCTAssertTrue(Task.isCancelled)
            }) {
                try await actor.write(configuration: configuration) { realm in
                    probe.mutateFirstObject(in: realm)
                }
            }
        }
        probe.ownScheduledWrite(caller)
        addTeardownBlock { @RealmBackgroundActor in
            _ = await caller.result
            _ = await actor.removeCachedRealm(for: configuration)
        }
        try await caller.value
        XCTAssertTrue(caller.isCancelled)
        let removed = await actor.removeCachedRealm(for: configuration)
        XCTAssertTrue(removed)
        let reopened = try await actor.readWriteBoundaryValues(for: configuration)
        XCTAssertEqual(reopened["first"], 1)
    }

    func test_admissionSignal_cancellationBeforeAdmissionKeepsActualOwnership() async {
        let signal = RealmWriteAdmissionSignal()
        signal.cancel()
        await withCheckedContinuation { signal.wait($0) }
        signal.admit()
        XCTAssertTrue(signal.disarmAndTakeAdmission())
    }

    func test_admissionSignal_admissionBeforeCancellationRetainsOwnership() async {
        let signal = RealmWriteAdmissionSignal()
        signal.admit()
        signal.cancel()
        await withCheckedContinuation { signal.wait($0) }
        XCTAssertTrue(signal.disarmAndTakeAdmission())
    }

    func test_admissionSignal_disarmPreventsCancellationCompletionFromGrantingOwnership() async {
        let signal = RealmWriteAdmissionSignal()
        signal.cancel()
        await withCheckedContinuation { signal.wait($0) }
        XCTAssertFalse(signal.disarmAndTakeAdmission())
        signal.admit()
        XCTAssertFalse(signal.disarmAndTakeAdmission())
    }


    private func assertCancelledCallerBehindExternalSynchronousOwner(
        _ entryPoint: IndependentWriterEntryPoint,
        preCancelled: Bool = false
    ) async throws {
#if DEBUG
        try await RealmWriteExecutionProtection.$ignoreDefaultLeaseForTesting.withValue(true) {
            try await exerciseUnprotectedCancellation(entryPoint, preCancelled: preCancelled)
        }
#else
        try await exerciseUnprotectedCancellation(entryPoint, preCancelled: preCancelled)
#endif
    }

    private func exerciseUnprotectedCancellation(
        _ entryPoint: IndependentWriterEntryPoint, preCancelled: Bool
    ) async throws {
        let configuration = try diskConfigurations().current
        let actor = RealmBackgroundActor.shared
        let references = try await actor.seedWriteBoundaryFixture(for: configuration)
        let external = ExternalSynchronousWriter()
        // Install guaranteed release/join before dispatching the owner.
        addTeardownBlock { @RealmBackgroundActor in
            external.release()
            _ = await external.join()
            await external.joinObservation()
            _ = await actor.removeCachedRealm(for: configuration)
        }
        external.start(configuration: configuration)
        await fulfillment(of: [external.entered], timeout: 5)
        XCTAssertTrue(external.isHeld)

        let probe = await IndependentWriteProbe()
        let settled = XCTestExpectation(description: "Cancelled public helper settled")
        let start = WriteTransactionBarrier()
        let caller = Task { @RealmBackgroundActor in
            defer {
                probe.markSettled()
                settled.fulfill()
            }
            if preCancelled { await start.hold() }
            try await RealmWriteSubmissionObservation.$willSubmit.withValue({
                // Preserve the original task-scoped, non-suspending observer:
                // its actor turn runs after the SDK has queued the request.
                let observation = Task { @RealmBackgroundActor in probe.markSubmitted() }
                external.retainSubmissionObservation(observation)
            }) {
                switch entryPoint {
                case .actorConfiguration:
                    try await actor.write(configuration: configuration) { realm in
                        probe.mutateFirstObject(in: realm)
                    }
                case .actorReference:
                    try await actor.write(references[0], configuration: configuration) { _, object in
                        probe.mutate(object)
                    }
                case .asynchronousConfiguration:
                    try await Realm.asyncWrite(configuration: configuration) { realm in
                        probe.mutateFirstObject(in: realm)
                    }
                case .asynchronousReference:
                    try await Realm.asyncWrite(references[0], configuration: configuration) { _, object in
                        probe.mutate(object)
                    }
                case .asynchronousReferences:
                    try await Realm.asyncWrite(references, configuration: configuration) { _, object in
                        probe.mutate(object)
                    }
                case .scheduledConfiguration:
                    let task = Realm.writeAsync(configuration: configuration) { realm in
                        probe.mutateFirstObject(in: realm)
                    }
                    probe.ownScheduledWrite(task)
                    try await task.value
                case .scheduledReference:
                    let realm = try await actor.cachedRealm(for: configuration)
                    let object = try XCTUnwrap(realm.resolve(references[0]))
                    let task = Realm.writeAsync(object, configuration: configuration) { _, object in
                        probe.mutate(object)
                    }
                    probe.ownScheduledWrite(task)
                    try await task.value
                }
            }
        }
        var admission: Task<Bool, Error>?
        addTeardownBlock { @RealmBackgroundActor in
            external.release()
            await start.release()
            caller.cancel()
            probe.cancelScheduledWrite()
            _ = await external.join()
            _ = await caller.result
            await external.joinObservation()
            _ = await actor.removeCachedRealm(for: configuration)
        }
        if preCancelled {
            await fulfillment(of: [start.entered], timeout: 5)
            caller.cancel()
            await start.release()
        } else {
            let submitted = XCTestExpectation(description: "Public helper queued behind external owner")
            let waiter = Task {
                try await actor.waitForIndependentWriteSubmission(probe: probe, observed: submitted)
            }
            admission = waiter
            addTeardownBlock {
                external.release()
                waiter.cancel()
                _ = await waiter.result
            }
            await fulfillment(of: [submitted], timeout: 5)
            let didSubmit = await probe.submitted
            let didExecute = await probe.executed
            XCTAssertTrue(didSubmit)
            XCTAssertFalse(didExecute)
            switch entryPoint {
            case .scheduledConfiguration, .scheduledReference:
                // Cancelling the launcher would not cancel its unstructured
                // child; cancel the actual public returned scheduled Task.
                await probe.cancelScheduledWrite()
            default:
                caller.cancel()
            }
        }
        await fulfillment(of: [settled], timeout: 5)
        let didSettle = await probe.settled
        let didExecute = await probe.executed
        XCTAssertTrue(didSettle, "Cancellation must settle before external owner release")
        XCTAssertFalse(didExecute, "Cancelled caller must never enter its mutation callback")
        XCTAssertTrue(external.isHeld, "External owner must still hold its synchronous transaction")
        if preCancelled {
            let didSubmit = await probe.submitted
            XCTAssertFalse(didSubmit, "Pre-cancelled caller must not submit an SDK write")
        }
        let heldValues = try await actor.readWriteBoundaryValues(for: configuration)
        XCTAssertEqual(heldValues, ["first": 0, "second": 0])

        // Release before joining outcomes, even when a bounded expectation
        // failed, so a failing cancellation regression cannot strand a writer.
        external.release()
        let ownerOutcome = await external.join()
        admission?.cancel()
        _ = await admission?.result
        let callerOutcome = await caller.result
        await external.joinObservation()
        switch callerOutcome {
        case .success: XCTFail("Cancelled public helper must throw CancellationError")
        case .failure(let error): XCTAssertTrue(error is CancellationError, "Unexpected error: \(error)")
        }
        let expected = ["first": 0, "second": 0, "external-synchronous-owner": 77]
        XCTAssertEqual(try ownerOutcome.get(), expected)
        let removed = await actor.removeCachedRealm(for: configuration)
        XCTAssertTrue(removed)
        // The queue has joined and its Realm has left scope. Reopen the disk
        // Realm after cache eviction, then check both durable owner and no-op caller.
        let reopened = try await actor.readWriteBoundaryValues(for: configuration)
        XCTAssertEqual(reopened, expected)
        await actor.removeCachedRealm(for: configuration)
    }

    func test_actorConfigurationWrite_cancelledCallerSettlesBehindExternalSynchronousOwner() async throws {
        try await assertCancelledCallerBehindExternalSynchronousOwner(.actorConfiguration)
    }

    func test_actorReferenceWrite_cancelledCallerSettlesBehindExternalSynchronousOwner() async throws {
        try await assertCancelledCallerBehindExternalSynchronousOwner(.actorReference)
    }

    func test_staticConfigurationWrite_cancelledCallerSettlesBehindExternalSynchronousOwner() async throws {
        try await assertCancelledCallerBehindExternalSynchronousOwner(.asynchronousConfiguration)
    }

    func test_staticReferenceWrite_cancelledCallerSettlesBehindExternalSynchronousOwner() async throws {
        try await assertCancelledCallerBehindExternalSynchronousOwner(.asynchronousReference)
    }

    func test_staticReferencesWrite_cancelledCallerSettlesBehindExternalSynchronousOwner() async throws {
        try await assertCancelledCallerBehindExternalSynchronousOwner(.asynchronousReferences)
    }

    func test_scheduledConfigurationWrite_cancelledCallerSettlesBehindExternalSynchronousOwner() async throws {
        try await assertCancelledCallerBehindExternalSynchronousOwner(.scheduledConfiguration)
    }

    func test_scheduledReferenceWrite_cancelledCallerSettlesBehindExternalSynchronousOwner() async throws {
        try await assertCancelledCallerBehindExternalSynchronousOwner(.scheduledReference)
    }

    func test_actorConfigurationWrite_preCancelledCallerSkipsSubmissionBehindExternalSynchronousOwner() async throws {
        try await assertCancelledCallerBehindExternalSynchronousOwner(.actorConfiguration, preCancelled: true)
    }

    private func assertIndependentWriteSurvivesOwnerCancellation(
        _ entryPoint: IndependentWriterEntryPoint
    ) async throws {
        let configuration = try diskConfigurations().current
        let actor = RealmBackgroundActor.shared
        let references = try await actor.seedWriteBoundaryFixture(for: configuration)
        let barrier = WriteTransactionBarrier()
        let probe = await IndependentWriteProbe()
        let owner = Task { try await actor.holdCancelledTransaction(for: configuration, barrier: barrier) }
        addTeardownBlock { @RealmBackgroundActor in
            await barrier.release()
            _ = await owner.result
            _ = await actor.removeCachedRealm(for: configuration)
        }
        await fulfillment(of: [barrier.entered], timeout: 5)

        let independent = Task { @RealmBackgroundActor in
            try await RealmWriteSubmissionObservation.$willSubmit.withValue({
                Task { @RealmBackgroundActor in probe.markSubmitted() }
            }) {
                defer {
                    switch entryPoint {
                    case .scheduledConfiguration, .scheduledReference: break
                    default: probe.markSettled()
                    }
                }
                switch entryPoint {
                case .actorConfiguration:
                    try await actor.write(configuration: configuration) { realm in
                        probe.mutateFirstObject(in: realm)
                    }
                case .actorReference:
                    try await actor.write(references[0], configuration: configuration) { _, object in
                        probe.mutate(object)
                    }
                case .asynchronousConfiguration:
                    try await Realm.asyncWrite(configuration: configuration) { realm in
                        probe.mutateFirstObject(in: realm)
                    }
                case .asynchronousReference:
                    try await Realm.asyncWrite(references[0], configuration: configuration) { _, object in
                        probe.mutate(object)
                    }
                case .asynchronousReferences:
                    try await Realm.asyncWrite(references, configuration: configuration) { _, object in
                        probe.mutate(object)
                    }
                case .scheduledConfiguration:
                    let task = Realm.writeAsync(configuration: configuration) { realm in
                        probe.mutateFirstObject(in: realm)
                    }
                    probe.ownScheduledWrite(task)
                case .scheduledReference:
                    let realm = try await actor.cachedRealm(for: configuration)
                    let object = try XCTUnwrap(realm.object(ofType: FirstCachedRealmObject.self, forPrimaryKey: "first"))
                    let task = Realm.writeAsync(object, configuration: configuration) { _, object in
                        probe.mutate(object)
                    }
                    probe.ownScheduledWrite(task)
                }
            }
        }
        let submitted = XCTestExpectation(description: "Independent helper submitted or completed")
        let admission = Task {
            try await actor.waitForIndependentWriteSubmission(
                probe: probe, observed: submitted
            )
        }
        addTeardownBlock { @RealmBackgroundActor in
            // XCTest teardown is asynchronous and joined, including failure paths.
            // Release the owner before joining independent queued operations.
            await barrier.release()
            _ = await owner.result
            _ = await independent.result
            admission.cancel()
            _ = await admission.result
            try? await probe.joinScheduledWrite()
            _ = await actor.removeCachedRealm(for: configuration)
        }
        await fulfillment(of: [submitted], timeout: 5)
        // Release even after a failed admission assertion so no writer or task
        // remains blocked by the fixture's deliberately suspended owner.
        await barrier.release()
        let ownerOutcome = await owner.result
        admission.cancel()
        let admissionOutcome = await admission.result
        let independentOutcome = await independent.result
        try await probe.joinScheduledWrite()
        try ownerOutcome.get()
        try independentOutcome.get()
        let completedBeforeRelease = try admissionOutcome.get()
        XCTAssertFalse(completedBeforeRelease, "Independent helper joined the cancelled owner's transaction")
        let committed = try await actor.committedWriteBoundaryValues(for: configuration)
        XCTAssertEqual(committed["first"], 1)
        XCTAssertEqual(committed["second"], entryPoint == .asynchronousReferences ? 1 : 0)
        XCTAssertNil(committed["cancelled-owner"])
        let removed = await actor.removeCachedRealm(for: configuration)
        XCTAssertTrue(removed)
        // Reopen from disk to verify successful completion represents durable
        // state, rather than merely the cached writer's uncommitted contents.
        let reopened = try await actor.committedWriteBoundaryValues(for: configuration)
        XCTAssertEqual(reopened, committed)
        await actor.removeCachedRealm(for: configuration)
    }

    func test_actorConfigurationWrite_queuesBehindCancelledOwner() async throws {
        try await assertIndependentWriteSurvivesOwnerCancellation(.actorConfiguration)
    }

    func test_actorReferenceWrite_queuesBehindCancelledOwner() async throws {
        try await assertIndependentWriteSurvivesOwnerCancellation(.actorReference)
    }

    func test_staticConfigurationWrite_queuesBehindCancelledOwner() async throws {
        try await assertIndependentWriteSurvivesOwnerCancellation(.asynchronousConfiguration)
    }

    func test_staticReferenceWrite_queuesBehindCancelledOwner() async throws {
        try await assertIndependentWriteSurvivesOwnerCancellation(.asynchronousReference)
    }

    func test_staticReferencesWrite_queuesBehindCancelledOwner() async throws {
        try await assertIndependentWriteSurvivesOwnerCancellation(.asynchronousReferences)
    }

    func test_scheduledConfigurationWrite_queuesBehindCancelledOwner() async throws {
        try await assertIndependentWriteSurvivesOwnerCancellation(.scheduledConfiguration)
    }

    func test_scheduledReferenceWrite_queuesBehindCancelledOwner() async throws {
        try await assertIndependentWriteSurvivesOwnerCancellation(.scheduledReference)
    }

    func test_cancelledIndependentWriter_doesNotMutateAndSettles() async throws {
        let configuration = try diskConfigurations().current
        let actor = RealmBackgroundActor.shared
        _ = try await actor.seedWriteBoundaryFixture(for: configuration)
        let start = WriteTransactionBarrier()
        let writer = Task {
            await start.hold()
            try await actor.write(configuration: configuration) { realm in
                XCTFail("Cancelled caller must not enter its independent mutation")
                realm.object(ofType: FirstCachedRealmObject.self, forPrimaryKey: "first")?.value = 1
            }
        }
        addTeardownBlock { @RealmBackgroundActor in
            await start.release()
            _ = await writer.result
            _ = await actor.removeCachedRealm(for: configuration)
        }
        await fulfillment(of: [start.entered], timeout: 5)
        writer.cancel()
        await start.release()
        do {
            try await writer.value
            XCTFail("Cancelled caller must settle with cancellation")
        } catch is CancellationError { }
        let values = try await actor.committedWriteBoundaryValues(for: configuration)
        XCTAssertEqual(values["first"], 0)
        XCTAssertEqual(values["second"], 0)
        await actor.removeCachedRealm(for: configuration)
    }

    func test_queuedCancellation_preservesOtherTasksOpenTransaction() async throws {
        let configuration = try diskConfigurations().current
        let actor = RealmBackgroundActor.shared
        _ = try await actor.seedWriteBoundaryFixture(for: configuration)
        let barrier = WriteTransactionBarrier()
        let probe = await IndependentWriteProbe()
        let owner = Task {
            try await actor.holdTransactionAndObserveOwnership(for: configuration, barrier: barrier)
        }
        addTeardownBlock { @RealmBackgroundActor in
            await barrier.release()
            _ = await owner.result
            _ = await actor.removeCachedRealm(for: configuration)
        }
        await fulfillment(of: [barrier.entered], timeout: 5)
        let settled = XCTestExpectation(description: "Queued cancellation settled before owner release")
        let caller = Task { @RealmBackgroundActor in
            defer {
                probe.markSettled()
                settled.fulfill()
            }
            try await RealmWriteSubmissionObservation.$willSubmit.withValue({
                Task { @RealmBackgroundActor in probe.markSubmitted() }
            }) {
                try await actor.write(configuration: configuration) { realm in
                    probe.mutateFirstObject(in: realm)
                }
            }
        }
        let submitted = XCTestExpectation(description: "Caller queued behind actor owner")
        let admission = Task {
            try await actor.waitForIndependentWriteSubmission(probe: probe, observed: submitted)
        }
        addTeardownBlock { @RealmBackgroundActor in
            await barrier.release()
            caller.cancel()
            admission.cancel()
            _ = await owner.result
            _ = await caller.result
            _ = await admission.result
            _ = await actor.removeCachedRealm(for: configuration)
        }
        await fulfillment(of: [submitted], timeout: 5)
        caller.cancel()
        await fulfillment(of: [settled], timeout: 5)
        let didSettle = await probe.settled
        let didExecute = await probe.executed
        XCTAssertTrue(didSettle, "Cancellation must settle without waiting for another owner")
        XCTAssertFalse(didExecute, "Cancelled caller must not enter its mutation")
        await barrier.release()
        let ownerRetainedTransaction = try await owner.value
        XCTAssertTrue(ownerRetainedTransaction, "Queued cancellation must not abort another task's transaction")
        admission.cancel()
        _ = await admission.result
        switch await caller.result {
        case .success: XCTFail("Cancelled caller must throw CancellationError")
        case .failure(let error): XCTAssertTrue(error is CancellationError, "Unexpected error: \(error)")
        }
        let values = try await actor.committedWriteBoundaryValues(for: configuration)
        XCTAssertEqual(values, ["first": 0, "second": 0])
        await actor.removeCachedRealm(for: configuration)
    }

    func test_staticReferenceBatch_propagatesErrorAndRollsBackAllMutations() async throws {
        enum FixtureError: Error { case secondRow }
        let configuration = Realm.Configuration(
            inMemoryIdentifier: UUID().uuidString, objectTypes: [FirstCachedRealmObject.self]
        )
        let actor = RealmBackgroundActor.shared
        addTeardownBlock { _ = await actor.removeCachedRealm(for: configuration) }
        let references = try await actor.seedWriteBoundaryFixture(for: configuration)
        do {
            try await Realm.asyncWrite(references, configuration: configuration) { _, object in
                object.value = 42
                if object.id == "second" { throw FixtureError.secondRow }
            }
            XCTFail("The batch must propagate the body error")
        } catch FixtureError.secondRow {}
        let values = try await actor.readWriteBoundaryValues(for: configuration)
        XCTAssertEqual(values, ["first": 0, "second": 0])
    }

    func test_deletedReferences_preserveIndependentHelperContracts() async throws {
        let configuration = try diskConfigurations().current
        let actor = RealmBackgroundActor.shared
        let references = try await actor.seedWriteBoundaryFixture(for: configuration)
        try await actor.write(configuration: configuration) { realm in
            realm.delete(realm.objects(FirstCachedRealmObject.self))
        }
        do {
            try await actor.write(references[0], configuration: configuration) { _, _ in
                XCTFail("Deleted reference must not execute the actor writer operation")
            }
            XCTFail("Actor writer must report an unresolved reference")
        } catch RealmBackgroundActorError.unableToResolveObject { }
        // ThreadSafeReferences can only be resolved once. Create independent
        // deleted references for the static no-op contracts below.
        let missingReferences = try await actor.seedWriteBoundaryFixture(for: configuration)
        let arrayReferences = try await { @RealmBackgroundActor in
            let realm = try await actor.cachedRealm(for: configuration)
            let references = Array(realm.objects(FirstCachedRealmObject.self).map {
                ThreadSafeReference(to: $0)
            })
            try await realm.asyncWrite { realm.delete(realm.objects(FirstCachedRealmObject.self)) }
            return references
        }()
        try await Realm.asyncWrite(missingReferences[0], configuration: configuration) { _, _ in
            XCTFail("Static single-reference writer must skip a deleted object")
        }
        try await Realm.asyncWrite(arrayReferences, configuration: configuration) { _, _ in
            XCTFail("Static array writer must skip deleted objects")
        }
        await actor.removeCachedRealm(for: configuration)
    }

    func test_writeIfNeeded_preservesExplicitNestedTransactionOwnership() async throws {
        let configuration = try diskConfigurations().current
        let actor = RealmBackgroundActor.shared
        try await { @RealmBackgroundActor in
            let realm = try await actor.cachedRealm(for: configuration)
            try realm.beginWrite()
            try realm.writeIfNeeded {
                let object = FirstCachedRealmObject()
                object.id = "nested"
                realm.add(object)
            }
            XCTAssertTrue(realm.isInWriteTransaction)
            realm.cancelWrite()
            XCTAssertTrue(realm.objects(FirstCachedRealmObject.self).isEmpty)
        }()
        await actor.removeCachedRealm(for: configuration)
    }

    private func diskConfigurations() throws -> (current: Realm.Configuration, replacement: Realm.Configuration) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("realm-open-fencing-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var current = Realm.Configuration(fileURL: directory.appendingPathComponent("current.realm"))
        current.objectTypes = [FirstCachedRealmObject.self]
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
        // Preserve the old file in this test's unique directory rather than deleting it.
        try FileManager.default.moveItem(
            at: currentURL,
            to: currentURL.deletingLastPathComponent().appendingPathComponent("retired.realm")
        )
        try FileManager.default.moveItem(at: replacementURL, to: currentURL)
    }

    private func assertFileChanged(_ task: Task<[String], Error>) async {
        do {
            _ = try await task.value
            XCTFail("A Realm from the replaced file was returned")
        } catch RealmBackgroundActorError.realmFileChangedDuringOpen {
            // Expected: neither the opener nor a joined waiter may return the old file.
        } catch {
            XCTFail("Unexpected cache open error: \(error)")
        }
    }

#if DEBUG
    func test_suspendedExistingFileOpen_rejectsReplacementForOwnerAndWaiter() async throws {
        let configurations = try diskConfigurations()
        let fixtureActor = RealmBackgroundActor()
        try await fixtureActor.createFixture(for: configurations.current, identifier: "original")
        try await fixtureActor.createFixture(for: configurations.replacement, identifier: "replacement")
        let barrier = RealmOpenBarrier()
        defer { Task { await barrier.releaseAll() } }
        let cache = RealmBackgroundActor { await barrier.observe($0) }
        let originalKey = await cache.realmCacheKey(for: configurations.current)
        let owner = Task { try await cache.cachedObjectIdentifiers(for: configurations.current) }
        await fulfillment(of: [barrier.publicationObserved], timeout: 5)
        let waiter = Task { try await cache.cachedObjectIdentifiers(for: configurations.current) }
        await fulfillment(of: [barrier.joinObserved], timeout: 5)

        try replaceFile(current: configurations.current, replacement: configurations.replacement)
        let replacementKey = await cache.realmCacheKey(for: configurations.current)
        await barrier.releasePublication()

        await assertFileChanged(owner)
        await assertFileChanged(waiter)
        XCTAssertNotEqual(originalKey, replacementKey)
        let cacheCount = await cache.cachedRealmCount()
        XCTAssertEqual(cacheCount, 0)
        let staleRealm = await cache.getCachedRealm(key: replacementKey)
        XCTAssertNil(staleRealm)

        // Rejection must clear the failed in-flight owner, not strand the
        // replacement's fresh open or make it return the old file's contents.
        let successorIdentifiers = try await cache.cachedObjectIdentifiers(for: configurations.current)
        XCTAssertEqual(successorIdentifiers, ["replacement"])
        let successorCacheCount = await cache.cachedRealmCount()
        XCTAssertEqual(successorCacheCount, 1)
        let removed = await cache.removeCachedRealm(for: configurations.current)
        XCTAssertTrue(removed)
    }

    func test_pendingWaiter_revalidatesFileAfterPublication() async throws {
        let configurations = try diskConfigurations()
        let fixtureActor = RealmBackgroundActor()
        try await fixtureActor.createFixture(for: configurations.current, identifier: "original")
        try await fixtureActor.createFixture(for: configurations.replacement, identifier: "replacement")
        let barrier = RealmOpenBarrier(suspendWaiterReturn: true)
        defer { Task { await barrier.releaseAll() } }
        let cache = RealmBackgroundActor { await barrier.observe($0) }
        let owner = Task { try await cache.cachedObjectIdentifiers(for: configurations.current) }
        await fulfillment(of: [barrier.publicationObserved], timeout: 5)
        let waiter = Task { try await cache.cachedObjectIdentifiers(for: configurations.current) }
        await fulfillment(of: [barrier.joinObserved], timeout: 5)
        await barrier.releasePublication()
        let identifiers = try await owner.value
        XCTAssertEqual(identifiers, ["original"])
        await fulfillment(of: [barrier.waiterReturnObserved], timeout: 5)

        // Inject eviction at the waiter boundary after the owner has finished.
        // The waiter must still validate its completed task's old identity.
        let removed = await cache.removeCachedRealm(for: configurations.current)
        XCTAssertTrue(removed)
        try replaceFile(current: configurations.current, replacement: configurations.replacement)
        await barrier.releaseWaiter()

        await assertFileChanged(waiter)
        let cacheCount = await cache.cachedRealmCount()
        XCTAssertEqual(cacheCount, 0)
    }
#endif

    func test_defaultOpener_rejectsReplacementAcrossSuspendedCacheLookup() async throws {
        let configurations = try diskConfigurations()
        let fixtureActor = RealmBackgroundActor()
        try await fixtureActor.createFixture(for: configurations.current, identifier: "original")
        try await fixtureActor.createFixture(for: configurations.replacement, identifier: "replacement")
        let cache = SuspendedDefaultRealmCache()
        defer { Task { await cache.releasePublication() } }
        let owner = Task { try await cache.cachedObjectIdentifiers(for: configurations.current) }
        await fulfillment(of: [cache.publicationObserved], timeout: 5)
        try replaceFile(current: configurations.current, replacement: configurations.replacement)
        await cache.releasePublication()

        await assertFileChanged(owner)
        let cacheCount = await cache.cachedRealmCount()
        XCTAssertEqual(cacheCount, 0)
        let successorIdentifiers = try await cache.cachedObjectIdentifiers(for: configurations.current)
        XCTAssertEqual(successorIdentifiers, ["replacement"])
    }

#if DEBUG
    func test_missingFileCreation_rejectsReplacementBeforePublication() async throws {
        let configurations = try diskConfigurations()
        try await RealmBackgroundActor().createFixture(for: configurations.replacement, identifier: "replacement")
        let barrier = RealmOpenBarrier()
        defer { Task { await barrier.releaseAll() } }
        let cache = RealmBackgroundActor { await barrier.observe($0) }
        let owner = Task { try await cache.cachedObjectIdentifiers(for: configurations.current) }
        await fulfillment(of: [barrier.publicationObserved], timeout: 5)
        try replaceFile(current: configurations.current, replacement: configurations.replacement)
        await barrier.releasePublication()
        await assertFileChanged(owner)
        let count = await cache.cachedRealmCount()
        XCTAssertEqual(count, 0)
    }

    func test_missingFileCreation_coalescesWaiterAfterFileAppears() async throws {
        let configurations = try diskConfigurations()
        let barrier = RealmOpenBarrier()
        defer { Task { await barrier.releaseAll() } }
        let cache = RealmBackgroundActor { await barrier.observe($0) }
        let missingKey = await cache.realmCacheKey(for: configurations.current)
        let owner = Task { try await cache.cachedObjectIdentifiers(for: configurations.current) }
        await fulfillment(of: [barrier.publicationObserved], timeout: 5)
        let createdKey = await cache.realmCacheKey(for: configurations.current)
        let waiter = Task { try await cache.cachedObjectIdentifiers(for: configurations.current) }
        await fulfillment(of: [barrier.joinObserved], timeout: 5)
        await barrier.releasePublication()

        let ownerIdentifiers = try await owner.value
        let waiterIdentifiers = try await waiter.value
        XCTAssertEqual(ownerIdentifiers, [])
        XCTAssertEqual(waiterIdentifiers, [])
        XCTAssertNotEqual(missingKey, createdKey)
        let openCount = await barrier.count(.openedBeforePublication)
        let cacheCount = await cache.cachedRealmCount()
        XCTAssertEqual(openCount, 1)
        XCTAssertEqual(cacheCount, 1)
        let removed = await cache.removeCachedRealm(for: configurations.current)
        XCTAssertTrue(removed)
    }

    func test_pendingWaiter_doesNotRetainRealmAfterEviction() async throws {
        let configurations = try diskConfigurations()
        let barrier = RealmOpenBarrier(suspendWaiterReturn: true)
        defer { Task { await barrier.releaseAll() } }
        let cache = RealmBackgroundActor { await barrier.observe($0) }
        let owner = Task { try await cache.cachedObjectIdentifiers(for: configurations.current) }
        await fulfillment(of: [barrier.publicationObserved], timeout: 5)
        let waiter = Task { try await cache.cachedObjectIdentifiers(for: configurations.current) }
        await fulfillment(of: [barrier.joinObserved], timeout: 5)
        await barrier.releasePublication()
        _ = try await owner.value
        await fulfillment(of: [barrier.waiterReturnObserved], timeout: 5)
        let removed = await cache.removeCachedRealm(for: configurations.current)
        XCTAssertTrue(removed)
        await barrier.releaseWaiter()

        do {
            _ = try await waiter.value
            XCTFail("A completed task retained the evicted Realm")
        } catch RealmBackgroundActorError.cachedRealmEvictedDuringOpen {
            // Expected: a completed Task result cannot bypass scoped eviction.
        }
    }
#endif

    func test_scopedEviction_preservesActiveWriteTransaction() async throws {
        var configuration = Realm.Configuration()
        configuration.inMemoryIdentifier = "active-write-\(UUID().uuidString)"
        configuration.objectTypes = [FirstCachedRealmObject.self]
        let cache = RealmBackgroundActor()

        let removedDuringWrite = try await cache.tryEvictionDuringWrite(for: configuration)
        XCTAssertFalse(removedDuringWrite)
        let cacheCount = await cache.cachedRealmCount()
        XCTAssertEqual(cacheCount, 1)
        let removedAfterWrite = await cache.removeCachedRealm(for: configuration)
        XCTAssertTrue(removedAfterWrite)
    }

    func testConvenienceAccessorUsesSpecializedActorOpener() async throws {
        let cache = SpecializedRealmCache()
        var configuration = Realm.Configuration()
        configuration.inMemoryIdentifier = "dispatch-\(UUID().uuidString)"
        configuration.objectTypes = [FirstCachedRealmObject.self]

        _ = try await cache.realmThroughConvenienceAccessor(for: configuration)

        let openCount = await cache.openCount
        XCTAssertEqual(openCount, 1)
    }

    func testRealmCacheKeysUseStandardizedFullPathsAndSeparateMemoryNamespace() async {
        let cache = TestRealmCache()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let firstURL = root.appendingPathComponent("first/shared.realm")
        let secondURL = root.appendingPathComponent("second/shared.realm")
        let first = Realm.Configuration(fileURL: firstURL)
        let equivalentFirst = Realm.Configuration(fileURL: root.appendingPathComponent("first/../first/shared.realm"))
        let second = Realm.Configuration(fileURL: secondURL)
        var memory = Realm.Configuration()
        memory.inMemoryIdentifier = "shared.realm"

        let firstKey = await cache.realmCacheKey(for: first)
        let equivalentFirstKey = await cache.realmCacheKey(for: equivalentFirst)
        let secondKey = await cache.realmCacheKey(for: second)
        let memoryKey = await cache.realmCacheKey(for: memory)

        XCTAssertEqual(firstKey, equivalentFirstKey)
        XCTAssertNotEqual(firstKey, secondKey)
        XCTAssertTrue(firstKey.hasPrefix(
            "file:\(firstURL.standardizedFileURL.path):"
        ))
        XCTAssertTrue(memoryKey.hasPrefix("memory:shared.realm|"))
    }

    func testManagedIntegerAndObjectIdentifierKeysHaveStableStringValues() throws {
        let realm = try Realm(configuration: Realm.Configuration(
            inMemoryIdentifier: UUID().uuidString,
            objectTypes: [IntegerIdentityFixture.self, ObjectIdentifierFixture.self]
        ))
        let integer = IntegerIdentityFixture()
        integer.id = -4_294_967_297
        let object = ObjectIdentifierFixture()
        try realm.write {
            realm.add(integer)
            realm.add(object)
        }
        XCTAssertEqual(integer.primaryKeyValue, "-4294967297")
        XCTAssertEqual(object.primaryKeyValue, object.id.stringValue)
    }

    func testRealmCacheKeysNormalizeExplicitTypeOrderAcrossRepeatedLookups() {
        let cache = TestRealmCache()
        var original = Realm.Configuration(inMemoryIdentifier: UUID().uuidString)
        original.objectTypes = [FirstCachedRealmObject.self, SecondCachedRealmObject.self]
        var reversed = original
        reversed.objectTypes = [SecondCachedRealmObject.self, FirstCachedRealmObject.self]
        var subset = original
        subset.objectTypes = [FirstCachedRealmObject.self]
        let key = cache.realmCacheKey(for: original)
        XCTAssertEqual(cache.realmCacheKey(for: reversed), key)
        XCTAssertNotEqual(cache.realmCacheKey(for: subset), key)
        XCTAssertEqual(cache.realmCacheKey(for: original), key)
    }

    func testRealmCacheKeysFenceConfigurationAuthority() async {
        let cache = TestRealmCache()
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("realm-cache-\(UUID().uuidString).realm")
        var baseline = Realm.Configuration(fileURL: fileURL)
        baseline.objectTypes = [FirstCachedRealmObject.self]
        var revisedSchema = baseline
        revisedSchema.schemaVersion += 1
        var readOnly = baseline
        readOnly.readOnly = true
        var revisedObjects = baseline
        revisedObjects.objectTypes = [SecondCachedRealmObject.self]
        var encrypted = baseline
        encrypted.encryptionKey = Data(repeating: 7, count: 64)

        let baselineKey = await cache.realmCacheKey(for: baseline)
        let keys = [
            await cache.realmCacheKey(for: revisedSchema),
            await cache.realmCacheKey(for: readOnly),
            await cache.realmCacheKey(for: revisedObjects),
            await cache.realmCacheKey(for: encrypted),
        ]

        XCTAssertTrue(keys.allSatisfy { $0 != baselineKey })
    }

    func testRealmCacheKeysSeparateAutomaticAndEmptySchemasAndActiveVersionLimits() async {
        let cache = TestRealmCache()
        var automatic = Realm.Configuration()
        automatic.inMemoryIdentifier = "configuration-options-\(UUID().uuidString)"
        automatic.objectTypes = nil
        var empty = automatic
        empty.objectTypes = []
        var limited = automatic
        limited.maximumNumberOfActiveVersions = 10

        let automaticKey = await cache.realmCacheKey(for: automatic)
        let emptyKey = await cache.realmCacheKey(for: empty)
        let limitedKey = await cache.realmCacheKey(for: limited)
        XCTAssertNotEqual(automaticKey, emptyKey)
        XCTAssertNotEqual(automaticKey, limitedKey)
        XCTAssertNotEqual(emptyKey, limitedKey)
    }

    func testRealmBackgroundActorCoalescesConcurrentInitialOpens() async throws {
        let identifier = "concurrent-open-\(UUID().uuidString)"
        var configuration = Realm.Configuration()
        configuration.inMemoryIdentifier = identifier
        configuration.objectTypes = [FirstCachedRealmObject.self]

        let realms = try await withThrowingTaskGroup(of: Realm.self) { group in
            for index in 0..<12 {
                group.addTask {
                    if index.isMultiple(of: 2) {
                        return try await RealmBackgroundActor.shared
                            .realmThroughConvenienceAccessor(for: configuration)
                    }
                    return try await RealmBackgroundActor.shared.cachedRealm(
                        for: configuration
                    )
                }
            }

            var opened = [Realm]()
            for try await realm in group {
                opened.append(realm)
            }
            return opened
        }

        XCTAssertEqual(realms.count, 12)
        if let first = realms.first {
            XCTAssertTrue(realms.allSatisfy { $0 == first })
        }
        XCTAssertEqual(
            Set(realms.compactMap { $0.configuration.inMemoryIdentifier }),
            Set([identifier])
        )
        await RealmBackgroundActor.shared.removeCachedRealm(for: configuration)
    }

    func testNewDiskRealmCanBeFoundAndEvictedAfterItsFileAppears() async throws {
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("realm-cache-\(UUID().uuidString).realm")
        var configuration = Realm.Configuration(fileURL: fileURL)
        configuration.objectTypes = [FirstCachedRealmObject.self]
        let actor = RealmBackgroundActor.shared

        _ = try await actor.cachedRealm(for: configuration)
        let currentKey = await actor.realmCacheKey(for: configuration)
        let cached = await actor.getCachedRealm(key: currentKey)
        XCTAssertNotNil(cached)

        await actor.removeCachedRealm(for: configuration)
        let evicted = await actor.getCachedRealm(key: currentKey)
        XCTAssertNil(evicted)
    }

    func testPendingDiskRealmIdentitySurvivesFileCreation() async throws {
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("realm-pending-\(UUID().uuidString).realm")
        var configuration = Realm.Configuration(fileURL: fileURL)
        configuration.objectTypes = [FirstCachedRealmObject.self]
        let actor = RealmBackgroundActor.shared
        let pendingBefore = await actor.realmCacheKey(
            for: configuration, includingFileResourceIdentifier: false
        )
        let completedBefore = await actor.realmCacheKey(for: configuration)

        _ = try await actor.cachedRealm(for: configuration)

        let pendingAfter = await actor.realmCacheKey(
            for: configuration, includingFileResourceIdentifier: false
        )
        let completedAfter = await actor.realmCacheKey(for: configuration)
        XCTAssertEqual(pendingBefore, pendingAfter)
        XCTAssertNotEqual(completedBefore, completedAfter)
        await actor.removeCachedRealm(for: configuration)
    }

    func testRealmCSVTextFieldApplyCSVValuesHandlesUnmanagedManagedFrozenAndInvalidatedLists() throws {
        @objc(RealmCSVTextFieldTestObject)
        final class TestCSVObject: Object, Identifiable {
            @Persisted(primaryKey: true) var id = UUID()
            @Persisted var tags = RealmSwift.List<String>()

            override class func shouldIncludeInDefaultSchema() -> Bool { false }
        }

        // Unmanaged list
        let unmanaged = TestCSVObject()
        XCTAssertTrue(RealmCSVTextField<TestCSVObject>.applyCSVValues("a,b,c", to: unmanaged.tags))
        XCTAssertEqual(Array(unmanaged.tags), ["a", "b", "c"])
        XCTAssertFalse(RealmCSVTextField<TestCSVObject>.applyCSVValues("a,b,c", to: unmanaged.tags))

        // Live managed list outside an explicit write transaction
        let config = Realm.Configuration(
            inMemoryIdentifier: "csv-textfield-\(UUID().uuidString)",
            objectTypes: [TestCSVObject.self]
        )
        let realm = try Realm(configuration: config)
        let managed = TestCSVObject()
        try realm.write {
            realm.add(managed)
        }
        XCTAssertTrue(RealmCSVTextField<TestCSVObject>.applyCSVValues("one,two", to: managed.tags))
        XCTAssertEqual(Array(managed.tags), ["one", "two"])

        // Frozen managed list
        let frozen = managed.freeze()
        XCTAssertTrue(RealmCSVTextField<TestCSVObject>.applyCSVValues("three,four", to: frozen.tags))
        realm.refresh()
        XCTAssertEqual(Array(managed.tags), ["three", "four"])

        // Invalidated managed list
        try realm.write {
            realm.delete(managed)
        }
        XCTAssertFalse(RealmCSVTextField<TestCSVObject>.applyCSVValues("five", to: managed.tags))
    }

}
