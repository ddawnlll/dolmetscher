import Foundation
import CoreAudio
import AudioToolbox

public enum AudioCaptureError: Error, LocalizedError, Equatable {
    case permissionDenied(OSStatus)
    case coreAudio(operation: String, status: OSStatus)
    case noProcessAudioObjects(pids: [Int32])
    case unsupportedFormat(String)

    public var errorDescription: String? {
        switch self {
        case .permissionDenied(let status):
            return "Audio capture permission was denied (OSStatus \(status)). Open System Settings > Privacy & Security > Screen & System Audio Recording, allow Dolmetscher, then click Start."
        case .coreAudio(let operation, let status):
            return "CoreAudio \(operation) failed (OSStatus \(status)). Check System Settings > Privacy & Security > Screen & System Audio Recording."
        case .noProcessAudioObjects(let pids):
            return "Discord is running (PIDs \(pids.map(String.init).joined(separator: ", "))) but exposes no CoreAudio process objects yet. Join a voice channel or restart Discord, then click Start."
        case .unsupportedFormat(let detail):
            return "Unsupported CoreAudio tap format: \(detail)"
        }
    }

    public static func mapped(status: OSStatus, operation: String) -> AudioCaptureError {
        let permissionStatuses: [OSStatus] = [
            0x21686F67, // '!hog' kAudioHardwareDevicePermissionsError
            OSStatus(kAudioHardwareIllegalOperationError),
            -4
        ]
        if permissionStatuses.contains(status) {
            return .permissionDenied(status)
        }
        return .coreAudio(operation: operation, status: status)
    }
}

public protocol AudioTapHandle: AnyObject {
    var formatDescription: String { get }
    func stop()
}

public protocol AudioTapEngine: AnyObject {
    func start(targetProcess: DiscordProcessInfo, onChunk: @escaping (AudioChunk) -> Void) throws -> AudioTapHandle
}

public protocol AudioCaptureSource: AnyObject {
    var formatDescription: String { get }
    func start(targetProcess: DiscordProcessInfo, onChunk: @escaping (AudioChunk) -> Void) throws
    func stop()
}

public final class CoreAudioProcessTapCapture: AudioCaptureSource {
    private let engine: AudioTapEngine
    private var handle: AudioTapHandle?
    private let lock = NSLock()

    public init(engine: AudioTapEngine = CoreAudioTapEngine()) {
        self.engine = engine
    }

    public var formatDescription: String {
        lock.lock()
        defer { lock.unlock() }
        return handle?.formatDescription ?? ""
    }

    public func start(targetProcess: DiscordProcessInfo, onChunk: @escaping (AudioChunk) -> Void) throws {
        stop()
        let newHandle = try engine.start(targetProcess: targetProcess, onChunk: onChunk)
        lock.lock()
        handle = newHandle
        lock.unlock()
    }

    public func stop() {
        lock.lock()
        let current = handle
        handle = nil
        lock.unlock()
        current?.stop()
    }

    deinit {
        stop()
    }
}

public final class CoreAudioTapEngine: AudioTapEngine {
    public init() {}

