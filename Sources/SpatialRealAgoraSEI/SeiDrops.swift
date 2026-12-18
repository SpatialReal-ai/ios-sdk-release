import Foundation
@_spi(RTC) import SpatialRealSDK

/// SEI drops counted by kind (telemetry `packet_drops`): `sei` is a broken NAL / SEI at the H.264 layer; `envelope` / `unescape` /
/// `inflate` / `payload` are the cases of `SeiPacket.Failure`; `message` is a Message that failed to decode. Counted per batch on the
/// callback thread, summed on the main thread.
package struct SeiDrops: Sendable, Equatable {
    package var sei = 0, envelope = 0, unescape = 0, inflate = 0, payload = 0, message = 0

    package init() {}

    package var total: Int { sei + envelope + unescape + inflate + payload + message }

    package mutating func add(_ o: SeiDrops) {
        sei += o.sei; envelope += o.envelope; unescape += o.unescape
        inflate += o.inflate; payload += o.payload; message += o.message
    }

    /// The seven `drops` kinds of `packet_drops` (cumulative): broken H.264 / envelope / escaping / payload / Message count as envelope;
    /// plus those from the timeline: packets filled with silence (gap), carriers that decode but are invalid (invalid: wrong sample rate /
    /// channels / publication, too many streams, preSkip mismatch, packet position out of range, backlog over 60 s), and old streams
    /// dropped when the avatar republishes (resync). Duplicates in SEI are by design (redundancy, burst retransmission), and dedup is not a
    /// drop: duplicate is always 0. Frames before the host's first audio chunk are not capped or evicted: pending_frames is always 0.
    package func contract(_ stats: SourceTimeline.Stats) -> [String: Int] {
        [
            "envelope": sei + envelope + unescape + payload + message,
            "inflate": inflate,
            "gap": stats.concealedPackets,
            "duplicate": 0,
            "resync": stats.republished,
            "pending_frames": 0,
            "invalid": stats.invalid,
        ]
    }
}

/// Reporting cadence for `packet_drops`. The anomaly gate lets through only one event per type every 30 s, and the counts carried by a
/// suppressed event would be lost, so this accumulates on its own: report on the first drop, then at most once every 30 s, each time with
/// what was dropped since the last report (value = sum over kinds, `drops` = new drops per kind).
package struct DropsWindow {
    /// Matches the anomaly gate's dedup window.
    package static let interval: TimeInterval = 30
    private var reported: [String: Int] = [:]
    private var lastReport: TimeInterval?

    package init() {}

    /// `totals`: per-kind totals since the session was created. Returns this report (and marks it reported) when it is due and there are
    /// new drops; otherwise nil.
    package mutating func take(_ totals: [String: Int], now: TimeInterval) -> (value: Int, drops: [String: Int])? {
        if let last = lastReport, now - last < Self.interval { return nil }
        var fresh: [String: Int] = [:]
        var sum = 0
        for (kind, total) in totals {
            let d = max(0, total - reported[kind, default: 0])
            fresh[kind] = d
            sum += d
        }
        guard sum > 0 else { return nil }
        reported = totals
        lastReport = now
        return (sum, fresh)
    }

    /// Measures of `packet_drops` other than value: the contract's nested object
    /// `drops: {envelope, inflate, gap, duplicate, resync, pending_frames, invalid}`.
    package static func measures(_ drops: [String: Int]) -> [String: RouteTelemetryValue] {
        ["drops": .object(drops.mapValues { .int($0) })]
    }
}
