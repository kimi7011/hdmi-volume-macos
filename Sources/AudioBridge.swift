import AudioToolbox
import CoreAudio
import Foundation

enum HDMISystemAudioAuthorizationRequired: LocalizedError {
    case permissionDenied
    case signalNotObserved

    var errorDescription: String? {
        "尚未確認可擷取系統音訊。請在「系統設定 → 隱私權與安全性 → 螢幕與系統音訊錄製」允許 HDMI 音量控制。"
    }
}

private func checkCapture(_ status: OSStatus, _ operation: String) throws {
    if status == kAudioDevicePermissionsError { throw HDMISystemAudioAuthorizationRequired.permissionDenied }
    try AudioDevices.check(status, operation)
}

private let captureIO: AudioDeviceIOProc = { _, _, input, _, _, _, context in
    guard let context else { return noErr }
    let ring = OpaquePointer(context)
    let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
    guard let first = buffers.first, let data = first.mData else { return noErr }
    let left = data.assumingMemoryBound(to: Float.self)
    if first.mNumberChannels == 2 {
        let frames = first.mDataByteSize / UInt32(2 * MemoryLayout<Float>.stride)
        _ = HDMIRingWriteInterleaved(ring, left, frames, 2)
    } else if first.mNumberChannels == 1 {
        let bytesPerFrame = UInt32(MemoryLayout<Float>.stride)
        if buffers.count == 2, let right = buffers[1].mData {
            let frames = min(first.mDataByteSize, buffers[1].mDataByteSize) / bytesPerFrame
            _ = HDMIRingWritePlanar(ring, left, right.assumingMemoryBound(to: Float.self), frames)
        } else if buffers.count == 1 {
            _ = HDMIRingWritePlanar(ring, left, nil, first.mDataByteSize / bytesPerFrame)
        }
    }
    return noErr
}

private final class MixerCapture {
    let ring: OpaquePointer
    let layout: HDMIMixerCaptureLayout
    let mixer: OpaquePointer
    let inputs: UnsafeMutablePointer<HDMIRingMixerInput>
    let count: UInt32

    init(ring: OpaquePointer, rate: Double, layout: HDMIMixerCaptureLayout) throws {
        let count = UInt32(layout.buses.count - 1)
        guard let mixer = HDMIAppMixerCreate(rate, count) else {
            throw AudioFailure(message: "無法建立個別 App 混音緩衝區。")
        }
        self.ring = ring
        self.layout = layout
        self.mixer = mixer
        self.inputs = .allocate(capacity: Int(count))
        self.inputs.initialize(repeating: HDMIRingMixerInput(), count: Int(count))
        self.count = count
    }

    deinit {
        inputs.deinitialize(count: Int(count))
        inputs.deallocate()
        HDMIAppMixerDestroy(mixer)
    }
}

private let mixerCaptureIO: AudioDeviceIOProc = { _, _, input, _, _, _, context in
    guard let context else { return noErr }
    let capture = Unmanaged<MixerCapture>.fromOpaque(context).takeUnretainedValue()
    let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
    let layout = capture.layout
    guard buffers.count == layout.bufferCount else { return noErr }
    for index in 0..<Int(capture.count) {
        capture.inputs[index] = layout.buses[index + 1].samples(in: buffers)
    }
    _ = HDMIRingWriteMix(capture.ring, capture.mixer, layout.buses[0].samples(in: buffers),
                       UnsafePointer(capture.inputs), capture.count)
    return noErr
}

private let renderAudio: AURenderCallback = { context, _, _, _, frames, output in
    guard let output else { return kAudio_ParamError }
    let buffers = UnsafeMutableAudioBufferListPointer(output)
    let bytes = Int(frames) * MemoryLayout<Float>.stride
    if buffers.count == 2,
       let left = buffers[0].mData, let right = buffers[1].mData,
       Int(buffers[0].mDataByteSize) >= bytes, Int(buffers[1].mDataByteSize) >= bytes {
        _ = HDMIRingReadPlanar(OpaquePointer(context),
                              left.assumingMemoryBound(to: Float.self),
                              right.assumingMemoryBound(to: Float.self), frames)
    } else {
        for buffer in buffers {
            if let data = buffer.mData { memset(data, 0, Int(buffer.mDataByteSize)) }
        }
    }
    return noErr
}

