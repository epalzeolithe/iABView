import Accelerate
import AVFoundation

// Estimation du régime moteur à partir du son (Lycoming 4 cylindres 4 temps, CAP 10).
//
// Un 4 cylindres 4 temps donne 2 explosions par tour : la fréquence d'allumage vaut RPM / 30 Hz
// (≈ 20 Hz au ralenti, ≈ 90 Hz à 2700 tr/min). L'hélice bipale tombe sur la même fréquence. Le son du moteur
// est donc un peigne d'harmoniques k × f0 (plus un demi-ordre à f0 / 2, dû aux différences entre cylindres).
//
// La voix (≥ 85 Hz de fondamental), la radio et le bruit de vent sont éliminés de trois façons :
// 1. le spectre est « blanchi » (on ne garde que ce qui dépasse le fond local), ce qui retire le bruit large bande ;
// 2. chaque régime candidat est noté sur la somme de TOUTES ses harmoniques, dont les plus graves (< 80 Hz)
//    où la voix n'a rien ; une voix seule n'aligne pas un peigne complet ;
// 3. un suivi de Viterbi impose une trajectoire continue (le régime ne saute pas de 1000 tr/min en 0,1 s).

/// Régime moteur au cours du temps, sur l'horloge de la vidéo.
nonisolated struct EngineRPMTrack: Sendable {
    /// Instant (s) du centre de la première fenêtre d'analyse.
    let startTime: TimeInterval
    /// Intervalle (s) entre deux estimations.
    let hop: TimeInterval
    /// Tours par minute à chaque pas ; sans détection, dernière valeur détectée (0 avant la première).
    let rpm: [Float]

    func rpm(at time: TimeInterval) -> Double? {
        guard !rpm.isEmpty else { return nil }
        let position = (time - startTime) / hop
        guard position > -1, position < Double(rpm.count) else { return nil }
        let lower = Int(position.rounded(.down))
        let fraction = Float(position - Double(lower))
        let a = rpm[max(0, min(rpm.count - 1, lower))]
        let b = rpm[max(0, min(rpm.count - 1, lower + 1))]
        if a == 0 || b == 0 {
            let nearest = fraction < 0.5 ? a : b
            return nearest > 0 ? Double(nearest) : nil
        }
        return Double(a + (b - a) * fraction)
    }
}

