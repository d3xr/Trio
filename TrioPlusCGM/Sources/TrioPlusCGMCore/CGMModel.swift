// SPDX-License-Identifier: AGPL-3.0-or-later
// Trio++ CGM: sensor models and what Trio++ actually supports for each of them.
import Foundation

/// Sensor families imported from the owner's xDrip+ build (d3xr/xdrip-plus custom-build be10b6a).
public enum TrioPlusSensorModel: String, Codable, CaseIterable, Sendable {
    case ottaiCN
    case ottaiGlobal
    case sibionicsGS1CN
    case aidex

    public var family: CGMFamily {
        switch self {
        case .ottaiCN, .ottaiGlobal: return .ottai
        case .sibionicsGS1CN: return .sibionics
        case .aidex: return .aidex
        }
    }

    public var displayName: String {
        switch self {
        case .ottaiCN: return "Ottai CN"
        case .ottaiGlobal: return "Ottai Global (M8)"
        case .sibionicsGS1CN: return "Sibionics GS1 CN (AA55/V115G)"
        case .aidex: return "AiDex X / LinX / LumiFlex"
        }
    }

    public var capabilities: CGMCapabilities { CGMCapabilities.matrix[self]! }
}

public enum CGMFamily: String, Codable, CaseIterable, Sendable {
    case ottai, sibionics, aidex
}

/// Distinguishes what the code can do from what has been confirmed on a real sensor.
public enum CapabilityStatus: Equatable, Codable, Sendable {
    /// Implemented and confirmed on physical hardware (per owner's xDrip+ documentation).
    case hardwareVerified(String)
    /// Implemented in code, exercised only by software tests/simulation.
    case unverified(String)
    /// The sensor or manufacturer does not offer it.
    case notSupported(String)
    /// The code exists in xDrip+, but Trio++ deliberately does not offer it.
    case withheld(String)

    public var isOffered: Bool {
        switch self {
        case .hardwareVerified, .unverified: return true
        case .notSupported, .withheld: return false
        }
    }

    public var isHardwareVerified: Bool {
        if case .hardwareVerified = self { return true }
        return false
    }

    public var note: String {
        switch self {
        case let .hardwareVerified(s), let .unverified(s), let .notSupported(s), let .withheld(s): return s
        }
    }
}

public struct CGMCapabilities: Equatable, Sendable {
    public let reading: CapabilityStatus
    public let history: CapabilityStatus
    public let activation: CapabilityStatus
    public let nfcWake: CapabilityStatus
    public let lifetimeExtension: CapabilityStatus
    public let calibration: CapabilityStatus
    /// Factory warm-up; readings are withheld until it elapses.
    public let warmup: TimeInterval
    /// Rated lifetime used when the sensor/cloud does not report its own.
    public let ratedLifetime: TimeInterval
    /// Usual live sample spacing as delivered by the driver.
    public let sampleInterval: TimeInterval
    public let requiresManufacturerAccount: Bool
    public let requiresNativeCalculationLibrary: Bool

    static let hour: TimeInterval = 3600
    static let day: TimeInterval = 86400

    public static let matrix: [TrioPlusSensorModel: CGMCapabilities] = [
        .ottaiGlobal: CGMCapabilities(
            reading: .hardwareVerified("Reading an active Global M8 over Bluetooth (xDrip+ 4256)"),
            history: .unverified("Backfill after reconnect via 270-record history blocks; software tests only"),
            activation: .unverified("Global M8 activation was user-verified in xDrip+ 4256 with a 30-day request; Trio++ requests only the manufacturer-rated duration, which has not been run on hardware"),
            nfcWake: .notSupported("Global M8 does not need NFC wake for the studied profile"),
            lifetimeExtension: .withheld("Writing a longer maxActive lifetime overrides the factory limit and is unconfirmed; not offered"),
            calibration: .notSupported("Sensor delivers factory-calibrated values"),
            warmup: hour, ratedLifetime: 15 * day, sampleInterval: 60,
            requiresManufacturerAccount: true, requiresNativeCalculationLibrary: false
        ),
        .ottaiCN: CGMCapabilities(
            reading: .unverified("Same Bluetooth driver as Global; CN path not hardware-verified in this line"),
            history: .unverified("Backfill via history blocks; software tests only"),
            activation: .unverified("CN preparation/activation never run on hardware; requires manufacturer account and NFC wake of a sleeping sensor"),
            nfcWake: .withheld("NFC wake needs an NFC-entitled signing profile; not part of Trio++"),
            lifetimeExtension: .withheld("Overrides the factory limit and is unconfirmed; not offered"),
            calibration: .notSupported("Sensor delivers factory-calibrated values"),
            warmup: hour, ratedLifetime: 15 * day, sampleInterval: 60,
            requiresManufacturerAccount: true, requiresNativeCalculationLibrary: false
        ),
        .sibionicsGS1CN: CGMCapabilities(
            reading: .hardwareVerified("Reading an already running GS1 CN and sharing it with Trio (owner's iPhone, xDrip+)"),
            history: .unverified("Contiguous minute history and checkpoint recovery; software and fixture tests"),
            activation: .unverified("No explicit start command: the first history request after an explicit Connect may start an unused sensor; cold start never tested"),
            nfcWake: .notSupported("Not used by GS1"),
            lifetimeExtension: .withheld("Publishing after the 14-day factory period is in testing in xDrip+; Trio++ stops at 14 days"),
            calibration: .notSupported("Values are computed locally by the GS1Native core"),
            warmup: hour, ratedLifetime: 14 * day, sampleInterval: 300,
            requiresManufacturerAccount: false, requiresNativeCalculationLibrary: true
        ),
        .aidex: CGMCapabilities(
            reading: .unverified("Ported community driver; AiDex-family hardware behaviour not verified"),
            history: .unverified("Driver requests history ranges; software tests only"),
            activation: .unverified("Driver can send the new-sensor/start sequence; not hardware-verified"),
            nfcWake: .notSupported("Not used by AiDex"),
            lifetimeExtension: .notSupported("No manufacturer-supported extension"),
            calibration: .notSupported("Not exposed in Trio++"),
            warmup: 2 * hour, ratedLifetime: 15 * day, sampleInterval: 60,
            requiresManufacturerAccount: false, requiresNativeCalculationLibrary: false
        )
    ]
}
