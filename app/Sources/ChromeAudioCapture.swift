import AVFoundation
import CoreAudio
import Darwin
import Foundation

/// Captures Google Chrome audio (or all system audio) via macOS 14.2+ Core Audio Process Tap,
/// resamples it to 16 kHz mono Float32 PCM, and emits 100ms chunks.
final class ChromeAudioCapture: @unchecked Sendable {
    var onAudioChunk: ((Data) -> Void)?
    var onStatusChange: ((String) -> Void)?
    var onError: ((String, Bool) -> Void)? // (message, isPermissionIssue)

    private let queue = DispatchQueue(label: "com.local.cohere-live-caption.audio-capture", qos: .userInteractive)
    private let targetSampleRate: Double = 16_000.0
    private let targetChunkSamples: Int = 1_600 // 100ms @ 16kHz

    private var mode: AudioCaptureMode = .chromeOnly
    private var isRunning = false

    private var tapID: AudioObjectID = kAudioObjectUnknown
    private var aggregateDeviceID: AudioObjectID = kAudioObjectUnknown
    private var ioProcID: AudioDeviceIOProcID?
    private var tappedProcessIDs: Set<AudioObjectID> = []

    private var inputSampleRate: Double = 48_000.0
    private var inputChannelCount: Int = 1
    private var converter: AVAudioConverter?
    private var converterInputFormat: AVAudioFormat?
    private var converterOutputFormat: AVAudioFormat?
    private var pcmAccumulator: [Float] = []

    private var processListListenerInstalled = false
    private var processListListenerBlock: AudioObjectPropertyListenerBlock?
    private var refreshTimer: DispatchSourceTimer?

    func start(mode: AudioCaptureMode) {
        queue.async { [weak self] in
            guard let self else { return }
            self.mode = mode
            self.isRunning = true
            self.installProcessListListenerIfNeeded()
            self.startRefreshTimer()
            self.rebuildTapIfNeeded(force: true)
        }
    }

    func stop() {
        queue.async { [weak self] in
            guard let self else { return }
            self.isRunning = false
            self.stopRefreshTimer()
            self.removeProcessListListener()
            self.teardownTap()
            self.pcmAccumulator.removeAll(keepingCapacity: false)
        }
    }

    func updateMode(_ newMode: AudioCaptureMode) {
        queue.async { [weak self] in
            guard let self else { return }
            let changed = self.mode != newMode
            self.mode = newMode
            if self.isRunning && changed {
                self.rebuildTapIfNeeded(force: true)
            }
        }
    }

    // MARK: - Process Discovery

    private struct AudioProcessInfo {
        let objectID: AudioObjectID
        let pid: pid_t
        let bundleID: String
        let isRunningOutput: Bool
    }

