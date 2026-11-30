import AppKit
import ApplicationServices
import ServiceManagement
import SwiftUI

/// What the iD's front-panel "iD" button does. Raw values are the iD's own function codes.
enum IDButtonFunction: Int, CaseIterable, Identifiable {
    case dim = 0x05, mono = 0x00, monoPolarity = 0x03, alt = 0x0c, talkback = 0x07
    var id: Int { rawValue }
    var title: String {
        switch self {
        case .dim: return "Dim"
        case .mono: return "Mono"
        case .monoPolarity: return "Mono + Polarity"
        case .alt: return "Alt speakers"
        case .talkback: return "Talkback"
        }
    }
}

/// The ten panel designs.
enum PanelLayout: String, CaseIterable, Identifiable {
    case consoleStrip, faceplate, twinKnobs, faderBank, ringFocus, rackUnit, compact, meterBridge, splitSurface, illuminatedKeys
    var id: String { rawValue }
    var title: String {
        switch self {
        case .consoleStrip: return "Console strip"
        case .faceplate: return "Faceplate"
        case .twinKnobs: return "Twin knobs"
        case .faderBank: return "Fader bank"
        case .ringFocus: return "Ring focus"
        case .rackUnit: return "Rack unit"
        case .compact: return "Compact"
        case .meterBridge: return "Meter bridge"
        case .splitSurface: return "Split surface"
        case .illuminatedKeys: return "Illuminated keys"
        }
    }
    var summary: String {
        switch self {
        case .consoleStrip: return "One knob with a level ring, button matrix below"
        case .faceplate: return "LED-ring knob with a switch column; headphones on a trim knob"
        case .twinKnobs: return "Equal knobs for speakers and headphones"
        case .faderBank: return "Two long-throw faders with a switch column"
        case .ringFocus: return "One large LED-ring knob, switches as LEDs"
        case .rackUnit: return "Wide 1U strip with a stereo meter"
        case .compact: return "Smallest: one slider and a key grid"
        case .meterBridge: return "Stereo meter and a large readout"
        case .splitSurface: return "Speakers on top, headphones on a lower plate"
        case .illuminatedKeys: return "Backlit keys and long horizontal faders"
        }
    }
    var usesMeter: Bool { self == .rackUnit || self == .meterBridge || self == .consoleStrip }
}

/// Light, Dark, or follow the system.
enum AppAppearance: String, CaseIterable, Identifiable {
    case light, dark, auto
    var id: String { rawValue }
    var title: String {
        switch self { case .light: return "Light"; case .dark: return "Dark"; case .auto: return "Auto" }
    }
    /// nil = follow the system.
    var nsAppearance: NSAppearance? {
        switch self {
        case .light: return NSAppearance(named: .aqua)
        case .dark: return NSAppearance(named: .darkAqua)
        case .auto: return nil
        }
    }
}

/// Which output a single-knob layout is controlling (the app's own choice — the iD doesn't report its knob mode).
enum KnobTarget: String { case speakers, headphones }

/// Speaker output levels for the panel's meters (dBFS, with fall-back).
final class PanelLevels: ObservableObject {
    @Published var left = -120.0
    @Published var right = -120.0
    func reset() { left = -120; right = -120 }
}

final class AppState: ObservableObject {
    private enum K {
        static let speakers = "speakers", headphones = "headphones"
        static let keys = "volumeKeys", onlyAudient = "keysOnlyWhenAudient", osd = "osdEnabled"
        static let style = "menuBarStyle", showLevel = "showLevelInMenuBar", restore = "restoreOnPowerUp"
        static let barMeter = "menuBarMeter", idFollows = "idLedFollows", percent = "levelsInPercent"
        static let spectrum = "spectrumVisualiser", visMode = "visualiserMode"
        static let mk1 = "originalID14Support"
        static let layout = "panelLayout", knobTarget = "knobTarget", appearance = "appearance"

    }
    private let defaults = UserDefaults.standard
    private let writer = USBWriter()
    private let keyTap = MediaKeyTap()
    private let hud = VolumeHUD()
    /// Opens the Settings window (set by the app delegate).
    var openSettings: (() -> Void)?
    /// Opens Settings, or closes it if it's already open (the panel's gear).
    var toggleSettings: (() -> Void)?
    /// The Settings window's selected section.
    @Published var settingsTab: SettingsView.Tab = .panel

    /// Set by the app delegate when the popover opens/closes.
    var panelOpen = false { didSet { updateMeterPolling(); updateSpectrum() } }

    /// Spectrum visualiser (Console strip). Taps system audio only while it's on screen.
    let spectrum = SpectrumAnalyzer()
    @Published var spectrumEnabled: Bool {
        didSet { defaults.set(spectrumEnabled, forKey: K.spectrum); updateSpectrum() }
    }
    var showsSpectrum: Bool { spectrumEnabled && panelLayout == .consoleStrip }
    /// Which visualiser style is shown (Settings → Panel, or double-click the visualiser). Saved.
    @Published var visualiserMode: VisualiserMode {
        didSet {
            defaults.set(visualiserMode.rawValue, forKey: K.visMode)
            spectrum.mode = visualiserMode
        }
    }

