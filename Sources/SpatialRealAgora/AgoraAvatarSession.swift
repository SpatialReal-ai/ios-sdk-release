import AgoraRtcKit
import AVFoundation
import Foundation
@_spi(RTC) import SpatialRealSDK
import SpatialRealAgoraSEI
import UIKit
import os

/// How the session gets into the Agora channel.
///
/// - `join`: the SDK creates its own engine (live-broadcasting profile, broadcaster role) and joins the channel.
///   Use this when your app only uses Agora to show the avatar.
/// - `shared`: your app already has an `AgoraRtcEngineKit` in the channel (one engine per app; for example an agent
///   app that joins itself to publish the microphone). The SDK takes over only the engine's encoded video frame
///   callback (`setEncodedVideoFrameDelegate`), mutes the avatar user's audio, and subscribes to its encoded frames
///   only. Joining and leaving, the microphone, and the engine delegate stay with your app. The channel must use the
///   live-broadcasting profile with the broadcaster role (the audience role adds 0.3–0.4 s of buffering).
///
/// `avatarUid` is required: the avatar's uid in the channel (the one your server-side agent chose when it started the
/// avatar, 1...4294967295). Video from any other uid is ignored. `uid` is the local uid; 0 lets Agora assign one.
public enum AgoraConnection {
    case join(appId: String, channel: String, token: String?, avatarUid: UInt, uid: UInt = 0)
    case shared(engine: AgoraRtcEngineKit, avatarUid: UInt)

    var avatarUid: UInt {
        switch self {
        case let .join(_, _, _, avatarUid, _): return avatarUid
        case let .shared(_, avatarUid): return avatarUid
        }
    }
}

/// Options for the Agora route. Your server-side agent asks SpatialReal to publish the avatar into an Agora channel.
/// The SEI of the avatar's H.264 video carries both the animation and the avatar's speech audio (Opus, with a sample
/// timeline). The SDK reads the SEI from the encoded frame callback and plays it in host mode, so audio and lip sync
/// share one sample clock. The avatar user's regular Agora audio track is not played.
///
/// - `mic` (`.join` only): `.required` (default) publishes the microphone on join and throws `mic-denied` without
///   permission; `.optional` skips publishing when permission is missing; `.manual` leaves the microphone alone so you
///   can drive it through `AgoraAvatarSession.engine`. With `.shared`, your app fully owns the microphone.
/// - `background`: whether the SDK paints the avatar pack's own background behind the avatar (default `true`).
///   Pass `false` to paint none, so your own background behind (or on) the container shows.
public struct AgoraAvatarSessionOptions {
    public let avatarId: String
    public let credential: String
    public let container: UIView
    public let agora: AgoraConnection
    public let mic: MicPolicy
    public let background: Bool
    /// Sends this session's usage, latency, error and anomaly events to SpatialReal (default `true`).
    /// `false` sends nothing at all; `session.id` still exists.
    public let telemetry: Bool

    public init(avatarId: String, credential: String, container: UIView, agora: AgoraConnection, mic: MicPolicy = .required,
                background: Bool = true, telemetry: Bool = true) {
        self.avatarId = avatarId
        self.credential = credential
        self.container = container
        self.agora = agora
        self.mic = mic
        self.background = background
        self.telemetry = telemetry
    }
}

public extension SpatialReal {
    /// Creates an Agora-route session. Avatar assets are downloaded here (as with `HostAvatarSession`). With `.join`
    /// the engine is created here; the channel is joined only in `start()`.
    func createSession(_ options: AgoraAvatarSessionOptions) async throws -> AgoraAvatarSession {
        let avatarUid = options.agora.avatarUid
        guard avatarUid > 0, avatarUid <= UInt(UInt32.max) else { throw SpatialRealError(.invalidParams, "`agora.avatarUid` must be 1...4294967295.") }
        if case let .join(appId, channel, _, _, _) = options.agora {
            guard !appId.isEmpty else { throw SpatialRealError(.invalidParams, "`agora.appId` is required.") }
            guard !channel.isEmpty else { throw SpatialRealError(.invalidParams, "`agora.channel` is required.") }
        }
        let format = try SessionAudioFormat(codec: .pcm16, sampleRate: AgoraAvatarSession.sampleRate)
        var hostOptions = HostAvatarSessionOptions(avatarId: options.avatarId, credential: options.credential, container: options.container,
                                                   audioFormat: format, background: options.background, telemetry: options.telemetry)
        hostOptions.routeKind = .agora // session.create records this as agora
        switch options.agora {
        case .join:
            hostOptions.routeAttributes = ["agora_mode": .string("join"), "mic": .string(AgoraAvatarSession.micName(options.mic))]
        case .shared:
            // The app owns the microphone: no mic
            hostOptions.routeAttributes = ["agora_mode": .string("shared")]
        }
        let host = try await createSession(hostOptions)
        return AgoraAvatarSession(host: host, options: options)
    }
}

@MainActor public final class AgoraAvatarSession {
    /// Sample rate of the host-mode player: the Opus audio in the SEI is 48 kHz mono.
    public static let sampleRate = 48000
    static let joinTimeout: TimeInterval = 15

    /// The underlying Agora engine; with `.shared` it is the one you passed in. Use it for your own microphone, data and
    /// UI. Do not replace its encoded video frame delegate or unmute the avatar user's audio (the SDK owns both).
    /// With `.join`, the SDK is the engine's delegate.
    public let engine: AgoraRtcEngineKit

