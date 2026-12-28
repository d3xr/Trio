import SwiftUI

extension TargetsEditor {
    final class StateModel: BaseStateModel<Provider> {
        @Injected() private var therapyProfileManager: TherapyProfileManager!
        var profileName: String?
        private var editedProfile: TrioTherapyProfile?
        /// The active profile when the editor opened; a save of the live settings is refused once it changed.
        private var liveBase: TrioTherapyProfile?
        @Published var bannerInfo: TherapyProfileBannerInfo?
        @Published var profileSaveError: String?

        @Published var items: [Item] = []
        @Published var initialItems: [Item] = []
        @Published var therapyItems: [TherapySettingItem] = []
        @Published var shouldDisplaySaving: Bool = false
        private var sourceRows: [TherapySettingItem] = []
        private var initialStorageRows: [TherapySettingItem] = []

        let timeValues = stride(from: 0.0, to: 1.days.timeInterval, by: 30.minutes.timeInterval).map { $0 }

        var targetPickerSetting: PickerSetting {
            TherapyProfileLimits.target.glucosePickerSetting(value: 110)
        }

        var rateValues: [Decimal] {
            let settingsProvider = PickerSettingsProvider.shared
            return settingsProvider.generatePickerValues(from: targetPickerSetting, units: units)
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
                setting: targetPickerSetting,
                units: units,
                times: timeValues
            )
        }

        func loadSourceRows(_ targets: [BGTargetEntry], units: GlucoseUnits) {
            self.units = units
            sourceRows = targets.map {
                TherapySettingItem(time: Double($0.offset * 60), value: $0.low)
            }.sorted { $0.time < $1.time }
            syncItemsFromSourceRows()
            initialItems = items.map { Item(lowIndex: $0.lowIndex, highIndex: $0.highIndex, timeIndex: $0.timeIndex) }
            initialStorageRows = resolvedStorageRows()
        }

        private func syncItemsFromSourceRows() {
            let rates = rateValues
            items = sourceRows.map { row in
                let index = TherapyScheduleValueRetention.closestConservativeIndex(for: row.value, in: rates)
                return Item(
                    lowIndex: index,
                    highIndex: index,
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
            let profile = editedProfile?.bgTargets ?? provider.profile
            loadSourceRows(profile.targets, units: currentUnits)
        }

        func add() {
            var time = 0
            var low = 0
            var high = 0
            if let last = items.last {
                time = last.timeIndex + 1
                low = last.lowIndex
                high = low
            }

            let newItem = Item(lowIndex: low, highIndex: high, timeIndex: time)
            items.append(newItem)
            sourceRows.append(TherapySettingItem(time: timeValues[time], value: rateValues[low]))
        }

        func save() {
            guard hasChanges else { return }
            shouldDisplaySaving.toggle()

            let storage = resolvedStorageRows()
            let targets = storage.map { row -> BGTargetEntry in
                let formatter = DateFormatter()
                formatter.timeZone = TimeZone(secondsFromGMT: 0)
                formatter.dateFormat = "HH:mm:ss"
                let date = Date(timeIntervalSince1970: row.time)
                let minutes = Int(date.timeIntervalSince1970 / 60)
                return BGTargetEntry(low: row.value, high: row.value, start: formatter.string(from: date), offset: minutes)
            }
            let profile = BGTargets(units: .mgdL, userPreferredUnits: .mgdL, targets: targets)
            if let profileName, let editedProfile {
                saveToProfile(profileName, base: editedProfile, updated: editedProfile.replacing(bgTargets: profile), savedStorage: storage)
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
                info(.settings, "Glucose target schedule saved with \(targets.count) entries")
                initialItems = items.map { Item(lowIndex: $0.lowIndex, highIndex: $0.highIndex, timeIndex: $0.timeIndex) }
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
                    initialItems = items.map { Item(lowIndex: $0.lowIndex, highIndex: $0.highIndex, timeIndex: $0.timeIndex) }
                    initialStorageRows = savedStorage
                    info(.settings, "Glucose target schedule of profile \(updated.fingerprint(units: .mgdL)) saved")
                } catch {
                    profileSaveError = error.localizedDescription
                }
            }
        }

        func validate() {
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

        func resolveRateIndex(rate: Decimal) -> Int? {
            if let index = rateValues.firstIndex(of: rate) {
                return index
            }
            if let min = rateValues.first, let max = rateValues.last {
                if rate >= (min - 1), rate <= (max + 1) {
                    return TherapyScheduleValueRetention.closestConservativeIndex(for: rate, in: rateValues)
                }
            }

            return nil
        }
    }
}