    private func updateSpectrum() {
        if panelOpen && showsSpectrum { spectrum.start() } else { spectrum.stop() }
    }
    let panelLevels = PanelLevels()

    @Published var panelLayout: PanelLayout {
        didSet { defaults.set(panelLayout.rawValue, forKey: K.layout); updateMeterPolling(); updateSpectrum() }
    }
    @Published var appearance: AppAppearance {
        didSet { defaults.set(appearance.rawValue, forKey: K.appearance) }
    }
    @Published var knobTarget: KnobTarget {
        didSet { defaults.set(knobTarget.rawValue, forKey: K.knobTarget) }
    }

    /// Meters are read every 40 ms (25×/s) and fall at 35 dB/s.
    static let meterIntervalMs = 40
    static let meterFallPerTick = 35.0 * Double(meterIntervalMs) / 1000

    /// Menu bar meter feed: speaker L/R in dBFS.
    var onBarMeter: ((Double, Double) -> Void)?
    private static let silence = -120.0
    private var barLeft = AppState.silence
    private var barRight = AppState.silence

    /// Meter value → dBFS. The iD reports linear peak where 65535 = 0 dBFS.
    private static func dB(_ raw: UInt16) -> Double {
        raw == 0 ? silence : 20 * log10(Double(raw) / 65535)
    }
    private var timer: Timer?

    // Knob sync bookkeeping
    private var applyingFromDevice = false          // true while we mirror the hardware → don't write back
    private var lastLocalChange: [USBTarget: Date] = [:]
    private var lastDeviceSpeakerRaw: Int16?
    private var awaitingFirstPoll = false

    // MARK: Device status
    @Published var deviceName: String?
    @Published private(set) var devicePID: Int32?
    var modelIsVerified: Bool { devicePID.map { aud_model_fully_supported($0) != 0 || ($0 == 0x0002 && mk1SupportEnabled) } ?? true }
    /// The iD14 MKII: every feature. (The original iD14 has a reduced, capture-verified set.)
    var hasFullFeatures: Bool { devicePID.map { aud_model_fully_supported($0) != 0 } ?? true }
    var isOriginalID14: Bool { devicePID == 0x0002 }
    /// Original iD14 support: on unless switched off; only commands seen in a capture of Audient's own app.
    @Published var mk1SupportEnabled: Bool {
        didSet {
            defaults.set(mk1SupportEnabled, forKey: K.mk1)
            let on: Int32 = mk1SupportEnabled ? 1 : 0
            writer.perform { aud_set_mk1_enabled(on) }
            loadProfile()
            refresh()
        }
    }
    /// Connected, but a model iDVolume doesn't support: nothing is sent to it at all.
    var unsupportedModel: Bool { isConnected && !modelIsVerified }

    /// The user's answer in Settings → Setup: "I have an iD14 MKII" or "another iD model".
    enum InterfaceMode: String { case mk2, compatibility }
    /// Saved per interface (USB product ID). nil = not chosen yet → from the USB ID.
    @Published private(set) var chosenMode: InterfaceMode?
    /// The MKII always gets full features; everything else is refused (see aud_commands_blocked).
    var interfaceMode: InterfaceMode { modelIsVerified ? .mk2 : .compatibility }
    /// Compatibility mode: commands only, nothing is read back.
    var safeMode: Bool { devicePID != nil && interfaceMode == .compatibility }

    func setInterfaceMode(_ mode: InterfaceMode) {
        guard let pid = devicePID else { return }
        defaults.set(mode.rawValue, forKey: "interfaceMode.\(pid)")
        defaults.set(true, forKey: "welcomeShown.\(pid)")
        chosenMode = mode
        applySafeMode()
        loadProfile()
    }
    /// What the Interface setup assistant learned about the connected model (other models only).
    @Published private(set) var modelProfile: ModelProfile?
    /// True when a not-fully-supported model connects for the first time (the app delegate
    /// shows the welcome window). `requestSetup` asks Settings to open the assistant.
    @Published var showWelcome = false
    @Published var requestSetup = false

    enum WelcomeChoice { case ok, sendDetails }

    func welcomeChoice(_ choice: WelcomeChoice) {
        if let pid = devicePID { defaults.set(true, forKey: "unsupportedShown.\(pid)") }
        showWelcome = false
        if choice == .sendDetails { sendUnsupportedReport() }
    }

    /// Full Interface Report (USB descriptors only; nothing is sent to the interface).
    func sendUnsupportedReport() { InterfaceReport.openIssue(state: self) }
    func copyInterfaceReport() { InterfaceReport.copy(state: self) }
    @Published var lastError: String?
    @Published var accessibilityGranted = AXIsProcessTrusted()
    @Published var tapRunning = false

