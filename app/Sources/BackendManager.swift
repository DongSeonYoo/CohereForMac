import Darwin
import Foundation

/// Launches and supervises the local Python MLX WebSocket server, and streams audio/captions over WebSocket.
final class BackendManager: @unchecked Sendable {
    var onStatus: ((BackendState) -> Void)?
    var onCaption: ((String, String, String, Double) -> Void)? // finalizedAppend, stable, interim, latencyMs
    var onLevel: ((Double, Bool) -> Void)? // rms, isSpeech

    private let backendDir: URL
    private let port: Int
    private var process: Process?
    private var wsTask: URLSessionWebSocketTask?
    private let session: URLSession
    private var isShuttingDown = false
    private var isProcessRunning = false
    private var isConnected = false
    private var isModelReady = false
    private var desiredModel: ModelPreset = .nano
    private var desiredLanguage: String = "auto"
    private var desiredMode: TranscriptMode = .clean
    private let stateQueue = DispatchQueue(label: "com.local.cohere-live-caption.backend")

    init(backendDir: URL, port: Int? = nil) {
        self.backendDir = backendDir
        self.port = port ?? BackendManager.findAvailablePort(preferred: 8765)
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 30
        self.session = URLSession(configuration: cfg)
    }

    static func resolveBackendDir() -> URL {
        if let envDir = ProcessInfo.processInfo.environment["COHERE_BACKEND_DIR"], !envDir.isEmpty {
            return URL(fileURLWithPath: envDir)
        }
        if let plistDir = Bundle.main.object(forInfoDictionaryKey: "CohereBackendDir") as? String,
           !plistDir.isEmpty,
           FileManager.default.fileExists(atPath: plistDir) {
            return URL(fileURLWithPath: plistDir)
        }
        // Fallback: ../backend relative to .app bundle
        let bundleParent = Bundle.main.bundleURL.deletingLastPathComponent()
        let sibling = bundleParent.appendingPathComponent("backend")
        if FileManager.default.fileExists(atPath: sibling.path) {
            return sibling
        }
        return URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("backend")
    }

