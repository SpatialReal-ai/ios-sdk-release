import AVFoundation
import Foundation
import LiveKit
@_spi(RTC) import SpatialRealSDK
import UIKit
import os

/// The LiveKit room to join. If `avatarIdentity` is nil, the avatar is the participant whose identity is
/// `spatialreal-avatar` or who carries the `lk.publish_on_behalf` attribute.
public struct LiveKitConnection: Sendable {
    public let url: String
    public let token: String
    public let avatarIdentity: String?

    public init(url: String, token: String, avatarIdentity: String? = nil) {
        self.url = url
        self.token = token
        self.avatarIdentity = avatarIdentity
    }
}

/// LiveKit route: your agent runs in a LiveKit room and SpatialReal publishes the avatar into the same room.
/// This session subscribes only to the avatar's audio track and animation data channel and plays them in host mode.
///
/// - `mic`: `.required` (default) publishes the microphone in `start()` and throws `mic-denied` if that fails;
///   `.optional` only logs the failure; `.manual` leaves the microphone alone, so manage it yourself through `LiveKitAvatarSession.room`.
/// - `background`: whether the SDK paints the avatar pack's own background behind the avatar (default `true`).
///   Pass `false` to paint none, so your own background behind (or on) the container shows.
public struct LiveKitAvatarSessionOptions {
    public let avatarId: String
    public let credential: String
    public let container: UIView
    public let livekit: LiveKitConnection
    public let mic: MicPolicy
    public let background: Bool
    /// Sends this session's usage, latency, error and anomaly events to SpatialReal (default `true`).
    /// `false` sends nothing at all; `session.id` still exists.
    public let telemetry: Bool

    public init(avatarId: String, credential: String, container: UIView, livekit: LiveKitConnection, mic: MicPolicy = .required,
                background: Bool = true, telemetry: Bool = true) {
        self.avatarId = avatarId
        self.credential = credential
        self.container = container
        self.livekit = livekit
        self.mic = mic
        self.background = background
        self.telemetry = telemetry
    }
}

public extension SpatialReal {
    /// Creates a LiveKit route session. Avatar assets are downloaded here (as with `HostAvatarSession`); the room is not joined until `start()`.
    func createSession(_ options: LiveKitAvatarSessionOptions) async throws -> LiveKitAvatarSession {
        guard !options.livekit.url.isEmpty else { throw SpatialRealError(.invalidParams, "`livekit.url` is required.") }
        guard !options.livekit.token.isEmpty else { throw SpatialRealError(.invalidParams, "`livekit.token` is required.") }
        let format = try SessionAudioFormat(codec: .pcm16, sampleRate: LiveKitAvatarSession.sampleRate)
        var hostOptions = HostAvatarSessionOptions(avatarId: options.avatarId, credential: options.credential, container: options.container,
                                                   audioFormat: format, background: options.background, telemetry: options.telemetry)
        hostOptions.routeKind = .livekit // session.create records this as livekit
        hostOptions.routeAttributes = [
            "mic": .string(LiveKitAvatarSession.micName(options.mic)),
            "avatar_identity": .bool(options.livekit.avatarIdentity != nil),
        ]
        let host = try await createSession(hostOptions)
        return LiveKitAvatarSession(host: host, options: options)
    }
}

@MainActor public final class LiveKitAvatarSession {
    /// Sample rate of the host-mode player. WebRTC decodes Opus at 48 kHz, so the room audio normally needs no resampling.
    public static let sampleRate = 48000
    public static let defaultAvatarIdentity = "spatialreal-avatar"
    static let animationTopic = "spatialreal-animation"
    static let animationTrack = "egress-animation"
    static let audioTrack = "egress-audio"
    static let publishOnBehalf = "lk.publish_on_behalf"
    /// If a turn is open but no animation packet arrives for 3 s, the turn is treated as lost and closed.
    static let stallSeconds: TimeInterval = 3

    /// The underlying LiveKit `Room`, for your own data, microphone and UI. Don't use it to play the avatar's audio; the SDK already does that.
    public let room: Room

