# Phase 0 spike report: read-only findings

| | |
|---|---|
| **Reference machine** | MacBook Pro 14" (M4, MagSafe 3), macOS 27.0.1. Identifiers omitted (PID §14). |
| **Date** | 2026-12-02 |
| **Method** | `vcharge-spike` and `scripts/spike/*.swift`. Every probe was read-only: no SMC writes, no PowerUI setters, no `pmset` changes, no root. |
| **Status** | Read-only part done. **E1 done (2026-12-02): the native limit setter works unprivileged.** E2–E6 still need the owner's explicit approval; see "Next experiments". |

## Summary

| Item | Result | Confidence |
|---|---|---|
| **S5** native charge limit (macOS 26.4+) | **Found and writable.** Private `PowerUISmartChargeClient` in `PowerUI.framework`, which talks to `PowerUIAgent` (root). Getters **and `setMCLLimit:error:`** work from an **unprivileged, unsigned** process (E1). Supported limits are **80, 85, 90, 95 and 100 only**. | High |
| **S6** detect macOS-forced calibration | The log predicate from AlDente's support page works (`process == "PowerUIAgent"`, `ChargingUpForGauging` / `mitigations are in place`). No forced calibration in the last 3 days on this machine. PowerUIAgent also logs `MCL target`, the UI state (`NotEngaged`, `DischargingToMCL`, …) and `chargingOverrideAllowed`, which are usable state signals. | Medium (no positive sample yet) |
| **S7** telemetry | IOKit `AppleSmartBattery` gives everything except temperature (§Telemetry). Temperature comes from the SMC (`TB0T`, float, °C). | High |
| **S1** charge-inhibit SMC key | **None of the known keys exist**: `CH0B`, `CH0C` and `CHTE` are absent on this firmware. Candidate: `CHLT` = `55 05 03`, whose first byte 0x55 = 85 = the current native limit. That suggests macOS 27 pushes the native limit into firmware via `CHLT`. | Low (needs a write experiment) |
| **S2** adapter-disable (discharge) key | `CHIE` exists (`hex_`, 1 byte, currently `00`). `CH0I` is absent. Note: macOS itself was draining to the limit (`DischargingToMCL`) while `CHIE` read `00`, so native drain uses another path. | Medium |
| **S3** MagSafe LED key | `ACLC` exists (`ui8`, currently `03`). | Medium (write untested) |
| **S4** Intel `BCLM` | Absent, as expected on Apple silicon. Needs an Intel machine. | n/a |
| **SMC access** | Reads are unprivileged for most keys. Some keys (`CH0J`, `CHLS`, `CHSL`, `CHND`, `CHHV`, `AC-E` …) return `kIOReturnNotPrivileged` (0xE00002C1) without root. Apple silicon SMC values are **little-endian**: `B0RM` = 5219 mAh matches IOKit. | High |

## E1 result: native limit setter (2026-12-02, owner-approved)

Script: `scripts/spike/mcl-e1.swift` (sets a test value, reads back, restores the original, reads back).
Run **unprivileged** (normal user, unsigned binary, no entitlements):

```text
before: 85
setMCLLimit(90) -> true   read-back: 90
setMCLLimit(85) -> true   read-back: 85
RESULT: changed=true restored=true
```

System log confirms the change reached the system, not just a client cache:
`PowerUIAgent: Client requests MCL limit: 90` → `Charge limit was set to: 90` → `powerd: received SOC limit` →
`Limiting charging to 90% SoC` → UI state `DischargingToMCL … MCL target: 90%`; the same sequence for the restore to 85.
`/Library/Preferences/com.apple.powerd.charging.plist` was rewritten. The root run was therefore unnecessary.

**Through the daemon (2026-12-02, same approved change):** `vchargd --enable-writes` as an unprivileged dev agent with a
fresh data directory adopted the existing 85 %, then `vcharge limit set 90` and `vcharge limit set 85` over XPC changed
the native limit, each confirmed by the independent getter. `vcharge limit set 70` was refused with exit 5. Final value: 85.

Consequences:
- The native backend can enforce `targetLimit` (80/85/90/95/100) without root. VibeCharge still runs it in the root daemon
  (one owner of policy, audit log), but this works even for the development agent.
