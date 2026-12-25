import Combine
import DanaKit
import Foundation
import LoopKit
import MedtrumKit
import MinimedKit
import Observation
import OmnipodKit
import SwiftUI

/// Model that holds the data collected during onboarding.
internal enum TherapyScheduleValueRetention {
    /// Closest index in an ascending array. Exact midpoint ties pick the higher mg/dL value,
    /// which is conservative (less insulin) for both ISF and BG target schedules.
    static func closestConservativeIndex(for value: Decimal, in options: [Decimal]) -> Int {
        guard !options.isEmpty else { return 0 }
        var bestIndex = 0
        var bestDistance = abs(options[0] - value)
        for index in 1..<options.count {
            let candidate = options[index]
            let distance = abs(candidate - value)
            if distance < bestDistance || (distance == bestDistance && candidate > options[bestIndex]) {
                bestDistance = distance
                bestIndex = index
            }
        }
        return bestIndex
    }

    static func closestTimeIndex(for value: TimeInterval, in options: [TimeInterval]) -> Int {
        options.enumerated().min(by: {
            abs($0.element - value) < abs($1.element - value)
        })?.offset ?? 0
    }

    static func displayed(_ rows: [TherapySettingItem], rates: [Decimal], times: [TimeInterval]) -> [TherapySettingItem] {
        rows.map { source in
            var row = source
            row.value = rates[closestConservativeIndex(for: source.value, in: rates)]
            row.time = times[closestTimeIndex(for: source.time, in: times)]
            return row
        }.sorted { $0.time < $1.time }
    }

    /// Retains the exact source mg/dL value for unchanged rows identified by UUID,
    /// even when another row is edited or the midnight row is deleted.
    static func mergedValues(
        input: [TherapySettingItem], displayed: [TherapySettingItem], original: [TherapySettingItem]
    ) -> [TherapySettingItem] {
        input.map { item in
            guard let prior = displayed.first(where: { $0.id == item.id }), prior.value == item.value,
                  let source = original.first(where: { $0.id == item.id }) else { return item }
            var retained = item
            retained.value = source.value
            return retained
        }
    }

    /// A mmol/L picker may render two adjacent integer mg/dL values identically.
    /// Preserve the original integer when it is within bounds and renders the same.
    static func glucoseRowsForStorage(
        _ rows: [TherapySettingItem],
        setting: PickerSetting,
        units: GlucoseUnits,
        times: [TimeInterval],
        provider: PickerSettingsProvider = .shared
    ) -> [TherapySettingItem] {
        let options = provider.generatePickerValues(from: setting, units: units)
        return displayed(rows, rates: options, times: times).map { row in
            guard let source = rows.first(where: { $0.id == row.id }),
                  (setting.min ... setting.max).contains(source.value),
                  source.value == Decimal(NSDecimalNumber(decimal: source.value).intValue),
                  source.value.asUnit(units) == row.value.asUnit(units)
                  || (units == .mmolL && abs(source.value - row.value) == 1 && row.value > source.value)
            else { return row }
            var exact = row
            exact.value = source.value
            return exact
        }
    }
}

extension Onboarding {
    @Observable final class StateModel: BaseStateModel<Provider> {
        @ObservationIgnored @Injected() var fileStorage: FileStorage!
        @ObservationIgnored @Injected() var deviceManager: DeviceDataManager!
        @ObservationIgnored @Injected() var broadcaster: Broadcaster!
        @ObservationIgnored @Injected() var keychain: Keychain!
        @ObservationIgnored @Injected() var nightscoutManager: NightscoutManager!
        @ObservationIgnored @Injected() var notificationsManager: UserNotificationsManager!
        @ObservationIgnored @Injected() var bluetoothManager: BluetoothStateManager!
        @ObservationIgnored @Injected() var apsManager: APSManager!
        @ObservationIgnored @Injected() var therapyProfileManager: TherapyProfileManager!

        private let settingsProvider = PickerSettingsProvider.shared

        // MARK: - Determine Initial Build State

