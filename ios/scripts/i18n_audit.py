#!/usr/bin/env python3
"""i18n audit (#397, decision 99g).

Counts, per file, the patterns that keep text from being translated or that let machine text drift
with the phone's locale, and fails when any file has MORE than the recorded baseline
(ios/scripts/i18n_audit_baseline.json). Machine-text files are allowlisted with a reason.

    python3 ios/scripts/i18n_audit.py            # check (exit 1 on any new site)
    python3 ios/scripts/i18n_audit.py --list     # every remaining site
    python3 ios/scripts/i18n_audit.py --self-test

The user-copy rules are the same ones the string-catalog conversion used: a literal with words in a
`return`, assignment, ternary, `??`, `+`, `case` body, copy-like argument label, tuple or array.
Text(...)/Label(...)/Button(...) literals are already localized keys and are not counted.
"""
import argparse
import json
import os
import re
import sys



def scan(src):
    """Return list of (start, end, kind) for top-level tokens of kind 'str', 'raw', 'ml', 'comment'."""
    out = []
    i, n = 0, len(src)
    while i < n:
        c = src[i]
        if src.startswith('//', i):
            j = src.find('\n', i)
            j = n if j < 0 else j
            out.append((i, j, 'comment'))
            i = j
            continue
        if src.startswith('/*', i):
            j = _skip_block_comment(src, i)
            out.append((i, j, 'comment'))
            i = j
            continue
        if c == '#' and re.match(r'#+"', src[i:]):
            hashes = re.match(r'#+', src[i:]).group(0)
            j = _skip_raw(src, i, hashes)
            out.append((i, j, 'raw'))
            i = j
            continue
        if c == '"':
            j, ml = _skip_string(src, i)
            out.append((i, j, 'ml' if ml else 'str'))
            i = j
            continue
        i += 1
    return out


def _skip_block_comment(src, i):
    depth = 0
    n = len(src)
    while i < n:
        if src.startswith('/*', i):
            depth += 1
            i += 2
        elif src.startswith('*/', i):
            depth -= 1
            i += 2
            if depth == 0:
                return i
        else:
            i += 1
    return n


def _skip_raw(src, i, hashes):
    ml = src.startswith(hashes + '"""', i)
    close = ('"""' if ml else '"') + hashes
    start = i + len(hashes) + (3 if ml else 1)
    j = src.find(close, start)
    return len(src) if j < 0 else j + len(close)


def _skip_string(src, i):
    """i points at the opening quote. Returns (end, is_multiline)."""
    n = len(src)
    ml = src.startswith('"""', i)
    j = i + (3 if ml else 1)
    while j < n:
        c = src[j]
        if c == '\\':
            if j + 1 < n and src[j + 1] == '(':
                j = _skip_interp(src, j + 2)
                continue
            j += 2
            continue
        if ml:
            if src.startswith('"""', j):
                return j + 3, True
        else:
            if c == '"':
                return j + 1, False
            if c == '\n':
                return j, False  # unterminated; bail
        j += 1
    return n, ml


def _skip_interp(src, j):
    """j is just after '\\('. Returns index just after the matching ')'."""
    depth = 1
    n = len(src)
    while j < n:
        c = src[j]
        if c == '"':
            j, _ = _skip_string(src, j)
            continue
        if c == '#' and re.match(r'#+"', src[j:]):
            hashes = re.match(r'#+', src[j:]).group(0)
            j = _skip_raw(src, j, hashes)
            continue
        if c == '(':
            depth += 1
        elif c == ')':
            depth -= 1
            if depth == 0:
                return j + 1
        j += 1
    return n


def interpolations(lit):
    """Return list of (start, end) of interpolation bodies (inside \\( ... )) within a literal string."""
    res = []
    ml = lit.startswith('"""')
    j = 3 if ml else 1
    n = len(lit)
    while j < n:
        c = lit[j]
        if c == '\\':
            if j + 1 < n and lit[j + 1] == '(':
                e = _skip_interp(lit, j + 2)
                res.append((j + 2, e - 1))
                j = e
                continue
            j += 2
            continue
        j += 1
    return res


