import Foundation

/// Visual lifecycle phase for the dot-matrix / ASCII soundwave and particle condensation canvas.
enum MatrixWavePhase: Equatable, Sendable {
    case idle
    case recording
    case transcribing
    case enhancing
    case settled

    var isProcessing: Bool {
        self == .transcribing || self == .enhancing
    }

    static func from(_ state: RecordingState) -> MatrixWavePhase {
        switch state {
        case .recording:
            return .recording
        case .transcribing:
            return .transcribing
        case .enhancing:
            return .enhancing
        case .idle, .starting, .busy:
            return .idle
        }
    }
}

/// Wave rendering texture: signature hybrid (dots + ASCII core), pure ASCII, or pure dot-matrix.
enum MatrixWaveTexture: String, CaseIterable, Identifiable, Sendable {
    case hybrid
    case ascii
    case dotMatrix

    var id: String { rawValue }
}

/// Normalized target ink coordinate for particle-to-text condensation (x: 0...1 left->right, y: 0...1 top->bottom).
struct MatrixWavePoint: Equatable, Sendable {
    let x: Float
    let y: Float
    let weight: Float
}

/// Luminous particle arcing from the wave crest to a glyph stroke during condensation.
struct MatrixWaveParticle: Sendable {
    var sx: Float
    var sy: Float
    var c1x: Float
    var c1y: Float
    var c2x: Float
    var c2y: Float
    var tx: Float
    var ty: Float
    var jx: Float
    var jy: Float
    var x: Float
    var y: Float
    var px: Float
    var py: Float
    var radiusScale: Float
    var baseAlpha: Float
    var twinkle: Float
    var age: Float
    var delay: Float
    var looseDur: Float
    var flyDur: Float
    var gatherDur: Float
    var settleDur: Float
    var liveAlpha: Float
    var liveRadiusScale: Float
    var isInFlight: Bool
}

/// Short-lived micro-spark lifting off the wave crest during active speech.
struct MatrixWaveSpark: Sendable {
    var x: Float
    var y: Float
    var vx: Float
    var vy: Float
    var age: Float
    var life: Float
    var radiusScale: Float
}

/// Pure-Swift soundwave spring physics and luminous particle condensation simulator.
/// Operates entirely in normalized coordinates (x: 0...1, y: 0...1 top-down) with zero AppKit dependencies.
struct MatrixWaveEngine: Sendable {
    static let columnCount = 64
    static let asciiRamp: [Character] = Array(".:-+*!/|iltfrjcvxz0okpbqUYXZ69S5G#%&@$8BMW")

    private(set) var phase: MatrixWavePhase = .idle
    private(set) var time: Double = 0
    private(set) var phaseElapsed: Double = 0
    private(set) var shimmerPhase: Float = 0

    private(set) var waveH: [Float]
    private(set) var waveV: [Float]
    private(set) var waveTarget: [Float]

    private(set) var peakX: Float = 0.50
    private(set) var peakTarget: Float = 0.50
    private(set) var peakVel: Float = 0

    private(set) var energy: Float = 0.14
    private(set) var energyTarget: Float = 0.14
    private(set) var energyVel: Float = 0
    private(set) var burstPulse: Float = 0

    /// 0...1 ramp indicating how strongly the condensed status glyph should materialize.
    private(set) var condenseProgress: Float = 0
    /// 0...1 repeating luminous polish sweep across condensed glyphs while enhancing.
    private(set) var polishSweep: Float = 0

    private(set) var particles: [MatrixWaveParticle] = []
    private(set) var sparks: [MatrixWaveSpark] = []

    private var previousPeakPower: Float = 0
    private var nextBurstAt: Double = 0
    private var rngState: UInt64

    /// Base vertical anchor of the wave baseline in normalized top-down coordinates (1.0 = bottom).
    var waveBottomY: Float = 0.96
    /// Maximum height of the wave mountain as a fraction of the canvas height.
    var waveMaxHeightRatio: Float = 0.84
    var idleBaseEnergy: Float = 0.14