    // MARK: Levels
    @Published var speakers: Double {
        didSet {
            defaults.set(speakers, forKey: K.speakers)
            guard !applyingFromDevice else { return }
            if muted { muted = false }  // moving the level un-mutes, like macOS
            write(.speakers, aud_raw_from_position(speakers, AUD_DEFAULT_FLOOR_DB))
        }
    }
    /// The iD's hardware mute — the same one pressing the knob toggles.
    @Published var muted = false {
        didSet { if !applyingFromDevice { write(.mute, muted ? 1 : 0) } }
    }
    /// Headphone mute (feature unit 0x0a ch 5/6) — also toggled by the knob press in headphone mode.
    @Published var headphonesMuted = false {
        didSet {
            if !hasFullFeatures { if headphonesMuted { headphonesMuted = false }; return }   // not on the original iD14
            if !applyingFromDevice { write(.phonesMute, headphonesMuted ? 1 : 0) }
        }
    }
    @Published var headphones: Double {
        didSet {
            defaults.set(headphones, forKey: K.headphones)
            guard !applyingFromDevice else { return }
            write(.headphones, aud_raw_from_position(headphones, AUD_DEFAULT_FLOOR_DB))
        }
    }

    // MARK: Monitor switches (read back from the interface)
    @Published var dim = false {
        didSet { if !applyingFromDevice { write(.dim, dim ? 1 : 0); followLED(.dim, on: dim) } }
    }
    /// Polarity check. The iD forces Mono on while Polarity is on (and releases it after), so
    /// following the LED uses the "Mono + Polarity" assignment, which matches that exactly.
    @Published var polarity = false {
        didSet {
            guard !applyingFromDevice else { return }
            write(.polarity, polarity ? 1 : 0)
            if polarity { mono = true } else if mono { applyingFromDevice = true; mono = false; applyingFromDevice = false }
            followLED(.monoPolarity, on: polarity)
        }
    }
    /// Talkback. The iD switches Dim on with it (and off after); that comes back via the change queue.
    @Published var talkback = false {
        didSet { if !applyingFromDevice { write(.talkback, talkback ? 1 : 0); followLED(.talkback, on: talkback) } }
    }
    @Published var mono = false {
        didSet { if !applyingFromDevice { write(.mono, mono ? 1 : 0); followLED(.mono, on: mono) } }
    }
    @Published var alt = false {
        didSet {
            if !hasFullFeatures { if alt { alt = false }; return }   // not on the original iD14
            if !applyingFromDevice { write(.alt, alt ? 1 : 0); followLED(.alt, on: alt) }
        }
    }

    /// The iD button's chosen function (the dropdown) — nil until read from the interface.
    @Published var idButton: IDButtonFunction? = nil {
        didSet {
            guard !applyingFromDevice, let f = idButton, f != oldValue else { return }
            temporaryIDButton = nil
            write(.idButton, Int16(f.rawValue))
        }
    }
    /// When on, switching Dim/Mono/Alt on in the app temporarily assigns the iD button to that
    /// function, because its LED can only show the function it's assigned to.
    @Published var idLedFollows: Bool {
        didSet {
            defaults.set(idLedFollows, forKey: K.idFollows)
            if !idLedFollows { restoreIDButton() }
        }
    }
    private var temporaryIDButton: IDButtonFunction?

    // MARK: Settings
    @Published var volumeKeysEnabled: Bool {
        didSet {
            defaults.set(volumeKeysEnabled, forKey: K.keys)
            if volumeKeysEnabled && !AXIsProcessTrusted() { requestAccessibility() }
            updateKeyTap()
        }
    }
    @Published var keysOnlyWhenAudient: Bool {
        didSet { defaults.set(keysOnlyWhenAudient, forKey: K.onlyAudient) }
    }
    @Published var osdEnabled: Bool {
        didSet {
            defaults.set(osdEnabled, forKey: K.osd)
            if osdEnabled { showHUD() }  // quick preview
        }
    }
    @Published var restoreOnPowerUp: Bool {
        didSet { defaults.set(restoreOnPowerUp, forKey: K.restore) }
    }
    @Published var menuBarStyle: MenuBarStyle {
        didSet { defaults.set(menuBarStyle.rawValue, forKey: K.style) }
    }
    @Published var showLevelInMenuBar: Bool {
        didSet { defaults.set(showLevelInMenuBar, forKey: K.showLevel) }
    }
    /// Show levels as % instead of dB (double-click any level readout). Saved.
    @Published var levelsInPercent: Bool {
        didSet { defaults.set(levelsInPercent, forKey: K.percent) }
    }
    @Published var menuBarMeter: Bool {
        didSet {
            defaults.set(menuBarMeter, forKey: K.barMeter)
            updateMeterPolling()
        }
    }
    @Published var launchAtLogin: Bool {
        didSet {
            let enabled = SMAppService.mainApp.status == .enabled
            guard launchAtLogin != enabled else { return }
            do {
                if launchAtLogin { try SMAppService.mainApp.register() }
                else { try SMAppService.mainApp.unregister() }
            } catch {
                lastError = "Login item: \(error.localizedDescription)"
            }
        }
    }

