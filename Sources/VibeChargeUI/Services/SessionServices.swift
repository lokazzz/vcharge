import AppKit
import CoreAudio
import Foundation
import IOKit
import VibeChargeCore

// User-session helpers (PID §7.1 "per-user helper"; F11 advanced options). The daemon runs as root without
// a GUI session, so muting and locking must happen in the app.

// MARK: - Audio mute

@MainActor
public protocol AudioMuting: AnyObject {
    /// nil when the default output device has no mute control.
    func isMuted() -> Bool?
    @discardableResult func setMuted(_ muted: Bool) -> Bool
}

/// Mutes the default output device through the public CoreAudio HAL API.
@MainActor
public final class CoreAudioMuter: AudioMuting {
    public init() {}

    private func defaultOutputDevice() -> AudioDeviceID? {
        var id = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                              mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        let err = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &id)
        return err == noErr && id != 0 ? id : nil
    }

    private var muteAddress: AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyMute, mScope: kAudioDevicePropertyScopeOutput,
                                   mElement: kAudioObjectPropertyElementMain)
    }

    public func isMuted() -> Bool? {
        guard let dev = defaultOutputDevice() else { return nil }
        var addr = muteAddress
        guard AudioObjectHasProperty(dev, &addr) else { return nil }
        var value = UInt32(0)
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(dev, &addr, 0, nil, &size, &value) == noErr else { return nil }
        return value != 0
    }

    @discardableResult
    public func setMuted(_ muted: Bool) -> Bool {
        guard let dev = defaultOutputDevice() else { return false }
        var addr = muteAddress
        guard AudioObjectHasProperty(dev, &addr) else { return false }
        var value = UInt32(muted ? 1 : 0)
        return AudioObjectSetPropertyData(dev, &addr, 0, nil, UInt32(MemoryLayout<UInt32>.size), &value) == noErr
    }
}

// MARK: - Screen lock

@MainActor
public protocol ScreenLocking: AnyObject {
    /// False when locking is not possible with public API on this system.
    var canLock: Bool { get }
    func lockScreen()
}

/// macOS has no public API to lock the screen (the known mechanisms are the private `SACLockScreenImmediate`
/// in login.framework, or simulating the ⌃⌘Q shortcut, which needs Accessibility permission). Until the
/// project decides which one is acceptable for a notarized app, "Lock Screen when Lid Closed" is a stub
/// that reports itself unavailable.
@MainActor
public final class UnavailableScreenLocker: ScreenLocking {
    public init() {}
    public var canLock: Bool { false }
    public func lockScreen() {}
}

/// Lid (clamshell) state from the public IORegistry property `AppleClamshellState` on IOPMrootDomain.
public enum ClamshellState {
    public static func isLidClosed() -> Bool? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        let value = IORegistryEntryCreateCFProperty(service, "AppleClamshellState" as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue()
        return value as? Bool
    }
}

// MARK: - Coordinator

/// Applies the F11 advanced options while the daemon keeps the Mac awake:
/// - `sleep.until-limit.mute-when-display-off`: mute when the display sleeps, restore on wake.
/// - `sleep.until-limit.lock-on-lid-close`: lock when the lid closes (stub, see `UnavailableScreenLocker`).
@MainActor
public final class SessionHelper {
    private let muter: AudioMuting
    private let locker: ScreenLocking
    private var observers: [NSObjectProtocol] = []
    private var mutedByUs = false
    private var lidTimer: Timer?
    private var lastLidClosed = false

    public private(set) var muteWhenDisplayOff = false
    public private(set) var lockOnLidClose = false
    /// True while the daemon reports that it is keeping the Mac awake.
    public private(set) var sleepDisabled = false

    public init(muter: AudioMuting = CoreAudioMuter(), locker: ScreenLocking = UnavailableScreenLocker()) {
        self.muter = muter
        self.locker = locker
    }

    /// Registers for display sleep/wake notifications (public `NSWorkspace` API).
    public func start() {
        guard observers.isEmpty else { return }
        let nc = NSWorkspace.shared.notificationCenter
        observers.append(nc.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.displayDidSleep() }
        })
        observers.append(nc.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.displayDidWake() }
        })
    }

    public func stop() {
        observers.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
        observers = []
        lidTimer?.invalidate(); lidTimer = nil
    }

    public func update(status: StatusSnapshot?, config: [String: SettingValue]) {
        muteWhenDisplayOff = config["sleep.until-limit.mute-when-display-off"] == .bool(true)
        lockOnLidClose = config["sleep.until-limit.lock-on-lid-close"] == .bool(true)
        sleepDisabled = (status?.sleep.prevented ?? false) && config["sleep.until-limit"] == .bool(true)
        let wantLidWatch = lockOnLidClose && sleepDisabled && locker.canLock
        if wantLidWatch && lidTimer == nil {
            lidTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.checkLid() }
            }
        } else if !wantLidWatch {
            lidTimer?.invalidate(); lidTimer = nil
        }
    }

    func displayDidSleep() {
        guard muteWhenDisplayOff, sleepDisabled, muter.isMuted() == false else { return }
        mutedByUs = muter.setMuted(true)
    }

    func displayDidWake() {
        guard mutedByUs else { return }
        muter.setMuted(false)
        mutedByUs = false
    }

    private func checkLid() {
        let closed = ClamshellState.isLidClosed() ?? false
        if closed && !lastLidClosed { locker.lockScreen() }
        lastLidClosed = closed
    }
}

// MARK: - Apps (F20 Quit button)

@MainActor
public protocol AppTerminating: AnyObject {
    /// True when `pid` is a regular app in this user's session (and not VibeCharge itself).
    func canQuit(pid: Int32) -> Bool
    @discardableResult func quit(pid: Int32) -> Bool
}

/// Quits apps through `NSRunningApplication`, which only sees the current user's session, so other users'
/// processes and system daemons can never be targeted.
@MainActor
public final class WorkspaceAppTerminator: AppTerminating {
    public init() {}
    public func canQuit(pid: Int32) -> Bool {
        guard pid != ProcessInfo.processInfo.processIdentifier,
              let app = NSRunningApplication(processIdentifier: pid_t(pid)) else { return false }
        return app.activationPolicy == .regular || app.activationPolicy == .accessory
    }
    @discardableResult
    public func quit(pid: Int32) -> Bool {
        guard canQuit(pid: pid), let app = NSRunningApplication(processIdentifier: pid_t(pid)) else { return false }
        return app.terminate()
    }
}
