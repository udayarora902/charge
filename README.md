<p align="center">
  <img src="assets/banner.svg" alt="Charge: free, open-source battery charge limiter for Apple Silicon MacBooks" width="100%">
</p>

<p align="center">
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-4ADE80?style=flat-square" alt="MIT license"></a>
  <img src="https://img.shields.io/badge/macOS-13%2B-E9ECEE?style=flat-square&logo=apple&logoColor=white" alt="macOS 13 or later">
  <img src="https://img.shields.io/badge/Apple%20Silicon-native-E9ECEE?style=flat-square" alt="Apple Silicon">
  <img src="https://img.shields.io/badge/Swift%20%2B%20C-menu%20bar%20app-F05138?style=flat-square&logo=swift&logoColor=white" alt="Swift and C">
  <img src="https://img.shields.io/badge/idle-~10%20MB%20RAM%20%C2%B7%200%25%20CPU-7DD3FC?style=flat-square" alt="about 10 MB RAM and 0% CPU when idle">
</p>

<p align="center">
  <b>Keep your MacBook's battery healthy by not charging it to 100% all day.</b><br>
  A free, open-source battery charge limiter that lives in your menu bar.
</p>

<p align="center">
  <a href="#setup">Install</a> · <a href="#features">Features</a> · <a href="#usage">Usage</a> · <a href="#why-it-works-this-way-macos-27-firmware">How it works</a> · <a href="#troubleshooting">Troubleshooting</a>
</p>

<p align="center">
  <img src="assets/demo.gif" alt="Demo: clicking the Charge menu bar icon, setting the charge limit to 80%, the Mac using battery down to 80%, then holding there" width="100%">
</p>

## The problem it solves
Lithium-ion batteries wear fastest when they sit at 100% and run warm, which is exactly what happens to a MacBook that lives on its charger. macOS's Optimized Battery Charging only guesses your routine, and recent firmware removed the SMC keys that older charge limiters relied on, so many of them quietly stopped working. Popular options that still work keep their advanced features behind a paid upgrade.

Charge is a free, open-source alternative to tools like AlDente that works on current Apple Silicon firmware:
- **Holds your battery at a limit** (80 to 100%) using macOS's own charge limit. No root needed, and it keeps working during sleep and when Charge isn't running.
- **Goes further with an optional, locked-down helper:** limits down to 50%, discharging to the limit while plugged in, heat protection, calibration and MagSafe light control.
- **Fails safe.** The charger is only ever cut on short leases, so a crash or sleep can never leave your Mac unable to charge.
- **Stays out of the way:** about 10 MB of RAM and 0% CPU when idle. The helper only runs when it's needed.

> Charge uses private macOS APIs and SMC keys. It was built and measured on the macOS 27 firmware described below. Use it at your own risk.

## Requirements
- An Apple Silicon MacBook. The notes below describe the macOS 27 firmware this was built and measured on.
- macOS 13 or later to launch the app (`LSMinimumSystemVersion` in the bundle). The charge limit itself uses macOS's own Manual Charge Limit through the private `PowerUI` framework; if your macOS doesn't have it, the menu says *Couldn't set macOS charge limit*.
- Xcode Command Line Tools (`clang`, `swiftc`, `strip`, `codesign`): `xcode-select --install`.
- An admin password, only if you install the optional helper (features marked ★).

## Setup
```bash
./build.sh                  # builds Charge.app (113 KB) and the helper (34 KB)
open Charge.app             # battery icon + % in the menu bar
sudo ./install-helper.sh    # optional: needed for the features marked ★
```
To remove the helper: `sudo ./install-helper.sh --uninstall`

