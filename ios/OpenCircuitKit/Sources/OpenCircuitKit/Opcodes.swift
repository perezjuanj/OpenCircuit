// RingConn command/response opcodes — ported from desktop/opencircuit/ble.py.
// All 🟢 confirmed from the FR02.018 capture (docs/PROTOCOL.md §4) unless noted.

import Foundation

public enum Opcode {
    /// Live-sample poll / keepalive → response 0x15. The app's `95 00 95`.
    public static let poll: UInt8 = 0x95
    /// Fetch next history record header → response 0x87.
    public static let fetchRecord: UInt8 = 0x07
    /// Bulk-transfer page ACK / continue → responses 0x47 and 0x4C.
    public static let page47: UInt8 = 0xC7
    public static let page4C: UInt8 = 0xCC

    // Session setup / metadata (roles partly 🟡 — see PROTOCOL.md §4).
    public static let sessionSetup: UInt8 = 0x01
    public static let syncOpen: UInt8 = 0x02
    public static let liveHRMode: UInt8 = 0x06
    public static let statusQuery: UInt8 = 0xD0

    /// OSA dense-PPG store-and-forward burst (#91, 🟢). The ring dumps the whole sleep-apnea
    /// assessment's raw PPG as a flood of `0x48` frames during the morning sync (unprompted,
    /// right after the `0xd0` fetch-ack), with NO per-frame ack. Decoded by `OSAWaveform`
    /// (mirrors `OSAWaveform.opcode`). Only present if an assessment was armed the night before.
    public static let osaPPG: UInt8 = 0x48
}

/// Exact command byte sequences, sent VERBATIM (🟢 verified live, PROTOCOL.md §3).
/// Commands are NOT XOR-checksummed — they end in a literal 0x00. Do not build
/// them with Frame.xorTrailer; that produces invalid frames the ring ignores
/// (e.g. the GB #4506 `95 00 95` is wrong — the real poll is `95 00 00`).
public enum Command {
    public static let status0: [UInt8] = [0x01, 0x00, 0x00]
    public static let status1: [UInt8] = [0x01, 0x01, 0x31, 0x82, 0x67, 0x00]
    /// The hello of the encrypted protocol (Gen 3 FR05.014, #458). Such a ring ignores `status0` and
    /// answers this with `81 00 <4 random bytes> 01 <xor>` (PROTOCOL.md §5.8.1). Used only to recognise it.
    public static let encryptedHello: [UInt8] = [0x01, 0x00, 0x01]
    /// Open the data session at cursor 0xFFFFFFFF — a far-FUTURE cursor. Believed to return an
    /// EMPTY history (the LIVE path's "skip the backlog, fast HR" open) — ⚠️ 🟡 NOT ground-truthed
    /// (§3): the official app never sends it, and whether it ADVANCES the ring's resume pointer is
    /// untested (if it does, the every-10-min auto-measure would shred the backlog). For history
    /// use `syncUpToNow` (cursor ≈ now → ring drains its backlog up to now). See §3 "Load-bearing".
    public static let syncAll: [UInt8] = [0x02, 0x00, 0xFF, 0xFF, 0xFF, 0xFF, 0x00, 0x01, 0x00]
    public static let statusQuery: [UInt8] = [0xD0, 0x00, 0x00]   // → 0x50; precedes live mode
    public static let liveHRMode: [UInt8] = [0x06, 0x01, 0x00]    // 06 01 = HR; 06 02 = SpO2
    public static let liveSpO2Mode: [UInt8] = [0x06, 0x02, 0x00]
    public static let fetch: [UInt8] = [0x07, 0x00, 0x00]
    public static let poll: [UInt8] = [0x95, 0x00, 0x00]
    public static let pageAck47: [UInt8] = [0xC7, 0x00, 0x00]
    public static let pageAck4C: [UInt8] = [0xCC, 0x00, 0x00]
    /// Continue a `0x4d` historical sport page (0x4d = 0xcd ^ 0x80).
    public static let pageAck4D: [UInt8] = [0xCD, 0x00, 0x00]
    /// Reply to the ring's unsolicited `0x11` heartbeat (ring→host `11 00 <ctr> <tok> <xor>`).
    /// The official app answers every heartbeat with a constant `91 00 00` (0x11+0x80, same
    /// +0x80 response convention as 0x47→0xC7) — it does NOT echo the counter/token. 🟢 confirmed
    /// `ppg_align_20260616` (§5.8). The ring's `0x10` telemetry streams on its own timer
    /// regardless, but we ACK promptly so an activated ring has no reason to throttle us.
    public static let heartbeatAck: [UInt8] = [0x91, 0x00, 0x00]