private final class AuthorizationProbePlayback {
    let allowTone = DispatchSemaphore(value: 0)
    let finished = DispatchSemaphore(value: 0)
    let tone: [Float]
    var status: OSStatus = noErr
    private var queuedTone = false

    init(rate: Double) {
        let toneFrames = Int(rate * 0.4)
        let totalFrames = Int(rate * 0.55)
        var tone = [Float](repeating: 0, count: totalFrames * 2)
        for index in 0..<toneFrames {
            let envelope = min(1, Double(min(index, toneFrames - index)) / (rate * 0.02))
            let sample = Float(0.008 * envelope * sin(2 * Double.pi * 523.25 * Double(index) / rate))
            tone[index * 2] = sample
            tone[index * 2 + 1] = sample
        }
        self.tone = tone
    }

    func refill(queue: AudioQueueRef, buffer: AudioQueueBufferRef) {
        if queuedTone {
            finished.signal()
            return
        }
        if allowTone.wait(timeout: .now()) == .success {
            queuedTone = true
            tone.withUnsafeBytes { samples in
                buffer.pointee.mAudioData.copyMemory(from: samples.baseAddress!, byteCount: samples.count)
                buffer.pointee.mAudioDataByteSize = UInt32(samples.count)
            }
        }
        status = AudioQueueEnqueueBuffer(queue, buffer, 0, nil)
        if status != noErr { finished.signal() }
    }
}

private final class OutputUnit {
    private var unit: AudioUnit?
    private var initialized = false

    init(device: AudioDeviceID, rate: Double, callback: AURenderCallback, context: UnsafeMutableRawPointer) throws {
        var type = AudioComponentDescription(componentType: kAudioUnitType_Output,
                                             componentSubType: kAudioUnitSubType_HALOutput,
                                             componentManufacturer: kAudioUnitManufacturer_Apple,
                                             componentFlags: 0, componentFlagsMask: 0)
        guard let component = AudioComponentFindNext(nil, &type) else {
            throw AudioFailure(message: "找不到 macOS 的 HAL 輸出元件。")
        }
        var instance: AudioUnit?
        try AudioDevices.check(AudioComponentInstanceNew(component, &instance), "建立音訊輸出")
        guard let instance else { throw AudioFailure(message: "無法建立音訊輸出元件。") }
        unit = instance
        do {
            var selected = device
            try set(kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &selected)
            var format = AudioStreamBasicDescription(mSampleRate: rate, mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: kAudioFormatFlagsNativeFloatPacked | kAudioFormatFlagIsNonInterleaved,
                mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4,
                mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0)
            try set(kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &format)
            var render = AURenderCallbackStruct(inputProc: callback, inputProcRefCon: context)
            try set(kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &render)
            try AudioDevices.check(AudioUnitInitialize(instance), "初始化音訊輸出")
            initialized = true
            try AudioDevices.check(AudioOutputUnitStart(instance), "啟動音訊輸出")
        } catch {
            close()
            throw error
        }
    }

    private func set<T>(_ property: AudioUnitPropertyID, _ scope: AudioUnitScope, _ bus: AudioUnitElement, _ value: inout T) throws {
        guard let unit else { throw AudioFailure(message: "音訊輸出元件已關閉。") }
        let status = withUnsafeBytes(of: &value) {
            AudioUnitSetProperty(unit, property, scope, bus, $0.baseAddress!, UInt32($0.count))
        }
        try AudioDevices.check(status, "設定音訊輸出 \(property)")
    }

    func close() {
        guard let unit else { return }
        _ = AudioOutputUnitStop(unit)
        if initialized { AudioUnitUninitialize(unit) }
        AudioComponentInstanceDispose(unit)
        self.unit = nil
    }

    deinit { close() }
}

