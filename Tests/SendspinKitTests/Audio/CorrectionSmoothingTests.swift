import Foundation
@testable import SendspinKit
import Testing

struct CorrectionSmoothingTests {
    private let sampleRate = 48_000
    private let step = 100
    private let cadence: UInt32 = 200

    @Test func smoothedDropSpreadsOneFrameAcrossTheWindow() {
        var state = state(ramp: 320, of: Int16.self, channels: 1)
        defer { state.deallocateResources() }
        state.correctionSchedule = CorrectionSchedule(dropEveryNFrames: cadence)
        state.dropCounter = 1

        let output = render(&state, frames: 300, of: Int16.self, channels: 1)
        #expect(output.first == 0)
        #expect(output[correctionSmoothingFrames - 1] == Int16(correctionSmoothingFrames * step))
        #expect(steps(output, channels: 1, channel: 0).allSatisfy { (step ... step + 1).contains($0) })
        #expect(state.framesConsumed == 301)
        #expect(state.flowDiagnostics.correctionDrops == 1)
    }

    @Test func smoothedInsertSpreadsOneFrameAcrossTheWindow() {
        var state = state(ramp: 320, of: Int16.self, channels: 1)
        defer { state.deallocateResources() }
        state.correctionSchedule = CorrectionSchedule(insertEveryNFrames: cadence)
        state.insertCounter = 1

        let output = render(&state, frames: 300, of: Int16.self, channels: 1)
        #expect(output.first == 0)
        #expect(output[correctionSmoothingFrames] == Int16((correctionSmoothingFrames - 1) * step))
        #expect(steps(output, channels: 1, channel: 0).allSatisfy { (step - 1 ... step).contains($0) })
        #expect(state.framesConsumed == 299)
        #expect(state.flowDiagnostics.correctionInserts == 1)
    }

    @Test func smoothingKeepsInterleavedChannelsApart() {
        var state = state(ramp: 400, of: Int32.self, channels: 2)
        defer { state.deallocateResources() }
        state.correctionSchedule = CorrectionSchedule(dropEveryNFrames: cadence)
        state.dropCounter = 1

        let output = render(&state, frames: 300, of: Int32.self, channels: 2)
        #expect(steps(output, channels: 2, channel: 0).allSatisfy { (step ... step + 1).contains($0) })
        #expect(steps(output, channels: 2, channel: 1).allSatisfy { (-step - 1 ... -step).contains($0) })
        #expect(state.framesConsumed == 301)
    }

    @Test func dropTooCloseToTheBufferEndFallsBackToOneFrame() {
        var state = state(ramp: 320, of: Int16.self, channels: 1)
        defer { state.deallocateResources() }
        state.correctionSchedule = CorrectionSchedule(dropEveryNFrames: cadence)
        state.dropCounter = 2

        // The drop falls on the buffer's last frame, leaving no room for a window.
        #expect(render(&state, frames: 2, of: Int16.self, channels: 1) == [0, Int16(2 * step)])
        #expect(state.framesConsumed == 3)
    }

    // MARK: Waits on a playing span

    private func timedState() -> AudioRenderState {
        var state = AudioRenderState(pcmRingBuffer: PCMRingBuffer(capacity: 32_768))
        state.sampleRate = 1_000
        state.frameSize = MemoryLayout<Int16>.size
        state.prewarming = false
        state.timeSnapshot = TimeFilterSnapshot(
            offset: 0, drift: 0, lastUpdate: 0, useDrift: false, clientProcessStartAbsolute: 0
        )
        return state
    }

    private func enqueue(_ ids: [Int16], at timestamp: Int64, into state: inout AudioRenderState) {
        ids.withUnsafeBytes { _ = state.enqueuePCM(Data($0), serverTimestamp: timestamp) }
    }

    private func render(_ state: inout AudioRenderState, now: Int64, frames: Int) -> [Int16] {
        state.updateCorrectionSchedule(
            localNow: now, capacity: frames * state.frameSize, frameSize: state.frameSize,
            sampleRate: state.sampleRate, inFlightAtCallback: 0
        )
        var output = [Int16](repeating: -1, count: frames)
        output.withUnsafeMutableBytes {
            _ = state.fillFrames(into: $0.baseAddress!.assumingMemoryBound(to: UInt8.self), capacity: $0.count)
        }
        return output
    }

    @Test func playingSpanRunningSlightlyEarlyIsNotPadded() {
        var state = timedState()
        defer { state.deallocateResources() }
        enqueue(Array(1 ... 40), at: 1_000_000, into: &state)
        #expect(render(&state, now: 1_000_000, frames: 10) == Array(1 ... 10))

        let earlyFrames = playingSpanWaitToleranceUs / 1_000 - 2
        #expect(render(&state, now: 1_010_000 - earlyFrames * 1_000, frames: 10) == Array(11 ... 20))
        #expect(state.flowDiagnostics.toleratedWaitFrames == earlyFrames)
    }

    @Test func playingSpanFarEarlyIsStillPadded() {
        var state = timedState()
        defer { state.deallocateResources() }
        enqueue(Array(1 ... 40), at: 1_000_000, into: &state)
        #expect(render(&state, now: 1_000_000, frames: 10) == Array(1 ... 10))

        let earlyFrames = Int(playingSpanWaitToleranceUs / 1_000) + 3
        let output = render(&state, now: 1_010_000 - Int64(earlyFrames) * 1_000, frames: 15)
        #expect(output == Array(repeating: 0, count: earlyFrames) + Array(11 ... Int16(15 - earlyFrames + 10)))
    }

    @Test func spanAfterADiscontinuityIsPlacedExactly() {
        var state = timedState()
        defer { state.deallocateResources() }
        enqueue(Array(1 ... 10), at: 1_000_000, into: &state)
        enqueue([50, 51], at: 1_013_000, into: &state)

        #expect(render(&state, now: 1_000_000, frames: 15) == Array(1 ... 10) + [0, 0, 0, 50, 51])
    }

    // MARK: Helpers

    private func state<Sample: FixedWidthInteger>(ramp frames: Int, of _: Sample.Type, channels: Int) -> AudioRenderState {
        var state = AudioRenderState(pcmRingBuffer: PCMRingBuffer(capacity: 32_768))
        state.bytesPerSample = MemoryLayout<Sample>.size
        state.frameSize = channels * MemoryLayout<Sample>.size
        state.sampleRate = sampleRate
        state.cursorMicroseconds = 1_000_000
        state.prewarming = false
        var samples: [Sample] = []
        for frame in 0 ..< frames {
            samples.append(Sample(frame * step))
            if channels == 2 { samples.append(Sample(-frame * step)) }
        }
        samples.withUnsafeBytes { bytes in
            #expect(state.pcmRingBuffer.write(from: bytes.baseAddress!, count: bytes.count) == bytes.count)
        }
        return state
    }

    private func render<Sample: FixedWidthInteger>(
        _ state: inout AudioRenderState, frames: Int, of _: Sample.Type, channels: Int
    ) -> [Sample] {
        var output = [Sample](repeating: 0, count: frames * channels)
        let written = output.withUnsafeMutableBytes { bytes in
            state.fillFrames(into: bytes.baseAddress!.assumingMemoryBound(to: UInt8.self), capacity: bytes.count)
        }
        #expect(written == output.count * MemoryLayout<Sample>.size)
        return output
    }

    private func steps<Sample: FixedWidthInteger>(_ output: [Sample], channels: Int, channel: Int) -> [Int] {
        let values = stride(from: channel, to: output.count, by: channels).map { Int(output[$0]) }
        return zip(values.dropFirst(), values).map { $0 - $1 }
    }
}