    init(seed: UInt64 = 0x5EED_4D75_726D_7572) {
        self.waveH = Array(repeating: 0, count: Self.columnCount)
        self.waveV = Array(repeating: 0, count: Self.columnCount)
        self.waveTarget = Array(repeating: 0, count: Self.columnCount)
        self.rngState = seed == 0 ? 0x9E37_79B9_7F4A_7C15 : seed
    }

    /// Pre-warms the spring field so the first rendered frame already shows a calm breathing contour.
    mutating func prewarm(phase: MatrixWavePhase = .idle, steps: Int = 14) {
        let meter = AudioMeter(averagePower: 0, peakPower: 0)
        for _ in 0..<steps {
            step(dt: 1.0 / 60.0, phase: phase, audioMeter: meter, reducedMotion: false, targetPoints: [], maxParticles: 0)
        }
    }

    /// Advances wave springs, vocal crest sparks, and condensation particles by `dt` seconds.
    mutating func step(
        dt rawDt: Double,
        phase nextPhase: MatrixWavePhase,
        audioMeter: AudioMeter,
        reducedMotion: Bool,
        targetPoints: [MatrixWavePoint],
        maxParticles: Int
    ) {
        let dt = Float(Self.clamp(rawDt, 0.001, 0.05))
        let didChangePhase = nextPhase != phase
        if didChangePhase {
            let previousPhase = phase
            phase = nextPhase
            phaseElapsed = 0
            nextBurstAt = 0

            switch nextPhase {
            case .transcribing:
                condenseProgress = 0
                polishSweep = 0
                if !reducedMotion && !targetPoints.isEmpty {
                    spawnCondensationWave(
                        toward: targetPoints,
                        count: min(maxParticles, max(36, targetPoints.count)),
                        stagger: 0.24,
                        flyDuration: 0.38,
                        maxParticles: maxParticles
                    )
                    nextBurstAt = 0.48
                } else {
                    condenseProgress = 1
                }
            case .enhancing:
                // Carry forward condensed visibility seamlessly when moving from transcribing -> enhancing.
                condenseProgress = previousPhase == .transcribing ? max(condenseProgress, 0.72) : 0.15
                polishSweep = 0
                if !reducedMotion && !targetPoints.isEmpty {
                    spawnCondensationWave(
                        toward: targetPoints,
                        count: min(maxParticles, max(30, Int(Float(targetPoints.count) * 0.75))),
                        stagger: 0.20,
                        flyDuration: 0.34,
                        maxParticles: maxParticles
                    )
                    nextBurstAt = 0.44
                } else {
                    condenseProgress = 1
                }
            case .settled:
                condenseProgress = 0.45
                polishSweep = 0
                if !reducedMotion && !targetPoints.isEmpty {
                    spawnCondensationWave(
                        toward: targetPoints,
                        count: min(maxParticles, max(28, Int(Float(targetPoints.count) * 0.65))),
                        stagger: 0.18,
                        flyDuration: 0.32,
                        maxParticles: maxParticles
                    )
                }
            case .recording:
                condenseProgress = 0
                polishSweep = 0
                particles.removeAll(keepingCapacity: true)
            case .idle:
                condenseProgress = 0
                polishSweep = 0
            }
        }

        time += Double(dt)
        phaseElapsed += Double(dt)

        stepWaveField(dt: dt, audioMeter: audioMeter, reducedMotion: reducedMotion)
        stepCondensation(dt: dt, reducedMotion: reducedMotion, targetPoints: targetPoints, maxParticles: maxParticles)
        stepSparks(dt: dt, reducedMotion: reducedMotion)
    }

    /// Queries linearly interpolated normalized wave height (0...1) at horizontal coordinate `u` (0...1).
    func sampleWaveNormalized(at u: Float) -> Float {
        let clamped = Self.clamp(u, 0, 1)
        let scaled = clamped * Float(Self.columnCount - 1)
        let index = min(Self.columnCount - 2, Int(scaled))
        let frac = scaled - Float(index)
        return waveH[index] + (waveH[index + 1] - waveH[index]) * frac
    }