private final class CaptureSession {
    let selection: HDMIMixerSelection
    let rate: Double
    let aggregateID: AudioDeviceID
    private let tapIDs: [AudioObjectID]
    private let layout: HDMIMixerCaptureLayout?
    private var ioProc: AudioDeviceIOProcID?
    private var running = false
    private var mixerCapture: MixerCapture?

    init(selection: HDMIMixerSelection, logStats: Bool, probeTap: CATapDescription? = nil) throws {
        var aggregateID = AudioDeviceID(0)
        var tapIDs: [AudioObjectID] = []
        var tapUIDs: [String] = []
        var tapChannels: [UInt32] = []
        var rate: Double = 0
        do {
            for description in probeTap.map({ [$0] }) ?? HDMIProcessTaps.descriptions(selection: selection) {
                var tapID = AudioObjectID(0)
                try checkCapture(AudioHardwareCreateProcessTap(description, &tapID), "建立系統音訊擷取")
                tapIDs.append(tapID)
                guard let uid = AudioDevices.string(tapID, selector: kAudioTapPropertyUID),
                      let format = AudioDevices.read(tapID, AudioDevices.address(kAudioTapPropertyFormat), AudioStreamBasicDescription()),
                      format.mFormatID == kAudioFormatLinearPCM, format.mBitsPerChannel == 32,
                      format.mFormatFlags & kAudioFormatFlagIsFloat != 0,
                      (1...2).contains(format.mChannelsPerFrame), format.mSampleRate.isFinite, format.mSampleRate >= 8_000,
                      rate == 0 || abs(format.mSampleRate - rate) < 0.5 else {
                    throw AudioFailure(message: "系統音訊擷取沒有提供相容的 PCM 格式。")
                }
                rate = format.mSampleRate
                tapUIDs.append(uid)
                tapChannels.append(format.mChannelsPerFrame)
            }
            let configuration: [String: Any] = [
                kAudioAggregateDeviceUIDKey: "local.hdmivolume.capture." + UUID().uuidString,
                kAudioAggregateDeviceNameKey: "HDMI 音量控制擷取",
                kAudioAggregateDeviceIsPrivateKey: true,
                kAudioAggregateDeviceTapListKey: tapUIDs.map { [kAudioSubTapUIDKey: $0] }
            ]
            try checkCapture(AudioHardwareCreateAggregateDevice(configuration as CFDictionary, &aggregateID),
                             "建立私人音訊擷取裝置")
            layout = selection.apps.isEmpty ? nil :
                try HDMIMixerCaptureLayout(aggregateID: aggregateID, tapUIDs: tapUIDs,
                                          tapChannels: tapChannels, logStats: logStats)
        } catch {
            if aggregateID != 0 { AudioHardwareDestroyAggregateDevice(aggregateID) }
            for tapID in tapIDs { AudioHardwareDestroyProcessTap(tapID) }
            throw error
        }
        self.selection = selection
        self.rate = rate
        self.aggregateID = aggregateID
        self.tapIDs = tapIDs
        if logStats, !selection.apps.isEmpty {
            let clients = selection.apps.map { "\($0.bundleID)=\($0.clients)" }.joined(separator: " ")
            fputs("HDMI mixer clients \(clients)\n", stderr)
        }
    }

    func prepare(ring: OpaquePointer, gains: [String: Float]) throws {
        let callback: AudioDeviceIOProc
        let context: UnsafeMutableRawPointer
        if let layout {
            let capture = try MixerCapture(ring: ring, rate: rate, layout: layout)
            mixerCapture = capture
            for (index, app) in selection.apps.enumerated() {
                HDMIAppMixerSetInitialGain(capture.mixer, UInt32(index), gains[app.bundleID] ?? 1)
            }
            callback = mixerCaptureIO
            context = Unmanaged.passUnretained(capture).toOpaque()
        } else {
            callback = captureIO
            context = UnsafeMutableRawPointer(ring)
        }
        try checkCapture(AudioDeviceCreateIOProcID(aggregateID, callback, context, &ioProc), "建立系統音訊擷取")
        guard ioProc != nil else { throw AudioFailure(message: "無法取得音訊擷取入口。") }
    }

