import XCTest
import RealmSwift
@testable import RealmSwiftGaps

private final class SynchronousWriteLeaseState: @unchecked Sendable {
    private let lock = NSLock()
    private var interrupted = false
    private var released = false

    func interrupt() { lock.withLock { interrupted = true } }
    func release() { lock.withLock { released = true } }
    var isReleased: Bool { lock.withLock { released } }
    func checkpoint() throws {
        if lock.withLock({ interrupted }) { throw CancellationError() }
    }

    var lease: RealmWriteExecutionLease {
        RealmWriteExecutionLease(
            checkpoint: { try self.checkpoint() },
            installInterruptionHandler: { _ in },
            release: { self.release() }
        )
    }
}

#if DEBUG
private actor ContendedWriteOwner {
    private var realm: Realm?

    func begin(_ configuration: Realm.Configuration) async throws {
        let realm = try await Realm(configuration: configuration, actor: self)
        realm.beginWrite()
        self.realm = realm
    }

    func release() {
        if let realm, realm.isInWriteTransaction { realm.cancelWrite() }
    }
}
#endif

final class RealmWriteExecutionTests: XCTestCase {
    private func realm() throws -> Realm {
        var configuration = Realm.Configuration(inMemoryIdentifier: UUID().uuidString)
        configuration.objectTypes = [ReadLockedWriteRow.self]
        return try Realm(configuration: configuration)
    }

