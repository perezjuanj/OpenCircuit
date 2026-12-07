import SwiftUI
import OpenCircuitKit

/// Asking for the birthday and sex (decision 105j). Without them every age- and sex-based number rests
/// on placeholders (35, male): heart rate zones, calories, Strain, VO₂ max and Body age. Profile only
/// asks when someone goes looking, so three places now ask:
///
/// - **Onboarding**: an "About you" step before the last one (skippable, like every step).
/// - **Today**: a card until both are set, gone for good after "Not now".
/// - **The Body age tile**: with age or sex missing, a tap opens the same sheet as the card.
///
/// Nothing is written until the person picks a value: an untouched birthday wheel or sex choice stores
/// nothing, so a placeholder never turns into a "set" value by accident.
enum ProfilePrompt {
    /// "Not now" on the Today card. Versioned so a later, different ask can show again.
    static let dismissedKey = "profilePrompt.dismissed.v1"

    static func hasBirthday(_ defaults: UserDefaults = .standard) -> Bool {
        ProfileAge.birthDateRaw(defaults) != nil
    }

    /// The Profile screen's own predicate (`ProfileDefaultsStatus.sex`): set once the key is written.
    static func hasSex(_ defaults: UserDefaults = .standard) -> Bool {
        !ProfileDefaultsStatus.isUnset(ProfileDefaultsStatus.sexKey, defaults)
    }

    static func storedSex(_ defaults: UserDefaults = .standard) -> BiologicalSex? {
        guard hasSex(defaults) else { return nil }
        return defaults.string(forKey: ProfileDefaultsStatus.sexKey).flatMap(BiologicalSex.init(rawValue:))
    }

    static func isComplete(_ defaults: UserDefaults = .standard) -> Bool {
        hasBirthday(defaults) && hasSex(defaults)
    }

    /// The Today card: while either is missing, until "Not now".
    static func showsTodayCard(_ defaults: UserDefaults = .standard) -> Bool {
        !isComplete(defaults) && !defaults.bool(forKey: dismissedKey)
    }

    static func dismiss(_ defaults: UserDefaults = .standard) {
        defaults.set(true, forKey: dismissedKey)
    }

    /// Writes only what was picked: nil leaves the stored value (or its absence) alone.
    static func save(birthDate: Date?, sex: BiologicalSex?, _ defaults: UserDefaults = .standard) {
        if let birthDate { ProfileAge.setBirthDate(birthDate, defaults) }
        if let sex { defaults.set(sex.rawValue, forKey: ProfileDefaultsStatus.sexKey) }
    }
}

/// The ask's copy, in one place for the card, the sheet and onboarding.
enum ProfilePromptCopy {
    static func cardTitle(missingBirthday: Bool, missingSex: Bool) -> String {
        switch (missingBirthday, missingSex) {
        case (true, false): return String(localized: "Add your birthday")
        case (false, true): return String(localized: "Add your sex")
        default: return String(localized: "Add your birthday and sex")
        }
    }

    static let why = String(localized: "They set your heart rate zones, calorie estimates and Body age.")

    /// Under the card's reason for someone who typed an age in an earlier version.
    static func legacyAge(_ age: Int) -> String {
        String(localized: "Until then OpenCircuit uses \(String(age)), the age you entered, and it won't go up on its own.")
    }

    static let add = String(localized: "Add")
    static let notNow = String(localized: "Not now")
    static let sheetTitle = String(localized: "About you")
    static let birthday = String(localized: "Birthday")
    static let sex = String(localized: "Sex")
    static let sexFooter = String(localized: "The published calorie, VO₂ max and Body age formulas differ by sex.")
    static let changeLater = String(localized: "You can change these any time in Profile ▸ Settings ▸ User Profile.")

    static func sexName(_ sex: BiologicalSex) -> String {
        sex == .male ? String(localized: "Male") : String(localized: "Female")
    }
}

/// What the card, the sheet and the onboarding step edit: the picked values, and whether the birthday
/// wheel was actually chosen (a stored birthday, or a turn of the wheel).
struct ProfilePromptDraft: Equatable {
    var birthDate: Date
    var birthdayChosen: Bool
    var sex: BiologicalSex?

    static func current(_ defaults: UserDefaults = .standard, now: Date = Date()) -> ProfilePromptDraft {
        ProfilePromptDraft(birthDate: ProfileAge.pickerStart(defaults, now: now),
                           birthdayChosen: ProfilePrompt.hasBirthday(defaults),
                           sex: ProfilePrompt.storedSex(defaults))
    }

    var hasAnything: Bool { birthdayChosen || sex != nil }

    func save(_ defaults: UserDefaults = .standard) {
        ProfilePrompt.save(birthDate: birthdayChosen ? birthDate : nil, sex: sex, defaults)
    }
}

/// The Today card (shown while `ProfilePrompt.showsTodayCard`).
struct ProfilePromptCard: View {
    var legacyAge: Int?
    var missingBirthday: Bool
    var missingSex: Bool
    let onAdd: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                KeylineGlyph(.calendar, size: 18, relativeTo: .headline)
                    .foregroundStyle(Color.accentColor)
                    .accessibilityHidden(true)
                Text(ProfilePromptCopy.cardTitle(missingBirthday: missingBirthday, missingSex: missingSex))
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
            }
            Text(ProfilePromptCopy.why)
                .font(.subheadline).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
            if missingBirthday, let legacyAge {
                Text(ProfilePromptCopy.legacyAge(legacyAge))
                    .font(.caption).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 12) {
                Button(action: onAdd) {
                    Text(ProfilePromptCopy.add).frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                Button(action: onDismiss) {
                    Text(ProfilePromptCopy.notNow).frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
            }
            .padding(.top, 4)
        }
    }
}

/// The sheet the card and the Body age tile open: a birthday wheel and a sex choice, saved on Save.
struct ProfilePromptSheet: View {
    @State private var draft = ProfilePromptDraft.current()
    let onDone: () -> Void

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    DatePicker(ProfilePromptCopy.birthday, selection: birthdayBinding, in: ProfileAge.pickerRange(),
                               displayedComponents: .date)
                        .datePickerStyle(.wheel)
                        .labelsHidden()
                        .frame(maxWidth: .infinity)
                } header: {
                    Text(ProfilePromptCopy.birthday)
                }
                Section {
                    Picker(ProfilePromptCopy.sex, selection: $draft.sex) {
                        ForEach(BiologicalSex.allCases, id: \.self) { sex in
                            Text(ProfilePromptCopy.sexName(sex)).tag(Optional(sex))
                        }
                    }
                    .pickerStyle(.segmented)
                } header: {
                    Text(ProfilePromptCopy.sex)
                } footer: {
                    Text(ProfilePromptCopy.sexFooter + " " + ProfilePromptCopy.changeLater)
                }
            }
            .navigationTitle(ProfilePromptCopy.sheetTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", action: onDone)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        draft.save()
                        onDone()
                    }
                    .disabled(!draft.hasAnything)
                }
            }
        }
    }

    /// Turning the wheel is what chooses a birthday; the wheel's start alone is not one.
    private var birthdayBinding: Binding<Date> {
        Binding(get: { draft.birthDate }, set: { draft.birthDate = $0; draft.birthdayChosen = true })
    }
}