    public func start(targetProcess: DiscordProcessInfo, onChunk: @escaping (AudioChunk) -> Void) throws -> AudioTapHandle {
        let objectIDs = targetProcess.pids.compactMap { Self.processObjectID(forPID: $0) }
        guard !objectIDs.isEmpty else {
            throw AudioCaptureError.noProcessAudioObjects(pids: targetProcess.pids)
        }

        let description = CATapDescription(monoMixdownOfProcesses: objectIDs)
        description.name = "Dolmetscher Discord Tap"
        description.isPrivate = true
        description.isExclusive = false

        var tapID = AudioObjectID(0)
        var status = AudioHardwareCreateProcessTap(description, &tapID)
        guard status == noErr else {
            throw AudioCaptureError.mapped(status: status, operation: "create process tap")
        }

        do {
            guard let tapUID = Self.stringProperty(tapID, selector: kAudioTapPropertyUID) else {
                throw AudioCaptureError.coreAudio(operation: "read tap UID", status: kAudioHardwareUnspecifiedError)
            }
            guard let format = Self.tapFormat(tapID) else {
                throw AudioCaptureError.coreAudio(operation: "read tap format", status: kAudioHardwareUnspecifiedError)
            }
            let formatDescription = "\(Int(format.mSampleRate))Hz \(format.mChannelsPerFrame)ch \(Self.formatSummary(format))"

            let aggregateUID = UUID().uuidString
            let tapList: [[String: Any]] = [[
                kAudioSubTapUIDKey as String: tapUID,
                kAudioSubTapDriftCompensationKey as String: true
            ]]
            let aggregateDescription: [String: Any] = [
                kAudioAggregateDeviceNameKey as String: "Dolmetscher Tap",
                kAudioAggregateDeviceUIDKey as String: aggregateUID,
                kAudioAggregateDeviceMainSubDeviceKey as String: "",
                kAudioAggregateDeviceSubDeviceListKey as String: [],
                kAudioAggregateDeviceIsPrivateKey as String: true,
                kAudioAggregateDeviceIsStackedKey as String: false,
                kAudioAggregateDeviceTapAutoStartKey as String: false,
                kAudioAggregateDeviceTapListKey as String: tapList
            ]

            var aggregateID = AudioObjectID(0)
            status = AudioHardwareCreateAggregateDevice(aggregateDescription as CFDictionary, &aggregateID)
            guard status == noErr else {
                throw AudioCaptureError.mapped(status: status, operation: "create aggregate device")
            }

            do {
                let renderState = try TapRenderState(format: format, onChunk: onChunk)
                let ioQueue = DispatchQueue(label: "com.ddawnlll.dolmetscher.audio-io", qos: .userInteractive)
                var ioProcID: AudioDeviceIOProcID?
                status = AudioDeviceCreateIOProcIDWithBlock(&ioProcID, aggregateID, ioQueue) { _, inputData, _, _, _ in
                    renderState.process(inputData: inputData)
                }
                guard status == noErr, let ioProc = ioProcID else {
                    throw AudioCaptureError.mapped(status: status, operation: "create IO proc")
                }

                do {
                    status = AudioDeviceStart(aggregateID, ioProc)
                    guard status == noErr else {
                        throw AudioCaptureError.mapped(status: status, operation: "start aggregate device")
                    }
                    return CoreAudioTapHandle(
                        tapID: tapID,
                        aggregateID: aggregateID,
                        ioProcID: ioProc,
                        formatDescription: formatDescription
                    )
                } catch {
                    AudioDeviceDestroyIOProcID(aggregateID, ioProc)
                    throw error
                }
            } catch {
                AudioHardwareDestroyAggregateDevice(aggregateID)
                throw error
            }
        } catch {
            AudioHardwareDestroyProcessTap(tapID)
            throw error
        }
    }

    private static func processObjectID(forPID pid: Int32) -> AudioObjectID? {
        var pidValue = pid_t(pid)
        var objectID = AudioObjectID(0)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            UInt32(MemoryLayout<pid_t>.size),
            &pidValue,
            &size,
            &objectID
        )
        guard status == noErr, objectID != 0 else { return nil }
        return objectID
    }

    private static func stringProperty(_ objectID: AudioObjectID, selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: CFString?
        var size = UInt32(MemoryLayout<CFString?>.size)
        let status = withUnsafeMutablePointer(to: &value) { pointer -> OSStatus in
            AudioObjectGetPropertyData(objectID, &address, 0, nil, &size, pointer)
        }
        guard status == noErr, let value = value else { return nil }
        return value as String
    }

    private static func tapFormat(_ tapID: AudioObjectID) -> AudioStreamBasicDescription? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var format = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let status = AudioObjectGetPropertyData(tapID, &address, 0, nil, &size, &format)
        return status == noErr ? format : nil
    }

    private static func formatSummary(_ format: AudioStreamBasicDescription) -> String {
        let isFloat = (format.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        return isFloat ? "Float32" : "Int\(format.mBitsPerChannel)"
    }
}

