#!/bin/bash
# Refreshes every string catalog from the sources (#397; docs/LOCALIZATION.md). Run from ios/.
# 1. export: extracts every key into the .xcstrings in the tree (Xcode's own format);
# 2. l10n_plurals.py: adds the English plural variants (writes only if one changed);
# 3. export again: puts any file step 2 wrote back into Xcode's format.
# On an unchanged tree the result is a zero diff.
set -euo pipefail
cd "$(dirname "$0")/.."
xcodegen generate -q
out=$(mktemp -d)
xcodebuild -exportLocalizations -project OpenCircuit.xcodeproj -localizationPath "$out" -exportLanguage en > "$out/export1.log" 2>&1 \
  || { tail -20 "$out/export1.log"; exit 1; }
python3 scripts/l10n_plurals.py
xcodebuild -exportLocalizations -project OpenCircuit.xcodeproj -localizationPath "$out" -exportLanguage en > "$out/export2.log" 2>&1 \
  || { tail -20 "$out/export2.log"; exit 1; }
rm -rf "$out"
echo "catalogs refreshed"
