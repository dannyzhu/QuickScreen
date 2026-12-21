import AVFAudio
import AudioToolbox
import CoreAudio
import Foundation
import QuickScreenKit

public enum SystemAudioTapError: Error, Sendable, LocalizedError {
    case unsupportedMacOSVersion
    case applicationAudioObjectNotRegistered(Int32)
    case processTapCreationFailed(OSStatus)
    case aggregateDeviceCreationFailed(OSStatus)
    case ioProcSetupFailed(OSStatus)
    case muteUpdateFailed(OSStatus)

    public var errorDescription: String? {
        switch self {
        case .unsupportedMacOSVersion:
            return "系统音频无驱捕获需要 macOS 14.2 及以上版本。"
        case .applicationAudioObjectNotRegistered(let pid):
            return "目标应用（PID \(pid)）尚未注册 CoreAudio 音频会话，正在等待应用发声后自动接入。"
        case .processTapCreationFailed(let status):
            return "创建 CoreAudio 进程音频 Tap 失败（OSStatus \(status)），请检查「录屏与系统录音」权限。"
        case .aggregateDeviceCreationFailed(let status):
            return "创建私有 CoreAudio Aggregate Device 失败（OSStatus \(status)）。"
        case .ioProcSetupFailed(let status):
            return "启动 CoreAudio 音频采集 IOProc 失败（OSStatus \(status)）。"
        case .muteUpdateFailed(let status):
            return "切换本机静音状态失败（OSStatus \(status)）。"
        }
    }
}

public protocol AudioTapBackend: Sendable {
    func startTap(
        scope: AudioCaptureScope,
        muteBehavior: CATapMuteBehavior,
        onPacket: @escaping @Sendable (EncodedAudioPacket) -> Void
    ) throws
    func updateMuteBehavior(_ muteBehavior: CATapMuteBehavior) throws
    func stopTap()
}

/// Process-exit cleanup registry so even abnormal termination releases any active
/// CoreAudio process tap and restores local Mac speaker output immediately.
private final class ActiveTapCleanupRegistry: @unchecked Sendable {
    static let shared = ActiveTapCleanupRegistry()
    private let lock = NSLock()
    private var tapIDs: Set<AudioObjectID> = []
    private var aggregateIDs: Set<AudioDeviceID> = []
    private var registeredExitHook = false

    func register(tapID: AudioObjectID, aggregateDeviceID: AudioDeviceID) {
        lock.withLock {
            tapIDs.insert(tapID)
            if aggregateDeviceID != kAudioObjectUnknown {
                aggregateIDs.insert(aggregateDeviceID)
            }
            if !registeredExitHook {
                registeredExitHook = true
                atexit {
                    ActiveTapCleanupRegistry.shared.emergencyTeardownAll()
                }
            }
        }
    }

    func unregister(tapID: AudioObjectID, aggregateDeviceID: AudioDeviceID) {
        lock.withLock {
            tapIDs.remove(tapID)
            aggregateIDs.remove(aggregateDeviceID)
        }
    }

    func emergencyTeardownAll() {
        let (taps, aggregates) = lock.withLock { () -> ([AudioObjectID], [AudioDeviceID]) in
            let t = Array(tapIDs)
            let a = Array(aggregateIDs)
            tapIDs.removeAll()
            aggregateIDs.removeAll()
            return (t, a)
        }
        for agg in aggregates {
            AudioHardwareDestroyAggregateDevice(agg)
        }
        if #available(macOS 14.2, *) {
            for tap in taps {
                AudioHardwareDestroyProcessTap(tap)
            }
        }
    }
}

/// One converter per tap, confined to its serial IO queue. Keep SRC state across packets.
final class TapPCMConverter: @unchecked Sendable {
    private let source: AVAudioFormat
    private let destination: AVAudioFormat
    private let converter: AVAudioConverter

    init?(format: AVAudioFormat) {
        guard format.sampleRate > 0, format.channelCount > 0,
              let output = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 48_000,
                                         channels: 2, interleaved: true),
              let converter = AVAudioConverter(from: format, to: output) else { return nil }
        source = format
        destination = output
        self.converter = converter
        converter.primeMethod = .none
    }

    func convert(_ buffers: UnsafePointer<AudioBufferList>) -> Data? {
        let list = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: buffers))
        let stride = source.streamDescription.pointee.mBytesPerFrame
        guard stride > 0, let first = list.first, first.mDataByteSize > 0,
              list.count == (source.isInterleaved ? 1 : Int(source.channelCount)),
              list.allSatisfy({ $0.mData != nil && $0.mDataByteSize == first.mDataByteSize }),
              let input = AVAudioPCMBuffer(pcmFormat: source, bufferListNoCopy: buffers) else { return nil }
        let frames = first.mDataByteSize / stride
        guard frames > 0, frames <= input.frameCapacity else { return nil }
        input.frameLength = frames
        let capacity = AVAudioFrameCount(ceil(Double(frames) * 48_000 / source.sampleRate)) + 32
        guard let output = AVAudioPCMBuffer(pcmFormat: destination, frameCapacity: capacity) else { return nil }
        var supplied = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, state in
            if supplied {
                state.pointee = .noDataNow
                return nil
            }
            supplied = true
            state.pointee = .haveData
            return input
        }
        guard status != .error, output.frameLength > 0,
              let bytes = output.audioBufferList.pointee.mBuffers.mData else { return nil }
        return Data(bytes: bytes, count: Int(output.frameLength) * 4)
    }
}