def text_without_interp(lit):
    out, last = [], 0
    for s, e in interpolations(lit):
        out.append(lit[last:s - 2])
        last = e + 1
    out.append(lit[last:])
    return ''.join(out)

LABEL_OK = re.compile(
    r'^(title|subtitle|message|detail|details|text|label|caption|body|footer|header|hint|note|'
    r'explanation|summary|description|headline|status|dialog|method|reason|why|failureReason|placeholder|unit|line|blurb|why|what|'
    r'tip|action|actionTitle|buttonTitle|heading|lead|primary|secondary|value|valueText|prefix|suffix|'
    r'empty|emptyText|emptyMessage|accessibility|spoken|short|long|question|answer|warning|error|info|'
    r'confirm|cancel|subheadline|badge|chip|pill|tag|kicker|eyebrow|sub|copy|statusText|name|displayName)$'
    r'|.*(Title|Label|Text|Message|Detail|Details|Caption|Footer|Header|Hint|Note|Summary|Description|'
    r'Headline|Reason|Subtitle|Body|Line|Copy|Explanation|Placeholder|Status|Prompt0)$')
LABEL_DENY = re.compile(r'^(systemImage|systemName|image|icon|symbol|named|id|key|forKey|identifier|'
                        r'format|subsystem|category|suiteName|prompt|instructions|event|kind|type|'
                        r'dateFormat|metadata|rawValue|keyPath|url|path|fileName|filename|extension|'
                        r'mimeType|uti|contentType|code|tableName|bundle|comment|defaultValue)$')
LINE_DENY = re.compile(r'Logger|\blog\.|logger\.|\bprint\(|breadcrumb|Breadcrumb|os_log|NSLog|'
                       r'UserDefaults|forKey|[iI]dentifier|#Predicate|URL\(string|dateFormat|'
                       r'HKMetadata|metadata\[|Notification\.Name|fatalError|precondition|assert|'
                       r'debugDescription|\.appendLog|activityLog|ActivityLog|\.record\(|diag\.|Diag\.|'
                       r'csv|CSV|header|systemName|Image\(|Color\(|UIImage|'
                       r'accessibilityIdentifier|ProcessInfo|launchArg|arguments\.contains|LocalizedStringResource|'
                       r'LocalizedStringKey|@Parameter|IntentDialog|\.result\(|\.notice\(|\.debug\(|'
                       r'\.error\(|\.warning\(|\.fault\(|\.trace\(|Log\.|DisplayRepresentation|'
                       r'TypeDisplayRepresentation|caseDisplayRepresentations')
POS_ONLY = None
# Names of declarations whose body is machine text. Case-sensitive and anchored on camelCase word
# boundaries (#397 step 2): `dialog` is not a `Log`, `keyText`/`keyHint` are not a `Key`.
FUNC_DENY = re.compile(r'^(machine|drainSummary|breadcrumb|log|trace|debug|csv|diagnostics?|stamp|instructions|'
                       r'prompt|identifier)(?![a-z])'
                       r'|(Machine|Breadcrumb|Trace|Debug|CSV|Csv|Stamp|Instructions|Prompt|Identifier)(?![a-z])'
                       r'|(Log|LogLine|LogLines|Key|SummaryLine|DetailLine)$'
                       r'|^key$|export(Name|Line|Row|Header|Text|File)(?![a-z])'
                       r'|Diagnostics?(Report|Bundle|Text|Section|Line|Lines)$')
KEYLIKE = re.compile(r'^[A-Za-z0-9_.\-/:+]+$')
UNITS = {'bpm', 'min', 'kcal', 'ms', 'km', 'mi', 'h', 'm', 's', 'hr', 'cal', 'steps', 'sec', 'hrs',
         'mins', 'kg', 'lb', 'lbs', 'cm', 'ft', 'in', 'brpm', 'mmHg', 'rpm', 'yr', 'yrs', 'd', 'w', 'mo',
         'Off', 'On', 'None', 'Done', 'Cancel', 'OK', 'Save', 'Edit', 'Delete', 'Close', 'Back', 'Next'}