        /// Determines whether the app is in a fresh install state for Trio (new vs. returning/updating user).
        ///
        /// This check is based on the assumption that a truly clean install will only contain
        /// the `logs/` directory and the `preferences.json` file in the app's Documents directory.
        ///
        /// If this condition is met, the onboarding flow skips the `.returningUser` step and treats
        /// the user as new. If more files or directories are found, it is assumed the user is returning.
        ///
        /// Note: This check is not directly connected to a completed migration. However, if a migration
        /// has been triggered (whether successful or not), additional files such as treatment JSONs
        /// will exist, which naturally causes this check to return `false`.
        var isFreshTrioInstall: Bool {
            let fileManager = FileManager.default
            guard let documentsURL = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first else {
                return false
            }

            let expectedLogsFolder = "logs"
            let expectedPreferencesFile = OpenAPS.Settings.preferences

            do {
                let contents = try fileManager.contentsOfDirectory(atPath: documentsURL.path)

                // Expect exactly 2 entries: "logs" and the preferences file
                guard contents.count == 2 else {
                    debug(.settings, "Existing install")
                    return false
                }

                // Ensure they match exactly
                let expectedSet = Set([expectedLogsFolder, expectedPreferencesFile])
                let actualSet = Set(contents)

                let isFreshInstall = expectedSet == actualSet
                debug(.settings, isFreshInstall ? "Fresh install" : "Existing install")

                return isFreshInstall

            } catch {
                warning(.settings, "Reading documents directory to detect a fresh install failed", error: error)
                return false
            }
        }

        // MARK: - Nightscout Setup

        var nightscoutSetupOption: NightscoutSetupOption = .noSelection
        var nightscoutImportOption: NightscoutImportOption = .noSelection
        var nightscoutUrl = ""
        var nightscoutSecret = ""
        var nightscoutResponseMessage = ""
        var isValidNightscoutURL: Bool = false
        var isConnectingToNS: Bool = false
        var isConnectedToNS: Bool = false
        var nightscoutImportError: NightscoutImportError?
        var nightscoutImportStatus: ImportStatus = .none
        /// The profiles of the imported Nightscout profile document, stored when onboarding completes.
        @ObservationIgnored var importedTherapyProfiles: NightscoutProfileImport?
        var skippedImportedProfiles: [NightscoutProfileImport.Skipped] = []
        /// Moves on from the import step once the skipped profiles are acknowledged.
        @ObservationIgnored var continueAfterImport: (() -> Void)?
        var isUploadEnabled: Bool = true
        var uploadGlucose: Bool = true
        var uploadCGMSensorStates: Bool = true

        // MARK: - Units and Pump Omboarding Option

        var units: GlucoseUnits = .mgdL {
            didSet {
                guard units != oldValue else { return }
                // Both pickers store mg/dL. The mmol/L display omits duplicate labels.
                projectISF()
                projectTargets()
            }
        }

        var pumpOptionForOnboardingUnits = DeviceCatalog.defaultOnboardingPump {
            didSet { projectBasal() }
        }

        // MARK: - Time Values (shared)

        let sharedTimeValues = stride(from: 0.0, to: 1.days.timeInterval, by: 30.minutes.timeInterval).map { $0 }.sorted()

        // MARK: - Carb Ratio

        var carbRatioItems: [CarbRatioEditor.Item] = []
        var initialCarbRatioItems: [CarbRatioEditor.Item] = []
        var carbRatioTimeValues: [TimeInterval] { sharedTimeValues }
        var carbRatioRateValues: [Decimal] { TherapyProfileLimits.carbRatio.values }

        // MARK: - Basal Profile

        var basalRatePickerSetting: PickerSetting {
            let capability = pumpOptionForOnboardingUnits.basalCapability
            return PickerSetting(
                value: 0.1,
                step: capability.step,
                min: capability.minimum,
                max: capability.maximum,
                type: .insulinUnitPerHour
            )
        }

        private(set) var basalProfileItems: [BasalProfileEditor.Item] = []
        private var basalValues: [TherapySettingItem] = []
        var basalProfileTimeValues: [TimeInterval] { sharedTimeValues }
        var basalProfileRateValues: [Decimal] { settingsProvider.generatePickerValues(from: basalRatePickerSetting, units: units)
        }

        // MARK: - Insulin Sensitivity Factor (ISF)

        var sensitivityPickerSetting = TherapyProfileLimits.sensitivity.glucosePickerSetting(value: 200)
        private(set) var isfItems: [ISFEditor.Item] = []
        private var isfValues: [TherapySettingItem] = []
        var isfTimeValues: [TimeInterval] { sharedTimeValues }
        var isfRateValues: [Decimal] { settingsProvider.generatePickerValues(from: sensitivityPickerSetting, units: units) }

        // MARK: - Glucose Targets