    private let host: HostAvatarSession
    private let options: LiveKitAvatarSessionOptions
    /// Internal so tests can send room events the way LiveKit's callbacks do.
    let bridge: RoomBridge
    private let decoder = AnimationPacketDecoder()
    private var gate: TurnGate!
    private var sink: HostSink!
    /// Telemetry of the host session (a no-op when disabled). The route records start itself (the host starts the player via routeStart and
    /// records no action); the app's end / dispose / interrupt are forwarded to the host session's public methods, which record them once.
    private let telemetry: RouteTelemetry
    /// The app's start() calls that still owe their `start` action. Whoever ends the period (the app's end() / dispose(), the room
    /// disconnect handler) settles them synchronously before anything awaits, so they land before the host's session.end.
    private let startLedger: RouteStartLedger
    private static let transport: [String: RouteTelemetryValue] = ["transport": .string("livekit")]
    /// Start point of `connect.first_data` (measured per connection: room join complete -> the avatar's first animation packet); cleared
    /// once recorded. `.infinity` until the room join completes (waiting, but this stage hasn't started yet): a packet that arrives then
    /// records 0 ms.
    private var firstDataSince: TimeInterval?
    /// Counts of the app's end() / dispose() calls and of the route's own wrap-ups (after a room disconnect, or after another start()
    /// failed): when an in-flight startRoute sees them change, it knows its failure was caused by someone else's wrap-up. The side that
    /// wraps up records error / session.end, so it is not recorded a second time here.
    private var appStops = 0
    private var roomStops = 0
    /// The latest wrap-up: by the app's end() / dispose(), by the room disconnect handler, or by a start() that failed on its own. A
    /// start() it stopped waits for it before it throws (so the host session is idle by then) and leaves the host session to it; a new
    /// start() waits for it before it begins. Set only by `beginWrapUp`, which runs it after the one still running, so it always covers
    /// every earlier one.
    private var wrapUp: Task<Void, Error>?
    /// Counts the starts that went on to open the room: a stopped start that resumes late must not close the room of a newer one.
    private var connectRuns = 0
    /// Joins in progress. Joining closes the room's previous connection first, so a disconnect event that arrives meanwhile belongs to
    /// that one (this join reports its own failure by throwing) and is skipped.
    private var joins = 0
    /// Tests replace joining and leaving the room, unsubscribing the placeholder animation video and publishing the microphone.
    var joinRoomForTesting: (@MainActor () async throws -> Void)?
    var disconnectRoomForTesting: (@MainActor () async -> Void)?
    var unsubscribeVideoForTesting: (@MainActor () async -> Void)?
    var publishMicForTesting: (@MainActor (Bool) async throws -> Void)?
    /// Reporting cadence for `packet_drops` (at most one every 30 s, reporting what was dropped since the last one).
    private var dropsWindow = DropsWindow()
    /// Frames evicted by the 200-frame cap before the first audio chunk (cumulative; the pending_frames of `packet_drops`).
    fileprivate var pendingFramesDropped = 0
    /// Host rejections: running count (any chunk may be rejected; only counted, reported per window), the value at the last report, and the
    /// most recent operation and error code.
    private var rejects = 0
    private var reportedRejects = 0
    private var lastReject: (op: String, code: String) = ("", "")
    private let logger = Logger(subsystem: "ai.spatialreal", category: "LiveKitAvatarSession")

    private var loopTask: Task<Void, Never>?
    private var stallTask: Task<Void, Never>?
    private var boundIdentity: String?
    private var audioTrack: RemoteAudioTrack?
    /// Monotonic clock (seconds).
    private var lastPacketAt: TimeInterval = 0
    private var errorListeners: [UUID: (SpatialRealError) -> Void] = [:]

    // Diagnostic counters for on-device troubleshooting (the demo prints them periodically)
    var dbgPackets = 0, dbgContentPackets = 0, dbgIdlePackets = 0, dbgAudioChunks = 0
    var dbgAudioYielded = 0, dbgFramesYielded = 0, dbgTurns = 0
    var dbgLastError: String?

    /// One-line status: room, bound avatar and per-channel counters. Intended for demos and logs; the format is not stable.
    public func debugSnapshot() -> String {
        let parts = room.remoteParticipants.keys.map(\.stringValue)
        var s = "room=\(room.connectionState) participants=\(parts) bound=\(boundIdentity ?? "-") audioTrack=\(audioTrack != nil) "
        s += "packets=\(dbgPackets) (content=\(dbgContentPackets) idle=\(dbgIdlePackets)) audioChunks=\(dbgAudioChunks) "
        s += "gateOpen=\(gate.isOpen) turns=\(dbgTurns) yielded(audio=\(dbgAudioYielded) frames=\(dbgFramesYielded)) host=\(host.state)"
        if let e = dbgLastError { s += " lastError=\(e)" }
        return s
    }

    init(host: HostAvatarSession, options: LiveKitAvatarSessionOptions) {
        self.host = host
        self.options = options
        telemetry = host.routeTelemetry
        startLedger = RouteStartLedger(telemetry)
        bridge = RoomBridge(sampleRate: Self.sampleRate)
        room = Room(delegate: bridge)
        sink = HostSink(self)
        gate = TurnGate(sink: sink)
        _ = host.onError { [weak self] e in self?.emit(e) }
    }

    /// This session's public id: a random UUID, not persisted and not tied to the end user. Every error the session
    /// reports or throws carries it as `sessionId`. Log it or show it; support uses it to find the session.
    public var id: String { host.id }

    public var state: SessionState { host.state }
    public var view: SessionView? { host.view }
    public var volume: Float {
        get { host.volume }
        set { host.volume = newValue }
    }

    public func onState(_ listener: @escaping (SessionStateChange) -> Void) -> @MainActor () -> Void { host.onState(listener) }

    public func onError(_ listener: @escaping (SpatialRealError) -> Void) -> @MainActor () -> Void {
        let id = UUID()
        errorListeners[id] = listener
        return { [weak self] in self?.errorListeners[id] = nil }
    }

    private func emit(_ e: SpatialRealError) {
        for l in errorListeners.values { l(e) }
    }

    /// Starts the host-mode player, then joins the room and applies the `mic` policy. If any step fails, the session returns to idle and the error is thrown.
    public func start() async throws {
        // The app's start is recorded by the route (in startRoute): if the room can't be joined, the host's player is already running, so
        // the host side must not count it as a success
        try await startRoute()
    }

