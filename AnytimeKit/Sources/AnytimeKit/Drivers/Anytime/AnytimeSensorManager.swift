import CoreBluetooth
// Anytime / Yuwell CGM manager. Family-aware: CT2 ("CT-14") uses the ASCII-opcode protocol
// + empirical aging model; CT4 the summed protocol + MK4 reference chain; CT3/CT2.5 the
// legacy/wide record paths. Ported from JugglucoNG AnytimeBleManager (subset: connect,
// handshake, streaming, pull, fingerstick).
import Foundation

final class AnytimeSensorManager: NSObject, SensorDriver, CalibrationProvider, CBPeripheralDelegate {
    let sensorType: SensorType = .anytime

    var supportsManualCalibration: Bool { true }
    var supportsHardwareReset: Bool { true }
    /// Anytime computes glucose in-app from raw currents, and JugglucoNG applies the user's
    /// fingerstick locally (`applyUserCalibration`) rather than relying on the transmitter, so
    /// the correction is applied by `SensorCGMManager`.
    var calibrationKind: CalibrationKind { .software }

    var onGlucoseReading: ((GlucoseSample) -> Void)?
    var onSensorInfo: ((SensorInfo) -> Void)?
    var onError: ((String) -> Void)?
    var onHistoryReadings: (([GlucoseSample]) -> Void)?
    var onCalibrationResult: ((Bool, String) -> Void)?

    /// Injected by the owning `AnytimeCGMManager` — a replaced sensor's driver must never write
    /// into the replacement's state.
    var stateStore: SensorStateStore = InMemorySensorStateStore()

    var batteryMillivolts: Int { Int((batteryVolts ?? 0) * 1000) }
    var batteryPercent: Int {
        guard let volts = batteryVolts else { return -1 }
        return AnytimeCtFrames.batteryPercent(volts: volts, lowThresholdVolts: lowBatteryVolts)
    }

    private let recordIntervalMs: Int64 = 3 * 60 * 1000

    private var warmup: AnytimeWarmup {
        AnytimeWarmup(minutes: familyEntry.warmupMinutes, recordIntervalMs: recordIntervalMs)
    }

    /// The warm-up the current family implies, or `nil` before the sensor's family is known
    /// (nothing attached yet), so the owning manager can fall back to the serial's table row.
    var currentWarmupMinutes: Int? {
        familyEntry.family == .unknown ? nil : familyEntry.warmupMinutes
    }

    /// The current family's rated life, for the manager's session/expiry display.
    var sensorLifetimeDays: Int { familyEntry.ratedLifetimeDays }

    /// The sensor's current record index, or `-1` while nothing has been heard yet.
    ///
    /// Warm-up is judged from the sensor's own head, never from the pull cursor: a fresh pairing
    /// on a long-running sensor starts the cursor at 0 while the sensor's head is in the
    /// thousands, and reading the cursor as the head is what made a running sensor look new.
    /// When the head is unknown the reading is let through — showing a reading is safer than
    /// hiding a real one behind a warm-up the driver cannot actually confirm.
    private var warmupHeadId: Int {
        if AnytimeFamilyTable.isCt2(familyEntry) { return ct2Session.headId ?? -1 }
        if ct4WalkEngaged { return ct4Session.headId } // -1 until the sensor speaks
        return nextGlucoseId
    }

    private var peripheral: CBPeripheral?
    private var writeChar: CBCharacteristic?
    private var notifyChar: CBCharacteristic?
    private var serial: String = ""
    private var deviceName: String = ""
    private var centralManager: CBCentralManager?
    private var kFactor: Float = 0
    private var rFactor: Float = 0
    private var batteryVolts: Float?
    private var nextGlucoseId: Int = 0
    private var familyEntry = AnytimeFamilyTable.unknown
    private var qr: AnytimeQrCalibration?
    private var isBound = false
    private var hasPushedKR = false
    private var timelineStartMs: Int64 = 0
    private var lastEmittedId = -1
    private var ct2Session = AnytimeCt2Session(isBound: false, nextId: 0)
    private var ct4Session = AnytimeCt4Session(nextId: 0)

    /// CT-4 is driven by `AnytimeCt4Session`: the 0x22 batch walk and the 0x07 push, with the
    /// cursor persisted so a relaunch resumes instead of replaying the whole history.
    ///
    /// Latched either because the table says CT-4, or because the frames proved a wide sensor
    /// the table could not place — the bench CT-4 is named `Anytime  4pro`, which the ported
    /// table files as CT5 purely because the name starts with the CT5 prefix. CT5 would use the
    /// legacy record layout and the linear model, so leaving it there is two wrong answers
    /// rather than one.
    private var ct4WalkEngaged = false
    /// What the frames said, once they have said anything.
    private var recordLayout: AnytimeCtFrames.RecordLayout?

    /// Families whose link is held open across pushes instead of being cut on a timer.
    ///
    /// CT2 and CT4 both create a record only every ~3 min and hand it over as a push on the open
    /// link, so a 25 s visit almost never overlaps one. The old driver cut CT-4 off on that same
    /// timer, which is why it never saw a push at all and never got past id ~27.
    private var keepsLinkOpen: Bool { AnytimeFamilyTable.isCt2(familyEntry) || ct4WalkEngaged }

    /// A CT2 link is held open across pushes, so nothing else ends one whose handshake stalled
    /// except iOS's supervision timeout. Drop it ourselves and let the transport reconnect.
    private static let handshakeTimeout: TimeInterval = 15
    private var handshakeWatchdog: DispatchWorkItem?

    /// Cycle window for the non-CT2 families. CT2 never uses it: the CT-14 creates a record
    /// only every ~3 min and hands it over as a push on the open link, so a 25 s visit almost
    /// never overlaps one, and the official Poctech app keeps the link open across pushes.
    /// The other families push sooner, so a short visit gets the data and a clean disconnect
    /// (which lets the transmitter re-advertise at once) beats an iOS supervision-timeout death.
    private static let holdWindow: TimeInterval = 25
    /// Once a reading actually arrives we have what we came for — cycle promptly.
    private static let postDataDisconnectDelay: TimeInterval = 2
    private var cycleDisconnectWorkItem: DispatchWorkItem?

    /// Last handshake step sent, and how many CT4 fallback rungs we have already tried.
    private var lastHandshakeStep: Ct4Fallback.Step = .none
    private var ct4FallbackAttempts = 0