    init() {
        speakers = defaults.object(forKey: K.speakers) as? Double ?? 0.5
        headphones = defaults.object(forKey: K.headphones) as? Double ?? 0.5
        volumeKeysEnabled = defaults.object(forKey: K.keys) as? Bool ?? true
        keysOnlyWhenAudient = defaults.object(forKey: K.onlyAudient) as? Bool ?? true
        osdEnabled = defaults.object(forKey: K.osd) as? Bool ?? true
        restoreOnPowerUp = defaults.object(forKey: K.restore) as? Bool ?? true
        menuBarStyle = MenuBarStyle(rawValue: defaults.string(forKey: K.style) ?? "") ?? .knob
        showLevelInMenuBar = defaults.bool(forKey: K.showLevel)
        menuBarMeter = defaults.bool(forKey: K.barMeter)
        levelsInPercent = defaults.bool(forKey: K.percent)
        mk1SupportEnabled = defaults.object(forKey: K.mk1) as? Bool ?? true   // supported: on by default
        spectrumEnabled = defaults.object(forKey: K.spectrum) as? Bool ?? true
        visualiserMode = VisualiserMode(rawValue: defaults.string(forKey: K.visMode) ?? "") ?? .spectrum
        idLedFollows = defaults.object(forKey: K.idFollows) as? Bool ?? true
        panelLayout = PanelLayout(rawValue: defaults.string(forKey: K.layout) ?? "") ?? .consoleStrip
        knobTarget = KnobTarget(rawValue: defaults.string(forKey: K.knobTarget) ?? "") ?? .speakers
        appearance = AppAppearance(rawValue: defaults.string(forKey: K.appearance) ?? "") ?? .light
        launchAtLogin = SMAppService.mainApp.status == .enabled

        writer.onResult = { [weak self] status, pid in self?.handle(status: status, pid: pid) }
        writer.onSnapshot = { [weak self] snap in self?.applyFromDevice(snap) }
        writer.onMeters = { [weak self] outs in self?.handleMeters(outs) }

        keyTap.handler = { [weak self] key, down, flags in
            guard let self else { return false }
            let out = AudioOutput.cached ?? AudioOutput.current()
            let take = (out.isAudient || !self.keysOnlyWhenAudient) && !self.unsupportedModel   // leave keys to macOS
            if down {
                if take { self.handleKey(key, flags: flags) }
            }
            return take
        }

        // Rebuild the tap when the Accessibility list changes, so a grant works without relaunching.
        DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("com.apple.accessibility.api"), object: nil, queue: .main
        ) { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { self?.restartKeyTap() }
        }

        // Output switched (e.g. to Bluetooth and back): start fresh — rebuild the key capture and
        // the visualiser's capture, which was tied to the previous output.
        AudioOutput.watch { [weak self] _ in
            guard let self else { return }
            self.restartKeyTap()
            if self.spectrum.status == .running { self.spectrum.stop(); self.updateSpectrum() }
        }

