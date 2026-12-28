import Foundation
import CoreAudio
import AppKit

/// Per-process CoreAudio Tap (`AudioHardwareCreateProcessTap`, macOS 14.2+/26) for `Music.app`.
/// Mutes ONLY `Music.app`'s direct hardware path (`.mutedWhenTapped`), processes its live 32-bit float PCM
/// through `AudioDSPEngine` (Studio Parametric EQ + DJ FX + Beat Synth + Deck B), and outputs simultaneously to:
///  - Mac speakers / AirPods / DAC (when no iPhone stream is active), OR
///  - `AudioStreamer` 24-bit ALAC / FLAC lossless stream (silencing Mac speakers without muting other Mac apps).
final class CoreAudioTap: @unchecked Sendable {
    static let shared = CoreAudioTap()

    private let lock = NSLock()
    private let ctrlQueue = DispatchQueue(label: "sonoris.catap", qos: .userInitiated)
    private var tapID: AudioObjectID = kAudioObjectUnknown
    private var aggID: AudioObjectID = kAudioObjectUnknown
    private var ioProcID: AudioDeviceIOProcID?
    private var tappedPID: pid_t = 0
    private var outDeviceUID: String = ""
    private var nominalSR: Double = 48_000
    private var running = false
    private var lastFailAt: CFAbsoluteTime = 0
    private var callbackCount: UInt64 = 0
    private var lastCallbackAt: CFAbsoluteTime = 0
    private var sysOutListener: AudioObjectPropertyListenerBlock?
    private var scratchInterleaved: UnsafeMutablePointer<Float>
    private let scratchCapacityFrames = 8192

    var onActiveChanged: (@Sendable (Bool) -> Void)?

    private init() {
        scratchInterleaved = UnsafeMutablePointer<Float>.allocate(capacity: scratchCapacityFrames * 2)
        scratchInterleaved.initialize(repeating: 0, count: scratchCapacityFrames * 2)
    }

    deinit {
        stop()
        scratchInterleaved.deallocate()
    }

    /// True when the CoreAudio tap is running AND has recently delivered real HAL callbacks.
    var isLive: Bool {
        lock.lock(); defer { lock.unlock() }
        return running && callbackCount > 0 && (CFAbsoluteTimeGetCurrent() - lastCallbackAt) < 2.0
    }

    var isRunning: Bool {
        lock.lock(); defer { lock.unlock() }
        return running
    }

    var activeSampleRate: Int {
        lock.lock(); defer { lock.unlock() }
        return Int(nominalSR.rounded())
    }

    /// Starts or refreshes the Music.app CoreAudio Process Tap. Returns true if created & started without error.
    @discardableResult
    func ensureStarted(force: Bool = false) -> Bool {
        ctrlQueue.sync { ensureStartedLocked(force: force) }
    }

    private func ensureStartedLocked(force: Bool) -> Bool {
        guard let music = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.Music").first else {
            return false
        }
        let pid = music.processIdentifier
        guard let outUID = Self.defaultOutputUID(), !outUID.isEmpty else { return false }

        lock.lock()
        let alreadyRunning = running && tappedPID == pid && outDeviceUID == outUID
        let recentFail = !force && (CFAbsoluteTimeGetCurrent() - lastFailAt) < 10.0
        lock.unlock()
        if alreadyRunning { return true }
        if recentFail { return false }

        stopLocked()

