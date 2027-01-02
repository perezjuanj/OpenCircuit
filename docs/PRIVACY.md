# Privacy Policy — OpenCircuit

_Last updated: 2026-12-29_

OpenCircuit is an independent, **local-first** app that reads health metrics from a
compatible wearable (a RingConn Gen 2 or Gen 3 smart ring, or an Amazfit Helio Strap)
over Bluetooth and writes them into Apple Health on your device. This policy explains
what the app does and does not do with your data.

## The short version

- **OpenCircuit has no servers and no account.** Nothing you record is uploaded
  anywhere by this app. Its only network request is the optional, one-time Zepp sign-in
  for the Helio Strap's key (below), and only when you tap it.
- Your health data stays **on your device**: in the app's local storage and, if you
  authorize it, in **Apple Health**.
- We do **not** collect, sell, share, or use your data for advertising or analytics.

## What data the app handles

- **Health and fitness metrics** read from your wearable: heart rate, heart-rate
  variability, blood oxygen (SpO₂), skin temperature, respiratory rate, sleep stages,
  steps, workouts, and related activity values.
- **Apple Health data you allow it to read**, such as sleep, heart rate, and activity,
  used to show your trends and personal baselines. If you turn on background syncing
  for the Helio Strap, the app also reads your iPhone's step count, only to know when
  to sync.
- **Things you enter yourself**: profile inputs (age, height, weight, sex, goals),
  and optional period logs and headache logs. These are used only for on-device
  calculations and, if you allow it, written to Apple Health.
- **Your Helio Strap's pairing key**, which the app reads from your Zepp account when
  you sign in (see "Optional Zepp sign-in" below) or which you paste in. It is stored
  in the iOS Keychain on your device and is only ever sent to your own strap.
- **Bluetooth** is used to connect to your wearable. **Location** is used **only
  during an active workout**: to map outdoor routes, and, if you turn on "Keep
  tracking when screen is off", to keep indoor workouts recording while your phone is
  locked (no location is stored then). It is never used at any other time and routes
  are not uploaded.
- **Workouts you build and save**: their names, exercises, sets, reps, rests and any
  weights you type. They are kept in one file on your device, included in health-data
  exports you make, and never written to or read from Apple Health. The builder remembers
  the equipment and minutes you last picked. It reads today's Recovery result only to start
  at an easier effort on a low day.
- **Sets you log while following a saved workout**: for each set, the exercise, the set
  number, the reps or seconds, any weight, and the time you logged it, linked to the
  workout's start time and the device that recorded it. They are kept in one file on your
  device, included in health-data exports you make, and never written to or read from
  Apple Health (the workout itself, with its time, heart rate and calories, goes to Apple
  Health as before). Deleting the workout in the app's workout history deletes its sets.
- **A rest timer notification** (if you allow notifications): while you follow a saved
  workout, one local notification is scheduled for the end of each rest. It holds the next
  exercise's name and set, stays on your device, and is cancelled when the rest is skipped
  or the workout ends.
- **Notifications** (if you allow them) are scheduled on your device for the health
  alerts and reminders you turn on.
- **Alarms** (iOS 26+, if you allow them) are scheduled on your device via AlarmKit
  only when you turn on the RingConn Gen 3 wake-up alarm in **Alarm** or **Both**
  mode (including the optional smart wake follow-up alarm). Nothing leaves your phone.

## Optional Zepp sign-in (Helio Strap only)

If you tap **Get the key from my Zepp account** in the strap's setup, the app sends the
email and password you type **directly from your device to Zepp's servers** over HTTPS,
once, to read your strap's pairing key from your own Zepp account's device list. It then
signs out of Zepp. Your email and password are **not stored or logged** by the app, and no
health data is sent. They never reach OpenCircuit or anyone other than Zepp, whose own
privacy policy covers how Zepp handles that sign-in. If you don't use the button, the app
never contacts Zepp.

## On-device summaries (Apple Intelligence)

On an iPhone with Apple Intelligence turned on (iOS 26 or later), OpenCircuit can use
Apple's **on-device** language model to put your numbers into words:

