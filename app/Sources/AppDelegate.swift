import AppKit
import Darwin
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private let viewModel = CaptionViewModel()
    private var panel: SubtitlePanel?
    private var statusItem: NSStatusItem?
    private var audioCapture = ChromeAudioCapture()
    private var backendManager: BackendManager?
    private var sigtermSource: DispatchSourceSignal?
    private var keyMonitor: Any?

    private let frameDefaultsKey = "SubtitlePanelFrame"

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)

        setupSignalHandlers()
        setupMainMenu()
        setupKeyMonitor()
        setupPanel()
        setupMenuBar()
        wireCallbacks()
        startBackendAndCapture()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showPanelOnCurrentScreen()
        return true
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        if let panel, !panel.isVisible {
            showPanelOnCurrentScreen()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
            keyMonitor = nil
        }
        savePanelFrame()
        audioCapture.stop()
        backendManager?.stop()
    }

    private func setupMainMenu() {
        let mainMenu = NSMenu()
        let appMenuItem = NSMenuItem()
        mainMenu.addItem(appMenuItem)

        let appMenu = NSMenu(title: "Cohere")
        let hideWindowItem = NSMenuItem(
            title: "자막 팝업 숨기기",
            action: #selector(menuHideWindow),
            keyEquivalent: "w"
        )
        hideWindowItem.target = self
        appMenu.addItem(hideWindowItem)
        appMenu.addItem(.separator())

        let quitItem = NSMenuItem(
            title: "Cohere 종료",
            action: #selector(menuQuit),
            keyEquivalent: "q"
        )
        quitItem.target = self
        appMenu.addItem(quitItem)

        appMenuItem.submenu = appMenu
        NSApp.mainMenu = mainMenu
    }

    private func setupKeyMonitor() {
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            if flags == .command, let chars = event.charactersIgnoringModifiers?.lowercased() {
                if chars == "q" {
                    NSApp.terminate(nil)
                    return nil
                }
                if chars == "w" {
                    self?.menuHideWindow()
                    return nil
                }
            }
            return event
        }
    }

    private func setupSignalHandlers() {
        signal(SIGTERM, SIG_IGN)
        let src = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        src.setEventHandler {
            NSApp.terminate(nil)
        }
        src.resume()
        sigtermSource = src
    }

    private func showPanelOnCurrentScreen() {
        guard let panel else { return }
        if !isFrameVisibleOnAnyScreen(panel.frame) {
            panel.setFrame(defaultPanelFrame(), display: true)
        }
        panel.orderFrontRegardless()
        rebuildMenu()
    }

    private func isFrameVisibleOnAnyScreen(_ frame: NSRect) -> Bool {
        NSScreen.screens.contains { screen in
            let intersection = screen.visibleFrame.intersection(frame)
            return !intersection.isNull && intersection.width >= 120 && intersection.height >= 40
        }
    }

    // MARK: - Setup


    private func setupPanel() {
        let initialFrame = loadSavedPanelFrame() ?? defaultPanelFrame()
        let panel = SubtitlePanel(contentRect: initialFrame)
        panel.delegate = self
        panel.onHideRequest = { [weak self] in self?.menuHideWindow() }
        panel.contentView = NSHostingView(rootView: SubtitleOverlayView(vm: viewModel))
        panel.orderFrontRegardless()
        self.panel = panel
    }

    private func defaultPanelFrame() -> NSRect {
        let screen = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let width: CGFloat = min(760, screen.width - 80)
        let height: CGFloat = 152
        let x = screen.midX - width / 2
        let y = screen.minY + 56
        return NSRect(x: x, y: y, width: width, height: height)
    }

    private func loadSavedPanelFrame() -> NSRect? {
        guard let str = UserDefaults.standard.string(forKey: frameDefaultsKey) else { return nil }
        let rect = NSRectFromString(str)
        guard rect.width >= 300, rect.height >= 80, isFrameVisibleOnAnyScreen(rect) else { return nil }
        return rect
    }

    private func savePanelFrame() {
        guard let panel else { return }
        UserDefaults.standard.set(NSStringFromRect(panel.frame), forKey: frameDefaultsKey)
    }

    func windowDidMove(_ notification: Notification) { savePanelFrame() }
    func windowDidResize(_ notification: Notification) { savePanelFrame() }

    // MARK: - Menu Bar

    private func setupMenuBar() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem = item
        updateStatusIcon()
        rebuildMenu()
    }

    private func updateStatusIcon() {
        guard let button = statusItem?.button else { return }
        let symbolName = viewModel.isCapturing ? "captions.bubble.fill" : "captions.bubble"
        let img = NSImage(systemSymbolName: symbolName, accessibilityDescription: "Cohere")
        img?.isTemplate = true
        button.image = img
    }

    private func rebuildMenu() {
        let menu = NSMenu()

        // Status Header
        let statusTitle: String
        switch viewModel.backendState {
        case .starting: statusTitle = "상태: 서버 시작 중..."
        case .loading(let msg): statusTitle = "상태: \(msg)"
        case .error(let msg): statusTitle = "오류: \(msg)"
        case .ready:
            let cap = viewModel.isCapturing ? "캡처 중" : "일시 정지"
            let tr = viewModel.isTranslationEnabled ? " · \(TranslationTargetOption.shortBadge(for: viewModel.translationTarget))" : ""
            let lat = viewModel.lastLatencyMs > 0 ? " · \(Int(viewModel.lastLatencyMs))ms" : ""
            statusTitle = "상태: \(cap) (\(viewModel.selectedModel.shortBadge)\(tr)\(lat))"
        }
        let headerItem = NSMenuItem(title: statusTitle, action: nil, keyEquivalent: "")
        headerItem.isEnabled = false
        menu.addItem(headerItem)
        menu.addItem(.separator())

        // Capture toggle
        let toggleItem = NSMenuItem(
            title: viewModel.isCapturing ? "실시간 자막 일시 정지" : "실시간 자막 시작",
            action: #selector(menuToggleCapture),
            keyEquivalent: ""
        )
        toggleItem.target = self
        menu.addItem(toggleItem)

        // Show / Hide overlay
        let isVisible = panel?.isVisible ?? false
        let showItem = NSMenuItem(
            title: isVisible ? "자막 팝업 숨기기" : "자막 팝업 보이기",
            action: #selector(menuToggleWindow),
            keyEquivalent: ""
        )
        showItem.target = self
        menu.addItem(showItem)

        let clearItem = NSMenuItem(title: "자막 지우기", action: #selector(menuClearCaptions), keyEquivalent: "")
        clearItem.target = self
        menu.addItem(clearItem)

        menu.addItem(.separator())

        // Audio Source submenu
        let sourceItem = NSMenuItem(title: "오디오 소스", action: nil, keyEquivalent: "")
        let sourceMenu = NSMenu()
        for mode in AudioCaptureMode.allCases {
            let item = NSMenuItem(title: mode.label, action: #selector(menuSelectCaptureMode(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = mode.rawValue
            item.state = (viewModel.captureMode == mode) ? .on : .off
            sourceMenu.addItem(item)
        }
        sourceItem.submenu = sourceMenu
        menu.addItem(sourceItem)

        // Model submenu
        let modelItem = NSMenuItem(title: "모델 선택 (Cohere Transcribe 2)", action: nil, keyEquivalent: "")
        let modelMenu = NSMenu()
        for preset in ModelPreset.allCases {
            let item = NSMenuItem(title: preset.label, action: #selector(menuSelectModel(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = preset.rawValue
            item.state = (viewModel.selectedModel == preset) ? .on : .off
            modelMenu.addItem(item)
        }
        modelItem.submenu = modelMenu
        menu.addItem(modelItem)

        // Language submenu
        let langItem = NSMenuItem(title: "음성 인식 언어 (기본: 자동 감지)", action: nil, keyEquivalent: "")
        let langMenu = NSMenu()
        for lang in LanguageOption.all {
            let item = NSMenuItem(title: lang.label, action: #selector(menuSelectLanguage(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = lang.code
            item.state = (viewModel.selectedLanguage == lang.code) ? .on : .off
            langMenu.addItem(item)
        }
        langItem.submenu = langMenu
        menu.addItem(langItem)

        // Translation Target submenu
        let trItem = NSMenuItem(title: "번역 모드 (타겟 언어)", action: nil, keyEquivalent: "")
        let trMenu = NSMenu()
        for opt in TranslationTargetOption.all {
            let item = NSMenuItem(title: opt.label, action: #selector(menuSelectTranslationTarget(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = opt.code
            item.state = (viewModel.translationTarget == opt.code) ? .on : .off
            trMenu.addItem(item)
        }
        trItem.submenu = trMenu
        menu.addItem(trItem)

        let showOrigItem = NSMenuItem(
            title: "번역 시 원문 함께 표시",
            action: #selector(menuToggleShowOriginal),
            keyEquivalent: ""
        )
        showOrigItem.target = self
        showOrigItem.state = viewModel.showOriginalWithTranslation ? .on : .off
        menu.addItem(showOrigItem)

        // Transcript Mode submenu
        let modeItem = NSMenuItem(title: "자막 스타일", action: nil, keyEquivalent: "")
        let modeMenu = NSMenu()
        for tmode in TranscriptMode.allCases {
            let item = NSMenuItem(title: tmode.label, action: #selector(menuSelectTranscriptMode(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = tmode.rawValue
            item.state = (viewModel.transcriptMode == tmode) ? .on : .off
            modeMenu.addItem(item)
        }
        modeItem.submenu = modeMenu
        menu.addItem(modeItem)

        menu.addItem(.separator())

        // Click-through lock
        let lockItem = NSMenuItem(
            title: "마우스 클릭 통과 (영상 클릭 방해 방지)",
            action: #selector(menuToggleClickThrough),
            keyEquivalent: ""
        )
        lockItem.target = self
        lockItem.state = viewModel.isClickThrough ? .on : .off
        menu.addItem(lockItem)

        // Opacity submenu
        let opacityItem = NSMenuItem(title: "배경 투명도", action: nil, keyEquivalent: "")
        let opacityMenu = NSMenu()
        for (label, val) in [("진하게 (90%)", 0.90), ("기본 (78%)", 0.78), ("반투명 (60%)", 0.60), ("연하게 (42%)", 0.42)] {
            let item = NSMenuItem(title: label, action: #selector(menuSelectOpacity(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = val
            item.state = abs(viewModel.backgroundOpacity - val) < 0.05 ? .on : .off
            opacityMenu.addItem(item)
        }
        opacityItem.submenu = opacityMenu
        menu.addItem(opacityItem)

        let resetPosItem = NSMenuItem(title: "팝업 위치 초기화", action: #selector(menuResetPosition), keyEquivalent: "")
        resetPosItem.target = self
        menu.addItem(resetPosItem)

        let permItem = NSMenuItem(title: "시스템 오디오 권한 설정 열기", action: #selector(menuOpenPrivacySettings), keyEquivalent: "")
        permItem.target = self
        menu.addItem(permItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "Cohere 종료", action: #selector(menuQuit), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        statusItem?.menu = menu
    }

    // MARK: - Wiring

    private func wireCallbacks() {
        viewModel.onToggleCapture = { [weak self] in self?.toggleCapture() }
        viewModel.onModelChanged = { [weak self] preset in self?.applyModel(preset) }
        viewModel.onLanguageChanged = { [weak self] code in self?.applyLanguage(code) }
        viewModel.onTranslationTargetChanged = { [weak self] target in
            self?.viewModel.setTranslationTarget(target)
            self?.rebuildMenu()
        }
        viewModel.onTranscriptModeChanged = { [weak self] mode in self?.applyTranscriptMode(mode) }
        viewModel.onCaptureModeChanged = { [weak self] mode in self?.applyCaptureMode(mode) }
        viewModel.onClearCaptions = { [weak self] in self?.clearCaptions() }
        viewModel.onHideWindow = { [weak self] in
            self?.panel?.orderOut(nil)
            self?.rebuildMenu()
        }
        viewModel.onOpenAudioPrivacySettings = { [weak self] in self?.openAudioPrivacySettings() }

        audioCapture.onAudioChunk = { [weak self] data in
            self?.backendManager?.sendAudioChunk(data)
        }
        audioCapture.onStatusChange = { [weak self] message in
            Task { @MainActor in
                self?.viewModel.permissionError = nil
                self?.viewModel.captureStatusMessage = message
                self?.rebuildMenu()
            }
        }
        audioCapture.onError = { [weak self] message, isPermission in
            Task { @MainActor in
                if isPermission {
                    self?.viewModel.permissionError = message
                    self?.viewModel.isCapturing = false
                    self?.audioCapture.stop()
                } else {
                    self?.viewModel.captureStatusMessage = message
                }
                self?.updateStatusIcon()
                self?.rebuildMenu()
            }
        }
    }

    private func startBackendAndCapture() {
        let backendDir = BackendManager.resolveBackendDir()
        let manager = BackendManager(backendDir: backendDir)
        manager.onStatus = { [weak self] state in
            Task { @MainActor in
                self?.viewModel.backendState = state
                self?.rebuildMenu()
            }
        }
        manager.onCaption = { [weak self] finalized, stable, interim, latencyMs in
            Task { @MainActor in
                self?.viewModel.applyCaptionUpdate(
                    finalizedAppend: finalized,
                    stable: stable,
                    interim: interim,
                    latencyMs: latencyMs
                )
            }
        }
        manager.onLevel = { [weak self] rms, isSpeech in
            Task { @MainActor in
                self?.viewModel.audioLevel = rms
                self?.viewModel.isSpeechActive = isSpeech
            }
        }
        backendManager = manager
        manager.start(
            model: viewModel.selectedModel,
            language: viewModel.selectedLanguage,
            mode: viewModel.transcriptMode
        )

        startCapture()
    }

    private func startCapture() {
        viewModel.permissionError = nil
        viewModel.isCapturing = true
        audioCapture.start(mode: viewModel.captureMode)
        updateStatusIcon()
        rebuildMenu()
    }

    private func stopCapture() {
        viewModel.isCapturing = false
        viewModel.isSpeechActive = false
        audioCapture.stop()
        backendManager?.sendFlush()
        updateStatusIcon()
        rebuildMenu()
    }

    private func toggleCapture() {
        if viewModel.isCapturing {
            stopCapture()
        } else {
            startCapture()
        }
    }

    private func applyModel(_ preset: ModelPreset) {
        viewModel.selectedModel = preset
        backendManager?.configure(model: preset)
        rebuildMenu()
    }

    private func applyLanguage(_ code: String) {
        viewModel.selectedLanguage = code
        backendManager?.configure(language: code)
        rebuildMenu()
    }

    private func applyTranscriptMode(_ mode: TranscriptMode) {
        viewModel.transcriptMode = mode
        backendManager?.configure(mode: mode)
        rebuildMenu()
    }

    private func applyCaptureMode(_ mode: AudioCaptureMode) {
        viewModel.captureMode = mode
        audioCapture.updateMode(mode)
        rebuildMenu()
    }

    private func clearCaptions() {
        viewModel.clear()
        backendManager?.sendReset()
    }

    private func openAudioPrivacySettings() {
        let urls = [
            "x-apple.systempreferences:com.apple.preference.security?Privacy_AudioCapture",
            "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture",
        ]
        for str in urls {
            if let url = URL(string: str), NSWorkspace.shared.open(url) {
                return
            }
        }
    }

    // MARK: - Menu Actions

    @objc private func menuToggleCapture() { toggleCapture() }

    @objc private func menuToggleWindow() {
        guard let panel else { return }
        if panel.isVisible {
            panel.orderOut(nil)
            rebuildMenu()
        } else {
            showPanelOnCurrentScreen()
        }
    }

    @objc private func menuClearCaptions() { clearCaptions() }

    @objc private func menuSelectCaptureMode(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let mode = AudioCaptureMode(rawValue: raw) else { return }
        applyCaptureMode(mode)
    }

    @objc private func menuSelectModel(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let preset = ModelPreset(rawValue: raw) else { return }
        applyModel(preset)
    }

    @objc private func menuSelectLanguage(_ sender: NSMenuItem) {
        guard let code = sender.representedObject as? String else { return }
        applyLanguage(code)
    }

    @objc private func menuSelectTranslationTarget(_ sender: NSMenuItem) {
        guard let target = sender.representedObject as? String else { return }
        viewModel.setTranslationTarget(target)
        rebuildMenu()
    }

    @objc private func menuToggleShowOriginal() {
        viewModel.showOriginalWithTranslation.toggle()
        rebuildMenu()
    }

    @objc private func menuSelectTranscriptMode(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let mode = TranscriptMode(rawValue: raw) else { return }
        applyTranscriptMode(mode)
    }

    @objc private func menuToggleClickThrough() {
        viewModel.isClickThrough.toggle()
        panel?.ignoresMouseEvents = viewModel.isClickThrough
        rebuildMenu()
    }

    @objc private func menuSelectOpacity(_ sender: NSMenuItem) {
        guard let val = sender.representedObject as? Double else { return }
        viewModel.backgroundOpacity = val
        rebuildMenu()
    }

    @objc private func menuResetPosition() {
        panel?.setFrame(defaultPanelFrame(), display: true, animate: true)
        savePanelFrame()
    }

    @objc private func menuOpenPrivacySettings() { openAudioPrivacySettings() }

    @objc private func menuHideWindow() {
        panel?.orderOut(nil)
        rebuildMenu()
    }

    @objc private func menuQuit() {
        NSApp.terminate(nil)
    }
}