- **Security note:** any local process of any user can change the system-wide charge limit through this private API.
  This is Apple's design, not something VibeCharge introduces; document it (PID R-list) and keep VibeCharge's own
  authorisation (§6.5) independent of it.
- Not tested: `temporarilyOverrideMCLTargetSoC:` (Top Up), `enableMCL:`/`disableMCL:`, and whether the limit
  survives reboot (expected: yes, it is persisted by powerd).

## Key decisions this drives

1. **Primary backend on macOS 26.4+: `NativeChargeLimit` (MCL), confirmed by E1.** Values are limited to steps of 5. The Battery settings pane (`PowerPreferences.appex`) holds the private entitlement `com.apple.powerui.smartcharging`, but E1 showed the setter does not require it, nor root. AlDente 1.40.3 (installed here, not running) likewise has no private entitlements. Residual risk: Apple may restrict this private API in a later update (R1).
2. **Limits below 80%, and any limit not a multiple of 5, need an SMC inhibit key.** On this firmware that key is unknown (S1 is still open). Until it is found, the CLI/GUI will report exit 5 ("unsupported on this hardware") for those values on macOS 27.
3. **Native drain exists.** PowerUI has a `DischargingToMCL` mode, and the battery was supplying about 2 W while plugged in. Discharge (F02) may be achievable natively by lowering the MCL; this needs testing.
4. **Top Up candidate:** `temporarilyOverrideMCLTargetSoC:` and `temporarilyEnableCharging:` exist on the client.
5. **Calibration conflict:** Optimized Battery Charging is ON on this machine (`isSmartChargingCurrentlyEnabled = 1`). `vcharge doctor` must warn about this (PID F01 recommendation).

## PowerUISmartChargeClient: relevant methods (from ObjC runtime metadata, none invoked except getters)

```text
isMCLSupported                     -> BOOL                 (invoked: true)
isMCLCurrentlyEnabled:             -> UInt64 (bool)        (invoked: 1)
getMCLLimitWithError:              -> UInt8                (invoked: 85)
availableChargeLimitsWithError:    -> NSArray<NSNumber>    (invoked: 80,85,90,95,100)
isSmartChargingCurrentlyEnabled:   -> UInt64 (OBC)         (invoked: 1)
setMCLLimit:error:                 (UInt8) -> BOOL         (invoked in E1: works unprivileged)
enableMCL: / disableMCL:           -> BOOL                 NOT invoked
temporarilyDisableMCL:             -> BOOL                 NOT invoked
temporarilyOverrideMCLTargetSoC:error: (UInt8) -> BOOL     NOT invoked
temporarilyEnableCharging:         -> BOOL                 NOT invoked
smartChargingUIState:chargeLimit:chargingOverrideAllowed:withError:   (state query, not yet invoked)
```

Persisted state: `/Library/Preferences/com.apple.powerd.charging.plist` → `policies` (NSKeyedArchiver) → `ChargeCtrlPolicy { reason: "manualChargeLimit", soclimit: 85, drain: true, … }`.
The battery settings UI keeps the last limit in `~/Library/Preferences/com.apple.batteryui.charging.mac.plist` (`…prior.limit`).

## Telemetry mapping (S7)

| Field | Source | Notes |
|---|---|---|
| macOS % | `CurrentCapacity` (top level) | Top-level `CurrentCapacity`/`MaxCapacity` are **percentages** on Apple silicon |
| Hardware % | `BatteryData.RemainingCapacity / BatteryData.FullChargeCapacity` | 96% while macOS showed 100%; matches AlDente's "a few points apart" |
| Max capacity (health) | `NominalChargeCapacity / DesignCapacity`, floored | 88%; **matches `system_profiler`** (FullChargeCapacity/Design would give 86%) |
| Cycles | `CycleCount` | |
| Current | `InstantAmperage` / `Amperage` (mA) | **Signed value delivered as unsigned 64-bit** (e.g. 18446744073709551182 = −434): reinterpret the bit pattern |
| Battery power | `BatteryData.BatteryPower` / `PowerTelemetryData.BatteryPower` (mW, signed) | Negative = battery supplying the system |
| Power flow | `PowerTelemetryData.SystemPowerIn`, `SystemLoad` (mW) | Observed: SystemLoad ≈ SystemPowerIn − BatteryPower |
| Adapter | `AdapterDetails.{Name, Watts, AdapterVoltage, Current, IsWireless}` | |
| Time to empty/full | `AvgTimeToEmpty`, `AvgTimeToFull` (min) | 65535 = unknown |
| Temperature | **SMC `TB0T`** (`flt`, little-endian, °C) | IOKit `Temperature` absent on macOS 27; `B0TE` (ui16) does not decode to a plausible °C value. Not used. |
| Charging state detail | `ChargerData.NotChargingReason` (bitfield) | Meaning of bits unknown; log only |

