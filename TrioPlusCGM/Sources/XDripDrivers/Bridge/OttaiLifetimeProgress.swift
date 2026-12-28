// SPDX-License-Identifier: AGPL-3.0-or-later
// Trio++: what the Ottai lifetime transaction did, observed without changing it.
import Foundation
import TrioPlusCGMCore

enum OttaiLifetimeProgress: Equatable {
    case sent(mode: OttaiLifetimeTransaction.Mode, targetMs: Int64)
    case acknowledged(mode: OttaiLifetimeTransaction.Mode)
    case verified(mode: OttaiLifetimeTransaction.Mode, durationMs: Int64, wrote: Bool)
    case failed(mode: OttaiLifetimeTransaction.Mode?, message: String)

    var transport: LifetimeTransportProgress {
        switch self {
        case let .sent(_, targetMs): return .sent(target: TimeInterval(targetMs) / 1000)
        case .acknowledged: return .acknowledged
        case let .verified(_, durationMs, _): return .readBack(TimeInterval(durationMs) / 1000)
        case let .failed(_, message):
            // The sensor answered: an ATT write error, or a read-back with another value.
            let definitive = message.hasPrefix("The sensor refused the lifetime write") || message.hasPrefix("Lifetime read-back differs")
            return definitive ? .refused(message) : .failed(message)
        }
    }
}