    func start() throws {
        guard let ioProc else { throw AudioFailure(message: "音訊擷取入口尚未準備完成。") }
        try checkCapture(AudioDeviceStart(aggregateID, ioProc), "啟動系統音訊擷取")
        running = true
    }

    func pause() throws {
        guard running, let ioProc else { return }
        try AudioDevices.check(AudioDeviceStop(aggregateID, ioProc), "暫停系統音訊擷取")
        running = false
    }

    func disconnectIO() throws {
        try pause()
        guard let ioProc else { return }
        try AudioDevices.check(AudioDeviceDestroyIOProcID(aggregateID, ioProc), "清除音訊測試入口")
        self.ioProc = nil
        mixerCapture = nil
    }

    func setGains(_ gains: [String: Float]) {
        guard let mixer = mixerCapture?.mixer else { return }
        for (index, app) in selection.apps.enumerated() {
            HDMIAppMixerSetGain(mixer, UInt32(index), gains[app.bundleID] ?? 1)
        }
    }

    func log(gains: [String: Float]) {
        guard let mixer = mixerCapture?.mixer else { return }
        let other = HDMIAppMixerGetRemainderPeak(mixer)
        for (index, app) in selection.apps.enumerated() {
            var stats = HDMIRingAppStats()
            HDMIAppMixerGetStats(mixer, UInt32(index), &stats)
            fputs("HDMI mixer app=\(app.bundleID) gain=\(gains[app.bundleID] ?? 1) input=\(stats.inputPeak) mixed=\(stats.mixedPeak) otherInput=\(other)\n", stderr)
        }
    }

    deinit {
        try? pause()
        if let ioProc { AudioDeviceDestroyIOProcID(aggregateID, ioProc) }
        AudioHardwareDestroyAggregateDevice(aggregateID)
        for tapID in tapIDs { AudioHardwareDestroyProcessTap(tapID) }
    }
}

final class AudioBridge {
    let virtual: AudioDeviceID
    let target: AudioDeviceID
    let originals: Originals

    private var capture: CaptureSession?
    private var ring: OpaquePointer?
    private var preparedOutputRate: Double?
    private var sink: OutputUnit?
    private var recovery: Process?
    private var recoveryInput: FileHandle?
    private let logStats = ProcessInfo.processInfo.environment["HDMI_VOLUME_STATS"] != nil
    private let perAppMixer: Bool
    private var appGains: [String: Float] = [:]
    private var appProcessIDs: [String: Set<pid_t>] = [:]
    private var nextMixerUpdate: TimeInterval = 0
    private(set) var isPerAppMixerActive = false
    private(set) var perAppMixerFallbackReason: String?

    init(target: AudioDeviceID, perAppMixer: Bool = false) throws {
        guard let virtual = AudioDevices.id(for: virtualUID), AudioDevices.canOutput(virtual) else {
            throw AudioFailure(message: "系統未載入 HDMI 音量控制驅動程式。")
        }
        guard target != virtual, let uid = AudioDevices.uid(target), AudioDevices.canOutput(target) else {
            throw AudioFailure(message: "電視的音訊輸出目前不可用。")
        }
        self.virtual = virtual
        self.target = target
        self.originals = Originals(target: uid)
        self.perAppMixer = perAppMixer
    }

    func setAppMix(gains: [String: Float], processIDs: [String: Set<pid_t>] = [:]) {
        let next = gains.filter { $0.value.isFinite && $0.value >= 0 && $0.value < 1 }
        // Keep Wine/CrossOver executable apps even at 100% so their device-bypass
        // taps stay attached after the game opened HDMI directly.
        let ids = processIDs.filter {
            next[$0.key] != nil || $0.key.hasPrefix(HDMIProcessTaps.executablePrefix)
        }
        if Set(next.keys) != Set(appGains.keys) || ids != appProcessIDs { nextMixerUpdate = 0 }
        appGains = next
        appProcessIDs = ids
        capture?.setGains(next)
    }

    private func mixerSelection() -> HDMIMixerSelection? {
        guard perAppMixer else { return .empty }
        return HDMIProcessTaps.select(bundleIDs: Set(appGains.keys), processIDs: appProcessIDs,
                                      includeDeviceBypass: true)
    }

