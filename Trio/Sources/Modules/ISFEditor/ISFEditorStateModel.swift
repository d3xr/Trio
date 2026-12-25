import CoreData
import Observation
import SwiftUI

extension [Decimal] {
    func findClosestIndex(to target: Element) -> Int? {
        guard !isEmpty else { return nil }

        return enumerated().min(by: {
            abs($0.element - target) < abs($1.element - target)
        })?.offset
    }
}

extension ISFEditor {
    @Observable final class StateModel: BaseStateModel<Provider> {
        @ObservationIgnored @Injected() var determinationStorage: DeterminationStorage!
        @ObservationIgnored @Injected() private var therapyProfileManager: TherapyProfileManager!
        @ObservationIgnored var profileName: String?
        @ObservationIgnored private var editedProfile: TrioTherapyProfile?
        /// The active profile when the editor opened; a save of the live settings is refused once it changed.
        @ObservationIgnored private var liveBase: TrioTherapyProfile?
        var bannerInfo: TherapyProfileBannerInfo?
        var profileSaveError: String?

        var items: [Item] = []
        var initialItems: [Item] = []
        var therapyItems: [TherapySettingItem] = []
        var shouldDisplaySaving: Bool = false
        private var sourceRows: [TherapySettingItem] = []
        private var initialStorageRows: [TherapySettingItem] = []

        let timeValues = stride(from: 0.0, to: 1.days.timeInterval, by: 30.minutes.timeInterval).map { $0 }

        var sensitivityPickerSetting: PickerSetting {
            TherapyProfileLimits.sensitivity.glucosePickerSetting(value: 100)
        }

        var rateValues: [Decimal] {
            let settingsProvider = PickerSettingsProvider.shared
            return settingsProvider.generatePickerValues(from: sensitivityPickerSetting, units: units)
        }

        var canAdd: Bool {
            guard let lastItem = items.last else { return true }
            return lastItem.timeIndex < timeValues.count - 1
        }

        var hasChanges: Bool {
            let current = resolvedStorageRows()
            guard current.count == initialStorageRows.count else { return true }
            return zip(current, initialStorageRows).contains { $0.time != $1.time || $0.value != $1.value }
        }

        private(set) var units: GlucoseUnits = .mgdL

        func resolvedStorageRows() -> [TherapySettingItem] {
            TherapyScheduleValueRetention.glucoseRowsForStorage(
                sourceRows,
                setting: sensitivityPickerSetting,
                units: units,
                times: timeValues
            )
        }

        func loadSourceRows(_ sensitivities: [InsulinSensitivityEntry], units: GlucoseUnits) {
            self.units = units
            sourceRows = sensitivities.map {
                TherapySettingItem(time: Double($0.offset * 60), value: $0.sensitivity)
            }.sorted { $0.time < $1.time }
            syncItemsFromSourceRows()
            initialItems = items.map { Item(rateIndex: $0.rateIndex, timeIndex: $0.timeIndex) }
            initialStorageRows = resolvedStorageRows()
        }

        private func syncItemsFromSourceRows() {
            let rates = rateValues
            items = sourceRows.map { row in
                Item(
                    rateIndex: TherapyScheduleValueRetention.closestConservativeIndex(for: row.value, in: rates),
                    timeIndex: TherapyScheduleValueRetention.closestTimeIndex(for: row.time, in: timeValues)
                )
            }.sorted { $0.timeIndex < $1.timeIndex }
        }

        // Convert items to TherapySettingItem format
        func getTherapyItems() -> [TherapySettingItem] {
            TherapyScheduleValueRetention.displayed(sourceRows, rates: rateValues, times: timeValues)
        }

        // Update items from TherapySettingItem format
        func updateFromTherapyItems(_ therapyItems: [TherapySettingItem]) {
            sourceRows = TherapyScheduleValueRetention.mergedValues(
                input: therapyItems,
                displayed: getTherapyItems(),
                original: sourceRows
            )
            syncItemsFromSourceRows()
        }

