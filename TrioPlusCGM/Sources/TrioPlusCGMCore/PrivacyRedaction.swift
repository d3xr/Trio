// SPDX-License-Identifier: AGPL-3.0-or-later
// Trio++ CGM: strips sensor and Bluetooth identifiers from text that leaves the
// Trio++ module (Trio's device log, which the user may export or share).
import Foundation

public enum PrivacyRedaction {
    private static let patterns: [NSRegularExpression] = [
        // CoreBluetooth identifiers / UUIDs.
        #"[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}"#,
        // MAC addresses with separators.
        #"(?:[0-9A-Fa-f]{2}[:-]){5}[0-9A-Fa-f]{2}"#,
        // Ottai sensor IDs (12 hex) and longer hex keys/tokens.
        #"\b[0-9A-Fa-f]{12,}\b"#,
        // Serial-like tokens: letters and digits mixed, 8+ characters (GS1 codes, AiDex serials).
        #"\b(?=[A-Za-z0-9]*[0-9])(?=[A-Za-z0-9]*[A-Za-z])[A-Za-z0-9]{8,}\b"#
    ].map { try! NSRegularExpression(pattern: $0) }

    public static func redact(_ text: String) -> String {
        var result = text
        for pattern in patterns {
            result = pattern.stringByReplacingMatches(in: result, range: NSRange(result.startIndex..., in: result), withTemplate: "<id>")
        }
        return result
    }
}