    /// Deterministic spatial shimmer hash matching the web reference feel.
    static func hash2(_ a: Float, _ b: Float) -> Float {
        let x = sin(a * 127.1 + b * 311.7) * 43758.5453123
        return x - floor(x)
    }

    static func smoothstep(_ t: Float) -> Float {
        let c = clamp(t, 0, 1)
        return c * c * (3 - 2 * c)
    }

    static func clamp<T: Comparable>(_ v: T, _ lo: T, _ hi: T) -> T {
        min(max(v, lo), hi)
    }

    // MARK: - Wave Spring Physics

    private mutating func stepWaveField(dt: Float, audioMeter: AudioMeter, reducedMotion: Bool) {
        let shimmerSpeed: Float = phase == .idle ? 0.9 : (phase == .recording ? 2.4 : 1.7)
        shimmerPhase += dt * shimmerSpeed
        burstPulse *= exp(-dt * 6.0)

        let t = Float(time)
        switch phase {
        case .idle:
            energyTarget = idleBaseEnergy + 0.05 * sin(t * 1.9) + 0.025 * sin(t * 3.3 + 0.9)
            peakTarget = 0.50 + 0.035 * sin(t * 0.9)
            previousPeakPower = 0
        case .recording:
            let avg = Self.clamp(Float(audioMeter.averagePower), 0, 1)
            let peak = Self.clamp(Float(audioMeter.peakPower), 0, 1)
            let rmsBoost = pow(avg, 0.66)
            let peakBoost = pow(peak, 0.58)
            let vocal = rmsBoost * 0.78 + peakBoost * 0.32
            let transient = max(0, peakBoost - previousPeakPower)
            previousPeakPower = previousPeakPower * 0.72 + peakBoost * 0.28

            if transient > 0.055 {
                burstPulse = min(0.85, burstPulse + transient * 1.35)
                let drift = (nextUnitFloat() - 0.5) * 0.24
                peakTarget = Self.clamp(0.50 + drift, 0.34, 0.66)
            } else {
                // Gently relax peak back toward center with subtle organic breath.
                let gentle = 0.50 + 0.055 * sin(t * 1.7) + 0.03 * cos(t * 2.9 + 0.6)
                peakTarget += (gentle - peakTarget) * min(1, dt * 2.2)
            }

            let breath = 0.035 * sin(t * 4.4) + 0.02 * sin(t * 7.8 + 1.1)
            energyTarget = Self.clamp(0.17 + vocal * 0.82 + burstPulse * 0.28 + breath, 0.14, 1.02)
        case .transcribing:
            energyTarget = 0.16 + 0.05 * sin(t * 2.9)
            peakTarget = 0.50 + 0.04 * sin(t * 1.5)
            previousPeakPower = 0
        case .enhancing:
            energyTarget = 0.12 + 0.04 * sin(t * 2.2 + 0.5)
            peakTarget = 0.50 + 0.03 * cos(t * 1.2)
            previousPeakPower = 0
        case .settled:
            energyTarget = 0.15 + 0.035 * sin(t * 2.0)
            peakTarget = 0.50 + 0.025 * sin(t * 1.0)
            previousPeakPower = 0
        }

        if reducedMotion {
            energy = phase == .recording ? max(0.24, energyTarget * 0.78) : 0.16
            peakX = 0.50
        } else {
            let substeps = max(1, Int(ceil(dt / 0.008)))
            let q = dt / Float(substeps)
            for _ in 0..<substeps {
                peakVel += ((peakTarget - peakX) * 140 - peakVel * 17) * q
                peakX = Self.clamp(peakX + peakVel * q, 0.14, 0.86)
                energyVel += ((energyTarget - energy) * 190 - energyVel * 19) * q
                energy = Self.clamp(energy + energyVel * q, 0, 1.15)
            }
        }

        // Organic asymmetric multi-shoulder mountain profile (matches sand-voice-note reference).
        let lean = Self.clamp(peakVel * 0.35, -0.18, 0.18)
        let sigL = 0.145 * (1 + 0.16 * sin(shimmerPhase * 0.63) + lean)
        let sigR = 0.158 * (1 + 0.16 * cos(shimmerPhase * 0.52) - lean)

        let b1 = Self.clamp(peakX - 0.14 - 0.05 * sin(shimmerPhase * 0.82), 0.12, 0.86)
        let b2 = Self.clamp(peakX + 0.13 + 0.05 * cos(shimmerPhase * 0.71 + 1.1), 0.14, 0.88)
        let a1 = (0.22 + 0.18 * sin(shimmerPhase * 1.15)) * (energy > 0.05 ? 1 : 0)
        let a2 = (0.19 + 0.16 * cos(shimmerPhase * 0.94 + 2.0)) * (energy > 0.05 ? 1 : 0)
        let bSig: Float = 0.072

        for i in 0..<Self.columnCount {
            let u = Float(i) / Float(Self.columnCount - 1)
            let d = u - peakX
            let sig = d < 0 ? sigL : sigR
            let z = d / sig

            let edgeTaper = Self.smoothstep(u / 0.13) * Self.smoothstep((1 - u) / 0.13)
            let core = 0.76 * exp(-0.5 * z * z) + 0.20 / (1 + z * z * 0.52)
            let sh1 = max(0, a1) * exp(-0.5 * pow((u - b1) / bSig, 2))
            let sh2 = max(0, a2) * exp(-0.5 * pow((u - b2) / bSig, 2))
            let ripple: Float = reducedMotion
                ? 0
                : (0.045 * sin(Float(i) * 0.72 + t * 9.5) + 0.03 * cos(Float(i) * 1.35 - t * 6.3)) * energy
            let raw = edgeTaper * ((core + sh1 + sh2) * energy + max(0, ripple))
            waveTarget[i] = tanh(raw * 0.94)
        }

        if reducedMotion {
            for j in 0..<Self.columnCount {
                waveH[j] += (waveTarget[j] - waveH[j]) * min(1, dt * 8)
                waveV[j] = 0
            }
            return
        }

        let substeps = max(1, Int(ceil(dt / 0.008)))
        let q = dt / Float(substeps)
        for _ in 0..<substeps {
            for j in 0..<Self.columnCount {
                let diff = waveTarget[j] - waveH[j]
                let omega: Float = diff > 0 ? 22 : 12
                let zeta: Float = diff > 0 ? 0.62 : 0.78
                var neighbor: Float = 0
                if j > 0 && j < Self.columnCount - 1 {
                    neighbor = ((waveH[j - 1] - waveTarget[j - 1]) + (waveH[j + 1] - waveTarget[j + 1]) + 2 * diff) * 320
                }
                waveV[j] += (diff * omega * omega - 2 * zeta * omega * waveV[j] + neighbor) * q
            }
            for j in 0..<Self.columnCount {
                waveH[j] = Self.clamp(waveH[j] + waveV[j] * q, 0, 1.02)
            }
        }
    }