    @MainActor
    func testOwnedCheckpointUsesOriginalLeaseBeforeSynchronousCommit() async throws {
        let configuration = Realm.Configuration(
            inMemoryIdentifier: UUID().uuidString, objectTypes: [ReadLockedWriteRow.self]
        )
        let realm = try await Realm(configuration: configuration, actor: MainActor.shared)
        let state = SynchronousWriteLeaseState()
        let acquisitions = ReadLockSubmissionCounter()
        do {
            try await RealmWriteExecutionProtection.$acquire.withValue({
                _ = acquisitions.next()
                return state.lease
            }) {
                try await realm.asyncWriteWithExecutionCheckpoints { checkpoint in
                    let row = ReadLockedWriteRow()
                    row.id = "interrupted"
                    realm.add(row)
                    try checkpoint()
                    state.interrupt()
                    try checkpoint()
                    XCTFail("An expired writer cannot submit a synchronous commit")
                    try realm.commitWrite()
                }
            }
            XCTFail("Expected cancellation")
        } catch is CancellationError {}
        XCTAssertEqual(acquisitions.next(), 2)
        XCTAssertTrue(state.isReleased)
        XCTAssertFalse(realm.isInWriteTransaction)
        XCTAssertTrue(realm.objects(ReadLockedWriteRow.self).isEmpty)
    }

#if DEBUG
    @MainActor
    func testProtectedCancellationRetainsLeaseUntilNativeRequestSettles() async throws {
        let configuration = Realm.Configuration(
            inMemoryIdentifier: UUID().uuidString, objectTypes: [ReadLockedWriteRow.self]
        )
        let realm = try await Realm(configuration: configuration, actor: MainActor.shared)
        let blocker = ContendedWriteOwner()
        try await blocker.begin(configuration)
        let state = SynchronousWriteLeaseState()
        let submitted = expectation(description: "Native begin submitted")
        let cancelled = expectation(description: "Cancellation observed before admission")
        let task = Task { @MainActor in
            try await RealmWriteExecutionProtection.$synchronousAcquisition.withValue({ state.lease }) {
                try await RealmWriteSubmissionObservation.$willSubmit.withValue({ submitted.fulfill() }) {
                    try await RealmWriteCancellationObservation.$didCancelBeforeAdmission.withValue({
                        cancelled.fulfill()
                    }) {
                        try await realm.asyncWritePreservingOwnership {
                            XCTFail("Cancelled caller entered its write")
                        }
                    }
                }
            }
        }
        await fulfillment(of: [submitted], timeout: 5)
        XCTAssertTrue(realm.isPerformingAsynchronousWriteOperations)
        task.cancel()
        await fulfillment(of: [cancelled], timeout: 5)
        XCTAssertFalse(state.isReleased)
        await blocker.release()
        do {
            try await task.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {}
        XCTAssertTrue(state.isReleased)
        XCTAssertFalse(realm.isInWriteTransaction)
        XCTAssertFalse(realm.isPerformingAsynchronousWriteOperations)
        XCTAssertTrue(realm.objects(ReadLockedWriteRow.self).isEmpty)
    }
#endif

    func testWriteIfAvailableDoesNotJoinOrSettleForeignTransaction() throws {
        let realm = try realm()
        realm.beginWrite()
        defer { if realm.isInWriteTransaction { realm.cancelWrite() } }
        let row = ReadLockedWriteRow()
        row.id = "foreign"
        realm.add(row)
        XCTAssertThrowsError(try realm.writeIfAvailable { XCTFail("Joined a foreign write") }) {
            XCTAssertEqual($0 as? RealmWriteOwnershipError, .transactionAlreadyOpen)
        }
        XCTAssertTrue(realm.isInWriteTransaction)
        XCTAssertEqual(realm.objects(ReadLockedWriteRow.self).first?.id, "foreign")
    }

    @MainActor
    func testWriteIfAvailablePreservesNotificationSuccessorAfterBodyError() async throws {
        enum FixtureError: Error { case afterCommit }
        let realm = try realm()
        var opened = false
        let token = realm.observe { change, observed in
            guard change == .didChange, !opened else { return }
            opened = true
            observed.beginWrite()
            let row = ReadLockedWriteRow()
            row.id = "successor"
            observed.add(row)
        }
        defer {
            token.invalidate()
            if realm.isInWriteTransaction { realm.cancelWrite() }
        }
        XCTAssertThrowsError(try realm.writeIfAvailable { () -> Void in
            let row = ReadLockedWriteRow()
            row.id = "committed"
            realm.add(row)
            try realm.commitWrite()
            throw FixtureError.afterCommit
        }) { XCTAssertTrue($0 is FixtureError) }
        XCTAssertTrue(opened)
        XCTAssertTrue(realm.isInWriteTransaction)
        guard realm.isInWriteTransaction else { return }
        XCTAssertNotNil(realm.object(ofType: ReadLockedWriteRow.self, forPrimaryKey: "successor"))
        realm.cancelWrite()
        XCTAssertEqual(realm.objects(ReadLockedWriteRow.self).first?.id, "committed")
    }

    func testDeniedExecutionNeverStartsMutationAndCanRetry() throws {
        let realm = try realm()
        var ranBody = false
        XCTAssertThrowsError(try RealmWriteExecutionProtection.$synchronousAcquisition.withValue({
            throw CancellationError()
        }) {
            try realm.writeProtectingExecution { ranBody = true }
        }) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertFalse(ranBody)
        XCTAssertFalse(realm.isInWriteTransaction)
        try realm.writeProtectingExecution {
            let row = ReadLockedWriteRow()
            row.id = "retry"
            realm.add(row)
        }
        XCTAssertEqual(realm.objects(ReadLockedWriteRow.self).count, 1)
    }

    func testInterruptionBeforeCommitRollsBackAndReleasesExecution() throws {
        let realm = try realm()
        let state = SynchronousWriteLeaseState()
        XCTAssertThrowsError(try RealmWriteExecutionProtection.$synchronousAcquisition.withValue({ state.lease }) {
            try realm.writeProtectingExecution {
                XCTAssertFalse(state.isReleased)
                let row = ReadLockedWriteRow()
                row.id = "interrupted"
                realm.add(row)
                state.interrupt()
            }
        }) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertTrue(state.isReleased)
        XCTAssertFalse(realm.isInWriteTransaction)
        XCTAssertTrue(realm.objects(ReadLockedWriteRow.self).isEmpty)
    }

    func testSuccessfulWriteRetainsExecutionThroughBodyAndCommits() throws {
        let realm = try realm()
        let state = SynchronousWriteLeaseState()
        let result = try RealmWriteExecutionProtection.$synchronousAcquisition.withValue({ state.lease }) {
            try realm.writeProtectingExecution {
                XCTAssertFalse(state.isReleased)
                let row = ReadLockedWriteRow()
                row.id = "committed"
                realm.add(row)
                return 42
            }
        }
        XCTAssertEqual(result, 42)
        XCTAssertTrue(state.isReleased)
        XCTAssertFalse(realm.isInWriteTransaction)
        XCTAssertNotNil(realm.object(ofType: ReadLockedWriteRow.self, forPrimaryKey: "committed"))
    }
}

@objc(ManabiRealmReadLockedWriteFixtureRow)
private final class ReadLockedWriteRow: Object {
    override class func shouldIncludeInDefaultSchema() -> Bool { false }
    @Persisted(primaryKey: true) var id = ""
    @Persisted var value = 0
}

private final class ReadLockSubmissionCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func next() -> Int {
        lock.lock()
        defer { lock.unlock() }
        value += 1
        return value
    }
}