    func prepare() throws {
        guard capture == nil else { throw AudioFailure(message: "音訊擷取已經準備完成。") }
        try verifySystemAudioAuthorization()
        perAppMixerFallbackReason = nil
        let selection = mixerSelection() ?? .empty
        do {
            try prepareCapture(selection: selection)
            isPerAppMixerActive = perAppMixer
        } catch {
            stop()
            guard !selection.apps.isEmpty,
                  (error as? HDMISystemAudioAuthorizationRequired) != .permissionDenied else { throw error }
            perAppMixerFallbackReason = error.localizedDescription
            fputs("HDMI mixer fallback: \(error.localizedDescription)\n", stderr)
            do { try prepareCapture(selection: .empty) }
            catch { stop(); throw error }
        }
    }

    private func prepareCapture(selection: HDMIMixerSelection) throws {
        let capture = try CaptureSession(selection: selection, logStats: logStats)
        let captureRate = capture.rate
        guard let outputRate = AudioDevices.read(target, AudioDevices.address(kAudioDevicePropertyNominalSampleRate), Float64(0)),
              let playbackRing = HDMIRingCreate(captureRate, outputRate) else {
            throw AudioFailure(message: "無法建立 HDMI 音訊緩衝區。")
        }
        ring = playbackRing
        self.capture = capture
        HDMIRingSetGain(playbackRing, 0)
        try capture.prepare(ring: playbackRing, gains: appGains)
        preparedOutputRate = outputRate
    }

    func activate(initialVolume: AudioVolumeState, checkAuthorization: () throws -> Void = {}) throws {
        do { try activatePrepared(initialVolume: initialVolume, checkAuthorization: checkAuthorization) }
        catch { stop(); throw error }
    }

    private func activatePrepared(initialVolume: AudioVolumeState, checkAuthorization: () throws -> Void) throws {
        guard let capture, let ring, let outputRate = preparedOutputRate, sink == nil else {
            throw AudioFailure(message: "音訊擷取尚未準備完成。")
        }
        guard AudioDevices.uid(target) == originals.target, AudioDevices.canOutput(target),
              AudioDevices.read(target, AudioDevices.address(kAudioDevicePropertyNominalSampleRate), Float64(0)) == outputRate else {
            throw AudioFailure(message: "HDMI 音訊輸出已經變更。請重新按「開始」。")
        }
        try capture.start()
        sink = try OutputUnit(device: target, rate: outputRate, callback: renderAudio, context: UnsafeMutableRawPointer(ring))
        let mediaNow = AudioDevices.uid(AudioDevices.defaultDevice(AudioDevices.media))
        let alertsNow = AudioDevices.uid(AudioDevices.defaultDevice(AudioDevices.alerts))
        guard mediaNow == originals.media, alertsNow == originals.alerts else {
            throw AudioFailure(message: "音訊輸出已經變更。請重新按「開始」。")
        }
        try startRecovery()
        try checkAuthorization()
        try AudioDevices.setDefault(virtual, selector: AudioDevices.media)
        try checkAuthorization()
        try AudioDevices.setDefault(virtual, selector: AudioDevices.alerts)
        try AudioDevices.setVolumeState(initialVolume, on: virtual)
        guard refreshGain() else { throw AudioFailure(message: "HDMI 音訊輸出已中斷。") }
        if isPerAppMixerActive, logStats { fputs("HDMI mixer active\n", stderr) }
    }