    // MARK: - Particle Condensation

    private mutating func stepCondensation(
        dt: Float,
        reducedMotion: Bool,
        targetPoints: [MatrixWavePoint],
        maxParticles: Int
    ) {
        if phase.isProcessing || phase == .settled {
            let targetRate: Float = phase == .enhancing ? 2.1 : 1.65
            condenseProgress = min(1, condenseProgress + dt * targetRate)
            if phase == .enhancing {
                polishSweep = (polishSweep + dt * 0.85).truncatingRemainder(dividingBy: 1.0)
            } else {
                polishSweep = 0
            }

            if !reducedMotion && phase.isProcessing && !targetPoints.isEmpty && phaseElapsed >= nextBurstAt {
                let batch = min(max(22, maxParticles / 3), targetPoints.count)
                spawnCondensationWave(
                    toward: targetPoints,
                    count: batch,
                    stagger: 0.22,
                    flyDuration: phase == .enhancing ? 0.34 : 0.40,
                    maxParticles: maxParticles
                )
                nextBurstAt = phaseElapsed + (phase == .enhancing ? 0.44 : 0.50)
            }
        }

        if reducedMotion {
            particles.removeAll(keepingCapacity: true)
            return
        }

        var idx = particles.count - 1
        while idx >= 0 {
            var p = particles[idx]
            p.age += dt
            let lt = p.age - p.delay
            if lt < 0 {
                p.liveAlpha = 0
                particles[idx] = p
                idx -= 1
                continue
            }

            let totalLife = p.looseDur + p.flyDur + p.gatherDur + p.settleDur
            if lt >= totalLife {
                particles.remove(at: idx)
                idx -= 1
                continue
            }

            p.px = p.x
            p.py = p.y

            let flyEnd = p.looseDur + p.flyDur
            let gatherEnd = flyEnd + p.gatherDur
            var alpha = p.baseAlpha
            var radScale = p.radiusScale
            var inFlight = false

            if lt < p.looseDur {
                let lu = lt / p.looseDur
                p.x = p.sx + sin(p.twinkle + lt * 46) * 0.008 * lu
                p.y = p.sy - (0.025 + 0.03 * p.radiusScale) * lu * lu
                alpha *= Self.clamp(lu, 0.25, 1)
            } else if lt < flyEnd {
                let fu = (lt - p.looseDur) / p.flyDur
                let e = 1 - pow(1 - pow(fu, 1.06), 2.25)
                let v = 1 - e
                let a0 = v * v * v
                let a1 = 3 * v * v * e
                let a2 = 3 * v * e * e
                let a3 = e * e * e
                let gx = p.tx + p.jx
                let gy = p.ty + p.jy
                p.x = a0 * p.sx + a1 * p.c1x + a2 * p.c2x + a3 * gx
                p.y = a0 * p.sy + a1 * p.c1y + a2 * p.c2y + a3 * gy
                inFlight = true
            } else if lt < gatherEnd {
                let gu = Self.smoothstep((lt - flyEnd) / p.gatherDur)
                p.x = p.tx + p.jx * (1 - gu)
                p.y = p.ty + p.jy * (1 - gu)
                alpha *= 0.78 + 0.22 * sin(Float(time) * 36 + p.twinkle)
                radScale *= 0.82
            } else {
                let fade = Self.clamp((lt - gatherEnd) / max(0.05, p.settleDur * 0.85), 0, 1)
                p.x = p.tx
                p.y = p.ty
                alpha *= (1 - fade) * 0.88
                radScale *= (0.80 + (0.50 - 0.80) * fade)
            }

            p.liveAlpha = alpha
            p.liveRadiusScale = radScale
            p.isInFlight = inFlight
            particles[idx] = p
            idx -= 1
        }
    }

