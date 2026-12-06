import AudioToolbox
import CoreAudio
import Foundation

enum TapError: Error, CustomStringConvertible {
    case createTap(OSStatus), createAggregate(OSStatus), createIOProc(OSStatus), start(OSStatus)

    var description: String {
        switch self {
        case .createTap(let s): "AudioHardwareCreateProcessTap failed (\(s))"
        case .createAggregate(let s): "AudioHardwareCreateAggregateDevice failed (\(s))"
        case .createIOProc(let s): "AudioDeviceCreateIOProcID failed (\(s))"
        case .start(let s): "AudioDeviceStart failed (\(s))"
        }
    }
}

/// Per-app volume for a group of processes.
///
/// A Core Audio process tap with `.mutedWhenTapped` silences the app's own output and hands
/// us its audio instead. A private aggregate device clocks the tap against the real output
/// device; its IO proc copies the tapped audio to the output, scaled by `gain`.
final class ProcessTap {
    let processObjects: [AudioObjectID]
    let outputUID: String

    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    /// [0] target gain (written by the UI), [1] last gain applied by the render thread.
    private let gainState: UnsafeMutablePointer<Float32>

    var gain: Float {
        get { gainState[0] }
        set { gainState[0] = max(0, min(newValue, 2)) }
    }

    init(processObjects: [AudioObjectID], outputDevice: AudioDeviceID, outputUID: String, gain: Float) throws {
        self.processObjects = processObjects
        self.outputUID = outputUID
        gainState = .allocate(capacity: 2)
        gainState[0] = gain
        gainState[1] = gain
        do {
            try start(outputDevice: outputDevice)
        } catch {
            teardown()
            gainState.deallocate()
            throw error
        }
    }

    deinit {
        teardown()
        gainState.deallocate()
    }

    private func start(outputDevice: AudioDeviceID) throws {
        let description = CATapDescription(stereoMixdownOfProcesses: processObjects)
        description.uuid = UUID()
        description.name = "VolumeMixer"
        description.muteBehavior = .mutedWhenTapped
        description.isPrivate = true

        var tap = AudioObjectID(kAudioObjectUnknown)
        var status = AudioHardwareCreateProcessTap(description, &tap)
        guard status == noErr else { throw TapError.createTap(status) }
        tapID = tap

        let aggregate: [String: Any] = [
            kAudioAggregateDeviceNameKey: "VolumeMixer Tap",
            kAudioAggregateDeviceUIDKey: "VolumeMixer-\(UUID().uuidString)",
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
            kAudioAggregateDeviceTapListKey: [[
                kAudioSubTapDriftCompensationKey: true,
                kAudioSubTapUIDKey: description.uuid.uuidString,
            ]],
        ]
        var agg = AudioObjectID(kAudioObjectUnknown)
        status = AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &agg)
        guard status == noErr else { throw TapError.createAggregate(status) }
        aggregateID = agg

        // The aggregate's input = the output device's own inputs (e.g. a headset mic) followed by
        // the tap. Skip those, and switch them off so Bluetooth headsets don't drop to call quality.
        let deviceInputs = AudioDevices.streamCount(outputDevice, scope: kAudioObjectPropertyScopeInput)
        let state = gainState
        status = AudioDeviceCreateIOProcIDWithBlock(&procID, agg, nil) { _, input, _, output, _ in
            ProcessTap.render(input: input, output: output, skipInputBuffers: deviceInputs, gain: state)
        }
        guard status == noErr, let procID else { throw TapError.createIOProc(status) }
        if deviceInputs > 0 { disableInputStreams(count: deviceInputs, procID: procID) }

        status = AudioDeviceStart(agg, procID)
        guard status == noErr else { throw TapError.start(status) }
    }

    private func disableInputStreams(count: Int, procID: AudioDeviceIOProcID) {
        var addr = CA.address(kAudioDevicePropertyIOProcStreamUsage, kAudioObjectPropertyScopeInput)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(aggregateID, &addr, 0, nil, &size) == noErr, size >= 12 else { return }
        // struct AudioHardwareIOProcStreamUsage { void *mIOProc; UInt32 mNumberStreams; UInt32 mStreamIsOn[]; }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: 8)
        defer { raw.deallocate() }
        raw.storeBytes(of: unsafeBitCast(procID, to: UnsafeMutableRawPointer.self), as: UnsafeMutableRawPointer.self)
        guard AudioObjectGetPropertyData(aggregateID, &addr, 0, nil, &size, raw) == noErr else { return }
        let streams = Int(raw.load(fromByteOffset: 8, as: UInt32.self))
        for i in 0..<min(count, streams) {
            raw.storeBytes(of: UInt32(0), toByteOffset: 12 + 4 * i, as: UInt32.self)
        }
        AudioObjectSetPropertyData(aggregateID, &addr, 0, nil, size, raw)
    }

    private func teardown() {
        if aggregateID != kAudioObjectUnknown {
            if let procID {
                AudioDeviceStop(aggregateID, procID)
                AudioDeviceDestroyIOProcID(aggregateID, procID)
            }
            AudioHardwareDestroyAggregateDevice(aggregateID)
            aggregateID = AudioObjectID(kAudioObjectUnknown)
        }
        procID = nil
        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = AudioObjectID(kAudioObjectUnknown)
        }
    }

    // MARK: Real-time render (no allocation, no locks)

    private static func render(input: UnsafePointer<AudioBufferList>,
                               output: UnsafeMutablePointer<AudioBufferList>,
                               skipInputBuffers skip: Int,
                               gain: UnsafeMutablePointer<Float32>) {
        let inList = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        let outList = UnsafeMutableAudioBufferListPointer(output)
        let target = gain[0]
        let startGain = gain[1]
        gain[1] = target

        var inChannels = 0
        var b = skip
        while b < inList.count { inChannels += Int(inList[b].mNumberChannels); b += 1 }

        var outChannelBase = 0
        for ob in 0..<outList.count {
            let buffer = outList[ob]
            let channels = Int(buffer.mNumberChannels)
            guard channels > 0, let out = buffer.mData?.assumingMemoryBound(to: Float32.self) else { continue }
            let outFrames = Int(buffer.mDataByteSize) / (MemoryLayout<Float32>.size * channels)

            for c in 0..<channels {
                let global = outChannelBase + c
                // Stereo app → first two output channels; mono source fills every channel pair.
                let sourceIndex: Int? = inChannels == 0 ? nil
                    : global < inChannels ? global
                    : inChannels == 1 ? 0 : nil

                var src: UnsafeMutablePointer<Float32>?
                var srcStride = 1, srcOffset = 0, srcFrames = 0
                if let sourceIndex {
                    var acc = 0
                    var k = skip
                    while k < inList.count {
                        let n = Int(inList[k].mNumberChannels)
                        if sourceIndex < acc + n {
                            src = inList[k].mData?.assumingMemoryBound(to: Float32.self)
                            srcStride = n
                            srcOffset = sourceIndex - acc
                            srcFrames = Int(inList[k].mDataByteSize) / (MemoryLayout<Float32>.size * max(n, 1))
                            break
                        }
                        acc += n
                        k += 1
                    }
                }

                let frames = src == nil ? 0 : min(outFrames, srcFrames)
                if let src, frames > 0 {
                    let step = (target - startGain) / Float32(frames)
                    var g = startGain
                    for f in 0..<frames {
                        g += step
                        out[f * channels + c] = src[f * srcStride + srcOffset] * g
                    }
                }
                var f = frames
                while f < outFrames { out[f * channels + c] = 0; f += 1 }
            }
            outChannelBase += channels
        }
    }
}
