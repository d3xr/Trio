//
//  OttaiCloudUploader.swift
//  xdrip
//
//  Ottai / Syai CGM driver — sends the readings xDrip accepted to the Syai
//  cloud, so the Syai Tag app, the Syai website and its followers show the
//  same values as xDrip.
//

import Foundation

final class OttaiCloudUploader {

    /// One reading, with the raw fields the Syai server wants.
    struct Sample: Codable {
        let dataNo: Int
        let runtimeSec: Int
        let voltage: Int
        let rawCurrent: Int
        let temperatureC: Double
        /// Glucose in mmol/L (the sensor formula result).
        let mmol: Double
        /// The time of the reading, ms since 1970.
        let sampleMs: Int64
        /// When the app received the packet, ms since 1970.
        let receivedAtMs: Int64
        /// The 12-byte record (00 00 ‖ dataNo ‖ 8 bytes) — sent as "origin".
        let originBytes: [UInt8]
        let live: Bool
    }

    // MARK: - constants

    /// The hardware model of this phone, e.g. "iPhone16,1".
    static let deviceModel: String = {
        var sys = utsname()
        uname(&sys)
        let machine = withUnsafeBytes(of: &sys.machine) { buf in
            String(decoding: buf.prefix(while: { $0 != 0 }), as: UTF8.self)
        }
        return machine.isEmpty ? "iPhone" : machine
    }()
    /// 1 = a reading. Every 5th reading also goes as a 2 (checkpoint), as in SyaiKit.
    private static let dataTypeSensor = 1
    private static let dataTypeCheckpoint = 2
    private static let glucoseStatusNormal = 0

    private static let flushDelay: TimeInterval = 3.0
    private static let maxBatch = 200
    /// More than this and the oldest readings are dropped (about 3 days of 1-minute readings).
    private static let maxPending = 4000
    private static let firstRetryDelay: TimeInterval = 60
    private static let maxRetryDelay: TimeInterval = 15 * 60

    // MARK: - state

    private let sensorId: String
    // All instances share the queue and store, including briefly overlapping transmitters.
    private static let workQueue = DispatchQueue(label: "OttaiCloudUploader.work")
    private static var stores: [String: OttaiUploadOutbox] = [:]
    private var queue: DispatchQueue { Self.workQueue }
    private var outbox: OttaiUploadOutbox?
    private var flushWork: DispatchWorkItem?
    private var inFlight = false
    private var retryDelay: TimeInterval = OttaiCloudUploader.firstRetryDelay

    init(sensorId: String) {
        self.sensorId = OttaiConstants.canonicalSensorId(sensorId)
        queue.async { [self] in scheduleFlush(after: Self.flushDelay) }
    }