ALLCAPS_MACHINE = {'GET', 'POST', 'PUT', 'CSV', 'JSON', 'UTC', 'GMT', 'BLE', 'HRV', 'PAI', 'REM', 'ODI', 'BMR', 'ECG',
                   'PPG', 'GPS', 'MAC', 'UUID', 'SDNN', 'RMSSD', 'TRIMP'}
KV = re.compile(r'[A-Za-z]=(\\\(|\[|[A-Za-z0-9])')


def user_text(lit):
    t = text_without_interp(lit)
    body = re.sub(r'\\[nrt0"\'\\]', ' ', t.strip('"')).strip()
    if KV.search(lit):
        return False
    if not re.search(r'[A-Za-z]', body):
        return False
    if '\\(' not in lit and KEYLIKE.match(body):
        # single token: allow capitalised words and known units, skip keys/ids
        if body in UNITS:
            return True
        if re.match(r'^[A-Z][a-z]+$', body):
            return True
        if re.match(r'^[A-Z]{3,}$', body) and body not in ALLCAPS_MACHINE:
            return True
        if re.match(r'^[A-Z][A-Za-z]+$', body) and len(body) <= 4:  # HRV, SpO2-ish abbreviations
            return True
        return False
    if '\\(' in lit and body in UNITS:
        return True   # a number and its unit: "\\(m) m", "\\(h)h"
    if '\\(' in lit and ' ' not in body and not re.search(r'[A-Za-z]{2,}', body):
        return False
    return True


def debug_ranges(src):
    """Byte ranges inside #if DEBUG ... #endif (crude, supports nesting and #else)."""
    ranges = []
    stack = []
    for m in re.finditer(r'^[ \t]*#(if|elseif|else|endif)\b(.*)$', src, re.M):
        kw, rest = m.group(1), m.group(2)
        if kw == 'if':
            stack.append(['DEBUG' in rest and '!' not in rest, m.end()])
        elif kw in ('else', 'elseif'):
            if stack:
                top = stack[-1]
                if top[0]:
                    ranges.append((top[1], m.start()))
                top[0] = False
                top[1] = m.end()
        elif kw == 'endif':
            if stack:
                top = stack.pop()
                if top[0]:
                    ranges.append((top[1], m.start()))
    return ranges


def encloses(src, start, pos):
    """True when the declaration ending at `start` has a body still open at `pos`."""
    depth = 0
    opened = False
    for k in re.finditer(r'[{}]', strip_strings(src[start:pos])):
        depth += 1 if k.group(0) == '{' else -1
        if depth < 0:
            return False
        if depth > 0:
            opened = True
        elif opened:
            return False   # the declaration's own body closed before `pos`: a later sibling's block is not inside it
    return depth > 0


def strip_strings(text):
    return re.sub(r'"(?:[^"\\\n]|\\.)*"', '""', text)


def line_of(src, pos):
    s = src.rfind('\n', 0, pos) + 1
    e = src.find('\n', pos)
    return src[s:e if e >= 0 else len(src)]


def context(src, start):
    prev = src[:start].rstrip()
    if re.search(r'(?<![\w.])return$', prev):
        return 'return'
    if prev.endswith('??'):
        return 'coalesce'
    if re.search(r'[^=!<>]=$', prev) or prev.endswith('+='):
        return 'assign'
    if prev.endswith('+'):
        return 'concat'
    if prev.endswith('?'):
        return 'ternary'
    if re.search(r'\s:$', prev):
        return 'ternary-else'
    if prev.endswith(':'):
        ln = prev[prev.rfind('\n') + 1:]
        if re.match(r'^\s*(case\b[^()"]*|default):$', ln):
            return 'case'
        m = re.search(r'([A-Za-z_][A-Za-z0-9_]*)\s*:$', prev)
        if m:
            return 'label:' + m.group(1)
        return None
    if re.search(r'(?<![\w.])in$', prev) or prev.endswith('{'):
        return 'closure'
    if prev.endswith('(') or prev.endswith(',') or prev.endswith('['):
        return 'pos:' + callee(src, start)
    return None