    /// Pause between 0x22 requests.
    ///
    /// Juggluco waits ~2 s between batches — its capture shows 2 s almost throughout and never
    /// 0. Asking for the next batch the instant the previous one lands is several times faster,
    /// and on the bench the transmitter stopped answering and iOS dropped the link with a
    /// supervision timeout roughly every 40 s. Paced like Juggluco, the walk holds the link.
    private static let ct4BatchDelay: TimeInterval = 2.0
    private var ct4SendWorkItem: DispatchWorkItem?

    /// The CT-4 handshake and its two backstops. A CT-4 answers `0x22` requests for as long as
    /// they keep coming and then goes silent: it only starts pushing once it has been init'd and
    /// told to go low power, and this driver used to send neither, so it walked to the head of
    /// the history and then waited forever on a push that could not come. The two watchdogs
    /// cover the remaining case of a push that is simply lost.
    /// Named deferred work: one slot per step, so scheduling a later step cannot silently
    /// cancel an earlier one.
    ///
    /// A single shared slot is what dropped the CT-4 init frame. `checkAccepted` schedules the
    /// init at +250 ms and then the ACK grace at +900 ms; with one slot the second call cancelled
    /// the first, so the init — the entire point of the handshake — never went out and the sensor
    /// was left un-initialised with the old symptom intact.
    final class DeferredSteps {
        enum Step: Hashable {
            /// The 0x06 init, `initDelay` after the clock.
            case ct4Init
            /// The window in which an init ACK is still expected.
            case ct4InitAckGrace
            /// The first 0x22 batch, `backfillDelay` after low power.
            case ct4Backfill
        }

        private let queue: DispatchQueue
        private var items: [Step: DispatchWorkItem] = [:]

        init(queue: DispatchQueue = .main) { self.queue = queue }

        func schedule(_ step: Step, after delay: TimeInterval, _ block: @escaping () -> Void) {
            items[step]?.cancel()
            let work = DispatchWorkItem(block: block)
            items[step] = work
            queue.asyncAfter(deadline: .now() + delay, execute: work)
        }

        func cancel(_ step: Step) {
            items.removeValue(forKey: step)?.cancel()
        }

        func cancelAll() {
            items.values.forEach { $0.cancel() }
            items.removeAll()
        }

        func isPending(_ step: Step) -> Bool { items[step] != nil }
    }

    private let ct4Steps = DeferredSteps()

    /// The CT-4 handshake's two backstops, armed and re-armed independently — see
    /// `armCt4PullFallback` / `armCt4NoDataWatchdog`.
    private var ct4PullFallbackWorkItem: DispatchWorkItem?
    private var ct4NoDataWorkItem: DispatchWorkItem?
    private var lastCt4DataAt: Date?

    /// Opcodes the CT2 session owns; anything else on a CT2 link still goes through `switch`.
    private static let ct2SessionOpcodes: Set<UInt8> = [
        AnytimeCtFrames.rxCt2HandshakeAck, AnytimeCtFrames.rxCt2Check, AnytimeCtFrames.rxCt2SetDateAck,
        AnytimeCtFrames.rxCt2InitAck, AnytimeCtFrames.rxCt2RestoreReply, AnytimeCtFrames.rxCt2LowPowerAck,
        AnytimeCtFrames.rxCt2PushGlucose, AnytimeCtFrames.rxCt2PullResponse
    ]

    /// Opcodes the CT4 session owns: the batch request/response and the single record, in
    /// either its push (0x07) or legacy pull (0x08) form.
    private static let ct4SessionOpcodes: Set<UInt8> = [0x07, 0x08, 0x22, 0x0D]

    private enum Phase { case discovering, handshaking, streaming }
    private var phase: Phase = .discovering

    private var lowBatteryVolts: Float {
        switch familyEntry.family {
        case .ct2_5,
             .ct4: return 2.97
        case .ct3Plus,
             .ct3Ultrasonic,
             .ct3Yuwell: return 3.9
        default: return 4.05
        }
    }

    // MARK: - SensorDriver

    /// Name-prefix match against the family table, with an advertised-service fallback for
    /// devices that hide their real name.
    func matches(name: String?, advertisedServices: [CBUUID]) -> Bool {
        if AnytimeProtocol.isAnytimeDevice(name: name) { return true }
        return advertisedServices.contains(AnytimeProtocol.serviceUUID)
            || advertisedServices.contains(AnytimeProtocol.legacyServiceUUID)
    }

    func attach(
        peripheral: CBPeripheral,
        serial: String,
        centralManager: CBCentralManager,
        advertisedLocalName: String?
    ) {
        self.peripheral = peripheral
        self.serial = serial
        self.centralManager = centralManager
        deviceName = AnytimeFamilyTable.resolveHandshakeName(advertisedLocalName, peripheral.name, serial)
        // A remembered family wins over whatever name this connection happens to carry: iOS
        // often only has the cached GAP name, and re-deriving the family from it is what
        // misfiled the CT-4 as a CT-5. Only a serial-shaped name is ever remembered, so a
        // generic "Anytime  4pro" cannot become the cached answer.
        if let remembered = AnytimeResolvedFamilyCache.entry(for: peripheral.identifier, store: stateStore) {
            familyEntry = remembered
        } else {
            familyEntry = AnytimeFamilyTable.resolve(deviceName)
            if AnytimeFamilyTable.isAuthoritativeName(deviceName) {
                AnytimeResolvedFamilyCache.remember(prefix: familyEntry.prefix, for: peripheral.identifier, store: stateStore)
            }
        }
        loadKR()
        qr = (kFactor > 0 && rFactor > 0) ? AnytimeQrCalibration.manual(k: kFactor, r: rFactor) : nil
        timelineStartMs = Int64(stateStore.integer(forKey: "anytime_timeline_at_\(serial)"))
        nextGlucoseId = stateStore.integer(forKey: "anytime_last_id_\(serial)")
        isBound = stateStore.bool(forKey: "anytime_bound_\(serial)")
        ct2Session = AnytimeCt2Session(isBound: isBound, nextId: nextGlucoseId)
        ct4Session = AnytimeCt4Session(nextId: nextGlucoseId)
        ct4WalkEngaged = AnytimeFamilyTable.isCt4(familyEntry)
        recordLayout = nil
        // The connection is the reference point until a frame lands, so a session in which the
        // sensor never speaks still has something for the no-data watchdog to measure against.
        lastCt4DataAt = Date()
        restoreCalibratorState()
        phase = .discovering
        lastHandshakeStep = .none
        ct4FallbackAttempts = 0
        peripheral.delegate = self
        peripheral.discoverServices([AnytimeProtocol.serviceUUID, AnytimeProtocol.legacyServiceUUID])
        // Beat the iOS supervision timeout even if the handshake stalls (not CT2/CT4, see keepsLinkOpen).
        if !keepsLinkOpen { scheduleCycleDisconnect(after: Self.holdWindow) }
        armHandshakeWatchdog()
        dlog(
            "Anytime: attach \(serial) name=\"\(deviceName)\" advName=\"\(advertisedLocalName ?? "nil")\" peripheralName=\"\(peripheral.name ?? "nil")\" family=\(familyEntry.family.rawValue) prefix=\(familyEntry.prefix) qr=\(qr != nil)"
        )
    }