### Install in detail
1. **Build.** `./build.sh` compiles `shim.m`, links it into the Swift app, builds the root helper, writes `Info.plist`, ad-hoc signs both binaries, and copies the helper, `install-helper.sh` and `Charge.icns` into `Charge.app/Contents/Resources`. It deletes and recreates `Charge.app` and `build/` on every run.
2. **Run.** `open Charge.app`. There is no Dock icon (`LSUIElement`); everything is in the menu bar.
3. **Helper (optional).** Either choose **Enable extra features… (admin password)** in the menu, or run `sudo ./install-helper.sh` from your own account (not a root shell; it needs `SUDO_UID`). Both install:
   - `/Library/PrivilegedHelperTools/local.charge.helper`, the helper binary (root:wheel, 755)
   - `/Library/LaunchDaemons/local.charge.helper.plist`, a launchd job with socket activation
   - `/var/run/local.charge.helper.sock`, the socket, created by launchd

   The helper obeys only the user id it was installed for (plus root).

## Features
| Feature | How |
|---|---|
| Charge limit 80 / 85 / 90 / 95 / 100% | macOS's own Manual Charge Limit (private `PowerUI` API). It holds the level on AC without draining the battery. It needs no root, and it keeps working during sleep and when Charge isn't running. |
| ★ Limits 50 / 60 / 70 / 75% | macOS's limit at 80%, plus sailing: the charger is cut at your limit and comes back once the battery drops by the sailing range (3, 5 or 10%). |
| ★ Discharge down to the limit | When plugged in and above the limit, the Mac runs on battery until it reaches the limit. |
| Top up to 100% | A one-off full charge. It ends when you unplug. |
| ★ Heat protection | Pauses charging when the battery is above 35 or 40 °C, with 2 °C of hysteresis. |
| ★ Calibration | Charges to 100%, holds for 1 hour, discharges to 15%, then charges back to 100%. Its progress is saved and survives restarts. |
| ★ MagSafe light | Automatic / Off / Green / Orange |
| ★ Low Power Mode | Off / Only on Battery / Always, set with `pmset` through the helper. Needs the helper version bundled with this app. |
| Keep awake | Prevents idle sleep while discharging or calibrating, so a job isn't left half-done. |
| Live info | Charger, system and battery watts; battery health (the same Maximum Capacity figure System Settings shows); cycle count; temperature. These update every 2 s, but only while the menu is open. |
| CLI / Shortcuts | `Charge.app/Contents/MacOS/Charge status \| limit 85 \| topup \| calibrate \| login on\|off` |
| Start at login | Toggle in the menu |
| Menu bar icon | Built-in mascot whose body fills with the charge level (antenna lights up while charging, orange above the limit), or any picture you choose (`Menu bar icon → Choose image…`) |

## Usage

### Menu
The top of the menu shows the charge %, a status line, a bar with your limit marked, power flow (charger, system, battery watts) and health · cycles · temperature. Below it:

| Item | What it does |
|---|---|
| Charge limit | 50 / 60 / 70 / 75% ★ or 80 / 85 / 90 / 95 / 100% (no limit) |
| Sailing range | 3 / 5 / 10%. Shown only when the limit is below 80%. |
| Charge to Full Now (until unplugged) | The top-up. Lifts the limit to 100% until you unplug or untick it. |
| Heat protection | Off / Above 35 °C ★ / Above 40 °C ★ |
| MagSafe light | Automatic / Off ★ / Green ★ / Orange ★. Charge re-applies your choice when macOS resets the light. |
| Calibrate battery (100 → 15 → 100%) ★ | Starts calibration; the item becomes **Stop calibration** while it runs. |
| Low Power Mode ★ | Off / Only on Battery / Always. Needs the current helper. |
| Enable extra features… / Update helper… | Installs or updates the helper with the macOS admin password dialog. Shown only when the helper is missing or differs from the bundled one. |
| Battery Settings… | Opens System Settings → Battery. |
| Keep awake while discharging/calibrating | On by default. |
| Show percentage | The % text next to the icon. |
| Menu bar icon | Built-in mascot, or Choose image… (PNG, JPEG, HEIC, TIFF, GIF). The picture is copied into the settings folder. |
| Start at login | Registers Charge.app as a login item. |
| Quit | Turns the charger back on and hands the MagSafe light back to macOS. macOS's own charge limit stays set on purpose. |