    private let host: HostAvatarSession
    private let options: AgoraAvatarSessionOptions
    private let ownsEngine: Bool
    private let bridge: AgoraBridge
    private var timeline: SourceTimeline!
    private var sink: HostSink!
    private let logger = Logger(subsystem: "ai.spatialreal", category: "AgoraAvatarSession")

    private var tickTask: Task<Void, Never>?
    /// The join in progress and whether there is a channel to leave (`.join` only).
    private let channelJoin = ChannelJoin()
    private var errorListeners: [UUID: (SpatialRealError) -> Void] = [:]
    private var configuredUid: UInt?

    /// Telemetry of the host session (a no-op when disabled). The route records start itself (the host starts the player via routeStart and
    /// records no action); the app's end / dispose / interrupt are forwarded to the host session's public methods, which record them once;
    /// server interrupts go through routeInterrupt.
    private let telemetry: RouteTelemetry
    /// The app's start() calls that still owe their `start` action. Whoever ends the period (the app's end() / dispose(), the
    /// connection-failed handler) settles them synchronously before anything awaits, so they land before the host's session.end.
    private let startLedger: RouteStartLedger
    /// Count of the app's end() / dispose() calls: when an in-flight startRoute sees it change, its failure was caused by the app's
    /// wrap-up, so telemetry records it as cancelled (no error event) and end() / dispose() wrap up the host.
    private var appStops = 0
    /// Count of the route's own wrap-ups (after a lost connection, or after another start() failed): when an in-flight startRoute sees it
    /// change, that wrap-up already recorded the error and wraps up the host.
    private var lostStops = 0
    /// Wrap-ups: by the app's end() / dispose(), by the connection-failed handler, or by a start() that failed on its own. A start() one of
    /// them stopped waits for it before it throws (so the host session is idle by then) and leaves the channel and the host session to it;
    /// a new start() waits for it before it begins.
    private let wrapUps = WrapUps()
    private static let transport: [String: RouteTelemetryValue] = ["transport": .string("agora")]
    /// Start point of `connect.first_data` (measured per connection: end of the previous stage -> first SEI batch; for `.join` that is
    /// channel join complete, for `.shared` the end of preconnect); cleared once recorded. `.infinity` until the previous stage ends
    /// (waiting, but this stage hasn't started yet): SEI that arrives then records 0 ms.
    private var firstDataSince: TimeInterval?
    private var channelReported = false
    /// SEI drop totals (counted per batch on the callback thread, summed on the main thread) and the `packet_drops` reporting cadence (at
    /// most one every 30 s).
    private var drops = SeiDrops()
    private var dropsWindow = DropsWindow()
    /// `rtt_high`: since when the round-trip time has stayed above the threshold (`.join` only; `reportRtcStats` fires every 2 s).
    private var rttHighSince: TimeInterval?
    /// Timeline stats at the last report (for deltas).
    private var reportedStats = SourceTimeline.Stats()
    /// Start of the audio-less carrier run already reported as `receiver_stalled` (sei_without_audio): reported once per run.
    private var reportedWithoutAudioSince: TimeInterval?
    private var ticks = 0
    /// Host rejections: running count (any chunk may be rejected; only counted, reported per window), the value at the last report, and the
    /// most recent operation and error code.
    private var rejects = 0
    private var reportedRejects = 0
    private var lastReject: (op: String, code: String) = ("", "")

    // Diagnostic counters (printed periodically by the demo).
    var dbgSeiFrames = 0, dbgPayloads = 0, dbgBadPayloads = 0, dbgTurns = 0, dbgAudioYielded = 0, dbgFramesYielded = 0
    var dbgLastError: String?

