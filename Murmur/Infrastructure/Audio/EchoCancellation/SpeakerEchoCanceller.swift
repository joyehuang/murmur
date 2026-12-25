import CoreAudio
import Darwin
import Foundation
import os

/// Removes speaker playback from the microphone signal, using the process-tap reference.
///
/// Runs on the recorder's processing queue only. Input: microphone buffers at the device rate with
/// their capture host times. Output: 16 kHz mono, sample-aligned with the microphone (the internal
/// latency is trimmed at the start and flushed out at the end), so file length and timing match the
/// plain path. While nothing is playing the output is the untouched (resampled) microphone signal.
final class SpeakerEchoCanceller {
    static let outputSampleRate = 16000
    private static let frameSize = 256  // 16 ms
    private static let filterLength = 4096  // 256 ms of echo path
    /// The reference is fed this many samples early so a few ms of timestamp error stay causal.
    private static let referenceLead: Int64 = 256
    /// Wait at most this long for the reference before processing the microphone without it.
    private static let maxMicBacklog = 4000  // 250 ms
    private static let erlDefaultsPrefix = "speakerEchoReturnLoss."
    static let debugDumpDefaultsKey = "echoCancellationDebugDumpDirectory"

    private let logger = Logger(subsystem: "app.murmur", category: "SpeakerEchoCanceller")
    private let tap: SystemAudioReferenceTap
    private let hostTicksPerSecond: Double

    private var aec: OpaquePointer?
    private var aecRouteUID: String?

    // Microphone timeline (16 kHz output indices).
    private var micResampler: OpaquePointer?
    private var micResamplerRate: Double = 0
    private var micSegmentStart: Int64 = 0
    private var micSegmentInput: Int64 = 0
    private var micAnchorInput: Int64 = 0
    private var micAnchorHost: UInt64 = 0
    private var micLatency: Int64 = 0
    private var micInputTotal: Double = 0  // in seconds of input fed, for the expected output length
    private var micPending: [Float] = []
    private var micPendingHead = 0
    private var micProcessed: Int64 = 0  // 16 kHz index of micPending[micPendingHead]

    // Reference timeline.
    private var refResampler: OpaquePointer?
    private var refResamplerRate: Double = 0
    private var refSegmentStart: Int64 = 0
    private var refSegmentInput: Int64 = 0
    private var refAnchorInput: Int64 = 0
    private var refAnchorHost: UInt64 = 0
    private var refLatency: Int64 = 0
    private var refBuffer: [Float] = []
    private var refBufferStart: Int64 = 0  // 16 kHz index of refBuffer[0]
    private var refProduced: Int64 = 0
    private var hasReference = false
    private var playbackGain: Float = -1
    private var offset: Int64?  // reference index minus microphone index

    // Output.
    private var outputToDiscard = 0
    private var outputEmitted: Int64 = 0

    // Scratch.
    private var scratchIn: [Float] = []
    private var scratchOut: [Float] = []
    private var frameMic = [Float](repeating: 0, count: frameSize)
    private var frameRef = [Float](repeating: 0, count: frameSize)
    private var frameOut = [Float](repeating: 0, count: frameSize)

    // Diagnostics.
    private var sessionStartHost: UInt64 = 0
    private var framesProcessed = 0
    private var framesWithReference = 0
    private var framesMissingReference = 0
    private var activeMicEnergy: Double = 0
    private var activeOutEnergy: Double = 0
    private var dump: (mic: FileHandle, ref: FileHandle, out: FileHandle)?

    private(set) var isActive = false

    init(tap: SystemAudioReferenceTap) {
        self.tap = tap
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        hostTicksPerSecond = 1e9 * Double(timebase.denom) / Double(timebase.numer)
    }

    deinit {
        destroyResamplers()
        if let aec { vi_aec_destroy(aec) }
    }

    // MARK: - Session