private actor ReadLockedWriteFixture {
    private var submissions = 0
    private var heldRealm: Realm?
    private var releaseSubmission = 0
    private var commitPredecessor = false

    private func realms() async throws -> (Realm, Realm) {
        var sourceConfiguration = Realm.Configuration(inMemoryIdentifier: "read-source-\(UUID())")
        sourceConfiguration.objectTypes = [ReadLockedWriteRow.self]
        var targetConfiguration = Realm.Configuration(inMemoryIdentifier: "read-target-\(UUID())")
        targetConfiguration.objectTypes = [ReadLockedWriteRow.self]
        return (
            try await Realm(configuration: sourceConfiguration, actor: self),
            try await Realm(configuration: targetConfiguration, actor: self)
        )
    }

    private func add(_ id: String, value: Int, to realm: Realm) {
        let row = ReadLockedWriteRow()
        row.id = id
        row.value = value
        realm.add(row)
    }

    func queuedOwner(sourceOwner: Bool, commitPredecessor: Bool) async throws {
        let (source, target) = try await realms()
        let predecessor = sourceOwner ? source : target
        try predecessor.beginWrite()
        add("predecessor", value: 17, to: predecessor)
        heldRealm = predecessor
        releaseSubmission = sourceOwner ? 1 : 2
        self.commitPredecessor = commitPredecessor
        let watchdog = Task {
            do { try await Task.sleep(nanoseconds: 5_000_000_000) }
            catch { return }
            self.releaseTimedOutPredecessor()
        }
        defer {
            watchdog.cancel()
            if source.isInWriteTransaction { source.cancelWrite() }
            if target.isInWriteTransaction { target.cancelWrite() }
        }
        let result = try await RealmWriteSubmissionObservation.$willSubmit.withValue({
            // The observer enqueues settlement on the owner actor. It cannot
            // execute until the native begin ticket has been submitted.
            Task { await self.settleAfterSubmission() }
        }) {
            try await target.asyncWritePreservingOwnership(holdingReadLockIn: source) {
                XCTAssertTrue(source.isInWriteTransaction)
                XCTAssertTrue(target.isInWriteTransaction)
                XCTAssertEqual(predecessor.object(ofType: ReadLockedWriteRow.self,
                    forPrimaryKey: "predecessor")?.value, commitPredecessor ? 17 : nil)
                self.add("publication", value: 29, to: target)
                return 29
            }
        }
        XCTAssertEqual(result, 29)
        XCTAssertFalse(source.isInWriteTransaction)
        XCTAssertFalse(target.isInWriteTransaction)
        XCTAssertEqual(source.objects(ReadLockedWriteRow.self).count,
            sourceOwner && commitPredecessor ? 1 : 0)
        XCTAssertEqual(target.object(ofType: ReadLockedWriteRow.self,
            forPrimaryKey: "publication")?.value, 29)
    }

    private func releaseTimedOutPredecessor() {
        guard submissions < releaseSubmission, let realm = heldRealm else { return }
        XCTFail("Read-locked writer did not submit the expected native admission")
        if realm.isInWriteTransaction { realm.cancelWrite() }
    }

    private func settleAfterSubmission() {
        submissions += 1
        guard submissions == releaseSubmission, let realm = heldRealm else { return }
        do {
            if commitPredecessor { try realm.commitWrite() } else { realm.cancelWrite() }
        } catch { XCTFail("Predecessor settlement failed: \(error)") }
    }

    func cancellation(sourceOwner: Bool) async throws {
        let (source, target) = try await realms()
        let predecessor = sourceOwner ? source : target
        defer {
            if source.isInWriteTransaction { source.cancelWrite() }
            if target.isInWriteTransaction { target.cancelWrite() }
        }
        try predecessor.beginWrite()
        add("foreign", value: 41, to: predecessor)
        let calls = ReadLockSubmissionCounter()
        var ran = false
        do {
            try await RealmWriteSubmissionObservation.$willSubmit.withValue({
                if calls.next() == (sourceOwner ? 1 : 2) {
                    withUnsafeCurrentTask { $0?.cancel() }
                }
            }) {
                try await target.asyncWritePreservingOwnership(holdingReadLockIn: source) {
                    ran = true
                    // Capture the fixture actor in this TaskLocal body, as the
                    // admitted mutation would in production. A body without
                    // actor state is inferred nonisolated by Swift 6.
                    self.add("unexpected-publication", value: 42, to: target)
                }
            }
            XCTFail("Queued cancellation unexpectedly succeeded")
        } catch is CancellationError { }
        XCTAssertFalse(ran)
        XCTAssertTrue(predecessor.isInWriteTransaction)
        XCTAssertEqual(predecessor.object(ofType: ReadLockedWriteRow.self,
            forPrimaryKey: "foreign")?.value, 41)
        if !sourceOwner { XCTAssertFalse(source.isInWriteTransaction) }
        predecessor.cancelWrite()
        XCTAssertTrue(source.objects(ReadLockedWriteRow.self).isEmpty)
        XCTAssertTrue(target.objects(ReadLockedWriteRow.self).isEmpty)
    }

    func singleLeaseAcrossBothStores() async throws {
        let (source, target) = try await realms()
        let calls = ReadLockSubmissionCounter()
        let state = SynchronousWriteLeaseState()
        try await RealmWriteExecutionProtection.$acquire.withValue({
            XCTAssertEqual(calls.next(), 1, "Repeated acquisition under the source lock")
            return state.lease
        }) {
            try await target.asyncWritePreservingOwnership(holdingReadLockIn: source) {
                XCTAssertFalse(state.isReleased)
                XCTAssertTrue(source.isInWriteTransaction)
                XCTAssertTrue(target.isInWriteTransaction)
                self.add("publication", value: 43, to: target)
            }
        }
        XCTAssertTrue(state.isReleased)
        XCTAssertFalse(source.isInWriteTransaction)
        XCTAssertFalse(target.isInWriteTransaction)
        XCTAssertEqual(target.objects(ReadLockedWriteRow.self).first?.value, 43)
    }

    func sameStoreRejected() async throws {
        let (source, _) = try await realms()
        do {
            try await source.asyncWritePreservingOwnership(holdingReadLockIn: source) { XCTFail("Alias admitted") }
            XCTFail("Alias was not rejected")
        } catch RealmReadLockWriteError.identicalStore { }
        XCTAssertFalse(source.isInWriteTransaction)
    }

    func synchronousCommitPreservesSuccessor() async throws {
        let (source, target) = try await realms()
        var armed = false
        var opened = false
        let token = target.observe { change, realm in
            guard change == .didChange, armed, !opened else { return }
            armed = false
            do {
                try realm.beginWrite()
                let row = ReadLockedWriteRow()
                row.id = "successor"
                row.value = 88
                realm.add(row)
                opened = true
            } catch { XCTFail("Notification successor failed: \(error)") }
        }
        defer {
            token.invalidate()
            if target.isInWriteTransaction { target.cancelWrite() }
        }
        let result = try await target.asyncWritePreservingOwnership(holdingReadLockIn: source) {
            self.add("publication", value: 87, to: target)
            armed = true
            try target.commitWrite()
            withUnsafeCurrentTask { $0?.cancel() }
            return 87
        }
        XCTAssertEqual(result, 87)
        XCTAssertTrue(opened)
        XCTAssertTrue(target.isInWriteTransaction)
        XCTAssertFalse(source.isInWriteTransaction)
        XCTAssertEqual(target.object(ofType: ReadLockedWriteRow.self, forPrimaryKey: "successor")?.value, 88)
        target.cancelWrite()
        XCTAssertNil(target.object(ofType: ReadLockedWriteRow.self, forPrimaryKey: "successor"))
        XCTAssertEqual(target.object(ofType: ReadLockedWriteRow.self, forPrimaryKey: "publication")?.value, 87)
        XCTAssertTrue(source.objects(ReadLockedWriteRow.self).isEmpty)
    }
}