def callee(src, start):
    """Name of the call whose unclosed '(' encloses `start` ('' for a bare tuple)."""
    depth = 0
    i = start - 1
    while i >= 0:
        c = src[i]
        if c in ')]}':
            depth += 1
        elif c in '([{':
            if depth == 0:
                if c != '(':
                    # App Shortcut phrases and search keywords are already localizable resources.
                    if c == '[' and re.search(r'(phrases|searchKeywords)\s*:\s*$', src[:i]):
                        return '<phrases>'
                    return '<' + c + '>'
                m = re.search(r'([A-Za-z_][\w.]*)\s*$', src[:i])
                if not m:
                    return ''
                name = m.group(1)
                if name in ('return', 'case', 'in', 'else', 'if', 'guard', 'where'):
                    return ''
                return name
            depth -= 1
        i -= 1
    return '?'




def bare_sites(src, kit=False):
    """User-facing literals NOT yet routed through the catalog, by the same rules the conversion used."""
    out = []
    dbg = debug_ranges(src)
    for s, e, kind in scan(src):
        if kind not in ('str', 'ml'):
            continue
        if any(a <= s < b for a, b in dbg):
            continue
        lit = src[s:e]
        if not user_text(lit):
            continue
        prev = src[:s].rstrip()
        if prev.endswith('String(localized:') or prev.endswith('LocalizedStringKey(') or \
           prev.endswith('LocalizedStringResource('):
            continue
        ctx = context(src, s)
        if ctx is None:
            continue
        if ctx.startswith('pos:') and ctx[4:] not in POS_CALLEES:
            continue
        # IntentDialog(...) takes a LocalizedStringResource, so its literals (a ternary's too) are keys.
        if callee(src, s) == 'IntentDialog':
            continue
        if ctx.startswith('label:'):
            lab = ctx[6:]
            # App Intents take these as LocalizedStringResource: already catalog keys.
            if lab in ('shortTitle', 'description', 'title') and callee(src, s) in ('AppShortcut', 'Parameter'):
                continue
            if LABEL_DENY.match(lab) or not LABEL_OK.match(lab):
                continue
        ln = line_of(src, s)
        if LINE_DENY.search(ln):
            continue
        # An explicit machine-text marker on the line or the line above (`// i18n: machine`).
        ls = src.rfind('\n', 0, s)
        if 'i18n: machine' in src[src.rfind('\n', 0, max(ls, 0)) + 1:src.find('\n', s) if src.find('\n', s) >= 0 else len(src)]:
            continue
        base = max(0, s - 20000)
        fm = list(re.finditer(r'\b(?:func|var)\s+(\w+)', src[base:s]))
        if any(FUNC_DENY.search(f.group(1)) and encloses(src, base + f.end(), s) for f in fm):
            continue
        # A getter or function typed LocalizedStringResource/Key returns an already-localized literal.
        if fm and re.search(r'LocalizedString(Resource|Key)', line_of(src, base + fm[-1].start())):
            continue
        # Raw values of an enum's cases (`case a = "A", b = "B"`) are identifiers, not copy.
        if re.match(r'^\s*case\b', ln) and re.search(r'\w\s*=\s*$', src[:s]):
            continue
        if re.match(r'^"[a-z][A-Za-z0-9]*\.[A-Za-z0-9.]*', lit):
            continue
        if ctx == 'assign':
            m = re.search(r'(?:let|var)\s+(\w+)\s*(?::\s*[\w?]+\s*)?=\s*$', src[:s])
            if m and re.search(r'(?i)key|id$|identifier|format|suite|name$|path|url|symbol|icon|image',
                               m.group(1)):
                continue
        if re.search(r'\bcase\s+\w+\s*=\s*$', src[:s]):
            continue
        out.append((src.count('\n', 0, s) + 1, ctx, lit))
    return out