    func begin(route: SystemAudioReferenceTap.Route) {
        if aec == nil || aecRouteUID != route.uid {
            saveEchoReturnLoss()
            if let aec { vi_aec_destroy(aec) }
            aec = vi_aec_create(Int32(Self.frameSize), Int32(Self.filterLength), Int32(Self.outputSampleRate))
            aecRouteUID = route.uid
            loadEchoReturnLoss()
        }
        guard let aec else { return }
        vi_aec_begin(aec)

        destroyResamplers()
        micResamplerRate = 0
        refResamplerRate = 0
        micSegmentStart = 0
        micInputTotal = 0
        micPending.removeAll(keepingCapacity: true)
        micPendingHead = 0
        micProcessed = 0
        refBuffer.removeAll(keepingCapacity: true)
        refBufferStart = 0
        refProduced = 0
        refSegmentStart = 0
        hasReference = false
        playbackGain = -1
        offset = nil
        outputToDiscard = Int(vi_aec_latency(aec))
        outputEmitted = 0
        framesProcessed = 0
        framesWithReference = 0
        framesMissingReference = 0
        activeMicEnergy = 0
        activeOutEnergy = 0
        sessionStartHost = mach_absolute_time()
        tap.discardQueuedChunks()
        openDebugDump()
        isActive = true
    }

    /// Feeds one microphone buffer (interleaved Float32) and emits whatever output is ready.
    func appendMicrophone(
        _ samples: UnsafePointer<Float32>, frames: Int, channels: Int, sampleRate: Double, hostTime: UInt64,
        emit: (UnsafeBufferPointer<Float>) -> Void
    ) {
        guard isActive, frames > 0, sampleRate > 0 else { return }
        if micResampler == nil || micResamplerRate != sampleRate {
            if let micResampler { vi_resampler_destroy(micResampler) }
            micResampler = vi_resampler_create(Int32(sampleRate.rounded()), Int32(Self.outputSampleRate))
            micResamplerRate = sampleRate
            micSegmentStart = micProcessed + Int64(micPending.count - micPendingHead)
            micSegmentInput = 0
            micLatency = Int64(micResampler.map { vi_resampler_input_latency($0) } ?? 0)
        }
        guard let micResampler else { return }

        if hostTime != 0 {
            micAnchorInput = micSegmentInput
            micAnchorHost = hostTime
        }
        ensureScratch(frames)
        let channelCount = max(1, channels)
        let scale = 1 / Float(channelCount)
        for i in 0..<frames {
            var sum: Float = 0
            for c in 0..<channelCount { sum += samples[i * channelCount + c] }
            scratchIn[i] = sum * scale
        }
        let produced = resample(micResampler, count: frames)
        micPending.append(contentsOf: scratchOut[0..<produced])
        micSegmentInput += Int64(frames)
        micInputTotal += Double(frames) / sampleRate

        drainReference()
        processReadyFrames(flushing: false, emit: emit)
    }

    /// Processes everything left (waiting briefly for the reference to catch up) and ends the session.
    func finish(emit: (UnsafeBufferPointer<Float>) -> Void) {
        guard isActive, let aec else { return }

        // Flush the microphone resampler's tail.
        if let micResampler, micLatency > 0 {
            let flushCount = Int(micLatency) * 2
            ensureScratch(flushCount)
            for i in 0..<flushCount { scratchIn[i] = 0 }
            let produced = resample(micResampler, count: flushCount)
            micPending.append(contentsOf: scratchOut[0..<produced])
        }
        let expectedTotal = Int64((micInputTotal * Double(Self.outputSampleRate)).rounded())
        let available = micProcessed + Int64(micPending.count - micPendingHead)
        if available > expectedTotal {
            micPending.removeLast(Int(min(available - expectedTotal, Int64(micPending.count - micPendingHead))))
        }

        // Give the tap up to 40 ms to deliver the reference for the last frames.
        let deadline = DispatchTime.now() + .milliseconds(40)
        while hasReference, DispatchTime.now() < deadline, referenceShortfall(forMicEnd: expectedTotal) > 0 {
            usleep(2000)
            drainReference()
        }
        drainReference()
        processReadyFrames(flushing: true, emit: emit)

        // Pad the last partial frame, then push the canceller's latency out.
        let remaining = micPending.count - micPendingHead
        if remaining > 0 {
            micPending.append(contentsOf: repeatElement(0, count: Self.frameSize - remaining))
            processReadyFrames(flushing: true, emit: emit, outputLimit: expectedTotal)
        }
        let latencyFrames = Int(vi_aec_latency(aec)) / Self.frameSize
        for _ in 0..<latencyFrames {
            micPending.append(contentsOf: repeatElement(0, count: Self.frameSize))
            processReadyFrames(flushing: true, emit: emit, outputLimit: expectedTotal)
        }

        logSummary(expectedTotal: expectedTotal)
        saveEchoReturnLoss()
        closeDebugDump()
        destroyResamplers()
        micPending.removeAll(keepingCapacity: false)
        refBuffer.removeAll(keepingCapacity: false)
        isActive = false
    }

