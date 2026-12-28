import Accelerate
import Foundation

/// Rileva la tonalità di una traccia.
///
/// Cinque passaggi:
///
/// 1. **Decimazione** a circa 11 kHz. Le note che dicono la tonalità stanno sotto i 2 kHz; sopra ci
///    sono i charleston, che qui sono solo rumore. E a frequenza più bassa la stessa FFT vede più
///    fine, che è ciò che serve per separare due semitoni nel basso.
/// 2. **Spettro medio dell'intero brano**, non istante per istante. Nella media le note, che
///    tornano sempre alle stesse frequenze, restano righe; la batteria si liscia in un fondo.
/// 3. **Via il fondo**: a ogni riga si toglie la media di ciò che ha intorno, tre semitoni per
///    parte. È il passaggio che rende onesto il conto. I bin della FFT sono spaziati in hertz e le
///    note no, quindi dentro ogni ottava il Si copre quasi il doppio dei bin del Do: sommando lo
///    spettro com'è, il rumore da solo faceva risultare in Si minore un disco su quattro della
///    libreria di Gabriel. Tolto il fondo il rumore vale zero in media, ovunque.
/// 4. **Intonazione.** Un vinile digitalizzato col pitch non a zero sta fra un semitono e l'altro,
///    e arrotondare al La a 440 spalmerebbe ogni nota su due. Si misura di quanto le note sono
///    scostate, tutte insieme, e si arrotonda da lì.
/// 5. **Confronto con i 24 profili**: quanto pesa ogni nota nelle dodici tonalità maggiori e nelle
///    dodici minori. Vince la correlazione più alta.
///
/// **Come si è scelto**, senza una lista di tonalità giuste con cui confrontarsi: un brano
/// trasposto di *k* semitoni deve dare una risposta spostata di *k*. Sui 52 dischi della libreria
/// succede più di nove volte su dieci; col primo tentativo — i picchi istante per istante — sei.
/// Su tre dischi non si decide, e la casella resta vuota.
///
/// **Il limite noto**: fra una tonalità e la sua relativa, o quella a una quinta, le note in comune
/// sono sei su sette, e un pezzo fatto di cassa, basso e un accordo può non decidere. Sono anche
/// gli errori meno gravi — cadono sullo stesso numero o su quello accanto — e dall'ispettore si
/// correggono a mano.
public enum KeyAnalyzer {
    static let targetSampleRate = 11_025.0
    static let fftSize = 16_384
    static let hopSize = 8_192

    /// Cinque ottave **intere**, da un Do all'altro: con un pezzo di ottava in più alcune note
    /// avrebbero un'occasione in più delle altre.
    static let frequencyRange = (referenceC / 4)..<(referenceC * 8)

    /// Dove si ascolta di più: attorno al Fa♯ sotto il Do centrale, un'ottava e mezza di
    /// deviazione. Lì stanno basso e accordi, e sfumando i bordi una nota al limite della finestra
    /// non entra o esce di colpo.
    static let centreOctave = -0.5
    static let octaveSpread = 1.5

    /// Quanto è largo, per parte, l'intorno che fa da fondo.
    static let floorSemitones = 3.0

    /// Finezza dell'istogramma delle note, prima di sapere l'intonazione.
    static let stepsPerSemitone = 10

    /// Sotto questa correlazione col profilo migliore non si dichiara niente: meglio una casella
    /// vuota di una chiave inventata.
    static let minimumCorrelation = 0.5

    /// I profili di Sha'ath, ricavati per la musica elettronica: rispetto a quelli classici di
    /// Krumhansl danno più peso alla settima minore, che in house e disco è di casa.
    static let majorProfile = [6.6, 2.0, 3.5, 2.3, 4.6, 4.0, 2.5, 5.2, 2.4, 3.7, 2.3, 3.4]
    static let minorProfile = [6.5, 2.7, 3.5, 5.4, 2.6, 3.5, 2.5, 5.2, 4.0, 2.7, 4.3, 3.2]

    public static func analyze(_ audio: DecodedAudio) -> MusicalKey? {
        analyze(mono: audio.makeMono(), sampleRate: audio.sampleRate)
    }