## Other observations
- `pmset` has no charge-limit setting on macOS 27 (`pmset -g cap`).
- `SleepDisabled = true` is set in `com.apple.PowerManagement` on this machine. Something has run `pmset disablesleep 1`. The daemon must not assume the default, and should record the prior value before changing it (F02/F11).
- **AlDente 1.40.3 is installed** in /Applications, but it is not running and has no registered helper or launchd job, so it does not interfere right now. Keep it quit during experiments. The 85% native limit and `SleepDisabled` may have been set by it or by the owner.
- The S1 conclusion matches the reference project, which knows `CH0B`/`CH0C` (legacy) and `CHTE` (macOS 26). Neither exists on this macOS 27 firmware, so that tool cannot inhibit charging here either.

### Sourced SMC values (reference: `actuallymentor/battery`, `battery.sh`, MIT licence; values only, no code copied)

| Purpose | Key | Write | Restore | Notes |
|---|---|---|---|---|
| Charging off (legacy firmware) | `CH0B`, `CH0C` | `02` | `00` | Absent here |
| Charging off (macOS 26 "Tahoe" firmware) | `CHTE` | `01000000` | `00000000` | **Absent here (macOS 27)** |
| Force discharge (adapter off) | `CHIE` | `08` | `00` | Present here; preferred by the reference when present |
| Force discharge (alternatives) | `CH0J` / `CH0I` | `01` | `00` | `CH0J` needs root to read; `CH0I` absent |
| MagSafe LED | `ACLC` | `03` green, `04` orange, `01` (set during discharge) | `00` (reference marks this "a guess") | Present here (currently `03`) |

## Next experiments (each needs explicit owner approval; run as root on the reference machine)

SMC writes (E2/E3) are implemented but gated behind `vchargd --enable-smc-writes`, which is off by default.

**How to run E2/E3** (approved 2026-12-03): `vcharge-smc-experiment` (separate from the read-only `vcharge-spike`).
Without `--yes` it only checks preconditions and prints the plan. With `--yes` (root) it saves the original values to
a root-only state file, writes only `CHIE` ∈ {00, 08} and `ACLC` ∈ {00, 03, 04}, samples telemetry, and restores
on exit, error, Ctrl-C, SIGTERM/SIGHUP or a battery drop of 3 points. It prevents idle sleep (keep the lid open).

```bash
swift build -c release --product vcharge-smc-experiment
.build/release/vcharge-smc-experiment e2 --raise-limit          # dry run
sudo .build/release/vcharge-smc-experiment e2 --raise-limit --yes
sudo .build/release/vcharge-smc-experiment e3 --yes             # watch the MagSafe plug
sudo .build/release/vcharge-smc-experiment restore              # only if a run was interrupted
```

`--raise-limit` sets the macOS native limit to 100 % during E2 so the charger is actually in use (above the native
limit macOS already drains, which makes the test inconclusive). It restores the old limit last. Logs go to `build/spike/`.

| # | Experiment | Risk | Rollback |
|---|---|---|---|
| ~~E1~~ | **Done**: works unprivileged (see "E1 result"). | | |
| E2 | Write `CHIE` = `08` (as root) while plugged in. Does the adapter disconnect? | Medium: battery drains while set | Write `00`; the fail-safe in the daemon |
| E3 | Write `ACLC` = `03` (green) / `04` (orange). Does the MagSafe LED follow? | Low | Write the previous value (`03`) |
| E4 | No sourced candidate inhibit key exists for this firmware. Do **not** guess-and-write (in particular `CHLT`, which appears to be powerd's own register mirroring the native limit). Revisit when a reference project documents a macOS 27 key. | n/a | n/a |
| E5 | Key persistence (S12): do E2/E4 values survive daemon exit, sleep and reboot? | Medium | As above |
| E6 | Headless install (S11): `SMAppService.daemon` approval requirement over SSH | Low | `sudo launchctl bootout` |