        refresh()
        updateKeyTap()
        spectrum.mode = visualiserMode
        let mk1On: Int32 = mk1SupportEnabled ? 1 : 0
        writer.perform { aud_set_mk1_enabled(mk1On) }
        writer.startPolling()
        updateMeterPolling()
        timer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in self?.tick() }
    }

    // MARK: - Display helpers

    var isConnected: Bool { deviceName != nil }

    var speakerSymbol: String {
        if muted || speakers <= 0.005 { return "speaker.slash.fill" }
        if speakers < 0.34 { return "speaker.wave.1.fill" }
        if speakers < 0.67 { return "speaker.wave.2.fill" }
        return "speaker.wave.3.fill"
    }

    var tooltip: String {
        guard let name = deviceName else { return "iDVolume — no interface found" }
        return "\(name) — Speakers \(muted ? "muted" : "\(Int((speakers * 100).rounded()))%")"
    }

    /// A problem with key capture the panel should surface, with a fix.
    var keyProblem: (message: String, action: String)? {
        guard volumeKeysEnabled else { return nil }
        if !accessibilityGranted { return ("Needs Accessibility permission", "Grant…") }
        if !tapRunning { return ("Key capture isn't running", "Restart") }
        return nil
    }

    func fixKeyProblem() {
        guard !accessibilityGranted else { restartKeyTap(); return }
        // After an update the Accessibility switch can still show "on" but belong to the
        // previous version's signature. Clear iDVolume's own entry first, so macOS asks
        // afresh for this version instead of the user having to remove and re-add it.
        if let id = Bundle.main.bundleIdentifier {
            let reset = Process()
            reset.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
            reset.arguments = ["reset", "Accessibility", id]
            try? reset.run()
            reset.waitUntilExit()
        }
        requestAccessibility()
    }

    // MARK: - Actions

    func refresh() { writer.probe { [weak self] pid in self?.handle(status: 0, pid: pid) } }
    func reconnect() { writer.reconnect { [weak self] pid in self?.handle(status: 0, pid: pid) } }

    func requestAccessibility() {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        accessibilityGranted = AXIsProcessTrustedWithOptions(opts)
    }

    func restartKeyTap() {
        keyTap.stop()
        updateKeyTap()
    }

    /// Scroll wheel / trackpad over the menu bar icon: whole 1 dB steps (see ScrollStepper).
    private let iconScroll = ScrollStepper()
    func scroll(_ event: NSEvent) {
        guard isConnected, !unsupportedModel else { return }
        let n = iconScroll.steps(for: event)
        guard n != 0 else { return }
        speakers = min(1, max(0, speakers + Double(n) / 64))
        showHUD()
    }

    // MARK: - Knob sync

    private func write(_ target: USBTarget, _ value: Int16) {
        lastLocalChange[target] = Date()
        writer.send(target, value: value)
    }

    /// Mirror what the interface reports (knob turns, knob press, front-panel buttons).
    private var lastDevicePhonesRaw: Int16?

    private func applyFromDevice(_ snap: DeviceSnapshot) {
        let now = Date()
        // Ignore readings for a moment after we've written, so a drag isn't yanked back by a stale poll.
        func settled(_ t: USBTarget) -> Bool {
            guard let last = lastLocalChange[t] else { return true }
            return now.timeIntervalSince(last) > 0.8
        }

        if awaitingFirstPoll, let raw = snap.speakerRaw {
            awaitingFirstPoll = false
            // The iD powers up silent. Put the last level back instead of adopting silence.
            if raw == Int16.min && restoreOnPowerUp && speakers > 0.005 {
                lastDeviceSpeakerRaw = raw
                write(.speakers, aud_raw_from_position(speakers, AUD_DEFAULT_FLOOR_DB))
                return
            }
        }

        applyingFromDevice = true
        defer { applyingFromDevice = false }

        if let raw = snap.speakerRaw, settled(.speakers), raw != lastDeviceSpeakerRaw {
            let fromKnob = lastDeviceSpeakerRaw != nil  // first reading is just catching up
            lastDeviceSpeakerRaw = raw
            let position = aud_position_from_raw(raw, AUD_DEFAULT_FLOOR_DB)
            if abs(position - speakers) > 0.002 {
                speakers = position
                if fromKnob { showHUD() }
            }
        }
        if let raw = snap.phonesRaw, settled(.headphones), raw != lastDevicePhonesRaw {
            lastDevicePhonesRaw = raw
            let position = aud_position_from_raw(raw, AUD_DEFAULT_FLOOR_DB)
            if abs(position - headphones) > 0.002 { headphones = position }
        }
        if let m = snap.mute, settled(.mute), m != muted {
            muted = m
            showHUD()
        }
        if let h = snap.phonesMute, settled(.phonesMute), h != headphonesMuted { headphonesMuted = h }
        if let d = snap.dim, settled(.dim), d != dim { dim = d }
        if let m = snap.mono, settled(.mono), m != mono { mono = m }
        if let a = snap.alt, settled(.alt), a != alt { alt = a }
        if let p = snap.polarity, settled(.polarity), p != polarity { polarity = p }
        if let t = snap.talkback, settled(.talkback), t != talkback { talkback = t }
        if let code = snap.idButton, settled(.idButton), temporaryIDButton == nil,
           let f = IDButtonFunction(rawValue: code), f != idButton {
            idButton = f
        }
        // The followed function was switched off (e.g. by pressing the iD button): hand the
        // button back to the dropdown's choice.
        if let t = temporaryIDButton, !isOn(t) { restoreIDButton() }
    }

    // MARK: - iD LED follow

    private func isOn(_ f: IDButtonFunction) -> Bool {
        switch f {
        case .dim: return dim
        case .mono: return mono
        case .alt: return alt
        case .monoPolarity: return mono && polarity
        case .talkback: return talkback
        }
    }

    private func followLED(_ f: IDButtonFunction, on: Bool) {
        guard idLedFollows, isConnected, !safeMode, hasFullFeatures else { return }
        if on {
            guard f != (temporaryIDButton ?? idButton) else { return }
            temporaryIDButton = f
            write(.idButton, Int16(f.rawValue))
        } else if temporaryIDButton == f {
            restoreIDButton()
        }
    }

    private func restoreIDButton() {
        guard temporaryIDButton != nil else { return }
        temporaryIDButton = nil
        if let pref = idButton { write(.idButton, Int16(pref.rawValue)) }
    }

    // MARK: - Private

    private func handleKey(_ key: MediaKey, flags: NSEvent.ModifierFlags) {
        let step = flags.contains([.option, .shift]) ? 1.0 / 64 : 1.0 / 16  // quarter steps, like macOS
        switch key {
        case .up: speakers = min(1, speakers + step)
        case .down: speakers = max(0, speakers - step)
        case .mute: muted.toggle()
        }
        showHUD()
    }

    private func showHUD() {
        guard osdEnabled else { return }
        hud.show(level: speakers, muted: muted, title: deviceName ?? "Speakers",
                 status: muted ? "Muted" : (dim ? "Dim" : ""))
    }

    private func handle(status: Int32, pid: Int32) {
        let wasConnected = isConnected
        let newPID: Int32? = pid >= 0 ? pid : nil
        if newPID != devicePID {
            devicePID = newPID
            chosenMode = newPID.flatMap { InterfaceMode(rawValue: defaults.string(forKey: "interfaceMode.\($0)") ?? "") }
            loadProfile()
        }
        if newPID != nil { applySafeMode() }   // the C layer resets to automatic on every reconnect
        // Only publish real changes: every published change redraws the menu bar icon.
        let name: String? = pid >= 0 ? String(cString: aud_product_name(pid)) : nil
        if name != deviceName { deviceName = name }
        if !wasConnected && isConnected {
            awaitingFirstPoll = true      // decide on power-up restore once we've read the level
            lastDeviceSpeakerRaw = nil
        }
        let error: String? = status == 0 ? nil : String(format: "USB request failed (0x%08X)", UInt32(bitPattern: status))
        if error != lastError { lastError = error }
    }

    // MARK: - Learned profiles (Interface setup assistant)

    /// Run work on the USB queue (the assistant's tests go through here, like everything else).
    func perform(_ work: @escaping () -> Void) { writer.perform(work) }

    func saveProfile(_ p: ModelProfile) {
        p.save()
        modelProfile = p
        applyProfile()
    }

    private func loadProfile() {
        guard let pid = devicePID, interfaceMode == .compatibility else {
            modelProfile = nil
            applyProfile()
            return
        }
        ModelProfile.recoverFromInterruptedTest(pid: pid)   // the interface hung during an interface-0 test
        modelProfile = ModelProfile.load(pid: pid)
        applyProfile()
        // First time an unsupported model connects: explain, once.
        if !modelIsVerified && !defaults.bool(forKey: "unsupportedShown.\(pid)") {
            showWelcome = true
        }
    }

    /// Put the saved choices back (e.g. after the assistant is cancelled mid-test).
    func reapplyProfile() { applyProfile() }

    func forgetProfile() {
        guard let pid = devicePID else { return }
        ModelProfile.delete(pid: pid)
        modelProfile = nil
        applyProfile()
    }

    private func applyProfile() {
        let hp = Int32(modelProfile?.headphoneFirstChannel ?? 0)
        let sw = Int32(modelProfile?.switchInterface ?? -2)
        // Which selector each tile uses on this model (-1 = the usual one).
        let selectors = MonitorFunction.allCases.map { f in (f.which, Int32(modelProfile?.switchMap[f.rawValue] ?? -1)) }
        writer.perform {
            aud_set_hp_channel_override(hp)
            aud_set_switch_interface(sw)
            for (which, sel) in selectors { aud_set_switch_selector(which, sel) }
        }
    }

    private func applySafeMode() {
        writer.perform { aud_set_mode(-1) }   // automatic from the USB ID
    }

    private var panelMeterWasOn = false

    private func updateMeterPolling() {
        let panelMeter = panelOpen && panelLayout.usesMeter
        writer.setMetering(menuBarMeter || panelMeter)
        if panelMeter && !panelMeterWasOn { writer.readMetersNow() }   // don't wait for the next tick
        panelMeterWasOn = panelMeter
        if !menuBarMeter {
            barLeft = Self.silence
            barRight = Self.silence
        }
        if !panelMeter { panelLevels.reset() }
    }

    private func handleMeters(_ outs: [UInt16]) {
        guard outs.count >= 2 else { return }
        let l = Self.dB(outs[0]), r = Self.dB(outs[1])
        let fall = Self.meterFallPerTick
        if menuBarMeter {
            let newL = max(l, max(Self.silence, barLeft - fall))    // smooth fall
            let newR = max(r, max(Self.silence, barRight - fall))
            if abs(newL - barLeft) >= 0.3 || abs(newR - barRight) >= 0.3 {
                barLeft = newL
                barRight = newR
                onBarMeter?(barLeft, barRight)
            }
        }
        if panelOpen && panelLayout.usesMeter {   // only while someone can see it
            let newL = max(l, max(Self.silence, panelLevels.left - fall))
            let newR = max(r, max(Self.silence, panelLevels.right - fall))
            if abs(newL - panelLevels.left) >= 0.3 { panelLevels.left = newL }
            if abs(newR - panelLevels.right) >= 0.3 { panelLevels.right = newR }
        }
    }

    // MARK: - Convenience for the panels

    /// "−29 dB" or "55%", or "Muted".
    func levelLabel(_ v: Double, muted: Bool) -> String {
        if muted { return "Muted" }
        return levelsInPercent ? "\(Int((v * 100).rounded()))%" : "\(dBText(v)) dB"
    }
    /// The number alone: "−29" or "55%".
    func levelValue(_ v: Double) -> String {
        levelsInPercent ? "\(Int((v * 100).rounded()))%" : dBText(v)
    }
    /// "dB", or nothing when showing %.
    var levelUnit: String { levelsInPercent ? "" : "dB" }

    /// Level of whichever output a single-knob layout controls.
    var targetLevel: Double {
        get { knobTarget == .speakers ? speakers : headphones }
        set { if knobTarget == .speakers { speakers = newValue } else { headphones = newValue } }
    }
    var targetMuted: Bool { knobTarget == .speakers ? muted : headphonesMuted }
    func toggleTargetMute() { if knobTarget == .speakers { muted.toggle() } else { headphonesMuted.toggle() } }

    private func updateKeyTap() {
        accessibilityGranted = AXIsProcessTrusted()
        if volumeKeysEnabled && accessibilityGranted { _ = keyTap.start() } else { keyTap.stop() }
        tapRunning = keyTap.isRunning
    }

    private func tick() {
        if !isConnected { refresh() }
        if volumeKeysEnabled, !keyTap.isRunning || accessibilityGranted != AXIsProcessTrusted() {
            restartKeyTap()
        }
    }
}

