import XCTest
import CoreMedia
import CoreVideo
import Darwin
import Synchronization
@testable import Encode

/// Power-related encoder behaviour, plus an on-demand benchmark:
///   REPLAYMAC_POWER_BENCH=1 swift test --filter EncoderPowerTests/testPowerBenchmark
final class EncoderPowerTests: XCTestCase {
    func testHardwareEncoderIsUsedForBothCodecs() throws {
        for codec in [VideoCodec.hevc, .h264] {
            let encoder = VideoEncoder(idleRefreshEnabled: false)
            try encoder.start(width: 1920, height: 1080, fps: 60, codec: codec, bitrate: 20_000_000)
            defer { encoder.stop() }
            if let hardware = encoder.isHardwareAccelerated {
                XCTAssertTrue(hardware, "\(codec) should run on the media engine")
            }
        }
    }

    func testPowerEfficiencyIsRecordedInConfiguration() throws {
        let encoder = VideoEncoder(idleRefreshEnabled: false)
        try encoder.start(width: 1280, height: 720, fps: 60, codec: .hevc, bitrate: 20_000_000, prefersPowerEfficiency: true)
        defer { encoder.stop() }
        XCTAssertEqual(encoder.currentConfiguration?.prefersPowerEfficiency, true)
    }

    func testUpdateRateControlKeepsTheSession() throws {
        let encoder = VideoEncoder(idleRefreshEnabled: false)
        let outputs = Mutex(0)
        encoder.outputHandler = { _ in outputs.withLock { $0 += 1 } }
        try encoder.start(width: 640, height: 360, fps: 60, codec: .hevc, bitrate: 20_000_000)
        defer { encoder.stop() }

        let frames = try BenchmarkFrames(width: 640, height: 360, count: 4)
        for index in 0..<10 {
            encoder.encode(sampleBuffer: try frames.sample(index, fps: 60))
        }

        XCTAssertTrue(encoder.updateRateControl(bitrate: 10_000_000, fps: 24, prefersPowerEfficiency: true))
        let config = try XCTUnwrap(encoder.currentConfiguration)
        XCTAssertEqual(config.bitrate, 10_000_000)
        XCTAssertEqual(config.fps, 24)
        XCTAssertTrue(config.prefersPowerEfficiency)
        XCTAssertEqual(config.width, 640, "Same session, same size")

        for index in 10..<20 {
            encoder.encode(sampleBuffer: try frames.sample(index, fps: 60))
        }
        let deadline = Date().addingTimeInterval(3)
        while outputs.withLock({ $0 }) < 15, Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        XCTAssertGreaterThanOrEqual(outputs.withLock { $0 }, 15, "Frames keep flowing after the update")
    }

    func testUpdateRateControlWithoutSessionFails() {
        let encoder = VideoEncoder(idleRefreshEnabled: false)
        XCTAssertFalse(encoder.updateRateControl(bitrate: 1, fps: 1, prefersPowerEfficiency: false))
    }

    // MARK: - Benchmark

    struct BenchCase {
        let name: String
        let codec: VideoCodec
        let width: Int
        let height: Int
        let fps: Int
        let bitrate: Int
        let efficient: Bool
    }

    /// Encodes `seconds` of 2560x1664 content (MacBook Air M2 13" panel) for
    /// each mode and codec, and reports CPU time and CPU energy of this
    /// process plus VideoToolbox's encoder service, per second of recording.
    /// Media-engine power itself is not visible without `powermetrics` (root).
    func testPowerBenchmark() throws {
        guard ProcessInfo.processInfo.environment["REPLAYMAC_POWER_BENCH"] == "1" else {
            throw XCTSkip("Set REPLAYMAC_POWER_BENCH=1 to run the encoder power benchmark")
        }
        let seconds = 8
        var cases: [BenchCase] = []
        for codec in [VideoCodec.hevc, .h264] {
            let tag = codec == .hevc ? "HEVC" : "H.264"
            cases.append(BenchCase(name: "\(tag) normal 2560x1664@60 25Mbps (before)", codec: codec, width: 2560, height: 1664, fps: 60, bitrate: 25_000_000, efficient: false))
            cases.append(BenchCase(name: "\(tag) normal 2560x1664@60 25Mbps +efficiency", codec: codec, width: 2560, height: 1664, fps: 60, bitrate: 25_000_000, efficient: true))
            cases.append(BenchCase(name: "\(tag) saver 2214x1440@30 17.5Mbps", codec: codec, width: 2214, height: 1440, fps: 30, bitrate: 17_500_000, efficient: true))
            cases.append(BenchCase(name: "\(tag) ultra 1662x1080@24 12.5Mbps", codec: codec, width: 1662, height: 1080, fps: 24, bitrate: 12_500_000, efficient: true))
        }

        var lines = ["case | frames out/in | out Mbit/s | wall s | CPU ms/s | CPU mJ/s (mW)"]
        for bench in cases {
            let frames = try BenchmarkFrames(width: bench.width, height: bench.height, count: 30)
            let encoder = VideoEncoder(idleRefreshEnabled: false)
            let bytes = Mutex(0)
            let count = Mutex(0)
            encoder.outputHandler = { sample in
                let size = CMSampleBufferGetTotalSampleSize(sample)
                bytes.withLock { $0 += size }
                count.withLock { $0 += 1 }
            }
            try encoder.start(width: bench.width, height: bench.height, fps: bench.fps, codec: bench.codec,
                              bitrate: bench.bitrate, prefersPowerEfficiency: bench.efficient)
            let total = bench.fps * seconds
            // Warm up so session creation isn't measured.
            for index in 0..<bench.fps { encoder.encode(sampleBuffer: try frames.sample(index, fps: bench.fps)) }
            Thread.sleep(forTimeInterval: 1)
            bytes.withLock { $0 = 0 }
            count.withLock { $0 = 0 }

            let before = ProcessUsage.snapshot()
            let wallStart = Date()
            // Real-time pacing, as capture delivers frames.
            for index in 0..<total {
                let target = wallStart.addingTimeInterval(Double(index) / Double(bench.fps))
                let delay = target.timeIntervalSinceNow
                if delay > 0 { Thread.sleep(forTimeInterval: delay) }
                encoder.encode(sampleBuffer: try frames.sample(bench.fps + index, fps: bench.fps))
            }
            let deadline = Date().addingTimeInterval(1)
            while count.withLock({ $0 }) < total, Date() < deadline { Thread.sleep(forTimeInterval: 0.005) }
            let wall = Date().timeIntervalSince(wallStart)
            let after = ProcessUsage.snapshot()
            encoder.stop()

            let cpuMs = Double(after.cpuNs - before.cpuNs) / 1e6 / wall
            let mJ = Double(after.energyNj - before.energyNj) / 1e6 / wall
            let mbps = Double(bytes.withLock { $0 }) * 8 / 1e6 / Double(seconds)
            lines.append(String(format: "%@ | %d/%d | %.1f | %.2f | %.1f | %.1f", bench.name, count.withLock { $0 }, total, mbps, wall, cpuMs, mJ))
        }
        let report = lines.joined(separator: "\n")
        print("POWER_BENCH_BEGIN\n\(report)\nPOWER_BENCH_END")
        if let path = ProcessInfo.processInfo.environment["REPLAYMAC_POWER_BENCH_OUT"] {
            try report.write(toFile: path, atomically: true, encoding: .utf8)
        }
    }
}

