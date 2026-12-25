import Foundation
import Testing
@testable import MurmurMac

struct MatrixWaveEngineTests {
    @Test func recordingAudioLevelDrivesWaveHeightWithoutClipping() {
        var quiet = MatrixWaveEngine(seed: 42)
        var loud = MatrixWaveEngine(seed: 42)
        let quietMeter = AudioMeter(averagePower: 0.02, peakPower: 0.03)
        let loudMeter = AudioMeter(averagePower: 0.92, peakPower: 1.0)

        for _ in 0..<45 {
            quiet.step(dt: 1.0 / 60.0, phase: .recording, audioMeter: quietMeter, reducedMotion: false, targetPoints: [], maxParticles: 0)
            loud.step(dt: 1.0 / 60.0, phase: .recording, audioMeter: loudMeter, reducedMotion: false, targetPoints: [], maxParticles: 0)
        }

        let quietPeak = quiet.waveH.max() ?? 0
        let loudPeak = loud.waveH.max() ?? 0
        #expect(loudPeak > quietPeak * 1.8)
        #expect(loud.energy > quiet.energy * 1.8)
        #expect(loud.waveH.allSatisfy { $0.isFinite && $0 >= 0 && $0 <= 1.02 })
    }

    @Test func processingTransitionSpawnsAndConvergesCondensationParticles() {
        var engine = MatrixWaveEngine(seed: 99)
        let speaking = AudioMeter(averagePower: 0.72, peakPower: 0.85)
        for _ in 0..<30 {
            engine.step(dt: 1.0 / 60.0, phase: .recording, audioMeter: speaking, reducedMotion: false, targetPoints: [], maxParticles: 120)
        }
        let recordingEnergy = engine.energy

        let targets = (0..<48).map { i in
            MatrixWavePoint(x: 0.25 + Float(i) / 47.0 * 0.5, y: 0.34, weight: 0.9)
        }
        engine.step(dt: 1.0 / 60.0, phase: .transcribing, audioMeter: AudioMeter(averagePower: 0, peakPower: 0), reducedMotion: false, targetPoints: targets, maxParticles: 120)

        #expect(!engine.particles.isEmpty)
        #expect(engine.particles.count <= 120)

        // Advance through flight and gather windows
        for _ in 0..<50 {
            engine.step(dt: 1.0 / 60.0, phase: .transcribing, audioMeter: AudioMeter(averagePower: 0, peakPower: 0), reducedMotion: false, targetPoints: targets, maxParticles: 120)
        }

        #expect(engine.condenseProgress >= 0.95)
        #expect(engine.energy < recordingEnergy)

        // Transition to enhancing should keep condensed visibility and drive polish sweep
        for _ in 0..<20 {
            engine.step(dt: 1.0 / 60.0, phase: .enhancing, audioMeter: AudioMeter(averagePower: 0, peakPower: 0), reducedMotion: false, targetPoints: targets, maxParticles: 120)
        }
        #expect(engine.condenseProgress >= 0.95)
        #expect(engine.polishSweep > 0)
    }

    @Test func reducedMotionSuppressesParticlesAndKeepsStateFinite() {
        var engine = MatrixWaveEngine(seed: 7)
        let targets = [MatrixWavePoint(x: 0.5, y: 0.35, weight: 1.0)]

        for _ in 0..<30 {
            engine.step(dt: 1.0 / 60.0, phase: .transcribing, audioMeter: AudioMeter(averagePower: 0, peakPower: 0), reducedMotion: true, targetPoints: targets, maxParticles: 120)
        }

        #expect(engine.particles.isEmpty)
        #expect(engine.sparks.isEmpty)
        #expect(engine.condenseProgress == 1)
        #expect(engine.waveH.allSatisfy { $0.isFinite && $0 >= 0 && $0 <= 1.02 })
    }

    @Test func recordingStateMapsToExpectedWavePhases() {
        #expect(MatrixWavePhase.from(.idle) == .idle)
        #expect(MatrixWavePhase.from(.starting) == .idle)
        #expect(MatrixWavePhase.from(.busy) == .idle)
        #expect(MatrixWavePhase.from(.recording) == .recording)
        #expect(MatrixWavePhase.from(.transcribing) == .transcribing)
        #expect(MatrixWavePhase.from(.enhancing) == .enhancing)
    }
}