        let letTargetPickerSetting = TherapyProfileLimits.target.glucosePickerSetting(value: 110)
        private(set) var targetItems: [TargetsEditor.Item] = []
        private var targetValues: [TherapySettingItem] = []
        var targetTimeValues: [TimeInterval] { sharedTimeValues }
        var targetRateValues: [Decimal] { settingsProvider.generatePickerValues(from: letTargetPickerSetting, units: units) }

        // MARK: - Delivery Limit Defaults

        var maxBolus: Decimal = 10
        var maxBasal: Decimal = 2
        var maxIOB: Decimal = 0
        var maxCOB: Decimal = 120
        var minimumSafetyThreshold: Decimal = 60

        // MARK: - Algorithm Settings Defaults

        // Autosens Settings
        var autosensMin: Decimal = 0.7
        var autosensMax: Decimal = 1.2
        var rewindResetsAutosens: Bool = true

        var filteredAutosensSettingsSubsteps: [AutosensSettingsSubstep] {
            if pumpOptionForOnboardingUnits.reportsRewindEvents {
                return AutosensSettingsSubstep.allCases
            } else {
                return [AutosensSettingsSubstep.autosensMin, AutosensSettingsSubstep.autosensMax]
            }
        }

        // SMB Settings
        var enableSMBAlways: Bool = false
        var enableSMBWithCOB: Bool = false
        var enableSMBWithTempTarget: Bool = false
        var enableSMBAfterCarbs: Bool = false
        var enableSMBWithHighGlucoseTarget: Bool = false
        var highGlucoseTarget: Decimal = 110
        var allowSMBWithHighTempTarget: Bool = false
        var enableUAM: Bool = false
        var maxSMBMinutes: Decimal = 30
        var maxUAMMinutes: Decimal = 30
        var maxDeltaGlucoseThreshold: Decimal = 0.2

        // Target Behavior
        var highTempTargetRaisesSensitivity: Bool = false
        var lowTempTargetLowersSensitivity: Bool = false
        var sensitivityRaisesTarget: Bool = false
        var resistanceLowersTarget: Bool = false
        var halfBasalTarget: Decimal = 160

        // MARK: - Permission Requests

        var hasNotificationsGranted = false
        var shouldDisplayCustomNotificationAlert: Bool = false

        var shouldDisplayBluetoothRequestAlert: Bool = false
        var hasBluetoothGranted = false

        // MARK: - Subscribe

        override func subscribe() {
            // Establish the correct step before reading the saved schedule.
            if let manager = apsManager?.pumpManager {
                pumpOptionForOnboardingUnits = DeviceCatalog.onboardingPump(forPersistedIdentifier: manager.pluginIdentifier)
            }

            // Keychain items are not removed, even after uninstalling the app. Attempt to read them initially.
            nightscoutUrl = keychain.getValue(String.self, forKey: NightscoutConfig.Config.urlKey) ?? ""
            nightscoutSecret = keychain.getValue(String.self, forKey: NightscoutConfig.Config.secretKey) ?? ""
            isConnectedToNS = false
            isConnectingToNS = false
            isValidNightscoutURL = false

            if !isFreshTrioInstall {
                // Attempt to fetch existing units, therapy settings and delivery limits from file
                units = settingsManager.settings.units
                fetchExistingTherapySettingsFromFile()
                fetchExistingDeliveryLimtisFromFile()
            }
        }

        // MARK: - Helpers

        /// Finds the index of the closest `Decimal` value in the given array.
        /// - Parameters:
        ///   - value: The value to match.
        ///   - array: The array to search in.
        /// - Returns: Closest index in array.
        func closestIndex(for value: Decimal, in array: [Decimal]) -> Int {
            array.enumerated().min(by: {
                abs($0.element - value) < abs($1.element - value)
            })?.offset ?? 0
        }

        /// Finds the index of the closest `TimeInterval` value in the given array.
        /// - Parameters:
        ///   - value: The time value to match.
        ///   - array: The array to search in.
        /// - Returns: Closest index in array.
        func closestIndex(for value: TimeInterval, in array: [TimeInterval]) -> Int {
            array.enumerated().min(by: {
                abs($0.element - value) < abs($1.element - value)
            })?.offset ?? 0
        }

        /// A date formatter for time strings used in saved settings.
        private var timeFormatter: DateFormatter {
            let formatter = DateFormatter()
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.dateFormat = "HH:mm:ss"
            return formatter
        }

        // MARK: - Fetch existing therapy settings from file

