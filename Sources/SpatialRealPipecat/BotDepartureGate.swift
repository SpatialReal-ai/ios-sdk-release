/// Decides whether the bot left mid-session (`pipecat_degraded bot_left`) or because our own call ended (a normal end).
///
/// When the app leaves the Daily call, Daily drops the bot from the participants too, and `participants` and
/// `callState` are published separately, so their order is not known. A departure counts as mid-session only if our
/// call was joined when the bot dropped out, is still joined a moment later, and did not leave in between (a fast
/// leave-and-rejoin is still a normal end). A bot that leaves and is followed by the app ending the call within that
/// moment is treated as a normal end too: never reporting a normal end matters more than catching that case.
struct BotDepartureGate {
    /// One bot departure, decided by `settle`.
    struct Ticket: Equatable {
        let id: Int
        fileprivate let callLeaves: Int
        fileprivate let joined: Bool
    }

    /// How many times our call was seen not joined (leaving, left, joining again...).
    private var callLeaves = 0
    private var departures = 0

    mutating func callStateChanged(joined: Bool) {
        if !joined { callLeaves &+= 1 }
    }

    /// The bot dropped out of the participants; `joined`: our call's state right now.
    mutating func botLeft(joined: Bool) -> Ticket {
        departures &+= 1
        return Ticket(id: departures, callLeaves: callLeaves, joined: joined)
    }

    /// A moment later: true when the bot left while our call stayed joined throughout.
    func settle(_ ticket: Ticket, joined: Bool) -> Bool {
        ticket.joined && joined && callLeaves == ticket.callLeaves
    }
}