    private func updateMixer(ring: OpaquePointer) -> Bool {
        let now = ProcessInfo.processInfo.systemUptime
        guard isPerAppMixerActive, now >= nextMixerUpdate, let previous = capture else { return true }
        nextMixerUpdate = now + 0.5
        guard let selection = mixerSelection() else {
            perAppMixerFallbackReason = "暫時無法取得正在播放的 App。"
            return true
        }
        guard selection != previous.selection else {
            perAppMixerFallbackReason = nil
            return true
        }
        do {
            let replacement = try CaptureSession(selection: selection, logStats: logStats)
            guard abs(replacement.rate - previous.rate) < 0.5 else {
                throw AudioFailure(message: "新音訊軌的取樣率與 HDMI 音訊不同。")
            }
            try replacement.prepare(ring: ring, gains: appGains)
            try previous.pause()
            do {
                // The ring has only one producer. Prepare first, then pause and
                // replace the capture while its HDMI consumer keeps running.
                try replacement.start()
            } catch {
                do { try previous.start() }
                catch {
                    fputs("HDMI mixer could not restore capture: \(error.localizedDescription)\n", stderr)
                    return false
                }
                throw error
            }
            capture = replacement
            perAppMixerFallbackReason = nil
            if logStats { fputs("HDMI mixer switched to \(selection.apps.count) individual app streams\n", stderr) }
        } catch {
            nextMixerUpdate = now + 3
            perAppMixerFallbackReason = error.localizedDescription
            fputs("HDMI mixer could not refresh streams: \(error.localizedDescription)\n", stderr)
        }
        return true
    }