        func fetchExistingTherapySettingsFromFile() {
            loadTherapySchedules(
                basal: provider.basalProfileOnFile,
                sensitivities: provider.isfOnFile.sensitivities,
                targets: provider.glucoseTargetsOnFile.targets
            )

            carbRatioItems = provider.carbRatiosOnFile.schedule.map { value in
                let timeIndex = closestIndex(for: TimeInterval(Double(value.offset * 60)), in: carbRatioTimeValues)
                let rateIndex = closestIndex(for: value.ratio, in: carbRatioRateValues)
                return CarbRatioEditor.Item(rateIndex: rateIndex, timeIndex: timeIndex)
            }

            initialCarbRatioItems = carbRatioItems.map { CarbRatioEditor.Item(rateIndex: $0.rateIndex, timeIndex: $0.timeIndex) }
        }

        // Retain the entered values, including those between steps on the initial pump.
        // A picker index is only valid for the scale on which it was created.
        func loadTherapySchedules(
            basal: [BasalProfileEntry], sensitivities: [InsulinSensitivityEntry], targets: [BGTargetEntry]
        ) {
            basalValues = basal.map { TherapySettingItem(time: Double($0.minutes * 60), value: $0.rate) }
            isfValues = sensitivities.map { TherapySettingItem(time: Double($0.offset * 60), value: $0.sensitivity) }
            targetValues = targets.map { TherapySettingItem(time: Double($0.offset * 60), value: $0.low) }
            projectBasal()
            projectISF()
            projectTargets()
        }

        /// Total insulin a basal schedule delivers over 24 hours.
        /// - Parameter segments: `(start minute of day, rate in U/hr)`, in any order.
        static func totalDailyBasal(segments: [(startMinutes: Int, rate: Decimal)]) -> Decimal {
            let sorted = segments.sorted { $0.startMinutes < $1.startMinutes }
            guard !sorted.isEmpty else { return 0 }

            return sorted.enumerated().reduce(Decimal(0)) { total, element in
                let (index, segment) = element
                let end = index + 1 < sorted.count ? sorted[index + 1].startMinutes : 24 * 60
                let minutes = end - segment.startMinutes
                guard minutes > 0 else { return total }
                return total + segment.rate * Decimal(minutes) / 60
            }
        }

        /// Starting Max IOB for a new user: a third of their total daily basal, snapped to the picker's step.
        static func suggestedMaxIOB(totalDailyBasal: Decimal, setting: PickerSetting) -> Decimal {
            let suggestion = totalDailyBasal / 3
            guard setting.step > 0 else { return suggestion.clamp(to: setting) }
            let steps = rounded(suggestion / setting.step, scale: 0, roundingMode: .plain)
            return (steps * setting.step).clamp(to: setting)
        }

        /// Seeds Max IOB from the entered basal schedule when the user first reaches delivery limits.
        /// Runs there, not in `subscribe()`: a fresh install has no basal profile yet at that point.
        func seedMaxIOBIfUnset() {
            guard maxIOB <= 0 else { return }
            maxIOB = Self.suggestedMaxIOB(
                totalDailyBasal: totalDailyBasal(),
                setting: settingsProvider.settings.maxIOB
            )
        }

        /// Total insulin the entered basal profile delivers over 24 hours.
        func totalDailyBasal() -> Decimal {
            let segments = basalProfileItems.compactMap { item -> (startMinutes: Int, rate: Decimal)? in
                guard item.timeIndex >= 0, item.timeIndex < basalProfileTimeValues.count,
                      item.rateIndex >= 0, item.rateIndex < basalProfileRateValues.count
                else { return nil }
                return (Int(basalProfileTimeValues[item.timeIndex] / 60), basalProfileRateValues[item.rateIndex])
            }
            return Self.totalDailyBasal(segments: segments)
        }

        /// Loads delivery limit settings (Units, Max IOB, Max COB, Max Bolus, Max Basal) from the provider.
        ///
        /// Retrieves pump-related safety and delivery limits from both the provider's
        /// file-backed pump settings and app-specific preferences. These values are used
        /// to pre-fill the delivery limits editor in the onboarding or settings UI.
        ///
        /// - Populates:
        ///   - `maxBolus` and `maxBasal` from file-based pump settings.
        ///   - `maxIOB`, `maxCOB`, and `minimumSafetyThreshold` from app preferences.
        ///   - `units` from app settings.
        func fetchExistingDeliveryLimtisFromFile() {
            let pumpSettingsFromFile = provider.pumpSettingsFromFile
            let providedSettings = settingsProvider.settings

            if let pumpSettingsFromFile = pumpSettingsFromFile {
                maxBolus = pumpSettingsFromFile.maxBolus.clamp(to: providedSettings.maxBolus)
                maxBasal = pumpSettingsFromFile.maxBasal.clamp(to: providedSettings.maxBasal)
            }

            let preferences = settingsManager.preferences
            maxIOB = preferences.maxIOB.clamp(to: providedSettings.maxIOB)
            maxCOB = preferences.maxCOB.clamp(to: providedSettings.maxCOB)
            minimumSafetyThreshold = preferences.threshold_setting
        }

