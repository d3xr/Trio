// SPDX-License-Identifier: AGPL-3.0-or-later
import Foundation
import XCTest
@testable import XDripDrivers

/// No registry changes or HTTP. The closures stand for the read-only binding lookup and POST.
final class OttaiUploadConsentTests: XCTestCase {
    private typealias Uploader = OttaiCloudUploader
    private let sensor = "AABBCCDDEEFF"
    private var context = OttaiAccountContext(apiBase: OttaiConstants.apiBaseSyai,
                                              userId: "fixture", login: "fixture@example.invalid", generation: "one")
    private var signedIn = true
    private var enabled = false
    private var status: String?
    private lazy var gate = Uploader.ConsentGate(load: { [unowned self] in
        .init(account: self.context, signedIn: self.signedIn, enabled: self.enabled)
    }, save: { [unowned self] in self.enabled = $0 }, status: { [unowned self] in self.status = $0 })

    func testSwitchRequiresSignedInSyaiAccountAndRevokesOutstandingWork() throws {
        XCTAssertNil(gate.current())
        for base in [OttaiConstants.apiBaseGlobal, OttaiConstants.apiBase] {
            context = .init(apiBase: base, userId: "other", login: "", generation: "one")
            gate.setUploadEnabled(true)
            XCTAssertFalse(enabled)
            XCTAssertNil(gate.current())
        }
        context = .init(apiBase: OttaiConstants.apiBaseSyai, userId: " ", login: "", generation: "two")
        gate.setUploadEnabled(true)
        XCTAssertFalse(enabled)
        context = .init(apiBase: OttaiConstants.apiBaseSyai, userId: "fixture", login: "", generation: "three")
        signedIn = false
        gate.setUploadEnabled(true)
        XCTAssertFalse(enabled)
        signedIn = true
        gate.setUploadEnabled(true)
        let first = try XCTUnwrap(gate.current())
        gate.setStatus("Uploaded", for: first)
        XCTAssertEqual(status, "Uploaded")
        gate.setUploadEnabled(false)
        XCTAssertNil(gate.current())
        XCTAssertNil(status)
        gate.setUploadEnabled(true)
        XCTAssertNotEqual(first, try XCTUnwrap(gate.current()))
        gate.setStatus("Late response", for: first)
        XCTAssertNil(status)
    }

    func testConsentIsCheckedBeforeLookupAfterLookupAndAfterSend() throws {
        gate.setUploadEnabled(true)
        let consent = try XCTUnwrap(gate.current())
        let authorized = { self.gate.current() == consent }
        var posts = [Int]()
        let send: (Int) -> Bool = { posts.append($0); return true }
        XCTAssertEqual(Uploader.sendIfBound(stillAuthorized: authorized, lookup: {
            self.context.generation = "two"
            return .thisSensor(deviceId: 12)
        }, send: send), .cancelled)
        XCTAssertEqual(Uploader.sendIfBound(stillAuthorized: authorized, lookup: {
            XCTFail("Stale sessions cannot query the binding"); return nil
        }, send: send), .cancelled)
        XCTAssertTrue(posts.isEmpty)

        let next = try XCTUnwrap(gate.current())
        XCTAssertEqual(Uploader.sendIfBound(stillAuthorized: { self.gate.current() == next }, lookup: {
            .thisSensor(deviceId: 13)
        }, send: { id in
            posts.append(id)
            self.gate.setUploadEnabled(false)
            return true
        }), .cancelled)
        XCTAssertEqual(posts, [13])
    }

    func testOldAndUnownedReadingsStayLocalAfterAccountChange() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("outbox.json")
        let store = try OttaiUploadOutbox(url: url)
        func sample(_ id: Int) -> Uploader.Sample {
            .init(dataNo: id, runtimeSec: 60, voltage: 1, rawCurrent: 2, temperatureC: 25,
                  mmol: 5, sampleMs: 1, receivedAtMs: 2, originBytes: [], live: true)
        }
        try store.enqueue(sample(1), account: "", limit: 10)
        gate.setUploadEnabled(true)
        let first = try XCTUnwrap(gate.current())
        try store.enqueue(sample(2), account: first.account.userId, limit: 10)
        gate.setUploadEnabled(false)
        XCTAssertFalse(try gate.whileCurrent(first) {
            try store.enqueue(sample(3), account: first.account.userId, limit: 10)
        })
        context = .init(apiBase: OttaiConstants.apiBaseSyai, userId: "second", login: "", generation: "two")
        gate.setUploadEnabled(true)
        let second = try XCTUnwrap(gate.current())
        XCTAssertTrue(store.batch(for: second, limit: 10).isEmpty)
        try store.enqueue(sample(4), account: second.account.userId, limit: 10)
        let restored = try OttaiUploadOutbox(url: url)
        XCTAssertEqual(restored.batch(for: second, limit: 10).map(\.dataNo), [4])
        XCTAssertEqual(restored.pending(account: first.account.userId).map(\.dataNo), [2])
        XCTAssertEqual(restored.pending(account: "").map(\.dataNo), [1])
    }

    func testOnlyTheCurrentBindingSuppliesTheDestination() {
        var ids = [Int]()
        let responses: [[String: Any]?] = [
            nil, ["data": NSNull()], ["data": ["mac": "AABBCCDDEE01", "id": 12]],
            ["data": ["mac": sensor, "id": 0]], ["data": ["mac": sensor, "id": true]],
            ["data": ["mac": sensor, "id": 3.5]],
            ["data": ["mac": sensor, "id": 12, "cgmDeviceRespVO": ["mac": "AABBCCDDEE01"]]]
        ]
        for body in responses {
            let result = Uploader.sendIfBound(stillAuthorized: { true },
                lookup: { Uploader.binding(body, for: self.sensor) }, send: { ids.append($0); return true })
            guard case .failed = result else { return XCTFail("Invalid or different binding should block delivery") }
        }
        XCTAssertTrue(ids.isEmpty)
        for id in [21, 22] {
            let body = ["data": ["cgmDeviceRespVO": ["mac": "aa:bb:cc:dd:ee:ff", "id": String(id)]]]
            XCTAssertEqual(Uploader.sendIfBound(stillAuthorized: { true },
                lookup: { Uploader.binding(body, for: self.sensor) }, send: { ids.append($0); return true }), .sent)
        }
        XCTAssertEqual(ids, [21, 22])
    }
}