# ---------------------------------------------------------------------------------------------
# The audit
# ---------------------------------------------------------------------------------------------

POS_CALLEES = {'', '<[>', 'row', 'card', 'notes.append', 'parts.append', 'out.append', 'lines.append',
               'notice', 'joined', 'reasons.append', 'missing', 'statCell', 'stat', 'nightly', 'noteRow',
               'infoRow', 'timeRow', 'statRow', 'predictionRow', 'disclosure', 'capsuleButton',
               'freshnessStat', 'linkRow', 'hintRow', 'noRingHint', 'OCSectionHeader', 'setOutcome',
               'HeroCard', 'heroCard'}

IOS = os.path.normpath(os.path.join(os.path.dirname(os.path.abspath(__file__)), '..'))
ROOTS = ['OpenCircuit', 'Shared', 'ScoresShared', 'ScoresWidget', 'WorkoutWidget',
         'OpenCircuitKit/Sources/OpenCircuitKit']
KIT = 'OpenCircuitKit/Sources/OpenCircuitKit/'
BASELINE = os.path.join(IOS, 'scripts', 'i18n_audit_baseline.json')

# Machine-text files (decision 99d): never localized. Their user-copy categories are not counted, but
# the POSIX rules below apply to them. Prefix match on the path relative to ios/.
MACHINE = {
    'OpenCircuit/Diagnostics/': 'diagnostics bundle and developer tools',
    'OpenCircuit/Helio/HelioBreadcrumbs.swift': 'strap-link breadcrumbs',
    'OpenCircuit/Health/NightHealthCleanBreadcrumbs.swift': 'owed night clean breadcrumbs (decision 126g)',
    'OpenCircuit/Store/LocalStore': 'store breadcrumbs, UserDefaults keys and metric-event details',
    'OpenCircuit/Store/EpochArchiveStore.swift': 'UserDefaults keys',
    'OpenCircuit/Store/StoreRefreshSignal.swift': 'main-thread timing breadcrumbs',
    'OpenCircuit/Background/HelioBackgroundSyncService.swift': 'background-run breadcrumbs',
    'OpenCircuit/Background/HelioWakeSync.swift': 'wake breadcrumbs',
    'OpenCircuit/Background/RingBackgroundSyncService.swift': 'background-run breadcrumbs',
    'OpenCircuit/Background/BackgroundRefreshScheduler.swift': 'BGTask breadcrumbs',
    'OpenCircuit/AppDelegate.swift': 'BGTask breadcrumbs',
    'OpenCircuit/Background/SleepFocusSyncFilter.swift': 'Focus-read breadcrumbs; its two shown strings are App Intents LocalizedStringResource literals, localized already',
    'OpenCircuit/Health/VO2MaxHealthWriter.swift': 'HealthKit metadata values',
    'OpenCircuit/IndoorRun/IndoorRunHealthWriter.swift': 'HealthKit metadata values',
    'OpenCircuit/Observability/RingDebugToolsSection.swift': 'ring debug tools: developer tooling, reachable in Release only through the 7-tap developer unlock (its probe row is #if DEBUG); English by design',
    'OpenCircuit/Observability/MainThreadStallProbe.swift': 'timing probe',
    'OpenCircuit/Observability/CrashEvidenceStore.swift': 'crash and exit reports for the diagnostics bundle (decision 128e: English only)',
    'OpenCircuit/CalibrationSupport.swift': 'BP calibration developer tool (hidden in Release, talks to a desktop server)',
    'OpenCircuit/CalibrationSessionView.swift': 'BP calibration developer tool (hidden in Release)',
    'OpenCircuit/Dashboard/KeylineIcon.swift': 'asset names',
    'OpenCircuit/Dashboard/DemoData.swift': 'synthetic demo data for screenshots',
    'OpenCircuit/Dashboard/DemoSleepNeed.swift': 'synthetic demo data for screenshots',
    'OpenCircuit/Widgets/DemoScoresWidgets.swift': 'synthetic demo data for screenshots',
    KIT + 'ExportEngine.swift': 'CSV/JSON exports',
    KIT + 'ExportCoverage': 'export coverage notes',
    KIT + 'SleepConfidenceExportNames.swift': 'export column values',
    KIT + 'Diagnostics/': 'diagnostics bundle',
    KIT + 'Analytics/TodayBrief.swift': 'on-device model instructions and facts (stay English, 99d)',
    KIT + 'Analytics/SleepRecap.swift': 'on-device model instructions and facts (stay English, 99d)',
    KIT + 'Analytics/WeeklyRead.swift': 'on-device model instructions and facts (stay English, 99d; #427)',
    KIT + 'WorkoutBuilder/WorkoutRequestReading.swift': 'typed-request word lists and model instructions, matched and never shown',
    KIT + 'WorkoutBuilder/WorkoutRequestPlainReading.swift': 'typed-request word lists, matched and never shown',
    KIT + 'SyncDevice.swift': 'device identity keys',
    KIT + 'Wearable.swift': 'brand names',
    KIT + 'MachineFormat.swift': 'the machine formatter itself',
    KIT + 'WorkoutBuilder/ExactWorkoutText.swift': 'the exact-path reader: keyword tables in all six languages are the typed message\u2019s own words, parsed and never shown (decision 135l)',
    KIT + 'WorkoutBuilder/ExactWorkoutMatch.swift': 'the exact-path matcher: alias keys and bank ids are matching data, never shown (decision 135f)',
}
# Never localized and never edited here (99f).
SKIP = ['OpenCircuitKit/Sources/ZeppKit', 'OpenCircuitKit/Sources/ZeppAccountKit',
        'OpenCircuitKit/Sources/HelioVerify', 'OpenCircuitKit/Sources/ZeppKitTesting']

