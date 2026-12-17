import Combine
import Foundation
import SwiftUI

enum AudioCaptureMode: String, CaseIterable, Identifiable {
    case chromeOnly = "chrome"
    case allSystem = "system"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .chromeOnly: return "Google Chrome만 캡처"
        case .allSystem: return "전체 시스템 오디오"
        }
    }
}

enum ModelPreset: String, CaseIterable, Identifiable {
    case nano = "nano"
    case full = "full"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .nano: return "Transcribe 2 Nano (450M · 초고속)"
        case .full: return "Transcribe 2.0 (2B · 최고 정확도)"
        }
    }

    var shortBadge: String {
        switch self {
        case .nano: return "Nano"
        case .full: return "2.0"
        }
    }
}

enum TranscriptMode: String, CaseIterable, Identifiable {
    case clean = "clean"
    case verbatim = "verbatim"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .clean: return "Clean (추임새 제거·문장 정리)"
        case .verbatim: return "Verbatim (발화 그대로)"
        }
    }
}

struct LanguageOption: Identifiable, Hashable {
    let code: String
    let label: String
    let shortLabel: String
    var id: String { code }

    static let all: [LanguageOption] = [
        LanguageOption(code: "auto", label: "자동 감지 (Auto)", shortLabel: "Auto"),
        LanguageOption(code: "ko", label: "한국어 (Korean)", shortLabel: "KO"),
        LanguageOption(code: "en", label: "English", shortLabel: "EN"),
        LanguageOption(code: "ja", label: "日本語 (Japanese)", shortLabel: "JA"),
        LanguageOption(code: "zh", label: "中文 (Chinese)", shortLabel: "ZH"),
        LanguageOption(code: "es", label: "Español", shortLabel: "ES"),
        LanguageOption(code: "fr", label: "Français", shortLabel: "FR"),
        LanguageOption(code: "de", label: "Deutsch", shortLabel: "DE"),
        LanguageOption(code: "it", label: "Italiano", shortLabel: "IT"),
        LanguageOption(code: "pt", label: "Português", shortLabel: "PT"),
        LanguageOption(code: "nl", label: "Nederlands", shortLabel: "NL"),
        LanguageOption(code: "pl", label: "Polski", shortLabel: "PL"),
        LanguageOption(code: "vi", label: "Tiếng Việt", shortLabel: "VI"),
        LanguageOption(code: "ar", label: "العربية", shortLabel: "AR"),
        LanguageOption(code: "el", label: "Ελληνικά", shortLabel: "EL"),
    ]

    static func shortLabel(for code: String) -> String {
        all.first(where: { $0.code == code })?.shortLabel ?? code.uppercased()
    }
}

struct TranslationTargetOption: Identifiable, Hashable {
    let code: String
    let label: String
    let shortBadge: String
    var id: String { code }

    static let all: [TranslationTargetOption] = [
        TranslationTargetOption(code: "off", label: "번역 끔 (원어 그대로)", shortBadge: "원어"),
        TranslationTargetOption(code: "ko", label: "한국어로 번역", shortBadge: "→ KO"),
        TranslationTargetOption(code: "en", label: "English로 번역", shortBadge: "→ EN"),
        TranslationTargetOption(code: "ja", label: "日本語로 번역", shortBadge: "→ JA"),
        TranslationTargetOption(code: "zh-Hans", label: "中文(간체)로 번역", shortBadge: "→ ZH"),
        TranslationTargetOption(code: "es", label: "Español로 번역", shortBadge: "→ ES"),
        TranslationTargetOption(code: "fr", label: "Français로 번역", shortBadge: "→ FR"),
        TranslationTargetOption(code: "de", label: "Deutsch로 번역", shortBadge: "→ DE"),
    ]

    static func shortBadge(for code: String) -> String {
        all.first(where: { $0.code == code })?.shortBadge ?? "→ \(code.uppercased())"
    }
}

struct CaptionLine: Identifiable, Equatable {
    let id: UUID
    let text: String
    var translatedText: String? = nil
    var detectedSourceLang: String? = nil
    let timestamp: Date
}

enum BackendState: Equatable {
    case starting
    case loading(String)
    case ready
    case error(String)
}