    private func armHandshakeWatchdog() {
        handshakeWatchdog?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.phase != .streaming,
                  let centralManager = self.centralManager, let peripheral = self.peripheral else { return }
            // A CT4 that ignored the front of the handshake may still answer a
            // differently-framed probe; try the ladder before tearing the link down.
            if self.tryCt4HandshakeFallback() { return }
            dlog("Anytime: handshake stalled for \(Self.handshakeTimeout)s, dropping the link")
            centralManager.cancelPeripheralConnection(peripheral)
        }
        handshakeWatchdog = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.handshakeTimeout, execute: work)
    }

    /// One rung of the CT4 escalation ladder. Returns true when a probe was sent and the
    /// caller should keep the link (the watchdog re-arms itself for the next rung).
    ///
    /// Fires for any summed-protocol family, not just one the table names CT4: the whole
    /// point is to recover when the name resolved to the wrong family, which is exactly
    /// the case on the bench. CT2 keeps its own session state machine and never comes here.
    private func tryCt4HandshakeFallback() -> Bool {
        guard familyEntry.family != .ct2 else { return false }
        ct4FallbackAttempts += 1
        guard let frame = Ct4Fallback.next(step: lastHandshakeStep, attempt: ct4FallbackAttempts) else {
            dlog("Anytime CT4: no fallback left after \(ct4FallbackAttempts) attempt(s), giving up")
            return false
        }
        dlog("Anytime CT4: handshake fallback attempt \(ct4FallbackAttempts) after \(lastHandshakeStep)")
        send(frame, .check)
        armHandshakeWatchdog()
        return true
    }

    private func cancelHandshakeWatchdog() {
        handshakeWatchdog?.cancel()
        handshakeWatchdog = nil
    }

    /// Tear our own link down cleanly before iOS's supervision timeout. A clean
    /// `cancelPeripheralConnection` lets the transmitter re-advertise immediately; a
    /// timeout death makes it unreachable for minutes. Cancel a pending one whenever real
    /// data has just arrived so the cycle ends promptly instead of waiting out the window.
    private func scheduleCycleDisconnect(after delay: TimeInterval) {
        cycleDisconnectWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, let centralManager = self.centralManager, let peripheral = self.peripheral else { return }
            dlog("Anytime: preemptive clean disconnect (cycle)")
            centralManager.cancelPeripheralConnection(peripheral)
        }
        cycleDisconnectWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    func detach() {
        cycleDisconnectWorkItem?.cancel()
        cycleDisconnectWorkItem = nil
        ct4SendWorkItem?.cancel()
        ct4SendWorkItem = nil
        ct4Steps.cancelAll()
        ct4PullFallbackWorkItem?.cancel()
        ct4NoDataWorkItem?.cancel()
        ct4PullFallbackWorkItem = nil
        ct4NoDataWorkItem = nil
        cancelHandshakeWatchdog()
        peripheral?.delegate = nil
        peripheral = nil
        writeChar = nil
        notifyChar = nil
    }

    func submitFingerCalibration(mgDl: Int) -> Bool {
        guard let cmd = Self.fingerstickFrame(mgDl: mgDl, for: familyEntry) else {
            // CT2 has no frame: the app applies the fingerstick locally via `calibrationKind`
            // (`.software`), so it is accepted even though nothing is written to the sensor.
            dlog("Anytime: fingerstick \(mgDl) mg/dL kept local, \(familyEntry.family.rawValue) has no calibration frame")
            return true
        }
        guard let writeChar = writeChar else {
            dlog("Anytime: fingerstick \(mgDl) mg/dL (no link; applied locally)")
            return true
        }
        dlog("Anytime: fingerstick \(mgDl) mg/dL")
        peripheral?.writeValue(cmd, for: writeChar, type: Self.writeType(for: writeChar.properties))
        return true
    }

    /// The frame that hands a fingerstick to the transmitter, or `nil` when the family has none.
    /// CT2 (CT-14) has none: JugglucoNG's `pushReferenceBg` writes nothing for it, and the
    /// `08 00 <mg/dL> <sum>` frame it once used is acked (`08 55 AA 07`) without effect. That ack
    /// collides with the wide raw-record opcode 0x08 and earned a stray `U(next+1)` on the bench.
    static func fingerstickFrame(mgDl: Int, for family: AnytimeFamilyEntry) -> Data? {
        AnytimeFamilyTable.isCt2(family) ? nil : AnytimeProtocol.buildInputBgMg(mgdl: mgDl)
    }

    func setKR(k: Float, r: Float) {
        kFactor = k
        rFactor = r
        qr = AnytimeQrCalibration.manual(k: k, r: r)
        stateStore.setFloat(k, forKey: "anytime_k_\(serial)")
        stateStore.setFloat(r, forKey: "anytime_r_\(serial)")
    }

    private func loadKR() {
        kFactor = stateStore.float(forKey: "anytime_k_\(serial)")
        rFactor = stateStore.float(forKey: "anytime_r_\(serial)")
    }

    // MARK: - CT4 model state (step 5)

    /// The CT4 model is a stateful filter (`AnytimeCalibrator` carries the previous temperature
    /// and the previous filtered current), and it lives only in a process-wide dictionary. It is
    /// persisted here next to the cursor, because the two have to agree: the cursor says which
    /// id is next, the calibrator's `lastGlucoseId` says what the filter last saw, and resuming a
    /// filter from a state that is behind the cursor would feed it an out-of-order id.
    ///
    /// The alternative — re-feeding the whole history from id 0 on a cold launch — would be
    /// ~334 batches and ≈11 min every time, and would still be wrong after the first app kill.
    private func persistCalibratorState() {
        guard ct4WalkEngaged, let state = AnytimeAlgorithm.snapshotCalibratorState(serial) else { return }
        stateStore.setFloat(state.tempSmoothPrev, forKey: "anytime_ct4_temp_\(serial)")
        stateStore.setFloat(state.filteredPrev, forKey: "anytime_ct4_filtered_\(serial)")
        stateStore.setInteger(state.lastGlucoseId, forKey: "anytime_ct4_model_id_\(serial)")
    }

    private func restoreCalibratorState() {
        guard ct4WalkEngaged else { return }
        let key = "anytime_ct4_model_id_\(serial)"
        guard stateStore.hasValue(forKey: key) else { return }
        let state = AnytimeCalibrator.State(
            tempSmoothPrev: stateStore.float(forKey: "anytime_ct4_temp_\(serial)"),
            filteredPrev: stateStore.float(forKey: "anytime_ct4_filtered_\(serial)"),
            lastGlucoseId: stateStore.integer(forKey: key)
        )
        // A state ahead of the cursor cannot be reconciled — the ids in between are gone — so
        // start the filter clean rather than let it believe it has seen them.
        guard state.lastGlucoseId < nextGlucoseId else {
            dlog("Anytime CT4: dropping model state at id \(state.lastGlucoseId), cursor is \(nextGlucoseId)")
            return
        }
        AnytimeAlgorithm.restoreCalibratorState(serial, k0: kFactor, state: state)
        dlog("Anytime CT4: model state restored at id \(state.lastGlucoseId), cursor \(nextGlucoseId)")
    }

    /// Human-readable summary of the currently-held K/R, or `nil` if still on defaults.
    var factoryCalibrationSummary: String? {
        guard kFactor > 0, rFactor > 0 else { return nil }
        return String(format: "K=%.2f R=%.1f · %dd", kFactor, rFactor, familyEntry.ratedLifetimeDays)
    }

    /// Parses a scanned or manually-entered code and, if it is a genuine factory
    /// calibration (not a GS1/UDI product label), applies it via `setKR`.
    func submitFactoryQR(_ raw: String) -> Result<String, FactoryQRError> {
        guard let parsed = AnytimeQr.parse(raw) else { return .failure(.notRecognized) }
        guard parsed.isFactoryCalibration else { return .failure(.notFactoryCalibration) }
        setKR(k: parsed.k, r: parsed.r)
        return .success(factoryCalibrationSummary ?? "")
    }

    private func emitSensorInfo() {
        let start = timelineStartMs > 0 ? Date(timeIntervalSince1970: TimeInterval(timelineStartMs) / 1000)
            : Date()
        // Only claim a warm-up we have evidence for. Before the handshake answers, we do
        // not know the sensor's state at all, and reporting "warming up" for a sensor that
        // was started days ago is a claim we cannot support — the bench case read
        // "Warming up (14940 min elapsed)" on a running sensor that had never reported.
        // An explicit `.unknown` says what we actually know: the link is up, the state is not.
        let status: SensorStatus
        if phase == .streaming {
            status = .active
        } else if phase == .handshaking, isWarmupOnlyFamily {
            status = .warmingUp
        } else {
            status = .unknown
        }
        let info = SensorInfo(
            serial: serial,
            type: .anytime,
            status: status,
            startDate: start,
            batteryLevel: batteryPercent,
            startDateVerified: timelineStartMs > 0
        )
        onSensorInfo?(info)
    }

    /// CT2 speaks its own session protocol and reports warm-up through the record index, so
    /// for it the handshake state is genuine information. The summed families have no way to
    /// tell before the first record arrives.
    private var isWarmupOnlyFamily: Bool { AnytimeFamilyTable.isCt2(familyEntry) }

    // MARK: - CBPeripheralDelegate

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        dlog(
            "Anytime: services=\((peripheral.services ?? []).map(\.uuid.uuidString)) error=\(error?.localizedDescription ?? "nil")"
        )
        for service in peripheral.services ?? [] {
            peripheral.discoverCharacteristics(
                [
                    AnytimeProtocol.notifyCharUUID,
                    AnytimeProtocol.writeCharUUID,
                    AnytimeProtocol.legacyNotifyUUID,
                    AnytimeProtocol.legacyWriteUUID
                ], for: service
            )
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        let found = (service.characteristics ?? [])
            .map { "\($0.uuid.uuidString)(props=0x\(String($0.properties.rawValue, radix: 16)))" }
        dlog("Anytime: chars for \(service.uuid.uuidString)=\(found) error=\(error?.localizedDescription ?? "nil")")
        for c in service.characteristics ?? [] {
            if c.uuid == AnytimeProtocol.notifyCharUUID || c.uuid == AnytimeProtocol.legacyNotifyUUID {
                notifyChar = c
                peripheral.setNotifyValue(true, for: c)
                dlog("Anytime: subscribing notify \(c.uuid.uuidString)")
            }
            if c.uuid == AnytimeProtocol.writeCharUUID || c.uuid == AnytimeProtocol.legacyWriteUUID {
                writeChar = c
            }
        }
        // The handshake waits for the subscription to be confirmed (`didUpdateNotificationStateFor`),
        // otherwise the sensor's first ACK can arrive before iOS enabled notifications and be dropped.
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        dlog(
            "Anytime: notify \(characteristic.uuid.uuidString) isNotifying=\(characteristic.isNotifying) error=\(error?.localizedDescription ?? "nil")"
        )
        if let error {
            dlog("Anytime: notify subscription failed, dropping the link: \(error.localizedDescription)")
            centralManager?.cancelPeripheralConnection(peripheral)
            return
        }
        guard characteristic.isNotifying, writeChar != nil, notifyChar != nil, phase == .discovering else { return }
        phase = .handshaking
        startHandshake()
    }

    private func startHandshake() {
        dlog(
            "Anytime: handshake family=\(familyEntry.family.rawValue) prefix=\(familyEntry.prefix) voltageFlag=\(voltageFlag()) writeChar=\(writeChar != nil) notifyChar=\(notifyChar != nil)"
        )
        if AnytimeFamilyTable.isCt2(familyEntry) {
            dlog("Anytime CT2: session begin bound=\(isBound) nextId=\(nextGlucoseId)")
            armHandshakeWatchdog()
            perform(ct2Session.begin(deviceName: deviceName))
            return
        }
        if familyEntry.family == .ct4, voltageFlag() == 1 {
            send(AnytimeCtFrames.checkSummed(), .check)
            return
        }
        if [AnytimeFamily.ct3Plus, .ct3Yuwell, .ct3Ultrasonic, .ct4].contains(familyEntry.family) {
            send(AnytimeCtFrames.transmitterFormalSummed(), .transmitterFormal)
            return
        }
        send(AnytimeCtFrames.checkSummed(), .check)
    }

    /// Escalation ladder for a summed-protocol sensor that never answers its first frame.
    /// Pure: the manager does the sending, this only decides what (if anything) to try.
    ///
    /// Extends JugglucoNG `tryCt4HandshakeFallback` (AnytimeBleManager.kt:2388), which
    /// fires only for a family the table already knows is CT4. That gate cannot help when
    /// the name resolves to the wrong family — bench, 2026-09-27: "Anytime  4pro" is CT-4
    /// hardware that the table classifies as CT5, so the opener sent was `checkSummed`
    /// (a CT2.5/CT3 opcode) and the device ignored it. Climbing the ladder is the
    /// self-correcting answer: whichever family the name implies, the candidates for a
    /// summed transmitter are the same, so a device that does not answer the opener gets
    /// asked properly instead of being written off.
    enum Ct4Fallback {
        /// The handshake step we last sent, which is what a timeout is judged against.
        enum Step { case none, check, transmitterFormal, setDate, initFrame }

        /// Next frame to try, or `nil` to give up and let the caller drop the link.
        ///
        /// `setDate`/`initFrame` are excluded: a sensor that got that far accepted the
        /// session, and re-probing the front of the ladder would only restart it.
        static func next(step: Step, attempt: Int) -> Data? {
            guard step == .check || step == .transmitterFormal else { return nil }
            switch attempt {
            // The CT-4/CT3-Plus opener, in case the family was resolved wrong and the
            // device is waiting for this rather than for a check.
            case 1: return AnytimeCtFrames.transmitterFormalSummed()
            case 2: return AnytimeCtFrames.checkSummed()
            // Unsummed variants, which some firmware pattern-matches on exclusively.
            case 3: return AnytimeCtFrames.transmitterFormalPlain()
            case 4: return AnytimeCtFrames.checkPlain()
            default: return nil
            }
        }
    }

    private func voltageFlag() -> Int { qr?.voltageFlag ?? 0 }

    func peripheral(_: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error _: Error?) {
        guard let data = characteristic.value, !data.isEmpty else { return }
        let bytes = [UInt8](data)
        dlog("Anytime: rx [\(characteristic.uuid.uuidString)] \(Self.hex(bytes)) (phase=\(phase))")
        if AnytimeFamilyTable.isCt2(familyEntry), Self.ct2SessionOpcodes.contains(bytes[0]) {
            handleCt2Frame(bytes)
            return
        }
        // CT-4's own conversation: the 0x22 batch walk and the 0x07 push. These opcodes are
        // shared with the legacy single-record path, so the family decides which one runs.
        if ct4WalkEngaged, Self.ct4SessionOpcodes.contains(bytes[0]) {
            handleCt4Frame(bytes)
            return
        }
        // The init ACK belongs to the CT-4 handshake, not to the old "0x06 means streaming" rule.
        if ct4WalkEngaged, bytes[0] == 0x06 {
            handleCt4InitAck()
            return
        }
        switch bytes[0] {
        case 0x06:
            enterStreaming()
        case 0x05:
            handleWideCheck(bytes)
        case 0x20:
            handleFormalVersion(bytes)
        case 0x15:
            send(AnytimeCtFrames.checkSummed(), .check)
        case 0x07,
             0x08:
            handleRawRecords(bytes)
        case 0x0D,
             0x22:
            handleWideSeries(bytes)
        case 0x0C:
            handleComputed(bytes)
        case AnytimeProtocol.rxInputBgAck:
            onCalibrationResult?(true, "Fingerstick accepted")
        case AnytimeProtocol.rxInputKRAck:
            hasPushedKR = true
        case AnytimeCtFrames.rxUnbindAckGeneric,
             AnytimeProtocol.rxUnbindAck:
            onError?("Sensor unbound")
        default:
            break
        }
    }

    private func handleCt2Frame(_ bytes: [UInt8]) {
        if bytes[0] == AnytimeCtFrames.rxCt2Check { handleCt2Check(bytes) }
        if bytes[0] == AnytimeCtFrames.rxCt2RestoreReply, let clock = AnytimeCtFrames.parseCt2RestoreReply(bytes) {
            dlog(
                "Anytime CT2: sensor clock \(clock.year ?? 0)-\(clock.month ?? 0)-\(clock.day ?? 0) \(clock.hour ?? 0):\(clock.minute ?? 0)"
            )
        }
        if bytes[0] == AnytimeCtFrames.rxCt2PushGlucose,
           let push = AnytimeCtFrames.parseCt2GlucoseRecord(bytes)
        {
            reanchorTimeline(toFreshRecord: push.record.glucoseId)
        }
        let actions = ct2Session.receive(bytes, now: Date())
        // The session owns the pull cursor. Store it before delivering anything so a relaunch
        // cannot restart one record early and deliver it twice.
        nextGlucoseId = ct2Session.nextId
        stateStore.setInteger(nextGlucoseId, forKey: "anytime_last_id_\(serial)")
        perform(actions)
    }

    private func perform(_ actions: [AnytimeCt2Session.Action]) {
        for action in actions {
            switch action {
            case let .send(data):
                dlog("Anytime CT2: TX \(data.map { String(format: "%02x", $0) }.joined())")
                send(data)
            case let .emit(record):
                dlog("Anytime CT2: record id=\(record.glucoseId) iw=\(record.iwNa) T=\(record.temperatureC)")
                emit(record)
            case .markBound:
                isBound = true
                stateStore.setBool(true, forKey: "anytime_bound_\(serial)")
                dlog("Anytime CT2: bound")
            case .ready:
                cancelHandshakeWatchdog()
                phase = .streaming
                emitSensorInfo()
            case .caughtUp:
                dlog("Anytime CT2: caught up at nextId=\(nextGlucoseId)")
            }
        }
    }

    private func handleFormalVersion(_ bytes: [UInt8]) {
        if familyEntry.family == .ct4, voltageFlag() == 1 {
            send(AnytimeCtFrames.checkSummed(), .check)
            return
        }
        let version = formalVersionString(bytes)
        let needsVoltageSwitch = version.range(of: "V1[34]\\d{2}", options: [.regularExpression, .caseInsensitive]) != nil
        if needsVoltageSwitch, qr != nil {
            send(AnytimeCtFrames.modifyVoltage(voltageFlag()), .check)
        } else {
            send(AnytimeCtFrames.checkSummed(), .check)
        }
    }

    /// Best-effort ASCII version from a 0x20 response (bytes[1...] up to NUL).
    private func formalVersionString(_ bytes: [UInt8]) -> String {
        guard bytes.count >= 2 else { return "" }
        var chars: [UInt8] = []
        for b in bytes[1...] {
            if b == 0 { break }
            chars.append(b)
        }
        return String(bytes: chars, encoding: .ascii)?
            .trimmingCharacters(in: .whitespaces)
            .filter { $0.isLetter || $0.isNumber || ".-_".contains($0) } ?? ""
    }

    private func handleWideCheck(_ bytes: [UInt8]) {
        let status = AnytimeCtFrames.parseCheckResponse(bytes, lowBatteryThresholdVolts: lowBatteryVolts)
        if status.batteryVolts > 0 { batteryVolts = status.batteryVolts }
        emitSensorInfo()
        if phase != .handshaking { return }
        // A CT-4 must not go straight from check to history: clock, init, low power, and only
        // then the 0x22 walk.
        if ct4WalkEngaged {
            if status.isHealthy { handleCt4CheckAccepted() }
            return
        }
        enterStreaming()
    }

    /// `check → setDate → +250 ms init → (ACK | +650 ms) low power → +750 ms history`.
    private func handleCt4CheckAccepted() {
        dlog("Anytime CT4: check OK — clock, then init in \(AnytimeCt4Session.initDelay)s")
        performCt4(ct4Session.checkAccepted())
        ct4Steps.schedule(.ct4Init, after: AnytimeCt4Session.initDelay) { [weak self] in
            guard let self, self.ct4Session.awaitingInitAck else { return }
            self.performCt4(self.ct4Session.initDue())
        }
        ct4Steps.schedule(
            .ct4InitAckGrace,
            after: AnytimeCt4Session.initDelay + AnytimeCt4Session.initAckGrace
        ) { [weak self] in
            guard let self, self.ct4Session.awaitingInitAck else { return }
            dlog("Anytime CT4: init unacknowledged after \(AnytimeCt4Session.initAckGrace)s — continuing anyway")
            self.performCt4(self.ct4Session.initAckTimedOut(hasTimeline: self.hasTimeline))
            self.finishCt4Streaming()
        }
    }

    /// The init ACK (0x06). Only while it is still awaited: a repeated or late 0x06 must not
    /// re-enter streaming and start a second history backfill.
    private func handleCt4InitAck() {
        guard ct4Session.awaitingInitAck else { return }
        performCt4(ct4Session.initAcknowledged())
        finishCt4Streaming()
    }

    /// Low power is out; the link is now waiting on the sensor's own 3-minute push.
    private func finishCt4Streaming() {
        ct4Steps.cancel(.ct4Init)
        ct4Steps.cancel(.ct4InitAckGrace)
        phase = .streaming
        cancelHandshakeWatchdog()
        armCt4PullFallback()
        armCt4NoDataWatchdog()
        dlog("Anytime CT4: streaming, history in \(AnytimeCt4Session.backfillDelay)s")
        ct4Steps.schedule(.ct4Backfill, after: AnytimeCt4Session.backfillDelay) { [weak self] in
            guard let self, self.ct4WalkEngaged, self.phase == .streaming else { return }
            self.ct4Session.begin()
            self.performCt4(self.ct4Session.handshakeComplete())
        }
        emitSensorInfo()
    }

    /// Something to anchor a timeline on: a stored start, or history already walked.
    private var hasTimeline: Bool { timelineStartMs > 0 || nextGlucoseId > 0 }

    /// If no push arrives, ask for the next id directly.
    ///
    /// Re-armed on every frame the sensor sends, and on its own re-arm below — the two backstops
    /// are independent, as in Juggluco, where each runnable re-arms only itself. Re-arming both
    /// from one place is what would keep the 12-minute watchdog perpetually deferred by the
    /// 9-minute one, so it could never fire.
    private func armCt4PullFallback() {
        ct4PullFallbackWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.ct4WalkEngaged, self.phase == .streaming else { return }
            dlog(
                "Anytime CT4: no push for \(Int(AnytimeCt4Session.pullFallbackDelay / 60)) min — pulling id \(self.ct4Session.nextId) directly"
            )
            self.send(AnytimeCtFrames.pullGlucoseSummed(nextId: self.ct4Session.nextId))
            self.armCt4PullFallback()
        }
        ct4PullFallbackWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + AnytimeCt4Session.pullFallbackDelay, execute: work)
    }

    /// Nothing at all from the sensor, so drop the link and let the transport recover.
    ///
    /// The elapsed check is against the last frame rather than the timer alone, and the connection
    /// itself is the baseline until a frame arrives — otherwise a session in which the sensor never
    /// speaks at all would find no reference point and quietly stop arming.
    private func armCt4NoDataWatchdog() {
        ct4NoDataWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.ct4WalkEngaged, self.phase == .streaming else { return }
            let elapsed = Date().timeIntervalSince(self.lastCt4DataAt ?? Date())
            guard elapsed >= AnytimeCt4Session.noDataDelay else {
                self.armCt4NoDataWatchdog()
                return
            }
            dlog("Anytime CT4: no sensor data for \(Int(elapsed))s — dropping the link")
            guard let centralManager = self.centralManager, let peripheral = self.peripheral else { return }
            centralManager.cancelPeripheralConnection(peripheral)
        }
        ct4NoDataWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + AnytimeCt4Session.noDataDelay, execute: work)
    }

    private func handleCt2Check(_ bytes: [UInt8]) {
        if let check = AnytimeCtFrames.parseCt2CheckResponse(bytes) {
            dlog("Anytime CT2 self-test iw=\(check.iwNa) ib=\(check.ibNa) T=\(check.temperatureC) power=\(check.powerByte)")
        }
    }

    private func enterStreaming() {
        phase = .streaming
        cancelHandshakeWatchdog()
        pullNext()
        if kFactor > 0, rFactor > 0, !hasPushedKR {
            send(AnytimeProtocol.buildInputKR(k: kFactor, r: rFactor))
        }
        emitSensorInfo()
        // Re-arm from the moment streaming begins: the handshake time is not part of the window.
        if !keepsLinkOpen { scheduleCycleDisconnect(after: Self.holdWindow) }
    }

    // MARK: - CT4 session

    private func handleCt4Frame(_ bytes: [UInt8]) {
        lastCt4DataAt = Date()
        let actions = ct4Session.receive(bytes)
        // The session owns the cursor. Store it before delivering anything, as the CT2 path
        // does: a relaunch that restarts one record early would feed the model an id twice.
        // Commit too — a long walk's cursor otherwise only reaches `rawState` when a reading or
        // a calibration point happens to persist, and each reconnect after a dropout restarted
        // the walk from id 0.
        let cursorMoved = nextGlucoseId != ct4Session.nextId
        nextGlucoseId = ct4Session.nextId
        stateStore.setInteger(nextGlucoseId, forKey: "anytime_last_id_\(serial)")
        if cursorMoved { stateStore.commit() }
        performCt4(actions)
        // Every frame the sensor sends pushes both backstops out, exactly as Juggluco re-arms
        // them in processRawRecords — the timers exist for silence, not as a cadence.
        if phase == .streaming {
            armCt4PullFallback()
            armCt4NoDataWatchdog()
        }
    }

    private func performCt4(_ actions: [AnytimeCt4Session.Action]) {
        for action in actions {
            switch action {
            case let .send(data):
                if Self.ct4SendIsPaced(data) {
                    dlog("Anytime CT4: TX \(Self.hex([UInt8](data))) in \(Self.ct4BatchDelay)s")
                    scheduleCt4Send(data)
                } else {
                    send(data)
                }
            case let .history(records):
                dlog(
                    "Anytime CT4: \(records.count) history record(s), ids \(records.first!.glucoseId)…\(records.last!.glucoseId)"
                )
                deliverHistory(records)
            case let .live(record):
                dlog("Anytime CT4: live record id=\(record.glucoseId) iw=\(record.iwNa) T=\(record.temperatureC)")
                deliverLive(record)
            case let .anchor(record):
                // A push lands within seconds of the reading, so it is the only trustworthy
                // clock: anything pulled may be minutes or hours old. History must not anchor.
                reanchorTimeline(toFreshRecord: record.glucoseId)
            case .ready:
                cancelHandshakeWatchdog()
                phase = .streaming
                emitSensorInfo()
            case .caughtUp:
                dlog("Anytime CT4: caught up at nextId=\(ct4Session.nextId)")
            }
        }
        persistCalibratorState()
    }

    /// History records go through the model in order and out with their real timestamps, one
    /// chunk per batch so the repository is not handed 5000 single inserts.
    private func deliverHistory(_ records: [AnytimeRawRecord]) {
        var history: [GlucoseSample] = []
        for rec in records where !warmup.suppresses(glucoseId: rec.glucoseId, headId: warmupHeadId) {
            let result = AnytimeAlgorithm.compute(
                record: rec,
                family: familyEntry,
                qr: qr,
                sampleTimeMs: sampleTime(for: rec.glucoseId),
                sensorStartTimeMs: timelineStartMs,
                persistentSensorId: serial
            )
            history.append(GlucoseSample(
                timestamp: Date(timeIntervalSince1970: TimeInterval(sampleTime(for: rec.glucoseId)) / 1000),
                valueMgDl: result.mgdl, rawValue: rec.iwNa, rawI1: rec.ibNa, rawI2: rec.iwNa,
                sensorGlucose: result.mgdl, sensorSerial: serial
            ))
        }
        guard !history.isEmpty else { return }
        onHistoryReadings?(history)
    }

    /// Held back by `ct4BatchDelay` so the walk does not outrun the transmitter. The session has
    /// already latched `awaitingBatch` by the time it asks for this, so a push arriving in the
    /// gap does not queue a second request on top.
    /// Only the history walk is paced. The pacer has one slot, and anything else routed through it
    /// cancels what is queued: on the 2026-09-27 bench setDate, init and low power were each
    /// cancelled by the next one and by the first 0x22, so none of them reached the sensor.
    static func ct4SendIsPaced(_ data: Data) -> Bool {
        guard let opcode = data.first else { return false }
        return opcode == 0x22 || opcode == 0x0D
    }

    private func scheduleCt4Send(_ data: Data) {
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.ct4WalkEngaged else { return }
            self.send(data)
        }
        ct4SendWorkItem?.cancel()
        ct4SendWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.ct4BatchDelay, execute: work)
    }

    /// The current value. Only a live push may become this — a pulled record is history, even
    /// when it happens to be the newest thing we hold.
    private func deliverLive(_ rec: AnytimeRawRecord) {
        lastEmittedId = max(lastEmittedId, rec.glucoseId)
        if warmup.suppresses(glucoseId: rec.glucoseId, headId: warmupHeadId) {
            dlog(
                "Anytime CT4: warm-up, dropping record \(rec.glucoseId) (\(warmup.remainingMinutes(glucoseId: rec.glucoseId, headId: warmupHeadId)) min left)"
            )
            return
        }
        let result = AnytimeAlgorithm.compute(
            record: rec,
            family: familyEntry,
            qr: qr,
            sampleTimeMs: sampleTime(for: rec.glucoseId),
            sensorStartTimeMs: timelineStartMs,
            persistentSensorId: serial
        )
        onGlucoseReading?(GlucoseSample(
            valueMgDl: result.mgdl, rawValue: rec.iwNa, rawI1: rec.ibNa, rawI2: rec.iwNa,
            sensorGlucose: result.mgdl, sensorSerial: serial
        ))
    }

    // MARK: - Record handling

    /// Learn the record layout from the frame, and adopt the CT-4 conversation when the frames
    /// prove a sensor the table could not place.
    ///
    /// The layout is read off the frame instead of off the family name because the name can be
    /// wrong in a way that is not detectable: iOS offered only `Anytime  4pro`, the ported table
    /// files that as CT5 because the name starts with the CT5 prefix, and CT5 means the legacy
    /// layout and the linear model. On the bench CT-4 that understated the model's input current
    /// by ~40 % — the record's own checksum validates over 11 bytes, not 9.
    ///
    /// Adoption is deliberately narrow: only a sensor that is *not* already on a known wide
    /// family. CT2.5 and the CT3 variants keep the path they were validated on.
    private func handleRawRecords(_ bytes: [UInt8]) {
        if recordLayout == nil, let detected = AnytimeCtFrames.detectRecordLayout(bytes) {
            recordLayout = detected
            dlog("Anytime: \(bytes.count)-byte frame -> \(detected) record layout (family \(familyEntry.family.rawValue))")
        }
        if !ct4WalkEngaged, recordLayout == .wide, !AnytimeFamilyTable.isKnownWide(familyEntry.family) {
            adoptWideProtocolAsCt4()
            // The check already went out on the old path, so the rest of the handshake has to
            // start here rather than at the check. The 0x08 this frame answers is re-fetched by
            // the walk, so nothing is lost by not feeding it in.
            handleCt4CheckAccepted()
            return
        }
        let wide = recordLayout == .wide || AnytimeFamilyTable.isKnownWide(familyEntry.family)
        let records = wide ? AnytimeCtFrames.parseWideRawRecords(bytes) : AnytimeCtFrames.parseRawRecords(bytes)
        for rec in records { emit(rec) }
        if let last = records.last {
            nextGlucoseId = last.glucoseId + 1
            pullNext()
        } else {
            nextGlucoseId += 1
            pullNext()
        }
    }

    /// A sensor that speaks the wide layout but that the table placed on a family which does not
    /// is a CT-4 as far as this driver is concerned: the wide layout, the 0x22 batch walk and
    /// the CT-4 model all go together, and leaving it on the linear model would keep serving the
    /// wrong value even with the right bytes.
    ///
    /// The prefix is kept for logging only; the horizon and algorithm come from the CT-4 row
    /// (algorithm 10, 7220 records — the same values the SN87 row carries for this sensor).
    private func adoptWideProtocolAsCt4() {
        let was = familyEntry
        familyEntry = AnytimeFamilyEntry(prefix: was.prefix, family: .ct4, algorithm: 10, endNumber: 7220)
        ct4WalkEngaged = true
        // The link was scheduled to be cut on the non-CT-2 cycle timer, which is the very thing
        // that kept this sensor from ever reaching a push.
        cycleDisconnectWorkItem?.cancel()
        cycleDisconnectWorkItem = nil
        dlog(
            "Anytime: frames prove the wide layout but \"\(deviceName)\" resolved to \(was.family.rawValue) — adopting CT4 (algorithm 10, horizon 7220)"
        )
    }

    private func handleWideSeries(_ bytes: [UInt8]) {
        let records = AnytimeCtFrames.parseWideRawSeriesRecords(bytes)
        guard !records.isEmpty else { return }
        deliverHistory(records)
        if let last = records.last {
            nextGlucoseId = last.glucoseId + 1
            stateStore.setInteger(nextGlucoseId, forKey: "anytime_last_id_\(serial)")
        }
    }

    private func handleComputed(_ bytes: [UInt8]) {
        guard let record = AnytimeProtocol.parseComputedRecord(Data(bytes)) else { return }
        nextGlucoseId = record.glucoseId + 1
        guard !warmup.suppresses(glucoseId: record.glucoseId, headId: nextGlucoseId) else { return }
        let mgdl = Float(record.gluMgdl)
        onGlucoseReading?(GlucoseSample(
            valueMgDl: mgdl, rawValue: record.iwNa, rawI1: record.ibNa, rawI2: record.iwNa,
            sensorGlucose: mgdl, sensorSerial: serial
        ))
    }

    private func emit(_ rec: AnytimeRawRecord) {
        anchorTimelineIfNeeded(id: rec.glucoseId)
        lastEmittedId = max(lastEmittedId, rec.glucoseId)
        if warmup.suppresses(glucoseId: rec.glucoseId, headId: warmupHeadId) {
            dlog(
                "Anytime: warm-up, dropping record \(rec.glucoseId) (\(warmup.remainingMinutes(glucoseId: rec.glucoseId, headId: warmupHeadId)) min left)"
            )
            if !AnytimeFamilyTable.isCt2(familyEntry) {
                scheduleCycleDisconnect(after: Self.postDataDisconnectDelay)
            }
            return
        }
        let result = AnytimeAlgorithm.compute(
            record: rec,
            family: familyEntry,
            qr: qr,
            sampleTimeMs: sampleTime(for: rec.glucoseId),
            sensorStartTimeMs: timelineStartMs,
            persistentSensorId: serial
        )
        onGlucoseReading?(GlucoseSample(
            valueMgDl: result.mgdl, rawValue: rec.iwNa, rawI1: rec.ibNa, rawI2: rec.iwNa,
            sensorGlucose: result.mgdl, sensorSerial: serial
        ))
        // We have a reading — end the cycle promptly. CT2 stays connected for the next push.
        if !AnytimeFamilyTable.isCt2(familyEntry) {
            scheduleCycleDisconnect(after: Self.postDataDisconnectDelay)
        }
    }

    private func pullNext() {
        if AnytimeFamilyTable.isCt2(familyEntry) {
            send(AnytimeCtFrames.ct2PullGlucose(id: nextGlucoseId))
        } else {
            send(AnytimeCtFrames.pullGlucoseSummed(nextId: nextGlucoseId))
        }
    }

    // MARK: - Timeline

    private func anchorTimelineIfNeeded(id: Int) {
        guard timelineStartMs == 0, id > 0 else { return }
        timelineStartMs = Int64(Date().timeIntervalSince1970 * 1000) - Int64(id) * recordIntervalMs
        stateStore.setInteger(Int(timelineStartMs), forKey: "anytime_timeline_at_\(serial)")
        emitSensorInfo()
    }

    /// A push arrives within a couple of seconds of the record being taken, which makes it the
    /// only reliable clock: pulled records may be minutes or hours old.
    private func reanchorTimeline(toFreshRecord id: Int) {
        let start = Int64(Date().timeIntervalSince1970 * 1000) - Int64(id) * recordIntervalMs
        guard timelineStartMs == 0 || abs(start - timelineStartMs) > 30000 else { return }
        dlog("Anytime CT2: timeline re-anchored by push id=\(id), shift \((start - timelineStartMs) / 1000)s")
        timelineStartMs = start
        stateStore.setInteger(Int(timelineStartMs), forKey: "anytime_timeline_at_\(serial)")
        emitSensorInfo()
    }

    private func sampleTime(for id: Int) -> Int64 {
        timelineStartMs > 0 ? timelineStartMs + Int64(id) * recordIntervalMs
            : Int64(Date().timeIntervalSince1970 * 1000)
    }

    // MARK: - Helpers

    private func send(_ data: Data) {
        guard let writeChar = writeChar else { return }
        let type = Self.writeType(for: writeChar.properties)
        dlog("Anytime: tx -> \(Self.hex([UInt8](data))) (\(type == .withResponse ? "with" : "without") response)")
        peripheral?.writeValue(data, for: writeChar, type: type)
    }

    /// CoreBluetooth rejects a `.withResponse` write to a characteristic that only offers
    /// write-without-response: nothing reaches the sensor and the only trace is an error in
    /// `didWriteValueFor`. The CT4 write characteristic (00001002-…) has properties 0x04, so the
    /// type follows the properties, as JugglucoNG does (`PROPERTY_WRITE` else `NO_RESPONSE`).
    static func writeType(for properties: CBCharacteristicProperties) -> CBCharacteristicWriteType {
        properties.contains(.write) || !properties.contains(.writeWithoutResponse) ? .withResponse : .withoutResponse
    }

    func peripheral(_: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        if let error {
            dlog("Anytime: write \(characteristic.uuid.uuidString) failed: \(error.localizedDescription)")
        }
    }

    /// As `send`, but records which handshake step went out so a stalled CT4 can be
    /// judged (and escalated) by `Ct4Fallback`.
    private func send(_ data: Data, _ step: Ct4Fallback.Step) {
        lastHandshakeStep = step
        send(data)
    }

    static func hex(_ bytes: [UInt8]) -> String {
        bytes.map { String(format: "%02X", $0) }.joined(separator: " ")
    }
}