### Command line
Use the executable inside the bundle:
```bash
C=./Charge.app/Contents/MacOS/Charge
$C status          # prints charge, charging, plugged, limit, health, cycles, temperature, helper reachable
$C login on        # start at login (off to disable)
$C limit 85        # set the limit (20-100; limits below 80 need the helper)
$C topup           # one-off charge to 100% until unplugged
$C calibrate       # start a calibration
```
`status` and `login` run on their own. `limit`, `topup` and `calibrate` are sent to the running app, so Charge must be open for them to do anything. In Shortcuts, call the same commands from a **Run Shell Script** action.

## Configuration
Settings are stored in `~/Library/Application Support/Charge/config.json`. The menu writes this file on every change and the app reads it only at launch, so quit Charge before editing it by hand. Missing keys fall back to the defaults.

| Key | Default | Meaning |
|---|---|---|
| `limit` | `80` | Charge limit in %. |
| `sailing` | `5` | How far below a sub-80% limit the battery may drop before charging resumes. |
| `heatLimit` | `0` | Pause charging above this temperature in °C; `0` is off. |
| `magsafe` | `0` | MagSafe light: `0` automatic, `1` off, `3` green, `4` orange. |
| `preventSleep` | `true` | Keep the Mac awake while discharging or calibrating. |
| `showPercent` | `true` | Show the % next to the menu bar icon. |
| `iconPath` | `""` | Custom menu bar picture; empty means the built-in mascot. |
| `calibration` | `0` | Calibration phase, saved so it survives restarts: `0` off, `1` charging to 100%, `2` holding, `3` discharging to 15%, `4` recharging. |
| `calibrationHoldUntil` | `0` | Unix time when the 1-hour hold at 100% ends. |

A custom menu bar picture is copied to the same folder as `icon.<ext>`.

## Updating
```bash
git pull
# quit Charge first: build.sh deletes and recreates Charge.app
./build.sh
open Charge.app
```
If the rebuilt app bundles a helper that differs from the installed one, the menu shows **Update helper… (admin password)**. Running `sudo ./install-helper.sh` again does the same: it unloads the old helper before installing the new one.

## Uninstall
1. Turn off macOS's charge limit if you don't want to keep it: set the limit to 100% in Charge (or run `Charge limit 100` while the app is open), or use System Settings → Battery. It stays set after Charge quits.
2. Turn off **Start at login** in the menu, or run `./Charge.app/Contents/MacOS/Charge login off`.
3. Quit Charge.
4. Remove the helper: `sudo ./install-helper.sh --uninstall`. This unloads the launchd job and deletes the binary, the plist and the socket.
5. Delete `Charge.app` (and `build/`) and the settings folder: `rm -rf ~/Library/Application\ Support/Charge`.

## Project structure
| File | Purpose |
|---|---|
| `Charge.swift` | The menu bar app: settings, battery readings, charging policy, menu, CLI. |
| `shim.m`, `shim.h` | Objective-C/C bridge used by the Swift app: macOS's charge limit (private `PowerUI`), SMC sensor reads, and the client side of the helper socket. |
| `smc.h` | Minimal AppleSMC read/write interface shared by the app (reads) and the helper (writes). |
| `helper.c` | The root helper (`local.charge.helper`). Writes only the SMC keys `CHIE` (charger) and `ACLC` (MagSafe light) and runs `pmset` for Low Power Mode. |
| `build.sh` | Builds and ad-hoc signs `Charge.app` and the helper. |
| `install-helper.sh` | Installs, updates or (`--uninstall`) removes the helper and its launchd job. Also bundled inside the app for the menu's installer. |
| `icon.swift` | Draws the app icon PNGs into `build/Charge.iconset`; convert with `iconutil -c icns build/Charge.iconset -o Charge.icns`. Not run by `build.sh`. |
| `Charge.icns` | The app icon, copied into the bundle by `build.sh`. |

