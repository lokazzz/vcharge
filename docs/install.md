# Installing VibeCharge

VibeCharge has three parts, all inside `VibeCharge.app`:

| Part | Path inside the app | What it does |
|---|---|---|
| Menu bar app | `Contents/MacOS/VibeChargeApp` | GUI. Can quit at any time; charge control keeps working. |
| Daemon `vchargd` | `Contents/MacOS/vchargd` | Root LaunchDaemon. Owns the hardware, settings and schedule. |
| CLI `vcharge` | `Contents/MacOS/vcharge` | Talks to the daemon. Linked as `/usr/local/bin/vcharge`. |

Requirements: macOS 13 (Ventura) or later. In the examples below, `studio-mac` is a placeholder SSH host
and `<prefix>` is the release's bundle-ID prefix (the daemon label is `<prefix>.vibecharge.daemon`;
`ls /Library/LaunchDaemons/*.vibecharge.daemon.plist` shows it).

> **Read-only by default.** A fresh install reports battery status but does not change charging until the
> owner enables charge control (see [Enabling charge control](#enabling-charge-control)).

## Choose an install method

| Method | Best for | Daemon installed by | Needs someone at the screen? |
|---|---|---|---|
| [Installer package (.pkg)](#installer-package-pkg) | Headless Macs, SSH, fleets, scripted installs | The package (classic LaunchDaemon) | No |
| [Disk image (.dmg)](#disk-image-dmg) | A Mac you sit at | The app, on first launch (Login Items) | Yes, once |
| [Homebrew cask](#homebrew) | Homebrew users | The app, on first launch, or the .pkg | Yes, once (or use the .pkg) |

Use **one** method per Mac. The package and the app use the same daemon label; the package's
pre-install step stops any previously loaded copy.

## Installer package (.pkg)

Locally: double-click `VibeCharge-<version>.pkg`. Or from Terminal:

```bash
sudo installer -pkg VibeCharge-<version>.pkg -target /
```

### Headless, over SSH

The package needs no GUI interaction, so it is the way to install on a Mac you only reach over SSH:

```bash
scp VibeCharge-<version>.pkg studio-mac:/tmp/
ssh -t studio-mac sudo installer -pkg /tmp/VibeCharge-<version>.pkg -target /
ssh studio-mac /usr/local/bin/vcharge doctor
```

(`-t` lets `sudo` ask for the password. With passwordless sudo for `installer`, it can be omitted.)

What the package does:

1. **preinstall:** stops a running VibeCharge daemon (`launchctl bootout`). The daemon restores charging
   defaults when it stops.
2. **payload:** `VibeCharge.app` → `/Applications`, the LaunchDaemon plist →
   `/Library/LaunchDaemons/<prefix>.vibecharge.daemon.plist` (runs
   `/Applications/VibeCharge.app/Contents/MacOS/vchargd`, read-only).
3. **postinstall:** `launchctl bootstrap system …`, links `/usr/local/bin/vcharge`, waits for the daemon and
   prints `vcharge doctor` (in `/var/log/install.log`).

Upgrading: install the newer package the same way. Settings in `/Library/Application Support/VibeCharge`
are kept, and so is `--enable-writes` if you had enabled it.

## Disk image (.dmg)

1. Open `VibeCharge-<version>.dmg` and drag **VibeCharge** to **Applications**.
2. Open VibeCharge. It registers its daemon with macOS. The first time, macOS may ask you to allow it in
   **System Settings → General → Login Items → Allow in the Background**. This approval needs someone
   at the screen; that's why the .pkg exists for headless Macs.
3. Optional, for the CLI in Terminal and over SSH:

   ```bash
   sudo mkdir -p /usr/local/bin
   sudo ln -sf /Applications/VibeCharge.app/Contents/MacOS/vcharge /usr/local/bin/vcharge
   ```

## Homebrew

```bash
brew install --cask <tap>/vibecharge
```

The cask installs the app and links `vcharge` into Homebrew's `bin` (`/opt/homebrew/bin` on Apple silicon,
`/usr/local/bin` on Intel). Then open the app once to register the daemon (as with the .dmg), or install
the .pkg instead if the Mac is headless.

## Enabling charge control

Out of the box the daemon is **read-only**: `vcharge status` works, but `vcharge limit set` and other
control commands report that control is disabled (`vcharge doctor` shows `control: read-only`).
Enable writes only on Macs where the hardware backend has been verified.

Enable it (any install type, works over SSH):

```bash
sudo vcharge daemon writes enable     # creates a root-owned marker and restarts the daemon
vcharge doctor                        # control: charging control enabled
sudo vcharge daemon writes disable    # back to read-only
```

This allows the **macOS native charge limit** (80, 85, 90, 95 or 100 %), which has been verified. Control through
the SMC (discharge while plugged in, MagSafe LED, other limits, Intel `BCLM`) is not verified yet and stays off
unless the daemon is started with the experimental `--enable-smc-writes` flag (package installs only:
`sudo /usr/libexec/PlistBuddy -c "Add :ProgramArguments: string --enable-smc-writes" /Library/LaunchDaemons/<label>.plist`,
then `sudo vcharge daemon restart`). Stopping the daemon always restores charging defaults first.

## Using VibeCharge over SSH

1. On the Mac: **System Settings → General → Sharing → Remote Login** on. Use key-based authentication.
2. Read-only commands work for any user, and changes work for admins or `sudo`:

   ```bash
   ssh studio-mac /usr/local/bin/vcharge status
   ssh studio-mac /usr/local/bin/vcharge limit set 80
   ssh studio-mac /usr/local/bin/vcharge status --json | jq .battery.percent
   for h in mac1 mac2; do ssh "$h" /usr/local/bin/vcharge status --json; done
   ```

### The PATH caveat

`ssh host command` runs a **non-interactive** shell. On macOS that shell doesn't read `/etc/paths`, so
`/usr/local/bin` (and `/opt/homebrew/bin`) are often **not** on `PATH`, and `ssh studio-mac vcharge status`
fails with `command not found`. Either:

- use the full path: `ssh studio-mac /usr/local/bin/vcharge status`, or
- add it for non-interactive zsh sessions on the remote Mac (`~/.zshenv` is read by every zsh, unlike `~/.zshrc`):

  ```bash
  echo 'export PATH="/usr/local/bin:$PATH"' >> ~/.zshenv
  ```

A symlink in `/usr/bin` isn't possible (System Integrity Protection).

### Reachability

- **Sleep:** a sleeping Mac can't be reached. Turn on **Wake for network access** (System Settings → Battery →
  Options, or Energy on desktops) and/or keep it awake with `vcharge sleep prevent forever`.
- **FileVault:** after a restart, a FileVault Mac stays unreachable over SSH until someone unlocks it at the
  console. This is a macOS constraint; VibeCharge can't work around it.
- The daemon runs at boot without anyone logged in, so once the Mac is unlocked and awake, the CLI works
  even if nobody is logged in to the GUI.

## Checking the installation

```bash
vcharge doctor            # daemon reachable? hardware supported? control enabled?
vcharge version
sudo launchctl print system/<prefix>.vibecharge.daemon | head
tail /var/log/vchargd.log # daemon stderr
```

`vcharge` exit code `3` means the daemon isn't reachable.

## Uninstalling

The uninstaller first asks the daemon to restore charging defaults, then removes it. It works locally and over SSH:

```bash
sudo /Applications/VibeCharge.app/Contents/Resources/uninstall.sh              # everything
sudo /Applications/VibeCharge.app/Contents/Resources/uninstall.sh --keep-settings
/Applications/VibeCharge.app/Contents/Resources/uninstall.sh --dry-run         # show what it would do
ssh -t studio-mac sudo /Applications/VibeCharge.app/Contents/Resources/uninstall.sh
```

Steps (each one is printed, and each is safe to repeat):

1. Sends `SIGTERM` to the daemon and waits. The daemon clears any charge-inhibit or adapter-disable state
   and exits.
2. `launchctl bootout` so launchd doesn't restart it.
3. Unregisters the app's background item, if the app registered the daemon.
4. Removes `/Library/LaunchDaemons/<prefix>.vibecharge.daemon.plist`, `/Applications/VibeCharge.app`, the
   `vcharge` symlink, the package receipt and `/var/log/vchargd.log`.
5. Removes `/Library/Application Support/VibeCharge` (settings, history) unless `--keep-settings` is given.

Homebrew: `brew uninstall --cask vibecharge` runs the same uninstaller and keeps settings.
`brew uninstall --zap --cask vibecharge` removes settings as well.

If the app was already deleted by hand, use a copy of the uninstaller from the repository
(`Packaging/uninstall.sh`). It finds the daemon from `/Library/LaunchDaemons`, or pass `--label`.
