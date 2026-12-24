import Foundation
import CoreAudio
import AudioToolbox
import Testing
@testable import DolmetscherCore

final class DiscordProcessFinderTests: XCTestCase {
    func testProcessListParserHandlesSpacesInPaths() async throws {
        let output = """
          10     1 /Applications/Discord.app/Contents/MacOS/Discord
          11    10 /Applications/Discord.app/Contents/Frameworks/Discord Helper.app/Contents/MacOS/Discord Helper
          12    11 /Applications/Discord.app/Contents/Frameworks/Discord Helper (Renderer).app/Contents/MacOS/Discord Helper (Renderer)
          13     1 /Applications/Google Chrome.app/Contents/MacOS/Google Chrome
          bad line
        """
        let entries = ProcessListParser.parse(output)
        XCTAssertEqual(entries.count, 4)
        XCTAssertEqual(entries[0], ProcessEntry(pid: 10, ppid: 1, command: "/Applications/Discord.app/Contents/MacOS/Discord"))
        XCTAssertEqual(entries[2].pid, 12)
        XCTAssertEqual(entries[2].ppid, 11)
        XCTAssertTrue(entries[2].command.contains("Discord Helper (Renderer)"))
        XCTAssertTrue(entries[3].command.contains("Google Chrome"))
    }

    func testFinderSelectsDiscordRootAndOnlyItsTree() async throws {
        let entries = [
            ProcessEntry(pid: 1, ppid: 0, command: "/sbin/launchd"),
            ProcessEntry(pid: 10, ppid: 1, command: "/Applications/Discord.app/Contents/MacOS/Discord"),
            ProcessEntry(pid: 11, ppid: 10, command: "/Applications/Discord.app/Contents/Frameworks/Discord Helper.app/Contents/MacOS/Discord Helper"),
            ProcessEntry(pid: 12, ppid: 11, command: "/Applications/Discord.app/Contents/Frameworks/Discord Helper (Renderer).app/Contents/MacOS/Discord Helper (Renderer)"),
            ProcessEntry(pid: 13, ppid: 1, command: "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"),
            ProcessEntry(pid: 20, ppid: 1, command: "/Applications/Discord Canary.app/Contents/MacOS/Discord Canary"),
            ProcessEntry(pid: 21, ppid: 20, command: "/Applications/Discord Canary.app/Contents/Frameworks/Discord Helper.app/Contents/MacOS/Discord Helper")
        ]
        let finder = DiscordProcessFinder(provider: StaticProcessListProvider(entries: entries))
        let result = finder.findDiscordRoot()
        XCTAssertEqual(result?.rootPid, 10)
        XCTAssertEqual(result?.processName, "Discord")
        XCTAssertEqual(result?.childCount, 2)
        XCTAssertEqual(result?.pids, [10, 11, 12])
        XCTAssertFalse(result?.pids.contains(13) ?? true)
        XCTAssertFalse(result?.pids.contains(1) ?? true)
    }

    func testFinderReturnsNilWhenDiscordNotRunning() async throws {
        let entries = [
            ProcessEntry(pid: 1, ppid: 0, command: "/sbin/launchd"),
            ProcessEntry(pid: 50, ppid: 1, command: "/usr/bin/discordian"),
            ProcessEntry(pid: 51, ppid: 1, command: "/Applications/Something.app/Contents/MacOS/Something")
        ]
        XCTAssertNil(DiscordProcessFinder.findDiscordRoot(in: entries))
    }

    func testFinderChoosesRootWhenParentHappensToMatch() async throws {
        let entries = [
            ProcessEntry(pid: 30, ppid: 31, command: "/Applications/Discord PTB.app/Contents/MacOS/Discord PTB"),
            ProcessEntry(pid: 31, ppid: 1, command: "/Applications/Discord PTB.app/Contents/MacOS/Discord PTB"),
            ProcessEntry(pid: 32, ppid: 30, command: "/Applications/Discord PTB.app/Contents/Frameworks/Discord Helper.app/Contents/MacOS/Discord Helper")
        ]
        let result = DiscordProcessFinder.findDiscordRoot(in: entries)
        XCTAssertEqual(result?.rootPid, 31)
        XCTAssertEqual(result?.childCount, 2)
        XCTAssertEqual(result?.pids, [30, 31, 32])
    }
}

private final class FakeTapHandle: AudioTapHandle {
    var formatDescription: String = "48kHz 2ch Float32"
    var stopCount = 0
    func stop() { stopCount += 1 }
}

private final class FakeTapEngine: AudioTapEngine {
    var startedTarget: DiscordProcessInfo?
    var thrownError: Error?
    let handle = FakeTapHandle()

    func start(targetProcess: DiscordProcessInfo, onChunk: @escaping (AudioChunk) -> Void) throws -> AudioTapHandle {
        startedTarget = targetProcess
        if let thrownError = thrownError { throw thrownError }
        return handle
    }
}

final class AudioCaptureTests: XCTestCase {
    func testAudioChunkRMS() async throws {
        XCTAssertEqual(AudioChunk.computeRMS(Data()), 0, accuracy: 0.0001)
        XCTAssertEqual(AudioChunk.computeRMS(Data(repeating: 0, count: 3200)), 0, accuracy: 0.0001)
        var samples = Data()
        for _ in 0..<1600 {
            let raw = UInt16(bitPattern: Int16(16384))
            samples.append(UInt8(raw & 0xFF))
            samples.append(UInt8((raw >> 8) & 0xFF))
        }
        XCTAssertEqual(AudioChunk.computeRMS(samples), 0.5, accuracy: 0.0001)
        XCTAssertEqual(AudioChunk(pcm16kMono: samples).rmsLevel, 0.5, accuracy: 0.0001)
    }