    /// Variante su segnale mono già pronto, per i test su accordi sintetici.
    public static func analyze(mono: [Float], sampleRate: Double) -> MusicalKey? {
        guard sampleRate > 0 else { return nil }
        let factor = max(1, Int((sampleRate / targetSampleRate).rounded()))
        guard let spectrum = averageSpectrum(decimate(mono, by: factor)),
              let histogram = pitchHistogram(spectrum, sampleRate: sampleRate / Double(factor))
        else { return nil }
        return bestKey(for: chroma(from: histogram))?.key
    }

    // MARK: - Dal segnale alle note

    /// Lo spettro medio del brano. `nil` se è più corto di una finestra o se non c'è suono.
    static func averageSpectrum(_ samples: [Float]) -> [Double]? {
        guard samples.count >= fftSize,
              let fft = vDSP.FFT(
                log2n: vDSP_Length(fftSize.trailingZeroBitCount),
                radix: .radix2,
                ofType: DSPSplitComplex.self
              )
        else { return nil }

        let half = fftSize / 2
        let window = vDSP.window(
            ofType: Float.self, usingSequence: .hanningDenormalized, count: fftSize, isHalfWindow: false
        )
        var total = [Double](repeating: 0, count: half)
        var hasSound = false
        var windowed = [Float](repeating: 0, count: fftSize)
        var real = [Float](repeating: 0, count: half)
        var imaginary = [Float](repeating: 0, count: half)
        var magnitudes = [Float](repeating: 0, count: half)

        for start in stride(from: 0, through: samples.count - fftSize, by: hopSize) {
            vDSP.multiply(samples[start..<(start + fftSize)], window, result: &windowed)
            real.withUnsafeMutableBufferPointer { realPointer in
                imaginary.withUnsafeMutableBufferPointer { imaginaryPointer in
                    var split = DSPSplitComplex(
                        realp: realPointer.baseAddress!, imagp: imaginaryPointer.baseAddress!
                    )
                    windowed.withUnsafeBytes { bytes in
                        vDSP_ctoz(
                            bytes.bindMemory(to: DSPComplex.self).baseAddress!, 2,
                            &split, 1, vDSP_Length(half)
                        )
                    }
                    fft.forward(input: split, output: &split)
                    vDSP.absolute(split, result: &magnitudes)
                }
            }
            magnitudes[0] = 0
            // La radice: una nota forte conta più di una piano, ma dieci volte più forte non è
            // dieci volte più importante per la tonalità.
            let compressed = vForce.sqrt(magnitudes)
            // Ogni istante pesa uguale: il ritornello non deve coprire la strofa solo perché è
            // più forte.
            let sum = Double(vDSP.sum(compressed))
            guard sum > 1e-3 else { continue }
            hasSound = true
            for bin in 0..<half { total[bin] += Double(compressed[bin]) / sum }
        }
        return hasSound ? total : nil
    }

    /// Quanto ogni decimo di semitono dell'ottava esce dal fondo.
    static func pitchHistogram(_ spectrum: [Double], sampleRate: Double) -> [Double]? {
        let half = spectrum.count
        let binHertz = sampleRate / Double(2 * half)
        let firstBin = max(1, Int((frequencyRange.lowerBound / binHertz).rounded(.up)))
        let lastBin = min(half - 1, Int(frequencyRange.upperBound / binHertz))
        guard firstBin < lastBin else { return nil }

        var cumulative = [Double](repeating: 0, count: half + 1)
        for bin in 0..<half { cumulative[bin + 1] = cumulative[bin] + spectrum[bin] }

        let steps = 12 * stepsPerSemitone
        let floorRatio = exp2(floorSemitones / 12)
        var histogram = [Double](repeating: 0, count: steps)
        for bin in firstBin..<lastBin {
            let low = max(1, Int(Double(bin) / floorRatio))
            let high = min(half - 1, max(bin + 1, Int((Double(bin) * floorRatio).rounded(.up))))
            let floor = (cumulative[high + 1] - cumulative[low]) / Double(high - low + 1)

            let octave = log2(Double(bin) * binHertz / referenceC)
            let distance = (octave - centreOctave) / octaveSpread
            // Con il segno: anche ciò che sta sotto il fondo conta, ed è ciò che fa tornare a zero
            // il rumore.
            let value = (spectrum[bin] - floor) * exp(-0.5 * distance * distance)

            // Nel basso un bin è più largo di un decimo di semitono: si spartisce fra i due vicini.
            let position = octave * Double(steps)
            let below = position.rounded(.down)
            let fraction = position - below
            let index = ((Int(below) % steps) + steps) % steps
            histogram[index] += value * (1 - fraction)
            histogram[(index + 1) % steps] += value * fraction
        }
        return histogram.map { max(0, $0) }
    }

