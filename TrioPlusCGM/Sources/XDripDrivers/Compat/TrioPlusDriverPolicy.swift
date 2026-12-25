// SPDX-License-Identifier: AGPL-3.0-or-later
// Trio++ policy applied on top of the imported xDrip+ drivers. These are compile-time
// constants, not user settings: changing one requires a reviewed code change.
public enum TrioPlusDriverPolicy {
    /// Ottai: request only the manufacturer-rated lifetime at activation and never
    /// rewrite the lifetime of an active sensor. GS1: never publish past the 14-day
    /// factory period. Both xDrip+ features override a factory limit and are unconfirmed.
    public static let allowsLifetimeOverride = false
    /// Ottai/Syai: xDrip+ can upload accepted readings to the manufacturer cloud.
    /// Trio++ keeps glucose on the phone.
    public static let allowsManufacturerCloudUpload = false
    /// AiDex: CLEAR_STORAGE (0xF3) and DELETE_BOND (0xF2) sensor commands are not offered.
    public static let allowsDestructiveSensorCommands = false

    static let lifetimeOverrideRefusal = "Trio++ does not change the sensor lifetime set by the manufacturer."
}
