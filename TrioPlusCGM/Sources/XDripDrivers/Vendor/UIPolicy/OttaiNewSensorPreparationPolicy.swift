import Foundation

/// A fresh Global sensor needs its explicit preparation path when read-only Fetch
/// cannot return keyA yet. Fetch itself must never start that preparation.
enum OttaiNewSensorPreparationPolicy {
    static func shouldOffer(apiBase: String, signedIn: Bool, hasKeys: Bool,
                            bootstrapPending: Bool, step: OttaiSetupStep) -> Bool {
        apiBase == OttaiConstants.apiBaseGlobal && signedIn && !hasKeys
            && !bootstrapPending && step == .prepareNew
    }
}