/// Real macOS 14.2+ CoreAudio `CATapDescription` + `AudioHardwareCreateProcessTap`
/// + private Aggregate Device IOProc backend.
public final class CoreAudioProcessTapBackend: AudioTapBackend, @unchecked Sendable {
    private let lock = NSLock()
    private let ioQueue = DispatchQueue(label: "com.quickscreen.audio.tap", qos: .userInteractive)
    private let sessionClock: SessionMediaClock
    private var tapID: AudioObjectID = kAudioObjectUnknown
    private var aggregateDeviceID: AudioDeviceID = kAudioObjectUnknown
    private var ioProcID: AudioDeviceIOProcID?
    private var tapDescription: CATapDescription?

    public init(sessionClock: SessionMediaClock = SessionMediaClock()) {
        self.sessionClock = sessionClock
    }

    public func currentPTSMilliseconds() -> UInt32 {
        sessionClock.ptsMilliseconds()
    }

    static func capturePTS(_ input: AudioTimeStamp, frames: UInt32, clock: SessionMediaClock) -> UInt32 {
        let host = input.mFlags.contains(.hostTimeValid) ? AudioConvertHostTimeToNanos(input.mHostTime) : nil
        return clock.capturePTS(hostNanoseconds: host, audioFrames: frames)
    }

    public func startTap(
        scope: AudioCaptureScope,
        muteBehavior: CATapMuteBehavior,
        onPacket: @escaping @Sendable (EncodedAudioPacket) -> Void
    ) throws {
        guard #available(macOS 14.2, *) else {
            throw SystemAudioTapError.unsupportedMacOSVersion
        }
        stopTap()

        let description: CATapDescription
        let aggregateName: String
        switch scope {
        case .systemGlobal:
            let selfProcessObject = Self.lookupProcessAudioObject(forPID: getpid())
            let excluded = selfProcessObject.map { [$0] } ?? []
            description = SystemAudioTapEngine.makeTapDescription(
                excludingProcessObjects: excluded,
                muteLocalOutput: muteBehavior == .muted
            )
            aggregateName = "QuickScreen System Audio Tap"

        case .application(let pid):
            // Privacy invariant: NEVER fall back to system-global tap when per-app PID is requested!
            guard let processObj = Self.lookupProcessAudioObject(forPID: pid) else {
                throw SystemAudioTapError.applicationAudioObjectNotRegistered(pid)
            }
            description = SystemAudioTapEngine.makeApplicationTapDescription(
                processObjects: [processObj],
                muteLocalOutput: muteBehavior == .muted
            )
            aggregateName = "QuickScreen App Audio Tap (\(pid))"
        }
        description.muteBehavior = muteBehavior

        var createdTapID: AudioObjectID = kAudioObjectUnknown
        let tapStatus = AudioHardwareCreateProcessTap(description, &createdTapID)
        guard tapStatus == noErr, createdTapID != kAudioObjectUnknown else {
            throw SystemAudioTapError.processTapCreationFailed(tapStatus)
        }

        let aggregateUID = "com.quickscreen.audio.aggregate.\(UUID().uuidString)"
        let tapUID = description.uuid.uuidString
        let aggregateDict: [String: Any] = [
            kAudioAggregateDeviceNameKey: aggregateName,
            kAudioAggregateDeviceUIDKey: aggregateUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceTapListKey: [
                [
                    kAudioSubTapUIDKey: tapUID,
                    kAudioSubTapDriftCompensationKey: true
                ]
            ]
        ]

        var createdAggregateID: AudioDeviceID = kAudioObjectUnknown
        let aggStatus = AudioHardwareCreateAggregateDevice(aggregateDict as CFDictionary, &createdAggregateID)
        guard aggStatus == noErr, createdAggregateID != kAudioObjectUnknown else {
            AudioHardwareDestroyProcessTap(createdTapID)
            throw SystemAudioTapError.aggregateDeviceCreationFailed(aggStatus)
        }