    private func listAudioProcesses() -> [AudioProcessInfo] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size
        ) == noErr, size > 0 else {
            return []
        }

        let count = Int(size) / MemoryLayout<AudioObjectID>.size
        var objectIDs = [AudioObjectID](repeating: kAudioObjectUnknown, count: count)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &objectIDs
        ) == noErr else {
            return []
        }

        var result: [AudioProcessInfo] = []
        result.reserveCapacity(count)

        for objID in objectIDs {
            var pid: pid_t = 0
            var pidSize = UInt32(MemoryLayout<pid_t>.size)
            var pidAddr = AudioObjectPropertyAddress(
                mSelector: kAudioProcessPropertyPID,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectGetPropertyData(objID, &pidAddr, 0, nil, &pidSize, &pid)

            var bundleID = ""
            var bidRef: Unmanaged<CFString>?
            var bidSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            var bidAddr = AudioObjectPropertyAddress(
                mSelector: kAudioProcessPropertyBundleID,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            if AudioObjectGetPropertyData(objID, &bidAddr, 0, nil, &bidSize, &bidRef) == noErr,
               let ref = bidRef {
                bundleID = ref.takeRetainedValue() as String
            }

            var runningOut: UInt32 = 0
            var runSize = UInt32(MemoryLayout<UInt32>.size)
            var runAddr = AudioObjectPropertyAddress(
                mSelector: kAudioProcessPropertyIsRunningOutput,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectGetPropertyData(objID, &runAddr, 0, nil, &runSize, &runningOut)

            result.append(AudioProcessInfo(
                objectID: objID,
                pid: pid,
                bundleID: bundleID,
                isRunningOutput: runningOut != 0
            ))
        }

        return result
    }

    private func executablePath(for pid: pid_t) -> String {
        guard pid > 0 else { return "" }
        var buffer = [CChar](repeating: 0, count: 4096)
        let len = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard len > 0 else { return "" }
        return String(cString: buffer)
    }

    private func findChromeAudioObjectIDs() -> [AudioObjectID] {
        let processes = listAudioProcesses()
        var matched: [AudioObjectID] = []
        for proc in processes {
            if proc.bundleID.hasPrefix("com.google.Chrome") {
                matched.append(proc.objectID)
                continue
            }
            let path = executablePath(for: proc.pid)
            if path.contains("/Google Chrome.app/") || path.contains("/Google Chrome Canary.app/") {
                matched.append(proc.objectID)
            }
        }
        return matched
    }

    private func findOwnAudioObjectIDs() -> [AudioObjectID] {
        let myPID = ProcessInfo.processInfo.processIdentifier
        return listAudioProcesses().filter { $0.pid == myPID }.map { $0.objectID }
    }

    // MARK: - Process List Watching

    private func installProcessListListenerIfNeeded() {
        guard !processListListenerInstalled else { return }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.queue.async {
                guard let self, self.isRunning, self.mode == .chromeOnly else { return }
                self.rebuildTapIfNeeded(force: false)
            }
        }
        let status = AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject), &address, queue, block
        )
        if status == noErr {
            processListListenerBlock = block
            processListListenerInstalled = true
        }
    }

    private func removeProcessListListener() {
        guard processListListenerInstalled, let block = processListListenerBlock else { return }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectRemovePropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject), &address, queue, block
        )
        processListListenerBlock = nil
        processListListenerInstalled = false
    }

    private func startRefreshTimer() {
        stopRefreshTimer()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 2.5, repeating: 2.5)
        timer.setEventHandler { [weak self] in
            guard let self, self.isRunning, self.mode == .chromeOnly else { return }
            self.rebuildTapIfNeeded(force: false)
        }
        timer.resume()
        refreshTimer = timer
    }

    private func stopRefreshTimer() {
        refreshTimer?.cancel()
        refreshTimer = nil
    }

    // MARK: - Tap & Aggregate Device Lifecycle

    private func rebuildTapIfNeeded(force: Bool) {
        guard isRunning else { return }

        if mode == .chromeOnly {
            let chromeIDs = findChromeAudioObjectIDs()
            let idSet = Set(chromeIDs)
            if !force && tapID != kAudioObjectUnknown && idSet == tappedProcessIDs {
                return
            }
            if chromeIDs.isEmpty {
                teardownTap()
                tappedProcessIDs = []
                onStatusChange?("Google Chrome 오디오 대기 중 (Chrome에서 영상을 재생해 주세요)")
                return
            }
            teardownTap()
            setupTap(targetIDs: chromeIDs, exclude: false)
        } else {
            if !force && tapID != kAudioObjectUnknown {
                return
            }
            teardownTap()
            let ownIDs = findOwnAudioObjectIDs()
            setupTap(targetIDs: ownIDs, exclude: true)
        }
    }

    private func setupTap(targetIDs: [AudioObjectID], exclude: Bool) {
        let tapDesc: CATapDescription
        if exclude {
            tapDesc = CATapDescription(monoGlobalTapButExcludeProcesses: targetIDs)
        } else {
            tapDesc = CATapDescription(monoMixdownOfProcesses: targetIDs)
            if #available(macOS 26.0, *) {
                tapDesc.bundleIDs = ["com.google.Chrome", "com.google.Chrome.helper"]
                tapDesc.isProcessRestoreEnabled = true
            }
        }
        tapDesc.name = "Cohere Audio Tap"
        tapDesc.isPrivate = true
        tapDesc.muteBehavior = .unmuted

        var newTapID: AudioObjectID = kAudioObjectUnknown
        let tapStatus = AudioHardwareCreateProcessTap(tapDesc, &newTapID)
        guard tapStatus == noErr, newTapID != kAudioObjectUnknown else {
            let isPerm = (tapStatus == OSStatus(kAudioHardwareNotRunningError) || tapStatus == -50 || tapStatus == 2003329396 || tapStatus == 560947818)
            let msg = "시스템 오디오 캡처 권한이 필요합니다 (CoreAudio status=\(tapStatus)). 시스템 설정 → 개인정보 보호 및 보안 → '화면 및 시스템 오디오 녹음'에서 Cohere를 허용해 주세요."
            onError?(msg, true)
            _ = isPerm
            return
        }
        tapID = newTapID
        tappedProcessIDs = Set(targetIDs)

        // Read tap UID
        var tapUIDRef: Unmanaged<CFString>?
        var uidSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var uidAddr = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let uidStatus = AudioObjectGetPropertyData(tapID, &uidAddr, 0, nil, &uidSize, &tapUIDRef)
        guard uidStatus == noErr, let tapUID = tapUIDRef?.takeRetainedValue() as String? else {
            teardownTap()
            onError?("오디오 탭 UID를 읽지 못했습니다 (status=\(uidStatus)).", false)
            return
        }

        // Read tap stream format
        var streamDesc = AudioStreamBasicDescription()
        var descSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var fmtAddr = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectGetPropertyData(tapID, &fmtAddr, 0, nil, &descSize, &streamDesc) == noErr,
           streamDesc.mSampleRate > 0 {
            inputSampleRate = streamDesc.mSampleRate
            inputChannelCount = max(1, Int(streamDesc.mChannelsPerFrame))
        } else {
            inputSampleRate = 48_000.0
            inputChannelCount = 1
        }
        configureConverter(sampleRate: inputSampleRate)

        // Build private aggregate device backed by this process tap
        let aggUID = "com.local.cohere-live-caption.agg.\(UUID().uuidString)"
        let aggregateDesc: [String: Any] = [
            kAudioAggregateDeviceNameKey as String: "Cohere Live Caption Device",
            kAudioAggregateDeviceUIDKey as String: aggUID,
            kAudioAggregateDeviceIsPrivateKey as String: true,
            kAudioAggregateDeviceIsStackedKey as String: false,
            kAudioAggregateDeviceTapAutoStartKey as String: true,
            kAudioAggregateDeviceTapListKey as String: [
                [
                    kAudioSubTapUIDKey as String: tapUID,
                    kAudioSubTapDriftCompensationKey as String: true,
                ]
            ],
        ]

        var newAggID: AudioObjectID = kAudioObjectUnknown
        let aggStatus = AudioHardwareCreateAggregateDevice(aggregateDesc as CFDictionary, &newAggID)
        guard aggStatus == noErr, newAggID != kAudioObjectUnknown else {
            teardownTap()
            onError?("오디오 캡처 장치를 생성하지 못했습니다 (status=\(aggStatus)).", false)
            return
        }
        aggregateDeviceID = newAggID

        // Refresh actual sample rate from the created aggregate device if available
        var nominalSR: Float64 = 0
        var srSize = UInt32(MemoryLayout<Float64>.size)
        var srAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectGetPropertyData(aggregateDeviceID, &srAddr, 0, nil, &srSize, &nominalSR) == noErr,
           nominalSR > 0, nominalSR != inputSampleRate {
            inputSampleRate = nominalSR
            configureConverter(sampleRate: nominalSR)
        }

        // Attach IOProc
        var newIOProcID: AudioDeviceIOProcID?
        let ioStatus = AudioDeviceCreateIOProcIDWithBlock(
            &newIOProcID,
            aggregateDeviceID,
            queue
        ) { [weak self] _, inInputData, _, _, _ in
            self?.handleInputAudioBufferList(inInputData)
        }
        guard ioStatus == noErr, let procID = newIOProcID else {
            teardownTap()
            onError?("오디오 스트림 콜백을 등록하지 못했습니다 (status=\(ioStatus)).", false)
            return
        }
        ioProcID = procID

        let startStatus = AudioDeviceStart(aggregateDeviceID, procID)
        guard startStatus == noErr else {
            teardownTap()
            onError?("오디오 캡처를 시작하지 못했습니다 (status=\(startStatus)). 시스템 오디오 녹음 권한을 확인해 주세요.", true)
            return
        }

        if exclude {
            onStatusChange?("전체 시스템 오디오 캡처 중")
        } else {
            onStatusChange?("Google Chrome 오디오 캡처 중")
        }
    }

    private func teardownTap() {
        if aggregateDeviceID != kAudioObjectUnknown {
            if let procID = ioProcID {
                AudioDeviceStop(aggregateDeviceID, procID)
                AudioDeviceDestroyIOProcID(aggregateDeviceID, procID)
                ioProcID = nil
            }
            AudioHardwareDestroyAggregateDevice(aggregateDeviceID)
            aggregateDeviceID = kAudioObjectUnknown
        }
        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = kAudioObjectUnknown
        }
        tappedProcessIDs = []
    }

    // MARK: - Resampling & Chunking

    private func configureConverter(sampleRate: Double) {
        guard let inFmt = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: 1,
            interleaved: false
        ),
        let outFmt = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: targetSampleRate,
            channels: 1,
            interleaved: false
        ) else {
            converter = nil
            return
        }
        converterInputFormat = inFmt
        converterOutputFormat = outFmt
        converter = AVAudioConverter(from: inFmt, to: outFmt)
    }

    private func handleInputAudioBufferList(_ bufferListPtr: UnsafePointer<AudioBufferList>) {
        guard isRunning else { return }
        let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: bufferListPtr))
        guard !buffers.isEmpty else { return }

        // Extract mono Float32 samples (handles mono, interleaved multi-channel, or non-interleaved)
        var monoSamples: [Float] = []

        if buffers.count == 1 {
            let buf = buffers[0]
            guard let mData = buf.mData, buf.mDataByteSize > 0 else { return }
            let channels = max(1, Int(buf.mNumberChannels))
            let totalFloats = Int(buf.mDataByteSize) / MemoryLayout<Float>.size
            let frames = totalFloats / channels
            guard frames > 0 else { return }
            let ptr = mData.assumingMemoryBound(to: Float.self)
            monoSamples = [Float](repeating: 0, count: frames)
            if channels == 1 {
                monoSamples.withUnsafeMutableBufferPointer { dst in
                    dst.baseAddress!.update(from: ptr, count: frames)
                }
            } else {
                let scale = 1.0 / Float(channels)
                for f in 0..<frames {
                    var sum: Float = 0
                    for c in 0..<channels {
                        sum += ptr[f * channels + c]
                    }
                    monoSamples[f] = sum * scale
                }
            }
        } else {
            // Non-interleaved multi-channel buffers
            let first = buffers[0]
            guard first.mData != nil, first.mDataByteSize > 0 else { return }
            let frames = Int(first.mDataByteSize) / MemoryLayout<Float>.size
            guard frames > 0 else { return }
            monoSamples = [Float](repeating: 0, count: frames)
            var validChannels = 0
            for buf in buffers {
                guard let mData = buf.mData,
                      Int(buf.mDataByteSize) / MemoryLayout<Float>.size >= frames else { continue }
                let ptr = mData.assumingMemoryBound(to: Float.self)
                for f in 0..<frames {
                    monoSamples[f] += ptr[f]
                }
                validChannels += 1
            }
            if validChannels > 1 {
                let scale = 1.0 / Float(validChannels)
                for f in 0..<frames {
                    monoSamples[f] *= scale
                }
            }
        }

        guard !monoSamples.isEmpty else { return }

        // Resample to 16 kHz mono Float32
        let resampled: [Float]
        if abs(inputSampleRate - targetSampleRate) < 1.0 {
            resampled = monoSamples
        } else if let conv = converter, let inFmt = converterInputFormat, let outFmt = converterOutputFormat {
            let inFrameCount = AVAudioFrameCount(monoSamples.count)
            guard let inBuf = AVAudioPCMBuffer(pcmFormat: inFmt, frameCapacity: inFrameCount) else { return }
            inBuf.frameLength = inFrameCount
            monoSamples.withUnsafeBufferPointer { src in
                inBuf.floatChannelData![0].update(from: src.baseAddress!, count: monoSamples.count)
            }

            let ratio = targetSampleRate / inputSampleRate
            let outCapacity = AVAudioFrameCount(ceil(Double(inFrameCount) * ratio)) + 16
            guard let outBuf = AVAudioPCMBuffer(pcmFormat: outFmt, frameCapacity: outCapacity) else { return }

            var provided = false
            var convErr: NSError?
            let status = conv.convert(to: outBuf, error: &convErr) { _, outStatus in
                if provided {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                provided = true
                outStatus.pointee = .haveData
                return inBuf
            }
            guard status != .error, convErr == nil, outBuf.frameLength > 0 else { return }
            let count = Int(outBuf.frameLength)
            let outPtr = outBuf.floatChannelData![0]
            resampled = Array(UnsafeBufferPointer(start: outPtr, count: count))
        } else {
            return
        }

        pcmAccumulator.append(contentsOf: resampled)
        while pcmAccumulator.count >= targetChunkSamples {
            let chunk = Array(pcmAccumulator.prefix(targetChunkSamples))
            pcmAccumulator.removeFirst(targetChunkSamples)
            let data = chunk.withUnsafeBufferPointer { Data(buffer: $0) }
            onAudioChunk?(data)
        }
    }
}