// MARK: - USB access (one serial queue: writes coalesced, reads polled)

enum USBTarget: Hashable { case speakers, headphones, phonesMute, mute, dim, polarity, talkback, mono, alt, idButton }

struct DeviceSnapshot {
    var speakerRaw: Int16?
    var phonesRaw: Int16?            // original iD14 only
    var mute: Bool?
    var phonesMute: Bool?
    var dim: Bool?
    var polarity: Bool?
    var talkback: Bool?
    var mono: Bool?
    var alt: Bool?
    var idButton: Int?
}

final class USBWriter: @unchecked Sendable {
    private let queue = DispatchQueue(label: "idvolume.usb")
    private var pending: [USBTarget: Int16] = [:]
    private var scheduled = false
    private var pollTimer: DispatchSourceTimer?
    private var pollFailures = 0
    var onResult: ((Int32, Int32) -> Void)?
    var onSnapshot: ((DeviceSnapshot) -> Void)?
    var onMeters: (([UInt16]) -> Void)?
    private var meterTimer: DispatchSourceTimer?

    /// Read the output meters 20×/s while the menu bar meter is on.
    /// One reading straight away (e.g. the panel just opened).
    func readMetersNow() { queue.async { self.readMeters(force: true) } }

    /// Read the output meters while a meter is showing (25×/s).
    func setMetering(_ on: Bool) {
        queue.async { [weak self] in
            guard let self else { return }
            if on, self.meterTimer == nil {
                let t = DispatchSource.makeTimerSource(queue: self.queue)
                t.schedule(deadline: .now(), repeating: .milliseconds(AppState.meterIntervalMs))
                t.setEventHandler { [weak self] in self?.readMeters() }
                t.resume()
                self.meterTimer = t
            } else if !on, let t = self.meterTimer {
                t.cancel()
                self.meterTimer = nil
            }
        }
    }