    // MARK: - Reference

    private func drainReference() {
        tap.drain { chunk in
            guard chunk.frameCount > 0, chunk.sampleRate > 0 else { return }
            if chunk.hostTime != 0, chunk.hostTime + UInt64(0.5 * hostTicksPerSecond) < sessionStartHost {
                return  // left over from before this recording
            }
            if refResampler == nil || refResamplerRate != chunk.sampleRate {
                if let refResampler { vi_resampler_destroy(refResampler) }
                refResampler = vi_resampler_create(Int32(chunk.sampleRate.rounded()), Int32(Self.outputSampleRate))
                refResamplerRate = chunk.sampleRate
                refSegmentStart = refProduced
                refSegmentInput = 0
                refLatency = Int64(refResampler.map { vi_resampler_input_latency($0) } ?? 0)
            }
            guard let refResampler else { return }
            if chunk.hostTime != 0 {
                refAnchorInput = refSegmentInput
                refAnchorHost = chunk.hostTime
            }
            // The reference stays at the tap's full (pre-volume) level, which the canceller needs;
            // the volume is applied to its learned echo path instead.
            if chunk.gain != playbackGain, let aec {
                playbackGain = chunk.gain
                vi_aec_set_reference_gain(aec, chunk.gain)
            }
            ensureScratch(chunk.frameCount)
            for i in 0..<chunk.frameCount { scratchIn[i] = chunk.samples[i] }
            let produced = resample(refResampler, count: chunk.frameCount)
            refBuffer.append(contentsOf: scratchOut[0..<produced])
            refProduced += Int64(produced)
            refSegmentInput += Int64(chunk.frameCount)
            if refAnchorHost != 0 { hasReference = true }
        }
    }

    /// Host time of 16 kHz microphone sample `index`.
    private func micHostTime(_ index: Int64) -> Double {
        let inputPosition = Double(index - micSegmentStart) * micResamplerRate / Double(Self.outputSampleRate)
            - Double(micLatency)
        return Double(micAnchorHost) + (inputPosition - Double(micAnchorInput)) / micResamplerRate * hostTicksPerSecond
    }

    /// 16 kHz reference index at host time `host`.
    private func referenceIndex(atHost host: Double) -> Int64 {
        let inputPosition = Double(refAnchorInput) + (host - Double(refAnchorHost)) / hostTicksPerSecond * refResamplerRate
        return refSegmentStart
            + Int64(((inputPosition + Double(refLatency)) * Double(Self.outputSampleRate) / refResamplerRate).rounded())
    }

    private func updateOffset() {
        guard hasReference, micAnchorHost != 0, micResamplerRate > 0, refResamplerRate > 0 else { return }
        let desired = referenceIndex(atHost: micHostTime(micProcessed)) - micProcessed - Self.referenceLead
        // Hysteresis: timestamp jitter must not make the reference skip or repeat samples.
        if offset == nil || abs(desired - offset!) > 32 {
            if offset != nil {
                logger.notice("🔊 Echo reference re-aligned by \(desired - self.offset!, privacy: .public) samples")
            }
            offset = desired
        }
    }

    private func referenceShortfall(forMicEnd micEnd: Int64) -> Int64 {
        guard let offset else { return hasReference ? 1 : 0 }
        return max(0, micEnd + offset - (refBufferStart + Int64(refBuffer.count)))
    }