        // Translate Music.app PID -> CoreAudio Process Object ID
        var mpid = pid
        var procObj: AudioObjectID = kAudioObjectUnknown
        var pAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var pSz = UInt32(MemoryLayout<AudioObjectID>.size)
        let s1 = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &pAddr,
            UInt32(MemoryLayout<pid_t>.size),
            &mpid,
            &pSz,
            &procObj
        )
        guard s1 == noErr, procObj != kAudioObjectUnknown else {
            NSLog("[Sonoris] CoreAudioTap TranslatePID failed: %d", s1)
            return false
        }

        // Create private stereo tap muting Music.app's direct hardware output while tapped
        let tapDesc = CATapDescription(stereoMixdownOfProcesses: [procObj])
        tapDesc.name = "Sonoris DSP Tap"
        tapDesc.isPrivate = true
        tapDesc.muteBehavior = .mutedWhenTapped

        var newTapID: AudioObjectID = kAudioObjectUnknown
        let s2 = AudioHardwareCreateProcessTap(tapDesc, &newTapID)
        guard s2 == noErr, newTapID != kAudioObjectUnknown else {
            lock.lock(); lastFailAt = CFAbsoluteTimeGetCurrent(); lock.unlock()
            NSLog("[Sonoris] CoreAudioTap CreateProcessTap failed: %d", s2)
            return false
        }

        // Combine default output device + Music.app tap into a single private Aggregate Device
        let aggDesc: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Sonoris DSP Engine",
            kAudioAggregateDeviceUIDKey: "com.jerryyong.sonoris.dsp.\(UUID().uuidString)",
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceMainSubDeviceKey: outUID,
            kAudioAggregateDeviceClockDeviceKey: outUID,
            kAudioAggregateDeviceSubDeviceListKey: [
                [kAudioSubDeviceUIDKey: outUID]
            ],
            kAudioAggregateDeviceTapListKey: [
                [
                    kAudioSubTapUIDKey: tapDesc.uuid.uuidString,
                    kAudioSubTapDriftCompensationKey: true
                ]
            ]
        ]

        var newAggID: AudioObjectID = kAudioObjectUnknown
        let s3 = AudioHardwareCreateAggregateDevice(aggDesc as CFDictionary, &newAggID)
        guard s3 == noErr, newAggID != kAudioObjectUnknown else {
            AudioHardwareDestroyProcessTap(newTapID)
            NSLog("[Sonoris] CoreAudioTap CreateAggregateDevice failed: %d", s3)
            return false
        }

        // Query aggregate nominal sample rate
        var sr: Float64 = 48_000
        var srSz = UInt32(MemoryLayout<Float64>.size)
        var srAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectGetPropertyData(newAggID, &srAddr, 0, nil, &srSz, &sr) != noErr || sr < 44_100 {
            sr = 48_000
        }
        AudioDSPEngine.shared.setSampleRate(sr)

        // Install real-time HAL IOProc callback
        var newIOProcID: AudioDeviceIOProcID?
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        let s4 = AudioDeviceCreateIOProcID(newAggID, { _, _, inData, _, outData, _, clientData -> OSStatus in
            let tap = Unmanaged<CoreAudioTap>.fromOpaque(clientData!).takeUnretainedValue()
            return tap.renderIO(inData: inData, outData: outData)
        }, selfPtr, &newIOProcID)
        guard s4 == noErr, let ioID = newIOProcID else {
            AudioHardwareDestroyAggregateDevice(newAggID)
            AudioHardwareDestroyProcessTap(newTapID)
            NSLog("[Sonoris] CoreAudioTap CreateIOProc failed: %d", s4)
            return false
        }

        lock.lock()
        tapID = newTapID
        aggID = newAggID
        ioProcID = ioID
        tappedPID = pid
        outDeviceUID = outUID
        nominalSR = sr
        callbackCount = 0
        lastCallbackAt = 0
        running = true
        lock.unlock()

        let s5 = AudioDeviceStart(newAggID, ioID)
        if s5 != noErr {
            lock.lock(); lastFailAt = CFAbsoluteTimeGetCurrent(); lock.unlock()
            NSLog("[Sonoris] CoreAudioTap AudioDeviceStart failed: %d", s5)
            stopLocked()
            return false
        }
        installDefaultOutputWatcher()
        NSLog("[Sonoris] CoreAudioTap started (pid=%d, out=%@, sr=%.0f)", pid, outUID, sr)
        return true
    }

    func stop() {
        ctrlQueue.sync { stopLocked() }
    }

    private func stopLocked() {
        removeDefaultOutputWatcher()
        lock.lock()
        let wasRunning = running
        let a = aggID; aggID = kAudioObjectUnknown
        let t = tapID; tapID = kAudioObjectUnknown
        let io = ioProcID; ioProcID = nil
        running = false
        tappedPID = 0
        outDeviceUID = ""
        callbackCount = 0
        lock.unlock()

        if a != kAudioObjectUnknown, let io {
            AudioDeviceStop(a, io)
            AudioDeviceDestroyIOProcID(a, io)
        }
        if a != kAudioObjectUnknown { AudioHardwareDestroyAggregateDevice(a) }
        if t != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(t) }
        if wasRunning { onActiveChanged?(false) }
    }

    // MARK: - Real-Time HAL Audio Callback (Lock-Free, Zero Heap Allocations)

    private func renderIO(inData: UnsafePointer<AudioBufferList>, outData: UnsafeMutablePointer<AudioBufferList>) -> OSStatus {
        let inList = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inData))
        let outList = UnsafeMutableAudioBufferListPointer(outData)
        guard !outList.isEmpty else { return noErr }

        // Determine frame count from output buffer (most reliable) or input buffer
        let outFrames: Int
        if let o0 = outList.first, o0.mNumberChannels > 0 {
            outFrames = Int(o0.mDataByteSize) / (MemoryLayout<Float>.size * Int(o0.mNumberChannels))
        } else if let i0 = inList.first, i0.mNumberChannels > 0 {
            outFrames = Int(i0.mDataByteSize) / (MemoryLayout<Float>.size * Int(i0.mNumberChannels))
        } else {
            return noErr
        }
        let frames = min(outFrames, scratchCapacityFrames)
        guard frames > 0 else { return noErr }

        // 1. Copy tapped Music.app input into scratchInterleaved [L0, R0, L1, R1, ...]
        let dst = scratchInterleaved
        var copiedInput = false
        if inList.count >= 2,
           let pL = inList[0].mData?.assumingMemoryBound(to: Float.self),
           let pR = inList[1].mData?.assumingMemoryBound(to: Float.self) {
            let inN = min(frames, Int(inList[0].mDataByteSize) / MemoryLayout<Float>.size)
            for i in 0..<inN {
                dst[i * 2] = pL[i]
                dst[i * 2 + 1] = pR[i]
            }
            if inN < frames {
                memset(dst.advanced(by: inN * 2), 0, (frames - inN) * 2 * MemoryLayout<Float>.size)
            }
            copiedInput = true
        } else if let i0 = inList.first, let p = i0.mData?.assumingMemoryBound(to: Float.self) {
            let ch = Int(max(1, i0.mNumberChannels))
            let inN = min(frames, Int(i0.mDataByteSize) / (MemoryLayout<Float>.size * ch))
            if ch >= 2 {
                for i in 0..<inN {
                    dst[i * 2] = p[i * ch]
                    dst[i * 2 + 1] = p[i * ch + 1]
                }
            } else {
                for i in 0..<inN {
                    let s = p[i]
                    dst[i * 2] = s
                    dst[i * 2 + 1] = s
                }
            }
            if inN < frames {
                memset(dst.advanced(by: inN * 2), 0, (frames - inN) * 2 * MemoryLayout<Float>.size)
            }
            copiedInput = true
        }
        if !copiedInput {
            memset(dst, 0, frames * 2 * MemoryLayout<Float>.size)
        }

        // 2. Process through unified 32-bit float Studio Parametric EQ + DJ Engine
        let sr = nominalSR
        AudioDSPEngine.shared.processInterleaved(dst, frameCount: frames, sampleRate: sr)

        // 3. Route to iPhone lossless stream OR Mac speakers (lock-free HAL check!)
        let streaming = AudioStreamer.shared.hasClientsFast
        if streaming {
            // Silence Mac speakers cleanly (other Mac apps stay completely unmuted!)
            for o in outList {
                if let p = o.mData { memset(p, 0, Int(o.mDataByteSize)) }
            }
            AudioStreamer.shared.ingestProcessedFloat32(dst, frameCount: frames, sampleRate: sr)
        } else {
            // Play processed studio audio straight to Mac speakers / AirPods / DAC
            if outList.count >= 2,
               let pL = outList[0].mData?.assumingMemoryBound(to: Float.self),
               let pR = outList[1].mData?.assumingMemoryBound(to: Float.self) {
                for i in 0..<frames {
                    pL[i] = dst[i * 2]
                    pR[i] = dst[i * 2 + 1]
                }
            } else if let o0 = outList.first, let p = o0.mData?.assumingMemoryBound(to: Float.self) {
                let ch = Int(max(1, o0.mNumberChannels))
                if ch == 2 {
                    memcpy(p, dst, frames * 2 * MemoryLayout<Float>.size)
                } else {
                    for i in 0..<frames {
                        p[i * ch] = dst[i * 2]
                        if ch > 1 { p[i * ch + 1] = dst[i * 2 + 1] }
                        for c in 2..<ch { p[i * ch + c] = 0 }
                    }
                }
            }
        }

        let prevCount = callbackCount
        callbackCount &+= 1
        lastCallbackAt = CFAbsoluteTimeGetCurrent()
        if prevCount == 0 {
            let cb = onActiveChanged
            DispatchQueue.global(qos: .utility).async { cb?(true) }
        }
        return noErr
    }

    // MARK: - Default Output Device Watcher

    private func installDefaultOutputWatcher() {
        removeDefaultOutputWatcher()
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self, self.isRunning else { return }
            self.ctrlQueue.asyncAfter(deadline: .now() + 0.25) {
                if self.isRunning { _ = self.ensureStartedLocked(force: true) }
            }
        }
        lock.lock(); sysOutListener = block; lock.unlock()
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, ctrlQueue, block)
    }

    private func removeDefaultOutputWatcher() {
        lock.lock()
        let b = sysOutListener; sysOutListener = nil
        lock.unlock()
        if let b {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, ctrlQueue, b)
        }
    }

    private static func defaultOutputUID() -> String? {
        var dev: AudioDeviceID = kAudioObjectUnknown
        var dAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dSz = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &dAddr, 0, nil, &dSz, &dev) == noErr,
              dev != kAudioObjectUnknown else { return nil }
        var uidRef: Unmanaged<CFString>?
        var uAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var uSz = UInt32(MemoryLayout<CFString?>.size)
        guard AudioObjectGetPropertyData(dev, &uAddr, 0, nil, &uSz, &uidRef) == noErr else { return nil }
        return uidRef?.takeRetainedValue() as String?
    }
}