    private var lastMeterOuts: [UInt16] = []
    private var meterRepeats = 0

    private func readMeters(force: Bool = false) {
        guard !safeMode, aud_model_fully_supported(aud_current_pid()) != 0 || aud_mk1_active() != 0,
              aud_current_pid() >= 0, pending.isEmpty, !scheduled else { return }
        var outs = [UInt16](repeating: 0, count: 6)
        guard aud_read_output_meters(&outs) == 0 else { return }
        // Identical readings (typically silence) are still passed on now and then so the
        // display's fall-back animation can finish, but not 20 times a second.
        if outs == lastMeterOuts && !force {
            meterRepeats += 1
            if meterRepeats % 4 != 0 { return }
        } else {
            meterRepeats = 0
            lastMeterOuts = outs
        }
        DispatchQueue.main.async { self.onMeters?(outs) }
    }

    func send(_ target: USBTarget, value: Int16) {
        queue.async {
            self.pending[target] = value
            guard !self.scheduled else { return }
            self.scheduled = true
            self.queue.asyncAfter(deadline: .now() + .milliseconds(12)) { self.flush() }
        }
    }

    func perform(_ work: @escaping () -> Void) { queue.async(execute: work) }

    func probe(_ done: @escaping (Int32) -> Void) {
        queue.async { let pid = aud_probe(); DispatchQueue.main.async { done(pid) } }
    }

    func reconnect(_ done: @escaping (Int32) -> Void) {
        queue.async { let pid = aud_connect(); DispatchQueue.main.async { done(pid) } }
    }