        override func subscribe() {
            let currentUnits = settingsManager.settings.units
            editedProfile = profileName.flatMap { therapyProfileManager.profile(named: $0) }
            liveBase = profileName == nil ? therapyProfileManager.activeProfile() : nil
            bannerInfo = TherapyProfileBannerInfo.make(manager: therapyProfileManager, profileName: profileName)
            let profile = editedProfile?.insulinSensitivities ?? provider.profile
            loadSourceRows(profile.sensitivities, units: currentUnits)
        }

        func add() {
            var time = 0
            var rate = 0
            if let last = items.last {
                time = last.timeIndex + 1
                rate = last.rateIndex
            }

            let newItem = Item(rateIndex: rate, timeIndex: time)
            items.append(newItem)
            sourceRows.append(TherapySettingItem(time: timeValues[time], value: rateValues[rate]))
        }

        func save() {
            guard hasChanges else { return }
            shouldDisplaySaving.toggle()

            let storage = resolvedStorageRows()
            let sensitivities = storage.map { row -> InsulinSensitivityEntry in
                let fotmatter = DateFormatter()
                fotmatter.timeZone = TimeZone(secondsFromGMT: 0)
                fotmatter.dateFormat = "HH:mm:ss"
                let date = Date(timeIntervalSince1970: row.time)
                let minutes = Int(date.timeIntervalSince1970 / 60)
                return InsulinSensitivityEntry(sensitivity: row.value, offset: minutes, start: fotmatter.string(from: date))
            }
            let profile = InsulinSensitivities(
                units: .mgdL,
                userPreferredUnits: .mgdL,
                sensitivities: sensitivities
            )
            if let profileName, let editedProfile {
                saveToProfile(profileName, base: editedProfile, updated: editedProfile.replacing(insulinSensitivities: profile), savedStorage: storage)
                return
            }
            guard let liveBase, let provider else { return }
            Task { @MainActor in
                do {
                    self.liveBase = try await therapyProfileManager.saveLiveSettings(
                        expectedActiveName: liveBase.name,
                        expectedFingerprint: liveBase.fingerprint(units: .mgdL)
                    ) { provider.saveProfile(profile) }
                } catch {
                    profileSaveError = error.localizedDescription
                    return
                }
                info(.settings, "Insulin sensitivity schedule saved with \(sensitivities.count) entries")
                initialItems = items.map { Item(rateIndex: $0.rateIndex, timeIndex: $0.timeIndex) }
                initialStorageRows = storage
            }
        }

        private func saveToProfile(
            _ name: String, base: TrioTherapyProfile, updated: TrioTherapyProfile, savedStorage: [TherapySettingItem]
        ) {
            Task { @MainActor in
                do {
                    editedProfile = try await therapyProfileManager.save(
                        updated,
                        originalName: name,
                        baseFingerprint: base.fingerprint(units: .mgdL)
                    )
                    initialItems = items.map { Item(rateIndex: $0.rateIndex, timeIndex: $0.timeIndex) }
                    initialStorageRows = savedStorage
                    info(.settings, "Insulin sensitivity schedule of profile \(updated.fingerprint(units: .mgdL)) saved")
                } catch {
                    profileSaveError = error.localizedDescription
                }
            }
        }

        func validate() {
            DispatchQueue.main.async {
                DispatchQueue.main.async {
                    var seenTimeIndices = Set<Int>()
                    var normalized: [TherapySettingItem] = []
                    for row in self.sourceRows.sorted(by: { $0.time < $1.time }) {
                        let timeIndex = TherapyScheduleValueRetention.closestTimeIndex(for: row.time, in: self.timeValues)
                        if seenTimeIndices.insert(timeIndex).inserted {
                            var copy = row
                            copy.time = self.timeValues[timeIndex]
                            normalized.append(copy)
                        }
                    }
                    if !normalized.isEmpty {
                        normalized[0].time = 0
                    }
                    if self.sourceRows != normalized {
                        self.sourceRows = normalized
                    }
                    self.syncItemsFromSourceRows()
                    if self.items.isEmpty {
                        self.units = self.settingsManager.settings.units
                    }
                }
            }
        }
    }
}

extension ISFEditor.StateModel: SettingsObserver {
    func settingsDidChange(_: TrioSettings) {
        units = settingsManager.settings.units
    }
}
