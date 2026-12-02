# Development agent (no root, no signing)

For day-to-day development the daemon does **not** need to be packaged, signed or installed.
`scripts/dev/dev-agent.sh` runs `.build/debug/vchargd` as a temporary **per-user LaunchAgent**:

```bash
swift build
scripts/dev/dev-agent.sh start              # real battery telemetry, read-only
scripts/dev/dev-agent.sh start --simulated  # no hardware access at all
VCHARGE_XPC_USER=1 VCHARGE_MACH_SERVICE=vibecharge.dev.daemon .build/debug/vcharge status
scripts/dev/dev-agent.sh stop
```

How it differs from a packaged install:

| | Dev agent | Packaged (`build-app.sh` / `make-pkg.sh`) |
|---|---|---|
| launchd domain | `gui/<uid>` (LaunchAgent) | `system` (LaunchDaemon, root) |
| Label / Mach service | `vibecharge.dev.agent` / `vibecharge.dev.daemon` | `<prefix>.vibecharge.daemon` (both) |
| Binary | `.build/debug/vchargd` | `VibeCharge.app/Contents/MacOS/vchargd` |
| Settings | `$TMPDIR/vibecharge-dev-agent/config.json` | `/Library/Application Support/VibeCharge/config.json` |
| Writes | never (no `--enable-writes`) | read-only by default; owner opts in |
| Peer check | none (daemon logs a warning) | `VCHARGE_PEER_REQUIREMENT` from `DEVELOPMENT_TEAM` (signed builds) |
| CLI env | `VCHARGE_XPC_USER=1` + `VCHARGE_MACH_SERVICE` | none needed |

The dev agent and an installed daemon use different labels and services, so both can run at once.
An unsigned `build/VibeCharge.app` from `Packaging/build-app.sh` can be inspected but should not be
installed system-wide: without a peer requirement any local process could talk to a root daemon.