    init(host: HostAvatarSession, options: AgoraAvatarSessionOptions) {
        self.host = host
        self.options = options
        telemetry = host.routeTelemetry
        startLedger = RouteStartLedger(telemetry)
        bridge = AgoraBridge(avatarUid: options.agora.avatarUid)
        switch options.agora {
        case let .join(appId, _, _, _, _):
            let config = AgoraRtcEngineConfig()
            config.appId = appId
            config.channelProfile = .liveBroadcasting
            engine = AgoraRtcEngineKit.sharedEngine(with: config, delegate: bridge)
            ownsEngine = true
        case let .shared(engine, _):
            self.engine = engine
            ownsEngine = false
        }
        sink = HostSink(self)
        timeline = SourceTimeline(sink: sink, makeDecoder: { try RtcOpusDecoder() })
        bridge.session = self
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

    /// The avatar's uid (`options.agora.avatarUid`).
    public var avatarUid: UInt { options.agora.avatarUid }

    public func onState(_ listener: @escaping (SessionStateChange) -> Void) -> @MainActor () -> Void { host.onState(listener) }

    public func onError(_ listener: @escaping (SpatialRealError) -> Void) -> @MainActor () -> Void {
        let id = UUID()
        errorListeners[id] = listener
        return { [weak self] in self?.errorListeners[id] = nil }
    }

    private func emit(_ e: SpatialRealError) {
        for l in errorListeners.values { l(e) }
    }

    /// One-line status: bound uid, SEI and turn counters, source timeline stats. For demos and logs only; the format
    /// is not stable.
    public func debugSnapshot() -> String {
        let st = timeline.stats
        var s = "joined=\(channelJoin.joined) avatarUid=\(options.agora.avatarUid) sei=\(dbgSeiFrames) payloads=\(dbgPayloads) bad=\(dbgBadPayloads) "
        s += "streams=\(st.streams) turnsEnded=\(st.turnsEnded) serverInterrupts=\(st.serverInterrupts) stalled=\(st.stalled) "
        s += "packets=\(st.packets) concealed=\(st.concealedPackets) frames=\(st.frames) out(samples=\(st.samplesOut) frames=\(st.framesOut)) "
        s += "noAudio=\(st.withoutAudio) invalid=\(st.invalid) decodeErrors=\(st.decodeErrors) yielded(audio=\(dbgAudioYielded) frames=\(dbgFramesYielded)) host=\(host.state)"
        if let e = dbgLastError { s += " lastError=\(e)" }
        return s
    }

    /// Starts the host player, then takes over the encoded frame callback. With `.join`, joins the channel as
    /// broadcaster and publishes the microphone according to `mic`. If any step fails, the session returns to idle
    /// and the error is thrown.
    public func start() async throws {
        // The app's start is recorded by the route (in startRoute): if the channel can't be joined, the host's player is already running,
        // so the host side must not count it as a success
        try await startRoute()
    }

    /// Connection stages (agora: preconnect, join, first_data, mic, total): preconnect = starting the host player, taking over the
    /// encoded-frame callback and configuring the avatar user; only `.join` has mic (when the microphone is published at start and `mic` is
    /// not manual) and join (`joinChannel` to `didJoinChannel`); first_data = end of the previous stage -> first SEI batch (recorded in
    /// `handle(_:)`; each stage measures only its own duration). Stages are recorded only when this start actually opened a new connection
    /// (the host was idle): calling start() again while the host is already live / connecting is not a new connection (one connect.total
    /// per connection; everything else still runs, behavior is unchanged). A failed `action start` is recorded before the host wraps up
    /// (session.end): by this call, or, when the app's end() / dispose(), a lost connection or another start() that failed ends the period
    /// first, by them (`startLedger`; this call then records nothing, and throws even if its own steps went through).
    private func startRoute() async throws {
        let ticket = startLedger.begin(opensPeriod: false)
        let stopsBefore = appStops
        // Until a running wrap-up is done the host session still looks live: joining that period would leave this start() on a session
        // that is about to end. Wait, then open a new one (e.g. start() called from the error listener after a lost connection)
        await wrapUps.allFinished()
        guard startLedger.isOwed(ticket) else { // the app's end() / dispose() came meanwhile and recorded this start as cancelled
            throw telemetry.stamp(appStops != stopsBefore ? Self.cancelledError() : Self.lostError())
        }
        let fresh = host.state == .idle
        if fresh { startLedger.noteOpensPeriod(ticket) }
        let started = telemetry.now()
        let stops = (app: appStops, lost: lostStops)
        do {
            try await host.routeStart()
        } catch {
            // The host session records error and session.end itself; only the route's stages are recorded here
            stage(fresh, "connect.preconnect", since: started, ok: false, attributes: Self.failed(error))
            stage(fresh, "connect.total", since: started, ok: false, attributes: Self.failed(error))
            startLedger.finish(ticket, ok: false, errorCode: Self.code(of: error))
            throw error
        }
        var preconnected = false
        do {
            try requireOwed(ticket, appStops: stops.app)
            timeline.reset()
            sink.close()
            firstDataSince = fresh ? TimeInterval.infinity : nil
            startTicks()
            guard engine.setEncodedVideoFrameDelegate(bridge) else {
                throw SpatialRealError(.connectionFailed, "Agora refused the encoded video frame delegate.")
            }
            configureAvatar(options.agora.avatarUid)
            preconnected = true
            stage(fresh, "connect.preconnect", since: started, attributes: Self.transport)
            if case let .join(_, channel, token, _, uid) = options.agora {
                telemetry.setAgoraChannel(channel)
                channelReported = true
                // records connect.mic / connect.join itself
                try await join(channel: channel, token: token, uid: uid, fresh: fresh, ticket: ticket, appStops: stops.app)
            }
            try requireOwed(ticket, appStops: stops.app)
            // first_data is measured from the end of the previous stage (join for .join, preconnect for .shared)
            if firstDataSince != nil { firstDataSince = telemetry.now() }
            stage(fresh, "connect.total", since: started, attributes: Self.transport)
            startLedger.finish(ticket, ok: true)
        } catch {
            let mapped: SpatialRealError
            if let e = error as? SpatialRealError {
                mapped = e
            } else if error is CancellationError {
                mapped = Self.cancelledError()
            } else {
                mapped = SpatialRealError(.connectionFailed, "Could not join the Agora channel: \(error.localizedDescription)", cause: error)
            }
            // The app called end() / dispose() mid-join (the join may then fail with its own error, not CancellationError): telemetry
            // records it as cancelled, with no error event, and end() / dispose() wrap up the host. A wrap-up after a lost connection has
            // already recorded the error and wraps up the host. The error thrown to the app is unchanged.
            let appStopped = appStops != stops.app
            let lostStopped = lostStops != stops.lost
            let telemetryCode = appStopped ? SpatialRealError.Code.cancelled.rawValue : mapped.code.rawValue
            // Record first (the session.end sent by the host wrap-up must include this error), then clean up
            if !preconnected { stage(fresh, "connect.preconnect", since: started, ok: false, attributes: Self.failed(code: telemetryCode)) }
            stage(fresh, "connect.total", since: started, ok: false, attributes: Self.failed(code: telemetryCode))
            if mapped.code != .cancelled, !appStopped, !lostStopped {
                telemetry.error(mapped, phase: "connect", state: SessionState.idle.rawValue) // the state after the failure
            }
            startLedger.finish(ticket, ok: false, errorCode: telemetryCode)
            if appStopped || lostStopped {
                // Whoever stopped this start leaves the channel and wraps up the host; nothing was opened here after that (requireOwed),
                // and a newer start() may already be running
                await wrapUps.latestFinished()
            } else {
                // This start failed on its own, so it ends the period: every other start() still in flight is recorded before session.end,
                // fails with the same error (a join in progress is resumed with it), and waits for this wrap-up
                lostStops += 1
                startLedger.settleAll(errorCode: telemetryCode)
                teardownAgora(joinError: mapped)
                let reason = mapped.code == .cancelled ? "cancelled" : "connect_failed"
                let task = wrapUps.begin { await self.settleHost(reason: reason, errorCode: telemetryCode) }
                _ = await task.result
            }
            throw telemetry.stamp(mapped)
        }
    }

    /// Throws when an in-flight start() no longer owes its action: the app's end() / dispose(), a lost connection or another start() that
    /// failed already ended the period and recorded this start as failed, so it must not go on or return as if it had succeeded.
    private func requireOwed(_ ticket: Int, appStops stops: Int) throws {
        guard !startLedger.isOwed(ticket) else { return }
        throw appStops != stops ? Self.cancelledError() : Self.lostError()
    }

    private static func lostError() -> SpatialRealError {
        SpatialRealError(.connectionFailed, "The Agora connection was lost.")
    }

    private static func cancelledError() -> SpatialRealError {
        SpatialRealError(.cancelled, "The in-flight operation was cancelled by end() or dispose().")
    }

    /// The app's end() / dispose(), before any await: an in-flight start() is recorded as cancelled before the host's session.end, and
    /// the period it opened ends as cancelled.
    private func stopStarts() {
        appStops += 1
        if startLedger.settleAll(errorCode: SpatialRealError.Code.cancelled.rawValue) { host.routeNoteStartCancelled() }
    }

    /// The route wraps up the host session itself (connection failure, connection lost): not counted as the app's end; `session.end` uses
    /// the reason the route gives. Only done while the host is still live; the app's end() / dispose() are recorded by those calls when
    /// they wrap up.
    private func endHost(reason: String, errorCode: String? = nil) async {
        guard host.state == .live else { return }
        try? await host.routeEnd(reason: reason, errorCode: errorCode)
    }

    /// A start() that failed on its own leaves the host session idle before it throws (as before telemetry): ends it if it is still
    /// live, or waits for an end already in progress. Records no action. (A start() stopped by someone else waits for that wrap-up.)
    private func settleHost(reason: String, errorCode: String) async {
        try? await host.routeEnd(reason: reason, errorCode: errorCode)
    }

    /// Leaves the channel (`.join`) or releases the encoded frame callback (`.shared`), and ends playback.
    public func end() async throws {
        stopStarts()
        teardownAgora()
        let task = wrapUps.begin { try await self.host.end() }
        try await task.value
    }

    /// Leaves the channel and releases the view. With `.join`, also destroys the engine the SDK created. The object
    /// cannot be used afterwards.
    public func dispose() async {
        stopStarts()
        teardownAgora()
        let task = wrapUps.begin { await self.host.dispose() }
        _ = await task.result
        bridge.session = nil
        if ownsEngine { AgoraRtcEngineKit.destroy() }
    }

    /// Interrupts: drops unplayed audio and frames and returns to idle. Retransmitted data for the interrupted turn
    /// that arrives later does not restart it.
    public func interrupt() throws {
        try host.interrupt()
        timeline.interrupt()
        sink.close()
    }

    /// Turns publishing of the microphone into the channel on or off (`.join`; requires microphone permission).
    public func setMicrophone(enabled: Bool) async throws {
        let action = enabled ? "mic_enable" : "mic_disable"
        if enabled, !(await Self.recordPermission()) {
            let e = SpatialRealError(.micDenied, "Microphone permission was not granted.")
            telemetry.action(action, ok: false, errorCode: e.code.rawValue)
            throw telemetry.stamp(e)
        }
        let o = AgoraRtcChannelMediaOptions()
        o.publishMicrophoneTrack = enabled
        let rc = engine.updateChannel(with: o)
        if rc != 0 {
            let e = SpatialRealError(.connectionFailed, "Agora updateChannel failed (\(rc)).")
            telemetry.action(action, ok: false, errorCode: e.code.rawValue)
            throw telemetry.stamp(e)
        }
        telemetry.action(action)
    }

    // MARK: - Telemetry

    private static func failed(_ error: Error) -> [String: RouteTelemetryValue] {
        failed(code: code(of: error))
    }

    private static func failed(code: String) -> [String: RouteTelemetryValue] {
        ["transport": .string("agora"), "error_code": .string(code)]
    }

    /// `mic` for `session.create` (same values as the conversation session).
    nonisolated static func micName(_ mic: MicPolicy) -> String {
        mic == .required ? "required" : mic == .optional ? "optional" : "manual"
    }

    fileprivate static func code(of error: Error) -> String {
        if let e = error as? SpatialRealError { return e.code.rawValue }
        return error is CancellationError ? SpatialRealError.Code.cancelled.rawValue : "unknown"
    }

    /// Only counts on the hot path; `host_yield_rejected` is reported per window by `reportWindow`.
    fileprivate func yieldRejected(_ op: String, _ error: Error) {
        rejects &+= 1
        lastReject = (op, Self.code(of: error))
    }

    /// The end-of-turn marker was rejected by the host (`turn_end_failed`, reason = error code). At most once per turn; not counted per
    /// window.
    fileprivate func turnEndFailed(_ error: Error) {
        telemetry.anomaly("turn_end_failed", measures: ["reason": .string(Self.code(of: error))])
    }

    /// Once per second (every tenth 10 Hz tick) and on cleanup: SEI drops and the timeline's gap fills / stalls / audio-less carriers /
    /// decode failures, reporting only what is new in this window.
    private func reportWindow() {
        let st = timeline.stats
        let seen = reportedStats
        reportedStats = st
        // Every stall since the last window is its own episode: all of them reach the anomaly gate (counted in session.end), and the
        // gate's 30 s dedup decides which are sent. Several queued streams can stall within one window
        for stall in timeline.takeStalls() {
            telemetry.anomaly("receiver_stalled", value: (stall.idleSeconds * 1000).rounded(), unit: .ms,
                              measures: ["reason": .string(stall.reason)])
        }
        if let r = dropsWindow.take(drops.contract(st), now: ProcessInfo.processInfo.systemUptime) {
            telemetry.anomaly("packet_drops", value: Double(r.value), unit: .count, measures: DropsWindow.measures(r.drops))
        }
        if let span = timeline.withoutAudioSpan, span.first != reportedWithoutAudioSince,
           span.last - span.first >= SourceTimeline.withoutAudioStallSeconds {
            // receiver_stalled with sei_without_audio: SEI keeps arriving but carries no rtc audio for >= 3 s (the old publishing format),
            // so there is no sound to get. value = how long this run has lasted so far, in ms; reported once per run, and a new run starts
            // only after an audio carrier arrives and then stops again. Not no_audio_context (that one means the route has no audio at
            // all): different causes, kept separate
            reportedWithoutAudioSince = span.first
            telemetry.anomaly("receiver_stalled", value: ((span.last - span.first) * 1000).rounded(), unit: .ms,
                              measures: ["reason": .string("sei_without_audio")])
        }
        if st.decodeErrors > seen.decodeErrors {
            telemetry.anomaly("opus_decode_failed", value: Double(st.decodeErrors - seen.decodeErrors), unit: .count,
                              measures: ["size_mismatches": .int(st.decodeSizeMismatches)])
        }
        if rejects != reportedRejects {
            let fresh = rejects &- reportedRejects
            reportedRejects = rejects
            telemetry.anomaly("host_yield_rejected", value: Double(fresh), unit: .count,
                              measures: ["op": .string(lastReject.op), "code": .string(lastReject.code)])
        }
    }

    // MARK: - Channel

    /// `fresh`: connect.mic / connect.join are recorded only when this start opened a new connection. `ticket` / `appStops`: see
    /// `requireOwed`.
    private func join(channel: String, token: String?, uid: UInt, fresh: Bool, ticket: Int, appStops stops: Int) async throws {
        var publishMic = false
        switch options.mic {
        case .manual: break
        case .required:
            // connect.mic: the step that publishes the microphone at start (here, the recording permission; publishing itself happens with
            // joinChannel)
            let asking = telemetry.now()
            guard await Self.recordPermission() else {
                let e = SpatialRealError(.micDenied, "Microphone permission was not granted.")
                stage(fresh, "connect.mic", since: asking, ok: false, attributes: Self.failed(e))
                throw e
            }
            stage(fresh, "connect.mic", since: asking, attributes: Self.transport)
            publishMic = true
        case .optional:
            let asking = telemetry.now()
            publishMic = await Self.recordPermission()
            if !publishMic {
                logger.warning("microphone not published (mic=optional): permission not granted")
                stage(fresh, "connect.mic", since: asking, ok: false, attributes: Self.failed(code: SpatialRealError.Code.micDenied.rawValue))
                telemetry.anomaly("mic_denied", measures: ["reason": .string("permission")])
            } else {
                stage(fresh, "connect.mic", since: asking, attributes: Self.transport)
            }
        @unknown default: break
        }
        // Stopped while the permission prompt was up (the join had not begun, so there was nothing to cancel): don't join
        try requireOwed(ticket, appStops: stops)
        engine.enableVideo()
        engine.setClientRole(.broadcaster)
        let o = AgoraRtcChannelMediaOptions()
        o.channelProfile = .liveBroadcasting
        o.clientRoleType = .broadcaster
        o.autoSubscribeAudio = true
        o.autoSubscribeVideo = true
        o.publishCameraTrack = false
        o.publishMicrophoneTrack = publishMic
        let joining = telemetry.now()
        do {
            try await channelJoin.join(
                timeout: Self.joinTimeout,
                timedOut: SpatialRealError(.connectionFailed, "Timed out joining the Agora channel after \(Int(Self.joinTimeout))s."),
                replaced: SpatialRealError(.connectionFailed, "Replaced by a newer start().")
            ) {
                let rc = engine.joinChannel(byToken: token, channelId: channel, uid: uid, mediaOptions: o, joinSuccess: nil)
                if rc != 0 { throw SpatialRealError(.connectionFailed, "Agora joinChannel failed (\(rc)).") }
            }
        } catch {
            stage(fresh, "connect.join", since: joining, ok: false, attributes: Self.failed(error))
            throw error
        }
        var attrs = Self.transport
        if let ms = channelJoin.elapsedMs { attrs["agora_elapsed_ms"] = .int(ms) }
        stage(fresh, "connect.join", since: joining, attributes: attrs)
    }

    /// Connection stage; not recorded when `fresh` is false (start() called again while the host is already live / connecting).
    private func stage(_ fresh: Bool, _ name: String, since: TimeInterval, ok: Bool = true, attributes: [String: RouteTelemetryValue]) {
        if fresh { telemetry.stage(name, since: since, ok: ok, attributes: attributes) }
    }

    private static func recordPermission() async -> Bool {
        if #available(iOS 17.0, *) {
            switch AVAudioApplication.shared.recordPermission {
            case .granted: return true
            case .denied: return false
            default: return await AVAudioApplication.requestRecordPermission()
            }
        }
        return await withCheckedContinuation { c in
            AVAudioSession.sharedInstance().requestRecordPermission { c.resume(returning: $0) }
        }
    }