    /// Il Do della quarta ottava col La a 440 Hz.
    private static let referenceC = 440 * pow(2, -9.0 / 12)

    /// Le dodici note, arrotondando dall'intonazione del brano e non dal La a 440.
    static func chroma(from histogram: [Double]) -> [Double] {
        let offset = tuningOffset(of: histogram)
        var chroma = [Double](repeating: 0, count: 12)
        for (step, value) in histogram.enumerated() {
            let semitone = Int((Double(step) / Double(stepsPerSemitone) - offset).rounded())
            chroma[((semitone % 12) + 12) % 12] += value
        }
        return chroma
    }

    /// Di quanto le note del brano stanno sopra o sotto i semitoni, da −0,5 a +0,5.
    ///
    /// Media circolare: a −0,49 e a +0,49 si è quasi nello stesso punto, e una media normale
    /// direbbe zero.
    static func tuningOffset(of histogram: [Double]) -> Double {
        var x = 0.0
        var y = 0.0
        for (step, value) in histogram.enumerated() {
            let angle = 2 * Double.pi * Double(step % stepsPerSemitone) / Double(stepsPerSemitone)
            x += value * cos(angle)
            y += value * sin(angle)
        }
        return atan2(y, x) / (2 * .pi)
    }

    // MARK: - Dalle note alla tonalità

    static func bestKey(for chroma: [Double]) -> (key: MusicalKey, correlation: Double)? {
        var best: (key: MusicalKey, correlation: Double)?
        for mode in MusicalKey.Mode.allCases {
            let profile = mode == .major ? majorProfile : minorProfile
            for tonic in 0..<12 {
                let rotated = (0..<12).map { chroma[($0 + tonic) % 12] }
                let value = correlation(rotated, profile)
                if value > (best?.correlation ?? minimumCorrelation) {
                    best = (MusicalKey(tonic: tonic, mode: mode), value)
                }
            }
        }
        return best
    }

    /// Correlazione di Pearson. Zero se una delle due è piatta.
    private static func correlation(_ a: [Double], _ b: [Double]) -> Double {
        let meanA = a.reduce(0, +) / Double(a.count)
        let meanB = b.reduce(0, +) / Double(b.count)
        var product = 0.0
        var squaresA = 0.0
        var squaresB = 0.0
        for (x, y) in zip(a, b) {
            product += (x - meanA) * (y - meanB)
            squaresA += (x - meanA) * (x - meanA)
            squaresB += (y - meanB) * (y - meanB)
        }
        let scale = (squaresA * squaresB).squareRoot()
        return scale > 0 ? product / scale : 0
    }

    // MARK: - Decimazione

    /// Filtra e tiene un campione ogni `factor`. Senza il filtro i charleston si ripiegherebbero in
    /// mezzo alle note.
    static func decimate(_ samples: [Float], by factor: Int) -> [Float] {
        guard factor > 1 else { return samples }
        let taps = 16 * factor + 1
        guard samples.count > taps else { return [] }
        let cutoff = 0.4 / Double(factor)
        let middle = Double(taps - 1) / 2
        var filter = (0..<taps).map { index -> Float in
            let distance = Double(index) - middle
            let sinc = distance == 0
                ? 2 * cutoff
                : sin(2 * .pi * cutoff * distance) / (.pi * distance)
            let hann = 0.5 - 0.5 * cos(2 * .pi * Double(index) / Double(taps - 1))
            return Float(sinc * hann)
        }
        let sum = filter.reduce(0, +)
        filter = filter.map { $0 / sum }

        let count = (samples.count - taps) / factor + 1
        var output = [Float](repeating: 0, count: count)
        vDSP_desamp(
            samples, vDSP_Stride(factor), filter, &output, vDSP_Length(count), vDSP_Length(taps)
        )
        return output
    }
}
