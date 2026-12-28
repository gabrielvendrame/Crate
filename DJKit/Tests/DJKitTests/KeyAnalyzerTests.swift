import Foundation
import Testing
@testable import DJKit

@Suite("Notazione Camelot")
struct MusicalKeyTests {

    @Test("Le tonalità cadono sul numero giusto della ruota", arguments: [
        (0, MusicalKey.Mode.major, "8B", "Do maggiore"),
        (9, .minor, "8A", "La minore"),
        (7, .major, "9B", "Sol maggiore"),
        (4, .minor, "9A", "Mi minore"),
        (5, .major, "7B", "Fa maggiore"),
        (11, .major, "1B", "Si maggiore"),
        (8, .minor, "1A", "La♭ minore"),
        (4, .major, "12B", "Mi maggiore"),
        (1, .minor, "12A", "Re♭ minore"),
        (6, .minor, "11A", "Fa♯ minore"),
        (0, .minor, "5A", "Do minore"),
        (3, .major, "5B", "Mi♭ maggiore"),
    ])
    func wheel(tonic: Int, mode: MusicalKey.Mode, code: String, name: String) {
        let key = MusicalKey(tonic: tonic, mode: mode)
        #expect(key.rawValue == code)
        #expect(key.name == name)
    }

    @Test("Le 24 tonalità sono tutte diverse, e tonica e numero sono uno l'inverso dell'altro")
    func roundTrip() {
        #expect(Set(MusicalKey.allCases).count == 24)
        for key in MusicalKey.allCases {
            #expect(MusicalKey(tonic: key.tonic, mode: key.mode) == key)
            #expect(MusicalKey(rawValue: key.rawValue) == key)
        }
    }

    @Test("In lista 2A viene prima di 10A")
    func ordering() {
        let codes = ["10A", "2B", "1A", "2A", "12B"].compactMap(MusicalKey.init(rawValue:))
        #expect(codes.sorted().map(\.rawValue) == ["1A", "2A", "2B", "10A", "12B"])
    }

    @Test("Un codice che non esiste non diventa una tonalità", arguments: ["", "A", "0A", "13B", "8C", "8"])
    func rejects(code: String) {
        #expect(MusicalKey(rawValue: code) == nil)
    }
}

@Suite("Rilevamento della tonalità")
struct KeyAnalyzerTests {
    /// La metà del solito: sopra gli 11 kHz qui non c'è niente, e la suite resta veloce.
    private static let sampleRate = 22_050.0

    /// Un giro I–IV–V–I (i–iv–V–i in minore) di accordi con quattro armonici per nota.
    private func progression(
        tonic: Int, mode: MusicalKey.Mode, detuneCents: Double = 0, drums: Bool = false
    ) -> [Float] {
        let third = mode == .major ? 4 : 3
        let chords = [
            [0, third, 7], [5, 5 + third, 12], [7, 11, 14], [0, third, 7],
        ]
        let chordFrames = Int(Self.sampleRate * 2)
        var samples = [Float](repeating: 0, count: chordFrames * chords.count * 2)
        for (index, chord) in (chords + chords).enumerated() {
            // Il basso sull'uno dell'accordo, un'ottava sotto, come in un pezzo vero.
            for note in chord + [chord[0] - 12] {
                let midi = Double(60 + tonic + note) + detuneCents / 100
                let frequency = 440 * pow(2, (midi - 69) / 12)
                for harmonic in 1...4 {
                    let step = 2 * Double.pi * frequency * Double(harmonic) / Self.sampleRate
                    let amplitude = 0.1 / Double(harmonic)
                    for frame in 0..<chordFrames {
                        samples[index * chordFrames + frame] += Float(amplitude * sin(step * Double(frame)))
                    }
                }
            }
        }
        if drums { addDrums(to: &samples) }
        return samples
    }

    /// Cassa ogni mezzo secondo e rumore in levare: ciò che in un disco vero copre gli accordi.
    private func addDrums(to samples: inout [Float]) {
        var noise = RepeatableNoise(state: 42)
        let beat = Int(Self.sampleRate / 2)
        for start in stride(from: 0, to: samples.count, by: beat) {
            for frame in 0..<min(beat / 3, samples.count - start) {
                let time = Double(frame) / Self.sampleRate
                let pitch = 45 + 80 * exp(-time * 40)
                samples[start + frame] += Float(0.8 * exp(-time * 18) * sin(2 * .pi * pitch * time))
            }
            let hat = start + beat / 2
            for frame in 0..<min(2_000, max(0, samples.count - hat)) {
                samples[hat + frame] += 0.3 * noise.nextSample() * exp(-Float(frame) / 500)
            }
        }
    }

    /// Rumore ripetibile: un test che cambia a ogni giro non dice niente.
    private struct RepeatableNoise {
        var state: UInt64
        mutating func nextSample() -> Float {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Float(Double(state >> 33) / Double(1 << 30) - 1)
        }
    }

    @Test("Riconosce tutte e 24 le tonalità", arguments: MusicalKey.allCases)
    func allKeys(key: MusicalKey) {
        let samples = progression(tonic: key.tonic, mode: key.mode)
        #expect(KeyAnalyzer.analyze(mono: samples, sampleRate: Self.sampleRate) == key)
    }

    @Test("La batteria sopra non cambia la risposta", arguments: ["8A", "3B", "11A", "6B"])
    func withDrums(code: String) throws {
        let key = try #require(MusicalKey(rawValue: code))
        let samples = progression(tonic: key.tonic, mode: key.mode, drums: true)
        #expect(KeyAnalyzer.analyze(mono: samples, sampleRate: Self.sampleRate) == key)
    }

    /// La regressione di un difetto vero: i bin della FFT sono più fitti in cima a ogni ottava, e
    /// sommando lo spettro com'è il fruscio spingeva tutto verso La, Si♭ e Si.
    @Test("Il fruscio non spinge la risposta verso il Si", arguments: 0..<12)
    func noiseIsNeutral(tonic: Int) {
        var samples = progression(tonic: tonic, mode: .minor)
        var noise = RepeatableNoise(state: 7)
        for index in samples.indices { samples[index] = samples[index] * 0.1 + 0.1 * noise.nextSample() }
        #expect(
            KeyAnalyzer.analyze(mono: samples, sampleRate: Self.sampleRate)
                == MusicalKey(tonic: tonic, mode: .minor)
        )
    }

    @Test("Un disco girato fuori pitch si riconosce lo stesso", arguments: [-40.0, -20, 20, 40])
    func detuned(cents: Double) {
        let samples = progression(tonic: 9, mode: .minor, detuneCents: cents)
        #expect(KeyAnalyzer.analyze(mono: samples, sampleRate: Self.sampleRate)?.rawValue == "8A")
    }

    @Test("Silenzio, rumore di niente e file cortissimi non hanno tonalità")
    func nothingToHear() {
        let silence = [Float](repeating: 0, count: Int(Self.sampleRate * 10))
        #expect(KeyAnalyzer.analyze(mono: silence, sampleRate: Self.sampleRate) == nil)
        #expect(KeyAnalyzer.analyze(mono: [0.1, 0.2], sampleRate: Self.sampleRate) == nil)
        #expect(KeyAnalyzer.analyze(mono: [], sampleRate: Self.sampleRate) == nil)
    }
}