CATEGORIES = {
    'bare-copy': 'user-facing literal not routed through the catalog',
    'plural': 'hand-rolled English plural (n == 1 ? "" : "s")',
    'format-not-local': 'on-screen float String(format:) not through OnScreenFormat',
    'format-locale-trap': 'String(format:locale:) (groups and rounds unlike printf; use OnScreenFormat/MachineFormat)',
    'fixed-dateFormat': 'on-screen fixed dateFormat (use a template)',
    'machine-not-posix': 'machine dateFormat/number not pinned through MachineFormat / en_US_POSIX',
    'kit-not-module': 'Kit String(localized:) without bundle: .module',
}

# Machine files whose output is a file or a log line: nothing in them may follow the phone's locale.
POSIX_ONLY = re.compile(r'Diagnostics/|Export|LocalStore|Breadcrumbs|BackgroundSyncService|WakeSync|'
                        r'BackgroundRefreshScheduler|AppDelegate|StoreRefreshSignal|HealthWriter|MachineFormat')

FLOAT_SPEC = re.compile(r'%[-+ #0]*\d*(?:\.(?:\d+|\\\([^)]*\)\)?))?[lL]{0,2}[fFeEgG]')

PLURAL = re.compile(r'(==|!=)\s*1\s*\?\s*"[^"]*"\s*:\s*"[^"]*"')


def machine_reason(rel):
    for p, why in MACHINE.items():
        if rel.startswith(p):
            return why
    return None


def calls(src, prefix):
    """(start, end) of every call that starts with `prefix` (e.g. "String(format:"), whole call."""
    for m in re.finditer(re.escape(prefix), src):
        i = m.start() + prefix.index('(') + 1
        depth = 1
        while i < len(src) and depth:
            c = src[i]
            if c == '"':
                i, _ = _skip_string(src, i)
                continue
            if c == '(':
                depth += 1
            elif c == ')':
                depth -= 1
            i += 1
        yield m.start(), i