    private func loadOutbox() throws -> OttaiUploadOutbox {
        if let outbox = outbox { return outbox }
        if let stored = Self.stores[sensorId] {
            outbox = stored
            return stored
        }
        let directory = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                    appropriateFor: nil, create: true)
            .appendingPathComponent("OttaiUploadOutbox", isDirectory: true)
        let store = try OttaiUploadOutbox(url: directory.appendingPathComponent(sensorId + ".json"))
        Self.stores[sensorId] = store
        outbox = store
        return store
    }

    // A session change invalidates pending work. A separate revision also catches off → on
    // while a request for the same signed-in account is still waiting for its reply.
    struct Consent: Equatable {
        let account: OttaiAccountContext
        let revision: UUID
    }

    final class ConsentGate {
        struct State {
            let account: OttaiAccountContext
            let signedIn: Bool
            let enabled: Bool

            var accountProblem: String? {
                guard account.apiBase == OttaiConstants.apiBaseSyai else { return "Select the Syai region to upload readings." }
                guard signedIn, !account.userId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    return "Sign in to Syai to upload readings."
                }
                return nil
            }
        }

        private let lock = NSRecursiveLock()
        private var revision = UUID()
        private let load: () -> State
        private let save: (Bool) -> Void
        private let status: (String?) -> Void

        init(load: @escaping () -> State, save: @escaping (Bool) -> Void, status: @escaping (String?) -> Void) {
            self.load = load
            self.save = save
            self.status = status
        }

        func setUploadEnabled(_ enabled: Bool) {
            lock.lock(); defer { lock.unlock() }
            revision = UUID()
            save(enabled && load().accountProblem == nil)
            status(nil)
        }

        func current() -> Consent? {
            lock.lock(); defer { lock.unlock() }
            let state = load()
            guard state.enabled, state.accountProblem == nil else { return nil }
            return Consent(account: state.account, revision: revision)
        }

        /// Serialize a local outbox change against revocation. Never hold this lock over HTTP.
        @discardableResult
        func whileCurrent(_ consent: Consent, _ action: () throws -> Void) rethrows -> Bool {
            lock.lock(); defer { lock.unlock() }
            guard current() == consent else { return false }
            try action()
            return true
        }

        func setStatus(_ text: String, for consent: Consent) {
            whileCurrent(consent) { status(text) }
        }

        func unavailableReason() -> String? {
            lock.lock(); defer { lock.unlock() }
            let state = load()
            return state.accountProblem ?? (state.enabled ? nil : "Upload is off")
        }
    }

    private static let consentGate = ConsentGate(load: {
        let account = OttaiRegistry.accountContext()
        let signedIn = OttaiRegistry.loadSessionProfile() == .watch && OttaiCloudClient.isSignedIn
        return ConsentGate.State(account: account, signedIn: signedIn && OttaiRegistry.isCurrent(account),
                                 enabled: OttaiRegistry.loadCloudUploadEnabled())
    }, save: OttaiRegistry.saveCloudUploadEnabled, status: OttaiRegistry.saveCloudUploadStatus)

    static func setUploadEnabled(_ enabled: Bool) { consentGate.setUploadEnabled(enabled) }
    static func unavailableReason() -> String? { consentGate.unavailableReason() }

    // MARK: - enqueue

    /// Add one accepted reading. Nothing happens when the upload is off.
    func enqueue(reading: OttaiReading, mmol: Double, sampleMs: Int64, receivedAtMs: Int64, live: Bool) {
        guard let consent = Self.consentGate.current() else { return }
        let sample = Sample(
            dataNo: reading.record.dataNo,
            runtimeSec: reading.record.runtimeSec,
            voltage: reading.record.voltage,
            rawCurrent: reading.record.rawCurrent,
            temperatureC: reading.record.temperatureC,
            mmol: mmol,
            sampleMs: sampleMs,
            receivedAtMs: receivedAtMs,
            originBytes: reading.record.recordBytes,
            live: live
        )
        // Called on the transmitter's work queue. Finish persistence before it can
        // advance xDrip's delivered watermark, otherwise a crash can still lose uploads.
        queue.sync {
            do {
                let store = try loadOutbox()
                guard try Self.consentGate.whileCurrent(consent, {
                    try store.enqueue(sample, account: consent.account.userId, limit: Self.maxPending)
                }) else { return }
            } catch {
                fail("Could not save the upload queue.", for: consent)
                return
            }
            // Only wait the short delay when no retry is already scheduled.
            if !self.inFlight && self.flushWork == nil {
                self.scheduleFlush(after: Self.flushDelay)
            }
        }
    }

    // MARK: - flush

    private func scheduleFlush(after delay: TimeInterval) {
        flushWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.flushWork = nil
            self.flush()
        }
        flushWork = work
        queue.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func flush() {
        guard !inFlight, let consent = Self.consentGate.current() else { return }
        let store: OttaiUploadOutbox
        do {
            store = try loadOutbox()
            guard try Self.consentGate.whileCurrent(consent, { try store.save() }) else { return }
        } catch {
            fail("Could not save the upload queue.", for: consent)
            return
        }

        // Legacy readings without an owner stay local, including after a new account signs in.
        let batch = store.batch(for: consent, limit: Self.maxBatch)
        guard !batch.isEmpty else { return }
        let id = sensorId
        inFlight = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self else { return }
            let authorized = { Self.consentGate.current() == consent }
            let result = OttaiCloudClient.perform {
                // Use the Syai-only endpoint, even during a concurrent region switch. The
                // client checks this same consent on token renewal and request retries.
                OttaiSyaiClient.withPreparationContext(consent.account, stillAuthorized: authorized) {
                    Self.sendIfBound(stillAuthorized: authorized, lookup: {
                        let response = OttaiSyaiClient.getBindDeviceResult()
                        guard response.failure == nil else { return nil }
                        return Self.binding(response.body, for: id)
                    }, send: { deviceId in
                        var materials = OttaiRegistry.loadMaterials(sensorId: id)
                        materials.deviceId = deviceId
                        let body = Self.uploadBody(batch: batch, materials: materials)
                        guard authorized() else { return false }
                        return OttaiSyaiClient.uploadGlucose(body, expectedUserId: consent.account.userId) != nil
                    })
                }
            }
            self.queue.async {
                self.handleResponse(batch: batch, consent: consent, result: result.value ?? .failed("Check your Syai session."))
            }
        }
    }

    /// Require the MAC and a positive device ID in the same current binding record.
    static func binding(_ body: [String: Any]?, for sensorId: String) -> OttaiCloudClient.BindState? {
        guard let body, let payload = body["data"] ?? body["result"] else { return nil }
        if payload is NSNull { return .unbound }
        guard let data = payload as? [String: Any] else { return nil }
        if data.isEmpty { return .unbound }
        guard let device = (data["cgmDeviceRespVO"] ?? data) as? [String: Any],
              let mac = device["mac"] as? String, OttaiConstants.looksLikeMac(mac) else { return nil }
        if let outer = data["mac"] as? String, !OttaiConstants.matchesCanonicalOrKnownNativeAlias(outer, mac) {
            return nil
        }
        guard OttaiConstants.matchesCanonicalOrKnownNativeAlias(mac, sensorId) else { return .other(mac) }
        let id: Int?
        if let n = device["id"] as? NSNumber, String(cString: n.objCType) != "c" {
            id = Int(n.stringValue)
        } else {
            id = (device["id"] as? String).flatMap(Int.init)
        }
        guard let id, id > 0 else { return nil }
        return .thisSensor(deviceId: id)
    }

    enum UploadResult: Equatable {
        case sent, cancelled, failed(String)
    }

    static func sendIfBound(stillAuthorized: () -> Bool, lookup: () -> OttaiCloudClient.BindState?,
                            send: (Int) -> Bool) -> UploadResult {
        guard stillAuthorized() else { return .cancelled }
        let binding = lookup()
        guard stillAuthorized() else { return .cancelled }
        switch binding {
        case .thisSensor(let id)? where id > 0:
            let sent = send(id)
            guard stillAuthorized() else { return .cancelled }
            return sent ? .sent : .failed("Syai did not confirm the upload.")
        case .unbound?: return .failed("Link this sensor in the Syai app first.")
        case .other?: return .failed("Another sensor is linked in Syai. Check the selected sensor.")
        default: return .failed("Could not verify the current sensor link in Syai.")
        }
    }

    private func handleResponse(batch: [Sample], consent: Consent, result: UploadResult) {
        inFlight = false
        guard Self.consentGate.current() == consent else {
            // A new reading may have arrived under fresh consent while the old request ran.
            if Self.consentGate.current() != nil { scheduleFlush(after: Self.flushDelay) }
            return
        }
        switch result {
        case .cancelled: return
        case let .failed(reason): fail(reason, for: consent); return
        case .sent: break
        }
        let account = consent.account.userId
        do {
            guard try Self.consentGate.whileCurrent(consent, {
                try loadOutbox().acknowledge(batch, account: account)
            }) else { return }
        } catch {
            fail("Could not save the upload confirmation.", for: consent)
            return
        }
        retryDelay = Self.firstRetryDelay
        let stamp = DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .short)
        Self.consentGate.setStatus("\(batch.count) reading(s) uploaded at \(stamp)", for: consent)
        if outbox?.pending(account: account).isEmpty == false { scheduleFlush(after: 0.5) }
    }

    private func fail(_ reason: String, for consent: Consent) {
        guard Self.consentGate.current() == consent else { return }
        Self.consentGate.setStatus("Upload paused. " + reason, for: consent)
        scheduleFlush(after: retryDelay)
        retryDelay = min(retryDelay * 2, Self.maxRetryDelay)
    }

    /// Persist invalidation before lookup; only the bound record can replace the old id.
    static func refreshBoundDeviceId(_ materials: inout OttaiRegistry.DeviceMaterials,
                                     lookup: () -> OttaiCloudClient.BindState?, save: (Int) -> Void) -> Bool {
        materials.deviceId = 0
        save(0)
        guard case .thisSensor(let deviceId)? = lookup(), deviceId > 0 else { return false }
        materials.deviceId = deviceId
        save(deviceId)
        return true
    }

    // MARK: - request

    static func uploadBody(batch: [Sample], materials: OttaiRegistry.DeviceMaterials) -> [String: Any] {
        [
            "deviceId": materials.deviceId,
            "embeddedSoftVersion": embeddedSoftVersion(materials.deviceVersion),
            "dataList": batch.flatMap { s -> [[String: Any]] in
                guard s.dataNo % 5 == 0, s.dataNo != 0 else { return [dataListEntry(s)] }
                return [dataListEntry(s), dataListEntry(s, dataType: dataTypeCheckpoint)]
            },
        ]
    }

    static func dataListEntry(_ s: Sample, dataType: Int = dataTypeSensor) -> [String: Any] {
        let mmol = (s.mmol * 10).rounded() / 10
        return [
            "runSec": s.runtimeSec,
            "voltage": s.voltage,
            "timeAppReceive": s.receivedAtMs,
            "frontIdx": s.dataNo,
            "glucose": mmol,
            "cgmGlucose": mmol,
            "adjGlucose": mmol,
            "current": s.rawCurrent,
            "time": s.sampleMs,
            "glucoseStatus": glucoseStatusNormal,
            "alignId": NSNull(),
            "temperature": (s.temperatureC * 10).rounded() / 10,
            "origin": dataType == dataTypeSensor ? s.originBytes.map { Int($0) } : NSNull(),
            "dataType": dataType,
        ]
    }

    /// The cloud stores the version as "E1.1.4(V1.7.S2530.1)". The app sends the
    /// part in the brackets — the sensor firmware. Old versions have no brackets.
    static func embeddedSoftVersion(_ deviceVersion: String) -> String {
        let v = deviceVersion.trimmingCharacters(in: .whitespaces)
        if let open = v.firstIndex(of: "("), let close = v.lastIndex(of: ")"), open < close {
            let inner = v[v.index(after: open) ..< close].trimmingCharacters(in: .whitespaces)
            if !inner.isEmpty { return inner }
        }
        return v
    }

}