    /// Connection stages (livekit: preconnect, join, first_data, mic, total): preconnect = starting the host player and the receive loop,
    /// join = `room.connect`, mic = publishing the microphone at start (only when `mic` is not manual), first_data = room join complete ->
    /// first animation packet (recorded in the receive loop; each stage measures only its own duration). Stages are recorded only when this
    /// start actually opened a new connection (the host was idle): calling start() again while the host is already live / connecting is not
    /// a new connection, and repeated connect.* events would break "one connect.total per connection" (the room still connects again;
    /// behavior is unchanged). A failed `action start` is recorded before the host wraps up (session.end): by this call, or, when the app's
    /// end() / dispose(), a room disconnect or another start() that failed ends the period first, by them (`startLedger`; this call then
    /// records nothing, and throws even if its own steps went through).
    private func startRoute() async throws {
        let telemetry = self.telemetry
        let ticket = startLedger.begin(opensPeriod: false)
        let stopsBefore = appStops
        // Until a running wrap-up is done the host session still looks live: joining that period would leave this start() on a session
        // that is about to end. Wait, then open a new one (e.g. start() called from the error listener after a room disconnect)
        await wrapUpFinished()
        guard startLedger.isOwed(ticket) else { // the app's end() / dispose() came meanwhile and recorded this start as cancelled
            throw telemetry.stamp(appStops != stopsBefore ? Self.cancelledError() : Self.disconnectedError())
        }
        let fresh = host.state == .idle
        if fresh { startLedger.noteOpensPeriod(ticket) }
        let started = telemetry.now()
        let stops = (app: appStops, room: roomStops)
        func stage(_ name: String, since: TimeInterval, ok: Bool = true, attributes: [String: RouteTelemetryValue]) {
            if fresh { telemetry.stage(name, since: since, ok: ok, attributes: attributes) }
        }
        do {
            try await host.routeStart()
        } catch {
            // The host session records error and session.end itself; only the route's stages are recorded here
            stage("connect.preconnect", since: started, ok: false, attributes: Self.failed(error))
            stage("connect.total", since: started, ok: false, attributes: Self.failed(error))
            startLedger.finish(ticket, ok: false, errorCode: Self.code(of: error))
            throw error
        }
        /// Stage in progress: recorded as ok:false on failure.
        var step: (name: String, since: TimeInterval)? = ("connect.preconnect", started)
        var run: Int?
        do {
            try requireOwed(ticket, appStops: stops.app)
            connectRuns += 1
            run = connectRuns
            decoder.reset()
            firstDataSince = fresh ? TimeInterval.infinity : nil
            startLoops()
            stage("connect.preconnect", since: started, attributes: Self.transport)
            let joining = telemetry.now()
            step = ("connect.join", joining)
            try await joinRoom()
            step = nil
            stage("connect.join", since: joining, attributes: Self.transport)
            try requireOwed(ticket, appStops: stops.app) // stopped meanwhile: don't publish the microphone
            // Disconnected between the join and here: the event was skipped (`joins`), so this start fails with it
            if joinRoomForTesting == nil, room.connectionState == .disconnected { throw Self.disconnectedError() }
            // first_data is measured from room join complete (per connection, excluding preconnect / join)
            if firstDataSince != nil { firstDataSince = telemetry.now() }
            telemetry.setLiveKitRoom(room.name)
            await unsubscribeAnimationVideo()
            try requireOwed(ticket, appStops: stops.app) // stopped while unsubscribing: don't open the microphone
            if options.mic != .manual {
                let opening = telemetry.now()
                step = ("connect.mic", opening)
                let failure = try await applyMicPolicy(stops: stops)
                step = nil
                // mic=optional doesn't throw when publishing fails: the stage records a failure (mic-denied without permission,
                // mic-unavailable if it fails with permission, both with an anomaly of the same name; connection-failed if the room
                // is at fault)
                stage("connect.mic", since: opening, ok: failure == nil,
                      attributes: failure.map { Self.failed(code: $0) } ?? Self.transport)
            }
            try requireOwed(ticket, appStops: stops.app)
            stage("connect.total", since: started, attributes: Self.transport)
            startLedger.finish(ticket, ok: true)
        } catch {
            let appStopped = appStops != stops.app
            let roomStopped = roomStops != stops.room
            let mapped: SpatialRealError
            if let e = error as? SpatialRealError {
                mapped = e
            } else if isStartCancelled(error, stops: stops) {
                // LiveKit also cancels its pending operations when the room disconnects: that is the disconnect, not a cancelled start
                mapped = roomStopped && !appStopped ? Self.disconnectedError(cause: error) : Self.cancelledError()
            } else {
                mapped = SpatialRealError(.connectionFailed, "Could not connect to the LiveKit room: \(error.localizedDescription)", cause: error)
            }
            // The app called end() / dispose() mid-join (LiveKit then usually throws its own error, not CancellationError): telemetry
            // records it as cancelled, and end() / dispose() wrap up the host. A wrap-up after a room disconnect (.disconnected) has
            // already recorded the error and wraps up the host. LiveKit's own error is thrown to the app unchanged.
            let telemetryCode = appStopped ? SpatialRealError.Code.cancelled.rawValue : mapped.code.rawValue
            // Record first (the session.end sent by the host wrap-up must include this error), then clean up
            if let s = step {
                // A required microphone that the room refused: start() throws mic-denied as documented, the stage names the cause
                let roomRefusedMic = !appStopped && s.name == "connect.mic" && (mapped.cause.map(Self.isRoomFailure) ?? false)
                let stepCode = roomRefusedMic ? SpatialRealError.Code.connectionFailed.rawValue : telemetryCode
                stage(s.name, since: s.since, ok: false, attributes: Self.failed(code: stepCode))
            }
            stage("connect.total", since: started, ok: false, attributes: Self.failed(code: telemetryCode))
            if mapped.code != .cancelled, !appStopped, !roomStopped {
                telemetry.error(mapped, phase: "connect", state: SessionState.idle.rawValue) // the state after the failure
            }
            startLedger.finish(ticket, ok: false, errorCode: telemetryCode)
            if appStopped || roomStopped {
                // Whoever stopped this start wraps up the host (ending it here too could win the race against the app's end() and put its
                // action after session.end). Only close the room again: the join may have completed after their disconnect
                if run == connectRuns { await teardownRoom() }
                _ = await wrapUp?.result
            } else {
                // This start failed on its own, so it ends the period: every other start() still in flight is recorded before session.end,
                // sees that it was stopped (`roomStops`), and waits for this wrap-up
                roomStops += 1
                startLedger.settleAll(errorCode: telemetryCode)
                detachRoom()
                let reason = mapped.code == .cancelled ? "cancelled" : "connect_failed"
                let task = beginWrapUp {
                    await self.disconnectRoom()
                    await self.settleHost(reason: reason, errorCode: telemetryCode)
                }
                _ = await task.result
            }
            throw telemetry.stamp(mapped)
        }
    }