def strip_comments(src):
    out, last = [], 0
    for s, e, kind in scan(src):
        if kind == 'comment':
            out.append(src[last:s])
            out.append(re.sub(r'[^\n]', ' ', src[s:e]))
            last = e
    out.append(src[last:])
    return ''.join(out)


def audit_file(rel, src):
    counts = {}
    sites = []

    def hit(cat, line, text):
        counts[cat] = counts.get(cat, 0) + 1
        sites.append((cat, line, text))

    machine = machine_reason(rel) is not None
    kit = rel.startswith(KIT)
    code = strip_comments(src)
    dbg = debug_ranges(code)

    def lno(pos):
        return code.count('\n', 0, pos) + 1

    def in_debug(pos):
        return any(a <= pos < b for a, b in dbg)

    if not machine:
        for line, ctx, lit in bare_sites(src, kit):
            hit('bare-copy', line, lit[:80])
        for m in PLURAL.finditer(code):
            if not in_debug(m.start()):
                hit('plural', lno(m.start()), m.group(0))
        for s, e in calls(code, 'String(format:'):
            body = code[s:e]
            if in_debug(s) or LINE_DENY.search(line_of(code, s)):
                continue
            if re.search(r'locale:(?!\s*nil\b)', body):
                hit('format-locale-trap', lno(s), body[:80])
            else:
                fmt = re.match(r'String\(format:\s*(?:String\(localized:\s*)?("(?:[^"\\]|\\.)*")', body)
                localised = '.replacingOccurrences(of: ".", with:' in code[e:e + 160]
                if fmt and FLOAT_SPEC.search(fmt.group(1)) and not localised:
                    hit('format-not-local', lno(s), body[:80])
        for m in re.finditer(r'\.dateFormat\s*=', code):
            if not in_debug(m.start()):
                hit('fixed-dateFormat', lno(m.start()), line_of(code, m.start()).strip()[:80])
    elif not rel.endswith('MachineFormat.swift'):
        for m in re.finditer(r'\.dateFormat\s*=', code):
            window = code[max(0, m.start() - 400):m.start() + 200]
            if 'en_US_POSIX' not in window and 'MachineFormat' not in window:
                hit('machine-not-posix', lno(m.start()), line_of(code, m.start()).strip()[:80])
        for m in re.finditer(r'locale:\s*\.current|Locale\.current|\.formatted\(', code):
            if not in_debug(m.start()) and POSIX_ONLY.search(rel):
                hit('machine-not-posix', lno(m.start()), line_of(code, m.start()).strip()[:80])
    if machine and POSIX_ONLY.search(rel):
        for s, e in calls(code, 'String(format:'):
            if re.search(r'locale:(?!\s*nil\b)', code[s:e]):
                hit('machine-not-posix', lno(s), code[s:e][:80])
    if kit:
        # A test seam (`in bundle: Bundle = .module`, #397 polish) may pass its bundle on as `bundle: bundle`.
        seam = 'bundle: Bundle = .module' in code
        for s, e in list(calls(code, 'String(localized:')) + list(calls(code, 'NSLocalizedString(')):
            if 'bundle: .module' not in code[s:e] and not (seam and 'bundle: bundle' in code[s:e]):
                hit('kit-not-module', lno(s), code[s:e][:80])
    return counts, sites


def swift_files():
    for root in ROOTS:
        for dp, dns, fns in os.walk(os.path.join(IOS, root)):
            dns.sort()
            for fn in sorted(fns):
                if fn.endswith('.swift'):
                    rel = os.path.relpath(os.path.join(dp, fn), IOS)
                    if not any(rel.startswith(s) for s in SKIP):
                        yield rel


def run(files_override=None, verbose=False):
    results = {}
    for rel in swift_files():
        src = files_override.get(rel) if files_override and rel in files_override else \
            open(os.path.join(IOS, rel), encoding='utf-8').read()
        counts, sites = audit_file(rel, src)
        if counts:
            results[rel] = (counts, sites)
    return results


def load_baseline():
    if not os.path.exists(BASELINE):
        return {}
    with open(BASELINE) as f:
        return json.load(f)['files']