private final class CoreAudioTapHandle: AudioTapHandle {
    private var tapID: AudioObjectID
    private var aggregateID: AudioObjectID
    private var ioProcID: AudioDeviceIOProcID?
    public let formatDescription: String
    private let lock = NSLock()

    init(tapID: AudioObjectID, aggregateID: AudioObjectID, ioProcID: AudioDeviceIOProcID, formatDescription: String) {
        self.tapID = tapID
        self.aggregateID = aggregateID
        self.ioProcID = ioProcID
        self.formatDescription = formatDescription
    }

    func stop() {
        lock.lock()
        defer { lock.unlock() }
        guard tapID != 0 || aggregateID != 0 else { return }
        if aggregateID != 0, let proc = ioProcID {
            AudioDeviceStop(aggregateID, proc)
            AudioDeviceDestroyIOProcID(aggregateID, proc)
            ioProcID = nil
        }
        if aggregateID != 0 {
            AudioHardwareDestroyAggregateDevice(aggregateID)
            aggregateID = 0
        }
        if tapID != 0 {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = 0
        }
    }

    deinit {
        stop()
    }
}

private final class TapRenderState {
    private let encoding: AudioSampleEncoding
    private let channels: Int
    private let sampleRate: Double
    private let onChunk: (AudioChunk) -> Void
    private var assembler = ChunkAssembler()
    private let lock = NSLock()

    init(format: AudioStreamBasicDescription, onChunk: @escaping (AudioChunk) -> Void) throws {
        guard format.mFormatID == kAudioFormatLinearPCM else {
            throw AudioCaptureError.unsupportedFormat("non-PCM format \(format.mFormatID)")
        }
        let isFloat = (format.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        if isFloat {
            guard format.mBitsPerChannel == 32 else {
                throw AudioCaptureError.unsupportedFormat("\(format.mBitsPerChannel)-bit float")
            }
            encoding = .float32
        } else {
            guard format.mBitsPerChannel == 16 else {
                throw AudioCaptureError.unsupportedFormat("\(format.mBitsPerChannel)-bit integer")
            }
            encoding = .int16
        }
        channels = Int(max(format.mChannelsPerFrame, 1))
        sampleRate = format.mSampleRate > 0 ? format.mSampleRate : 48000
        self.onChunk = onChunk
    }

    func process(inputData: UnsafePointer<AudioBufferList>) {
        let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inputData))
        guard !buffers.isEmpty else { return }
        let bytesPerSample = encoding == .float32 ? 4 : 2
        var raw = Data()
        if buffers.count == 1 {
            guard let dataPtr = buffers[0].mData else { return }
            raw = Data(bytes: dataPtr, count: Int(buffers[0].mDataByteSize))
        } else {
            let frames = Int(buffers[0].mDataByteSize) / bytesPerSample
            raw.reserveCapacity(frames * channels * bytesPerSample)
            for frame in 0..<frames {
                for channel in 0..<min(channels, buffers.count) {
                    guard let dataPtr = buffers[channel].mData else { continue }
                    let offset = frame * bytesPerSample
                    raw.append(dataPtr.assumingMemoryBound(to: UInt8.self) + offset, count: bytesPerSample)
                }
            }
        }
        let pcm16k = PCM16kConverter.convertTo16kMonoPCM16(
            raw: raw,
            encoding: encoding,
            channels: channels,
            sampleRate: sampleRate
        )
        lock.lock()
        let chunks = assembler.append(pcm16k)
        lock.unlock()
        for chunk in chunks {
            onChunk(chunk)
        }
    }
}