/// Durable raw readings, independent of xDrip's delivered-data watermark. Access only
/// on OttaiCloudUploader.work. Kept here so every app target using the uploader includes it.
final class OttaiUploadOutbox {
    private struct Account: Codable {
        var pending: [OttaiCloudUploader.Sample] = []
        var uploadedDataNos: Set<Int> = []
    }

    private struct State: Codable {
        var version = 1
        var accounts: [String: Account] = [:]
    }

    private let url: URL
    private var state: State
    private var dirty = false

    init(url: URL) throws {
        self.url = url
        if FileManager.default.fileExists(atPath: url.path) {
            state = try JSONDecoder().decode(State.self, from: Data(contentsOf: url))
            guard state.version == 1 else {
                throw CocoaError(.fileReadCorruptFile)
            }
        } else {
            state = State()
        }
    }

    var hasPending: Bool { state.accounts.values.contains { !$0.pending.isEmpty } }

    func pending(account: String) -> [OttaiCloudUploader.Sample] {
        state.accounts[account]?.pending ?? []
    }

    func batch(for consent: OttaiCloudUploader.Consent, limit: Int) -> [OttaiCloudUploader.Sample] {
        let owner = consent.account.userId
        guard !owner.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        return Array(pending(account: owner).prefix(limit))
    }