@MainActor
final class CaptionViewModel: ObservableObject {
    @Published var finalizedLines: [CaptionLine] = []
    @Published var stableText: String = ""
    @Published var interimText: String = ""
    @Published var liveTranslatedText: String = ""

    @Published var backendState: BackendState = .starting
    @Published var isCapturing: Bool = false
    @Published var captureStatusMessage: String = "초기화 중..."
    @Published var permissionError: String? = nil

    @Published var audioLevel: Double = 0.0
    @Published var isSpeechActive: Bool = false
    @Published var lastLatencyMs: Double = 0.0

    @Published var selectedModel: ModelPreset {
        didSet { UserDefaults.standard.set(selectedModel.rawValue, forKey: "selectedModel") }
    }
    @Published var selectedLanguage: String {
        didSet { UserDefaults.standard.set(selectedLanguage, forKey: "selectedLanguage") }
    }
    @Published var translationTarget: String {
        didSet { UserDefaults.standard.set(translationTarget, forKey: "translationTarget") }
    }
    @Published var showOriginalWithTranslation: Bool {
        didSet { UserDefaults.standard.set(showOriginalWithTranslation, forKey: "showOriginalWithTranslation") }
    }
    @Published var transcriptMode: TranscriptMode {
        didSet { UserDefaults.standard.set(transcriptMode.rawValue, forKey: "transcriptMode") }
    }
    @Published var captureMode: AudioCaptureMode {
        didSet { UserDefaults.standard.set(captureMode.rawValue, forKey: "captureMode") }
    }
    @Published var fontSize: Double {
        didSet { UserDefaults.standard.set(fontSize, forKey: "fontSize") }
    }
    @Published var backgroundOpacity: Double {
        didSet { UserDefaults.standard.set(backgroundOpacity, forKey: "backgroundOpacity") }
    }
    @Published var isClickThrough: Bool = false

    // Callbacks wired by AppDelegate
    var onToggleCapture: (() -> Void)?
    var onModelChanged: ((ModelPreset) -> Void)?
    var onLanguageChanged: ((String) -> Void)?
    var onTranslationTargetChanged: ((String) -> Void)?
    var onTranscriptModeChanged: ((TranscriptMode) -> Void)?
    var onCaptureModeChanged: ((AudioCaptureMode) -> Void)?
    var onClearCaptions: (() -> Void)?
    var onHideWindow: (() -> Void)?
    var onOpenAudioPrivacySettings: (() -> Void)?

    private let maxHistoryLines = 40
    private let translator = LocalTranslator()
    private var segmentID = UUID()
    private var translatedSource = ""
    private var liveSourceLanguage: String?
    private var pendingFinals: [(line: CaptionLine, hint: String)] = []
    private var isTranslating = false

    init() {
        let ud = UserDefaults.standard
        self.selectedModel = ModelPreset(rawValue: ud.string(forKey: "selectedModel") ?? "") ?? .nano
        self.selectedLanguage = ud.string(forKey: "selectedLanguage") ?? "auto"
        self.translationTarget = ud.string(forKey: "translationTarget") ?? "ko"
        if ud.object(forKey: "showOriginalWithTranslation") == nil {
            self.showOriginalWithTranslation = true
        } else {
            self.showOriginalWithTranslation = ud.bool(forKey: "showOriginalWithTranslation")
        }
        self.transcriptMode = TranscriptMode(rawValue: ud.string(forKey: "transcriptMode") ?? "") ?? .clean
        self.captureMode = AudioCaptureMode(rawValue: ud.string(forKey: "captureMode") ?? "") ?? .chromeOnly
        let savedFont = ud.double(forKey: "fontSize")
        self.fontSize = savedFont > 0 ? savedFont : 20.0
        let savedOpacity = ud.double(forKey: "backgroundOpacity")
        self.backgroundOpacity = savedOpacity > 0 ? savedOpacity : 0.78

        if isTranslationEnabled {
            Task { [translator] in await translator.prepare() }
        }
    }

    func setTranslationTarget(_ newTarget: String) {
        guard newTarget != translationTarget else { return }
        translationTarget = newTarget
        resetLiveSegment()
        pendingFinals.removeAll()
        for idx in finalizedLines.indices {
            finalizedLines[idx].translatedText = nil
            finalizedLines[idx].detectedSourceLang = nil
        }
        guard isTranslationEnabled else { return }
        pendingFinals = finalizedLines.suffix(8).map { ($0, selectedLanguage) }
        translateNext()
    }

