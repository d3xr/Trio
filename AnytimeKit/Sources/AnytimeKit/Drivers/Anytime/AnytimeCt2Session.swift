import Foundation

/// One CT-14 / CT2 connection, as the official Poctech app runs it (HCI capture
/// docs/ble-captures/poctech_ct14_trio_20260926.pklg):
///
///     first bind:  H, C, T, S                          then wait for the sensor's push
///     reconnect:   H, R, U(next)                       R replaces C/T/S
///     push 44 id:  U(next), U(next+1) ... -> 47 ff ff, W
///
/// `next` is the first id we have not pulled. A push is a wake-up carrying the newest record:
/// Poctech answers it with `U(next)`, not `U(id)` — the two only coincide when nothing was
/// missed (the capture's 17:37 push of id 30 was answered `U(5)`). The pushed record is still
/// delivered at once for latency, and the pull response for the same id is then a duplicate.
///
/// A pure state machine: frames in, actions out, no CoreBluetooth. The driver performs the
/// actions, which keeps the whole conversation replayable from captured frames in tests.
struct AnytimeCt2Session {
    enum Step: Equatable {
        case idle
        case awaitHandshake
        case awaitCheck
        case awaitSetDate
        case awaitInit
        case awaitRestore
        case syncing
        case holding
    }

    enum Action: Equatable {
        case send(Data)
        case emit(AnytimeRawRecord)
        /// Bind (T + S) completed; the driver persists this so later sessions use R.
        case markBound
        /// The handshake is over and the link is usable.
        case ready
        /// The sensor has nothing newer than what we hold.
        case caughtUp
    }

    private(set) var step: Step = .idle
    private(set) var isBound: Bool
    /// First id not yet pulled in order.
    private(set) var nextId: Int
    /// Ids at or above `nextId` already delivered from a push, so pulling them is not a second delivery.
    private var deliveredAhead: Set<Int> = []
    private var newestPushedId = -1

    /// The newest id the sensor has shown us, from a push or the head of a pull response. This is
    /// the sensor's own record index, which is what warm-up is measured against — the cursor can
    /// start far behind it (a fresh pairing on a long-running sensor starts at 0), and treating
    /// that cursor as "the sensor is young" is what made a running CT-2 look like it had just
    /// been inserted. `nil` until the sensor has shown anything.
    var headId: Int? { newestPushedId >= 0 ? newestPushedId : nil }
    /// A U has been sent and no 47 has answered it yet. The sensor's notifications arrive
    /// duplicated and late (the 17:52 log has one response delivered up to six times); answering
    /// every copy with another U turned six records into ~30 requests.
    private var awaitingPull = false

    init(isBound: Bool, nextId: Int) {
        self.isBound = isBound
        self.nextId = nextId
    }

    /// Start a fresh connection. Everything except what is persisted starts over.
    mutating func begin(deviceName: String) -> [Action] {
        step = .awaitHandshake
        return [.send(AnytimeCtFrames.ct2Handshake(deviceName: deviceName))]
    }

    mutating func receive(_ bytes: [UInt8], now: Date, calendar: Calendar = .current) -> [Action] {
        guard let opcode = bytes.first, AnytimeCtFrames.verifySum(bytes) else { return [] }

        switch (opcode, step) {
        case (AnytimeCtFrames.rxCt2HandshakeAck, .awaitHandshake):
            if isBound {
                step = .awaitRestore
                return [.send(AnytimeCtFrames.ct2Restore())]
            }
            step = .awaitCheck
            return [.send(AnytimeCtFrames.ct2Check())]

        case (AnytimeCtFrames.rxCt2Check, .awaitCheck):
            step = .awaitSetDate
            return [.send(setDateFrame(now: now, calendar: calendar))]

        case (AnytimeCtFrames.rxCt2SetDateAck, .awaitSetDate):
            step = .awaitInit
            return [.send(AnytimeCtFrames.ct2Init())]

        case (AnytimeCtFrames.rxCt2InitAck, .awaitInit):
            isBound = true
            step = .holding
            return [.markBound, .ready]

        case (AnytimeCtFrames.rxCt2RestoreReply, .awaitRestore):
            step = .syncing
            awaitingPull = true
            return [.ready, .send(AnytimeCtFrames.ct2PullGlucose(id: nextId))]

        case (AnytimeCtFrames.rxCt2PullResponse, .holding),
             (AnytimeCtFrames.rxCt2PullResponse, .syncing),
             (AnytimeCtFrames.rxCt2PushGlucose, .holding),
             (AnytimeCtFrames.rxCt2PushGlucose, .syncing):
            return handleRecord(bytes)

        default:
            return []
        }
    }

    private mutating func handleRecord(_ bytes: [UInt8]) -> [Action] {
        guard let frame = AnytimeCtFrames.parseCt2GlucoseRecord(bytes) else { return [] }

        if frame.isEndOfHistory {
            awaitingPull = false
            // A repeat of an end-of-history we already answered with W.
            guard step != .holding else { return [] }
            step = .holding
            // The sensor no longer has `nextId` although it has shown us something newer:
            // that gap cannot be filled, so stop asking for it.
            if newestPushedId >= nextId {
                nextId = newestPushedId + 1
                deliveredAhead = []
            }
            return [.caughtUp, .send(AnytimeCtFrames.ct2LowPower())]
        }

        let id = frame.record.glucoseId
        var actions: [Action] = []

        if frame.isHistorical {
            awaitingPull = false
            // A copy of a response we already handled: nothing new to ask for.
            guard id >= nextId else { return [] }
            let alreadyDelivered = deliveredAhead.remove(id) != nil
            if !alreadyDelivered { actions.append(.emit(frame.record)) }
            nextId = id + 1
            newestPushedId = max(newestPushedId, id)
            deliveredAhead = deliveredAhead.filter { $0 >= nextId }
        } else {
            newestPushedId = max(newestPushedId, id)
            if id >= nextId, deliveredAhead.insert(id).inserted {
                actions.append(.emit(frame.record))
            }
            // A pull is already on its way, so this push (or its repeat) needs no second one.
            if awaitingPull { return actions }
        }

        step = .syncing
        awaitingPull = true
        actions.append(.send(AnytimeCtFrames.ct2PullGlucose(id: nextId)))
        return actions
    }

    private func setDateFrame(now: Date, calendar: Calendar) -> Data {
        let c = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: now)
        return AnytimeCtFrames.ct2SetDate(
            year: c.year ?? 2025,
            month: c.month ?? 1,
            day: c.day ?? 1,
            hour: c.hour ?? 0,
            minute: c.minute ?? 0,
            second: c.second ?? 0
        )
    }
}
