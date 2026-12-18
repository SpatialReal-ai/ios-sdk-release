import Foundation
import PipecatClientIOSDaily
@_spi(RTC) import SpatialRealSDK
import UIKit
import os

/// Options for a Pipecat avatar session.
///
/// - `avatarId`: the avatar to show.
/// - `credential`: a session token from your backend; here it only authorises the avatar download.
/// - `container`: the view that hosts the avatar.
/// - `transport`: the `DailyTransport` your `PipecatClient` uses. The session uses it to send the bot
///   one request and to switch the bot's audio track off and on; it never joins, leaves or reads your
///   call otherwise.
/// - `background`: whether the SDK paints the avatar pack's own background behind the avatar (default `true`).
///   Pass `false` to paint none, so your own background behind (or on) the container shows.
public struct PipecatAvatarSessionOptions {
    public let avatarId: String
    public let credential: String
    public let container: UIView
    public let transport: DailyTransport
    public let background: Bool
    /// Sends this session's usage, latency, error and anomaly events to SpatialReal (default `true`).
    /// `false` sends nothing at all; `session.id` still exists.
    public let telemetry: Bool

    public init(avatarId: String, credential: String, container: UIView, transport: DailyTransport, background: Bool = true, telemetry: Bool = true) {
        self.avatarId = avatarId
        self.credential = credential
        self.container = container
        self.transport = transport
        self.background = background
        self.telemetry = telemetry
    }
}

public extension SpatialReal {
    /// Creates a Pipecat avatar session. The avatar is downloaded here; nothing connects until
    /// `start()`, and the session never opens a connection of its own.
    func createSession(_ options: PipecatAvatarSessionOptions) async throws -> PipecatAvatarSession {
        let format = try SessionAudioFormat.oggOpus(48000)
        var hostOptions = HostAvatarSessionOptions(avatarId: options.avatarId, credential: options.credential,
                                                   container: options.container, audioFormat: format, background: options.background, telemetry: options.telemetry)
        hostOptions.routeKind = .pipecat // session.create records this as pipecat
        let host = try await createSession(hostOptions)
        return PipecatAvatarSession(host: host, link: DailyBotLink(transport: options.transport))
    }
}

/// An animated avatar for a Pipecat bot that runs the `pipecat-spatialreal` processor, over Pipecat's
/// Daily transport.
///
/// Your `PipecatClient` keeps the call, the microphone and the bot. The session asks the processor to
/// also send the bot's voice with the animation, and plays the two together on the avatar, in sync.
/// While it does, the bot's audio track is switched off so the voice is not heard twice; before that,
/// and whenever the stream breaks, Daily plays the bot's audio track as usual
/// (see `voiceRoute`). Echo cancellation stays with Daily.
///
/// ```swift
/// let session = try await sr.createSession(PipecatAvatarSessionOptions(
///     avatarId: avatarId, credential: token, container: avatarView, transport: transport))
/// try await session.start()
/// // in your PipecatClientDelegate:
/// func onBotReady(botReadyData: BotReadyData) { session.handleBotReady() }
/// func onServerMessage(data: Any) { session.handleServerMessage(data) }
/// ```
///
/// Never enable voice processing on the audio session or engine yourself while the call runs: Daily
/// already runs it, and a second one stops the app.
@MainActor public final class PipecatAvatarSession {
    private let host: HostAvatarSession
    private let link: DailyBotLink
    private let router: TurnRouter
    private let playback: HostPlayback
    private var routeListeners: [UUID: (PipecatVoiceRoute) -> Void] = [:]
    private var stateUnsubscribe: (() -> Void)?
    private let logger = Logger(subsystem: "ai.spatialreal", category: "PipecatAvatarSession")
    /// Telemetry of the host session (a no-op when disabled). The route records start itself (the host starts the player via routeStart and
    /// records no action); the app's end / dispose are forwarded to the host session's public methods, which record them once; the
    /// processor's turn_abort and the like go through routeInterrupt.
    private let telemetry: RouteTelemetry
    /// The app's start() calls that still owe their `start` action. The app's end() / dispose() settle them synchronously before
    /// anything awaits, so they land before the host's session.end.
    private let startLedger: RouteStartLedger
    private static let transport: [String: RouteTelemetryValue] = ["transport": .string("pipecat")]
    /// Start point of `connect.first_data`: when the first audio-mode request after this start was sent; recorded when the first avatar
    /// audio chunk arrives. Re-requests after a degradation are not timed (already recorded by `pipecat_degraded`). Cleared on leaving
    /// live.
    private var firstAudioSince: TimeInterval?
    private var firstDataRecorded = false
    /// Request sent but the processor hasn't answered with `AudioMode`: still unanswered on leaving live means no_answer.
    private var awaitingAnswer = false