        var address = AudioObjectPropertyAddress(mSelector: kAudioTapPropertyFormat,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var format = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let formatStatus = AudioObjectGetPropertyData(createdTapID, &address, 0, nil, &size, &format)
        guard formatStatus == noErr, let source = AVAudioFormat(streamDescription: &format),
              let pcmConverter = TapPCMConverter(format: source) else {
            AudioHardwareDestroyAggregateDevice(createdAggregateID)
            AudioHardwareDestroyProcessTap(createdTapID)
            throw SystemAudioTapError.ioProcSetupFailed(formatStatus == noErr ? kAudioFormatUnsupportedDataFormatError : formatStatus)
        }

        let sharedClock = self.sessionClock
        var createdIOProcID: AudioDeviceIOProcID?
        let ioStatus = AudioDeviceCreateIOProcIDWithBlock(&createdIOProcID, createdAggregateID, ioQueue) { _, inInputData, inputTime, _, _ in
            guard let pcm16 = pcmConverter.convert(inInputData) else { return }
            let ptsMs = Self.capturePTS(inputTime.pointee, frames: UInt32(pcm16.count / 4), clock: sharedClock)

            onPacket(EncodedAudioPacket(
                ptsMs: ptsMs,
                sampleRate: 48_000,
                channels: 2,
                payload: pcm16
            ))
        }

        guard ioStatus == noErr, let validIOProcID = createdIOProcID else {
            AudioHardwareDestroyAggregateDevice(createdAggregateID)
            AudioHardwareDestroyProcessTap(createdTapID)
            throw SystemAudioTapError.ioProcSetupFailed(ioStatus)
        }

        let startStatus = AudioDeviceStart(createdAggregateID, validIOProcID)
        guard startStatus == noErr else {
            AudioDeviceDestroyIOProcID(createdAggregateID, validIOProcID)
            AudioHardwareDestroyAggregateDevice(createdAggregateID)
            AudioHardwareDestroyProcessTap(createdTapID)
            throw SystemAudioTapError.ioProcSetupFailed(startStatus)
        }

        lock.withLock {
            self.tapID = createdTapID
            self.aggregateDeviceID = createdAggregateID
            self.ioProcID = validIOProcID
            self.tapDescription = description
        }
        ActiveTapCleanupRegistry.shared.register(tapID: createdTapID, aggregateDeviceID: createdAggregateID)
    }

    public func updateMuteBehavior(_ muteBehavior: CATapMuteBehavior) throws {
        guard #available(macOS 14.2, *) else {
            throw SystemAudioTapError.unsupportedMacOSVersion
        }
        let (activeTapID, activeDescription) = lock.withLock { (tapID, tapDescription) }
        guard activeTapID != kAudioObjectUnknown, let desc = activeDescription else { return }

        desc.muteBehavior = muteBehavior
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyDescription,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var mutableDesc = desc
        let status = withUnsafePointer(to: &mutableDesc) { ptr in
            AudioObjectSetPropertyData(
                activeTapID,
                &address,
                0,
                nil,
                UInt32(MemoryLayout<CATapDescription>.size),
                ptr
            )
        }
        guard status == noErr else {
            throw SystemAudioTapError.muteUpdateFailed(status)
        }
    }

    public func stopTap() {
        let (activeTapID, activeAggID, activeIOProc) = lock.withLock { () -> (AudioObjectID, AudioDeviceID, AudioDeviceIOProcID?) in
            let t = tapID
            let a = aggregateDeviceID
            let p = ioProcID
            tapID = kAudioObjectUnknown
            aggregateDeviceID = kAudioObjectUnknown
            ioProcID = nil
            tapDescription = nil
            return (t, a, p)
        }

        if activeAggID != kAudioObjectUnknown {
            if let activeIOProc {
                AudioDeviceStop(activeAggID, activeIOProc)
                AudioDeviceDestroyIOProcID(activeAggID, activeIOProc)
            }
            AudioHardwareDestroyAggregateDevice(activeAggID)
        }
        if #available(macOS 14.2, *), activeTapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(activeTapID)
        }
        if activeTapID != kAudioObjectUnknown {
            ActiveTapCleanupRegistry.shared.unregister(tapID: activeTapID, aggregateDeviceID: activeAggID)
        }
    }

    deinit {
        stopTap()
    }

    public static func lookupProcessAudioObject(forPID pid: pid_t) -> AudioObjectID? {
        guard pid > 0 else { return nil }
        var mutablePID = pid
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var processObject: AudioObjectID = kAudioObjectUnknown
        var dataSize = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            UInt32(MemoryLayout<pid_t>.size),
            &mutablePID,
            &dataSize,
            &processObject
        )
        guard status == noErr, processObject != kAudioObjectUnknown else { return nil }
        return processObject
    }
}

