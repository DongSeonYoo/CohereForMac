import Foundation
import NaturalLanguage

/// Pipe I/O stays off the main actor and the cooperative thread pool.
private final class TranslationWorker: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.local.cohere.translation")
    private var process: Process?
    private var input: FileHandle?
    private var output: FileHandle?
    private var readBuffer = Data()
    private var startupDeadline = Date.distantPast
    private var isShuttingDown = false

    deinit {
        stop()
    }

    private func start() throws {
        if isShuttingDown { return }
        if process?.isRunning == true { return }
        let dir = BackendManager.resolveBackendDir()
        let child = Process()
        child.executableURL = dir.appendingPathComponent(".venv/bin/python")
        child.arguments = [
            dir.appendingPathComponent("translate.py").path,
            "--parent-pid", String(ProcessInfo.processInfo.processIdentifier),
        ]
        var env = ProcessInfo.processInfo.environment
        env["PYTHONUNBUFFERED"] = "1"
        env["HF_HUB_DISABLE_PROGRESS_BARS"] = "1"
        child.environment = env

        let stdin = Pipe(), stdout = Pipe()
        child.standardInput = stdin
        child.standardOutput = stdout
        try child.run()
        startupDeadline = Date().addingTimeInterval(45)
        readBuffer.removeAll(keepingCapacity: false)
        input = stdin.fileHandleForWriting
        output = stdout.fileHandleForReading
        _ = fcntl(stdin.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        process = child
    }

    func prepare() {
        queue.async { try? self.start() }
    }

    func stop() {
        queue.sync {
            self.isShuttingDown = true
            self.terminateLocked()
        }
    }

    private func terminateLocked() {
        try? input?.close()
        input = nil
        output = nil
        readBuffer.removeAll(keepingCapacity: false)
        if let child = process, child.isRunning {
            child.terminate()
            let deadline = Date().addingTimeInterval(1.0)
            while child.isRunning && Date() < deadline {
                usleep(50_000)
            }
            if child.isRunning {
                kill(child.processIdentifier, SIGKILL)
            }
        }
        process = nil
    }

    func translate(_ request: Data) async -> String? {
        await withCheckedContinuation { continuation in
            queue.async {
                guard !self.isShuttingDown else {
                    continuation.resume(returning: nil)
                    return
                }
                for _ in 0..<2 {
                    if self.isShuttingDown { break }
                    do {
                        try self.start()
                        if let text = try self.exchange(request) {
                            continuation.resume(returning: text)
                            return
                        }
                    } catch {}
                    NSLog("Translation worker unavailable or timed out. Resetting worker.")
                    self.terminateLocked()
                }
                continuation.resume(returning: nil)
            }
        }
    }

    private func exchange(_ request: Data) throws -> String? {
        guard let input, let output else { return nil }
        try input.write(contentsOf: request)
        var descriptor = pollfd(fd: output.fileDescriptor, events: Int16(POLLIN), revents: 0)
        while true {
            if let newlineIdx = readBuffer.firstIndex(of: 10) {
                let line = readBuffer.subdata(in: readBuffer.startIndex..<newlineIdx)
                readBuffer.removeSubrange(readBuffer.startIndex...newlineIdx)
                return try JSONDecoder().decode(String.self, from: line)
            }
            let timeout = max(5.0, startupDeadline.timeIntervalSinceNow)
            guard poll(&descriptor, 1, Int32(timeout * 1000)) > 0 else { return nil }
            startupDeadline = .distantPast
            let chunk = output.availableData
            guard !chunk.isEmpty else { return nil }
            readBuffer.append(chunk)
        }
    }
}

