@testable import AnytimeKit
import XCTest

/// The reference is the official Poctech app: every conversation it held with a CT-14 sensor in
/// the HCI capture is replayed against `AnytimeCt2Session`, and what the session sends after
/// each sensor frame must match, byte for byte, what Poctech sent at that point.
///
/// Regenerate the fixture with `Tools/extract_poctech_fixture.py`.
final class AnytimePoctechConformanceTests: XCTestCase {
    private let sensorName = "SN08TEST01"

    private func hex(_ s: String) -> [UInt8] {
        stride(from: 0, to: s.count, by: 2).map {
            let start = s.index(s.startIndex, offsetBy: $0)
            return UInt8(s[start ..< s.index(start, offsetBy: 2)], radix: 16)!
        }
    }

    private func hexString(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    private var bindClock: (date: Date, calendar: Calendar) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let date = calendar.date(from: DateComponents(year: 2026, month: 9, day: 26, hour: 15, minute: 56, second: 42))!
        return (date, calendar)
    }

    private func sends(_ actions: [AnytimeCt2Session.Action]) -> [String] {
        actions.compactMap {
            if case let .send(data) = $0 { return hexString(data) }
            return nil
        }
    }

    private func emittedIds(_ actions: [AnytimeCt2Session.Action]) -> [Int] {
        actions.compactMap {
            if case let .emit(record) = $0 { return record.glucoseId }
            return nil
        }
    }

    /// What Poctech sent before the first sensor frame, then after each one.
    private func expectedGroups(_ events: [AnytimePoctechFixtures.Event]) -> [[String]] {
        var groups: [[String]] = [[]]
        for event in events {
            if event.isTx {
                groups[groups.count - 1].append(event.hex)
            } else {
                groups.append([])
            }
        }
        return groups
    }

    func testSessionAnswersEverySensorFrameTheWayPoctechDid() {
        for link in AnytimePoctechFixtures.links {
            var session = AnytimeCt2Session(isBound: link.isBound, nextId: link.nextId)
            var actual: [[String]] = [sends(session.begin(deviceName: sensorName))]

            for event in link.events where !event.isTx {
                let actions = session.receive(hex(event.hex), now: bindClock.date, calendar: bindClock.calendar)
                actual.append(sends(actions))
            }

            XCTAssertEqual(actual, expectedGroups(link.events), link.name)
        }
    }

    func testEveryRecordPoctechReceivedIsEmittedExactlyOnce() {
        let expectedIds: [[Int]] = [[0], [1], [2, 3, 4], [30]]

        for (link, expected) in zip(AnytimePoctechFixtures.links, expectedIds) {
            var session = AnytimeCt2Session(isBound: link.isBound, nextId: link.nextId)
            _ = session.begin(deviceName: sensorName)
            var ids: [Int] = []

            for event in link.events where !event.isTx {
                ids += emittedIds(session.receive(hex(event.hex), now: bindClock.date, calendar: bindClock.calendar))
            }

            XCTAssertEqual(ids, expected, link.name)
        }
    }
}
