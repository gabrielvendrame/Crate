import DJKit
import Foundation
import Observation

/// Chi dei due deck comanda il tempo, e se l'altro lo segue.
///
/// **Due sole informazioni: chi è il master e se i deck sono agganciati.** Con due deck «B segue»
/// e «A è il master» sono la stessa frase, quindi non c'è un interruttore di sync per deck da
/// tenere d'accordo con l'altro: il tasto SYNC si accende su chi segue, e gli stati impossibili —
/// il master che segue sé stesso, tutti e due che seguono — non si possono nemmeno scrivere.
///
/// Le regole:
/// - il master si prende da sé: è il deck che parte quando l'altro è fermo, e passa di mano quando
///   quello che comandava si ferma. MASTER lo sceglie a mano;
/// - SYNC su un deck vuol dire «questo segue l'altro»: il pitch va al tempo del master e le battute
///   si mettono insieme. Muovendo il pitch del master, chi segue gli va dietro;
/// - **toccare il pitch di chi segue scioglie l'aggancio**: è il gesto di chi vuole fare da sé, e un
///   fader che torna indietro da solo sotto il dito sarebbe la cosa peggiore;
/// - **il nudge non lo scioglie e non viene corretto**: è l'aggiustamento a orecchio che si fa
///   quando una delle due griglie non è perfetta, e rimetterla in riga lo annullerebbe.
///
/// I conti stanno in `DeckSync`, lo spostamento della testina in `DeckEngine.alignPhase`.
@MainActor
@Observable
final class DeckSyncCoordinator {
    private(set) var masterSlot: DeckState.Slot?
    private(set) var isLinked = false
    /// Perché l'aggancio è acceso ma non può funzionare, da scrivere sul deck che segue.
    private(set) var problem: String?

    @ObservationIgnored private let deckA: DeckState
    @ObservationIgnored private let deckB: DeckState
    @ObservationIgnored private var realignTask: Task<Void, Never>?

    init(deckA: DeckState, deckB: DeckState) {
        self.deckA = deckA
        self.deckB = deckB
        for deck in [deckA, deckB] {
            deck.onEvent = { [weak self, weak deck] event in
                guard let self, let deck else { return }
                self.handle(event, from: deck)
            }
        }
    }

    // MARK: - Per le viste

    func isMaster(_ deck: DeckState) -> Bool { masterSlot == deck.slot }

    /// Questo deck segue l'altro.
    func isFollowing(_ deck: DeckState) -> Bool {
        isLinked && masterSlot != nil && masterSlot != deck.slot
    }

    func problem(for deck: DeckState) -> String? {
        isFollowing(deck) ? problem : nil
    }

    // MARK: - Comandi

    /// Con i deck agganciati i ruoli si scambiano: chi seguiva comanda, e l'altro gli va dietro.
    func makeMaster(_ deck: DeckState) {
        guard deck.hasBeatgrid else { return }
        masterSlot = deck.slot
        matchTempo()
    }

    func toggleSync(_ deck: DeckState) {
        if isFollowing(deck) {
            unlink()
            return
        }
        guard deck.hasBeatgrid else { return }
        let other = other(than: deck)
        // Se questo è l'unico che suona, il tempo resta il suo e sarà l'altro a seguirlo: farlo
        // correre dietro a un disco fermo vorrebbe dire un cambio di velocità in piena traccia.
        // A meno che l'altro non sia stato scelto come master a mano, che allora è ciò che si vuole.
        let leadsAlone = deck.isPlaying && !other.isPlaying && !isMaster(other)
        masterSlot = leadsAlone ? deck.slot : other.slot
        isLinked = true
        matchTempo()
        alignNow()
    }

    // MARK: - Eventi dai deck

    private func handle(_ event: DeckState.Event, from deck: DeckState) {
        switch event {
        case .transportChanged:
            assignMaster(after: deck)
            if deck.isPlaying { alignNow() }

        case .pitchMovedByHand:
            if isFollowing(deck) { unlink() } else { matchTempo() }

        case .gridChanged:
            matchTempo()
            alignSoon()

        case .jumped:
            alignNow()

        case .scrubbed:
            // Trascinando la waveform arrivano decine di spostamenti al secondo: si mette in fase
            // dove il dito si ferma, non a ogni punto del percorso.
            alignSoon()
        }
    }

    /// Un deck fermo non può dare il tempo a uno che suona.
    private func assignMaster(after deck: DeckState) {
        let other = other(than: deck)
        if deck.isPlaying {
            guard !isMaster(deck), !(isMaster(other) && other.isPlaying) else { return }
            makeMaster(deck)
        } else if isMaster(deck), other.isPlaying {
            makeMaster(other)
        }
    }

    private func unlink() {
        isLinked = false
        problem = nil
        realignTask?.cancel()
    }

    // MARK: - Tempo e fase

    private func matchTempo() {
        let wasBlocked = problem != nil
        problem = nil
        // Finché il tempo era irraggiungibile le battute sono scivolate: tornando in corsa vanno
        // rimesse insieme.
        defer { if wasBlocked, problem == nil { alignSoon() } }
        guard let (follower, master) = linkedPair else { return }
        guard let trackBPM = follower.beatgrid?.bpm else {
            problem = "Sync: questo brano non ha una griglia"
            return
        }
        guard let masterBPM = master.effectiveBPM else {
            problem = "Sync: il master non ha una griglia"
            return
        }
        switch DeckSync.tempoMatch(
            trackBPM: trackBPM, masterBPM: masterBPM, rangePercent: DeckEngine.pitchRangePercent
        ) {
        case .pitch(let percent):
            follower.followPitch(percent)
        case .outOfRange(let required):
            problem = String(
                format: "Sync: servirebbe %+.1f%%, il piatto arriva a ±%.0f%%",
                locale: Locale(identifier: "it_IT"),
                required, DeckEngine.pitchRangePercent
            )
        case nil:
            break
        }
    }

    /// Mette in fase subito e ricontrolla poco dopo: il primo colpo arriva insieme al comando,
    /// quando il thread audio può non averlo ancora visto, e il secondo toglie quel che resta.
    private func alignNow() {
        align()
        alignSoon()
    }

    private func alignSoon() {
        realignTask?.cancel()
        guard linkedPair != nil else { return }
        realignTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled else { return }
            self?.align()
        }
    }

    private func align() {
        // Con il tempo fuori corsa le battute scivolerebbero via comunque, e durante una spinta la
        // fase la sta decidendo la mano.
        guard problem == nil, let (follower, master) = linkedPair,
              !follower.isBending, !master.isBending
        else { return }
        follower.alignPhase(to: master)
    }

    private var linkedPair: (follower: DeckState, master: DeckState)? {
        guard isLinked, let masterSlot else { return nil }
        return masterSlot == .a ? (deckB, deckA) : (deckA, deckB)
    }

    private func other(than deck: DeckState) -> DeckState {
        deck.slot == .a ? deckB : deckA
    }
}