final class RealmReadLockedWriteTests: XCTestCase {
    func testForeignSourceRollbackPreserved() async throws {
        try await ReadLockedWriteFixture().queuedOwner(sourceOwner: true, commitPredecessor: false)
    }
    func testForeignSourceCommitObserved() async throws {
        try await ReadLockedWriteFixture().queuedOwner(sourceOwner: true, commitPredecessor: true)
    }
    func testForeignDestinationRollbackPreserved() async throws {
        try await ReadLockedWriteFixture().queuedOwner(sourceOwner: false, commitPredecessor: false)
    }
    func testForeignDestinationCommitObserved() async throws {
        try await ReadLockedWriteFixture().queuedOwner(sourceOwner: false, commitPredecessor: true)
    }
    func testCancellationWaitingForSourcePreservesForeignOwner() async throws {
        // Cancellation belongs to a child task, never XCTest's calling task.
        try await Task { try await ReadLockedWriteFixture().cancellation(sourceOwner: true) }.value
    }
    func testCancellationWaitingForDestinationReleasesOnlyOwnedSource() async throws {
        try await Task { try await ReadLockedWriteFixture().cancellation(sourceOwner: false) }.value
    }
    func testReadLockedWriteUsesOneExecutionLeaseAcrossBothStores() async throws {
        try await ReadLockedWriteFixture().singleLeaseAcrossBothStores()
    }
    func testIdenticalSourceAndDestinationRejectedBeforeAdmission() async throws {
        try await ReadLockedWriteFixture().sameStoreRejected()
    }
    func testSynchronousDestinationCommitPreservesNotificationSuccessorAfterCancellation() async throws {
        try await Task { try await ReadLockedWriteFixture().synchronousCommitPreservesSuccessor() }.value
    }
}