    private func joinRoom() async throws {
        joins += 1
        defer { joins -= 1 }
        if let joinRoomForTesting { return try await joinRoomForTesting() }
        try await room.connect(url: options.livekit.url, token: options.livekit.token)
    }

    private func disconnectRoom() async {
        if let disconnectRoomForTesting { return await disconnectRoomForTesting() }
        await room.disconnect()
    }

    /// Starts a wrap-up that runs after the one still running. `Room.disconnect()` returns at once while an earlier call is still
    /// disconnecting, so without this order a later wrap-up could finish first: it would end the period with its own reason, and the
    /// earlier one would then end the period of the next start(). Wrap-ups only wait for earlier wrap-ups, never for a start().
    private func beginWrapUp(_ body: @escaping @MainActor () async throws -> Void) -> Task<Void, Error> {
        let pending = wrapUp
        let task = Task<Void, Error> {
            _ = await pending?.result
            try await body()
        }
        wrapUp = task
        return task
    }

    /// Returns once no wrap-up is running (at once when the last one is done).
    private func wrapUpFinished() async {
        var awaited: Task<Void, Error>?
        while let task = wrapUp, task != awaited {
            awaited = task
            _ = await task.result
        }
    }

    /// Throws when an in-flight start() no longer owes its action: the app's end() / dispose(), a room disconnect or another start() that
    /// failed already ended the period and recorded this start as failed, so it must not go on or return as if it had succeeded.
    private func requireOwed(_ ticket: Int, appStops stops: Int) throws {
        guard !startLedger.isOwed(ticket) else { return }
        throw appStops != stops ? Self.cancelledError() : Self.disconnectedError()
    }

    private nonisolated static func cancelledError(cause: Error? = nil) -> SpatialRealError {
        SpatialRealError(.cancelled, "The in-flight operation was cancelled by end() or dispose().", cause: cause)
    }

    private nonisolated static func disconnectedError(cause: Error? = nil) -> SpatialRealError {
        SpatialRealError(.connectionFailed, "The LiveKit room disconnected.", cause: cause)
    }

    /// LiveKit reports its own cancellations (a pending join or publish when the room is disconnected by this client) as
    /// `LiveKitError` of type `.cancelled`, not as `CancellationError`.
    private nonisolated static func isCancellation(_ error: Error) -> Bool {
        error is CancellationError || (error as? LiveKitError)?.type == .cancelled
    }

    /// Whether something stopped this start(): the app's end() / dispose(), or a wrap-up by the route.
    private func isStopped(since stops: (app: Int, room: Int)) -> Bool {
        appStops != stops.app || roomStops != stops.room
    }

    /// Whether a step of start() failed because that start() was cancelled. When the app cancelled the task that called start(), that
    /// wins whatever error surfaced: LiveKit turns a cancel during the WebSocket handshake into a `.network` error. LiveKit also cancels
    /// pending operations on its own (a quick reconnect while the microphone is being published), so its `.cancelled` counts only when
    /// something did stop this start. Call it from the task that runs start().
    private func isStartCancelled(_ error: Error, stops: (app: Int, room: Int)) -> Bool {
        if error is CancellationError || Task.isCancelled { return true }
        return Self.isCancellation(error) && isStopped(since: stops)
    }

    /// The app's end() / dispose(), before any await: an in-flight start() is recorded as cancelled before the host's session.end, and
    /// the period it opened ends as cancelled.
    private func stopStarts() {
        appStops += 1
        if startLedger.settleAll(errorCode: SpatialRealError.Code.cancelled.rawValue) { host.routeNoteStartCancelled() }
    }

    /// Leaves the room and stops playback.
    public func end() async throws {
        stopStarts()
        detachRoom()
        let task = beginWrapUp {
            await self.disconnectRoom()
            try await self.host.end()
        }
        try await task.value
    }

    /// The route wraps up the host session itself (connection failure, room disconnect): not counted as the app's end; `session.end` uses
    /// the reason the route gives. Only done while the host is still live; the app's end() / dispose() are recorded by those calls when
    /// they wrap up.
    private func endHost(reason: String, errorCode: String? = nil) async {
        guard host.state == .live else { return }
        try? await host.routeEnd(reason: reason, errorCode: errorCode)
    }

    /// A start() that failed on its own leaves the host session idle before it throws (as before telemetry): ends it if it is still
    /// live, or waits for an end already in progress. Records no action. (A start() stopped by someone else waits for `wrapUp`.)
    private func settleHost(reason: String, errorCode: String) async {
        try? await host.routeEnd(reason: reason, errorCode: errorCode)
    }

