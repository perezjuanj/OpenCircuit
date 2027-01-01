# RingConn official-app local DB — decrypted (format reference + ground truth)

**What this is.** The official Android app (`com.gdjztech.ringconn` 4.7.0) keeps all
synced metrics in a **client-side encrypted SQLite** DB. On a rooted phone we captured the
cipher key and decrypted it offline, so its tables are a **format reference** for
OpenCircuit's parser and a **local ground-truth** source (RingConn's own computed sleep
hypnogram, HR/HRV/SpO2 history), with no cloud/mitmproxy.

> ⚠️ **iOS limit:** this is the *Android* app's DB. On iOS the official app is sandboxed, so
> OpenCircuit (the product) **cannot** read it. This is an analysis/validation asset and an
> Android-side export path, **not** a shipping data path for the iOS app. The standalone iOS
> product still needs the BLE protocol (`field12` crack, `PROTOCOL.md §5.8.1`).

## Decrypting it (reproducible)

- File: `data/data/com.gdjztech.ringconn/databases/ring_conn.db.encrypted/ring_conn.db`
  (+ `-wal`, `-shm`), opened by the app via **`libsqlite3mc.so`** (SQLite3 Multiple Ciphers
  2.3.3 / SQLite 3.53.0).
- Cipher: **chacha20**, raw 256-bit key (no KDF) applied as `PRAGMA key = "x'…64hex…'"`.
- The key is stored in `FlutterSecureStorage` (`rc.secure.dbCipherKey.v1`), Android-Keystore
  wrapped → not decryptable offline. It is passed to `sqlite3_key_v2` **once at startup**;
  we captured it live by **racing a launch→attach** with Frida on `sqlite3_key_v2`
  (`PRAGMA key = "x'…'"`), the same race pattern as any startup-only secret.
- Open offline: build the sqlite3mc amalgamation shell (`shell3mc_amalgamation.c` +
  `sqlite3mc_amalgamation.c`), then `PRAGMA key="x'…'"; PRAGMA cipher='chacha20';` (chacha20
  is also the compiled default, so `PRAGMA key` alone works).

## Shape

104 tables, **all health/profile** — there is **no device-secret/key table** anywhere
(`UserInfo` is profile-only; `CmdTrafficModel` is command-traffic stats). This independently
confirms the FR05.014 BLE secret is **not** persisted → locally derived (`PROTOCOL.md §5.8.1`).

Timestamps are `utc`/`utcTs` (epoch **seconds**); per-user `uid`; most tables `WITHOUT ROWID`.

### Key tables (this capture's row counts)

| Table | rows | Holds |
|---|---|---|
| `HistoryHrSyncInfo` | 6352 | **per-sample HR/HRV series**: `utcTs`, `pr` (pulse rate), `hrv`, `resprate`, `mov`, `actiCount`, `rawHr`, `rawHrv`, `measureResult`, `confidence`, `type` |
| `HistorySpo2SyncInfo` | 6352 | per-sample **SpO₂**: `utcTs`, `spo2`, `rawSpo2`, `measureResult` |
| `StepsInfo` | 1068 | **steps/distance** per `utcTs`: `steps`, `distance` |
| `SleepSyncModel` | 11 | per-night sleep; **`sleepPhases` TEXT = RingConn's computed hypnogram** (the ground-truth `RUNBOOK_SLEEP_GROUNDTRUTH.md` wanted via mitmproxy — here offline). Plus `bedtimeStart/End`, `sleepStart/End` (+`…Edit`), phase durations/ratios, per-phase HR, `hrvAvg/Min/Max`, `spo2*`, `rr*`, `tempBenchmark/Offset`, `tsList36hrhrvs` BLOB |
| `SleepSummaryModel` | 11 | night rollups: `sleepScore`, `efficiency`, deep/light/rem/awake durations, HR/HRV/SpO₂/RR avg·min·max, `restingHr`, `tempBenchmark/Offset` |
| `DailyModel` | 11 | **daily rollups** (one row per day): steps, distance, calories, sleep phase lengths, HR/HRV min·avg·max, SpO₂, respiratory rate, stress (`stress*`), activity scores |
| `SportRecordModel` | 3 | **workouts**: `sportType`, start/end, duration, distance, `caloriesBurned`, `hrAvg/Max`, `sportHrData`/`hrChart`/`timeline` (TEXT series), zone durations |
| `PressureBalanceModel` | 12 | stress score per half-hour window (`halfHours`, `score`) |
| `OSADataModel` | 0 | sleep-apnea: `ahiValue`, `ahiCount`, `spo2Statistic` (empty here) |
| `TemperatureSyncModel` | 0 | skin temp: `celsiusDegree`, `benchmark`, `offset` (empty here) |

### Notes for OpenCircuit

- `HistoryHrSyncInfo`/`HistorySpo2SyncInfo` are the minute-level series HealthKit wants; `rawHr`
  vs `pr` and `rawHrv` vs `hrv` expose RingConn's pre/post-filter values — useful to validate
  our own staging/HRV against theirs.
- `SleepSyncModel.sleepPhases` is RingConn's hypnogram: fit `SleepStaging` to it
  (`desktop/ringconn_sleep_fit.py`) **without** a mitmproxy run — a second, offline ground truth.
- Captures hold real health data → **gitignored**; commit decoded *findings* only, never the DB
  (same rule as `desktop/captures/`).