public final class SystemAudioTapEngine: AudioCapturing, @unchecked Sendable {
    private let backend: any AudioTapBackend
    private let retryInterval: Duration
    private let lock = NSLock()
    // Serialize CoreAudio setup, retry, mute changes and teardown. The audio
    // callback never takes this lock, even while AudioDeviceStop drains I/O.
    private let lifecycle = NSLock()
    private var primaryTapActive = false
    private var desiredMuteBehavior: CATapMuteBehavior = .muted
    private var generation: UInt64 = 0
    private var retryTask: Task<Void, Never>?

    public init(
        backend: any AudioTapBackend = CoreAudioProcessTapBackend(),
        retryInterval: Duration = .seconds(1)
    ) {
        self.backend = backend
        self.retryInterval = retryInterval
    }

    public convenience init(
        sessionClock: SessionMediaClock,
        retryInterval: Duration = .seconds(1)
    ) {
        self.init(
            backend: CoreAudioProcessTapBackend(sessionClock: sessionClock),
            retryInterval: retryInterval
        )
    }

    public var isPrimaryTapActive: Bool {
        lock.withLock { primaryTapActive }
    }

    @available(macOS 14.2, *)
    public static func makeTapDescription(
        excludingProcessObjects: [AudioObjectID],
        muteLocalOutput: Bool
    ) -> CATapDescription {
        let desc = CATapDescription(stereoGlobalTapButExcludeProcesses: excludingProcessObjects)
        desc.name = "QuickScreen System Audio Tap"
        desc.isPrivate = true
        desc.muteBehavior = muteLocalOutput ? .muted : .unmuted
        return desc
    }

    @available(macOS 14.2, *)
    public static func makeApplicationTapDescription(
        processObjects: [AudioObjectID],
        muteLocalOutput: Bool
    ) -> CATapDescription {
        let desc = CATapDescription(stereoMixdownOfProcesses: processObjects)
        desc.name = "QuickScreen App Audio Tap"
        desc.isPrivate = true
        desc.muteBehavior = muteLocalOutput ? .muted : .unmuted
        return desc
    }

    public static func convertFloat32ToInt16PCM(samples: [Float]) -> Data {
        var output = Data(count: samples.count * MemoryLayout<Int16>.size)
        output.withUnsafeMutableBytes { rawBuffer in
            let int16Buffer = rawBuffer.bindMemory(to: Int16.self)
            for idx in samples.indices {
                let clamped = max(-1.0, min(1.0, samples[idx]))
                int16Buffer[idx] = Int16(clamped * 32767.0)
            }
        }
        return output
    }

    public func startCapture(
        scope: AudioCaptureScope,
        muteLocalOutput: Bool,
        onAudioPacket: @escaping @Sendable (EncodedAudioPacket) -> Void
    ) async throws {
        try lifecycle.withLock {
            stopLocked()
            desiredMuteBehavior = muteLocalOutput ? .muted : .unmuted
            do {
                try backend.startTap(scope: scope, muteBehavior: desiredMuteBehavior, onPacket: onAudioPacket)
                lock.withLock { primaryTapActive = true }
            } catch SystemAudioTapError.applicationAudioObjectNotRegistered(let pid) {
                guard case .application = scope else {
                    throw SystemAudioTapError.applicationAudioObjectNotRegistered(pid)
                }
                // Wait for this PID only. Never fall back to desktop audio.
                let currentGen = generation
                retryTask = Task { [weak self, retryInterval] in
                    while !Task.isCancelled {
                        do { try await Task.sleep(for: retryInterval) } catch { return }
                        guard let self else { return }
                        let retry = self.lifecycle.withLock {
                            guard currentGen == self.generation, !Task.isCancelled else { return false }
                            do {
                                try self.backend.startTap(scope: scope, muteBehavior: self.desiredMuteBehavior,
                                                          onPacket: onAudioPacket)
                                self.lock.withLock { self.primaryTapActive = true }
                            } catch SystemAudioTapError.applicationAudioObjectNotRegistered {
                                return true
                            } catch {
                                // Other CoreAudio failures are not transient PID registration.
                            }
                            self.retryTask = nil
                            return false
                        }
                        if !retry { return }
                    }
                }
            }
        }
    }

    public func updateMuteLocalOutput(_ muted: Bool) throws {
        try lifecycle.withLock {
            desiredMuteBehavior = muted ? .muted : .unmuted
            if isPrimaryTapActive { try backend.updateMuteBehavior(desiredMuteBehavior) }
        }
    }

    public func stopCapture() {
        lifecycle.withLock { stopLocked() }
    }

    private func stopLocked() {
        generation &+= 1
        retryTask?.cancel()
        retryTask = nil
        if isPrimaryTapActive {
            lock.withLock { primaryTapActive = false }
            backend.stopTap()
        }
    }

    deinit {
        stopCapture()
    }
}