        // MARK: - Get Therapy Items

        // A row carries the same identity through sorting, editing and deletion.
        // In particular, deleting midnight moves another row to midnight.
        private func displayed(_ rows: [TherapySettingItem], rates: [Decimal]) -> [TherapySettingItem] {
            TherapyScheduleValueRetention.displayed(rows, rates: rates, times: sharedTimeValues)
        }

        func getISFTherapyItems() -> [TherapySettingItem] {
            displayed(isfValues, rates: isfRateValues)
        }

        func getBasalTherapyItems() -> [TherapySettingItem] {
            displayed(basalValues, rates: basalProfileRateValues)
        }

        /// Converts carb ratio editor items to a list of `TherapySettingItem`.
        /// - Returns: Sorted list of therapy setting items based on carb ratios.
        func getCarbRatioTherapyItems() -> [TherapySettingItem] {
            getTherapyItems(from: carbRatioItems, rateValues: carbRatioRateValues, timeValues: carbRatioTimeValues)
        }

        func getTargetTherapyItems() -> [TherapySettingItem] {
            displayed(targetValues, rates: targetRateValues)
        }

        /// Generic helper to convert any type of editor item into therapy setting items.
        /// - Parameters:
        ///   - items: An array of items conforming to `TherapyItemConvertible`.
        ///   - rateValues: The rate values to be used.
        ///   - timeValues: The time values to be used.
        /// - Returns: A sorted array of `TherapySettingItem`.
        private func getTherapyItems<T: TherapyItemConvertible>(
            from items: [T],
            rateValues: [Decimal],
            timeValues: [TimeInterval]
        ) -> [TherapySettingItem] {
            items.map {
                TherapySettingItem(
                    time: timeValues[$0.timeIndex],
                    value: rateValues[$0.rateIndex]
                )
            }.sorted { $0.time < $1.time }
        }

        // MARK: - Unified Update Methods

        // Editors publish their displayed rows even on appearance. Retain the exact source
        // value for unchanged rows when another row was edited on a coarser scale.
        private func mergedValues(
            input: [TherapySettingItem], displayed: [TherapySettingItem], original: [TherapySettingItem]
        ) -> [TherapySettingItem] {
            TherapyScheduleValueRetention.mergedValues(input: input, displayed: displayed, original: original)
        }

        /// Updates the ISF editor items based on the provided therapy setting items.
        /// - Parameter therapyItems: The list of therapy items to update from.
        func updateISF(from therapyItems: [TherapySettingItem]) {
            isfValues = mergedValues(input: therapyItems, displayed: getISFTherapyItems(), original: isfValues)
            projectISF()
        }

        private func projectISF() {
            let rates = isfRateValues
            isfItems = isfValues.map {
                ISFEditor.Item(
                    rateIndex: closestIndex(for: $0.value, in: rates),
                    timeIndex: closestIndex(for: $0.time, in: isfTimeValues)
                )
            }.sorted { $0.timeIndex < $1.timeIndex }
        }

        /// Updates the basal rate editor items based on the provided therapy setting items.
        /// - Parameter therapyItems: The list of therapy items to update from.
        func updateBasal(from therapyItems: [TherapySettingItem]) {
            basalValues = mergedValues(input: therapyItems, displayed: getBasalTherapyItems(), original: basalValues)
            projectBasal()
        }

        private func projectBasal() {
            let rates = basalProfileRateValues
            basalProfileItems = basalValues.map {
                BasalProfileEditor.Item(
                    rateIndex: closestIndex(for: $0.value, in: rates),
                    timeIndex: closestIndex(for: $0.time, in: basalProfileTimeValues)
                )
            }.sorted { $0.timeIndex < $1.timeIndex }
        }

        /// Updates the carb ratio editor items based on the provided therapy setting items.
        /// - Parameter therapyItems: The list of therapy items to update from.
        func updateCarbRatio(from therapyItems: [TherapySettingItem]) {
            carbRatioItems = therapyItems.map {
                CarbRatioEditor.Item(
                    rateIndex: closestIndex(for: $0.value, in: carbRatioRateValues),
                    timeIndex: closestIndex(for: $0.time, in: carbRatioTimeValues)
                )
            }.sorted { $0.timeIndex < $1.timeIndex }
        }

