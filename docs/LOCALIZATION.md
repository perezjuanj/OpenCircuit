# Localization

OpenCircuit ships in **English, Spanish (`es`), German (`de`), Brazilian Portuguese (`pt-BR`), Italian
(`it`) and French (`fr`)** (#397; decisions 99, 100 and 112). The translated values are machine-generated
and await a native speaker's review; every one follows `docs/l10n-glossary.md` (terms, `tú`/`du`/`você`/
`tu`/`vous`, Apple's own names). This file is how to add a
string, how to add a language, and how to refresh the catalogs from the command line.

## The catalogs

| Catalog | Target | Holds |
|---|---|---|
| `ios/OpenCircuit/Localizable.xcstrings` | app | every on-screen and spoken string of the app |
| `ios/OpenCircuit/InfoPlist.xcstrings` | app | permission prompts and the display name (keys are the Info.plist keys) |
| `ios/OpenCircuit/AppShortcuts.xcstrings` | app | Siri/Shortcuts phrases (one entry per shortcut, keyed by its first phrase) |
| `ios/ScoresWidget/Localizable.xcstrings`, `InfoPlist.xcstrings` | ScoresWidget | widget text (shared `ScoresShared/` copy too) |
| `ios/WorkoutWidget/Localizable.xcstrings`, `InfoPlist.xcstrings` | WorkoutWidget | Live Activity and the headache control |
| `ios/OpenCircuitKit/Sources/OpenCircuitKit/Resources/Localizable.xcstrings` | Kit package | the Kit's user-facing copy, looked up with `bundle: .module` |

`project.yml` sets `developmentLanguage: en`, `LOCALIZATION_PREFERS_STRING_CATALOGS` and
`SWIFT_EMIT_LOC_STRINGS`; the Kit's `Package.swift` sets `defaultLocalization: "en"` and
`resources: [.process("Resources")]`.

For the development language the compiler emits only entries whose value differs from the key (the
plural variants), so English text comes from the source literal itself. That is expected: an empty
`en.lproj/Localizable.strings` is not a missing catalog.

## Adding a string

- **SwiftUI literals** (`Text("…")`, `Label("…", systemImage:)`, `Button("…")`, `.navigationTitle("…")`,
  `.accessibilityLabel("…")`) are already localized keys. Nothing to do.
- **Any other user-facing `String`** (a `*Copy` member, a function's return, a ternary, a notification
  body, a value handed to `Text(someString)`) goes through `String(localized: "…")`. In the Kit it is
  `String(localized: "…", bundle: .module)`; a Kit lookup without `.module` would miss the Kit catalog.
  `*Copy` members stay `String`, so tests keep comparing plain strings.
- **Interpolation**: `String(localized:)` formats an interpolated `Int` with grouping ("1,234") and a
  `Double` as `%lf` ("3.500000"), where OpenCircuit has always printed "1234" and "3.5". Interpolate
  strings only: `\(String(n))`, or a formatted number (below). There are no exceptions.
- **Plurals**: never `n == 1 ? "" : "s"`, and never `String(localized: "\(n) things")` either (it groups
  the count). Look the plural format up with `NSLocalizedString` (so the extractor finds the key) and fill
  it with `CountText.format` (Kit), which formats with `locale: nil`: the stringsdict variant still picks
  "1 thing"/"2 things", and the count reads "1234". The app's plurals are gathered in `PluralCopy`
  (`OpenCircuit/Design/PluralCopy.swift`) and pinned at 1, 2 and 1234 by `PluralCountTests`;
  `ios/scripts/l10n_plurals.py` holds the English `one`/`other` variants and writes them into the catalogs.
- **Machine text inside a user-facing file**: if a literal must stay English (a log line, an export
  label), put `// i18n: machine` on its line or the line above, so the audit leaves it alone.
- **Numbers on screen**: `OnScreenFormat.fixed(x, digits: 1)` or `OnScreenFormat.string(format: "%.1f km", x)`
  (Kit), or FormatStyle (`x.formatted(...)`). Not `String(format:locale:)`: with a real locale it
  groups thousands and rounds like a number formatter (3.45 → "3.4"), which changes English.
- **Dates on screen**: FormatStyle, or `OnScreenFormat.dateFormatter(template: "MMMd")`. Never a fixed
  `dateFormat` (it would keep the US order in German).

## Machine text (never localized)

Logs, breadcrumbs, the diagnostics bundle, exports (CSV/JSON/files and file names), UserDefaults,
Keychain, notification and BGTask identifiers, HealthKit metadata keys and values, BLE/protocol strings,
Foundation Models instructions and prompts, and `#if DEBUG` tooling. These stay English and byte-identical
on any phone: dates through `MachineFormat.dateFormatter("yyyy-MM-dd", timeZone:)` (`en_US_POSIX`,
Gregorian), numbers through `MachineFormat.fixed(x, digits:)` or a plain `String(format:)` with no locale.
`MachineTextPOSIXTests` pins this. ZeppKit, ZeppAccountKit, HelioVerify and ZeppKitTesting are never
localized or edited; their text that reaches the screen is mapped to app copy.

## Refreshing the catalogs (command line)

```sh
ios/scripts/l10n_refresh.sh
```

It runs `xcodegen generate`, then `xcodebuild -exportLocalizations -project OpenCircuit.xcodeproj
-localizationPath <tmp> -exportLanguage en`, which builds every target with string extraction and
**writes the extracted keys back into each `.xcstrings` in the source tree** (in Xcode's own format;
Xcode leaves a catalog untouched when nothing in it changed). Then `scripts/l10n_plurals.py` adds the
English plural variants (it writes only when a variant changed), and a second export puts anything it
wrote back into Xcode's format. `scripts/xcstrings_format.swift` then writes every catalog
in Xcode's own format and key order, so a script's edit never reorders a file. On an unchanged tree
the refresh is a zero diff, so a refresh's diff is exactly the keys that changed. Delete any `stale` entry a removal left behind
(`LocalizationCatalogTests` fails on them) and commit the catalogs. A plain `xcodebuild build` does not
update the catalogs.

## Adding a language

A new key needs its `es`, `de`, `pt-BR`, `it` and `fr` values before merge (`LocalizationCompletenessTests`;
the list is `CatalogSource.languages`, with each language's CLDR plural categories), with the
same format specifiers as the English (`LocalizationFormatSpecifierTests`; positional `%1$@` when the
order changes) and the glossary's terms (`LocalizationGlossaryTests`). Edit the values in Xcode or by
script, then run `swift scripts/xcstrings_format.swift <catalog>`. In a no-argument string a literal
percent stays a single `%` and is never followed by a letter (`LiteralPercentTranslationTests`).

XcodeGen has no `knownRegions` option, so `project.yml` runs `scripts/known_regions.py` as its
`postGenCommand`; add the language there.

1. Refresh the catalogs (above).
2. Export the language: `xcodebuild -exportLocalizations … -exportLanguage es` gives `es.xcloc`.
3. Translate the `.xcloc` (or edit the `es` column of each catalog in Xcode), then
   `xcodebuild -importLocalizations -project OpenCircuit.xcodeproj -localizationPath es.xcloc`.
4. Check plurals (`one`/`other`, and `many` where the language has it), the permission prompts in
   `InfoPlist.xcstrings`, and the Shortcuts phrases.
5. Shoot the first-launch path, Today, Sleep and Settings at the largest text size.

## Guards

- `python3 ios/scripts/i18n_audit.py`: counts bare user-facing literals, hand-rolled plurals, on-screen
  floats not through `OnScreenFormat`, `String(format:locale:)`, fixed on-screen `dateFormat`s, machine
  formatters not pinned to POSIX, and Kit lookups without `.module`, per file. It fails when any file has
  more than `ios/scripts/i18n_audit_baseline.json` allows; machine-text files are allowlisted with a
  reason. `--list` prints every remaining site, `--self-test` proves a planted literal is caught. Lower
  the baseline (`--update-baseline`) only after moving copy into the catalog.
- `LocalizationCompletenessTests`, `LocalizationFormatSpecifierTests`, `LocalizationGlossaryTests`,
  `LocalizationBundleResolutionTests` (every shipped language compiled into the app, the Kit bundle, both
  widgets and the Info.plist strings) and `LiteralPercentTranslationTests` (#397 step 2), plus
  `LocalizationPluralStructureTests`, `GermanDurationTests`/`TranslatedDurationTests` (each language's
  duration units) and the per-language render tests (`CountSentenceTranslationTests`, Kit
  `TodaySynthesisTranslationTests` and `HeadacheNotificationTranslationTests`). Under a non-English
  `-testLanguage`, suites that assert English fail on master too: judge a translated run by its failing-test
  set against master under the same language (decision 112e).
- A key whose English is shared by two call sites that a language words differently (a count "3 of 7" and a
  length "5 min of Box breathing") gets its own key with the same English, through
  `String(localized: "some.key", defaultValue: "…")` (e.g. `breathing.lengthOfPattern`).
- `LocalizationCatalogTests` (catalogs parse, source `en`, nothing stale, English for every key, each
  target bundles its catalogs), `LocaleFormattingTests` (on-screen output: en_US unchanged, de_DE and
  es_ES local), `MachineTextPOSIXTests` (machine output POSIX under a German Buddhist locale), and the
  Kit's `LocalizationBundleTests` (the Kit catalog resolves through `Bundle.module`).
- Missed-string check on the simulator: launch with `-NSDoubleLocalizedStrings YES`; every localized
  string renders doubled, so any text that is not doubled was missed. `-AppleLocale de_DE -AppleLanguages "(en)"`
  shows German numbers and dates with English text.