    func testChunkAssemblerProducesFixed100msChunks() async throws {
        var assembler = ChunkAssembler()
        let first = assembler.append(Data(repeating: 1, count: 7000))
        XCTAssertEqual(first.count, 2)
        XCTAssertTrue(first.allSatisfy { $0.pcm16kMono.count == 3200 })
        let second = assembler.append(Data(repeating: 2, count: 2600))
        XCTAssertEqual(second.count, 1)
        XCTAssertEqual(second[0].pcm16kMono.count, 3200)
        let empty = assembler.append(Data(repeating: 3, count: 100))
        XCTAssertTrue(empty.isEmpty)
    }

    func testFloat32Stereo48kConversionTo16kMono() async throws {
        let sampleRate = 48000.0
        let frames = 4800
        var raw = Data()
        raw.reserveCapacity(frames * 2 * 4)
        for i in 0..<frames {
            let value = Float(sin(2.0 * Double.pi * 440.0 * Double(i) / sampleRate) * 0.5)
            var left = value
            var right = value
            withUnsafeBytes(of: &left) { raw.append(contentsOf: $0) }
            withUnsafeBytes(of: &right) { raw.append(contentsOf: $0) }
        }
        let converted = PCM16kConverter.convertTo16kMonoPCM16(
            raw: raw,
            encoding: .float32,
            channels: 2,
            sampleRate: sampleRate
        )
        XCTAssertEqual(converted.count, 3200)
        let rms = AudioChunk.computeRMS(converted)
        XCTAssertGreaterThan(rms, 0.25)
        XCTAssertLessThan(rms, 0.45)
    }

    func testInt16StereoConversionAndEmptyHandling() async throws {
        var raw = Data()
        for _ in 0..<16000 {
            for _ in 0..<2 {
                let sample = Int16(16384)
                let bits = UInt16(bitPattern: sample)
                raw.append(UInt8(bits & 0xFF))
                raw.append(UInt8((bits >> 8) & 0xFF))
            }
        }
        let converted = PCM16kConverter.convertTo16kMonoPCM16(raw: raw, encoding: .int16, channels: 2, sampleRate: 16000)
        XCTAssertEqual(converted.count, 32000)
        XCTAssertEqual(AudioChunk.computeRMS(converted), 0.5, accuracy: 0.001)
        XCTAssertTrue(PCM16kConverter.convertTo16kMonoPCM16(raw: Data(), encoding: .int16, channels: 2, sampleRate: 48000).isEmpty)
    }

    func testCoreAudioErrorMappingAndMessages() async throws {
        let permission = AudioCaptureError.mapped(status: OSStatus(kAudioHardwareIllegalOperationError), operation: "create process tap")
        guard case .permissionDenied = permission else {
            XCTFail("expected permissionDenied, got \(permission)")
            return
        }
        XCTAssertTrue(permission.localizedDescription.contains("Screen & System Audio Recording"))
        let other = AudioCaptureError.mapped(status: -12345, operation: "test operation")
        guard case .coreAudio(let operation, let status) = other else {
            XCTFail("expected coreAudio")
            return
        }
        XCTAssertEqual(operation, "test operation")
        XCTAssertEqual(status, -12345)
        XCTAssertTrue(AudioCaptureError.noProcessAudioObjects(pids: [1, 2]).localizedDescription.contains("1, 2"))
        XCTAssertTrue(AudioCaptureError.unsupportedFormat("non-PCM").localizedDescription.contains("non-PCM"))
    }

    func testCaptureTargetsOnlyDiscordTreeAndPropagatesPermissionDenial() async throws {
        let discord = DiscordProcessInfo(rootPid: 10, processName: "Discord", childCount: 2, pids: [10, 11, 12])
        let engine = FakeTapEngine()
        let capture = CoreAudioProcessTapCapture(engine: engine)
        var chunks: [AudioChunk] = []
        XCTAssertNoThrow(try capture.start(targetProcess: discord) { chunks.append($0) })
        XCTAssertEqual(engine.startedTarget?.pids, [10, 11, 12])
        XCTAssertEqual(capture.formatDescription, "48kHz 2ch Float32")
        capture.stop()
        XCTAssertEqual(engine.handle.stopCount, 1)

        let deniedEngine = FakeTapEngine()
        deniedEngine.thrownError = AudioCaptureError.permissionDenied(OSStatus(kAudioHardwareIllegalOperationError))
        let deniedCapture = CoreAudioProcessTapCapture(engine: deniedEngine)
        XCTAssertThrowsError(try deniedCapture.start(targetProcess: discord) { _ in }) { error in
            guard case AudioCaptureError.permissionDenied = error else {
                XCTFail("expected permissionDenied, got \(error)")
                return
            }
            XCTAssertTrue(error.localizedDescription.contains("System Settings"))
        }
        XCTAssertEqual(deniedEngine.startedTarget?.pids, [10, 11, 12])
        XCTAssertTrue(chunks.isEmpty)
    }
}
