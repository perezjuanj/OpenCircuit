#!/usr/bin/env python3
"""Adds the English plural variants the catalogs need (#397). Idempotent; run after a catalog refresh.

Each former hand-rolled plural (`n == 1 ? "" : "s"`) is one `String(localized: "\\(n) things")` key whose
`one` and `other` forms below are exactly the English the old code printed. Keys whose source text is
not itself an English form (e.g. "%lld times buzzed") rely on these values, so the catalog tests and
LocaleFormattingTests check them.
"""
import json
import os

IOS = os.path.normpath(os.path.join(os.path.dirname(os.path.abspath(__file__)), '..'))
PLURALS = {
    'OpenCircuit/Localizable.xcstrings': {
        ' Re-staged %lld nights.': (' Re-staged %lld night.', ' Re-staged %lld nights.'),
        '%lld sessions ready to export.': ('%lld session ready to export.', '%lld sessions ready to export.'),
        ' · %lld workouts without heart rate not counted': (' · %lld workout without heart rate not counted',
                                                            ' · %lld workouts without heart rate not counted'),
        ' Its %lld heart-rate readings were lost with the app, so only the time can be saved.':
            (' Its %lld heart-rate reading was lost with the app, so only the time can be saved.',
             ' Its %lld heart-rate readings were lost with the app, so only the time can be saved.'),
        ' Its %lld heart-rate readings were lost with the app, so only the time and an estimated calorie total can be saved.':
            (' Its %lld heart-rate reading was lost with the app, so only the time and an estimated calorie total can be saved.',
             ' Its %lld heart-rate readings were lost with the app, so only the time and an estimated calorie total can be saved.'),
        '%lld workouts ready to review': ('%lld workout ready to review', '%lld workouts ready to review'),
        ', %lld naps': (', %lld nap', ', %lld naps'),
        '%lld restless periods': ('%lld restless period', '%lld restless periods'),
        'Learning your normal — %lld more nights': ('Learning your normal — %lld more night',
                                                    'Learning your normal — %lld more nights'),
        "The workout was deleted, but Apple Health also removed %lld heart-rate or step readings saved with it, and they couldn't be saved back. They are still in OpenCircuit.":
            ("The workout was deleted, but Apple Health also removed %lld heart-rate or step reading saved with it, and they couldn't be saved back. They are still in OpenCircuit.",
             "The workout was deleted, but Apple Health also removed %lld heart-rate or step readings saved with it, and they couldn't be saved back. They are still in OpenCircuit."),
        '%lld minutes': ('%lld minute', '%lld minutes'),
        '%lld hours': ('%lld hour', '%lld hours'),
        '%lld times buzzed': ('once', '%lld times'),
        '%lld headaches': ('%lld headache', '%lld headaches'),
        '%lld mornings': ('%lld morning', '%lld mornings'),
        '%lld days': ('%lld day', '%lld days'),
        # Whole sentences that start with the count (#397, decision 101a). The English `one` forms are
        # exactly what the old fragment + rest printed, pronouns included.
        "%lld headaches fell on a day OpenCircuit hadn't scored — from before you turned this on, imported from Apple Health, or a night your device wasn't worn or hadn't synced.":
            ("%lld headache fell on a day OpenCircuit hadn't scored — from before you turned this on, imported from Apple Health, or a night your device wasn't worn or hadn't synced.",
             "%lld headaches fell on a day OpenCircuit hadn't scored — from before you turned this on, imported from Apple Health, or a night your device wasn't worn or hadn't synced."),
        "%lld mornings were scored while a headache was already under way. Those can't count either way — we didn't predict something that had already started.":
            ("%lld morning was scored while a headache was already under way. Those can't count either way — we didn't predict something that had already started.",
             "%lld mornings were scored while a headache was already under way. Those can't count either way — we didn't predict something that had already started."),
        '%lld mornings had their sleep stages recalculated after the score was saved, so the score no longer describes the night that was kept.':
            ('%lld morning had their sleep stages recalculated after the score was saved, so the score no longer describes the night that was kept.',
             '%lld mornings had their sleep stages recalculated after the score was saved, so the score no longer describes the night that was kept.'),
        "%lld scored mornings are still too recent — the day after them isn't over yet.":
            ("%lld scored morning is still too recent — the day after them isn't over yet.",
             "%lld scored mornings are still too recent — the day after them isn't over yet."),
        "%lld scores were written by a newer version of OpenCircuit and can't be read by this one.":
            ("%lld score was written by a newer version of OpenCircuit and can't be read by this one.",
             "%lld scores were written by a newer version of OpenCircuit and can't be read by this one."),
    },
    'OpenCircuitKit/Sources/OpenCircuitKit/Resources/Localizable.xcstrings': {
        '%lld minutes': ('%lld minute', '%lld minutes'),
        '%lld hours': ('%lld hour', '%lld hours'),
    },
}


def unit(value):
    return {'stringUnit': {'state': 'translated', 'value': value}}


def main():
    for rel, keys in PLURALS.items():
        path = os.path.join(IOS, rel)
        with open(path, encoding='utf-8') as f:
            cat = json.load(f)
        changed = 0
        for key, (one, other) in keys.items():
            if key not in cat['strings']:
                raise SystemExit(f'{rel}: key {key!r} is not in the catalog (refresh it first)')
            entry = cat['strings'][key]
            # Only the English variants are this script's; the es/de ones (#397 step 2) are left alone.
            want = {'variations': {'plural': {'one': unit(one), 'other': unit(other)}}}
            locs = entry.setdefault('localizations', {})
            if locs.get('en') != want:
                locs['en'] = want
                changed += 1
        if changed:
            # Written only when a variant changed; the refresh's final export puts the file back
            # into Xcode's own format, so a refresh on an unchanged tree is a zero diff (N1).
            with open(path, 'w', encoding='utf-8') as f:
                json.dump(cat, f, ensure_ascii=False, indent=2, separators=(',', ' : '), sort_keys=True)
                f.write('\n')
        print(f'{rel}: {len(keys)} plural keys, {changed} written')


if __name__ == '__main__':
    main()