    /// Leaves the room and releases the view. The session can't be used afterwards.
    public func dispose() async {
        stopStarts()
        detachRoom()
        let task = beginWrapUp {
            await self.disconnectRoom()
            await self.host.dispose()
        }
        _ = await task.result
        bridge.finish()
    }

    /// Interrupts playback: drops audio and frames not yet played and returns to idle. The tail of the interrupted utterance won't reopen the turn.
    public func interrupt() throws {
        try host.interrupt()
        quietly { gate.interrupt() }
    }

    /// Turns the microphone published to the room on or off (requires microphone permission). Throws `SpatialRealError` (mic-denied,
    /// mic-unavailable, connection-failed or cancelled, the LiveKit error as `cause`) carrying the session id.
    public func setMicrophone(enabled: Bool) async throws {
        let action = enabled ? "mic_enable" : "mic_disable"
        do {
            try await publishMicrophone(enabled)
            telemetry.action(action)
        } catch {
            let mapped = Self.micError(error, enabled: enabled, permissionGranted: Self.recordPermissionGranted())
            // Only a microphone failure is a microphone anomaly, not a room that isn't joined or doesn't permit publishing
            if mapped.code == .micDenied || mapped.code == .micUnavailable { micFailed() }
            telemetry.action(action, ok: false, errorCode: mapped.code.rawValue)
            throw telemetry.stamp(mapped)
        }
    }

    private func publishMicrophone(_ enabled: Bool) async throws {
        if let publishMicForTesting { return try await publishMicForTesting(enabled) }
        try await room.localParticipant.setMicrophone(enabled: enabled)
    }

    // MARK: - Telemetry

    private static func code(of error: Error) -> String {
        if let e = error as? SpatialRealError { return e.code.rawValue }
        return error is CancellationError ? SpatialRealError.Code.cancelled.rawValue : "unknown"
    }

    private static func failed(_ error: Error) -> [String: RouteTelemetryValue] {
        failed(code: code(of: error))
    }

    private static func failed(code: String) -> [String: RouteTelemetryValue] {
        ["transport": .string("livekit"), "error_code": .string(code)]
    }

    /// `mic` for `session.create` (same values as the conversation session).
    nonisolated static func micName(_ mic: MicPolicy) -> String {
        mic == .required ? "required" : mic == .optional ? "optional" : "manual"
    }

    /// Once per second (the same loop as the stall check) and when cleaning up the room: packets newly dropped by the decoder and buffers
    /// dropped on the audio thread. Reported only when there is something new.
    private func reportWindow() {
        if let r = dropsWindow.take(decoder.drops.contract(pendingFrames: pendingFramesDropped), now: ProcessInfo.processInfo.systemUptime) {
            telemetry.anomaly("packet_drops", value: Double(r.value), unit: .count, measures: DropsWindow.measures(r.drops))
        }
        let unsupported = bridge.takeUnsupportedAudioBuffers()
        if unsupported > 0 { telemetry.anomaly("pcm_format_unsupported", value: Double(unsupported), unit: .count) }
        if rejects != reportedRejects {
            let fresh = rejects &- reportedRejects
            reportedRejects = rejects
            telemetry.anomaly("host_yield_rejected", value: Double(fresh), unit: .count,
                              measures: ["op": .string(lastReject.op), "code": .string(lastReject.code)])
        }
    }

    /// A turn whose animation arrived but which ended without a single audio chunk (`ms`: how long the turn was open). The turn never
    /// entered the host's turn ledger (the host-mode PCM session opens a turn only on the first audio chunk), so the route emits
    /// `turn_without_audio` (with turn_id) and a `turn` with outcome dropped.
    fileprivate func turnWithoutAudio(ms: Int) {
        telemetry.turnWithoutAudio(ms: Double(ms))
        // iOS has no AudioContext; the equivalent is the avatar's audio track never being bound, so there is no sound to get
        if audioTrack == nil { telemetry.anomaly("no_audio_context") }
    }

    /// The end-of-turn marker was rejected by the host (`turn_end_failed`, reason = error code). At most once per turn; not counted per
    /// window.
    fileprivate func turnEndFailed(_ error: Error) {
        telemetry.anomaly("turn_end_failed", measures: ["reason": .string(Self.code(of: error))])
    }

    /// Publishing the microphone failed and the room is not at fault (`isRoomFailure`): no recording permission counts as `mic_denied` (reason permission); failing with permission
    /// (device busy, can't open) counts as `mic_unavailable` (reason publish_failed). Permission is checked only once, on failure.
    private func micFailed() {
        if Self.recordPermissionGranted() {
            telemetry.anomaly("mic_unavailable", measures: ["reason": .string("publish_failed")])
        } else {
            telemetry.anomaly("mic_denied", measures: ["reason": .string("permission")])
        }
    }

    /// Maps a `setMicrophone(enabled:)` failure to the error the app gets (with the original as `cause`). Enabling uses the same rule
    /// as publishing at start (`applyMicPolicy`): no recording permission is `mic-denied`, failing with permission is `mic-unavailable`.
    /// A failure of the room (not joined, publishing not permitted by the token, network) and disabling (unpublishing) are
    /// `connection-failed`, as Agora's channel update. A cancellation, LiveKit's own included, is `cancelled`, not a microphone failure.
    /// Pure: the permission is passed in.
    nonisolated static func micError(_ error: Error, enabled: Bool, permissionGranted: Bool) -> SpatialRealError {
        if let e = error as? SpatialRealError { return e }
        if isCancellation(error) { return cancelledError(cause: error) }
        if enabled, !isRoomFailure(error) {
            return SpatialRealError(permissionGranted ? .micUnavailable : .micDenied,
                                    "Could not publish the microphone: \(error.localizedDescription)", cause: error)
        }
        return SpatialRealError(.connectionFailed, "Could not \(enabled ? "publish" : "unpublish") the microphone: \(error.localizedDescription)",
                                cause: error)
    }