/// Spectre d'une fenêtre audio et note de chaque fréquence d'allumage candidate.
private nonisolated final class EngineRPMSpectrum {
    static let sampleRate = 8000.0
    static let windowSize = 8192          // 1,02 s
    static let hopSize = 800              // 0,1 s
    static let fftSize = 32768            // fenêtre complétée de zéros : bins de 0,244 Hz
    static let minFiring = 18.0           // 540 tr/min
    static let maxFiring = 96.0           // 2880 tr/min
    static let stateStep = 0.1            // 3 tr/min
    static let maxAnalysisFrequency = 480.0
    static let minAnalysisFrequency = 8.0
    /// Multiples de f0 examinés : tous les ordres moteur k × RPM/60 (k = 1…16), impairs compris (1er ordre de
    /// l'hélice, 3e, 5e…). Poids décroissants : les graves comptent plus. Les ordres impairs départagent
    /// f0 de f0/2 : un régime deux fois trop bas ne les explique pas.
    private static let multiples: [Double] = (1...16).map { Double($0) / 2 }
    private static let weights: [Float] = multiples.map { Float(pow(0.9, $0 * 2 - 1)) }

    let stateCount = Int(((maxFiring - minFiring) / stateStep).rounded()) + 1
    private let log2n = vDSP_Length(15)
    private let setup: FFTSetup
    private let window: [Float]
    private var padded = [Float](repeating: 0, count: fftSize)
    private var real = [Float](repeating: 0, count: fftSize / 2)
    private var imag = [Float](repeating: 0, count: fftSize / 2)
    private let binCount: Int
    private let lowBin: Int
    private var decibels: [Float]
    private var prefix: [Double]
    private var peaks: [Float]
    /// Bin de chaque (état, multiple), -1 si le multiple dépasse la bande analysée.
    private let binTable: [Int32]

    init() {
        let binHz = Self.sampleRate / Double(Self.fftSize)
        binCount = Int(Self.maxAnalysisFrequency / binHz) + 2
        lowBin = Int((Self.minAnalysisFrequency / binHz).rounded())
        decibels = [Float](repeating: 0, count: binCount)
        prefix = [Double](repeating: 0, count: binCount + 1)
        peaks = [Float](repeating: 0, count: binCount)
        setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2))!
        var hann = [Float](repeating: 0, count: Self.windowSize)
        vDSP_hann_window(&hann, vDSP_Length(Self.windowSize), Int32(vDSP_HANN_NORM))
        window = hann

        let multiples = Self.multiples
        var table = [Int32]()
        let states = Int(((Self.maxFiring - Self.minFiring) / Self.stateStep).rounded()) + 1
        table.reserveCapacity(states * multiples.count)
        for state in 0..<states {
            let f0 = Self.minFiring + Double(state) * Self.stateStep
            for multiple in multiples {
                let frequency = multiple * f0
                if frequency > Self.maxAnalysisFrequency || frequency < Self.minAnalysisFrequency {
                    table.append(-1)
                } else {
                    table.append(Int32((frequency / binHz).rounded()))
                }
            }
        }
        binTable = table
    }

    deinit { vDSP_destroy_fftsetup(setup) }

    /// Remplit `scores` (une note par fréquence d'allumage candidate, en dB au-dessus du fond).
    func scores(for frame: UnsafePointer<Float>, into scores: inout [Float]) {
        vDSP_vmul(frame, 1, window, 1, &padded, 1, vDSP_Length(Self.windowSize))
        let half = Self.fftSize / 2
        real.withUnsafeMutableBufferPointer { re in
            imag.withUnsafeMutableBufferPointer { im in
                var split = DSPSplitComplex(realp: re.baseAddress!, imagp: im.baseAddress!)
                padded.withUnsafeBufferPointer { input in
                    input.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: half) {
                        vDSP_ctoz($0, 2, &split, 1, vDSP_Length(half))
                    }
                }
                vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(kFFTDirection_Forward))
                for i in lowBin..<binCount {
                    decibels[i] = 10 * log10f(re[i] * re[i] + im[i] * im[i] + 1e-10)
                }
            }
        }

        // Blanchiment : on retranche la moyenne locale (±15 Hz) puis un seuil de 3 dB ; le bruit
        // large bande tombe à ~0, une raie du moteur ressort de 10 à 30 dB.
        prefix[lowBin] = 0
        for i in lowBin..<binCount { prefix[i + 1] = prefix[i] + Double(decibels[i]) }
        let radius = 64
        for i in 0..<binCount {
            guard i >= lowBin else { peaks[i] = 0; continue }
            let a = max(lowBin, i - radius)
            let b = min(binCount - 1, i + radius)
            let mean = Float((prefix[b + 1] - prefix[a]) / Double(b - a + 1))
            peaks[i] = max(0, decibels[i] - mean - 3)
        }

        let multiplesCount = Self.multiples.count
        let weights = Self.weights
        let totalWeight = weights.reduce(0, +)
        for state in 0..<stateCount {
            var sum: Float = 0
            let base = state * multiplesCount
            for h in 0..<multiplesCount {
                let bin = Int(binTable[base + h])
                if bin < 1 || bin >= binCount - 1 { continue }
                // Tolérance d'un bin : le régime dérive pendant la fenêtre.
                let value = max(peaks[bin - 1], peaks[bin], peaks[bin + 1])
                sum += weights[h] * value
            }
            scores[state] = sum / totalWeight
        }
    }
}

