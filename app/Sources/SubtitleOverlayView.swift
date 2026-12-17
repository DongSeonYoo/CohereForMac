import AppKit
import SwiftUI

final class SubtitlePanel: NSPanel {
    var onHideRequest: (() -> Void)?

    init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel, .resizable],
            backing: .buffered,
            defer: false
        )
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isMovableByWindowBackground = true
        hidesOnDeactivate = false
        minSize = NSSize(width: 380, height: 92)
        maxSize = NSSize(width: 1400, height: 560)
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown {
            NSApp.activate(ignoringOtherApps: true)
            makeKey()
        }
        super.sendEvent(event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags == .command, let chars = event.charactersIgnoringModifiers?.lowercased() {
            if chars == "q" {
                NSApp.terminate(nil)
                return true
            }
            if chars == "w" {
                onHideRequest?()
                return true
            }
        }
        return super.performKeyEquivalent(with: event)
    }
}

private struct VisualEffectBlur: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .hudWindow
        view.blendingMode = .behindWindow
        view.state = .active
        view.appearance = NSAppearance(named: .darkAqua)
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}

struct SubtitleOverlayView: View {
    @ObservedObject var vm: CaptionViewModel
    @State private var isHovering = false
    @State private var copiedFeedback = false

    private var statusColor: Color {
        switch vm.backendState {
        case .error:
            return .red
        case .starting, .loading:
            return .orange
        case .ready:
            if vm.permissionError != nil { return .red }
            if !vm.isCapturing { return .gray }
            return vm.isSpeechActive ? .green : .teal
        }
    }

    private var statusSummary: String {
        switch vm.backendState {
        case .starting:
            return "엔진 시작 중..."
        case .loading(let msg):
            return msg
        case .error(let msg):
            return msg
        case .ready:
            if !vm.isCapturing { return "일시 정지됨" }
            return vm.captureStatusMessage
        }
    }

    var body: some View {
        ZStack(alignment: .top) {
            // Glassmorphic dark background
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color.black.opacity(vm.backgroundOpacity))
                .background(
                    VisualEffectBlur()
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(
                            Color.white.opacity(isHovering ? 0.22 : 0.10),
                            lineWidth: 1
                        )
                )

            VStack(spacing: 0) {
                let showHeader = isHovering || vm.backendState != .ready || vm.permissionError != nil || !vm.hasAnyCaptionText
                headerBar
                    .opacity(showHeader ? 1.0 : 0.0)
                    .animation(.easeInOut(duration: 0.16), value: showHeader)

                contentArea
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        }
        .onHover { hovering in
            isHovering = hovering
        }
    }