        /// Updates the glucose target editor items based on the provided therapy setting items.
        /// - Parameter therapyItems: The list of therapy items to update from.
        func updateTargets(from therapyItems: [TherapySettingItem]) {
            targetValues = mergedValues(input: therapyItems, displayed: getTargetTherapyItems(), original: targetValues)
            projectTargets()
        }

        private func projectTargets() {
            let rates = targetRateValues
            targetItems = targetValues.map {
                let rateIndex = closestIndex(for: $0.value, in: rates)
                let timeIndex = closestIndex(for: $0.time, in: targetTimeValues)

                return TargetsEditor.Item(
                    lowIndex: rateIndex,
                    highIndex: rateIndex,
                    timeIndex: timeIndex
                )
            }.sorted { $0.timeIndex < $1.timeIndex }
        }

        // MARK: - Add Initials

        /// Adds a default ISF editor item at 00:00 with a standard sensitivity value.
        func addInitialISF() {
            updateISF(from: [TherapySettingItem(time: 0, value: 200)])
        }

        /// Adds a default basal rate editor item at 00:00 with a typical rate value.
        func addInitialBasalRate() {
            updateBasal(from: [TherapySettingItem(time: 0, value: 0.1)])
        }

        /// Adds a default carb ratio editor item at 00:00 with a standard ratio.
        func addInitialCarbRatio() {
            addInitialItem(
                defaultValue: 30,
                rateValues: carbRatioRateValues,
                assign: { carbRatioItems = $0 },
                makeItem: CarbRatioEditor.Item.init
            )
        }

        /// Adds a default glucose target item at 00:00 with a typical target value.
        func addInitialTarget() {
            updateTargets(from: [TherapySettingItem(time: 0, value: 110)])
        }

        /// Adds an initial therapy setting item for a given editor item type.
        /// - Parameters:
        ///   - defaultValue: The expected default value to use.
        ///   - rateValues: The array of rate values for the item.
        ///   - assign: A closure that assigns the newly created array to the correct property.
        private func addInitialItem<ItemType>(
            defaultValue: Decimal,
            rateValues: [Decimal],
            assign: ([ItemType]) -> Void,
            makeItem: (Int, Int) -> ItemType
        ) {
            let timeIndex = 0
            let rateIndex = closestIndex(for: defaultValue, in: rateValues)
            assign([makeItem(rateIndex, timeIndex)])
        }

        // MARK: - Validate

        /// Removes duplicate entries from `carbRatioItems`, ensures sorting by time index,
        /// and forces the first entry to start at 00:00 (timeIndex 0).
        func validateCarbRatios() {
            carbRatioItems = validated(items: carbRatioItems, timeIndexKeyPath: \.timeIndex)
        }

        /// Removes duplicate entries from `basalProfileItems`, ensures sorting by time index,
        /// and forces the first entry to start at 00:00 (timeIndex 0).
        func validateBasal() {
            basalValues = validated(items: basalValues, timeIndexKeyPath: \.time)
            projectBasal()
        }

        /// Removes duplicate entries from `isfItems`, ensures sorting by time index,
        /// and forces the first entry to start at 00:00 (timeIndex 0).
        func validateISF() {
            isfValues = validated(items: isfValues, timeIndexKeyPath: \.time)
            projectISF()
        }

        /// Removes duplicate entries from `targetItems`, ensures sorting by time index,
        /// and forces the first entry to start at 00:00 (timeIndex 0).
        func validateTarget() {
            targetValues = validated(items: targetValues, timeIndexKeyPath: \.time)
            projectTargets()
        }

        /// Removes duplicates, sorts by time, and ensures the first entry starts at 00:00.
        /// - Parameters:
        ///   - items: The list of items to validate.
        ///   - timeIndexKeyPath: A writable key path to the timeIndex property.
        /// - Returns: A validated and sorted list of items with the first entry at 00:00.
        private func validated<T: Hashable, Time: Comparable & ExpressibleByIntegerLiteral>(
            items: [T], timeIndexKeyPath: WritableKeyPath<T, Time>
        ) -> [T] {
            var result = Array(Set(items)).sorted { $0[keyPath: timeIndexKeyPath] < $1[keyPath: timeIndexKeyPath] }
            if !result.isEmpty, result[0][keyPath: timeIndexKeyPath] != 0 {
                result[0][keyPath: timeIndexKeyPath] = 0
            }
            return result
        }

