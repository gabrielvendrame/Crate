import Foundation

/// I due conti del sync: a che pitch mettere un deck perché vada al tempo dell'altro, e di quanto
/// spostarlo perché le battute cadano insieme.
///
/// Logica pura, senza motore e senza interfaccia: è la parte che si sbaglia facilmente — un segno,
/// un rapporto al contrario — e che qui si prova con i numeri.
public enum DeckSync {
    public enum TempoMatch: Equatable, Sendable {
        /// Il pitch, in percento, che porta il deck al tempo del master.
        case pitch(Double)
        /// Servirebbe più corsa di quella del piatto. Si dice quanta, e non si aggancia: un sync
        /// che oltrepassa il fader prometterebbe un cambio che sul giradischi non si può fare.
        case outOfRange(requiredPercent: Double)
    }

    /// A che pitch va il deck per stare al tempo del master.
    ///
    /// Prova anche la metà e il doppio: un pezzo a 87 e uno a 174 vanno insieme così come sono, e
    /// chiedere +100% non avrebbe senso. Fra i tre rapporti vince quello che sposta meno.
    public static func tempoMatch(
        trackBPM: Double,
        masterBPM: Double,
        rangePercent: Double
    ) -> TempoMatch? {
        guard trackBPM > 0, masterBPM > 0, trackBPM.isFinite, masterBPM.isFinite else { return nil }
        let candidates = [1.0, 0.5, 2.0].map { (masterBPM * $0 / trackBPM - 1) * 100 }
        guard let best = candidates.min(by: { abs($0) < abs($1) }) else { return nil }
        return abs(best) <= rangePercent + 1e-9 ? .pitch(best) : .outOfRange(requiredPercent: best)
    }

    /// Una testina ferma in un istante: dove sta, su quale griglia, a che velocità gira.
    public struct Playhead: Sendable {
        public let seconds: Double
        public let grid: Beatgrid
        public let rate: Double

        public init(seconds: Double, grid: Beatgrid, rate: Double) {
            self.seconds = seconds
            self.grid = grid
            self.rate = rate
        }

        /// Quanto dura una battuta **come si sente**, pitch compreso.
        var audibleBeat: Double { grid.beatDuration / rate }
        /// Quanto tempo è passato dal downbeat, come si sente.
        var audibleElapsed: Double { (seconds - grid.offsetSeconds) / rate }
    }

    /// Di quanti secondi **di traccia** spostare il deck perché le sue battute cadano su quelle del
    /// master. Il giro è quello più corto: mai più di mezza battuta, salvo a inizio traccia.
    ///
    /// Il confronto si fa in tempo udito e non in battute, sul più corto dei due periodi: è ciò che
    /// lo fa funzionare anche quando un pezzo va a metà dell'altro.
    public static func phaseShift(of deck: Playhead, to master: Playhead) -> Double {
        guard deck.rate > 0, master.rate > 0 else { return 0 }
        let period = min(deck.audibleBeat, master.audibleBeat)
        guard period > 0, period.isFinite else { return 0 }
        let difference = master.audibleElapsed - deck.audibleElapsed
        let error = difference - (difference / period).rounded() * period
        let shift = error * deck.rate
        // All'inizio della traccia indietro non c'è niente: si va avanti fino alla battuta dopo.
        // È il caso normale, non un'eccezione — un disco che parte da zero mentre l'altro suona.
        return deck.seconds + shift < 0 ? shift + period * deck.rate : shift
    }
}
