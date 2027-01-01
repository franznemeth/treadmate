# Treadmate

A small native macOS app to control a Bluetooth walking pad (under-desk treadmill) from your Mac and report every walking session to [Dynatrace](https://www.dynatrace.com/) as a business event.

- Start, pause/resume and change speed in 0.1 km/h steps (buttons or keyboard)
- Live speed, time, distance, steps, calories and heart rate (whatever the pad reports)
- Sessions behave like on the pad: stopping pauses, standby / power off / a pause timeout ends the session
- Picks up a walk that was already running when the app connected, and follows speed changes made with the remote
- Finished sessions are queued on disk and uploaded to Dynatrace; nothing is lost when offline, and a session can be discarded before it is sent

Tested with a Gymstick walking pad that identifies as **KingSmith `KS-HD-Z1E`** (FTMS). Other KingSmith / WalkingPad models and most treadmills that implement the Bluetooth **Fitness Machine Service (FTMS)** should work.

> Not affiliated with KingSmith, WalkingPad, Gymstick or Dynatrace. Use at your own risk and keep the pad's own stop button or remote within reach.

## Install

Download `Treadmate-vX.Y.Z.zip` from [Releases](https://github.com/franznemeth/treadmate/releases/latest), unzip it and move `Treadmate.app` to `/Applications`. It runs on Apple Silicon and Intel Macs with macOS 15 or later.

The app is ad-hoc signed, not notarized by Apple, so macOS blocks the first launch. Either

- open it once, then go to **System Settings → Privacy & Security** and click **Open Anyway**, or
- remove the quarantine flag: `xattr -dr com.apple.quarantine /Applications/Treadmate.app`

Or build it yourself (below).

## Requirements (to build)

- macOS 15 or later, with Bluetooth LE
- Swift 6.2+ toolchain: Xcode, or just the Command Line Tools (`xcode-select --install`)

## Build and run

```sh
./bundle.sh                      # builds build/Treadmate.app (release, ad-hoc signed)
open build/Treadmate.app
cp -R build/Treadmate.app /Applications/   # optional
```

macOS asks for Bluetooth permission on first launch. The `.app` bundle is required: macOS terminates apps that use Bluetooth without an `NSBluetoothAlwaysUsageDescription`, so `swift run Treadmate` alone does not work.

Because the build is ad-hoc signed, macOS may ask again for Bluetooth and Keychain access after each rebuild.

## Usage

1. Turn on the pad and close the vendor's phone app: a pad accepts only one Bluetooth connection.
2. Pick your pad from the list. Only devices that look like a pad are shown; tick **Show all devices** if yours is missing.
   The app remembers the pad and reconnects automatically whenever it is turned on. **Forget this pad** picks another one.
3. Control it:

| Action | Button | Key |
| --- | --- | --- |
| Start / resume | Start / Resume | Space |
| Pause | Stop | Space |
| Faster / slower | + / − | ↑ / ↓ |
| End the paused session (then Send now or Discard) | End session | |

Treadmate also lives in the **menu bar**: it shows the current speed while you walk (a walking figure otherwise), and its menu has Start/Resume, Stop, Faster/Slower, End session, Send now / Discard for a finished session, Open Treadmate and Settings. Closing the window keeps the app running there; use **Quit Treadmate** in that menu to exit.

The **target** shows the speed the pad is set to. It follows the pad, so changes made with the remote are picked up; after you press + / − it waits until the pad has ramped to your speed.

### Sessions

A session mirrors what the pad does:

- **Stop** (in the app, on the remote or on the pad) **pauses** the session. Resume continues it.
- The session **ends** when you press **End session**, when the pad goes to standby, is turned off (connection lost), or has been paused longer than the pause timeout (Settings, default 10 min). Set the timeout to your pad's standby time to match it exactly.
- Time, distance, steps and calories come from the pad's own counters, so a walk that started before the app connected is reported in full, and duration excludes pauses.
- Sessions with less than 30 s of walking are dropped.

A finished session is listed at the bottom of the window for 2 minutes. **Discard** throws it away, **Send now** uploads it immediately; otherwise it is uploaded automatically.

## Dynatrace setup

1. In Dynatrace **Account Management → Identity & access management → Platform tokens**, create a platform token (`dt0s16.…`) with the scope **`openpipeline:bizevents:ingest`**. Your user needs that permission too, since platform tokens inherit it. Older classic access tokens (`dt0c01.…`, scope `bizevents.ingest`) still work.
2. In the app open **Settings** (⌘,) and enter
   - **Tenant URL**, e.g. `https://abc12345.live.dynatrace.com` (SaaS) or `https://{your-domain}/e/{environment-id}` (Managed). Must be `https://`.
   - **API token**, then click **Save**.

Each session is sent to `POST {tenant}/api/v2/bizevents/ingest` as one business event:

```json
{
  "event.type": "walkingpad.session",
  "event.provider": "treadmate",
  "timestamp": "2026-12-26T21:35:00Z",
  "session.id": "KS-HD-Z1E-1798318500",
  "session.start": "2026-12-26T20:55:00Z",
  "session.end": "2026-12-26T21:35:00Z",
  "duration_s": 2280,
  "paused_s": 120,
  "distance_km": 2.215,
  "avg_speed_kmh": 3.5,
  "max_speed_kmh": 4.2,
  "steps": 3380,
  "kcal": 155,
  "device.name": "KS-HD-Z1E",
  "protocol": "ftms"
}
```

`distance_km`, `steps`, `kcal` and `avg_heart_rate` are only included when the pad reports them.

Query them with DQL, for example:

```
fetch bizevents
| filter event.type == "walkingpad.session"
| summarize sessions = count(), km = sum(distance_km), steps = sum(steps), minutes = sum(duration_s) / 60, by: { day = bin(timestamp, 1d) }
```

### Dashboard

[`dynatrace/dashboard.json`](dynatrace/dashboard.json) is a ready-made dashboard. It shows totals (sessions, distance, steps, calories, walking time and average speed), per-day bar charts and a table of every session. It uses the dashboard's timeframe picker, which defaults to the last 30 days.

Import it with either:

- **The UI:** open the **Dashboards** app, click **Upload** and choose `dynatrace/dashboard.json`.
- **[dtctl](https://github.com/dynatrace-oss/dtctl):** run `dtctl create dashboard -f dynatrace/dashboard.json`. After editing the file, run `dtctl apply -f dynatrace/dashboard.json --id <dashboard-id>` to update the existing dashboard in place.

Your user needs permission to read business events (`storage:bizevents:read`). The tiles stay empty until the first session has been uploaded.

## Where data is stored

| What | Where |
| --- | --- |
| API token | macOS Keychain, generic password `walkingpad.dynatrace` (`security find-generic-password -s walkingpad.dynatrace -w`) |
| Tenant URL, settings, remembered pad | `~/Library/Preferences/local.walkingpad.plist` |
| Sessions not yet uploaded | `~/Library/Application Support/WalkingPad/outbox/*.json` |

The identifiers above still use the project's original name (`walkingpad`) so existing installs keep their settings.

A session file is deleted only after Dynatrace accepted it (HTTP 2xx). Failed uploads are retried on launch, after the next session, or with **Send now**.

## Supported protocols

The app checks the pad's services after connecting and uses:

- **KingSmith protocol** (service `FE00`), used by older WalkingPad models (A1, R1, C2, …). Command format as documented by [ph4-walkingpad](https://github.com/ph4r05/ph4-walkingpad). Preferred when a pad offers both.
- **FTMS** (service `1826`): Treadmill Data (`2ACD`) for stats, Fitness Machine Control Point (`2AD9`) for control. KingSmith's FTMS pads also send a step counter in treadmill-data flag bit 13, which is not part of the FTMS spec; the app reads it.

Not every KingSmith model is verified. The KingSmith-protocol path follows ph4-walkingpad but has not been tested on hardware by this project.

## Troubleshooting

The app logs every Bluetooth command and every change in the pad's data to the unified log:

```sh
log stream --predicate 'subsystem == "local.walkingpad"'                # live
log show --predicate 'subsystem == "local.walkingpad"' --last 10m        # recent
```

(In zsh, use `/usr/bin/log` if `log` is shadowed by a shell builtin.)

| Symptom | Likely cause |
| --- | --- |
| Pad not in the list | Phone app still connected, pad off, or name not recognised: tick *Show all devices* |
| "has no KingSmith or FTMS service" | The pad uses a proprietary protocol; capture the vendor app's traffic (Android HCI snoop log) and open an issue |
| Buttons do nothing, log shows `rx 2AD9: 80 xx 05` | Pad refuses control ("control not permitted"); another app may hold control |
| Uploads fail | Check the status line: `HTTP 401/403` = token or scope, `HTTP 404` = wrong tenant URL |
| Session never ends while paused | Pad does not report standby: lower the pause timeout in Settings |

## Development

```
Sources/
  PadCore/PadCore.swift        protocol encoding/parsing, session recording, Dynatrace payload (no UI, no Bluetooth)
  Treadmate/Pad.swift          CoreBluetooth connection, command queue, FTMS control handling
  Treadmate/Dynatrace.swift    outbox (disk queue), upload, Keychain
  Treadmate/App.swift          SwiftUI window and settings
  padcheck/main.swift          self-check for PadCore
bundle.sh                      builds and signs build/Treadmate.app
```

Run the checks (parsers against real packets, session pause/resume/timeout logic):

```sh
swift run padcheck
```

The checks are a plain executable instead of Swift Testing because the Command Line Tools ship without the testing macro plugin; this keeps the project buildable without Xcode. For the same reason the UI avoids the `@State` macro.

### Releasing

Push a version tag; the [release workflow](.github/workflows/release.yml) runs the checks, builds a universal app and publishes it as a GitHub Release:

```sh
git tag v1.1.0 && git push origin v1.1.0
```

`bundle.sh` takes `VERSION` and `ARCHS` from the environment, e.g. `VERSION=1.1.0 ARCHS="--arch arm64 --arch x86_64" ./bundle.sh`.

Commands to the pad are sent at most every 0.7 s from a single queue (KingSmith pads drop commands sent closer together). Rapid speed taps are coalesced into one command.

## License

[MIT](LICENSE)