    /// Avatar user: subscribe to encoded frames only (the picture itself carries no content, so it is not decoded)
    /// and mute its audio track (the audio travels in the SEI).
    private func configureAvatar(_ uid: UInt) {
        guard configuredUid != uid else { return }
        configuredUid = uid
        let o = AgoraVideoSubscriptionOptions()
        o.encodedFrameOnly = true
        let rc1 = engine.setRemoteVideoSubscriptionOptions(uid, options: o)
        let rc2 = engine.muteRemoteAudioStream(uid, mute: true)
        logger.info("avatar uid \(uid): encodedFrameOnly rc=\(rc1), muteRemoteAudio rc=\(rc2)")
        // Before joining (.join) these two calls may return non-zero; they are applied again when the avatar joins (userJoined), and only a
        // failure then counts
        if rc1 != 0 || rc2 != 0, channelJoin.joined || !ownsEngine {
            // Failing to subscribe to encoded frames = no SEI; failing to mute = the audio plays twice
            telemetry.anomaly("subscribe_failed", value: 1, unit: .count,
                              measures: ["encoded_frame_rc": .int(Int(rc1)), "mute_audio_rc": .int(Int(rc2))])
        }
    }

    /// `joinError`: what a join still in progress fails with (the default means the app's end() / dispose()).
    private func teardownAgora(joinError: Error = CancellationError()) {
        tickTask?.cancel(); tickTask = nil
        rttHighSince = nil
        engine.setEncodedVideoFrameDelegate(nil)
        timeline.reset()
        sink.close()
        firstDataSince = nil
        reportWindow()
        // A join still in progress is left too: the engine would otherwise finish it, with the microphone published, after the session ended
        let mustLeave = channelJoin.leave(joinError: joinError)
        if ownsEngine {
            if mustLeave { engine.leaveChannel(nil) }
        } else if let uid = configuredUid {
            // Shared engine: restore the avatar user's settings we changed.
            engine.muteRemoteAudioStream(uid, mute: false)
            engine.setRemoteVideoSubscriptionOptions(uid, options: AgoraVideoSubscriptionOptions())
        }
        configuredUid = nil
    }

