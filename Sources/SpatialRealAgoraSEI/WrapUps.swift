import Foundation

/// The session's wrap-ups (the app's end() / dispose(), a lost connection, a start() that failed on its own), kept apart from the engine:
/// which one is the latest, and whether a connection failure is a new one.
///
/// A wrap-up runs in its own task, so until it is done the host session may still look live. A connection failure that the engine's
/// callback thread queued before the wrap-up began arrives in that gap and must not be taken for a new one: no second error, no second
/// wrap-up.
@MainActor package final class WrapUps {
    /// Wrap-ups still running; they may overlap (end() during the wrap-up after a lost connection).
    private var running = 0
    private var latest: Task<Void, Error>?

    package init() {}

    /// Runs `body` as the latest wrap-up.
    package func begin(_ body: @escaping @MainActor () async throws -> Void) -> Task<Void, Error> {
        running += 1
        let task = Task<Void, Error> { @MainActor in
            defer { self.running -= 1 }
            try await body()
        }
        latest = task
        return task
    }

    /// Whether a connection failure reported now ends a live session, rather than belonging to one that is already being wrapped up.
    package func isNewFailure(hostIsLive: Bool) -> Bool {
        hostIsLive && running == 0
    }

    /// Returns once the latest wrap-up, as of this call, is done.
    package func latestFinished() async {
        _ = await latest?.result
    }

    /// Returns once no wrap-up is running (at once when the last one is done), including one that begins while waiting.
    package func allFinished() async {
        var awaited: Task<Void, Error>?
        while let task = latest, task != awaited {
            awaited = task
            _ = await task.result
        }
    }
}