    static func findAvailablePort(preferred: Int) -> Int {
        for candidate in [preferred, preferred + 1, preferred + 2, 0] {
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            guard fd >= 0 else { continue }
            defer { close(fd) }
            var opt: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &opt, socklen_t(MemoryLayout<Int32>.size))
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = in_port_t(UInt16(candidate).bigEndian)
            addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
            let bindResult = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            if bindResult == 0 {
                var boundAddr = sockaddr_in()
                var len = socklen_t(MemoryLayout<sockaddr_in>.size)
                _ = withUnsafeMutablePointer(to: &boundAddr) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        getsockname(fd, $0, &len)
                    }
                }
                return Int(UInt16(bigEndian: boundAddr.sin_port))
            }
        }
        return preferred
    }

    func start(model: ModelPreset, language: String, mode: TranscriptMode) {
        stateQueue.async { [weak self] in
            guard let self else { return }
            self.desiredModel = model
            self.desiredLanguage = language
            self.desiredMode = mode
            self.isShuttingDown = false
            self.launchPythonServer()
        }
    }

    func stop() {
        stateQueue.sync {
            self.isShuttingDown = true
            self.isProcessRunning = false
            self.isConnected = false
            self.isModelReady = false
            self.wsTask?.cancel(with: .goingAway, reason: nil)
            self.wsTask = nil
            if let proc = self.process, proc.isRunning {
                proc.terminate()
                let deadline = Date().addingTimeInterval(1.5)
                while proc.isRunning && Date() < deadline {
                    usleep(50_000)
                }
                if proc.isRunning {
                    kill(proc.processIdentifier, SIGKILL)
                }
            }
            self.process = nil
        }
    }

    func sendAudioChunk(_ data: Data) {
        stateQueue.async { [weak self] in
            guard let self, self.isConnected, self.isModelReady, let ws = self.wsTask else { return }
            ws.send(.data(data)) { _ in }
        }
    }

    func configure(model: ModelPreset? = nil, language: String? = nil, mode: TranscriptMode? = nil) {
        stateQueue.async { [weak self] in
            guard let self else { return }
            if let model { self.desiredModel = model }
            if let language { self.desiredLanguage = language }
            if let mode { self.desiredMode = mode }
            var payload: [String: Any] = ["type": "configure"]
            if let model { payload["model"] = model.rawValue }
            if let language { payload["language"] = language }
            if let mode { payload["transcript_mode"] = mode.rawValue }
            self.sendJSONLocked(payload)
        }
    }

    func sendFlush() {
        stateQueue.async { [weak self] in
            self?.sendJSONLocked(["type": "flush"])
        }
    }

    func sendReset() {
        stateQueue.async { [weak self] in
            self?.sendJSONLocked(["type": "reset"])
        }
    }

    private func sendJSONLocked(_ obj: [String: Any]) {
        guard isConnected, let ws = wsTask,
              let data = try? JSONSerialization.data(withJSONObject: obj),
              let str = String(data: data, encoding: .utf8) else {
            return
        }
        ws.send(.string(str)) { _ in }
    }

    private func launchPythonServer() {
        let venvPython = backendDir.appendingPathComponent(".venv/bin/python")
        let serverScript = backendDir.appendingPathComponent("server.py")

        guard FileManager.default.isExecutableFile(atPath: venvPython.path) else {
            onStatus?(.error("Python 가상환경을 찾을 수 없습니다: \(venvPython.path)"))
            return
        }
        guard FileManager.default.fileExists(atPath: serverScript.path) else {
            onStatus?(.error("서버 스크립트를 찾을 수 없습니다: \(serverScript.path)"))
            return
        }

        let proc = Process()
        proc.executableURL = venvPython
        proc.currentDirectoryURL = backendDir
        proc.arguments = [
            serverScript.path,
            "--host", "127.0.0.1",
            "--port", String(port),
            "--model", desiredModel.rawValue,
            "--language", desiredLanguage,
            "--mode", desiredMode.rawValue,
            "--parent-pid", String(ProcessInfo.processInfo.processIdentifier),
        ]

        var env = ProcessInfo.processInfo.environment
        env["PYTHONUNBUFFERED"] = "1"
        env["HF_HUB_DISABLE_PROGRESS_BARS"] = "1"
        proc.environment = env

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        proc.standardOutput = stdoutPipe
        proc.standardError = stderrPipe

        stdoutPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty, let text = String(data: data, encoding: .utf8) else { return }
            for line in text.split(separator: "\n") {
                if let lineData = line.data(using: .utf8),
                   let json = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
                   let event = json["event"] as? String {
                    if event == "listening" {
                        self?.stateQueue.async {
                            self?.connectWebSocket()
                        }
                    }
                }
            }
        }

        stderrPipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if !data.isEmpty, let text = String(data: data, encoding: .utf8) {
                fputs("[backend] \(text)", stderr)
            }
        }

        proc.terminationHandler = { [weak self] terminated in
            guard let self else { return }
            stdoutPipe.fileHandleForReading.readabilityHandler = nil
            stderrPipe.fileHandleForReading.readabilityHandler = nil
            self.stateQueue.async {
                self.isProcessRunning = false
                self.isConnected = false
                self.isModelReady = false
                self.wsTask?.cancel()
                self.wsTask = nil
                if !self.isShuttingDown {
                    self.onStatus?(.error("로컬 ASR 서버가 종료되었습니다 (exit \(terminated.terminationStatus))"))
                }
            }
        }

        do {
            onStatus?(.loading("Cohere Transcribe 2 Nano 로딩 중..."))
            try proc.run()
            self.process = proc
            self.isProcessRunning = true
        } catch {
            onStatus?(.error("로컬 ASR 서버 실행 실패: \(error.localizedDescription)"))
        }
    }

    private func connectWebSocket() {
        guard !isShuttingDown, isProcessRunning else { return }
        wsTask?.cancel()
        isConnected = false
        guard let url = URL(string: "ws://127.0.0.1:\(port)") else { return }
        let task = session.webSocketTask(with: url)
        wsTask = task
        task.resume()
        receiveNextMessage(on: task)
    }

    private func receiveNextMessage(on task: URLSessionWebSocketTask) {
        task.receive { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let message):
                if case .string(let text) = message {
                    self.handleServerMessage(text)
                }
                self.receiveNextMessage(on: task)
            case .failure:
                self.stateQueue.async {
                    guard self.wsTask === task else { return }
                    self.isConnected = false
                    self.isModelReady = false
                    if !self.isShuttingDown && self.isProcessRunning {
                        self.stateQueue.asyncAfter(deadline: .now() + 1.0) {
                            self.connectWebSocket()
                        }
                    }
                }
            }
        }
    }

    private func handleServerMessage(_ text: String) {
        guard let data = text.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = json["type"] as? String else {
            return
        }

        switch type {
        case "hello":
            let serverModel = json["model"] as? String
            let serverLang = json["language"] as? String
            let serverMode = json["transcript_mode"] as? String
            let serverReady = json["ready"] as? Bool ?? false
            stateQueue.async { [weak self] in
                guard let self else { return }
                self.isConnected = true
                self.isModelReady = serverReady
                if serverModel != self.desiredModel.rawValue
                    || serverLang != self.desiredLanguage
                    || serverMode != self.desiredMode.rawValue {
                    self.sendJSONLocked([
                        "type": "configure",
                        "model": self.desiredModel.rawValue,
                        "language": self.desiredLanguage,
                        "transcript_mode": self.desiredMode.rawValue,
                    ])
                }
            }

        case "status":
            let state = json["state"] as? String ?? ""
            let msg = json["message"] as? String ?? ""
            stateQueue.async { [weak self] in
                self?.isModelReady = (state == "ready")
            }
            switch state {
            case "loading":
                onStatus?(.loading(msg.isEmpty ? "모델 로딩 중..." : msg))
            case "ready":
                onStatus?(.ready)
            case "error":
                onStatus?(.error(msg.isEmpty ? "모델 오류" : msg))
            default:
                break
            }

        case "caption":
            let finalized = json["finalized_append"] as? String ?? ""
            let stable = json["stable"] as? String ?? ""
            let interim = json["interim"] as? String ?? ""
            let latency = json["latency_ms"] as? Double ?? 0.0
            onCaption?(finalized, stable, interim, latency)

        case "level":
            let rms = json["rms"] as? Double ?? 0.0
            let speech = json["speech"] as? Bool ?? false
            onLevel?(rms, speech)

        default:
            break
        }
    }
}