    init(host: HostAvatarSession, link: DailyBotLink) {
        self.host = host
        self.link = link
        telemetry = host.routeTelemetry
        startLedger = RouteStartLedger(telemetry)
        let playback = HostPlayback(host: host)
        self.playback = playback
        router = TurnRouter(player: playback, link: link)
        router.onRouteChange = { [weak self] route in self?.emitRoute(route) }
        router.onSignal = { [weak self] signal in self?.routerSignal(signal) }
        link.onFailure = { [weak self] op in
            self?.telemetry.anomaly("pipecat_daily_call_failed", measures: ["op": .string(op)])
        }
        link.onBotAudioLevel = { [weak self] level in
            self?.router.botAudioLevel(level, now: ProcessInfo.processInfo.systemUptime)
        }
        link.onReconnected = { [weak self] in self?.router.transportReconnected() }
        link.onBotLeft = { [weak self] departure in
            self?.router.botLeft(departure: departure, now: ProcessInfo.processInfo.systemUptime)
        }
        link.onBotLeftSettled = { [weak self] departure, stillInCall in
            self?.router.botLeftSettled(departure: departure, stillInCall: stillInCall, now: ProcessInfo.processInfo.systemUptime)
        }
        stateUnsubscribe = host.onState { [weak self] change in
            guard let self else { return }
            if change.current == .live {
                self.router.activate()
            } else if change.previous == .live {
                self.router.deactivate()
                self.audioModeUnanswered()
            }
        }
    }

    /// This session's public id: a random UUID, not persisted and not tied to the end user. Every error the session
    /// reports or throws carries it as `sessionId`. Log it or show it; support uses it to find the session.
    public var id: String { host.id }

    /// `idle`, `connecting`, `live`, `ending` or `disposed`.
    public var state: SessionState { host.state }
    /// The avatar's rendering surface; nil after `dispose()`.
    public var view: SessionView? { host.view }
    /// Volume of the bot's voice while the avatar plays it, 0...1.
    public var volume: Float {
        get { host.volume }
        set { host.volume = newValue }
    }
    /// Where the bot's voice is played from right now.
    public var voiceRoute: PipecatVoiceRoute { router.route }

    @discardableResult
    public func onState(_ listener: @escaping (SessionStateChange) -> Void) -> @MainActor () -> Void { host.onState(listener) }

    @discardableResult
    public func onError(_ listener: @escaping (SpatialRealError) -> Void) -> @MainActor () -> Void { host.onError(listener) }

    /// Called when the bot's voice moves between the call's audio track and the avatar.
    @discardableResult
    public func onVoiceRouteChange(_ listener: @escaping (PipecatVoiceRoute) -> Void) -> @MainActor () -> Void {
        let id = UUID()
        routeListeners[id] = listener
        return { [weak self] in self?.routeListeners[id] = nil }
    }

    /// Starts the avatar player. Call it before or after `PipecatClient.connect()`; no network.
    /// After `end()` it can be called again for the next call, on the same or a new `PipecatClient`
    /// (with the same transport); audio mode is then requested at that call's bot-ready.
    public func start() async throws {
        // For pipecat the connect stages are only first_data and total. total is start() itself (it only starts the local player and
        // attaches the Daily subscription, with no network, same as the host session); first_data runs from the audio-mode request to the
        // first avatar audio chunk (recorded in routerSignal). The app's start is recorded by the route; on failure the host session
        // records error and session.end itself. Calling start() again while the host is already live / connecting is not a new connection:
        // connect.total is not recorded again (once per connection); everything else is unchanged. When the app's end() / dispose()
        // ends the period first, they record this start as cancelled (`startLedger`) and this call records nothing.
        let ticket = startLedger.begin()
        let started = telemetry.now()
        let fresh = host.state == .idle
        do {
            try await host.routeStart()
        } catch {
            if fresh {
                telemetry.stage("connect.total", since: started, ok: false,
                                attributes: ["transport": .string("pipecat"), "error_code": .string(Self.code(of: error))])
            }
            startLedger.finish(ticket, ok: false, errorCode: Self.code(of: error))
            throw error
        }
        link.attach()
        if fresh { telemetry.stage("connect.total", since: started, attributes: Self.transport) }
        startLedger.finish(ticket, ok: true)
    }

    /// Stops the avatar and gives the bot's voice back to the call's audio track. `start()` can be
    /// called again afterwards.
    public func end() async throws {
        // Before any await: an in-flight start() is recorded as cancelled before the host's session.end
        startLedger.settleAll(errorCode: SpatialRealError.Code.cancelled.rawValue)
        try await host.end()
        link.detach()
    }

    /// Releases the avatar view. The session cannot be used afterwards.
    public func dispose() async {
        // Before any await: an in-flight start() is recorded as cancelled before the host's session.end
        startLedger.settleAll(errorCode: SpatialRealError.Code.cancelled.rawValue)
        await host.dispose()
        link.detach()
        stateUnsubscribe?()
        stateUnsubscribe = nil
    }

    /// Call from `PipecatClientDelegate.onBotReady(botReadyData:)`, for every call. The session then
    /// makes sure Daily reports the bot's audio level (Pipecat stops that on `disconnect()` and does not
    /// start it again when the same `PipecatClient` connects again) and asks the bot's processor for the
    /// voice-with-animation stream.
    public func handleBotReady() {
        link.startBotAudioLevels()
        router.botReady()
        telemetry.action("bot_ready")
    }

