import PaellaCore
import AppKit
import Observation
import ServiceManagement
import SwiftUI

enum ProcessState {
    case limited     // being slowed down right now
    case unlimited   // the user marked it "Ilimitado": never limited
    case foreground  // frontmost app, left alone
    case system      // system component, never touched
    case normal      // not limited at the moment
}

struct MonitoredGroup: Identifiable {
    let group: TargetGroup
    var state: ProcessState
    /// Use smoothed over the last seconds (cores, GPU share), and its highest value within the window.
    var cpu: Double
    var gpu: Double?
    var peakCPU: Double
    var peakGPU: Double?
    /// What the list ranks by: the peak.
    var demand: Double { peakCPU + (peakGPU ?? 0) }
    var id: String { group.key }
}

struct HistoryPoint: Identifiable {
    let id = UUID()
    let time: Date
    let dieMax: Double
    let smoothed: Double
    let power: Double?
}

@MainActor @Observable
final class AppModel {
    let dryRun: Bool
    private(set) var sample: ThermalSample?
    private(set) var power: Double? // watts, whole machine
    private(set) var history: [HistoryPoint] = []
    private(set) var targets: [TargetGroup] = []
    /// The most demanding processes (grouped by app), with their state.
    private(set) var monitored: [MonitoredGroup] = []
    /// While the menu is open the list keeps the same rows (no automatic entries or exits).
    var menuVisible = false {
        didSet {
            guard menuVisible != oldValue else { return }
            atgLog(menuVisible ? "menu opened: process list frozen" : "menu closed: process list live")
            frozenKeys = menuVisible ? monitored.map(\.id) : nil
            if !menuVisible { recomputeMonitored() }
        }
    }
    private var frozenKeys: [String]?
    private var lastScan: (groups: [TargetGroup], settings: Settings, frontmost: Frontmost?)?
    private var usage = UsageAverager(retention: Limits.listWindow.upperBound * 60 + Limits.listSmoothing.upperBound)
    private(set) var throttling = false
    private(set) var duty = 1.0
    /// Name of the frontmost game while game mode is on for it; nil otherwise.
    private(set) var gameName: String?
    private(set) var gpuAvailable = true
    private(set) var sudoersInstalled = PrivilegeHelper.isInstalled
    private(set) var watchdogInstalled = LaunchAgent.isInstalled
    var message: String?
    var settingsTab = "general" // "Ajustes…" resets it so the window never reopens on the last tab used

    private var controller: ThermalController
    private let reader = HIDThermalReader()
    private let monitor = ProcessMonitor()
    private let cycler: DutyCycler
    private var activeGroups: Set<String> = []
    /// The frontmost game's processes while game mode keeps them on the E-cores (never paused).
    private var gameDemoted: Set<ProcessKey> = []
    private var signalSources: [DispatchSourceSignal] = []
    private var loop: Task<Void, Never>?
    private var shutDown = false

    var lowPowerModeEngaged: Bool { controller.savedLowPowerMode != nil }

    enum Pressure { case none, limiting, atLimit }
    /// Menu bar traffic light: nothing limited, limiting, or out of room (duty floor or Low Power Mode).
    var pressure: Pressure {
        if let demo = Demo.scenario { return demo.pressure }
        if lowPowerModeEngaged && LowPowerMode.isEnabled { return .atLimit }
        guard throttling, !targets.isEmpty else { return .none }
        return duty < 1 && duty <= Settings.current().dutyMin + 0.001 ? .atLimit : .limiting
    }

    var menuLabel: String {
        guard let s = sample else { return "– " + TempUnit.symbol }
        let mode = UserDefaults.standard.string(forKey: Key.menuBarTemp)
        let t = mode == "max" ? s.dieMax : s.dieSmoothed
        var label = mode == "pan" ? "" : temp(t) // "pan": the icon stands in for the number
        if s.usingFallback { label += " ⚠︎" }
        return label
    }