def compare(results, baseline):
    """Lines describing every (file, category) whose count went up."""
    bad = []
    for rel, (counts, sites) in sorted(results.items()):
        for cat, n in sorted(counts.items()):
            allowed = baseline.get(rel, {}).get(cat, 0)
            if n > allowed:
                bad.append(f'{rel}: {cat} {n} > baseline {allowed}')
                for c, line, text in sites:
                    if c == cat:
                        bad.append(f'    {rel}:{line}: {text}')
    return bad


def summary(results):
    totals = {c: 0 for c in CATEGORIES}
    for counts, _ in results.values():
        for c, n in counts.items():
            totals[c] += n
    return totals


def self_test():
    """Plant a bare literal in a view and a Kit lookup without .module; both must be caught."""
    baseline = load_baseline()
    view = 'OpenCircuit/Dashboard/TodayScoresCard.swift'
    src = open(os.path.join(IOS, view), encoding='utf-8').read()
    planted = src.replace('enum TodayScoresCopy {', 'enum TodayScoresCopy {\n    static let planted = "A planted bare sentence"', 1)
    kitfile = KIT + 'RingProximity.swift'
    ksrc = open(os.path.join(IOS, kitfile), encoding='utf-8').read()
    kplanted = ksrc.replace(', bundle: .module)', ')', 1)
    shortcuts = 'OpenCircuit/Wearable/WearableShortcuts.swift'
    ssrc = open(os.path.join(IOS, shortcuts), encoding='utf-8').read()
    splanted = ssrc.replace('struct WearableShortcuts {', 'struct WearableShortcuts {\n    static let planted = '
                            'WearableShortcutResult(dialog: "A planted bare dialog", outcome: "x")', 1)
    ok = True
    for rel, text, cat in [(view, planted, 'bare-copy'), (kitfile, kplanted, 'kit-not-module'),
                           (shortcuts, splanted, 'bare-copy')]:
        bad = compare(run({rel: text}), baseline)
        caught = any(line.startswith(f'{rel}: {cat}') for line in bad)
        print(f'self-test: planted {cat} in {rel}: {"caught" if caught else "MISSED"}')
        ok &= caught
    clean = not compare(run(), baseline)
    print(f'self-test: unmodified tree {"clean" if clean else "NOT clean"}')
    return ok and clean


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument('--update-baseline', action='store_true',
                    help='record the current counts as the allowed ones (only after a deliberate review)')
    ap.add_argument('--list', action='store_true', help='print every counted site')
    ap.add_argument('--self-test', action='store_true', help='prove a planted bare literal is caught')
    a = ap.parse_args()
    if a.self_test:
        sys.exit(0 if self_test() else 1)
    results = run()
    totals = summary(results)
    if a.update_baseline:
        data = {'note': 'Allowed remaining counts per file and category. Lower them as copy moves to the '
                        'catalog; never raise them by hand. See docs/LOCALIZATION.md.',
                'files': {rel: counts for rel, (counts, _) in sorted(results.items())}}
        with open(BASELINE, 'w') as f:
            json.dump(data, f, indent=2, sort_keys=True)
            f.write('\n')
        print(f'baseline written: {BASELINE}')
    print('i18n audit, remaining per category:')
    for c, desc in CATEGORIES.items():
        print(f'  {c:18s} {totals[c]:5d}  {desc}')
    print('machine-text files (allowlisted, never localized):')
    for p, why in MACHINE.items():
        print(f'  {p}: {why}')
    if a.list:
        for rel, (counts, sites) in sorted(results.items()):
            for c, line, text in sites:
                print(f'{rel}:{line}: [{c}] {text}')
    bad = compare(results, load_baseline())
    if bad:
        print('\nNEW bare or non-POSIX sites (route copy through String(localized:), see docs/LOCALIZATION.md):')
        print('\n'.join(bad))
        sys.exit(1)
    print('OK: no new sites beyond the baseline.')


if __name__ == '__main__':
    main()
