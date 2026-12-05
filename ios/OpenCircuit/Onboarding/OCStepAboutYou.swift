//
//  OCStepAboutYou.swift
//  OpenCircuit — Onboarding (gradient direction)
//
//  The birthday and sex (decision 105j). Optional, like every step: nothing is stored until a value
//  is picked, and Continue / Skip store only what was picked (`OnboardingViewModel.saveAboutYou`).
//

import SwiftUI
import OpenCircuitKit

struct AboutYouStep: View {
    @ObservedObject var model: OnboardingViewModel

    /// Turning the wheel is what chooses a birthday; its start alone is not one.
    private var birthday: Binding<Date> {
        Binding(get: { model.aboutYou.birthDate },
                set: { model.aboutYou.birthDate = $0; model.aboutYou.birthdayChosen = true })
    }

    var body: some View {
        OCStepScroll {
            VStack(alignment: .leading, spacing: 0) {
                OCStepTitle(headline: ProfilePromptCopy.sheetTitle, lead: ProfilePromptCopy.why, compact: true)
                    .padding(.horizontal, OCMetric.gutter)
                    .padding(.top, 20)

                VStack(alignment: .leading, spacing: 8) {
                    panelTitle(ProfilePromptCopy.birthday, chosen: model.aboutYou.birthdayChosen)
                    DatePicker(ProfilePromptCopy.birthday, selection: birthday, in: ProfileAge.pickerRange(),
                               displayedComponents: .date)
                        .datePickerStyle(.wheel)
                        .labelsHidden()
                        .frame(maxWidth: .infinity)
                        .frame(height: 150)
                        .clipped()
                }
                .padding(16)
                .background(OCColor.panel, in: RoundedRectangle(cornerRadius: OCMetric.cardRadius, style: .continuous))
                .padding(.horizontal, OCMetric.gutter)
                .padding(.top, 24)

                VStack(alignment: .leading, spacing: 12) {
                    panelTitle(ProfilePromptCopy.sex, chosen: model.aboutYou.sex != nil)
                    HStack(spacing: 10) {
                        ForEach(BiologicalSex.allCases, id: \.self) { sex in
                            sexButton(sex)
                        }
                    }
                    Text(ProfilePromptCopy.sexFooter)
                        .font(.footnote)
                        .foregroundStyle(OCColor.dim)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(16)
                .background(OCColor.panel, in: RoundedRectangle(cornerRadius: OCMetric.cardRadius, style: .continuous))
                .padding(.horizontal, OCMetric.gutter)
                .padding(.top, 11)

                NotePanel(text: ProfilePromptCopy.changeLater)
                    .padding(.horizontal, OCMetric.gutter)
                    .padding(.top, 14)
                    .padding(.bottom, 24)

                Spacer(minLength: 0)
            }
        }
    }

    private func panelTitle(_ title: String, chosen: Bool) -> some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.system(.subheadline, weight: .semibold))
                .foregroundStyle(Color.white)
                .accessibilityAddTraits(.isHeader)
            if chosen {
                KeylineGlyph(.check, size: 14, relativeTo: .subheadline)
                    .foregroundStyle(Color.white)
                    .accessibilityHidden(true)
            }
            Spacer(minLength: 0)
        }
    }

    private func sexButton(_ sex: BiologicalSex) -> some View {
        let selected = model.aboutYou.sex == sex
        return Button {
            model.aboutYou.sex = sex
        } label: {
            Text(ProfilePromptCopy.sexName(sex))
                .font(.system(.body, weight: .medium))
                .foregroundStyle(selected ? OCColor.actionInk : Color.white)
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(selected ? Color.white : OCColor.panelHigh,
                            in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(OCPressStyle())
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