/// A ring of distinct 4:2:0 full-range frames (the format ScreenCaptureKit
/// delivers), generated before measuring so pixel filling isn't counted.
final class BenchmarkFrames {
    private let buffers: [CVPixelBuffer]
    private let format: CMVideoFormatDescription

    init(width: Int, height: Int, count: Int) throws {
        var buffers: [CVPixelBuffer] = []
        for frame in 0..<count {
            var pixelBuffer: CVPixelBuffer?
            let attributes: [String: Any] = [kCVPixelBufferIOSurfacePropertiesKey as String: [:]]
            guard CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                                      attributes as CFDictionary, &pixelBuffer) == kCVReturnSuccess,
                  let buffer = pixelBuffer else { throw XCTSkip("Could not allocate pixel buffer") }
            CVPixelBufferLockBaseAddress(buffer, [])
            for plane in 0..<CVPixelBufferGetPlaneCount(buffer) {
                guard let base = CVPixelBufferGetBaseAddressOfPlane(buffer, plane)?.assumingMemoryBound(to: UInt8.self) else { continue }
                let rows = CVPixelBufferGetHeightOfPlane(buffer, plane)
                let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, plane)
                // Smooth scrolling gradients plus moving solid blocks and
                // fine stripes: compressible like game/desktop footage, but
                // every frame differs so the encoder does real work.
                let shift = frame * 6
                for row in 0..<rows {
                    let line = base + row * stride
                    let blockRow = ((row + shift) / 48) % 2 == 0
                    for column in 0..<stride {
                        let gradient = (column / 3 + row / 2 + shift) & 0xFF
                        let block = blockRow && ((column + shift * 2) / 64) % 3 == 0
                        let stripe = (column + row + shift) % 17 == 0
                        line[column] = UInt8(block ? (plane == 0 ? 235 : 90) : (stripe ? 16 : gradient))
                    }
                }
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            buffers.append(buffer)
        }
        self.buffers = buffers
        var description: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: buffers[0], formatDescriptionOut: &description)
        guard let description else { throw XCTSkip("No format description") }
        self.format = description
    }

    func sample(_ index: Int, fps: Int) throws -> CMSampleBuffer {
        let buffer = buffers[index % buffers.count]
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: CMTimeScale(fps)),
            presentationTimeStamp: CMTime(value: CMTimeValue(1_000 + index), timescale: CMTimeScale(fps)),
            decodeTimeStamp: .invalid
        )
        var sample: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: buffer,
                                                 formatDescription: format, sampleTiming: &timing, sampleBufferOut: &sample)
        return try XCTUnwrap(sample)
    }
}

/// CPU time and CPU energy of this process plus VideoToolbox's encoder
/// service (where hardware encode requests are serviced).
enum ProcessUsage {
    struct Totals { var cpuNs: UInt64 = 0; var energyNj: UInt64 = 0 }

    static func snapshot() -> Totals {
        var totals = Totals()
        for pid in [getpid()] + encoderServicePIDs() {
            var info = rusage_info_v6()
            let status = withUnsafeMutablePointer(to: &info) { pointer in
                pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                    proc_pid_rusage(pid, RUSAGE_INFO_V6, $0)
                }
            }
            guard status == 0 else { continue }
            var timebase = mach_timebase_info_data_t()
            mach_timebase_info(&timebase)
            let ticks = info.ri_user_time + info.ri_system_time
            totals.cpuNs += ticks * UInt64(timebase.numer) / UInt64(timebase.denom)
            totals.energyNj += info.ri_energy_nj
        }
        return totals
    }

    private static func encoderServicePIDs() -> [pid_t] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        process.arguments = ["-u", String(getuid()), "VTEncoderXPCService"]
        let pipe = Pipe()
        process.standardOutput = pipe
        do { try process.run() } catch { return [] }
        process.waitUntilExit()
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        return output.split(whereSeparator: \.isNewline).compactMap { pid_t($0) }
    }
}
