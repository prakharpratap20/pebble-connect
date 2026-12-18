# Pebble Connect

A native macOS app (SwiftUI + CoreBluetooth) for the **Pebble Qore** fitness band (model PFB94),
which speaks the "QC Wireless" BLE protocol. It works without the phone app.

## Features
- Connects automatically to the band at launch and stays connected (reconnects after sleep / out of range)
- Live heart rate (estimated from beat-to-beat intervals), steps, distance, calories, battery
- Battery percentage with two decimals, estimated from the observed drain/charge rate
- Downloads the band's stored history every 10 minutes: steps (15-min slots), heart-rate log,
  hourly SpO2 and sleep — saved to a local SQLite database
- 7-day history charts, all on one screen
- Sets the band's time and heart-rate logging interval (5 min) on every connect
- Keeps the Mac from idle-sleeping while the band is connected and the Mac is plugged in, so live heart rate continues overnight (on battery it sleeps as usual)
- Move reminders: a macOS notification after 60 minutes without steps while the band is worn
  (not between 11 PM and 7 AM), toggled from the header
- Opens at login

## Build
Requires Xcode command-line tools (Swift 6, macOS 14+).

```sh
./build.sh              # builds, installs to ~/Applications and launches
./build.sh --no-install # build only, into build/
```

## Local files (not in the repo)
| Path | Contents |
|---|---|
| `data/history.sqlite` | Downloaded and live health data |
| `logs/latest.log` | Session log |
| `control/commands.txt` | Command inbox for scripting the app (see `Sources/CommandInbox.swift`) |

## Protocol notes
16-byte packets `[cmd, 14 payload bytes, checksum]` on service `6E40FFF0-B5A3-F393-E0A9-E50E24DCCA9E`
(write `6E400002`, notify `6E400003`); "big data" (SpO2 `0x2A`, sleep `0x27`) on service
`DE5BF728-D711-4E47-AF26-65E3012A5DC7`. See `Sources/QCProtocol.swift` and `Sources/HistorySync.swift`.
The sleep format is not yet verified on this band.