        // MARK: - Save

        /// Saves the carb ratio items to file storage.
        func saveCarbRatios() {
            let schedule = carbRatioItems.map { item in
                let time = timeFormatter.string(from: Date(timeIntervalSince1970: carbRatioTimeValues[item.timeIndex]))
                let offset = Int(carbRatioTimeValues[item.timeIndex] / 60)
                let value = carbRatioRateValues[item.rateIndex]
                return CarbRatioEntry(start: time, offset: offset, ratio: value)
            }
            fileStorage.save(CarbRatios(units: .grams, schedule: schedule), as: OpenAPS.Settings.carbRatios)
            initialCarbRatioItems = carbRatioItems
        }

        /// Saves the basal profile items to file storage.
        func saveBasalProfile() {
            let profile = basalProfileItems.map { item in
                let time = timeFormatter.string(from: Date(timeIntervalSince1970: basalProfileTimeValues[item.timeIndex]))
                let offset = Int(basalProfileTimeValues[item.timeIndex] / 60)
                let rate = basalProfileRateValues[item.rateIndex]
                return BasalProfileEntry(start: time, minutes: offset, rate: rate)
            }
            fileStorage.save(profile, as: OpenAPS.Settings.basalProfile)
        }

        // A mmol/L picker may use the same label for two adjacent mg/dL values.
        // Keep the original integer if it is in range and renders identically.
        func glucoseRowsForStorage(_ rows: [TherapySettingItem], setting: PickerSetting) -> [TherapySettingItem] {
            TherapyScheduleValueRetention.glucoseRowsForStorage(
                rows, setting: setting, units: units, times: sharedTimeValues, provider: settingsProvider
            )
        }

        func saveISFValues() {
            let sensitivities = glucoseRowsForStorage(isfValues, setting: sensitivityPickerSetting).map { item in
                let time = timeFormatter.string(from: Date(timeIntervalSince1970: item.time))
                return InsulinSensitivityEntry(sensitivity: item.value, offset: Int(item.time / 60), start: time)
            }
            let profile = InsulinSensitivities(units: .mgdL, userPreferredUnits: .mgdL, sensitivities: sensitivities)
            fileStorage.save(profile, as: OpenAPS.Settings.insulinSensitivities)
        }

        func saveTargets() {
            let targets = glucoseRowsForStorage(targetValues, setting: letTargetPickerSetting).map { item in
                let time = timeFormatter.string(from: Date(timeIntervalSince1970: item.time))
                return BGTargetEntry(low: item.value, high: item.value, start: time, offset: Int(item.time / 60))
            }
            let profile = BGTargets(units: .mgdL, userPreferredUnits: .mgdL, targets: targets)
            fileStorage.save(profile, as: OpenAPS.Settings.bgTargets)
        }

        /// Persists all onboarding data by applying settings and saving therapy values.
        func saveOnboardingData() {
            applyToSettings()
            applyToPreferences()
            applyToPumpSettings()
            saveTargets()
            saveBasalProfile()
            saveCarbRatios()
            saveISFValues()
            saveImportedTherapyProfiles()
        }

        /// Stores the profiles imported from Nightscout. The active one holds the therapy settings saved above.
        func saveImportedTherapyProfiles() {
            guard nightscoutImportOption == .useImport, let imported = importedTherapyProfiles else { return }
            Task {
                do {
                    try await therapyProfileManager.replaceProfiles(
                        imported.profiles,
                        activeProfileName: imported.activeProfileName,
                        scheduledSwitches: imported.scheduledSwitches
                    )
                } catch {
                    warning(.settings, "Storing the therapy profiles imported from Nightscout failed", error: error)
                }
            }
        }