    private func startTicks() {
        tickTask?.cancel()
        tickTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 100_000_000)
                guard let self else { return }
                self.timeline.tick()
                self.ticks &+= 1
                if self.ticks % 10 == 0 { self.reportWindow() }
            }
        }
    }

    // MARK: - Events from the callback thread (already hopped to the main thread)

    fileprivate func handle(_ batch: AgoraBridge.Batch) {
        if !channelReported, !batch.channelId.isEmpty {
            // .shared: the app doesn't tell us the channel name; it comes with the first frame
            channelReported = true
            telemetry.setAgoraChannel(batch.channelId)
        }
        guard host.state == .live else { return }
        if batch.payloads > 0, let t = firstDataSince {
            firstDataSince = nil
            telemetry.stage("connect.first_data", since: min(t, telemetry.now()), attributes: Self.transport)
        }
        drops.add(batch.drops)
        dbgSeiFrames += 1
        dbgPayloads += batch.payloads
        dbgBadPayloads += batch.malformed
        for (message, content) in batch.messages { timeline.accept(message, content: content) }
    }

    fileprivate func engineEvent(_ ev: AgoraBridge.EngineEvent) {
        switch ev {
        case let .joined(elapsed):
            channelJoin.didJoin(elapsedMs: elapsed)
        case let .userJoined(uid):
            // The avatar (re)joined the channel: reapply its subscription options and mute.
            if uid == options.agora.avatarUid { configuredUid = nil; configureAvatar(uid) }
        case let .userOffline(uid, reason):
            guard uid == options.agora.avatarUid else { return }
            if host.state == .live { telemetry.anomaly("avatar_left", measures: ["reason": .int(reason)]) }
            // The avatar left: forget the streams; start over the next time it publishes.
            timeline.reset()
            sink.close()
            configuredUid = nil
        case let .error(code):
            dbgLastError = "agora error \(code)"
            if channelJoin.isWaiting {
                channelJoin.fail(SpatialRealError(.connectionFailed, "Agora error \(code) while joining the channel."))
            } else {
                // agora_error: an onError outside of joining; value is Agora's error code (unit code), plus a top-level `code`
                telemetry.anomaly("agora_error", value: Double(code), unit: .code, measures: ["code": .int(code)])
            }
        case let .connection(state, reason):
            if state == AgoraConnectionState.failed.rawValue {
                let e = SpatialRealError(.connectionFailed, "Agora connection failed (reason \(reason)).")
                if channelJoin.isWaiting { channelJoin.fail(e); return }
                if wrapUps.isNewFailure(hostIsLive: host.state == .live) {
                    // The route's own errors don't go through the host session: record them here and stamp the session id here
                    let starting = startLedger.owesOpeningStart
                    telemetry.error(e, phase: starting ? "connect" : "live", state: (starting ? SessionState.idle : host.state).rawValue)
                    emit(telemetry.stamp(e))
                    // An in-flight start() (the host is live, the join has not begun yet) fails with this: record it now, before the
                    // wrap-up below sends session.end
                    lostStops += 1
                    startLedger.settleAll(errorCode: e.code.rawValue)
                    // The route wraps up on its own: not the app's end; session.end's reason is disconnected
                    _ = wrapUps.begin {
                        self.teardownAgora(joinError: e)
                        await self.endHost(reason: "disconnected", errorCode: e.code.rawValue)
                    }
                }
            }
        case let .rtt(ms):
            rttSample(ms)
        case let .localAudioFailed(reason):
            localAudioFailed(reason)
        }
    }

    /// Local audio (microphone) for `.join` failed to start (`localAudioStateChanged` reports failed). No permission counts as
    /// `mic_denied`; device busy, can't record, encoding failure or no recording device counts as `mic_unavailable`. Interruptions are left
    /// to the SDK's audio session observer (audio_session_interrupted), and playback device problems are not microphone problems; neither
    /// is reported here. Reported only while the session is open (connecting / live).
    private func localAudioFailed(_ reason: Int) {
        guard host.state == .connecting || host.state == .live else { return }
        guard let name = Self.localAudioReason(reason) else { return }
        if name == "permission" {
            telemetry.anomaly("mic_denied", measures: ["reason": .string(name)])
        } else {
            telemetry.anomaly("mic_unavailable", measures: ["reason": .string(name)])
        }
    }

    /// Raw value of `AgoraAudioLocalReason` (4.6.x headers) -> telemetry reason; nil means it isn't a microphone problem and isn't
    /// reported.
    nonisolated static func localAudioReason(_ raw: Int) -> String? {
        switch raw {
        case 2: return "permission" // DeviceNoPermission
        case 3: return "device_busy" // DeviceBusy
        case 4: return "record_failure" // RecordFailure
        case 5: return "encode_failure" // EncodeFailure
        case 6: return "no_recording_device" // NoRecordingDevice
        case 7, 8: return nil // NoPlayoutDevice / Interrupted
        default: return "failure" // Failure and anything added later
        }
    }

    /// `rtt_high` (threshold type): `gatewayRtt` must stay above the threshold for 3 s to cross it, and recovers when it drops back.
    /// Watched only while live.
    private func rttSample(_ ms: Int) {
        guard host.state == .live else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let rtt = Double(ms)
        if rtt > RouteTelemetry.rttHighMs {
            let since = rttHighSince ?? now
            rttHighSince = since
            if now - since >= RouteTelemetry.rttWindowSeconds {
                telemetry.anomalyLevel("rtt_high", over: true, value: rtt, unit: .ms, context: TelemetryContext(rttMs: rtt))
            }
        } else {
            rttHighSince = nil
            telemetry.anomalyLevel("rtt_high", over: false, unit: .ms)
        }
    }

    /// Host pipeline below the source timeline. The host session does not accept an empty chunk to open a turn, so
    /// a turn opens in the player only when its first audio chunk arrives. Frames that arrive earlier are buffered
    /// and fed right after that audio.
    @MainActor private final class HostSink: SourceTimelineSink {
        private unowned let session: AgoraAvatarSession
        private var audioStarted = false
        private var pending: [Data] = []

        init(_ session: AgoraAvatarSession) { self.session = session }

        func turnAudio(_ pcm: Data) {
            guard !pcm.isEmpty, session.host.state == .live else { return }
            do {
                try session.host.yieldAudioData(pcm, end: false)
                session.dbgAudioYielded += 1
            } catch {
                session.dbgLastError = "yieldAudioData: \(error.localizedDescription)"
                session.logger.warning("yieldAudioData: \(error.localizedDescription, privacy: .public)")
                session.yieldRejected("audio", error)
                return
            }
            if !audioStarted {
                audioStarted = true
                session.dbgTurns += 1
                if !pending.isEmpty {
                    let copy = pending
                    pending.removeAll()
                    turnFrames(copy)
                }
            }
        }

        func turnFrames(_ messages: [Data]) {
            if !audioStarted {
                pending.append(contentsOf: messages)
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

        func turnEnd() {
            if audioStarted, session.host.state == .live {
                do { try session.host.yieldAudioData(Data(), end: true) } catch { session.turnEndFailed(error) }
            }
            close()
        }

        /// Server interrupt (`RtcAudioEnd(interrupted)`): not the app's interrupt(); records no action and is not counted in
        /// session.end's interrupts. It shows as the turn's outcome.
        func interruptPlayback() {
            session.host.routeInterrupt()
            close()
        }

        /// The avatar republished during playback: drops the turns in the host. Neither an app nor a server interrupt, so not counted in
        /// interrupts (the republish is counted separately as resync in packet_drops).
        func dropPlayback() {
            session.host.routeDropTurns()
            close()
        }

        func close() {
            audioStarted = false
            pending.removeAll()
        }
    }
}

/// The half that runs on Agora's callback thread: reads the SEI, decodes the envelope and the protobuf (all
/// stateless pure functions), then hands the result to the session on the main thread. Also serves as the engine
/// delegate with `.join`.
final class AgoraBridge: NSObject, AgoraEncodedVideoFrameDelegate, AgoraRtcEngineDelegate, @unchecked Sendable {
    struct Batch: Sendable {
        var messages: [(RtcSourceMessage, Bool)] = []
        var payloads = 0
        var malformed = 0
        /// Drops counted by kind (telemetry `packet_drops`).
        var drops = SeiDrops()
        /// Channel name carried by the frame callback (the only source for .shared).
        var channelId = ""
    }

    enum EngineEvent: Sendable {
        /// Join duration computed by Agora (ms).
        case joined(Int)
        case userJoined(UInt)
        /// uid and the raw value of `AgoraUserOfflineReason`.
        case userOffline(UInt, Int)
        case error(Int)
        case connection(Int, Int)
        /// `gatewayRtt` from `reportRtcStats` (ms, every 2 s).
        case rtt(Int)
        /// `localAudioStateChanged` reported failed: the raw value of `AgoraAudioLocalReason`.
        case localAudioFailed(Int)
    }

    @MainActor weak var session: AgoraAvatarSession?
    private let avatarUid: UInt

    init(avatarUid: UInt) {
        self.avatarUid = avatarUid
        super.init()
    }

    // MARK: AgoraEncodedVideoFrameDelegate

    func onEncodedVideoFrameReceived(_ videoData: Data, length: Int, info videoFrameInfo: AgoraEncodedVideoFrameInfo, channelId: String, uid: UInt) -> Bool {
        guard uid == avatarUid else { return true }
        let frame = length > 0 && length < videoData.count ? videoData.prefix(length) : videoData
        let sei = H264Sei.agoraPayloads(frame)
        guard !sei.payloads.isEmpty || sei.malformed > 0 else { return true }
        var batch = Batch()
        batch.malformed = sei.malformed
        batch.drops.sei = sei.malformed
        batch.payloads = sei.payloads.count
        batch.channelId = channelId
        for payload in sei.payloads {
            switch SeiPacket.decode(payload) {
            case let .success(packet):
                for m in packet.messages {
                    if let decoded = RtcSourceMessage.decode(m) {
                        batch.messages.append((decoded, !packet.isControl))
                    } else if !packet.isControl {
                        batch.drops.message += 1 // non-animation messages in control packets are not drops
                    }
                }
            case let .failure(kind):
                batch.malformed += 1
                // Cross-module enums aren't switched exhaustively (the binary distribution enables library evolution)
                if kind == .envelope {
                    batch.drops.envelope += 1
                } else if kind == .unescape {
                    batch.drops.unescape += 1
                } else if kind == .inflate {
                    batch.drops.inflate += 1
                } else {
                    batch.drops.payload += 1
                }
            }
        }
        let b = batch
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { self?.session?.handle(b) }
        }
        return true
    }

    // MARK: AgoraRtcEngineDelegate (`.join` only)

    private func post(_ ev: EngineEvent) {
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { self?.session?.engineEvent(ev) }
        }
    }

    func rtcEngine(_ engine: AgoraRtcEngineKit, didJoinChannel channel: String, withUid uid: UInt, elapsed: Int) { post(.joined(elapsed)) }
    func rtcEngine(_ engine: AgoraRtcEngineKit, didJoinedOfUid uid: UInt, elapsed: Int) { post(.userJoined(uid)) }
    func rtcEngine(_ engine: AgoraRtcEngineKit, didOfflineOfUid uid: UInt, reason: AgoraUserOfflineReason) { post(.userOffline(uid, Int(reason.rawValue))) }
    func rtcEngine(_ engine: AgoraRtcEngineKit, didOccurError errorCode: AgoraErrorCode) { post(.error(errorCode.rawValue)) }
    func rtcEngine(_ engine: AgoraRtcEngineKit, connectionChangedTo state: AgoraConnectionState, reason: AgoraConnectionChangedReason) {
        post(.connection(state.rawValue, reason.rawValue))
    }
    func rtcEngine(_ engine: AgoraRtcEngineKit, reportRtcStats stats: AgoraChannelStats) { post(.rtt(stats.gatewayRtt)) }
    func rtcEngine(_ engine: AgoraRtcEngineKit, localAudioStateChanged state: AgoraAudioLocalState, reason: AgoraAudioLocalReason) {
        // Hop to the main thread only on failure; other state changes do nothing
        if state == .failed { post(.localAudioFailed(Int(reason.rawValue))) }
    }
}