    /// Forward every RTVI server message here (`PipecatClientDelegate.onServerMessage(data:)`'s
    /// argument, or the raw RTVI message). Returns true when the message was the avatar's and false for
    /// anything else, so it can sit in front of your own handling. Never throws.
    @discardableResult
    public func handleServerMessage(_ data: Any) -> Bool {
        switch AvatarWire.classify(data) {
        case let .avatar(message):
            router.handle(message, now: ProcessInfo.processInfo.systemUptime)
            return true
        case .malformed:
            telemetry.anomaly("pipecat_bad_message", value: 1, unit: .count)
            return false
        case .other:
            return false
        }
    }

    private func emitRoute(_ route: PipecatVoiceRoute) {
        logger.info("bot voice route: \(route == .avatar ? "avatar" : "call", privacy: .public)")
        for l in routeListeners.values { l(route) }
    }

    // MARK: - Telemetry

    fileprivate static func code(of error: Error) -> String {
        if let e = error as? SpatialRealError { return e.code.rawValue }
        return error is CancellationError ? SpatialRealError.Code.cancelled.rawValue : "unknown"
    }

    private func routerSignal(_ signal: TurnRouter.Signal) {
        switch signal {
        case .audioRequested:
            awaitingAnswer = true
            if !firstDataRecorded, firstAudioSince == nil { firstAudioSince = telemetry.now() }
        case .audioModeActive:
            awaitingAnswer = false
        case .audioModeRefused:
            // The processor answered but refused: not no_answer; no avatar audio will follow either
            awaitingAnswer = false
            if let t = firstAudioSince, !firstDataRecorded {
                telemetry.stage("connect.first_data", since: t, ok: false,
                                attributes: ["transport": .string("pipecat"), "error_code": .string("refused")])
            }
            firstAudioSince = nil
            firstDataRecorded = true
        case .firstAudio:
            guard let t = firstAudioSince, !firstDataRecorded else { return }
            firstAudioSince = nil
            firstDataRecorded = true
            telemetry.stage("connect.first_data", since: t, attributes: Self.transport)
        case let .degraded(reason, turnBegan):
            // value = ms from the start of the affected turn until now (0 when no turn is affected), unit ms; carries reason, no count
            telemetry.anomaly("pipecat_degraded", value: Self.degradedMs(turnBegan, now: ProcessInfo.processInfo.systemUptime),
                              unit: .ms, measures: ["reason": .string(reason.rawValue)])
        }
    }

    /// The session leaves live: an audio-mode request that was sent but never answered (processor not installed or no reply; the voice
    /// stayed on the call track) records first_data as failed.
    private func audioModeUnanswered() {
        if awaitingAnswer, let t = firstAudioSince, !firstDataRecorded {
            telemetry.stage("connect.first_data", since: t, ok: false,
                            attributes: ["transport": .string("pipecat"), "error_code": .string("no_answer")])
        }
        awaitingAnswer = false
        firstAudioSince = nil
        firstDataRecorded = false
    }

    /// Value of `pipecat_degraded`: ms from `turnBegan` (the router's clock, i.e. the systemUptime passed to it) to `now`, never negative;
    /// 0 when nil.
    nonisolated static func degradedMs(_ turnBegan: TimeInterval?, now: TimeInterval) -> Double {
        guard let t = turnBegan else { return 0 }
        return max(0, ((now - t) * 1000).rounded())
    }
}

/// The router's player: the Host session's per-turn feed.
@MainActor final class HostPlayback: HostTurnPlayer {
    private let host: HostAvatarSession
    init(host: HostAvatarSession) { self.host = host }

    func beginTurn() -> String? {
        do {
            return try host.beginTurn()
        } catch {
            rejected("begin_turn", error) // the queued turn will not play
            return nil
        }
    }
    func yieldAudio(_ slice: Data, turnID: String) { host.yieldTurnAudio(slice, turnID: turnID) }
    func yieldFrames(_ frames: [Data], turnID: String) { host.yieldTurnFrames(frames, turnID: turnID) }
    func setAudioOnly(turnID: String) { host.setTurnAudioOnly(turnID) }
    func endTurn(turnID: String) { host.endTurn(turnID) }
    /// The processor's turn_abort drops the turns in the player: a server interrupt, not the app's interrupt(); records no action
    /// and is not counted in session.end's interrupts. It shows as the turn's outcome.
    func interrupt() {
        host.routeInterrupt()
    }
    /// On a broken stream / transport reconnect / bot leaving, the turns in the player are dropped when falling back to the call track: a
    /// degradation (recorded separately as pipecat_degraded), not an interrupt, so not counted in interrupts.
    func drop() {
        host.routeDropTurns()
    }

    private func rejected(_ op: String, _ error: Error) {
        host.routeTelemetry.anomaly("host_yield_rejected", value: 1, unit: .count,
                                    measures: ["op": .string(op), "code": .string(PipecatAvatarSession.code(of: error))])
    }
}
