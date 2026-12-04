# VibeCharge

macOS battery charge limiter with a first-class CLI for local and SSH use.
Specification: [`docs/PID.md`](docs/PID.md). Hardware findings: [`docs/spike/REPORT.md`](docs/spike/REPORT.md).
Install guide: [`docs/install.md`](docs/install.md). HTTP API: [`docs/api/`](docs/api/).

> **Status: feature-complete pre-release (0.1.0), not yet signed or installed for real.**
> - The **macOS native charge limit** (80/85/90/95/100 %) is verified to work (spike E1). Enable it with
>   `sudo vcharge daemon writes enable`.
> - **SMC control** (discharge while plugged in, MagSafe LED, limits below 80 % or off the 5 % grid, Intel `BCLM`) is
>   implemented but **unverified** on real hardware (spike E2/E3). It stays off unless the daemon runs with the
>   experimental `--enable-smc-writes` flag.
> - Without writes enabled, the daemon is read-only: it reports status, history and energy use but never changes charging.

## Layout

| Target | What it is |
|---|---|
| `VibeChargeCore` | Models, settings catalogue (PID §6.4), policy engine (§7.3), daemon request/response protocol, service protocols, simulated hardware. No IOKit. |
| `VibeChargeHardware` | SMC client, IOKit battery telemetry, native charge limit (PowerUI), SMC/Intel/composite backends, `HardwareFactory`. |
| `VibeChargeSystem` | Sleep assertions, sleep/wake/lid events, wake timers, Low/High Power Mode (`pmset`), energy use per app. |
| `VibeChargeSchedule` | Schedule engine (F08): recurrence, due/catch-up, persistence, templates, CLI parsing. |
| `VibeChargeHistory` | SQLite telemetry history (90 days), downsampling, CSV. |
| `VibeChargeHTTP` | Opt-in local HTTP API (PID §6.8): routes, bearer tokens, TLS, rate limits, SSE. |
| `VibeChargeDaemonKit` | `DaemonService` (the single API implementation), authorisation, settings store, in-process and XPC transports. |
| `VibeChargeCLI` / `vcharge` | The CLI. A thin client: it talks to the daemon only, never to hardware. |
| `VibeChargeUI` / `VibeChargeApp` | Menu bar app (SwiftUI), dashboard, settings, Shortcuts (App Intents). See [`App/README.md`](App/README.md). |
| `vchargd` | The daemon executable. |
| `vcharge-spike` | Read-only hardware probe (`--capabilities`, `--enumerate`). |
| `vcharge-smc-experiment` | Owner-approved SMC write experiments E2/E3, dry run by default (see the spike report). |
| `Packaging/` | App bundle, pkg, dmg, notarisation, uninstaller, Homebrew cask and appcast templates. See [`Packaging/README.md`](Packaging/README.md). |

## Build and test

```bash
swift build
swift test
```

## Try the CLI without any hardware access

```bash
export VCHARGE_SIMULATED=1          # in-process daemon with a simulated battery
.build/debug/vcharge status
.build/debug/vcharge limit set 70
.build/debug/vcharge discharge --to 60
.build/debug/vcharge schedule add --action set-limit --value 100 --at 07:00 --repeat weekdays
.build/debug/vcharge status --json | jq .state
```

## Run the daemon as a development agent (read-only, unsigned, no root)

```bash
scripts/dev/dev-agent.sh start            # real battery data, read-only (add --simulated for no hardware)
export VCHARGE_XPC_USER=1 VCHARGE_MACH_SERVICE=vibecharge.dev.daemon
.build/debug/vcharge status
.build/debug/vcharge health; .build/debug/vcharge power; .build/debug/vcharge history --since 1h
scripts/dev/dev-agent.sh stop
```

`vchargd` flags: `--simulated`, `--enable-writes` (native limit; same as the marker set by `vcharge daemon writes enable`),
`--enable-smc-writes` (experimental), `--data-dir <dir>`, `--config <path>`, `--peer-requirement <code-signing requirement>`,
`--interval <seconds>`.

## CLI overview

`status`, `state`, `limit`, `pause`/`resume`, `discharge`, `topup`, `calibrate`, `sailing`, `heat`, `sleep`, `led`,
`power-mode`, `apps`, `power`, `health`, `schedule`, `history`, `config`, `log`, `doctor`, `debug-report`, `api`, `daemon`,
`version`. Every command takes `--json`. Run another Mac's CLI over SSH with `vcharge --host <ssh-alias> <command>`.

## Exit codes

`0` ok · `1` error · `2` usage · `3` daemon unreachable · `4` permission denied · `5` unsupported on this Mac · `6` precondition failed · `7` locked (macOS calibration)

## Keeping the repo publishable (PID §14)

- Never commit signing identities, Team IDs, keys, personal data, home paths or captured machine data.
- Local signing settings go in `Config/Local.xcconfig` (git-ignored); see `Config/Local.xcconfig.example`.
- Identifiers in code use the placeholder prefix `com.example.vibecharge`.
- `vcharge debug-report` redacts names, paths, addresses and identifiers; review the archive before sharing it.

## License

MIT. See [`LICENSE`](LICENSE).