    // MARK: Native sport / workout mode (🟢 FR02.018, #90 — see SportFrame.swift)
    /// Enter the ring's native workout mode for `type` (0x01–0x07, see SportType). The ring then
    /// streams `0x4e` HR+steps frames (~10 s) until SportStop. `06 03 <type> 04 00` → resp `86 00 86`.
    public static func sportStart(_ type: UInt8) -> [UInt8] { [0x06, 0x03, type, 0x04, 0x00] }
    /// End the native workout mode. `06 00 00` (0x06 mode family, mode 0 = off) → resp `86 00 86`.
    public static let sportStop: [UInt8] = [0x06, 0x00, 0x00]
    /// Ack a `0x4e` sport-stream frame to keep the stream flowing (0x4e = 0xce ^ 0x80).
    public static let sportStreamAck: [UInt8] = [0xCE, 0x00, 0x00]

    // MARK: Device actions (#96) — Find My Ring locator LED
    //
    // 🟢 DEVICE-VERIFIED 2026-07-06 on FR02.018: sending `24 01 00` LIGHTS the ring. The originally
    // captured `20 01 00` (attributed to the "light up" tap by snoop timing) had NO visible LED effect
    // on-device — the snoop's screen-open-vs-tap attribution was reversed, so `24 01 00` is the LED
    // command, not a separate "search mode". Distance is measured from the CoreBluetooth link RSSI on
    // our side (see RingProximity), so no ring command is needed just to show proximity.
    /// Find My Ring — turn the locator LED on. `24 01 00` → resp `a4 00 a4`. 🟢 device-verified.
    public static let findRingLight: [UInt8] = [0x24, 0x01, 0x00]
    /// Find My Ring — turn the locator LED off. `24 00 00` (same opcode, param 0 = off). 🟡 PROBABLE
    /// (on/off convention); self-validating on-device — the LED visibly goes dark.
    public static let findRingLightOff: [UInt8] = [0x24, 0x00, 0x00]
    /// Ring airplane mode ON (drops the BLE link — the ring re-wakes only via the charging case;
    /// there is no "off" command). `08 04 00` → resp `88 00 88`.
    public static let airplaneModeOn: [UInt8] = [0x08, 0x04, 0x00]

    // MARK: Vibration motor (Gen 3) — see RingVibration.swift for the full provenance
    //
    // 🟢 CONFIRMED, 12/12 buzzes across four frames on a tester's Gen 3 (FR05.011), each result
    // reported blind by the wearer. Recovered from an HCI capture, NOT from the APK — the opcode
    // does not appear in a decompile, so don't go mining for it.
    //
    // `0b 03 <pattern> 64 00` → resp `8b 00 8b`. `[2]` selects the pattern (0x01 short-short-long,
    // 0x02 one long buzz). `[3]` is MEASURED INERT — tested at 0x64/0x32/0x0a and the wearer felt
    // no difference in strength or pattern — so it is pinned to the official app's 0x64 rather
    // than exposed as an "intensity" we know does nothing.
    //
    // ⚠️ The `8b 00 8b` reply means the frame was ACCEPTED, not that the motor ran or that anyone
    // felt it. There is no delivery receipt and no stop command.
    public static func vibrate(_ pattern: VibrationPattern) -> [UInt8] {
        [0x0B, 0x03, pattern.rawValue, RingVibration.intensityByte, 0x00]
    }

    /// Arm an overnight OSA (sleep-apnea) assessment (#91, 🟢 captured 2026-07-08). One write; the
    /// ring then records the dense `0x48` PPG through the night (persistent — survives disconnects)
    /// and dumps it store-and-forward on the morning sync. Same `05 2x` detection-control family as
    /// the `05 23` toggles. `05 22 01` = arm, `05 22 02` = stop/disarm.
    public static let osaAssessmentStart: [UInt8] = [0x05, 0x22, 0x01]
    public static let osaAssessmentStop: [UInt8]  = [0x05, 0x22, 0x02]

