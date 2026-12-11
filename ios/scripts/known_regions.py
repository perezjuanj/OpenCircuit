#!/usr/bin/env python3
"""Adds the shipped languages to the generated project's knownRegions (#397 step 2, decision 100b).

XcodeGen derives knownRegions from `.lproj` folders only, and string catalogs have none, so without
this the project lists just Base and en. Run by `postGenCommand` in project.yml after every
`xcodegen generate`; idempotent.
"""
import os
import re

LANGUAGES = ['Base', 'de', 'en', 'es', 'fr', 'it', 'pt-BR']   # Xcode's own order: Base first, then alphabetical

path = os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', 'OpenCircuit.xcodeproj', 'project.pbxproj')
with open(path, encoding='utf-8') as f:
    text = f.read()
block = re.compile(r'(\n(\t+)knownRegions = \()[^)]*(\);)')
m = block.search(text)
if not m:
    raise SystemExit('known_regions.py: no knownRegions in project.pbxproj')
indent = m.group(2)
# A region with a hyphen is quoted, as Xcode writes it ("pt-BR").
body = ''.join(f'\n{indent}\t{lang},' if lang.isalnum() else f'\n{indent}\t"{lang}",' for lang in LANGUAGES) + f'\n{indent}'
new = text[:m.start()] + m.group(1) + body + m.group(3) + text[m.end():]
if new != text:
    with open(path, 'w', encoding='utf-8') as f:
        f.write(new)