actor LocalTranslator {
    private let worker = TranslationWorker()
    private var lastNonTargetLanguage: String?

    func prepare() { worker.prepare() }
    nonisolated func stop() { worker.stop() }
    func detectLanguage(
        for text: String,
        hintLanguage: String,
        targetLanguage: String
    ) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // If the user pinned an explicit ASR source language (not "auto"), trust it.
        if hintLanguage != "auto" && !hintLanguage.isEmpty {
            return normalizeCode(hintLanguage)
        }

        // Fast, high-accuracy Unicode script checks for East Asian / non-Latin scripts.
        var hasHangul = false
        var hasKana = false
        var hasHan = false
        var hasGreek = false
        var hasArabic = false

        for scalar in trimmed.unicodeScalars {
            let v = scalar.value
            if (0xAC00...0xD7AF).contains(v) || (0x3131...0x318E).contains(v) {
                hasHangul = true
            } else if (0x3040...0x30FF).contains(v) || (0x31F0...0x31FF).contains(v) {
                hasKana = true
            } else if (0x4E00...0x9FFF).contains(v) || (0x3400...0x4DBF).contains(v) {
                hasHan = true
            } else if (0x0370...0x03FF).contains(v) {
                hasGreek = true
            } else if (0x0600...0x06FF).contains(v) {
                hasArabic = true
            }
        }

        if hasHangul && !hasKana {
            return "ko"
        }
        if hasKana {
            lastNonTargetLanguage = "ja"
            return "ja"
        }
        if hasGreek {
            lastNonTargetLanguage = "el"
            return "el"
        }
        if hasArabic {
            lastNonTargetLanguage = "ar"
            return "ar"
        }
        // Short Kanji-only Japanese words (e.g., "確認完了") right after Japanese speech: keep "ja".
        if hasHan && !hasHangul && lastNonTargetLanguage == "ja" {
            return "ja"
        }

        let recognizer = NLLanguageRecognizer()
        recognizer.processString(trimmed)
        if let dominant = recognizer.dominantLanguage {
            let mapped = mapNLLanguage(dominant)
            guard !mapped.isEmpty else { return nil }
            if mapped != normalizeCode(targetLanguage) {
                lastNonTargetLanguage = mapped
            }
            return mapped
        }

        if hasHan {
            return "zh-Hans"
        }
        return nil
    }

    func translate(
        _ text: String,
        hintLanguage: String,
        targetLanguage: String
    ) async -> (translated: String, sourceCode: String)? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, targetLanguage != "off" else { return nil }

        let normTarget = normalizeCode(targetLanguage)
        guard let sourceCode = detectLanguage(
            for: trimmed,
            hintLanguage: hintLanguage,
            targetLanguage: normTarget
        ) else {
            return nil
        }

        if sameBaseLanguage(sourceCode, normTarget) {
            return nil
        }

        guard let data = try? JSONEncoder().encode([sourceCode, normTarget, trimmed]),
              let text = await worker.translate(data + [10]), !text.isEmpty else { return nil }
        return (text, sourceCode)
    }

    func resetContext() {
        lastNonTargetLanguage = nil
    }

    private func normalizeCode(_ code: String) -> String {
        switch code.lowercased() {
        case "zh", "zh-cn", "zh-hans": return "zh-Hans"
        case "zh-tw", "zh-hant": return "zh-Hant"
        default: return code.lowercased()
        }
    }

    private func sameBaseLanguage(_ a: String, _ b: String) -> Bool {
        let baseA = a.split(separator: "-").first.map(String.init)?.lowercased() ?? a.lowercased()
        let baseB = b.split(separator: "-").first.map(String.init)?.lowercased() ?? b.lowercased()
        return baseA == baseB
    }

    private func mapNLLanguage(_ lang: NLLanguage) -> String {
        switch lang {
        case .japanese: return "ja"
        case .korean: return "ko"
        case .english: return "en"
        case .simplifiedChinese: return "zh-Hans"
        case .traditionalChinese: return "zh-Hant"
        case .spanish: return "es"
        case .french: return "fr"
        case .german: return "de"
        case .italian: return "it"
        case .portuguese: return "pt"
        case .dutch: return "nl"
        case .polish: return "pl"
        case .vietnamese: return "vi"
        case .arabic: return "ar"
        case .greek: return "el"
        default: return ""
        }
    }
}