        /// Applies the selected glucose units to the app's settings.
        func applyToSettings() {
            var settingsCopy = settingsManager.settings
            settingsCopy.units = units

            if nightscoutSetupOption == .setupNightscout {
                settingsCopy.isUploadEnabled = isUploadEnabled
                settingsCopy.uploadGlucose = uploadGlucose
                settingsCopy.uploadCGMSensorStates = uploadCGMSensorStates
            }

            // ensure existing values cannot exceed new guardrails
            if !isFreshTrioInstall {
                let providedSettings = settingsProvider.settings

                settingsCopy.carbsRequiredThreshold = settingsCopy.carbsRequiredThreshold
                    .clamp(to: providedSettings.carbsRequiredThreshold)
                settingsCopy.individualAdjustmentFactor = settingsCopy.individualAdjustmentFactor
                    .clamp(to: providedSettings.individualAdjustmentFactor)
                settingsCopy.minuteInterval = settingsCopy.minuteInterval.clamp(to: providedSettings.minuteInterval)
                settingsCopy.delay = settingsCopy.delay.clamp(to: providedSettings.delay)
                settingsCopy.high = settingsCopy.high.clamp(to: providedSettings.high)
                settingsCopy.low = settingsCopy.low.clamp(to: providedSettings.low)
                settingsCopy.maxCarbs = settingsCopy.maxCarbs.clamp(to: providedSettings.maxCarbs)
                settingsCopy.maxFat = settingsCopy.maxFat.clamp(to: providedSettings.maxFat)
                settingsCopy.maxProtein = settingsCopy.maxProtein.clamp(to: providedSettings.maxProtein)
                settingsCopy.overrideFactor = settingsCopy.overrideFactor.clamp(to: providedSettings.overrideFactor)
                settingsCopy.fattyMealFactor = settingsCopy.fattyMealFactor.clamp(to: providedSettings.fattyMealFactor)
                settingsCopy.sweetMealFactor = settingsCopy.sweetMealFactor.clamp(to: providedSettings.sweetMealFactor)
            }

            settingsManager.settings = settingsCopy
        }

        /// Applies the selected delivery preferences to the app's settings.
        func applyToPreferences() {
            var preferences = Preferences()

            // delivery limits (those that are preference-bound, not pump-settings-bound
            preferences.maxIOB = maxIOB
            preferences.maxCOB = maxCOB
            preferences.threshold_setting = minimumSafetyThreshold

            // autosens
            preferences.autosensMin = autosensMin
            preferences.autosensMax = autosensMax
            preferences.rewindResetsAutosens = rewindResetsAutosens

            // smb settings
            preferences.enableSMBAlways = enableSMBAlways
            preferences.enableSMBWithCOB = enableSMBWithCOB
            preferences.enableSMBWithTemptarget = enableSMBWithTempTarget
            preferences.enableSMBAfterCarbs = enableSMBAfterCarbs
            preferences.enableSMB_high_bg = enableSMBWithHighGlucoseTarget
            preferences.enableSMB_high_bg_target = highGlucoseTarget
            preferences.allowSMBWithHighTemptarget = allowSMBWithHighTempTarget
            preferences.enableUAM = enableUAM
            preferences.maxSMBBasalMinutes = maxSMBMinutes
            preferences.maxUAMSMBBasalMinutes = maxUAMMinutes
            preferences.maxDeltaBGthreshold = maxDeltaGlucoseThreshold

            // target behavior
            preferences.highTemptargetRaisesSensitivity = highTempTargetRaisesSensitivity
            preferences.lowTemptargetLowersSensitivity = lowTempTargetLowersSensitivity
            preferences.sensitivityRaisesTarget = sensitivityRaisesTarget
            preferences.resistanceLowersTarget = resistanceLowersTarget
            preferences.halfBasalExerciseTarget = halfBasalTarget

            // default suspendZeroesIOB to true
            if !preferences.suspendZerosIOB {
                preferences.suspendZerosIOB = true
            }

            // ensure correct bolusIncrement is set, if user is onboarding with paired pump
            if let pumpManager = apsManager?.pumpManager {
                let bolusIncrement = Decimal(
                    pumpManager.supportedBolusVolumes.first ??
                        Double(
                            settingsManager.preferences
                                .bolusIncrement
                        )
                )
                preferences.bolusIncrement = bolusIncrement > 0 ? bolusIncrement : 0.1
            }

            settingsManager.preferences = preferences
        }

        /// Saves pump delivery limits to persistent storage and broadcasts changes.
        func applyToPumpSettings() {
            let defaultDIA = settingsProvider.settings.dia.value
            let pumpSettings = PumpSettings(insulinActionCurve: defaultDIA, maxBolus: maxBolus, maxBasal: maxBasal)
            fileStorage.save(pumpSettings, as: OpenAPS.Settings.settings)
        }
    }
}

// MARK: - Protocol (optional) to unify type mapping

protocol TherapyItemConvertible {
    var rateIndex: Int { get }
    var timeIndex: Int { get }
}

extension ISFEditor.Item: TherapyItemConvertible {}
extension CarbRatioEditor.Item: TherapyItemConvertible {}
extension BasalProfileEditor.Item: TherapyItemConvertible {}