    func enqueue(_ sample: OttaiCloudUploader.Sample, account: String, limit: Int) throws {
        var entry = state.accounts[account] ?? Account()
        guard !entry.uploadedDataNos.contains(sample.dataNo) else { return }
        if let index = entry.pending.firstIndex(where: { $0.dataNo == sample.dataNo }) {
            entry.pending[index] = sample
        } else {
            entry.pending.append(sample)
        }
        if entry.pending.count > limit { entry.pending.removeFirst(entry.pending.count - limit) }
        state.accounts[account] = entry
        dirty = true
        try save()
    }

    /// Legacy xDrip+ import primitive. Trio++ never calls it when uploading or signing in.
    func assignUnownedSamples(to account: String, limit: Int) throws {
        guard !account.isEmpty, let unowned = state.accounts.removeValue(forKey: "") else { return }
        var entry = state.accounts[account] ?? Account()
        var known = entry.uploadedDataNos.union(entry.pending.map { $0.dataNo })
        let additional = unowned.pending.filter { known.insert($0.dataNo).inserted }
        entry.pending = (entry.pending + additional).sorted { $0.dataNo < $1.dataNo }
        if entry.pending.count > limit { entry.pending.removeFirst(entry.pending.count - limit) }
        state.accounts[account] = entry
        dirty = true
        try save()
    }

    func acknowledge(_ batch: [OttaiCloudUploader.Sample], account: String) throws {
        let sent = Set(batch.map { $0.dataNo })
        var entry = state.accounts[account] ?? Account()
        entry.uploadedDataNos.formUnion(sent)
        entry.pending.removeAll { sent.contains($0.dataNo) }
        state.accounts[account] = entry
        dirty = true
        try save()
    }

    func save() throws {
        guard dirty else { return }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(state)
        // Atomic replacement leaves the previous queue intact on an interrupted write.
        // BLE background uploads must be able to read it after the phone locks again.
        #if os(iOS)
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try data.write(to: url, options: .atomic)
        #endif
        dirty = false
    }
}