    private mutating func spawnCondensationWave(
        toward targetPoints: [MatrixWavePoint],
        count: Int,
        stagger: Float,
        flyDuration: Float,
        maxParticles: Int
    ) {
        guard !targetPoints.isEmpty, count > 0, maxParticles > 0 else { return }
        if particles.count + count > maxParticles {
            let overflow = particles.count + count - maxParticles
            particles.removeFirst(min(overflow, particles.count))
        }

        let seedPhase = nextUnitFloat() * 6.28318
        for k in 0..<count {
            let frac = Float(k) / Float(max(1, count - 1))
            let ptIndex = min(targetPoints.count - 1, Int((Float(k) + nextUnitFloat()) * Float(targetPoints.count) / Float(count)))
            let target = targetPoints[ptIndex]

            let spawnU = Self.clamp(peakX + nextGaussian() * 0.14, 0.12, 0.88)
            let waveHeight = sampleWaveNormalized(at: spawnU)
            let sx = spawnU
            let sy = Self.clamp(waveBottomY - waveHeight * waveMaxHeightRatio - 0.02 - nextUnitFloat() * 0.04, 0.08, 0.96)

            let tx = target.x
            let ty = target.y
            let dx = tx - sx
            let rise = max(0.14, sy - ty)
            let ribbon = sin(frac * 9.2 + seedPhase) * (0.022 + abs(dx) * 0.03)
            let spread = nextGaussian() * (0.018 + 0.026 * sin(frac * .pi))

            let c1x = sx + dx * 0.22 + ribbon + spread
            let c1y = sy - rise * (0.64 + nextUnitFloat() * 0.18) + spread * 0.45
            let c2x = tx - dx * 0.26 + ribbon * 0.55 + spread * 0.45
            let c2y = ty - min(0.14, abs(dx) * 0.08) + spread * 0.35

            let delay = frac * stagger + nextUnitFloat() * 0.025
            let dur = flyDuration * (0.86 + nextUnitFloat() * 0.26)

            particles.append(
                MatrixWaveParticle(
                    sx: sx,
                    sy: sy,
                    c1x: c1x,
                    c1y: c1y,
                    c2x: c2x,
                    c2y: c2y,
                    tx: tx,
                    ty: ty,
                    jx: nextGaussian() * 0.008,
                    jy: nextGaussian() * 0.016,
                    x: sx,
                    y: sy,
                    px: sx,
                    py: sy,
                    radiusScale: 0.78 + nextUnitFloat() * 0.46,
                    baseAlpha: 0.68 + target.weight * 0.30,
                    twinkle: nextUnitFloat() * 6.28318,
                    age: 0,
                    delay: delay,
                    looseDur: 0.045 + nextUnitFloat() * 0.025,
                    flyDur: dur,
                    gatherDur: 0.13,
                    settleDur: 0.26,
                    liveAlpha: 0,
                    liveRadiusScale: 1,
                    isInFlight: false
                )
            )
        }
    }