    private func verifySystemAudioAuthorization() throws {
        guard let executable = Bundle.main.executableURL else {
            throw AudioFailure(message: "找不到音訊測試工具。")
        }
        // Prefer the current default, then the HDMI target. Never probe through the
        // virtual device — a crashed session can leave it selected with nowhere to play.
        let media = AudioDevices.defaultDevice(AudioDevices.media)
        guard let device = AudioDevices.playableOutput(excluding: virtual, preferred: [media, target]),
              let deviceUID = AudioDevices.uid(device),
              let rate = AudioDevices.read(device, AudioDevices.address(kAudioDevicePropertyNominalSampleRate), Float64(0)),
              rate.isFinite, (8_000...384_000).contains(rate) else {
            throw AudioFailure(message: "無法使用目前的音訊輸出進行授權測試。")
        }
        let probe = Process()
        let control = Pipe()
        let diagnostics = Pipe()
        guard fcntl(control.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else {
            throw AudioFailure(message: "無法建立音訊測試控制通道。")
        }
        probe.executableURL = executable
        probe.arguments = ["--probe", String(rate), deviceUID]
        probe.standardInput = control
        probe.standardError = diagnostics
        try probe.run()
        defer {
            try? control.fileHandleForWriting.close()
            if probe.isRunning { probe.terminate() }
        }
        let processID = try awaitProbeOutput(probe, diagnostics: diagnostics)
        let tap = CATapDescription(stereoMixdownOfProcesses: [processID])
        tap.name = "HDMI 音量控制授權測試"
        tap.isPrivate = true
        tap.muteBehavior = .mutedWhenTapped

        var verificationRing: OpaquePointer?
        defer { if let verificationRing { HDMIRingDestroy(verificationRing) } }
        do {
            let capture = try CaptureSession(selection: .empty, logStats: logStats, probeTap: tap)
            defer { withExtendedLifetime(capture) {} }
            guard let ring = HDMIRingCreate(capture.rate, capture.rate) else {
                throw AudioFailure(message: "無法建立音訊授權測試緩衝區。")
            }
            verificationRing = ring
            try capture.prepare(ring: ring, gains: [:])
            try capture.start()
            try control.fileHandleForWriting.write(contentsOf: Data([1]))
            try control.fileHandleForWriting.close()
            try observeProbe(probe, ring: ring, diagnostics: diagnostics)
            try capture.disconnectIO()
        }
    }

    private func awaitProbeOutput(_ probe: Process, diagnostics: Pipe) throws -> AudioObjectID {
        var pid = probe.processIdentifier
        var address = AudioDevices.address(kAudioHardwarePropertyTranslatePIDToProcessObject)
        let deadline = ProcessInfo.processInfo.systemUptime + 3
        while probe.isRunning, ProcessInfo.processInfo.systemUptime < deadline {
            var processID = AudioObjectID(kAudioObjectUnknown)
            var bytes = UInt32(MemoryLayout<AudioObjectID>.size)
            let status = AudioObjectGetPropertyData(AudioDevices.system, &address, UInt32(MemoryLayout<pid_t>.size),
                                                    &pid, &bytes, &processID)
            if status == noErr, processID != kAudioObjectUnknown,
               AudioDevices.read(processID, AudioDevices.address(kAudioProcessPropertyIsRunningOutput), UInt32(0)) == 1 {
                return processID
            }
            Thread.sleep(forTimeInterval: 0.02)
        }
        if !probe.isRunning { throw probeFailure(diagnostics) }
        throw AudioFailure(message: "音訊測試未能取得獨立的播放程序。")
    }

    private func probeFailure(_ diagnostics: Pipe) -> AudioFailure {
        let detail = String(decoding: diagnostics.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return AudioFailure(message: detail.isEmpty ? "無法播放音訊測試訊號。" : detail)
    }

    private func observeProbe(_ probe: Process, ring: OpaquePointer, diagnostics: Pipe) throws {
        let timeout = ProcessInfo.processInfo.systemUptime + 3
        let discardFrames: UInt32 = 8_192
        var discard = [Float](repeating: 0, count: Int(discardFrames))
        var stats = HDMIRingStats()
        var observed = false
        repeat {
            HDMIRingGetStats(ring, &stats)
            observed = observed || stats.inputPeak > 0.0005
            if !observed {
                // Keep space available for the test signal without starting an HDMI sink.
                _ = HDMIRingReadPlanar(ring, &discard, nil, discardFrames)
            }
            Thread.sleep(forTimeInterval: 0.01)
        } while probe.isRunning && ProcessInfo.processInfo.systemUptime < timeout
        guard !probe.isRunning else { throw AudioFailure(message: "音訊測試播放逾時。") }
        guard probe.terminationStatus == 0 else { throw probeFailure(diagnostics) }
        HDMIRingGetStats(ring, &stats)
        if !observed, stats.inputPeak <= 0.0005 {
            if logStats {
                fputs("HDMI authorization probe failed input=\(stats.inputFrames) inputPeak=\(stats.inputPeak)\n", stderr)
            }
            throw HDMISystemAudioAuthorizationRequired.signalNotObserved
        }
    }

    static func emitProbe(rate: Double, deviceUID: String) throws {
        guard let device = AudioDevices.id(for: deviceUID), AudioDevices.canOutput(device) else {
            throw AudioFailure(message: "找不到音訊測試裝置。")
        }
        let playback = AuthorizationProbePlayback(rate: rate)
        let callback: AudioQueueOutputCallback = { context, queue, buffer in
            guard let context else { return }
            Unmanaged<AuthorizationProbePlayback>.fromOpaque(context).takeUnretainedValue().refill(queue: queue, buffer: buffer)
        }
        let bytesPerFrame = UInt32(2 * MemoryLayout<Float>.stride)
        var format = AudioStreamBasicDescription(mSampleRate: rate, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagsNativeFloatPacked, mBytesPerPacket: bytesPerFrame, mFramesPerPacket: 1,
            mBytesPerFrame: bytesPerFrame, mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0)
        var output: AudioQueueRef?
        try AudioDevices.check(AudioQueueNewOutput(&format, callback, Unmanaged.passUnretained(playback).toOpaque(),
                                                   nil, nil, 0, &output), "建立音訊測試播放")
        guard let output else { throw AudioFailure(message: "無法建立音訊測試播放。") }
        defer {
            AudioQueueDispose(output, true)
            withExtendedLifetime(playback) {}
        }
        let preferredUID = deviceUID as CFString
        var preferredDevice = Unmanaged.passUnretained(preferredUID)
        let deviceSize = UInt32(MemoryLayout.size(ofValue: preferredDevice))
        try AudioDevices.check(AudioQueueSetProperty(output, kAudioQueueProperty_CurrentDevice,
                                                      &preferredDevice, deviceSize), "選取音訊測試裝置")
        var selectedDevice: Unmanaged<CFString>?
        var selectedSize = deviceSize
        try AudioDevices.check(AudioQueueGetProperty(output, kAudioQueueProperty_CurrentDevice,
                                                      &selectedDevice, &selectedSize), "確認音訊測試裝置")
        guard selectedDevice?.takeUnretainedValue() as String? == deviceUID else {
            throw AudioFailure(message: "無法使用指定的音訊測試裝置。")
        }

        let bufferSize = UInt32(playback.tone.count * MemoryLayout<Float>.size)
        var buffer: AudioQueueBufferRef?
        try AudioDevices.check(AudioQueueAllocateBuffer(output, bufferSize, &buffer), "建立音訊測試緩衝區")
        guard let buffer else { throw AudioFailure(message: "無法建立音訊測試緩衝區。") }
        let silenceBytes = UInt32(rate * 0.1) * bytesPerFrame
        memset(buffer.pointee.mAudioData, 0, Int(silenceBytes))
        buffer.pointee.mAudioDataByteSize = silenceBytes
        try AudioDevices.check(AudioQueueEnqueueBuffer(output, buffer, 0, nil), "安排音訊測試播放")
        try AudioDevices.check(AudioQueueStart(output, nil), "啟動音訊測試播放")
        guard try FileHandle.standardInput.read(upToCount: 1) == Data([1]) else { return }
        playback.allowTone.signal()
        guard playback.finished.wait(timeout: .now() + 1.5) == .success else {
            throw AudioFailure(message: "音訊測試裝置未完成播放。")
        }
        try AudioDevices.check(playback.status, "安排音訊測試播放")
        try AudioDevices.check(AudioQueueStop(output, false), "結束音訊測試播放")
        let deadline = ProcessInfo.processInfo.systemUptime + 0.8
        repeat {
            var running: UInt32 = 0
            var size = UInt32(MemoryLayout.size(ofValue: running))
            try AudioDevices.check(AudioQueueGetProperty(output, kAudioQueueProperty_IsRunning, &running, &size),
                                   "確認音訊測試已結束")
            if running == 0 { return }
            Thread.sleep(forTimeInterval: 0.01)
        } while ProcessInfo.processInfo.systemUptime < deadline
        throw AudioFailure(message: "音訊測試裝置未完成播放。")
    }

    @discardableResult
    func refreshGain() -> Bool {
        guard let ring else { return false }
        guard AudioDevices.uid(target) == originals.target, AudioDevices.canOutput(target),
              AudioDevices.defaultDevice(AudioDevices.media) == virtual,
              let gain = AudioDevices.gain(virtual) else { return false }
        HDMIRingSetGain(ring, gain)
        guard updateMixer(ring: ring) else { return false }
        if logStats {
            var stats = HDMIRingStats()
            HDMIRingGetStats(ring, &stats)
            fputs("HDMI gain=\(gain) inputPeak=\(stats.inputPeak) outputPeak=\(stats.outputPeak) rendered=\(stats.renderedFrames)\n", stderr)
            capture?.log(gains: appGains)
        }
        return true
    }

    private func startRecovery() throws {
        guard let executable = Bundle.main.executableURL else { throw AudioFailure(message: "找不到音訊復原工具。") }
        let helper = Process()
        helper.executableURL = executable
        helper.arguments = ["--recover", originals.media ?? "", originals.alerts ?? "", originals.target]
        let input = Pipe()
        let ready = Pipe()
        helper.standardInput = input
        helper.standardOutput = ready
        try helper.run()
        // The single-byte acknowledgement ensures recovery is listening before Core Audio changes.
        let acknowledgement = ready.fileHandleForReading.readData(ofLength: 1)
        guard acknowledgement == Data([1]) else {
            try? input.fileHandleForWriting.close()
            throw AudioFailure(message: "無法啟動音訊復原工具。")
        }
        recovery = helper
        recoveryInput = input.fileHandleForWriting
    }

    func stop() {
        isPerAppMixerActive = false
        preparedOutputRate = nil
        if recovery != nil { originals.restore() }
        try? recoveryInput?.close()
        recoveryInput = nil
        recovery = nil
        sink?.close()
        sink = nil
        capture = nil
        if let ring { HDMIRingDestroy(ring); self.ring = nil }
    }

    deinit { stop() }
}
