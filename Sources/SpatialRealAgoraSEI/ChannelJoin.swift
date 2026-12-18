import Foundation

/// The state of joining one Agora channel, kept apart from the engine: the join in progress, its timeout, and whether there is a channel
/// to leave.
///
/// Once `joinChannel` was accepted the engine goes on joining even if nobody waits for it any more, so a join abandoned midway has to be
/// left just like a finished one; otherwise Agora refuses the next `joinChannel` (already in the channel).
@MainActor package final class ChannelJoin {
    /// `joinChannel` was accepted and the channel has not been left since: leave it when the session is torn down, joined or not.
    package private(set) var requested = false
    /// The engine reported that it is in the channel.
    package private(set) var joined = false
    /// Agora's own join duration (ms) of the latest join.
    package private(set) var elapsedMs: Int?
    /// A join is waiting for its result.
    package var isWaiting: Bool { waiter != nil }

    private var waiter: CheckedContinuation<Void, Error>?
    /// Identifies the join that is waiting: the timeout and the cancellation of an earlier one must not end a later one.
    private var attempt = 0
    private var timer: Task<Void, Never>?

    package init() {}

    /// Calls `request` (which throws if `joinChannel` was refused) and waits for `didJoin`, `fail` or `leave`. Throws `timedOut` after
    /// `timeout` seconds, and `CancellationError` when the calling task is cancelled. A join already waiting fails with `replaced`.
    package func join(timeout: TimeInterval, timedOut: Error, replaced: Error, request: () throws -> Void) async throws {
        fail(replaced) // it must not be left waiting forever
        attempt += 1
        let id = attempt
        joined = false // `requested` stays: if this one is refused, an earlier channel still has to be left
        elapsedMs = nil
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                waiter = c
                do {
                    try request()
                    requested = true
                    timer = Task { @MainActor [weak self] in
                        try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                        guard !Task.isCancelled else { return }
                        self?.fail(timedOut, attempt: id)
                    }
                } catch {
                    fail(error)
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.fail(CancellationError(), attempt: id) }
        }
    }

    /// The engine joined the channel. Ignored when no join is requested: a late callback of a join that was abandoned.
    package func didJoin(elapsedMs ms: Int) {
        guard requested else { return }
        joined = true
        elapsedMs = ms
        resume(.success(()))
    }

    /// Fails the join in progress, if there is one.
    package func fail(_ error: Error) { resume(.failure(error)) }

    /// The session is torn down: the join in progress fails with `joinError`. Returns whether the caller must leave the channel.
    package func leave(joinError: Error) -> Bool {
        let wasRequested = requested
        requested = false
        joined = false
        fail(joinError)
        return wasRequested
    }

    private func fail(_ error: Error, attempt id: Int) {
        guard id == attempt else { return }
        fail(error)
    }

    private func resume(_ result: Result<Void, Error>) {
        guard let c = waiter else { return }
        waiter = nil
        timer?.cancel(); timer = nil
        c.resume(with: result)
    }
}
