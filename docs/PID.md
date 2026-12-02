# Project Initiation Document (PID): VibeCharge

> **PID** here means *Project Initiation Document*: the PRINCE2-style document that defines a project's scope, approach, plan and risks before work starts.

| | |
|---|---|
| **Project** | VibeCharge: macOS battery charge limiter and battery-care app with a CLI for remote control |
| **Product name** | VibeCharge. The CLI binary is `vcharge` (confirmed, §13 D2). |
| **Licence model** | Free, no paid tier (§13 D1). Open-sourcing undecided; repo kept open-source-ready (§13 D6, §14). |
| **Reference product** | AlDente by AppHouseKitchen ([features](https://apphousekitchen.com/aldente-overview/features), [pricing](https://apphousekitchen.com/aldente-overview/pricing/), [FAQ](https://apphousekitchen.com/faq/)) |
| **Status** | v0.2: sponsor decisions recorded (§13) |
| **Date** | 2026-12-02 |

---

## 1. Background

Lithium-ion batteries age faster when they sit at a high state of charge, at high temperature, or both. MacBooks that stay plugged in most of the day sit at 100% for long periods. AlDente addresses this. It holds the battery at a user-chosen limit (e.g. 80%), and while plugged in the Mac runs from the adapter. Around that it adds discharge, calibration, heat protection, sleep handling, scheduling and detailed telemetry.

This project builds a functionally equivalent app under its own name and brand, with one major addition: **a first-class command-line interface**. It must work over SSH, with no GUI session, so a Mac can be checked and configured remotely, for example:

```bash
ssh studio-mac vcharge status
ssh studio-mac vcharge limit set 75
ssh studio-mac vcharge status --json | jq .state
```

## 2. Objectives

| # | Objective | Measure of success |
|---|---|---|
| O1 | Feature parity with AlDente, Free and Pro tiers (§5) | Every row in the parity matrix (§5.1) passes its acceptance test on the reference hardware (§9.3) |
| O2 | Full remote control via CLI over SSH | Every GUI-configurable setting and action has a CLI equivalent. Works with the GUI app closed, with no user logged into the GUI, and without any GUI authorization prompt. |
| O3 | Scriptable output | `--json` on every command, a stable JSON schema (versioned), and documented exit codes |
| O4 | Safety | The Mac never stays without charging or adapter power because of a crash, uninstall or bug (§8, fail-safe) |
| O5 | Shippable | Developer ID signed and notarized DMG, Homebrew cask, auto-update |

## 3. Scope

### 3.1 In scope
- Menu bar app (popover, dashboard window, settings window)
- Privileged background daemon that owns all charging control
- `vcharge` CLI
- Apple Shortcuts actions (App Intents)
- All features in §5, on Apple silicon and Intel MacBooks
- Installer, uninstaller, auto-update, debug-report generator

### 3.2 Out of scope (v1)
- iOS companion app, web dashboard, cloud sync
- A network API in v1. The opt-in local HTTP API is approved for Phase 6, after the v1 release (§6.8).
- Mac App Store distribution. It is not possible, because the sandbox forbids SMC writes and privileged daemons.
- Hackintosh and OpenCore Legacy Patcher Macs (AlDente doesn't support these either)
- Licensing, licence keys, payments and a Free/Pro split. Every feature is free (§13 D1).

## 4. Assumptions
- **A1.** "Check the start and configure the start" from the request is read as **check the status/state, and configure settings and actions** from the CLI. §6 covers both. If "start" meant something else, such as launch-at-boot or starting charging, those are covered too: `vcharge daemon …` and `vcharge resume`.
- **A2.** One developer or a small team, Swift and SwiftUI, with access to at least one Apple silicon MacBook and one Intel MacBook (§9.3).
- **A3.** The low-level hardware controls (SMC keys, the native macOS 26.4 charge-limit interface) are **unverified hypotheses** until the Phase 0 spike confirms them (§7.2).
- **A4.** Target OS range: macOS 13 Ventura to macOS 27. AlDente supports macOS 12, but we start at 13 because of `SMAppService`, SwiftUI `MenuBarExtra` and App Intents. This is a deliberate deviation, confirmed by the sponsor (§13 D3).

---

## 5. Feature specification (parity target)

Free/Pro tier labels are recorded for reference only. The source is inconsistent: the features page marks only Charge Limiter and Discharge as Free, while the pricing page lists almost everything as Free. VibeCharge builds **all** features and ships them **all free**; there is no tiering (§13 D1).

### 5.1 Parity matrix

| ID | Feature | AlDente tier | Platform | Phase | CLI |
|---|---|---|---|---|---|
| F01 | Charge Limiter | Free | All | 1 | `vcharge limit` |
| F02 | Discharge (incl. clamshell) | Free (clamshell: Pro) | All | 1 | `vcharge discharge` |
| F03 | Automatic Discharge | Pro | All | 2 | `vcharge config set auto-discharge` |
| F04 | Sailing Mode | Pro | All | 2 | `vcharge sailing` |
| F05 | Top Up | Pro | All | 2 | `vcharge topup` |
| F06 | Calibration Mode | Pro | All | 2 | `vcharge calibrate` |
| F07 | macOS-forced calibration handling | Pro | Apple silicon, macOS 26.4+ | 2 | `vcharge calibrate`, `vcharge status` |
| F08 | Schedule (incl. scheduled calibration) | Pro | All | 3 | `vcharge schedule` |
| F09 | Apple Shortcuts actions | Pro | All | 3 | (CLI equivalents of every action) |
| F10 | MagSafe LED control | Pro | MagSafe 2/3 models | 2 | `vcharge led` |
| F11 | Disable Sleep until Charge Limit | Pro | Apple silicon | 2 | `vcharge config set sleep.until-limit` |
| F12 | Stop Charging when Sleeping | Pro | Apple silicon | 2 | `vcharge config set sleep.stop-charging` |
| F13 | Stop Charging when App Closed | Pro | Apple silicon | 1 (built into the architecture) | `vcharge config set persist-when-closed` |
| F14 | Sleep Control (prevent sleep) | Pro | All | 2 | `vcharge sleep` |
| F15 | Heat Protection | Pro | All | 2 | `vcharge heat` |
| F16 | Hardware Battery Percentage | Pro | All | 1 | `vcharge status` |
| F17 | Fast User Switching | Free | All | 1 (built into the architecture) | n/a |
| F18 | Live Status Icons | Pro | All | 4 | n/a (GUI) |
| F19 | Low Power / High Power Mode control | Pro | All (HPM: Max chips and M4 Pro+ 14"/16") | 3 | `vcharge power-mode` |
| F20 | Apps Using Significant Energy | Pro | All | 4 | `vcharge apps` |
| F21 | Power Flow | Pro | All (breakdown: macOS 26+) | 4 | `vcharge power` |
| F22 | Menu Bar Customization | Pro | All | 4 | n/a (GUI) |
| F23 | Popover Customization (widgets, graphs) | Pro | All | 4 | `vcharge history` (graph data) |
| F24 | Intel Mode (firmware-persistent limit) | Free | Intel | 5 | `vcharge limit` (auto) |
| F25 | **CLI and remote SSH control** (new) | — | All | 1 onward | `vcharge …` |

### 5.2 Detailed behaviour

**F01 Charge Limiter**
- The user sets a limit with a slider or numeric field in the GUI, or `vcharge limit set N` in the CLI.
- Below the limit: charge up to the limit, then pause charging and run from the adapter.
- Above the limit: pause charging at the current level. It drains to the limit only via Discharge (F02/F03).
- Range on the SMC-based path (Intel, and Apple silicon before macOS 26.4): the lowest limit is confirmed in the spike; we propose 20–100%. UI guidance: 50–80% recommended.
- On macOS 26.4+ Apple silicon, AlDente drives **macOS's own native charge limit**. Phase 0 found that it accepts **only 80, 85, 90, 95 and 100**, and that a Mac above the native limit **drains to it** rather than holding its level. No mechanism for limits below 80% is known on macOS 27 firmware (spike S1/E4). AlDente's "Allow Charge Limits Below 80%" (`limit.allow-below-80`) is therefore kept as a setting but has no effect until such a mechanism is found; other values return exit 5 with the nearest supported step. We must do the same where possible, and recommend turning off Optimized Battery Charging and "Manage battery longevity" so the two mechanisms don't fight. The interface to the native limit is unknown and is a Phase 0 spike item (S5).

**F02 Discharge**
- Precondition: limit < current %. Simulates unplugging by disabling adapter power while plugged in, drains to the limit, re-enables the adapter, holds at the limit, then turns itself off.
- Clamshell (external display, lid closed): prevent sleep for the duration so discharge continues.
- Must survive daemon restart. The fail-safe in §8 applies.

**F03 Automatic Discharge**
- When on, discharge starts automatically whenever plugged in with limit < current %. The manual Discharge button is hidden.
- Paused during Calibration. Stops when the limit is raised to ≥ current %.

**F04 Sailing Mode**
- Lower bound = limit − interval. Suggested interval 5–10%; proposed allowed range 1–20%, default 5%.
- When charge falls into the sailing range while plugged in, the Mac does not recharge until it drops *below* the lower bound. This avoids micro-cycles.
- Example: limit 80%, interval 10% → sailing range 70–80%. Shown as a dashed line on the slider.
- Suspended during Top Up and Calibration. On MagSafe models, the LED shows green while sailing.

**F05 Top Up**
- One-shot: temporarily raises the limit to 100% and charges. Turns off on unplug and restores the previous limit.

**F06 Calibration Mode**
- Phases: charge to 100% → discharge to 10% (while plugged in) → charge to 100% → return to the limit.
- A charge phase ends only when the battery reads 100% **and** is no longer drawing charge current. There is no fixed timer.
- Heat Protection is paused during calibration. Keep the Mac awake as needed.
- Started from the dashboard, Settings, Schedule, Shortcuts or CLI. Can be stopped (except during F07).
- Recommended frequency shown in UI: monthly, or every 2 weeks if the battery mostly sits around 50%.

**F07 macOS-forced calibration**
- Detect when macOS overrides all limits to force a full charge ("Charging up for gauging"). AlDente detects this with PowerUIAgent log entries `ChargingUpForGauging` / `Battery mitigations are in place, MCL will be ignored`. We need a programmatic signal; see spike item S6.
- While active: show the notice "macOS is forcing a battery calibration". Lock the limit and Stop Calibration until the battery is ≥98% and no longer drawing charger power.
- Setting "After macOS Calibration": `discharge-to-limit` (default) or `continue-calibration` (run the remaining 3 phases of F06). Apple silicon with macOS 26.4+ only.
- If the next phase doesn't start, tell the user to replug ("Reconnect your charging cable").

**F08 Schedule**
- Actions: Set Charge Limit; Start Calibration; Top Up; Pause Charging (limit := current %); Discharge to N; Enable Low Power Mode; Disable Low Power Mode.
- Repeat: Daily, Weekdays, Weekly (choose days), Every 2 Weeks, Monthly (last day if the date doesn't exist), Yearly, Once.
- Templates: "Monthly Calibration" and "Biweekly Calibration". Each task has an Active toggle and shows its next run time.
- "Catch up on missed tasks" runs missed tasks at next wake or boot; off by default.
- Task history log.
- **Wake timers (sponsor decision D4, an improvement on AlDente).** The daemon registers an `IOPMSchedulePowerEvent` wake for each task's next due time, so tasks run on time even while the Mac sleeps. Target: within 1 minute of the due time while awake or asleep. The Mac goes back to sleep afterwards unless the task keeps it awake (e.g. Calibration).
  - Wake timers are re-registered whenever the schedule changes and after every boot.
  - `vcharge schedule list` shows the registered wake time for each task.
  - Per-task setting `--no-wake` opts a task out of waking.
  - Wake timers cannot fire while the Mac is powered off. Those tasks are handled by "catch up on missed tasks".

**F09 Apple Shortcuts actions** (App Intents)
- Enable/Disable High Power Mode; Enable/Disable Low Power Mode; Get Battery Percentage; Get Charge Limit; Get State; Get Temperature; Pause Charging; Set Charge Limit; Start Discharge; Top Up; Set MagSafe LED (Green / Orange / Orange blinking / Off); Start Calibration.
- `Get State` returns one of `charging | pause | sailing | discharging | topup | heatProtect | calibration | exit`. The CLI exposes **the same enum** (§6.3).

**F10 MagSafe LED**
- "Indicate Charge Limit": the LED shows green at or above the limit and while sailing, and orange while charging toward the limit or when paused below it by sleep or Heat Protection.
- "Blink orange during Discharge" (MagSafe 3). "LED Setting": Always Off / Off During Sleep.
- MagSafe 2 behaviour: green at limit; orange while charging; alternates orange and green during discharge.
- Supported: MagSafe 3 (MBP 14"/16" 2021+, MBA M2+), MagSafe 2 (MBA 2013–2017, MBP Retina 2013–2015).

**F11 Disable Sleep until Charge Limit**
- Keep the Mac awake until it reaches the limit, then allow sleep. If it is unplugged first, re-enable sleep.
- Advanced: "Allow Display Sleep and Screen Saver" (Follow macOS (default) / Never); "Mute when Display is off and Sleep is Disabled" (off); "Lock Screen when Lid Closed while Sleep Disabled" (off; requires adapter and no external display).

**F12 Stop Charging when Sleeping**: pause charging just before system sleep. Without it, Apple silicon charges to 100% during sleep.

**F13 Stop Charging when App Closed**
- Single definition: setting `persist-when-closed` (default **on**). When on, the daemon keeps enforcing the limit while the menu bar app is not running. When off, the daemon releases control and lets the Mac charge normally whenever the menu bar app is quit. That matches AlDente's behaviour without the Pro option.
- The CLI keeps working in both cases. With the setting off, a CLI write while the app is closed is still applied, and `vcharge status` reports `"guiRunning": false`.
- This is separate from the daemon itself stopping. If the daemon stops, the fail-safe always restores charging (§8.1).
- On Apple silicon the limit resets when the Mac is powered off. This is a hardware limitation.

**F14 Sleep Control**
- Prevent sleep for 30 min / 1 h / 3 h / indefinitely / a custom duration. Show remaining time, with a Stop control.
- Settings: "Re-enable Sleep at" battery % (5–95%, default 20%); "Re-enable Sleep when Unplugged" (off).

**F15 Heat Protection**
- Setting: max temperature in °C. Suggested 35 °C; proposed range 25–50 °C.
- When battery temperature exceeds the max, pause charging for 5 min and re-check every 5 min. Once it is back below, resume charging for at least 5 min (hysteresis).
- Disabled during Calibration.

**F16 Hardware Battery Percentage**
- Show the battery management system (BMS) state of charge next to the macOS %. Show `--` if it can't be read.
- All logic uses the **macOS %** (matching AlDente 1.39+). The hardware % is display-only.

**F17 Fast User Switching**: inherent. The daemon is system-wide, so the limit holds across user switches and logouts. This improves on AlDente, which needs an install per account.

**F18 Live Status Icons**: menu bar icon reflects state: charging, paused, discharging while plugged in, on battery.

**F19 Low Power / High Power Mode**
- Low Power Mode per power source: Always Off / Always On / Only on Battery / Only on Adapter.
- On High Power Mode-capable models, Energy Mode per source: Automatic / Low / High.
- Popover widget in Full or Compact style. Also available as Schedule and Shortcut actions.

**F20 Apps Using Significant Energy**
- List apps above a threshold: Low / Medium (macOS default) / High. "Include Background Processes" (off). Quit button per app.

**F21 Power Flow**
- Live diagram: charger → battery → Mac, with four states: at limit (battery bypassed), charging (power split), on battery, charger too weak (battery assists).
- Consumer breakdown into SoC, Display, USB and Other on macOS 26+. Streams under 1 W are hidden.

**F22 Menu Bar Customization**
- Main icon style: logo / status / battery / none, with optional percentage and a Low Power Mode tint.
- Item catalog:
  - Battery Health: Max Capacity, macOS Capacity, Condition, Cycles
  - Battery Specs: HW %, Temperature, Time to Full/Remaining, Current, Voltage, Power, System Load
  - Adapter: Current, Voltage, Power
  - Status: Calibration, Heat Protection, Sailing, Top Up
- Layout settings: spacing 0–20; update interval 2–20 s.
- Right-click action: Nothing / Start-Stop Charging / Toggle Low Power Mode / Like Left Click / Open Dashboard. Reset and Clear All.
- If no icon and no percentage are shown, force the Dock icon and "Show on startup" so the app can still be opened.

**F23 Popover Customization**
- Edit mode: add, remove and reorder widgets and graphs.
- Widgets: Specifications (choose rows), Power Flow, High Usage Apps, Power Mode, Status, Sleep Control. Graphs: Battery Level, Temperature, Power Consumption, Max Capacity, Cycle Count.
- Presets: Minimalist / Health Focused / Power User. A Calibration widget appears automatically while calibrating.

**F24 Intel Mode**
- Open parity detail: AlDente's FAQ says the user *enables* Intel Mode and then sets a limit, but the Intel behaviour page never names a toggle. Until the spike shows otherwise, we provide `intel-mode` (setting, default on for Intel Macs, hidden on Apple silicon). It controls whether the limit is written to firmware.
- On Intel MacBooks (2013–2020), the limit is written to the SMC/firmware, so it **persists while asleep, powered off, and in Boot Camp/Windows**. Drift is a few % because it uses the hardware percentage.
- Sailing while powered off: the Mac won't charge above the lower sailing bound.
- Heat Protection when powered off: resume to the limit.
- During discharge the MagSafe LED may blink orange and green.
- Disable Sleep until Charge Limit is not needed (and not shown) on Intel.

**Cross-cutting UI**: Dashboard window; Settings sections General / Appearance (Menu Bar, Popover, Other: Dock icon, MagSafe LED) / Battery Care (Charge Control, Sleep Behavior, Energy Use) / Automations (Schedule, Shortcuts); Uninstall flow ("Remove VibeCharge", with choice of what to delete).

### 5.3 Platform behaviour matrix (what holds when)

*Caveat: the source table was flattened when fetched, so the column assignment below is inferred from the header order. Re-verify against the AlDente page, and on hardware, in Phase 0.*

| Situation | Intel | Apple silicon | Apple silicon + Stop Charging when Sleeping | Apple silicon + Disable Sleep until Limit |
|---|---|---|---|---|
| Paused at limit → sleep | paused | paused | paused | paused |
| Charging → sleep | to limit | **to 100%** | paused | to limit (stays awake) |
| Discharging → sleep | paused | paused | paused | continues discharge |
| Any state → powered off | holds limit (firmware) | **to 100%** | to 100% | to 100% |
| Boot Camp | holds limit | n/a | n/a | n/a |
| macOS-forced calibration | n/a | to 100% (cannot be prevented) | same | same |

---

## 6. CLI and remote control specification (F25)

### 6.1 Design principles
1. **The CLI is a thin client of the daemon**, not a separate implementation. GUI, CLI and Shortcuts all call the same daemon API, so behaviour is identical.
2. **It works with no GUI.** It works over SSH with the menu bar app not running and with no user logged into the console. Exception: features that need a user session, such as mute and lock screen.
3. **No GUI prompts, ever.** Authorization is decided from the caller's UID (§6.5).
4. **It is machine-readable.** `--json` everywhere; a versioned schema (`"schema": 1`); exit codes from §6.6; nothing on stdout except the result. Logs and warnings go to stderr.
5. **It is human-friendly.** Colored table output when stdout is a TTY, plain output otherwise. `--quiet` and `--watch` are available.

### 6.2 Command reference

```text
vcharge status [--json] [--watch [SECONDS]]     # full snapshot (see 6.3)
vcharge state  [--json]                         # just the state enum

# Charge control
vcharge limit get
vcharge limit set <N>                           # range per platform, see F01 / §6.4
vcharge pause                                   # limit := current %
vcharge resume                                  # restore previous limit
vcharge discharge [--to <N>] | vcharge discharge stop
vcharge topup [start|stop]
vcharge sailing get | enable [--interval <1-20>] | disable
vcharge heat get | enable [--max-temp <25-50>] | disable
vcharge calibrate start | stop | status
vcharge config set auto-discharge on|off

# Sleep
vcharge sleep prevent <30m|1h|3h|forever|DURATION> | stop | status
vcharge config set sleep.until-limit on|off
vcharge config set sleep.stop-charging on|off
vcharge config set sleep.reenable-at <5-95>

# Energy
vcharge power-mode get
vcharge power-mode set <auto|low|high> --source <battery|adapter|all>
vcharge apps [--threshold low|medium|high] [--include-background] [--json]
vcharge power [--json]                          # power-flow numbers (W)

# Hardware
vcharge led get | set <auto|green|orange|orange-blink|off>
vcharge health [--json]                         # capacity, cycles, condition, temps

# Automation
vcharge schedule list
vcharge schedule add --action <set-limit|calibrate|topup|pause|discharge|lpm-on|lpm-off> \
                     [--value N] --at <HH:MM> [--date YYYY-MM-DD] \
                     --repeat <once|daily|weekdays|weekly|biweekly|monthly|yearly> [--days mon,wed]
vcharge schedule rm <ID> | enable <ID> | disable <ID> | run <ID>
vcharge schedule history [--limit N]
vcharge schedule template monthly-calibration|biweekly-calibration

# Configuration
vcharge config list [--json]
vcharge config get <key>
vcharge config set <key> <value>
vcharge config export > settings.json
vcharge config import settings.json [--dry-run]
vcharge config reset [<key>]

# Data and diagnostics
vcharge history [--metric level|temp|power|capacity|cycles] [--since 24h] [--json|--csv]
vcharge log [--follow] [--since 1h] [--limit N] # daemon event log
vcharge doctor                                  # checks daemon, SMC access, OBC conflicts, macOS calibration
vcharge debug-report [-o file.zip]              # redacted (§14.3)

# Daemon lifecycle
vcharge daemon status | restart | install | uninstall
vcharge daemon writes enable|disable|status     # root: allow hardware control (marker file, no plist edit)
vcharge daemon reset-hardware                   # before uninstall: restore charging, undo persistent state
vcharge version [--json]

# Local HTTP API (§6.8)
vcharge api [status] | enable [--bind 127.0.0.1|0.0.0.0] [--port N] | disable
vcharge api token create --name <name> [--read-only] | list | revoke <name>
vcharge api cert

# Remote
vcharge --host <ssh-alias> <command…>           # §6.7
```

Every config key in `vcharge config list` maps 1:1 to a setting in the GUI. That is the parity test for O2.

### 6.3 `vcharge status` output

```text
$ vcharge status
State          sailing            (limit 80%, sailing range 75–80%)
Battery        78% (hardware 76%) · not charging · 31.4 °C
Adapter        connected · 96 W USB-C · drawing 18.2 W
Health         91% max capacity · 412 cycles · Normal
Features       heat-protection: on (35 °C) · auto-discharge: off · sleep-until-limit: on
macOS calib.   not active
Daemon         running · v1.0.0 · uptime 3d 4h
```

```json
{
  "schema": 1,
  "state": "sailing",
  "limit": 80,
  "sailing": { "enabled": true, "interval": 5, "lower": 75 },
  "battery": { "percent": 78, "hardwarePercent": 76, "charging": false,
               "temperatureC": 31.4, "voltageV": 12.61, "currentA": 0.0,
               "timeRemainingMin": null },
  "adapter": { "connected": true, "watts": 96, "drawW": 18.2, "enabled": true },
  "health": { "maxCapacityPct": 91, "cycles": 412, "condition": "Normal" },
  "macosCalibration": { "active": false },
  "heatProtection": { "enabled": true, "maxTempC": 35, "tripped": false },
  "sleep": { "preventedUntil": null },
  "daemon": { "version": "1.0.0", "uptimeSec": 273600 }
}
```

The `state` enum is `charging | pause | sailing | discharging | topup | heatProtect | calibration | macosCalibration | unplugged | exit`. It is a superset of the Shortcuts "Get State" values.

### 6.4 Configuration key catalogue

This is the contract behind O2: every GUI setting has exactly one key. Keys are kebab-case and dot-namespaced. "Phase" is when the key ships.

| Key | Type | Range / values | Default | F-ID |
|---|---|---|---|---|
| `limit` | int % | 20–100 (SMC path); 80/85/90/95/100 (native path; spike S5) | 80, or on first run the limit already in force on the Mac | F01 |
| `limit.allow-below-80` | bool | (no effect until a below-80 mechanism is found on the native path) | off | F01 |
| `auto-discharge` | bool | | off | F03 |
| `sailing.enabled` | bool | | off | F04 |
| `sailing.interval` | int % | 1–20 | 5 | F04 |
| `calibration.after-macos` | enum | `discharge-to-limit`, `continue-calibration` | `discharge-to-limit` | F07 |
| `schedule.catch-up` | bool | | off | F08 |
| `schedule.wake` | bool | (default for new tasks; per-task `--no-wake` overrides) | on | F08 |
| `api.enabled` / `api.bind` / `api.port` | bool / enum / int | `127.0.0.1`, `0.0.0.0` / 1024–65535 | off / `127.0.0.1` / 8737 | §6.8 |
| `led.indicate-limit` | bool | | on | F10 |
| `led.blink-on-discharge` | bool | (MagSafe 3) | on | F10 |
| `led.mode` | enum | `normal`, `always-off`, `off-during-sleep` | `normal` | F10 |
| `sleep.until-limit` | bool | (Apple silicon) | off | F11 |
| `sleep.until-limit.display-sleep` | enum | `follow-macos`, `never` | `follow-macos` | F11 |
| `sleep.until-limit.mute-when-display-off` | bool | | off | F11 |
| `sleep.until-limit.lock-on-lid-close` | bool | | off | F11 |
| `sleep.stop-charging` | bool | (Apple silicon) | off | F12 |
| `persist-when-closed` | bool | | on | F13 |
| `sleep.reenable-at` | int % | 5–95 | 20 | F14 |
| `sleep.reenable-when-unplugged` | bool | | off | F14 |
| `heat.enabled` | bool | | off | F15 |
| `heat.max-temp` | int °C | 25–50 | 35 | F15 |
| `power-mode.lpm` | enum | `always-off`, `always-on`, `battery-only`, `adapter-only` | `always-off` | F19 |
| `power-mode.battery` / `power-mode.adapter` | enum | `auto`, `low`, `high` (HPM models only) | `auto` | F19 |
| `apps.threshold` | enum | `low`, `medium`, `high` | `medium` | F20 |
| `apps.include-background` | bool | | off | F20 |
| `intel-mode` | bool | (Intel only) | on | F24 |
| `safety.critical-floor` | int % | 3–9 | 5 | §8 |
| `security.require-sudo` | bool | | off | §6.5 |
| `security.allowed-users` | list | user names | [] | §6.5 |
| `ui.menubar.icon-style` | enum | `logo`, `status`, `battery`, `none` | `status` | F22 |
| `ui.menubar.show-percentage` | bool | | on | F22 |
| `ui.menubar.lpm-tint` | bool | | on | F22 |
| `ui.menubar.items` | list | item IDs from F22 catalog | [] | F22 |
| `ui.menubar.spacing` | int | 0–20 | 4 | F22 |
| `ui.menubar.update-interval` | int s | 2–20 | 5 | F22 |
| `ui.menubar.right-click` | enum | `nothing`, `toggle-charging`, `toggle-lpm`, `like-left-click`, `open-dashboard` | `nothing` | F22 |
| `ui.popover.layout` | list | widget/graph IDs (F23) | preset `minimalist` | F23 |
| `ui.popover.show-percentage` | bool | | on | F23 |
| `ui.show-on-startup` | bool | | off | F23 |
| `ui.show-dock-icon` | bool | | off | F22 |

UI keys (`ui.*`) are stored per user. Every other key is system-wide in the daemon. Defaults not stated by AlDente (e.g. spacing, LED defaults) are proposals.

### 6.5 Authorization model (no GUI prompts)
- The daemon receives the caller's **audit token** over XPC, which gives the UID and the code signature.
- **Read** commands (`status`, `get`, `list`, `history`, `log`) are allowed for any local user.
- **Write** commands are allowed if the UID is 0 (`sudo vcharge …`), **or** the user is in the `admin` group, **or** the user is in the configurable `allowedUsers` list.
- `vcharge config set security.require-sudo on` restricts writes to root only.
- Only binaries signed with our Team ID and designated requirement may connect. This blocks arbitrary processes from driving the SMC through our daemon.
- All writes are recorded in the event log with UID, TTY and SSH client IP (`SSH_CONNECTION`, passed by the CLI as metadata).

### 6.6 Exit codes
| Code | Meaning |
|---|---|
| 0 | Success |
| 1 | Generic error |
| 2 | Usage error (bad arguments) |
| 3 | Daemon not running or unreachable |
| 4 | Permission denied (§6.5) |
| 5 | Unsupported on this hardware or OS (e.g. LED on a non-MagSafe Mac, sleep-until-limit on Intel) |
| 6 | Precondition failed (e.g. discharge with limit ≥ current %, adapter unplugged) |
| 7 | Locked (macOS-forced calibration in progress) |

### 6.7 Remote / SSH operational notes (to go in the user docs)
- Enable **System Settings → General → Sharing → Remote Login**, and use key-based auth.
- **PATH:** non-interactive `ssh host cmd` on macOS does not load `/etc/paths`, so `/usr/local/bin` may be missing. The installer places `vcharge` at `/usr/local/bin/vcharge` and docs recommend either `ssh host /usr/local/bin/vcharge …` or adding the path to `~/.zshenv`. Evaluate also installing a symlink in `/usr/bin` (not possible because of SIP) or `/opt/homebrew/bin` when Homebrew is present.
- **Reachability:** a sleeping Mac can't be reached. Document "Wake for network access" and `vcharge sleep prevent forever` for always-on use.
- **FileVault:** after a reboot, the Mac is unreachable until it is unlocked at the console. This is a macOS constraint.
- **Convenience wrapper (Phase 3):** `vcharge --host <ssh-alias> status` runs `ssh <alias> /usr/local/bin/vcharge status --json` and renders the result locally. Fleet usage is simply `for h in mac1 mac2; do ssh $h vcharge status --json; done`.
- **Beyond SSH:** the local HTTP API (§6.8, Phase 6).

### 6.8 Local HTTP API (Phase 6, approved: D5)

An opt-in HTTP API served by the daemon, for Home Assistant, dashboards and scripts on other machines.

- **Off by default.** Enable with `vcharge api enable [--bind 127.0.0.1|0.0.0.0] [--port 8737]`. It binds to localhost unless LAN access is explicitly requested.
- **Auth:** bearer tokens created with `vcharge api token create --name homeassistant [--read-only]` and revoked with `vcharge api token revoke <name>`. Tokens are stored hashed. Read-only tokens can only call GET endpoints.
- **TLS:** required when bound to a non-loopback address. The daemon generates a self-signed certificate, and `vcharge api cert` prints its fingerprint for pinning.
- **Same API as the CLI:** the HTTP layer calls the same daemon API as the CLI, with the same JSON schema (`"schema": 1`) and the same error codes, mapped to HTTP statuses.
  - `GET /v1/status`, `GET /v1/state`, `GET /v1/health`, `GET /v1/history?metric=…&since=…`
  - `GET /v1/config`, `GET|PUT /v1/config/{key}`
  - `POST /v1/actions/{pause|resume|discharge|topup|calibrate|sleep-prevent|…}` with a JSON body for parameters
  - `GET|POST|DELETE /v1/schedule[/{id}]`
  - `GET /v1/events` (Server-Sent Events stream of state changes, for live dashboards)
- **Logging and limits:** every write is recorded in the event log with the token name and client IP. Requests are rate-limited per token.
- **Deliverables:** OpenAPI spec in the repo; example Home Assistant `rest` / `command_line` configuration in docs.

---

## 7. Solution approach and architecture

### 7.1 Components

```text
┌───────────────────┐  ┌──────────────┐  ┌──────────────────────┐
│ VibeCharge.app    │  │ vcharge CLI  │  │ App Intents          │
│ (SwiftUI menu bar,│  │ (Swift       │  │ (Shortcuts actions,  │
│  dashboard,       │  │  ArgumentPar-│  │  in app bundle)      │
│  settings)        │  │  ser)        │  │                      │
└────────┬──────────┘  └──────┬───────┘  └──────────┬───────────┘
         │  XPC (NSXPCConnection, Mach service, code-signing check)
         └──────────────┬─────┴─────────────────────┘
               ┌────────▼─────────────────────────────────────┐
               │ vchargd: root LaunchDaemon (SMAppService)    │
               │  • Policy engine (state machine, §7.3)       │
               │  • Hardware layer: SMC r/w, IOKit battery,   │
               │    IOPM sleep assertions/notifications, pmset│
               │  • Scheduler (incl. wake timers)             │
               │  • Settings store /Library/Application       │
               │    Support/VibeCharge/config.json            │
               │  • Telemetry history (SQLite, 60 s samples,  │
               │    90-day retention)                         │
               │  • Event log (os_log + rotating file)        │
               └──────────────────────────────────────────────┘
   per-user helper (inside the app): notifications, mute, lock screen, user-session-only actions
```

**Key decision: the daemon owns everything.** The GUI can quit, the user can log out, and the CLI still works over SSH. This is what makes F13 and F17 inherent, and what makes the remote CLI possible. **Deviation from AlDente:** settings are **system-wide**, not per user account. With one battery per machine this is the more correct model.

### 7.2 Hardware control: hypotheses to verify in Phase 0

> **Phase 0 read-only results (2026-12-02, M4 / macOS 27.0.1): see [`docs/spike/REPORT.md`](spike/REPORT.md).** In short: S5 was answered (the native limit is reachable via the private `PowerUISmartChargeClient`, steps 80/85/90/95/100). `CH0B`/`CH0C`/`CHTE` are absent on this firmware; `CHIE` and `ACLC` exist. **E1 (2026-12-02): `setMCLLimit:` works from an unprivileged, unsigned process**, so the native backend can enforce 80/85/90/95/100. E2–E6 are pending owner approval.

These come from public open-source projects and community knowledge. **None is confirmed for current firmware. Validate every one on real hardware before building on it.** Reference implementations to study:
- AlDente Classic (open source up to Classic 2.0): `github.com/AppHouseKitchen/AlDente-Charge-Limiter`, which now redirects to `AppHouseKitchen/AlDente-Battery_Care_and_Monitoring`. Use the Classic-era history and tags.
- `actuallymentor/battery` (CLI charge limiter that uses SMC keys)
- `zackelia/bclm` (Intel BCLM tool)
- `beltex/SMCKit` (SMC access from Swift)

| # | Spike item | Hypothesis to test |
|---|---|---|
| S1 | Inhibit charging (Apple silicon) | SMC key(s) such as `CH0B`/`CH0C` on older firmware, `CHTE` on newer firmware |
| S2 | Disable adapter / force discharge | `CH0I` (older), `CHIE` (newer) |
| S3 | MagSafe LED | `ACLC` (Apple silicon); Intel equivalent TBD |
| S4 | Intel persistent limit | `BCLM` (persistent in SMC, survives power-off and Boot Camp); valid value range per model |
| S5 | macOS 26.4+ native charge limit | How it is set programmatically (public API? `pmset`? PowerUI preferences? private framework?) and whether the daemon may set limits below 80% |
| S6 | Detect macOS-forced calibration | Programmatic signal (IORegistry property, PowerUI state, or `OSLogStore` query of PowerUIAgent for `ChargingUpForGauging`) |
| S7 | Telemetry | `AppleSmartBattery` IORegistry: CurrentCapacity, raw/hardware SoC, MaxCapacity, DesignCapacity, CycleCount, Temperature, Voltage, Amperage, AdapterDetails, PowerTelemetryData (for Power Flow); `IOPSCopyPowerSourcesInfo` |
| S8 | Sleep | `IORegisterForSystemPower` (will-sleep → inhibit charging), `IOPMAssertionCreateWithName` (prevent sleep), clamshell keep-awake (`pmset disablesleep` or equivalent) |
| S9 | Power modes | `pmset -b/-c lowpowermode`, `powermode` (High Power) |
| S10 | Energy per app | `proc_pid_rusage` energy fields vs. what Activity Monitor shows |
| S11 | Headless install | Does `SMAppService.daemon` registration need a one-time user approval in System Settings → Login Items (status `requiresApproval`)? If so, `vcharge daemon install` cannot finish over SSH. Fallback: a signed `.pkg` that installs a classic `/Library/LaunchDaemons` plist (scriptable with `sudo installer -pkg … -target /`). |
| S12 | Key persistence | For each control key (S1–S4), does the written value persist across daemon death, sleep, reboot and power-off? This decides how much damage a daemon crash loop can do. If adapter-disable persists, add an independent watchdog: a tiny separate LaunchDaemon, or a launchd `StartInterval` job, that re-enables the adapter when the main daemon has been down for more than 60 s. |

Abstract the hardware behind a `ChargeHardware` protocol with implementations `AppleSiliconLegacyFW`, `AppleSiliconNewFW`, `NativeLimitMacOS26`, `Intel`, and a **`Simulated`** backend for tests and CI. Detect capabilities at runtime by probing which keys exist and are writable, rather than from a hard-coded model list.

### 7.3 Policy engine (state machine)

Priority, highest first. The highest active rule decides charging and adapter state on every tick (5 s) and on every power, sleep or setting event:

1. **Fail-safe** (§8): battery below the critical floor, or a hardware error → charging on, adapter on
2. **macOS-forced calibration** (F07): hands off; follow-up action afterwards
3. **Calibration Mode** (F06)
4. **Heat Protection** (F15). Overrides Top Up; the source only states that Heat Protection is suspended during Calibration.
5. **Top Up** (F05)
6. **Discharge / Automatic Discharge** (F02/F03)
7. **Sleep rules** (F11/F12)
8. **Sailing** (F04)
9. **Charge limit** (F01)

Outputs: `chargingInhibited: Bool`, `adapterDisabled: Bool`, `preventSleep: Bool`, `ledMode`, and a published `state` enum. Writes are idempotent: write only on change, then read back to verify.

### 7.4 Tech stack
- **Language:** Swift 6, strict concurrency
- **UI:** SwiftUI (`MenuBarExtra`, Charts)
- **Daemon:** launchd daemon registered via `SMAppService.daemon`
- **IPC:** `NSXPCConnection` with `setCodeSigningRequirement`
- **CLI:** `swift-argument-parser`
- **Shortcuts:** App Intents
- **Storage:** JSON settings, SQLite (GRDB) history
- **Updates:** Sparkle 2, EdDSA-signed
- **Distribution:** Developer ID signed + hardened runtime + notarized DMG; Homebrew cask (installs `vcharge` symlink)
- **Repo layout:** a SwiftPM workspace: `Core` (models, schema, policy), `Hardware`, `Daemon`, `CLI`, `App`, `Intents`, `Tests`

---

## 8. Safety and fail-safe requirements (non-negotiable)

1. **Never strand the battery.** When the daemon exits (SIGTERM, uninstall, update), it **always** clears any charge-inhibit and adapter-disable state, with no exception. The only thing that survives the daemon is the Intel firmware limit (`BCLM`, F24), which is persistent by design and is reset only by the uninstaller. (Closing the *GUI* is a different case; see F13.)
2. **Crash recovery:** launchd `KeepAlive` restarts the daemon. On start, it reads back the hardware state and reconciles before doing anything else. Crash-loop protection depends on spike S12 (an independent watchdog if needed).
3. **Critical floor:** if the battery is ≤ `safety.critical-floor` (3–9%, default 5%) while the adapter is disabled → re-enable the adapter immediately and log the event. The floor is capped below the 10% Calibration discharge target (F06), so the two never conflict.
4. **Uninstaller** restores defaults (including the Intel `BCLM` = 100 and LED to system control) **before** removing the daemon.
5. **Unknown hardware or firmware** (no supported keys detected): read-only mode. Telemetry works, control commands return exit 5, and the GUI and `vcharge doctor` say so.
6. **Updates:** the Sparkle update hands off cleanly. The old daemon restores state → the new daemon reconciles.

---

## 9. Quality plan

### 9.1 Testing
- **Unit:** policy engine against the `Simulated` backend, with table-driven tests for every rule interaction (e.g. Sailing + Heat + Sleep, Calibration interrupted by unplug).
- **Contract:** CLI JSON schema snapshot tests; exit-code tests.
- **Integration (hardware-in-the-loop):** scripted scenarios via the CLI over SSH, for example `limit set 60` → wait → assert `state == pause` within ±2%.
- **Soak:** 7-day run on each reference machine with sleep/wake, plug/unplug and user switching; zero fail-safe violations.

### 9.2 Acceptance
Each F-ID in §5.1 has an acceptance checklist derived from §5.2. O2 is accepted when `vcharge config list` covers 100% of GUI settings and each one round-trips through `set`/`get`.

### 9.3 Reference hardware (minimum)
| Machine | Why |
|---|---|
| Apple silicon MacBook with MagSafe 3, on macOS 26.4+ (and ideally a second on macOS 15) | Native limit, new firmware keys, LED |
| Apple silicon MacBook without MagSafe (e.g. M1 13") | USB-C-only path |
| Intel MacBook (2016–2020) | Intel Mode, BCLM, Boot Camp |
| (Nice to have) an Intel MagSafe 2 Mac | MagSafe 2 LED |

---

## 10. Plan and milestones (indicative, one developer)

| Phase | Content | Exit criteria | Duration |
|---|---|---|---|
| **0. Spike** | S1–S12 on reference hardware, including headless install over SSH (S11); signing/notarization pipeline; `SMAppService` daemon + XPC hello-world; CLI ↔ daemon over SSH | Written spike report confirming or refuting each hypothesis; go/no-go per feature | 2 weeks |
| **1. Core MVP** | Daemon, policy engine (limit, discharge, fail-safe), F01, F02, F13, F16, F17; CLI `status/state/limit/pause/resume/discharge/config/log/doctor/daemon`; minimal menu bar | Can limit and discharge, controlled entirely over SSH; fail-safe tests pass | 4 weeks |
| **2. Battery care** | F03–F07, F10–F12, F14, F15; CLI for each | Parity tests for these F-IDs pass | 4 weeks |
| **3. Automation** | F08 schedule (incl. wake timers), F09 App Intents, F19 power modes; `vcharge --host` wrapper | Schedule soak test; all Shortcuts actions match CLI | 3 weeks |
| **4. UI parity** | F18, F20–F23: dashboard, popover widgets, graphs, Power Flow, menu bar catalog | UI review against §5.2 | 4 weeks |
| **5. Intel and release** | F24 Intel Mode, uninstaller, Sparkle, Homebrew cask, docs, debug report | 7-day soak on all reference machines; notarized release | 3 weeks |

| **6. Local HTTP API** (post-v1) | §6.8: HTTP server in the daemon, tokens, TLS, SSE events, OpenAPI spec, Home Assistant example | API contract tests pass; security review of the network surface | 3 weeks |

**Total ≈ 20 weeks to v1, plus 3 weeks for Phase 6**, for one developer. Developed open-source-ready from Phase 0 (§14); the repo set-up in Phase 0 includes the `.gitignore`, the example xcconfig and the secret scan.

## 11. Risks

| # | Risk | L | I | Mitigation |
|---|---|---|---|---|
| R1 | Apple changes firmware or SMC keys in a macOS update, which breaks control (community reports suggest it has happened before, e.g. charging-inhibit keys changing with macOS 15 firmware; verify in S1) | High | High | Runtime capability probing; multiple backends; read-only fallback; beta-OS testing every summer |
| R2 | The macOS 26.4 native limit has no usable programmatic interface | Med | High | Spike S5 first; fall back to SMC inhibit; document behaviour |
| R3 | Bug leaves adapter disabled and drains the battery | Low | Critical | §8 fail-safes, critical floor, soak tests |
| R4 | macOS-forced calibration perceived as "app broken" | High | Med | F07 detection and clear notice; `vcharge doctor` explains |
| R5 | Privileged daemon becomes a local attack surface | Med | High | Code-signing check on XPC peers; narrow API (no arbitrary SMC writes); input validation; hardened runtime |
| R6 | No access to enough test hardware (Intel, MagSafe 2) | Med | Med | Acquire used Intel MacBook early; community beta |
| R7 | Remote Mac asleep or FileVault-locked → CLI unreachable | High | Low | Documented (§6.7); `sleep prevent` |
| R8 | Trademark / trade-dress confusion with AlDente | Low | Med | Own name, icon and copy; functional parity only, no copied assets or text |
| R9 | Apple Developer Program / notarization rejection | Low | High | Standard Developer ID flow; no private-entitlement dependence where avoidable |
| R10 | Licence incompatibility when reusing code from the reference projects (§7.2) | Med | Med | Check each project's licence before copying any code; prefer clean-room reimplementation from behaviour; keep a `THIRD_PARTY_NOTICES` file |
| R11 | Local HTTP API exposes battery control to the network | Med | High | Off by default, localhost by default, tokens + TLS, read-only tokens, rate limiting, security review before release (§6.8) |
| R12 | Open-source signing: forks can't reuse our Team ID, so self-built daemons fail the XPC code-signing check | High | Low | Make the required Team ID a build setting; document building and signing for contributors |
| R13 | The native charge limit is a private API that **any local process can change without privileges** (E1). Other apps or users can silently override VibeCharge's limit, and Apple may lock the API down | Med | Med | Re-assert the limit on every tick and log external changes as `limit.overridden` events; capability probing so a lock-down degrades to read-only with a clear `doctor` message |

## 12. Organisation and governance
- **Executive / product owner:** project sponsor (the requester). Approves scope, phases and go/no-go after Phase 0.
- **Developer(s):** implementation, testing, release.
- **Testers:** owners of the reference hardware plus beta users.
- **Tolerances:** ±2 weeks per phase, or ±1 F-ID descoped per phase, without escalation. Anything beyond goes back to the sponsor.
- **Reporting:** a short status note at the end of each phase. The spike report is a formal decision point.

## 13. Sponsor decisions (2026-12-02)

| # | Question | Decision | Effect on this PID |
|---|---|---|---|
| D1 | Licensing / Free–Pro split? | **No licensing.** All features free. | Licensing, licence server and payments are out of scope (§3.2); tier labels in §5.1 are for reference only |
| D2 | Product name | **VibeCharge** / `vcharge` confirmed | Name used throughout; trademark check before public release |
| D3 | Minimum macOS | **macOS 13+** confirmed | `SMAppService`, `MenuBarExtra` and App Intents used without fallbacks |
| D4 | Schedule precision | **Wake timers**, so tasks run on time while asleep | F08 updated |
| D5 | Remote access beyond SSH | **Yes**, an opt-in local HTTP API in a later phase | §6.8 added; Phase 6 added to the plan |
| D6 | Open source | **Not decided.** The repo stays private for now but must be **open-source-ready** at all times. | §14 requirements apply from day one |

**If the project is opened later (deferred; no action now):**
- **Licence:** to be decided later. Candidates: Apache-2.0 (permissive, patent grant) or GPL-3.0 (forks must stay open). No `LICENSE` file is added until the decision is made.
- **Contributor files:** `CONTRIBUTING.md`, `SECURITY.md` (private disclosure path, important for a root daemon), and issue templates that ask for `vcharge doctor --json` output.
- **CI:** GitHub Actions on macOS runners. Unit and policy tests run against the `Simulated` backend. Hardware tests stay manual (§9.1).
- **Releases:** signed and notarized by the maintainer's Developer ID. Contributors build unsigned or with their own Team ID (R12).

### Open items (deferred)
- Whether to open-source the project, and under which licence.

## 14. Open-source readiness and sensitive data (applies from day one)

Everything committed must be safe to publish as-is, as if the repository went public tomorrow.

**14.1 Never in the repository**
- Secrets of any kind: API keys, tokens, passwords, notarization credentials (`notarytool` keychain profiles / app-specific passwords), Sparkle EdDSA **private** key, signing certificates (`.p12`) and provisioning profiles.
- Personal data: real names, email addresses, usernames, home-directory paths (`/Users/<name>/…`), hostnames, IP addresses, device serial numbers, UUIDs of real machines.
- Personal or organisation identifiers that tie the code to individuals. This includes the Apple Developer **Team ID** and the signing identity name.
- Captured data from real machines (debug reports, IORegistry dumps, logs) unless scrubbed per §14.3.

**14.2 How identity and secrets are supplied instead**
- Signing settings (`DEVELOPMENT_TEAM`, `CODE_SIGN_IDENTITY`, bundle-ID prefix) live in `Config/Local.xcconfig`, which is **git-ignored**. A committed `Config/Local.xcconfig.example` contains placeholders only (e.g. `DEVELOPMENT_TEAM = XXXXXXXXXX`).
- The daemon's XPC code-signing requirement is generated at build time from the build settings, never hard-coded (also resolves R12).
- Bundle identifiers use a neutral reverse-DNS prefix set in the xcconfig (e.g. `com.example.vibecharge` in the example file).
- CI and release secrets live only in the CI secret store or the local keychain. Release scripts read them from environment variables and fail if they are missing.
- `.gitignore` from the first commit covers: `Config/Local.xcconfig`, `*.p12`, `*.mobileprovision`, `*.cer`, `.env*`, `build/`, `DerivedData/`, `*.xcuserstate`, `xcuserdata/`, debug-report output, `.DS_Store`.
- A pre-commit secret scan (e.g. `gitleaks`) runs locally and in CI before anything is pushed.

**14.3 Sensitive data in the product's own output**
- `vcharge debug-report` and `vcharge doctor` **redact by default**: serial numbers, hardware UUIDs, user names, host names, home paths, SSH client IPs and API token names are replaced with stable hashes or `<redacted>`. `--no-redact` exists for local use only and prints a warning.
- The event log records SSH client IPs and token names for audit (§6.5, §6.8). It is root-readable only (`0600`) and excluded from debug reports unless redacted.
- API tokens are shown once on creation and stored hashed; they never appear in logs, `config list`, `config export` or debug reports.
- `vcharge config export` omits security-related keys (`security.*`, API tokens) unless `--include-security` is passed.
- Documentation, examples and tests use placeholder values only (`studio-mac`, `mac1`, `192.0.2.x` documentation IPs, `com.example.*`).
- Test fixtures (IORegistry/SMC snapshots) are synthetic or scrubbed of serials and identifiers before they are committed.

**14.4 Commit history**
- Commits are authored with an identity the owner is comfortable publishing (e.g. a GitHub `noreply` address).
- If a secret is ever committed, rotate it immediately. Rewriting history alone is not enough.

## 15. Sources
- AlDente features: https://apphousekitchen.com/aldente-overview/features
- Pricing: https://apphousekitchen.com/aldente-overview/pricing/
- FAQ: https://apphousekitchen.com/faq/
- Intel behaviour: https://apphousekitchen.com/aldentes-behavior-on-intel-macbooks/
- Powered-off behaviour: https://apphousekitchen.com/aldentes-behavior-for-powered-off-macbooks/
- macOS forced calibration: https://apphousekitchen.com/macbook-charges-to-100-despite-charge-limit/
- Apple: battery charge limit (support.apple.com/en-us/102338), maximizing battery performance (apple.com/batteries/maximizing-performance/)