    /// LiveKit errors that come from the room or the connection: publishing failed without the microphone being at fault (most are thrown
    /// before it is even opened).
    private nonisolated static func isRoomFailure(_ error: Error) -> Bool {
        guard let type = (error as? LiveKitError)?.type else { return false }
        switch type {
        case .invalidState, .insufficientPermissions, .network, .timedOut, .webRTC, .validation, .serviceNotFound, .duplicateIdentity,
             .serverShutdown, .participantRemoved, .roomDeleted, .stateMismatch, .joinFailure, .serverPingTimedOut:
            return true
        default:
            return false
        }
    }

    private static func micFailureCode() -> String {
        (recordPermissionGranted() ? SpatialRealError.Code.micUnavailable : SpatialRealError.Code.micDenied).rawValue
    }

    private static func recordPermissionGranted() -> Bool {
        if #available(iOS 17.0, *) { return AVAudioApplication.shared.recordPermission == .granted }
        return AVAudioSession.sharedInstance().recordPermission == .granted
    }

    /// Only counts on the hot path; `host_yield_rejected` is reported per window by `reportWindow`.
    fileprivate func yieldRejected(_ op: String, _ error: Error) {
        rejects &+= 1
        lastReject = (op, Self.code(of: error))
    }

    /// Wrap-ups that aren't anomalies (interrupt, leaving, restart): turns closed during these don't report `turn_without_audio`.
    private func quietly(_ body: () -> Void) {
        sink.quiet = true
        body()
        sink.quiet = false
    }

    // MARK: - Room events (handled on the main thread in arrival order)