    private var headerBar: some View {
        HStack(spacing: 7) {
            // Live status indicator
            HStack(spacing: 6) {
                Circle()
                    .fill(statusColor)
                    .frame(width: 8, height: 8)
                    .shadow(color: statusColor.opacity(0.8), radius: vm.isSpeechActive ? 4 : 0)

                Text(statusSummary)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(.white.opacity(0.75))
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: 6)

                if vm.lastLatencyMs > 0 && vm.backendState == .ready {
                    Text("\(Int(vm.lastLatencyMs))ms")
                        .font(.system(size: 10, weight: .regular, design: .monospaced))
                        .foregroundColor(.white.opacity(0.45))
                }
            }
            .frame(height: 22)
            .contentShape(Rectangle())
            .gesture(WindowDragGesture())

            // Quick Model Switcher Pill
            Button {
                let next: ModelPreset = vm.selectedModel == .nano ? .full : .nano
                vm.selectedModel = next
                vm.onModelChanged?(next)
            } label: {
                Text(vm.selectedModel.shortBadge)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundColor(.white.opacity(0.92))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.white.opacity(0.15)))
            }
            .buttonStyle(.plain)
            .help("클릭하여 Nano(450M) ↔ 2.0(2B) 모델 전환")

            // Input ASR Language Menu
            Menu {
                ForEach(LanguageOption.all) { lang in
                    Button {
                        vm.selectedLanguage = lang.code
                        vm.onLanguageChanged?(lang.code)
                    } label: {
                        HStack {
                            Text(lang.label)
                            if vm.selectedLanguage == lang.code {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            } label: {
                Text(LanguageOption.shortLabel(for: vm.selectedLanguage))
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundColor(.white.opacity(0.88))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.white.opacity(0.14)))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("음성 인식 언어 (기본: 자동 감지)")

            // Translation Mode Target Menu Pill
            Menu {
                ForEach(TranslationTargetOption.all) { opt in
                    Button {
                        vm.onTranslationTargetChanged?(opt.code)
                    } label: {
                        HStack {
                            Text(opt.label)
                            if vm.translationTarget == opt.code {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
                Divider()
                Button {
                    vm.showOriginalWithTranslation.toggle()
                } label: {
                    HStack {
                        Text("번역 시 원문 함께 보기")
                        if vm.showOriginalWithTranslation {
                            Image(systemName: "checkmark")
                        }
                    }
                }
            } label: {
                Text(TranslationTargetOption.shortBadge(for: vm.translationTarget))
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundColor(vm.isTranslationEnabled ? Color(red: 0.56, green: 0.96, blue: 0.80) : .white.opacity(0.75))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(
                        Capsule().fill(
                            vm.isTranslationEnabled
                                ? Color(red: 0.16, green: 0.52, blue: 0.40).opacity(0.45)
                                : Color.white.opacity(0.12)
                        )
                    )
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("실시간 번역 타겟 언어 선택")

            // Font size controls
            HStack(spacing: 3) {
                Button {
                    vm.fontSize = max(13, vm.fontSize - 2)
                } label: {
                    Image(systemName: "textformat.size.smaller")
                        .font(.system(size: 11))
                        .foregroundColor(.white.opacity(0.75))
                        .frame(width: 20, height: 20)
                }
                .buttonStyle(.plain)
                .help("글자 작게")

                Button {
                    vm.fontSize = min(34, vm.fontSize + 2)
                } label: {
                    Image(systemName: "textformat.size.larger")
                        .font(.system(size: 11))
                        .foregroundColor(.white.opacity(0.75))
                        .frame(width: 20, height: 20)
                }
                .buttonStyle(.plain)
                .help("글자 크게")
            }

            // Copy transcript
            Button {
                let text = vm.allTranscriptText
                if !text.isEmpty {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                    copiedFeedback = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                        copiedFeedback = false
                    }
                }
            } label: {
                Image(systemName: copiedFeedback ? "checkmark" : "doc.on.doc")
                    .font(.system(size: 11))
                    .foregroundColor(copiedFeedback ? .green : .white.opacity(0.75))
                    .frame(width: 20, height: 20)
            }
            .buttonStyle(.plain)
            .help("자막 복사")

            // Clear captions
            Button {
                vm.onClearCaptions?()
            } label: {
                Image(systemName: "trash")
                    .font(.system(size: 11))
                    .foregroundColor(.white.opacity(0.75))
                    .frame(width: 20, height: 20)
            }
            .buttonStyle(.plain)
            .help("자막 지우기")

            // Pause / Resume
            Button {
                vm.onToggleCapture?()
            } label: {
                Image(systemName: vm.isCapturing ? "pause.fill" : "play.fill")
                    .font(.system(size: 11))
                    .foregroundColor(.white.opacity(0.9))
                    .frame(width: 20, height: 20)
            }
            .buttonStyle(.plain)
            .help(vm.isCapturing ? "캡처 일시 정지" : "캡처 재개")

            // Hide window
            Button {
                vm.onHideWindow?()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundColor(.white.opacity(0.65))
                    .frame(width: 20, height: 20)
            }
            .buttonStyle(.plain)
            .help("자막 창 숨기기 (메뉴바에서 다시 열기)")
        }
        .padding(.bottom, 6)
    }

    @ViewBuilder
    private var contentArea: some View {
        if let permErr = vm.permissionError {
            VStack(alignment: .leading, spacing: 8) {
                Text(permErr)
                    .font(.system(size: 13))
                    .foregroundColor(.white.opacity(0.92))
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    Button("시스템 설정 열기") {
                        vm.onOpenAudioPrivacySettings?()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)

                    Button("다시 시도") {
                        vm.permissionError = nil
                        vm.onToggleCapture?()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else if !vm.hasAnyCaptionText {
            HStack(spacing: 8) {
                if case .loading = vm.backendState {
                    ProgressView()
                        .controlSize(.small)
                        .colorScheme(.dark)
                } else if case .starting = vm.backendState {
                    ProgressView()
                        .controlSize(.small)
                        .colorScheme(.dark)
                }
                Text(placeholderText)
                    .font(.system(size: max(14, vm.fontSize * 0.78), weight: .regular))
                    .foregroundColor(.white.opacity(0.55))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            .contentShape(Rectangle())
            .gesture(WindowDragGesture())
        } else {
            ScrollViewReader { proxy in
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 7) {
                        ForEach(vm.finalizedLines.suffix(8)) { line in
                            finalizedLineView(line)
                        }

                        if !vm.stableText.isEmpty || !vm.interimText.isEmpty {
                            liveSegmentView
                        }

                        Color.clear
                            .frame(height: 1)
                            .id("BOTTOM_ANCHOR")
                    }
                }
                .contentShape(Rectangle())
                .simultaneousGesture(WindowDragGesture())
                .onChange(of: vm.finalizedLines) { _, _ in
                    withAnimation(.easeOut(duration: 0.12)) {
                        proxy.scrollTo("BOTTOM_ANCHOR", anchor: .bottom)
                    }
                }
                .onChange(of: vm.interimText) { _, _ in
                    proxy.scrollTo("BOTTOM_ANCHOR", anchor: .bottom)
                }
                .onChange(of: vm.stableText) { _, _ in
                    proxy.scrollTo("BOTTOM_ANCHOR", anchor: .bottom)
                }
                .onChange(of: vm.liveTranslatedText) { _, _ in
                    proxy.scrollTo("BOTTOM_ANCHOR", anchor: .bottom)
                }
            }
        }
    }

    @ViewBuilder
    private func finalizedLineView(_ line: CaptionLine) -> some View {
        if vm.isTranslationEnabled, let translated = line.translatedText, !translated.isEmpty {
            VStack(alignment: .leading, spacing: 2) {
                Text(translated)
                    .font(.system(size: vm.fontSize, weight: .medium))
                    .foregroundColor(.white.opacity(0.92))
                    .shadow(color: .black.opacity(0.75), radius: 2, x: 0, y: 1)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)

                if vm.showOriginalWithTranslation {
                    Text(line.text)
                        .font(.system(size: max(12, vm.fontSize * 0.64), weight: .regular))
                        .foregroundColor(.white.opacity(0.52))
                        .shadow(color: .black.opacity(0.7), radius: 1, x: 0, y: 1)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        } else {
            Text(line.text)
                .font(.system(size: vm.fontSize, weight: .medium))
                .foregroundColor(.white.opacity(0.86))
                .shadow(color: .black.opacity(0.75), radius: 2, x: 0, y: 1)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder
    private var liveSegmentView: some View {
        if vm.isTranslationEnabled && !vm.liveTranslatedText.isEmpty {
            VStack(alignment: .leading, spacing: 2) {
                Text(vm.liveTranslatedText)
                    .font(.system(size: vm.fontSize, weight: .semibold))
                    .foregroundColor(.white)
                    .shadow(color: .black.opacity(0.8), radius: 2, x: 0, y: 1)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)

                if vm.showOriginalWithTranslation {
                    liveLineText
                        .font(.system(size: max(12, vm.fontSize * 0.64), weight: .regular))
                        .opacity(0.60)
                        .shadow(color: .black.opacity(0.7), radius: 1, x: 0, y: 1)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        } else {
            liveLineText
                .font(.system(size: vm.fontSize, weight: .semibold))
                .shadow(color: .black.opacity(0.8), radius: 2, x: 0, y: 1)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var liveLineText: Text {
        let stable = vm.stableText
        let interim = vm.interimText
        if !stable.isEmpty && !interim.isEmpty {
            let stablePart = Text(stable).foregroundColor(.white)
            let interimPart = Text(interim).foregroundColor(.white.opacity(0.68))
            return Text("\(stablePart)\(interimPart)")
        } else if !stable.isEmpty {
            return Text(stable).foregroundColor(.white)
        } else {
            return Text(interim).foregroundColor(.white.opacity(0.76))
        }
    }

    private var placeholderText: String {
        switch vm.backendState {
        case .starting, .loading:
            return "Cohere Transcribe 2 모델을 준비하고 있습니다..."
        case .error(let msg):
            return "오류: \(msg)"
        case .ready:
            if !vm.isCapturing {
                return "자막 캡처가 일시 정지되었습니다. 재생 버튼을 눌러 시작하세요."
            }
            let targetHint = vm.isTranslationEnabled
                ? " (\(TranslationTargetOption.shortBadge(for: vm.translationTarget)) 실시간 번역)"
                : ""
            return vm.captureMode == .chromeOnly
                ? "Google Chrome에서 영상을 재생하면 여기에 실시간 자막이 표시됩니다\(targetHint)."
                : "소리가 재생되면 여기에 실시간 자막이 표시됩니다\(targetHint)."
        }
    }
}