    /// Enable/disable ring-side automatic workout recognition (#179, 🟢 captured 2026-07-08).
    /// The official app sent `05 23 01 00` then `05 23 00 00`; both received the generic
    /// `85 00 85` acknowledgement. This is the `sendAutoSportCommand` path visible in the 4.2.1
    /// Flutter AOT snapshot, adjacent to the `BleAutoSportsRspMixin` response handler.
    public static func automaticSportRecognition(enabled: Bool) -> [UInt8] {
        [0x05, 0x23, enabled ? 0x01 : 0x00, 0x00]
    }

    /// Steps to enter live-HR mode, in the order the official app sends them (verified
    /// in the FR02.018 capture: open+drain history, then `d0 00 00` → `06 01 00` → fetch,
    /// then poll `95 00 00` for `15 00 <hr>` frames). The `d0 00 00` is REQUIRED — without
    /// it the ring never switches to HR mode. Pages from the drain are acked in the BLE
    /// layer; poll after this sequence.
    public static let liveHRStart: [[UInt8]] = [status0, status1, syncAll, fetch,
                                                statusQuery, liveHRMode, fetch]

    /// Sync-cursor epoch: seconds since 2019-12-31 12:00:00 UTC (🟢 confirmed,
    /// PROTOCOL.md §5.6 — derived from 3 capture (time,cursor) pairs to <0.34 s).
    public static let syncEpoch = 1_577_793_600

    /// History-channel selector — `byte[6]` of the `0x02` sync-open. The ring keeps at least three
    /// history channels, each with its own resume cursor. The normal vitals sync drains 0x00/0x03;
    /// workout flows also drain 0x02:
    ///   • `0x00` — sleep/overnight log (+ idle epochs). What we historically pulled.
    ///   • `0x03` — awake/all-day log: activity HR + a periodic (~10 min) daytime SpO₂ reading.
    /// Pulling only `0x00` left daytime SpO₂ stale (the #99 gap). Same 23-byte record schema on both.
    public static let syncChannelSleep: UInt8 = 0x00
    /// Store-and-forward 10-second sport history, used by manual and automatic workouts (#179).
    public static let syncChannelSport: UInt8 = 0x02
    public static let syncChannelAllDay: UInt8 = 0x03

    /// Build `02 00 <cursor BE4> <channel> 01 00` with `cursor = unixSeconds − syncEpoch` (big-endian).
    /// A plausible-recent cursor acts as a "drain up to ≈now" trigger (§3) — NOT a hard bound
    /// (records can overshoot it): the ring streams everything it hasn't handed off on `channel`,
    /// from its own internal resume point up to its current time, then self-advances that point.
    public static func syncSince(unixSeconds: Int, channel: UInt8 = syncChannelSleep) -> [UInt8] {
        // `clamping` (not `truncatingIfNeeded`): a pre-2020 clock clamps to 0, and a far-future
        // clock clamps to 0xFFFFFFFF (fails safe to the empty/skip-backlog open) instead of
        // silently WRAPPING to a small value that would look like a valid recent cursor.
        let c = UInt32(clamping: unixSeconds - syncEpoch)
        return [0x02, 0x00,
                UInt8(c >> 24), UInt8((c >> 16) & 0xFF), UInt8((c >> 8) & 0xFF), UInt8(c & 0xFF),
                channel, 0x01, 0x00]
    }

    /// Open a HISTORY sync "up to NOW" on `channel` — cursor ≈ current wall-clock (🟢 the official
    /// app's history behaviour, PROTOCOL.md §3: it opens at ≈now every sync). This triggers a drain
    /// up to the ring's current time and advances its OWN resume pointer, so there is nothing to
    /// persist on our side. Use this — NOT `syncAll` (0xFFFFFFFF, far-future, which does NOT pull
    /// history) — for sleep/vitals history. `now` is injectable for tests.
    public static func syncUpToNow(now: Date = Date(), channel: UInt8 = syncChannelSleep) -> [UInt8] {
        syncSince(unixSeconds: Int(now.timeIntervalSince1970), channel: channel)
    }