    // MARK: - Processing

    private func processReadyFrames(
        flushing: Bool, emit: (UnsafeBufferPointer<Float>) -> Void, outputLimit: Int64? = nil
    ) {
        guard let aec else { return }
        let N = Self.frameSize
        while micPending.count - micPendingHead >= N {
            updateOffset()
            let backlog = micPending.count - micPendingHead
            let micEnd = micProcessed + Int64(N)
            if hasReference, !flushing, backlog < Self.maxMicBacklog, referenceShortfall(forMicEnd: micEnd) > 0 {
                break  // wait for the tap to catch up
            }
            if !hasReference, !flushing, backlog < Self.maxMicBacklog,
                Double(mach_absolute_time() - sessionStartHost) / hostTicksPerSecond < 0.3
            {
                break  // the tap usually starts delivering within a few ms
            }

            for i in 0..<N { frameMic[i] = micPending[micPendingHead + i] }
            var missing = false
            if let offset {
                let start = micProcessed + offset - refBufferStart
                for i in 0..<N {
                    let j = start + Int64(i)
                    if j >= 0, j < Int64(refBuffer.count) {
                        frameRef[i] = refBuffer[Int(j)]
                    } else {
                        frameRef[i] = 0
                        if j >= Int64(refBuffer.count) { missing = true }
                    }
                }
            } else {
                for i in 0..<N { frameRef[i] = 0 }
            }

            let weight = frameMic.withUnsafeBufferPointer { mic in
                frameRef.withUnsafeBufferPointer { ref in
                    frameOut.withUnsafeMutableBufferPointer { out in
                        vi_aec_process(aec, mic.baseAddress, ref.baseAddress, out.baseAddress)
                    }
                }
            }
            framesProcessed += 1
            if offset != nil { framesWithReference += 1 }
            if missing { framesMissingReference += 1 }
            writeDebugDump()

            micPendingHead += N
            micProcessed += Int64(N)
            trimBuffers()

            // Drop the leading latency, stop at the microphone's real length.
            var start = 0
            if outputToDiscard > 0 {
                start = min(outputToDiscard, N)
                outputToDiscard -= start
            }
            var end = N
            if let outputLimit { end = max(start, min(N, Int(outputLimit - outputEmitted) + start)) }
            if end > start {
                if weight > 0.5 { accumulateReduction(start: start, end: end) }
                frameOut.withUnsafeBufferPointer { out in
                    emit(UnsafeBufferPointer(rebasing: out[start..<end]))
                }
                outputEmitted += Int64(end - start)
            }
        }
    }

    private func accumulateReduction(start: Int, end: Int) {
        // Output lags the input by the canceller latency, so compare against the delayed microphone.
        guard let aec else { return }
        let lag = Int(vi_aec_latency(aec))
        let base = micPendingHead - Self.frameSize - lag
        for i in start..<end {
            let k = base + i
            guard k >= 0, k < micPending.count else { continue }
            activeMicEnergy += Double(micPending[k] * micPending[k])
            activeOutEnergy += Double(frameOut[i] * frameOut[i])
        }
    }

    private func trimBuffers() {
        // Keep one second of history for diagnostics alignment; compact occasionally.
        let keep = Self.outputSampleRate
        if micPendingHead > keep * 2 {
            let drop = micPendingHead - keep
            micPending.removeFirst(drop)
            micPendingHead -= drop
        }
        if let offset {
            let needed = micProcessed + offset - Int64(keep)
            let drop = Int(needed - refBufferStart)
            if drop > keep, drop <= refBuffer.count {
                refBuffer.removeFirst(drop)
                refBufferStart += Int64(drop)
            }
        } else if refBuffer.count > keep * 4 {
            let drop = refBuffer.count - keep * 2
            refBuffer.removeFirst(drop)
            refBufferStart += Int64(drop)
        }
    }

    private func resample(_ resampler: OpaquePointer, count: Int) -> Int {
        let capacity = scratchOut.count
        return Int(scratchIn.withUnsafeBufferPointer { input in
            scratchOut.withUnsafeMutableBufferPointer { output in
                vi_resampler_process(resampler, input.baseAddress, Int32(count), output.baseAddress, Int32(capacity))
            }
        })
    }