    func applyCaptionUpdate(
        finalizedAppend: String,
        stable: String,
        interim: String,
        latencyMs: Double
    ) {
        let trimmedFinal = finalizedAppend.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedFinal.isEmpty {
            var line = CaptionLine(id: segmentID, text: trimmedFinal, timestamp: Date())
            if trimmedFinal == translatedSource && !liveTranslatedText.isEmpty {
                line.translatedText = liveTranslatedText
                line.detectedSourceLang = liveSourceLanguage
            } else if isTranslationEnabled {
                pendingFinals.append((line, selectedLanguage))
            }
            finalizedLines.append(line)
            if finalizedLines.count > maxHistoryLines {
                let expired = finalizedLines[0].id
                pendingFinals.removeAll { $0.line.id == expired }
                finalizedLines.removeFirst(finalizedLines.count - maxHistoryLines)
            }
        }

        stableText = stable
        interimText = interim
        if latencyMs > 0 {
            lastLatencyMs = latencyMs
        }

        if !trimmedFinal.isEmpty || combinedLiveText.isEmpty {
            resetLiveSegment()
        }
        translateNext()
    }

    private func resetLiveSegment() {
        segmentID = UUID()
        translatedSource = ""
        liveSourceLanguage = nil
        liveTranslatedText = ""
    }

    // Sample only the latest live text after each completion. Alternate with finals
    // so neither a continuous speaker nor a history refresh starves the other.
    private func translateNext(preferFinal: Bool = false) {
        guard isTranslationEnabled, !isTranslating else { return }
        let live = combinedLiveText
        let hasLive = !live.isEmpty && live != translatedSource
        let id: UUID, text: String, hint: String
        if let pending = pendingFinals.first, preferFinal || !hasLive {
            (id, text, hint) = (pending.line.id, pending.line.text, pending.hint)
        } else if hasLive {
            (id, text, hint) = (segmentID, live, selectedLanguage)
        } else {
            return
        }
        let target = translationTarget
        let wasLive = id == segmentID
        isTranslating = true
        Task { [weak self, translator] in
            let result = await translator.translate(text, hintLanguage: hint, targetLanguage: target)
            guard let self else { return }
            self.isTranslating = false
            if self.translationTarget == target {
                if id == self.segmentID {
                    self.translatedSource = text
                    self.liveSourceLanguage = result?.sourceCode
                    self.liveTranslatedText = result?.translated ?? ""
                } else if let idx = self.finalizedLines.firstIndex(where: { $0.id == id && $0.text == text }) {
                    // An in-flight live translation can finish after its segment was finalized.
                    self.pendingFinals.removeAll { $0.line.id == id }
                    self.finalizedLines[idx].translatedText = result?.translated
                    self.finalizedLines[idx].detectedSourceLang = result?.sourceCode
                }
            }
            self.translateNext(preferFinal: wasLive)
        }
    }

    func clear() {
        resetLiveSegment()
        pendingFinals.removeAll()
        finalizedLines.removeAll()
        stableText = ""
        interimText = ""
        Task { [translator] in
            await translator.resetContext()
        }
    }

    var combinedLiveText: String { stableText + interimText }

    var isTranslationEnabled: Bool {
        translationTarget != "off"
    }

    var allTranscriptText: String {
        var parts: [String] = []
        for line in finalizedLines {
            if isTranslationEnabled, let tr = line.translatedText, !tr.isEmpty {
                if showOriginalWithTranslation {
                    parts.append("\(tr)\n(\(line.text))")
                } else {
                    parts.append(tr)
                }
            } else {
                parts.append(line.text)
            }
        }
        let live = combinedLiveText
        if !live.isEmpty {
            if isTranslationEnabled && !liveTranslatedText.isEmpty {
                if showOriginalWithTranslation {
                    parts.append("\(liveTranslatedText)\n(\(live))")
                } else {
                    parts.append(liveTranslatedText)
                }
            } else {
                parts.append(live)
            }
        }
        return parts.joined(separator: "\n")
    }

    var hasAnyCaptionText: Bool {
        !finalizedLines.isEmpty || !stableText.isEmpty || !interimText.isEmpty
    }
}