    init(dryRun: Bool) {
        self.dryRun = dryRun
        UserDefaults.standard.register(defaults: Key.defaults)
        applyAppearance()
        if let demo = Demo.scenario {
            // Nothing real is read, paused, demoted or switched, and the real app's crash record is left alone.
            cycler = DutyCycler(control: ProcessControl(dryRun: true),
                                store: StateStore(url: FileManager.default.temporaryDirectory.appendingPathComponent("paella-demo-state.json")))
            controller = ThermalController()
            installTerminationHandlers()
            atgLog("Paella started in DEMO mode: \(demo.rawValue)")
            startDemo(demo)
            return
        }
        cycler = DutyCycler(control: ProcessControl(dryRun: dryRun))
        // Crash recovery: resume processes and LPM a previous instance left behind.
        cycler.recoverFromPreviousRun()
        let saved = UserDefaults.standard.object(forKey: Key.savedLPM) as? Bool
        controller = ThermalController()
        if let saved, saved != LowPowerMode.isEnabled {
            atgLog("restoring Low Power Mode to \(saved) after previous run")
            LowPowerMode.set(saved, dryRun: false) // restoring the user's own state is always safe
        }
        UserDefaults.standard.removeObject(forKey: Key.savedLPM)
        installTerminationHandlers()
        restoreWatchdog()
        atgLog("Paella started\(dryRun ? " in DRY-RUN mode (no signals, taskpolicy or pmset)" : "")")
        loop = Task { [weak self] in
            while !Task.isCancelled {
                await self?.tick()
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    // MARK: Control loop

    private func tick() async {
        let s = Settings.current()
        let now = Date().timeIntervalSince1970
        let sample = await reader.sample(now: now, tau: s.tau, filters: s.sensorFilters, excludes: s.sensorExcludes)
        // Unlimited rows stay listed even when idle (the scan drops idle processes otherwise).
        let unlimited = monitored.filter { $0.state == .unlimited }.map(\.group)
        let scan = await monitor.scan(keep: Set((targets + unlimited).flatMap { $0.members.map(\.key) }),
                                      minCPU: s.listMinCPU, minGPU: s.listMinGPU)
        guard !shutDown else { return }
        self.sample = sample
        power = SystemPower.watts()
        gpuAvailable = scan.gpuAvailable
        history.append(HistoryPoint(time: Date(), dieMax: sample.dieMax, smoothed: sample.dieSmoothed, power: power))
        // Enough for the longest list window (the chart shows the same span as the process list).
        let keep = Int(Limits.listWindow.upperBound * 60 / 2)
        if history.count > keep { history.removeFirst(history.count - keep) }

        let groups = TargetSelector.groups(scan.samples)
        let front = frontmost(settings: s, parents: scan.parents)
        defer { updateMonitored(groups, settings: s, frontmost: front) }

        guard s.enabled else {
            if throttling || controller.savedLowPowerMode != nil { atgLog("automatic control off: releasing") }
            stopThrottling()
            controller.reset()
            targets = []
            return
        }

        var config = s.controllerConfig
        // The game itself is never paused, so if it is the heat source only Low Power Mode is left:
        // don't make it wait the usual 3 min at the duty floor.
        if front?.isGame == true { config.lpmEngageAfter = 30 }
        let output = controller.update(temperature: sample.dieSmoothed, now: now,
                                       systemLowPowerMode: LowPowerMode.isEnabled, config: config)
        if let lpm = output.lowPowerMode { LowPowerMode.set(lpm, dryRun: dryRun) }
        persistSavedLPM()

        var policy = SelectionPolicy()
        policy.cpuThreshold = s.cpuThreshold
        policy.gpuThreshold = s.gpuThreshold
        policy.exclusions = s.exclusions
        policy.knownGPUProcesses = s.knownGPU
        policy.gpuAvailable = scan.gpuAvailable
        policy.activeGroups = activeGroups
        policy.excludedBundlePaths = [Bundle.main.bundlePath] + (front?.bundlePath.map { [$0] } ?? [])
        policy.excludedPIDs = front?.pids ?? []
        if front?.isGame == true { policy.exclusions += GameDetection.companions }
        targets = TargetSelector.select(groups, policy: policy)

        // Stage 1 (E-cores) starts 2 °C below target; duty-cycling starts when the PI asks for < 100 %.
        let warm = sample.dieSmoothed > s.target - 2
        let cool = sample.dieSmoothed < s.target - 3
        throttling = output.duty < 1 || (s.eCoresFirst && (warm || (throttling && !cool)))
        duty = output.duty
        let keys = throttling ? Set(targets.flatMap { $0.members.map(\.key) }) : []
        activeGroups = throttling ? Set(targets.map(\.key)) : []
        gameDemoted = gameOnECores(groups, front: front, settings: s, warm: warm, cool: cool)
        cycler.apply(targets: keys, demote: (s.eCoresFirst ? keys : []).union(gameDemoted), duty: duty, period: s.period)
        if throttling, !targets.isEmpty {
            atgLog(String(format: "die %.1f smoothed %.1f target %.0f duty %.0f%% → %@", sample.dieMax, sample.dieSmoothed, s.target,
                          duty * 100, targets.map { String(format: "%@ (%.0f%% CPU)", $0.name, $0.cpu * 100) }.joined(separator: ", ")))
        }
    }

    /// The frontmost app as the selector sees it: left alone when "No limitar la app en primer plano" is on,
    /// or always when it is a game and game mode is on.
    struct Frontmost {
        var bundlePath: String?
        /// Its process and every descendant.
        var pids: Set<Int32>
        var isGame: Bool

        func contains(_ g: TargetGroup) -> Bool {
            bundlePath.map { g.bundles.contains($0) } == true || TargetSelector.contains(g, anyOf: pids)
        }
    }

    private func frontmost(settings s: Settings, parents: [Int32: Int32]) -> Frontmost? {
        let app = NSWorkspace.shared.frontmostApplication
        let game = s.gameMode && app.map(GameDetector.isGame) == true
        let name = game ? app?.localizedName ?? "pid \(app?.processIdentifier ?? 0)" : nil
        if name != gameName { atgLog(name.map { "game mode on: \($0)" } ?? "game mode off") }
        gameName = name
        guard let app, s.leaveFrontmost || game, app.processIdentifier != getpid() else { return nil }
        return Frontmost(bundlePath: app.bundleURL?.path,
                         pids: TargetSelector.family(of: app.processIdentifier, parents: parents), isGame: game)
    }

    /// "Bajar prioridad del juego": the game itself goes to the E-cores (never paused) with the same
    /// hysteresis as stage 1, from 2 °C below the target until 3 °C below it.
    private func gameOnECores(_ groups: [TargetGroup], front: Frontmost?, settings s: Settings, warm: Bool, cool: Bool) -> Set<ProcessKey> {
        guard let front, front.isGame, s.gameLowPriority, warm || (!gameDemoted.isEmpty && !cool) else { return [] }
        return Set(groups.filter(front.contains).flatMap { $0.members.map(\.key) })
    }

    private func updateMonitored(_ groups: [TargetGroup], settings s: Settings, frontmost: Frontmost?) {
        lastScan = (groups, s, frontmost)
        usage.record(groups, at: Date())
        recomputeMonitored()
    }

    private func recomputeMonitored() {
        guard let scan = lastScan else { return }
        func state(_ g: TargetGroup) -> ProcessState {
            if g.isProtected { return .system }
            if TargetSelector.isExcluded(g, by: scan.settings.exclusions) { return .unlimited }
            if activeGroups.contains(g.key) { return .limited }
            if scan.frontmost?.contains(g) == true { return .foreground }
            return .normal
        }
        let s = scan.settings
        let averages = usage.usage(smoothing: s.listSmoothing, window: s.listWindow * 60, now: Date())
        func row(_ a: UsageAverager.Usage) -> MonitoredGroup {
            MonitoredGroup(group: a.group, state: state(a.group), cpu: a.cpu, gpu: a.gpu, peakCPU: a.peakCPU, peakGPU: a.peakGPU)
        }
        // An empty frozen list (menu opened before the first scan) may fill once, then stays frozen.
        guard let keys = frozenKeys, !keys.isEmpty else {
            // Ranked by the peak of the smoothed use; the minimums apply to it. "Ilimitado" rows always stay.
            let rows = averages.values.map(row).filter {
                !$0.group.bundles.contains(Bundle.main.bundlePath)
                    && ($0.peakCPU > s.listMinCPU || ($0.peakGPU ?? 0) > s.listMinGPU || $0.state == .unlimited)
            }
            monitored = Array(Self.ordered(rows).prefix(MenuBarView.maxRows))
            if frozenKeys != nil { frozenKeys = monitored.map(\.id) }
            return
        }
        // Frozen: same rows, fresh numbers; a row that left the window keeps its last data, now idle.
        let previous = Dictionary(monitored.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        // Order too stays as it was at the last refresh: re-sorting every tick moves rows under the pointer.
        monitored = keys.compactMap { k in
            if let a = averages[k] { return row(a) }
            return previous[k].map { var m = $0; m.state = state(m.group); m.cpu = 0; m.gpu = m.gpu.map { _ in 0 }; return m }
        }
    }

    /// "Ilimitado" rows first, then by the peak of smoothed CPU + GPU use.
    private static func ordered(_ rows: [MonitoredGroup]) -> [MonitoredGroup] {
        rows.sorted { a, b in
            let ua = a.state == .unlimited, ub = b.state == .unlimited
            return ua != ub ? ua : a.demand > b.demand
        }
    }

    /// Refresh button: take the current most demanding processes, then keep them while the menu stays open.
    func refreshProcessList() {
        frozenKeys = nil
        recomputeMonitored()
        if menuVisible { frozenKeys = monitored.map(\.id) }
    }

    private func persistSavedLPM() {
        guard Demo.scenario == nil else { return }
        if let saved = controller.savedLowPowerMode {
            UserDefaults.standard.set(saved, forKey: Key.savedLPM)
        } else {
            UserDefaults.standard.removeObject(forKey: Key.savedLPM)
        }
    }

    private func stopThrottling() {
        cycler.resumeAll()
        gameDemoted = []
        throttling = false
        duty = 1
        activeGroups = []
        if let restore = controller.releaseLowPowerMode(systemLowPowerMode: LowPowerMode.isEnabled) {
            LowPowerMode.set(restore, dryRun: dryRun)
        }
        persistSavedLPM()
    }

    // MARK: Actions

    /// Turning automatic control off: remove every limit now.
    func resumeAll() {
        UserDefaults.standard.set(false, forKey: Key.enabled)
        stopThrottling()
        controller.reset()
        targets = []
        for i in monitored.indices where monitored[i].state == .limited { monitored[i].state = .normal }
    }

    /// "Ilimitado": remembered by name in the exclusions setting, so it also applies next time.
    func setUnlimited(_ group: TargetGroup, _ unlimited: Bool) {
        let s = Settings.current()
        var list = s.exclusions.filter { name in
            name.caseInsensitiveCompare(group.name) != .orderedSame
                && !group.members.contains { $0.name.caseInsensitiveCompare(name) == .orderedSame }
        }
        if unlimited { list.append(group.name) }
        UserDefaults.standard.set(list.joined(separator: ", "), forKey: Key.exclusions)
        if let i = monitored.firstIndex(where: { $0.group.key == group.key }) {
            monitored[i].state = unlimited ? .unlimited : .normal
            monitored = Self.ordered(monitored)
            if frozenKeys != nil { frozenKeys = monitored.map(\.id) } // keep the new place on later ticks
        }
        guard unlimited, activeGroups.contains(group.key) else { return }
        targets.removeAll { $0.key == group.key }
        activeGroups.remove(group.key)
        let remaining = Set(targets.flatMap { $0.members.map(\.key) })
        cycler.apply(targets: throttling ? remaining : [], demote: (s.eCoresFirst && throttling ? remaining : []).union(gameDemoted),
                     duty: duty, period: s.period)
    }

    func installSudoers() {
        guard Demo.scenario == nil else { return }
        message = PrivilegeHelper.install().map { String(localized: "Error al instalar: \($0)") }
        sudoersInstalled = PrivilegeHelper.isInstalled
    }

    func removeSudoers() {
        guard Demo.scenario == nil else { return }
        message = PrivilegeHelper.uninstall().map { String(localized: "Error al quitar: \($0)") }
        sudoersInstalled = PrivilegeHelper.isInstalled
        if !sudoersInstalled { UserDefaults.standard.set(false, forKey: Key.lpmFallback) }
    }

    func setWatchdog(_ on: Bool) {
        guard Demo.scenario == nil else { return }
        if on {
            guard let exe = Bundle.main.executablePath, Bundle.main.bundlePath.hasSuffix(".app") else {
                message = String(localized: "El vigilante necesita la app empaquetada (scripts/bundle.sh).")
                return
            }
            do {
                try LaunchAgent.install(executable: exe)
                UserDefaults.standard.set(true, forKey: Key.watchdogWanted)
                // launchd now starts its own instance; hand over to it.
                if !LaunchAgent.isLaunchedByAgent { NSApp.terminate(nil) }
            } catch {
                message = String(localized: "Error al instalar el vigilante: \(error.localizedDescription)")
            }
        } else {
            UserDefaults.standard.set(false, forKey: Key.watchdogWanted)
            // Booting out our own job would SIGTERM us; just remove the plist then (it is gone at next login).
            if LaunchAgent.isLaunchedByAgent { try? FileManager.default.removeItem(at: LaunchAgent.plistURL) } else { LaunchAgent.uninstall() }
        }
        watchdogInstalled = LaunchAgent.isInstalled
    }

    /// `brew upgrade` runs the cask's `uninstall launchctl:`, which boots out the agent and deletes its
    /// plist, then reopens the app outside launchd. So the choice lives in UserDefaults, and an instance
    /// not started by the agent re-arms it and hands over, as the toggle does.
    private func restoreWatchdog() {
        let defaults = UserDefaults.standard
        if defaults.object(forKey: Key.watchdogWanted) == nil { // installs from before this key existed
            defaults.set(LaunchAgent.isInstalled, forKey: Key.watchdogWanted)
        }
        #if DEBUG
        return // never hand a debugging session over to launchd
        #else
        // Only when the agent is gone or already points here: another copy (a dev build) must not take it over.
        guard defaults.bool(forKey: Key.watchdogWanted), !dryRun, !LaunchAgent.isLaunchedByAgent,
              Bundle.main.bundlePath.hasSuffix(".app"),
              LaunchAgent.program.map({ $0 == Bundle.main.executablePath }) ?? true else { return }
        atgLog("watchdog wanted but not running under launchd: re-arming it")
        DispatchQueue.main.async { [weak self] in self?.setWatchdog(true) }
        #endif
    }

    var launchAtLogin: Bool {
        get { SMAppService.mainApp.status == .enabled }
        set {
            guard Demo.scenario == nil else { return }
            do {
                if newValue { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            } catch {
                message = String(localized: "Abrir al iniciar sesión: \(error.localizedDescription)")
            }
        }
    }

    // MARK: Shutdown

    /// Quit, SIGTERM, SIGINT: resume everything and restore LPM.
    func shutdown() {
        guard !shutDown else { return }
        shutDown = true
        loop?.cancel()
        stopThrottling()
        atgLog("shutdown: all processes resumed")
    }

    private func installTerminationHandlers() {
        for sig in [SIGTERM, SIGINT, SIGHUP] {
            signal(sig, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            src.setEventHandler { [weak self] in
                MainActor.assumeIsolated { self?.shutdown() }
                exit(128 + sig) // non-zero so the watchdog agent (if any) relaunches us
            }
            src.resume()
            signalSources.append(src)
        }
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.shutdown() }
        }
    }
}

// MARK: Demo mode

/// Screenshots and QA: `PAELLA_DEMO=<scenario>` shows made-up temperatures, power and processes instead of
/// the real ones (Debug builds only; `scripts/demo.sh` builds and opens it). Nothing real is read, paused,
/// demoted or switched, Settings can't install the watchdog or the Low Power Mode rule, and it runs beside
/// the real app.
enum Demo {
    @MainActor static var panel: NSPanel?

    enum Scenario: String, CaseIterable {
        case calm      // cool, nothing limited
        case limiting  // an export holds the chip at the target: one app limited, one unlimited
        case hot       // at the limit: duty floor and Low Power Mode
        case game      // game mode: the game is never paused, the rest is
    }

    #if DEBUG
    static let scenario: Scenario? = ProcessInfo.processInfo.environment["PAELLA_DEMO"].map {
        Scenario(rawValue: $0.lowercased()) ?? .limiting
    }
    #else
    static let scenario: Scenario? = nil
    #endif

}

extension Demo.Scenario {
    var pressure: AppModel.Pressure {
        switch self {
        case .calm: .none
        case .limiting, .game: .limiting
        case .hot: .atLimit
        }
    }

    /// Where the smoothed temperature settles, relative to the target (calm: absolute).
    func settle(target: Double) -> Double {
        switch self {
        case .calm: 56
        case .limiting: target + 0.4
        case .hot: target + 4.5
        case .game: target - 0.6
        }
    }

    /// Watts once settled.
    var watts: Double {
        switch self {
        case .calm: 3.4
        case .limiting: 12.6
        case .hot: 8.1
        case .game: 14.8
        }
    }

    var duty: Double {
        switch self {
        case .calm: 1
        case .limiting: 0.55
        case .hot: 0.3
        case .game: 0.7
        }
    }

    var gameName: String? { self == .game ? "Minecraft" : nil }

    struct Row {
        let name: String
        let path: String
        let cpu: Double
        let gpu: Double?
        let peakCPU: Double
        let peakGPU: Double?
        let state: ProcessState
    }

    var rows: [Row] {
        let handBrake = Row(name: "HandBrake", path: "/Applications/HandBrake.app/Contents/MacOS/HandBrake",
                            cpu: 3.4, gpu: 0.05, peakCPU: 6.2, peakGPU: 0.09, state: .limited)
        let ollama = Row(name: "ollama", path: "/opt/homebrew/bin/ollama", cpu: 0.6, gpu: 0.42, peakCPU: 1.1, peakGPU: 0.71, state: .unlimited)
        let safari = Row(name: "Safari", path: "/Applications/Safari.app/Contents/MacOS/Safari",
                         cpu: 0.18, gpu: 0.03, peakCPU: 0.41, peakGPU: 0.06, state: .foreground)
        let xcode = Row(name: "Xcode", path: "/Applications/Xcode.app/Contents/MacOS/Xcode",
                        cpu: 0.9, gpu: 0.01, peakCPU: 2.8, peakGPU: 0.02, state: .normal)
        let spotlight = Row(name: "mds_stores", path: "/System/Library/Frameworks/CoreServices.framework/mds_stores",
                            cpu: 0.06, gpu: nil, peakCPU: 0.22, peakGPU: nil, state: .system)
        switch self {
        case .calm:
            return [
                Row(name: "Safari", path: safari.path, cpu: 0.12, gpu: 0.02, peakCPU: 0.35, peakGPU: 0.05, state: .foreground),
                Row(name: "Spotify", path: "/Applications/Spotify.app/Contents/MacOS/Spotify", cpu: 0.05, gpu: 0.01,
                    peakCPU: 0.11, peakGPU: 0.02, state: .normal),
                Row(name: "Google Chrome", path: "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome", cpu: 0.04, gpu: 0.01,
                    peakCPU: 0.09, peakGPU: 0.01, state: .normal),
                spotlight,
            ]
        case .limiting:
            return [ollama, handBrake, safari, spotlight]
        case .hot:
            return [handBrake, Row(name: "Xcode", path: xcode.path, cpu: 1.6, gpu: 0.01, peakCPU: 3.9, peakGPU: 0.02, state: .limited),
                    safari, spotlight]
        case .game:
            return [Row(name: "Minecraft", path: "/Users/Shared/minecraft/runtime/bin/java", cpu: 2.3, gpu: 0.61,
                        peakCPU: 3.1, peakGPU: 0.78, state: .foreground),
                    xcode.with(state: .limited),
                    Row(name: "Steam", path: "/Applications/Steam.app/Contents/MacOS/steam_osx", cpu: 0.2, gpu: 0.02,
                        peakCPU: 0.6, peakGPU: 0.04, state: .normal),
                    spotlight]
        }
    }

    /// Smoothed temperature `ago` seconds before now: warming up from idle to where it settles, with a little ripple.
    func temperature(ago: Double, target: Double) -> Double {
        let end = settle(target: target)
        let t = 600 - ago // 0…600 s from the start of the chart
        let ripple = 0.35 * sin(t / 23) + 0.2 * sin(t / 7.3)
        if self == .calm { return end + 1.2 * sin(t / 95) + ripple }
        let start = 61.0, rampEnd = 260.0
        let x = min(max(t / rampEnd, 0), 1)
        let eased = 1 - pow(1 - x, 2.2)
        // Overshoots a little before the controller catches it (except when it can't).
        let bump = self == .hot ? 0 : 1.4 * exp(-pow((t - rampEnd) / 45, 2))
        return start + (end - start) * eased + bump + ripple
    }

    func power(ago: Double) -> Double {
        let t = 600 - ago
        if self == .calm { return watts + 0.6 * sin(t / 41) }
        let peak = watts * (self == .hot ? 2.1 : 1.45)
        let p = t < 200 ? 4 + (peak - 4) * min(t / 60, 1) : watts + (peak - watts) * exp(-(t - 200) / 70)
        return p + 0.5 * sin(t / 13)
    }
}

/// Borderless panels can't become key by default; the menu's controls look inactive (grey) then.
private final class DemoPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

private extension Demo.Scenario.Row {
    func with(state: ProcessState) -> Self {
        Self(name: name, path: path, cpu: cpu, gpu: gpu, peakCPU: peakCPU, peakGPU: peakGPU, state: state)
    }
}

extension AppModel {
    fileprivate func startDemo(_ demo: Demo.Scenario) {
        let target = Settings.current().target
        let now = Date()
        history = stride(from: 600.0, through: 0, by: -2).map { ago in
            let t = demo.temperature(ago: ago, target: target)
            return HistoryPoint(time: now.addingTimeInterval(-ago), dieMax: t + 2.5 + abs(sin(ago / 5)) * 1.5,
                                smoothed: t, power: demo.power(ago: ago))
        }
        let rows = demo.rows
        monitored = rows.enumerated().map { i, r in
            let sample = ProcessSample(key: ProcessKey(pid: Int32(90_000 + i), start: 0), name: r.name, path: r.path, cpu: r.cpu, gpu: r.gpu)
            let group = TargetSelector.groups([sample])[0]
            return MonitoredGroup(group: group, state: r.state, cpu: r.cpu, gpu: r.gpu, peakCPU: r.peakCPU, peakGPU: r.peakGPU)
        }
        targets = monitored.filter { $0.state == .limited }.map(\.group)
        throttling = !targets.isEmpty
        duty = demo.duty
        gameName = demo.gameName
        demoTick(demo, at: now)
        // The menu also opens in a floating panel at launch, so it can be captured without clicking
        // the menu bar (where a second Paella may be hidden behind the notch).
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.showDemoPanel() }
        loop = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                self?.demoTick(demo, at: Date())
            }
        }
    }

    private func showDemoPanel() {
        let host = NSHostingView(rootView: MenuBarView(model: self).frame(width: 320))
        let size = host.fittingSize
        let effect = NSVisualEffectView(frame: NSRect(origin: .zero, size: size))
        effect.material = .menu
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.cornerRadius = 12
        effect.layer?.masksToBounds = true
        host.frame = effect.bounds
        host.autoresizingMask = [.width, .height]
        effect.addSubview(host)
        let panel = DemoPanel(contentRect: effect.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .floating
        panel.title = "Paella Demo"
        panel.contentView = effect
        if let screen = NSScreen.main?.visibleFrame {
            panel.setFrameTopLeftPoint(NSPoint(x: screen.maxX - size.width - 24, y: screen.maxY - 6))
        }
        panel.orderFrontRegardless()
        NSApp.activate(ignoringOtherApps: true) // key and active, as a real menu: switches in the accent colour
        panel.makeKey()
        Demo.panel = panel
    }

    /// New point every 2 s; the list keeps its rows and states (the user can still toggle "Ilimitado").
    private func demoTick(_ demo: Demo.Scenario, at now: Date) {
        let target = Settings.current().target
        let t = demo.temperature(ago: 0, target: target) + Double.random(in: -0.15...0.15)
        let max = t + 2.5 + Double.random(in: 0...1.5)
        sample = ThermalSample(dieMax: max, dieSmoothed: t, usingFallback: false, matchedSensors: 12)
        power = demo.power(ago: 0) + Double.random(in: -0.2...0.2)
        if history.last.map({ now.timeIntervalSince($0.time) >= 1.9 }) ?? true {
            history.append(HistoryPoint(time: now, dieMax: max, smoothed: t, power: power))
            if history.count > 301 { history.removeFirst(history.count - 301) }
        }
        for i in monitored.indices {
            let jitter = Double.random(in: 0.9...1.1)
            monitored[i].cpu = min(monitored[i].peakCPU, monitored[i].cpu * jitter)
        }
    }
}