- **Today:** the sentence at the top of the Today tab is rewritten from the same numbers it
  already uses (readiness, last night's sleep against your recent nights, and whether HRV,
  resting heart rate and skin temperature are above, within or below your usual). The last
  sentence is kept on your device so it shows straight away next time.
- **Sleep:** **Summarize this night** on the Sleep card writes a short recap of that night
  when you tap it. It is not stored.
- **Your week:** the card at the top of Trends (and on Today on the first day of your
  week) compares your last full week with the one before. Every number, comparison and
  suggestion for next week is worked out by the app from your stored data; the model only
  rewords them, and the app's own sentences show whenever it doesn't. The last accepted
  wording is kept on your device, next to the numbers it was written from, so it shows
  straight away until those numbers change.

- **Workout requests:** the optional text box on the "My workouts" card reads a message you
  type, such as "40 minutes with dumbbells, skip my knee", into the builder's buttons. The
  message is not stored, logged or included in exports or diagnostics; only the buttons it
  filled are used.

The model runs **on your iPhone**: nothing is sent to OpenCircuit, Apple, or anyone else.
The app never uses Apple's server-side (Private Cloud Compute) model. With Apple
Intelligence off, the app shows its own fixed sentence instead. These summaries describe
your numbers. They are not medical advice.

## Where the data goes

- Stored locally on your device in the app's database. Like any app data, it is
  included in your own device backups (iCloud or computer) under your Apple ID.
- Written to **Apple Health** only after you explicitly grant permission. Data in
  Apple Health is governed by Apple's privacy protections and your Health settings.
- Exported **by you** only: health-data exports (CSV/JSON) and the optional
  diagnostics file (device and sync details, which can include health readings, used
  for troubleshooting) are created only when you ask, and saved where you choose or
  shared through the iOS share sheet. The diagnostics file also includes any crash
  reports and app-exit counts that iOS gave the app (MetricKit): the app version, the
  iOS version, the kind of crash and the code location. iOS's short reason for the
  crash is kept only up to the first file path it names, and the message of an
  exception is never kept. The app keeps the last 30 days of these on your device and never
  sends them anywhere itself. Files the app saves in its Documents folder are
  visible to you in the Files app. Once you share a file, it is outside the app's
  control.

## What we do **not** do

- No analytics, tracking, advertising, or third-party data SDKs.
- No transmission of your health data to OpenCircuit or any third party.
- No OpenCircuit account. The only sign-in is the optional one to your own Zepp account
  described above.
- No use of HealthKit data for advertising, marketing, or data mining, and no
  storage of HealthKit data in iCloud by the app.

## Your control

- Revoke Apple Health access anytime in **Settings ▸ Health ▸ Data Access &
  Devices**, or in the Health app.
- Turn off Bluetooth, Location, or Notifications access anytime in **Settings ▸
  OpenCircuit**.
- Delete the app to remove its local data. iOS keeps Keychain items after an app is
  deleted, so to remove your Helio Strap key too, tap **Forget Key** in the strap's setup
  screen (Device Info ▸ Replace or forget the key) before deleting the app. Data already
  written to Apple Health is managed in the Health app.

## Not a medical device

OpenCircuit is **not a medical device** and does not provide medical advice or
diagnosis. Readings are derived from consumer wearable sensors and may be inaccurate.
Features marked experimental are wellness estimates only. Consult a qualified
professional for health concerns.

## Not affiliated with RingConn or Zepp

OpenCircuit is an independent interoperability project. It is **not affiliated with,
authorized, or endorsed by** RingConn, JZ_Tech, Zepp Health, or Amazfit. "RingConn",
"Amazfit", and "Helio" are trademarks of their respective owners.

## Children

OpenCircuit is not directed at children under 13 and does not knowingly handle their
data beyond what is stored on the user's own device.

## Changes

If this policy changes, the updated version is published at this address with a new
"Last updated" date.

## Contact

Questions: open an issue at the project's GitHub repository,
<https://github.com/perezjuanj/OpenCircuit/issues>.
