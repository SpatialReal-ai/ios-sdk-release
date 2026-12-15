import AVFoundation
import Foundation
import LiveKit
import SpatialRealSDK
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

    public init(avatarId: String, credential: String, container: UIView, livekit: LiveKitConnection, mic: MicPolicy = .required,
                background: Bool = true) {
        self.avatarId = avatarId
        self.credential = credential
        self.container = container
        self.livekit = livekit
        self.mic = mic
        self.background = background
    }
}

public extension SpatialReal {
    /// Creates a LiveKit route session. Avatar assets are downloaded here (as with `HostAvatarSession`); the room is not joined until `start()`.
    func createSession(_ options: LiveKitAvatarSessionOptions) async throws -> LiveKitAvatarSession {
        guard !options.livekit.url.isEmpty else { throw SpatialRealError(.invalidParams, "`livekit.url` is required.") }
        guard !options.livekit.token.isEmpty else { throw SpatialRealError(.invalidParams, "`livekit.token` is required.") }
        let format = try SessionAudioFormat(codec: .pcm16, sampleRate: LiveKitAvatarSession.sampleRate)
        let host = try await createSession(HostAvatarSessionOptions(avatarId: options.avatarId, credential: options.credential, container: options.container, audioFormat: format, background: options.background))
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
    private let bridge: RoomBridge
    private let stream: AsyncStream<RoomEvent>
    private let decoder = AnimationPacketDecoder()
    private var gate: TurnGate!
    private let logger = Logger(subsystem: "ai.spatialreal", category: "LiveKitAvatarSession")

    private var loopTask: Task<Void, Never>?
    private var stallTask: Task<Void, Never>?
    private var boundIdentity: String?
    private var audioTrack: RemoteAudioTrack?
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
        var cont: AsyncStream<RoomEvent>.Continuation!
        stream = AsyncStream { cont = $0 }
        bridge = RoomBridge(continuation: cont, sampleRate: Self.sampleRate)
        room = Room(delegate: bridge)
        gate = TurnGate(sink: HostSink(self))
        _ = host.onError { [weak self] e in self?.emit(e) }
    }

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
        try await host.start()
        do {
            decoder.reset()
            startLoops()
            try await room.connect(url: options.livekit.url, token: options.livekit.token)
            await unsubscribeAnimationVideo()
            try await applyMicPolicy()
        } catch {
            await teardownRoom()
            try? await host.end()
            if let e = error as? SpatialRealError { throw e }
            if error is CancellationError { throw SpatialRealError(.cancelled, "The in-flight operation was cancelled by end() or dispose().") }
            throw SpatialRealError(.connectionFailed, "Could not connect to the LiveKit room: \(error.localizedDescription)", cause: error)
        }
    }

    /// Leaves the room and stops playback.
    public func end() async throws {
        await teardownRoom()
        try await host.end()
    }

    /// Leaves the room and releases the view. The session can't be used afterwards.
    public func dispose() async {
        await teardownRoom()
        await host.dispose()
        bridge.finish()
    }

    /// Interrupts playback: drops audio and frames not yet played and returns to idle. The tail of the interrupted utterance won't reopen the turn.
    public func interrupt() throws {
        try host.interrupt()
        gate.interrupt()
    }

    /// Turns the microphone published to the room on or off (requires microphone permission).
    public func setMicrophone(enabled: Bool) async throws {
        try await room.localParticipant.setMicrophone(enabled: enabled)
    }

    // MARK: - Room events (handled on the main thread in arrival order)

    private func startLoops() {
        loopTask?.cancel()
        loopTask = Task { [weak self] in
            for await ev in self?.stream ?? AsyncStream { $0.finish() } {
                guard let self else { return }
                self.handle(ev)
            }
        }
        stallTask?.cancel()
        stallTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self else { return }
                if self.gate.isOpen, Date().timeIntervalSince1970 - self.lastPacketAt > Self.stallSeconds { self.gate.reset() }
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

    private func handle(_ ev: RoomEvent) {
        switch ev {
        case let .audio(pcm):
            dbgAudioChunks += 1
            gate.audio(pcm)
        case let .data(participant, topic, data):
            guard topic == Self.animationTopic, isAvatar(participant), isBoundOrFree(participant) else { return }
            if boundIdentity == nil { boundIdentity = identity(participant) }
            lastPacketAt = Date().timeIntervalSince1970
            dbgPackets += 1
            let f = data.count >= 5 ? Int(data[data.startIndex]) : 0
            if f & PacketFlag.idle != 0 { dbgIdlePackets += 1 } else if f & (PacketFlag.transition | PacketFlag.transitionEnd) == 0 { dbgContentPackets += 1 }
            if let d = decoder.decode(data) {
                if d.resync { gate.reset() }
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
                gate.reset()
                decoder.reset()
            }
        case let .participantLeft(participant):
            if identity(participant) == boundIdentity {
                detachAudio()
                boundIdentity = nil
                gate.reset()
                decoder.reset()
            }
        case let .disconnected(error):
            if host.state == .live {
                let detail = error.map { ": \($0.localizedDescription)" } ?? ""
                emit(SpatialRealError(.connectionFailed, "LiveKit room disconnected\(detail).", cause: error))
                Task { try? await self.end() }
            }
        }
    }

    private func unsubscribeAnimationVideo() async {
        for p in room.remoteParticipants.values where isAvatar(p) {
            for pub in p.trackPublications.values where pub.name == Self.animationTrack {
                if let r = pub as? RemoteTrackPublication { try? await r.set(subscribed: false) }
            }
        }
    }

    private func applyMicPolicy() async throws {
        if options.mic == .manual { return }
        do {
            try await room.localParticipant.setMicrophone(enabled: true)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if options.mic == .required { throw SpatialRealError(.micDenied, "Could not publish the microphone: \(error.localizedDescription)", cause: error) }
            logger.warning("microphone not published (mic=optional): \(error.localizedDescription, privacy: .public)")
        }
    }

    private func detachAudio() {
        if let t = audioTrack { t.remove(audioRenderer: bridge) }
        audioTrack = nil
        bridge.flushAudio()
    }

    private func teardownRoom() async {
        detachAudio()
        boundIdentity = nil
        stallTask?.cancel(); stallTask = nil
        loopTask?.cancel(); loopTask = nil
        gate.reset()
        await room.disconnect()
    }

    /// Host-mode pipeline behind the turn gate. The host session doesn't accept an empty chunk to open a turn, so the
    /// turn opens in the player only when the first audio chunk arrives. Frames that arrive earlier are buffered (the
    /// most recent 200 are kept) and fed in right after that first audio chunk.
    @MainActor private final class HostSink: TurnSink {
        private unowned let session: LiveKitAvatarSession
        private var audioStarted = false
        private var pending: [Data] = []

        init(_ session: LiveKitAvatarSession) { self.session = session }

        func open() {
            audioStarted = false
            pending.removeAll()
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
                pending.append(contentsOf: messages)
                if pending.count > 200 { pending.removeFirst(pending.count - 200) }
                return
            }
            guard session.host.state == .live else { return }
            do {
                try session.host.yieldFramesData(messages)
                session.dbgFramesYielded += messages.count
            } catch {
                session.dbgLastError = "yieldFramesData: \(error.localizedDescription)"
                session.logger.warning("yieldFramesData: \(error.localizedDescription, privacy: .public)")
            }
        }

        func close() {
            audioStarted = false
            pending.removeAll()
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
    case disconnected(LiveKitError?)
}

final class RoomBridge: NSObject, RoomDelegate, AudioRenderer, @unchecked Sendable {
    private let continuation: AsyncStream<RoomEvent>.Continuation
    private let converter: PcmConverter

    init(continuation: AsyncStream<RoomEvent>.Continuation, sampleRate: Int) {
        self.continuation = continuation
        converter = PcmConverter(targetRate: sampleRate) { chunk in continuation.yield(.audio(chunk)) }
        super.init()
    }

    func flushAudio() { converter.flush() }
    func finish() { continuation.finish() }

    // AudioRenderer
    func render(pcmBuffer: AVAudioPCMBuffer) { converter.push(pcmBuffer) }

    // RoomDelegate
    func room(_ room: Room, participant: RemoteParticipant, didSubscribeTrack publication: RemoteTrackPublication) {
        continuation.yield(.subscribed(participant, publication))
    }

    func room(_ room: Room, participant: RemoteParticipant, didUnsubscribeTrack publication: RemoteTrackPublication) {
        continuation.yield(.unsubscribed(publication))
    }

    func room(_ room: Room, participant: RemoteParticipant, didPublishTrack publication: RemoteTrackPublication) {
        continuation.yield(.published(participant, publication))
    }

    func room(_ room: Room, participant: RemoteParticipant?, didReceiveData data: Data, forTopic topic: String, encryptionType: EncryptionType) {
        continuation.yield(.data(participant, topic, data))
    }

    func room(_ room: Room, participantDidDisconnect participant: RemoteParticipant) {
        continuation.yield(.participantLeft(participant))
    }

    func room(_ room: Room, didDisconnectWithError error: LiveKitError?) {
        continuation.yield(.disconnected(error))
    }
}