    private func startLoops() {
        loopTask?.cancel()
        // A new stream every time: cancelling the task that iterates an AsyncStream finishes that stream for good
        let events = bridge.restart()
        loopTask = Task { [weak self] in
            for await ev in events {
                guard let self, !Task.isCancelled else { return }
                if self.joins > 0, case .disconnected = ev { continue }
                self.handle(ev)
            }
        }
        stallTask?.cancel()
        stallTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self else { return }
                let idle = ProcessInfo.processInfo.systemUptime - self.lastPacketAt
                if self.gate.isOpen, idle > Self.stallSeconds {
                    self.telemetry.anomaly("receiver_stalled", value: (idle * 1000).rounded(), unit: .ms,
                                           measures: ["reason": .string("no_animation_packets")])
                    self.gate.reset()
                }
                self.reportWindow()
            }
        }
    }

    private func identity(_ p: Participant?) -> String? { p?.identity?.stringValue }

    private func isAvatar(_ p: Participant?) -> Bool {
        guard let p, let id = identity(p) else { return false }
        if let wanted = options.livekit.avatarIdentity { return id == wanted }
        return id == Self.defaultAvatarIdentity || p.attributes[Self.publishOnBehalf] != nil
    }

    private func isBoundOrFree(_ p: Participant?) -> Bool {
        guard let bound = boundIdentity else { return true }
        return identity(p) == bound
    }

    func handle(_ ev: RoomEvent) {
        switch ev {
        case let .audio(pcm):
            dbgAudioChunks += 1
            gate.audio(pcm)
        case let .data(participant, topic, data):
            guard topic == Self.animationTopic, isAvatar(participant), isBoundOrFree(participant) else { return }
            if boundIdentity == nil { boundIdentity = identity(participant) }
            if let t = firstDataSince {
                firstDataSince = nil
                telemetry.stage("connect.first_data", since: min(t, telemetry.now()), attributes: Self.transport)
            }
            lastPacketAt = ProcessInfo.processInfo.systemUptime
            dbgPackets += 1
            let f = data.count >= 5 ? Int(data[data.startIndex]) : 0
            if f & PacketFlag.idle != 0 { dbgIdlePackets += 1 } else if f & (PacketFlag.transition | PacketFlag.transitionEnd) == 0 { dbgContentPackets += 1 }
            if let d = decoder.decode(data) {
                if d.resync { quietly { gate.reset() } } // already counted as resync in packet_drops
                gate.frame(d.flags, d.messages)
            }
        case let .subscribed(participant, publication):
            guard isAvatar(participant), isBoundOrFree(participant) else { return }
            if let t = publication.track as? RemoteAudioTrack, publication.name == Self.audioTrack || publication.kind == .audio {
                guard audioTrack == nil else { return }
                boundIdentity = identity(participant)
                t.volume = 0 // the host-mode player plays this track, so mute WebRTC's own playback
                t.add(audioRenderer: bridge)
                audioTrack = t
                logger.info("bound avatar '\(self.boundIdentity ?? "", privacy: .public)' audio track '\(publication.name, privacy: .public)'")
            } else if publication.kind == .video, publication.name == Self.animationTrack {
                Task { try? await publication.set(subscribed: false) } // animation arrives over the data channel; unsubscribe the placeholder VP8 video track to save bandwidth
            }
        case let .published(participant, publication):
            if isAvatar(participant), publication.name == Self.animationTrack {
                Task { try? await publication.set(subscribed: false) }
            }
        case let .unsubscribed(publication):
            if let t = publication.track as? RemoteAudioTrack, t === audioTrack {
                detachAudio()
                quietly { gate.reset() }
                decoder.reset()
            }
        case let .participantLeft(participant):
            if identity(participant) == boundIdentity {
                if host.state == .live { telemetry.anomaly("avatar_left") }
                detachAudio()
                boundIdentity = nil
                quietly { gate.reset() }
                decoder.reset()
            }
        case let .subscribeFailed(participant, errorType):
            guard isAvatar(participant) else { return }
            telemetry.anomaly("subscribe_failed", value: 1, unit: .count, measures: ["code": .int(errorType)])
        case let .movedRoom(name):
            telemetry.setLiveKitRoom(name) // the server moved the local participant to another room
        case let .disconnected(error):
            if host.state == .live {
                let detail = error.map { ": \($0.localizedDescription)" } ?? ""
                let e = SpatialRealError(.connectionFailed, "LiveKit room disconnected\(detail).", cause: error)
                // The route's own errors don't go through the host session: record them here and stamp the session id here
                let starting = startLedger.owesOpeningStart
                telemetry.error(e, phase: starting ? "connect" : "live", state: (starting ? SessionState.idle : host.state).rawValue)
                emit(telemetry.stamp(e))
                roomStops += 1 // mid-start (disconnected while publishing the mic): that failure won't record a second error
                // An in-flight start() fails with this disconnect: record it now, before the wrap-up below sends session.end
                startLedger.settleAll(errorCode: e.code.rawValue)
                // The route wraps up on its own: not the app's end; session.end's reason is disconnected
                _ = beginWrapUp {
                    await self.teardownRoom()
                    await self.endHost(reason: "disconnected", errorCode: e.code.rawValue)
                }
            }
        }
    }

    private func unsubscribeAnimationVideo() async {
        if let unsubscribeVideoForTesting { return await unsubscribeVideoForTesting() }
        for p in room.remoteParticipants.values where isAvatar(p) {
            for pub in p.trackPublications.values where pub.name == Self.animationTrack {
                if let r = pub as? RemoteTrackPublication { try? await r.set(subscribed: false) }
            }
        }
    }

    /// Publishes the microphone according to the `mic` policy. Returns nil when it was published (or is manual), and the error code of the
    /// failure when mic=optional fails. Once something stopped this start, any error is that stop: publishing on a room that was just
    /// closed fails with whatever LiveKit finds missing first, which says nothing about the microphone.
    private func applyMicPolicy(stops: (app: Int, room: Int)) async throws -> String? {
        if options.mic == .manual { return nil }
        do {
            try await publishMicrophone(true)
            return nil
        } catch where isStopped(since: stops) || isStartCancelled(error, stops: stops) {
            throw CancellationError()
        } catch {
            // Only a microphone failure is a microphone anomaly, not a room that doesn't permit publishing (as in setMicrophone)
            let roomFailed = Self.isRoomFailure(error)
            if !roomFailed { micFailed() }
            if options.mic == .required { throw SpatialRealError(.micDenied, "Could not publish the microphone: \(error.localizedDescription)", cause: error) }
            logger.warning("microphone not published (mic=optional): \(error.localizedDescription, privacy: .public)")
            return roomFailed ? SpatialRealError.Code.connectionFailed.rawValue : Self.micFailureCode()
        }
    }

    private func detachAudio() {
        if let t = audioTrack { t.remove(audioRenderer: bridge) }
        audioTrack = nil
        bridge.flushAudio()
    }

    private func teardownRoom() async {
        detachRoom()
        await disconnectRoom()
    }

    /// The part of leaving the room that doesn't wait: stops the receive loops and drops the open turn.
    private func detachRoom() {
        detachAudio()
        boundIdentity = nil
        firstDataSince = nil
        stallTask?.cancel(); stallTask = nil
        loopTask?.cancel(); loopTask = nil
        quietly { gate.reset() }
        reportWindow()
    }

    /// Host-mode pipeline behind the turn gate. The host session doesn't accept an empty chunk to open a turn, so the
    /// turn opens in the player only when the first audio chunk arrives. Frames that arrive earlier are buffered (the
    /// most recent 200 are kept) and fed in right after that first audio chunk.
    @MainActor private final class HostSink: TurnSink {
        private unowned let session: LiveKitAvatarSession
        private var audioStarted = false
        private var pending: [Data] = []
        /// Frames received in this turn and when the turn opened (monotonic clock). Frames evicted by the 200-frame cap before the first
        /// audio chunk go straight into the session's total (the pending_frames of `packet_drops`).
        private var turnFrames = 0
        private var openedAt: TimeInterval = 0
        /// When true, closed turns aren't treated as anomalies (interrupt, avatar leaving, room cleanup).
        var quiet = false

        init(_ session: LiveKitAvatarSession) { self.session = session }

        func open() {
            audioStarted = false
            pending.removeAll()
            turnFrames = 0
            openedAt = ProcessInfo.processInfo.systemUptime
            session.dbgTurns += 1
        }

        func audio(_ pcm: Data, end: Bool) {
            if pcm.isEmpty, !end || !audioStarted { return }
            guard session.host.state == .live else { return }
            do {
                try session.host.yieldAudioData(pcm, end: end)
                session.dbgAudioYielded += 1
            } catch {
                session.dbgLastError = "yieldAudioData: \(error.localizedDescription)"
                session.logger.warning("yieldAudioData: \(error.localizedDescription, privacy: .public)")
                // The chunk carrying the end marker was rejected: this turn can't close (turn_end_failed); other rejections are counted per
                // chunk and reported per window
                if end { session.turnEndFailed(error) } else { session.yieldRejected("audio", error) }
                return
            }
            if !audioStarted {
                audioStarted = true
                if !pending.isEmpty {
                    let copy = pending
                    pending.removeAll()
                    frames(copy)
                }
            }
        }

        func frames(_ messages: [Data]) {
            if !audioStarted {
                turnFrames += messages.count
                pending.append(contentsOf: messages)
                if pending.count > 200 {
                    session.pendingFramesDropped &+= pending.count - 200
                    pending.removeFirst(pending.count - 200)
                }
                return
            }
            guard session.host.state == .live else { return }
            do {
                try session.host.yieldFramesData(messages)
                session.dbgFramesYielded += messages.count
            } catch {
                session.dbgLastError = "yieldFramesData: \(error.localizedDescription)"
                session.logger.warning("yieldFramesData: \(error.localizedDescription, privacy: .public)")
                session.yieldRejected("frames", error)
            }
        }

        func close() {
            if !audioStarted, turnFrames > 0, !quiet, session.host.state == .live {
                session.turnWithoutAudio(ms: Int(((ProcessInfo.processInfo.systemUptime - openedAt) * 1000).rounded()))
            }
            audioStarted = false
            pending.removeAll()
            turnFrames = 0
        }
    }
}