/// Suivi de Viterbi : trouve la trajectoire de régime la plus probable, continue dans le temps.
private nonisolated struct EngineRPMTracker {
    /// Variation maximale entre deux pas (10 × 0,1 Hz par 0,1 s ≈ 600 tr/min/s).
    static let maxStep = 10
    /// Coût (dB) d'un état de décalage.
    static let stepPenalty: Float = 0.15

    let stateCount: Int
    private var delta: [Float]
    private var next: [Float]
    private var backpointers: [Int8] = []
    private(set) var confidence: [Float] = []

    init(stateCount: Int) {
        self.stateCount = stateCount
        delta = [Float](repeating: 0, count: stateCount)
        next = delta
    }

    mutating func push(_ scores: [Float]) {
        confidence.append(scores.max() ?? 0)
        guard confidence.count > 1 else {
            delta = scores
            backpointers.append(contentsOf: repeatElement(0, count: stateCount))
            return
        }
        let base = backpointers.count
        backpointers.append(contentsOf: repeatElement(0, count: stateCount))
        let maxStep = Self.maxStep
        for state in 0..<stateCount {
            var best = -Float.infinity
            var bestOffset = 0
            for offset in -maxStep...maxStep {
                let previous = state + offset
                guard previous >= 0, previous < stateCount else { continue }
                let value = delta[previous] - Self.stepPenalty * Float(abs(offset))
                if value > best {
                    best = value
                    bestOffset = offset
                }
            }
            next[state] = best + scores[state]
            backpointers[base + state] = Int8(bestOffset)
        }
        let top = next.max() ?? 0
        for state in 0..<stateCount { delta[state] = next[state] - top }
    }

    /// Un état par pas, du premier au dernier.
    func path() -> [Int] {
        let frames = confidence.count
        guard frames > 0, var state = delta.indices.max(by: { delta[$0] < delta[$1] }) else { return [] }
        var states = [Int](repeating: 0, count: frames)
        for frame in stride(from: frames - 1, through: 0, by: -1) {
            states[frame] = state
            if frame > 0 { state += Int(backpointers[frame * stateCount + state]) }
        }
        return states
    }
}

nonisolated enum EngineRPMAnalyzer {
    /// Note minimale (dB au-dessus du fond) pour déclarer le moteur détecté.
    static let minimumConfidence: Float = 6

    /// Analyse la piste audio de la vidéo. Plus rapide que le temps réel ; à lancer hors du thread principal.
    static func analyze(url: URL) async throws -> EngineRPMTrack? {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else { return nil }
        let reader = try AVAssetReader(asset: asset)
        // Le convertisseur du système rééchantillonne à 8 kHz avec son filtre anti-repliement.
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: EngineRPMSpectrum.sampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ])
        output.alwaysCopiesSampleData = false
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? CocoaError(.fileReadUnknown) }

        let spectrum = EngineRPMSpectrum()
        var tracker = EngineRPMTracker(stateCount: spectrum.stateCount)
        var scores = [Float](repeating: 0, count: spectrum.stateCount)
        var pending = [Float]()
        var head = 0
        var startTime: TimeInterval?
        let window = EngineRPMSpectrum.windowSize
        let hop = EngineRPMSpectrum.hopSize

        while let buffer = output.copyNextSampleBuffer() {
            if Task.isCancelled {
                reader.cancelReading()
                return nil
            }
            if startTime == nil { startTime = CMSampleBufferGetPresentationTimeStamp(buffer).seconds }
            guard let block = CMSampleBufferGetDataBuffer(buffer) else { continue }
            let count = CMBlockBufferGetDataLength(block) / MemoryLayout<Float>.size
            guard count > 0 else { continue }
            let old = pending.count
            pending.append(contentsOf: repeatElement(0, count: count))
            pending.withUnsafeMutableBytes { raw in
                _ = CMBlockBufferCopyDataBytes(
                    block, atOffset: 0, dataLength: count * MemoryLayout<Float>.size,
                    destination: raw.baseAddress! + old * MemoryLayout<Float>.size)
            }
            while pending.count - head >= window {
                pending.withUnsafeBufferPointer { spectrum.scores(for: $0.baseAddress! + head, into: &scores) }
                tracker.push(scores)
                head += hop
            }
            if head > 1 << 17 {
                pending.removeFirst(head)
                head = 0
            }
        }
        if reader.status == .failed { throw reader.error ?? CocoaError(.fileReadUnknown) }

        let states = tracker.path()
        guard let startTime, !states.isEmpty else { return nil }
        // Quand le moteur n'est plus détecté, on garde la dernière valeur détectée ; 0 seulement avant la première.
        var lastDetected: Float = 0
        let rpm = states.enumerated().map { frame, state -> Float in
            if tracker.confidence[frame] >= minimumConfidence {
                lastDetected = Float((EngineRPMSpectrum.minFiring + Double(state) * EngineRPMSpectrum.stateStep) * 30)
            }
            return lastDetected
        }
        let sampleRate = EngineRPMSpectrum.sampleRate
        return EngineRPMTrack(
            startTime: startTime + Double(window) / 2 / sampleRate,
            hop: Double(hop) / sampleRate,
            rpm: rpm)
    }
}