    private func ensureScratch(_ frames: Int) {
        if scratchIn.count < frames { scratchIn = [Float](repeating: 0, count: frames) }
        let outCapacity = frames * 2 + 64  // covers inputs down to 8 kHz
        if scratchOut.count < outCapacity { scratchOut = [Float](repeating: 0, count: outCapacity) }
    }

    private func destroyResamplers() {
        if let micResampler { vi_resampler_destroy(micResampler) }
        if let refResampler { vi_resampler_destroy(refResampler) }
        micResampler = nil
        refResampler = nil
    }

    // MARK: - Persistence of the learned echo return per output device

    private func erlKey(_ uid: String) -> String { Self.erlDefaultsPrefix + uid }

    private func loadEchoReturnLoss() {
        guard let aec, let uid = aecRouteUID,
            let data = UserDefaults.standard.data(forKey: erlKey(uid)),
            data.count == Int(vi_aec_bins(aec)) * MemoryLayout<Float>.size
        else { return }
        data.withUnsafeBytes { raw in
            vi_aec_set_erl(aec, raw.bindMemory(to: Float.self).baseAddress)
        }
    }

    private func saveEchoReturnLoss() {
        guard let aec, let uid = aecRouteUID, framesWithReference > 0 else { return }
        var erl = [Float](repeating: 0, count: Int(vi_aec_bins(aec)))
        erl.withUnsafeMutableBufferPointer { vi_aec_get_erl(aec, $0.baseAddress) }
        UserDefaults.standard.set(erl.withUnsafeBufferPointer { Data(buffer: $0) }, forKey: erlKey(uid))
    }

    // MARK: - Diagnostics

    private func logSummary(expectedTotal: Int64) {
        let seconds = Double(expectedTotal) / Double(Self.outputSampleRate)
        let reduction = activeMicEnergy > 0 && activeOutEnergy > 0
            ? 10 * log10(activeMicEnergy / activeOutEnergy) : 0
        let offsetMs = offset.map { Double($0 + Self.referenceLead) / 16 } ?? .nan
        logger.notice(
            "🔊 Echo cancellation summary seconds=\(seconds, format: .fixed(precision: 2), privacy: .public) frames=\(self.framesProcessed, privacy: .public) withReference=\(self.framesWithReference, privacy: .public) missingReference=\(self.framesMissingReference, privacy: .public) referenceHeard=\(self.tap.hasDeliveredSignal, privacy: .public) playbackGain=\(self.tap.outputGain, format: .fixed(precision: 3), privacy: .public) alignMs=\(offsetMs, format: .fixed(precision: 1), privacy: .public) echoReductionDb=\(reduction, format: .fixed(precision: 1), privacy: .public)"
        )
    }

    private func openDebugDump() {
        closeDebugDump()
        guard let directory = UserDefaults.standard.string(forKey: Self.debugDumpDefaultsKey), !directory.isEmpty
        else { return }
        let base = URL(fileURLWithPath: directory, isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let stamp = Int(Date().timeIntervalSince1970)
        func handle(_ name: String) -> FileHandle? {
            let url = base.appendingPathComponent("aec-\(stamp)-\(name).f32")
            FileManager.default.createFile(atPath: url.path, contents: nil)
            return try? FileHandle(forWritingTo: url)
        }
        if let mic = handle("mic"), let ref = handle("ref"), let out = handle("out") {
            dump = (mic, ref, out)
        }
    }

    private func writeDebugDump() {
        guard let dump else { return }
        frameMic.withUnsafeBufferPointer { dump.mic.write(Data(buffer: $0)) }
        frameRef.withUnsafeBufferPointer { dump.ref.write(Data(buffer: $0)) }
        frameOut.withUnsafeBufferPointer { dump.out.write(Data(buffer: $0)) }
    }

    private func closeDebugDump() {
        guard let dump else { return }
        try? dump.mic.close()
        try? dump.ref.close()
        try? dump.out.close()
        self.dump = nil
    }
}