/// Room events carried from LiveKit's callback threads to the session's main-thread stream. `RoomBridge` produces
/// them and also acts as the remote audio track's renderer, extracting PCM.
enum RoomEvent: @unchecked Sendable {
    case audio(Data)
    case data(RemoteParticipant?, String, Data)
    case subscribed(RemoteParticipant, RemoteTrackPublication)
    case published(RemoteParticipant, RemoteTrackPublication)
    case unsubscribed(RemoteTrackPublication)
    case participantLeft(RemoteParticipant)
    /// Subscription failed (telemetry): the participant and the raw value of `LiveKitErrorType`.
    case subscribeFailed(RemoteParticipant, Int)
    /// The local participant was moved to this room (telemetry `livekit_room`).
    case movedRoom(String)
    case disconnected(LiveKitError?)
}

/// The current event stream. The session opens a new one per start; events sent while none is open are dropped.
final class RoomEventPipe: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: AsyncStream<RoomEvent>.Continuation?

    func send(_ ev: RoomEvent) {
        lock.lock(); defer { lock.unlock() }
        continuation?.yield(ev)
    }

    /// Finishes the previous stream and opens a new one.
    func restart() -> AsyncStream<RoomEvent> {
        let (stream, next) = AsyncStream<RoomEvent>.makeStream()
        lock.lock(); defer { lock.unlock() }
        continuation?.finish()
        continuation = next
        return stream
    }

    func finish() {
        lock.lock(); defer { lock.unlock() }
        continuation?.finish()
        continuation = nil
    }
}

final class RoomBridge: NSObject, RoomDelegate, AudioRenderer, @unchecked Sendable {
    private let pipe: RoomEventPipe
    private let converter: PcmConverter

    init(sampleRate: Int) {
        let pipe = RoomEventPipe()
        self.pipe = pipe
        converter = PcmConverter(targetRate: sampleRate) { chunk in pipe.send(.audio(chunk)) }
        super.init()
    }

    func send(_ ev: RoomEvent) { pipe.send(ev) }
    func restart() -> AsyncStream<RoomEvent> { pipe.restart() }

    func flushAudio() { converter.flush() }
    func takeUnsupportedAudioBuffers() -> Int { converter.takeUnsupported() }
    func finish() { pipe.finish() }

    // AudioRenderer
    func render(pcmBuffer: AVAudioPCMBuffer) { converter.push(pcmBuffer) }

    // RoomDelegate
    func room(_ room: Room, participant: RemoteParticipant, didSubscribeTrack publication: RemoteTrackPublication) {
        send(.subscribed(participant, publication))
    }

    func room(_ room: Room, participant: RemoteParticipant, didUnsubscribeTrack publication: RemoteTrackPublication) {
        send(.unsubscribed(publication))
    }

    func room(_ room: Room, participant: RemoteParticipant, didFailToSubscribeTrackWithSid trackSid: Track.Sid, error: LiveKitError) {
        send(.subscribeFailed(participant, error.type.rawValue))
    }

    func room(_ room: Room, participant: RemoteParticipant, didPublishTrack publication: RemoteTrackPublication) {
        send(.published(participant, publication))
    }

    func room(_ room: Room, participant: RemoteParticipant?, didReceiveData data: Data, forTopic topic: String, encryptionType: EncryptionType) {
        send(.data(participant, topic, data))
    }

    func room(_ room: Room, participantDidDisconnect participant: RemoteParticipant) {
        send(.participantLeft(participant))
    }

    func room(_ room: Room, didMoveToRoomNamed roomName: String) {
        send(.movedRoom(roomName))
    }

    func room(_ room: Room, didDisconnectWithError error: LiveKitError?) {
        send(.disconnected(error))
    }
}

extension DropsWindow {
    /// Measures of `packet_drops` other than value: the contract's nested object
    /// `drops: {envelope, inflate, gap, duplicate, resync, pending_frames, invalid}`.
    static func measures(_ drops: [String: Int]) -> [String: RouteTelemetryValue] {
        ["drops": .object(drops.mapValues { .int($0) })]
    }
}