    /// Per-connection auth response: the ring challenges with `byte[2]` of its `81 00` reply, and
    /// the official app answers `01 01 <f(challenge)> 00` where `f` is a deterministic 256-entry
    /// keyed table (🟡 §5.7: e.g. `b0→31 82 67`, `86→db 2b 80`, `80→a9 a3 ef`, `52→27 7d 7f`).
    /// The ring does NOT appear to strictly enforce it (our fixed `status1` = `f(0xb0)` has worked),
    /// so this is informational until `f` is recovered from the APK. Returns the known nonce for a
    /// challenge, else nil (caller falls back to `status1`). Bytes confirmed via challenge-response
    /// correlation across 22 capture pairs; the full table needs the APK (issue #54).
    public static func authNonce(forChallenge c: UInt8) -> [UInt8]? {
        knownAuthNonces[c]
    }
    static let knownAuthNonces: [UInt8: [UInt8]] = [
        0x0f: [0x4b, 0xcc, 0xe6], 0x1f: [0x9b, 0xc9, 0x31], 0x3b: [0x4b, 0xee, 0x0c],
        0x3f: [0x67, 0x97, 0xa8], 0x49: [0x0b, 0x20, 0x6f], 0x52: [0x27, 0x7d, 0x7f],
        0x78: [0xda, 0x5d, 0x57], 0x80: [0xa9, 0xa3, 0xef], 0x81: [0x4c, 0xc4, 0xae],
        0x86: [0xdb, 0x2b, 0x80], 0x94: [0x71, 0xe9, 0x59], 0x96: [0x08, 0x60, 0xce],
        0x9d: [0x6b, 0x6e, 0x2c], 0xa3: [0x5e, 0xb6, 0x1e], 0xb0: [0x31, 0x82, 0x67],
        0xbc: [0x12, 0x52, 0xf2], 0xc2: [0x05, 0x33, 0x17], 0xc4: [0xa2, 0xf8, 0x27],
        0xcb: [0x09, 0x88, 0x9c], 0xd8: [0x9c, 0x61, 0x91], 0xda: [0xf0, 0x1e, 0x88],
        0xe3: [0x1b, 0xe9, 0x85], 0xe5: [0x52, 0x0b, 0xe1], 0xf9: [0x36, 0x09, 0xb2],
    ]   // 24/256 entries from captures (incl. 2026-06-16 login e5→52 0b e1). Full f() needs the APK.

    /// 🟢 CLOSED (#106) — there is NO one-time login/activation command. The long-suspected
    /// provisioning step never existed: a factory-fresh ring that had never been signed into the
    /// official app (Gen 3, shipped on firmware FR05.005) streamed live HR and SpO₂ to
    /// OpenCircuit out of the box. The only gate is the per-connection SM3 challenge (§5.8,
    /// `RingAuth`) plus the LE-SC "Just Works" bond CoreBluetooth negotiates locally — no cloud
    /// key, no app secret, no app-layer activate frame. The former `activate(token:)` placeholder
    /// is intentionally removed.
}

/// BLE transport handles (🟢). The ring is driven through this pair, not discrete
/// per-metric characteristics. iOS addresses by UUID, not handle — bind these via
/// `opencircuit scan` and fill the UUIDs in PROTOCOL.md before the BLE layer.
public enum Transport {
    public static let notifyHandle: UInt16 = 0x0804   // all responses + data
    public static let writeHandle: UInt16 = 0x0802    // all commands
    public static let notifyCCCD: UInt16 = 0x0805     // enable with [0x01, 0x00]

    /// Primary data service + characteristic UUIDs (🟢 confirmed by scan, FR02.018).
    /// Value handle 0x0804 (notify) / 0x0802 (write); service handle 0x0800.
    public static let dataServiceUUID = "8327ad99-2d87-4a22-a8ce-6dd7971c0437"
    public static let notifyCharUUID = "8327ad97-2d87-4a22-a8ce-6dd7971c0437"
    public static let writeCharUUID = "8327ad98-2d87-4a22-a8ce-6dd7971c0437"

    /// Advertised-name prefixes to match while scanning. Observed name is
    /// "RingConn Gen2-<MAC suffix>" (🟢); kept broad for older variants.
    public static let namePrefixes = ["RingConn", "Ring"]   // i18n: machine (advertised-name prefix)

    public static func matchesRingName(_ name: String) -> Bool {
        namePrefixes.contains { name.hasPrefix($0) }
    }
}