## Why it works this way (macOS 27 firmware)
Apple removed the SMC keys that charge limiters used to stop charging (`CHTE`, `CH0B`, `CH0C`). Their replacements are locked to Apple's own processes, even for root. That leaves two levers:
1. **macOS's own charge limit**, which accepts only 80 to 100% in steps of 5. It's the best option because it holds the charge without draining the battery, so Charge uses it whenever it can.
2. **Cutting the charger** (SMC `CHIE`): the battery then powers the Mac. The root helper uses this for everything below 80%, and for discharging, heat protection and calibration.

Measured on this Mac: when the battery is above the limit and the charger is connected, macOS itself runs the Mac from the battery (the charger supplies about 0 W) until the battery is back at the limit, then holds it there. So for limits of 80 to 100%, discharging down to the limit works without the helper.

For limits below 80% this means the battery drifts between your limit and a few percent below it, and while the Mac sleeps it can charge up to 80%. Every limiter on this firmware has the same constraint.

## Built to stay out of the way
- **App:** about 10 MB of RAM and 0% CPU when idle. It's event-driven by battery notifications from IOKit; the only timers run while the menu is open, during a calibration hold, while the charger is held off, or while a fixed MagSafe light colour is chosen.
- **Helper:** launchd starts it on demand (socket activation), and it exits 10 s after its last command (while it is holding the charger off, it stays until the lease ends). Most of the time it isn't running at all.
- **Safety:** the charger is only cut for 5-minute leases that the app renews every 2 minutes. If the app crashes, quits or the Mac goes to sleep, the charger comes back on its own. The helper also restores the charger whenever it exits.
- **Locked-down helper:** it accepts five fixed commands (`adapter off <s>`, `adapter on`, `led <n>`, `lowpower <ac> <battery>`, `ping`), and only from the user who installed it. It can't write arbitrary SMC keys.
- `MallocSpaceEfficient` in `LSEnvironment` cuts startup fragmentation: 24 MB down to 10 MB.

## Troubleshooting
- **★ items are greyed out / "Greyed-out features need a one-time setup".** The helper isn't installed. Use **Enable extra features…** or `sudo ./install-helper.sh`.
- **Only Low Power Mode is greyed out.** The installed helper differs from the one in this build. Use **Update helper…**.
- **Status says "Needs the helper (sudo ./install-helper.sh)".** Charge wanted to cut the charger but the helper didn't answer. `Charge status` shows `helper=true/false`. The helper only obeys the account it was installed from, so reinstall it from your own account if needed.
- **"Run with sudo" / "Run via sudo from your user account".** `install-helper.sh` must run as root but be started from your user (`sudo ./install-helper.sh`), not from a root shell.
- **"Setup failed" after Enable extra features….** The alert shows the installer's error message. Cancelling the password dialog is not an error.
- **"Couldn't set macOS charge limit".** macOS rejected the change or the private `PowerUI` API isn't available on this system.
- **Battery above a sub-80% limit after sleep.** Expected on this firmware: during sleep only macOS's 80% limit applies (see above).
- **CLI `limit` / `topup` / `calibrate` do nothing.** The app must be running; these commands are forwarded to it.
- **Health looks slightly off right after launch.** The Maximum Capacity figure is read from `system_profiler` in the background (at most once a day); until it arrives, Charge shows an estimate from the battery's raw capacity.

## Contributing
Issues and pull requests are welcome. If something misbehaves on your Mac, open an issue with the output of `Charge.app/Contents/MacOS/Charge status`, your Mac model and your macOS version.

## Disclaimer and trademarks
Charge relies on undocumented macOS interfaces that Apple can change at any time. It is provided as is, without warranty of any kind (see [LICENSE](LICENSE)).

Apple, Mac, MacBook, macOS and MagSafe are trademarks of Apple Inc. AlDente is a trademark of its respective owner. Charge is an independent project. It is not affiliated with, endorsed by or sponsored by Apple or by the makers of any product named here. Other product names appear only to describe what Charge can be used instead of.

## License
[MIT](LICENSE) © 2026 Uday Arora
