import Testing
@testable import DJKit

@Suite("Sync fra i due deck")
struct DeckSyncTests {
    private func pitch(_ track: Double, to master: Double) -> Double? {
        guard case .pitch(let value) = DeckSync.tempoMatch(
            trackBPM: track, masterBPM: master, rangePercent: 8
        ) else { return nil }
        return value
    }

    @Test("Il pitch porta il deck esattamente al tempo del master")
    func matchesTempo() throws {
        let up = try #require(pitch(124, to: 128))
        #expect(abs(124 * (1 + up / 100) - 128) < 1e-9)
        let down = try #require(pitch(130, to: 125))
        #expect(down < 0)
        #expect(abs(130 * (1 + down / 100) - 125) < 1e-9)
        #expect(pitch(126, to: 126) == 0)
    }

    @Test("Metà e doppio tempo vanno insieme così come sono")
    func matchesHalfAndDouble() throws {
        #expect(abs(try #require(pitch(87, to: 174))) < 1e-9)
        #expect(abs(try #require(pitch(174, to: 87))) < 1e-9)
        #expect(abs(try #require(pitch(64, to: 130)) - 1.5625) < 1e-9)
    }

    @Test("Oltre la corsa del piatto non si aggancia, e si dice quanto servirebbe")
    func refusesBeyondTheFader() throws {
        let match = DeckSync.tempoMatch(trackBPM: 110, masterBPM: 128, rangePercent: 8)
        guard case .outOfRange(let required) = match else {
            Issue.record("16% è fuori dalla corsa")
            return
        }
        #expect(abs(required - 16.3636) < 0.001)
        // Il limite esatto è dentro: l'arrotondamento non deve farlo cadere fuori.
        #expect(pitch(100, to: 108) != nil)
    }

    @Test("Senza un tempo non c'è niente da agganciare")
    func needsBothTempos() {
        #expect(DeckSync.tempoMatch(trackBPM: 0, masterBPM: 128, rangePercent: 8) == nil)
        #expect(DeckSync.tempoMatch(trackBPM: 128, masterBPM: .nan, rangePercent: 8) == nil)
    }

    @Test("Lo spostamento porta la battuta su quella del master, dalla parte più vicina")
    func shiftsToTheNearestBeat() throws {
        let grid = try #require(Beatgrid(bpm: 120, offsetSeconds: 0))
        func shift(_ deck: Double, _ master: Double) -> Double {
            DeckSync.phaseShift(
                of: .init(seconds: deck, grid: grid, rate: 1),
                to: .init(seconds: master, grid: grid, rate: 1)
            )
        }
        #expect(abs(shift(10.0, 33.1) - 0.1) < 1e-9)
        #expect(abs(shift(10.0, 33.4) + 0.1) < 1e-9, "indietro di 0,1 e non avanti di 0,4")
        #expect(abs(shift(10.0, 20.5)) < 1e-9)
    }

    @Test("A inizio traccia si va avanti, perché indietro non c'è niente")
    func neverShiftsBeforeTheStart() throws {
        let grid = try #require(Beatgrid(bpm: 120, offsetSeconds: 0))
        let shift = DeckSync.phaseShift(
            of: .init(seconds: 0.02, grid: grid, rate: 1),
            to: .init(seconds: 30.4, grid: grid, rate: 1)
        )
        #expect(abs(shift - 0.38) < 1e-9, "a -0,12 la testina finirebbe prima dell'inizio")
    }

    /// Il caso che un conto fatto in battute sbaglierebbe: a metà tempo la battuta del deck deve
    /// cadere su una **qualsiasi** battuta del master, non una sì e una no.
    @Test("La fase torna anche fra un pezzo e il suo doppio")
    func shiftsAcrossOctaves() throws {
        let slow = try #require(Beatgrid(bpm: 87, offsetSeconds: 0.2))
        let fast = try #require(Beatgrid(bpm: 174, offsetSeconds: 0.05))
        let master = DeckSync.Playhead(seconds: 12.345, grid: fast, rate: 1.02)
        let deck = DeckSync.Playhead(seconds: 40.0, grid: slow, rate: 1.02)

        let shift = DeckSync.phaseShift(of: deck, to: master)
        #expect(abs(shift) <= fast.beatDuration / 2 + 1e-9)
        let moved = DeckSync.Playhead(seconds: 40.0 + shift, grid: slow, rate: 1.02)
        #expect(abs(DeckSync.phaseShift(of: moved, to: master)) < 1e-9)
    }
}