    // MARK: - Crest Micro-Sparks

    private mutating func stepSparks(dt: Float, reducedMotion: Bool) {
        if reducedMotion {
            sparks.removeAll(keepingCapacity: true)
            return
        }

        if phase == .recording && sparks.count < 24 {
            let spawnRate = 8.0 + energy * 24.0
            if nextUnitFloat() < dt * spawnRate {
                let u = Self.clamp(peakX + nextGaussian() * 0.14, 0.14, 0.86)
                let h = sampleWaveNormalized(at: u)
                if h > 0.16 {
                    sparks.append(
                        MatrixWaveSpark(
                            x: u,
                            y: Self.clamp(waveBottomY - h * waveMaxHeightRatio - 0.02, 0.06, 0.94),
                            vx: (nextUnitFloat() - 0.5) * 0.24,
                            vy: -(0.22 + nextUnitFloat() * 0.42 * (0.45 + energy)),
                            age: 0,
                            life: 0.32 + nextUnitFloat() * 0.36,
                            radiusScale: 0.72 + nextUnitFloat() * 0.65
                        )
                    )
                }
            }
        }

        var i = sparks.count - 1
        while i >= 0 {
            var sp = sparks[i]
            sp.age += dt
            if sp.age >= sp.life {
                sparks.remove(at: i)
                i -= 1
                continue
            }
            sp.vy += 0.95 * dt
            sp.x += sp.vx * dt
            sp.y += sp.vy * dt
            sparks[i] = sp
            i -= 1
        }
    }

    // MARK: - Deterministic PRNG

    private mutating func nextUnitFloat() -> Float {
        rngState &+= 0x9E37_79B9_7F4A_7C15
        var z = rngState
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        z = z ^ (z >> 31)
        return Float(z >> 40) / Float(1 << 24)
    }

    private mutating func nextGaussian() -> Float {
        (nextUnitFloat() + nextUnitFloat() + nextUnitFloat() - 1.5) * 1.15
    }
}