    /// Watch the iD's change queue ~25×/s and only read a control when it reports a change —
    /// the same approach Audient's own app uses. A full read every 2 s is the safety net.
    func startPolling() {
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + .milliseconds(400), repeating: .milliseconds(40))
        t.setEventHandler { [weak self] in self?.poll() }
        t.resume()
        pollTimer = t
    }

    private var lastFullRead = Date.distantPast
    /// Compatibility mode is decided live from the connected model (see aud_safe_mode), so a
    /// read can never reach an untested interface — not even in the moment after it connects.
    private var safeMode: Bool { aud_safe_mode() != 0 }


    private var idButtonRead = false   // read once per connection (plus on change events)

    private func poll() {
        guard !safeMode, aud_current_pid() >= 0, pending.isEmpty, !scheduled else { return }
        // Original iD14: no change queue. Read the controls directly (as Audient's app does),
        // five times a second.
        if aud_mk1_active() != 0 {
            if Date().timeIntervalSince(lastFullRead) > 0.2 { fullRead() }
            return
        }
        if Date().timeIntervalSince(lastFullRead) > 2.0 {
            fullRead()
            return
        }

        // Drain the queue. Each entry names a control (entity << 8 | selector) that changed.
        var changed = Set<Int>()
        for _ in 0..<16 {
            var cs: UInt8 = 0, cn: UInt8 = 0, entity: UInt8 = 0
            let r = aud_read_change_event(&cs, &cn, &entity)
            if r == 1 { changed.insert(Int(entity) << 8 | Int(cs)); continue }
            if r < 0 { noteFailure(); return }
            break
        }
        pollFailures = 0
        guard !changed.isEmpty else { return }

        var snap = DeviceSnapshot()
        if changed.contains(0x3612) {
            var raw: Int16 = 0
            if aud_read_speaker_raw(&raw) == 0 { snap.speakerRaw = raw }
        }
        if changed.contains(0x3604) { snap.mute = readSwitch(AUD_SW_MUTE) }
        if changed.contains(0x3605) { snap.dim = readSwitch(AUD_SW_DIM) }
        if changed.contains(0x3600) { snap.mono = readSwitch(AUD_SW_MONO) }
        if changed.contains(0x3603) { snap.polarity = readSwitch(AUD_SW_POLARITY) }
        if changed.contains(0x3607) { snap.talkback = readSwitch(AUD_SW_TALKBACK) }
        if changed.contains(0x360c) { snap.alt = readSwitch(AUD_SW_ALT) }
        if changed.contains(0x0a01) { snap.phonesMute = readPhonesMute() }
        if changed.contains(0x3610) { snap.idButton = readIDButton() }
        // Anything we don't recognise: pull a full read forward.
        let known: Set<Int> = [0x3612, 0x3604, 0x3605, 0x3600, 0x360c, 0x0a01, 0x0a02, 0x3610, 0x3603, 0x3607]
        if !changed.isSubset(of: known) { lastFullRead = .distantPast }
        DispatchQueue.main.async { self.onSnapshot?(snap) }
    }

    private func fullRead() {
        guard !safeMode else { return }
        lastFullRead = Date()
        var snap = DeviceSnapshot()
        var raw: Int16 = 0
        guard aud_read_speaker_raw(&raw) == 0 else { noteFailure(); return }
        pollFailures = 0
        snap.speakerRaw = raw
        snap.mute = readSwitch(AUD_SW_MUTE)
        if aud_mk1_active() != 0 {
            // Only the reads proven by the capture of Audient's app.
            var hp: Int16 = 0
            if aud_read_headphone_raw(&hp) == 0 { snap.phonesRaw = hp }
            snap.dim = readSwitch(AUD_SW_DIM)
            snap.mono = readSwitch(AUD_SW_MONO)
            snap.polarity = readSwitch(AUD_SW_POLARITY)
            snap.talkback = readSwitch(AUD_SW_TALKBACK)
            DispatchQueue.main.async { self.onSnapshot?(snap) }
            return
        }
        snap.phonesMute = readPhonesMute()
        snap.dim = readSwitch(AUD_SW_DIM)
        snap.mono = readSwitch(AUD_SW_MONO)
        snap.polarity = readSwitch(AUD_SW_POLARITY)
        snap.talkback = readSwitch(AUD_SW_TALKBACK)
        snap.alt = readSwitch(AUD_SW_ALT)
        if !idButtonRead {
            snap.idButton = readIDButton()
            idButtonRead = snap.idButton != nil
        }
        DispatchQueue.main.async { self.onSnapshot?(snap) }
    }

    private func readIDButton() -> Int? {
        var v: Int32 = 0
        return aud_read_id_button(&v) == 0 ? Int(v) : nil
    }

    private func readSwitch(_ which: Int32) -> Bool? {
        var v: Int32 = 0
        return aud_read_monitor_switch(which, &v) == 0 ? v != 0 : nil
    }

    private func readPhonesMute() -> Bool? {
        var v: Int32 = 0
        return aud_read_headphone_mute(&v) == 0 ? v != 0 : nil
    }

    private func noteFailure() {
        idButtonRead = false   // re-read after a reconnect
        pollFailures += 1
        if pollFailures >= 5 {  // unplugged, powered off, or not answering
            pollFailures = 0
            let pid = aud_probe()
            DispatchQueue.main.async { self.onResult?(0, pid) }
        }
    }

    private func flush() {
        let work = pending
        pending.removeAll()
        scheduled = false
        var status: Int32 = 0
        for (target, v) in work {
            let r: Int32
            switch target {
            case .speakers: r = aud_set_speaker_raw(v)
            case .headphones: r = aud_set_headphone_raw(v)
            case .phonesMute: r = aud_set_headphone_mute(Int32(v))
            case .mute: r = aud_set_monitor_switch(AUD_SW_MUTE, Int32(v))
            case .dim: r = aud_set_monitor_switch(AUD_SW_DIM, Int32(v))
            case .mono: r = aud_set_monitor_switch(AUD_SW_MONO, Int32(v))
            case .polarity: r = aud_set_monitor_switch(AUD_SW_POLARITY, Int32(v))
            case .talkback: r = aud_set_monitor_switch(AUD_SW_TALKBACK, Int32(v))
            case .alt: r = aud_set_monitor_switch(AUD_SW_ALT, Int32(v))
            case .idButton: r = aud_set_id_button(Int32(v))
            }
            if r != 0 { status = r }
        }
        let pid = aud_current_pid()
        DispatchQueue.main.async { self.onResult?(status, pid) }
    }
}
