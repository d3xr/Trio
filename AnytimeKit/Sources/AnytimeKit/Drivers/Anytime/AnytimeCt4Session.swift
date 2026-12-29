import Foundation

/// One CT-4 connection, as JugglucoNG runs it against the bench sensor (its serial is
/// replaced with a placeholder here)
/// (docs/ble-captures/juggluco_ct4_<ble-mac>_20260927.txt):
///
///     handshake  →  0x22 batch of 15 records at a time, until the head
///     live push  →  0x07, one 12-byte record, every 3 minutes
///
/// The sensor's history head sits wherever it has got to — id 5009 after ~10.4 days — so the
/// conversation is dominated by the 0x22 walk, not by the push.
///
/// `nextId` is the first id the CT4 model has *not* seen. That is the whole invariant: the
/// model is a stateful filter over ascending ids, so every id must reach `compute` exactly
/// once and in order. The old driver broke it three ways — it replayed from id 0 on every
/// connection because the cursor was never persisted, it delivered pulled records through
/// `onGlucoseReading` (no timestamp) as if they were live, and its `else` branch kept issuing
/// `0x08` past the `FF` placeholder forever.
///
/// A pure state machine: frames in, actions out, no CoreBluetooth. The driver performs the
/// actions, which keeps the conversation replayable from the captured frames in tests.
struct AnytimeCt4Session {
    enum Step: Equatable {
        case idle
        case awaitHandshake
        /// Walking 0x22 batches towards the head.
        case backfilling
        /// Caught up; the next thing that arrives will be a live push.
        case holding
    }

    enum Action: Equatable {
        /// A 0x22 batch request for the given id.
        case send(Data)
        /// Records in ascending order, with their real timestamps. Fed to the model like any
        /// other record, but delivered as history rather than as the current value.
        case history([AnytimeRawRecord])
        /// The newest reading. The only thing that may become the dashboard's current value.
        case live(AnytimeRawRecord)
        /// A live push arrived, so the sensor's clock is known: `start = now − id · 3 min`.
        case anchor(AnytimeRawRecord)
        /// The handshake finished and the link is usable.
        case ready
        /// The sensor has nothing we do not already hold.
        case caughtUp
    }

    /// Juggluco asks for 15 at a time, and the sensor answers with exactly 15 six-byte chunks.
    static let batchSize = 15

    /// The gaps Juggluco leaves in the handshake, in seconds
    /// (AnytimeBleManager.kt:3163–3230).
    ///
    /// The order matters more than the numbers: a CT-4 will answer `0x22` requests perfectly well
    /// while they keep coming, and go silent the moment they stop. It only starts pushing on its
    /// own after init, and only starts pushing *instead of* answering once it has been told to go
    /// low power. Driving history straight out of the check response — which is what this driver
    /// used to do — therefore walks to the head of the history and then waits forever, because
    /// the sensor was never asked to push and never told that silence was allowed.
    static let initDelay: TimeInterval = 0.25
    /// `INIT_NO_ACK_STREAMING_GRACE_MS`. Some CT-4 transmitters never ACK setDate or init, so
    /// waiting for the ACK is not an option.
    static let initAckGrace: TimeInterval = 0.65
    /// History starts this long after entering streaming, not the instant low power is sent.
    static let backfillDelay: TimeInterval = 0.75
    /// `PULL_FALLBACK_MULTIPLIER` (3) × the 3-minute reading interval: if no push arrives, ask
    /// for the next id directly.
    static let pullFallbackDelay: TimeInterval = 9 * 60
    /// `NO_DATA_WATCHDOG_MULTIPLIER` (4) × the same interval: nothing at all from the sensor, so
    /// drop the link and let the transport recover.
    static let noDataDelay: TimeInterval = 12 * 60

    private(set) var step: Step = .idle
    /// First id not yet fed to the model. Persisted by the driver.
    private(set) var nextId: Int
    /// Newest id the sensor has shown us, from a push or from a batch. −1 until one arrives.
    private(set) var headId: Int = -1
    /// A 0x22 is on the wire and no response has landed yet, so a late or duplicated frame
    /// must not trigger a second request.
    private var awaitingBatch = false
    /// The init is out but unacknowledged.
    private(set) var awaitingInitAck = false

    init(nextId: Int) {
        self.nextId = max(0, nextId)
    }

    // MARK: - handshake

    /// A healthy check response. Juggluco's first move is the clock, sent without waiting for an
    /// answer; the init follows `initDelay` later via `initDue()`.
    mutating func checkAccepted(now: Date = Date(), calendar: Calendar = .current) -> [Action] {
        awaitingInitAck = true
        return [.send(AnytimeCtFrames.setDateSummed(now: now, calendar: calendar))]
    }

    /// The init, once `initDelay` has elapsed.
    mutating func initDue() -> [Action] {
        [.send(AnytimeCtFrames.initSummed())]
    }

    /// The sensor acknowledged the init (0x06). Low power goes out here, and only now is the
    /// sensor told it may stop answering and start pushing.
    mutating func initAcknowledged() -> [Action] {
        guard awaitingInitAck else { return [] }
        awaitingInitAck = false
        return [.send(AnytimeCtFrames.lowPowerSummed())]
    }

    /// The ACK never came. Juggluco carries on when it already has a timeline, because waiting
    /// is what made it disconnect just before the next push arrived.
    mutating func initAckTimedOut(hasTimeline: Bool) -> [Action] {
        guard awaitingInitAck, hasTimeline else { return [] }
        awaitingInitAck = false
        return [.send(AnytimeCtFrames.lowPowerSummed())]
    }

    /// Start a fresh connection. Only the persisted cursor is reloaded from disk; `headId`
    /// stays, because it is a monotonic lower bound on what the sensor has and throwing it
    /// away would make every reconnect ask for a batch it already knows is unnecessary.
    mutating func begin() {
        step = .awaitHandshake
        awaitingBatch = false
    }

    /// The handshake completed. Backfill unless the cursor is already at or past the head.
    mutating func handshakeComplete() -> [Action] {
        step = .backfilling
        // `nextId == headId` means the newest record we know about has still not been fed, so
        // it is requested as part of the next batch.
        guard nextId <= headId || headId < 0 else {
            step = .holding
            return [.ready, .caughtUp]
        }
        awaitingBatch = true
        return [.ready, .send(pull(nextId))]
    }

    mutating func receive(_ bytes: [UInt8]) -> [Action] {
        guard let opcode = bytes.first, AnytimeCtFrames.verifySum(bytes) else { return [] }
        switch opcode {
        case 0x0D,
             0x22: return handleBatch(bytes)
        case 0x07: return handlePush(bytes)
        case 0x08: return handleSingleRecord(bytes)
        default: return []
        }
    }

    // MARK: - 0x22 batch

    private mutating func handleBatch(_ bytes: [UInt8]) -> [Action] {
        let records = AnytimeCtFrames.parseWideRawSeriesRecords(bytes)
        awaitingBatch = false

        // Nothing at all: the sensor has no data from `nextId` on, so that is the head. This is
        // also the `FF`-only answer, and the reason the old `else { nextId += 1; pullNext() }`
        // loop had to go — incrementing past a placeholder just asks the same empty question
        // again, forever.
        guard !records.isEmpty else {
            step = .holding
            return [.caughtUp]
        }

        // A repeated or late copy of a batch we already handled.
        let fresh = records.filter { $0.glucoseId >= nextId }
        guard !fresh.isEmpty else { return [] }

        var actions: [Action] = []
        let last = fresh[fresh.count - 1]
        // A short batch means the sensor ran out — the parser stops at the first `FF`
        // placeholder, so fewer than we asked for is the end of the history, not a hiccup.
        // That makes `last` the newest thing the sensor has, whether or not a push already told
        // us about it: on the 2026-09-27 device run the sensor went into low power and dropped
        // the link before ever pushing id 5156, so the next connection's batch answer was the
        // only way to learn the head had moved, and `headId` (still 5155, from the one push that
        // did arrive) was stale. Advancing it here is what makes the newest pulled record show up
        // as the current value instead of silently joining history.
        let isShortBatch = records.count < Self.batchSize
        if isShortBatch { headId = max(headId, last.glucoseId) }
        // The record the sensor itself pushed, or the newest one a short batch just revealed, is
        // only shown as the current value while it is still the newest thing we have.
        let isHead = isShortBatch || last.glucoseId == headId
        let history = isHead ? Array(fresh.dropLast()) : fresh
        if !history.isEmpty { actions.append(.history(history)) }
        nextId = last.glucoseId + 1
        if isHead { actions.append(.live(last)) }

        if isShortBatch {
            step = .holding
            actions.append(.caughtUp)
            return actions
        }
        if headId >= 0, nextId > headId {
            step = .holding
            actions.append(.caughtUp)
            return actions
        }
        step = .backfilling
        awaitingBatch = true
        actions.append(.send(pull(nextId)))
        return actions
    }

    // MARK: - 0x07 push

    private mutating func handlePush(_ bytes: [UInt8]) -> [Action] {
        guard let record = AnytimeCtFrames.parseWideRawRecords(bytes).first else { return [] }
        let isNewest = record.glucoseId > headId
        headId = max(headId, record.glucoseId)

        // The push is the only trustworthy clock: it lands within seconds of the reading being
        // taken, whereas anything we pull may be hours old.
        var actions: [Action] = isNewest ? [.anchor(record)] : []

        // A copy of a push already accounted for, or a late one behind the cursor.
        guard record.glucoseId >= nextId else { return actions }

        if record.glucoseId == nextId {
            nextId = record.glucoseId + 1
            step = .holding
            awaitingBatch = false
            actions.append(.live(record))
            return actions
        }

        // Behind the cursor: the pushed record has to reach the model in ascending order like
        // everything else, so it comes back through a 0x22 batch and is shown live only if it
        // is still the newest by then.
        step = .backfilling
        if !awaitingBatch {
            awaitingBatch = true
            actions.append(.send(pull(nextId)))
        }
        return actions
    }

    // MARK: - 0x08 single record

    /// A single record, answering a legacy 0x08 request. The CT4 walk does not use 0x08, but a
    /// transmitter may volunteer one, and it has to respect the same cursor.
    private mutating func handleSingleRecord(_ bytes: [UInt8]) -> [Action] {
        guard let record = AnytimeCtFrames.parseWideRawRecords(bytes).first else { return [] }
        guard record.glucoseId >= nextId else { return [] }
        nextId = record.glucoseId + 1
        step = .holding
        if headId >= 0, record.glucoseId == headId { return [.live(record)] }
        return [.history([record])]
    }

    private func pull(_ id: Int) -> Data {
        AnytimeCtFrames.pullGlucoseSeriesSummed(nextId: id, count: Self.batchSize)
    }
}
