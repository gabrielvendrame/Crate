import DJKit
import Observation
import SwiftUI

/// Cosa c'è su un deck, dove si trova la testina e se sta suonando.
///
/// È il ponte fra la UI e `DeckEngine`: la vista osserva questa classe, il motore vive fuori dal
/// grafo di `@Observable` perché la sua posizione cambia a ogni buffer audio e non a ogni evento
/// di interfaccia.
///
/// **Due frequenze diverse per la stessa posizione.** `playheadSeconds` si aggiorna 20 volte al
/// secondo, ed è quella che alimenta timecode e overview: sono un testo e una riga su tutta la
/// traccia, dove un ventesimo di secondo non si vede. La waveform zoomata invece scorre a 60 fps
/// e legge la posizione **direttamente dal motore** tramite `livePositionProvider`, senza passare
/// da `@Observable`: ricostruire l'albero SwiftUI sessanta volte al secondo per far scorrere una
/// texture sarebbe lavoro buttato.
@MainActor
@Observable
final class DeckState: Identifiable {
    enum Slot: String, CaseIterable, Sendable {
        case a = "A"
        case b = "B"
    }

    nonisolated let slot: Slot
    nonisolated var id: String { slot.rawValue }

    /// Cosa è successo su questo deck che può interessare all'altro.
    ///
    /// Il deck non conosce il sync né sa se c'è un altro deck: racconta cosa è cambiato, e
    /// `DeckSyncCoordinator` decide se la cosa lo riguarda.
    enum Event {
        case transportChanged
        /// Il pitch l'ha mosso una mano, non il sync.
        case pitchMovedByHand
        /// Traccia o griglia diverse: cambiano sia il tempo sia dove cadono le battute.
        case gridChanged
        /// La testina è saltata altrove con un comando solo.
        case jumped
        /// La testina si sta spostando sotto il dito.
        case scrubbed
    }

    @ObservationIgnored var onEvent: ((Event) -> Void)?

    private(set) var track: Track? {
        didSet {
            guard track?.id != oldValue?.id || track?.beatgrid != oldValue?.beatgrid else { return }
            onEvent?(.gridChanged)
        }
    }
    private(set) var peaks: Peaks?
    private(set) var isLoading = false
    private(set) var loadError: String?
    /// Perché il deck non può suonare: audio mancante, illeggibile, o device non disponibile.
    private(set) var playbackError: String?
    private(set) var isPlaying = false {
        didSet { if isPlaying != oldValue { onEvent?(.transportChanged) } }
    }
    /// Copia osservabile del loop in corso: la fonte è `DeckEngine`, come per il cue.
    private(set) var loop: DeckLoop?
    /// Copia osservabile del cue di lavoro: la fonte è `DeckEngine`, qui serve perché le viste
    /// possano disegnarne il marker.
    private(set) var cueSeconds: Double = 0
    /// Tutti i cue point della traccia caricata, in ordine di posizione: hot cue e memory cue
    /// nella stessa lista, come stanno nel database.
    private(set) var cuePoints: [CuePoint] = []

    /// Il quantize è acceso. Lo ricopia `AppModel`: l'impostazione è una sola per tutta l'app e
    /// non appartiene al singolo deck, ma il deck deve poterla leggere senza conoscere il modello.
    var isQuantizeEnabled = true {
        didSet { applyQuantize() }
    }

    var quantizeResolution: QuantizeResolution = .beat {
        didSet { applyQuantize() }
    }

    var playheadSeconds: Double = 0
    /// Quanti secondi di brano stanno nella vista zoomata. Otto secondi sono circa sedici battute
    /// a 128 BPM: abbastanza per vedere arrivare un cambio, abbastanza stretto per puntare un cue.
    var visibleSeconds: Double = 8

    /// Di quante battute spostano i due tasti di salto.
    ///
    /// **Uno per deck, non uno solo per l'app**, al contrario del quantize: la taglia del salto si
    /// cambia di continuo e in relazione a cosa si sta facendo su *quel* deck — 32 per raggiungere
    /// il ritornello su A mentre su B si rifinisce di 8 — quindi due comandi distinti non sono un
    /// doppione, sono due cose diverse. Si ricorda fra un avvio e l'altro, con la lettera del deck
    /// nella chiave.
    var beatJumpSize: BeatJumpSize {
        didSet { UserDefaults.standard.set(beatJumpSize.rawValue, forKey: Self.jumpSizeKey(slot)) }
    }

    /// Quante battute dura il loop di questo deck. Per deck e ricordata, come `beatJumpSize` e per
    /// lo stesso motivo.
    private(set) var loopSize: LoopSize {
        didSet { UserDefaults.standard.set(loopSize.rawValue, forKey: Self.loopSizeKey(slot)) }
    }

    private nonisolated static func loopSizeKey(_ slot: Slot) -> String {
        "loopSize.\(slot.rawValue)"
    }

    private nonisolated static func jumpSizeKey(_ slot: Slot) -> String {
        "beatJump.\(slot.rawValue)"
    }

    /// Copie osservabili di ciò che vive nel motore. `DeckEngine` sta fuori da `@Observable`:
    /// senza queste, muovere un fader non farebbe ridisegnare niente — è lo stesso motivo per cui
    /// esiste `isAudioReady`.
    private var storedPitchPercent: Double = 0
    private var storedGain: Double = DeckEngine.defaultGain
    private(set) var isBending = false

    private var engine: DeckEngine?
    private var paths: LibraryPaths?
    private var repository: TrackRepository?
    private var ticker: Task<Void, Never>?
    private var gridSaveTask: Task<Void, Never>?

    /// Come segnalare all'app un errore che non riguarda la riproduzione — una scrittura di cue
    /// point che non è andata. Lo imposta `AppModel`, che lo mostra nell'avviso condiviso.
    var reportError: ((String) -> Void)?

    init(slot: Slot) {
        self.slot = slot
        // Sedici battute — quattro misure — è il salto con cui ci si sposta di una frase, quello
        // che serve più spesso; le altre taglie sono a un clic.
        beatJumpSize = (UserDefaults.standard.object(forKey: Self.jumpSizeKey(slot)) as? Int)
            .flatMap(BeatJumpSize.init(rawValue:)) ?? .sixteen
        // Una misura: il loop con cui si comincia, da stringere o allargare.
        loopSize = (UserDefaults.standard.object(forKey: Self.loopSizeKey(slot)) as? Int)
            .flatMap(LoopSize.init(rawValue:)) ?? .four
    }

    /// Libreria e database. Separato da `attach(engine:)` di proposito: se l'uscita audio non si
    /// configura il deck resta muto, ma waveform e cue point devono continuare a funzionare.
    func configure(paths: LibraryPaths, repository: TrackRepository) {
        self.paths = paths
        self.repository = repository
    }

    /// Collega il deck al suo nodo nel grafo audio.
    func attach(engine: DeckEngine) {
        self.engine = engine
        // Il motore nasce neutro: dove stanno i fader lo decide chi li disegna.
        engine.gain = storedGain
        engine.pitchPercent = storedPitchPercent
    }

    var durationSeconds: Double {
        if let peaks, peaks.durationSeconds > 0 { return peaks.durationSeconds }
        return track?.durationSeconds ?? 0
    }

    var hasWaveform: Bool { peaks != nil }

    /// Gli hot cue per slot da 1 a 8. Derivato, non memorizzato: la fonte è `cuePoints`, e
    /// l'indice unico su `(trackID, hotcueSlot)` garantisce che ce ne sia al massimo uno per slot.
    var hotCues: [Int: CuePoint] {
        Dictionary(
            cuePoints.compactMap { cue in cue.hotcueSlot.map { ($0, cue) } },
            uniquingKeysWith: { first, _ in first }
        )
    }

    /// La griglia della traccia caricata, `nil` finché il tempo non è stato rilevato o scritto a
    /// mano. Deriva dalla riga in tabella: non c'è una seconda copia da tenere allineata.
    var beatgrid: Beatgrid? { track?.beatgrid }

    var hasBeatgrid: Bool { beatgrid != nil }

    /// Aggancia un punto alla griglia, se il quantize è acceso.
    ///
    /// Fa lo stesso lavoro di `DeckEngine.quantized`, e il doppione è voluto: un cue si può
    /// mettere anche su un deck la cui traccia non si è potuta decodificare — la waveform c'è
    /// comunque, e il punto si vede — e in quel caso il motore non ha né durata né griglia da cui
    /// partire.
    func quantized(_ seconds: Double) -> Double {
        guard isQuantizeEnabled, let beatgrid else { return seconds }
        let snapped = beatgrid.snap(seconds, resolution: quantizeResolution)
        return min(max(0, snapped), max(0, durationSeconds))
    }

    /// Passa al motore la griglia a cui agganciare il cue di lavoro. Da richiamare ogni volta che
    /// cambia una delle tre cose che la determinano: traccia, griglia, impostazione del quantize.
    private func applyQuantize() {
        engine?.quantizeGrid = isQuantizeEnabled ? beatgrid : nil
        engine?.quantizeResolution = quantizeResolution
    }

    /// Cosa segnare sulle waveform.
    ///
    /// Il cue di lavoro va **per ultimo**: nel fragment shader i marker si disegnano nell'ordine
    /// in cui arrivano, quindi l'ultimo vince dove due cadono nello stesso pixel, e fra tutti è
    /// lui quello che si sposta e che serve vedere.
    var cueMarkers: [CueMarker] {
        var markers = cuePoints.map(CueMarker.init(cuePoint:))
        if isAudioReady {
            markers.append(.working(atSeconds: cueSeconds))
        }
        return markers
    }

    /// L'audio è in RAM e il motore è pronto a suonare.
    ///
    /// È una **copia osservabile** di `DeckEngine.hasTrack`, e la distinzione non è teorica:
    /// `DeckEngine` vive fuori da `@Observable`, quindi finire la decodifica non cambia niente
    /// che SwiftUI stia osservando. Leggendo il motore direttamente, il tasto play restava
    /// disabilitato fino al primo tocco di qualcos'altro — segnalato da Gabriel il 2026-09-04.
    /// Ogni stato del motore che serve a una vista va ricopiato qui.
    private(set) var isAudioReady = false

    var canPlay: Bool { isAudioReady }

    /// La testina è sul cue, quindi il prossimo colpo di CUE è un'anteprima e non uno
    /// spostamento. Il confronto usa `playheadSeconds` — la copia osservabile — perché è ciò che
    /// fa riaccendere la spia del tasto quando la testina ci torna sopra.
    var isAtCue: Bool {
        canPlay && abs(playheadSeconds - cueSeconds) < DeckEngine.cueTolerance
    }

    /// Sonda della posizione per il renderer Metal: leggibile da qualsiasi thread, costa due
    /// letture atomiche. `nil` quando non c'è audio caricato, così la waveform continua a seguire
    /// il trascinamento anche se la traccia non si è potuta decodificare.
    /// La posizione in questo istante, non quella dell'ultimo aggiornamento a 20 Hz: è quella su
    /// cui va piazzato un cue, altrimenti il punto cade fino a 50 ms più indietro di dov'era la
    /// testina quando si è premuto.
    var exactPlayheadSeconds: Double {
        guard isAudioReady, let engine else { return playheadSeconds }
        return engine.positionSeconds
    }

    var livePositionProvider: (@Sendable () -> Double)? {
        guard isAudioReady, let engine else { return nil }
        return { engine.positionSeconds }
    }

    // MARK: - Caricamento

    func load(track: Track, analyzer: TrackAnalyzer?) async {
        stopTicker()
        // Una griglia ancora da scrivere appartiene alla traccia di prima. Il task **non si
        // annulla**: ha già in mano il suo identificativo, quindi la scrittura arriva a
        // destinazione; si lascia solo andare, perché da qui in poi il campo serve alla nuova.
        gridSaveTask = nil
        engine?.unload()
        // Fermo **prima** di cambiare traccia: finché risulta in play questo deck può essere il
        // master, e il tempo del pezzo nuovo trascinerebbe quello che sta suonando di là.
        isPlaying = false
        self.track = track
        peaks = nil
        playheadSeconds = 0
        loadError = nil
        playbackError = nil
        cueSeconds = 0
        loop = nil
        isAudioReady = false
        cuePoints = []
        isBending = false

        isLoading = true
        defer { isLoading = false }

        // I cue point per primi: sono una lettura da SQLite, quindi i pad si accendono subito
        // mentre waveform e audio arrivano dopo.
        await loadCues(trackID: track.id)

        // Prima la waveform: si vede subito, ed è quella che serve per decidere dove attaccare.
        if let analyzer {
            do {
                peaks = try await analyzer.loadPeaks(for: track)
                if peaks == nil { loadError = "Waveform non ancora calcolata." }
            } catch {
                loadError = Self.describe(error)
            }
        }

        await loadAudio(track: track)
    }

    /// Decodifica la traccia intera in RAM e la passa al motore.
    ///
    /// Fuori dal main actor: sono un paio di centinaia di MB e circa 0,3 s di CPU per un brano di
    /// sei minuti — sul main si vedrebbe come una finestra che si blocca.
    private func loadAudio(track: Track) async {
        guard let engine else { return }
        guard let filename = track.audioFilename, let paths else {
            playbackError = "Nessun file audio: la traccia va riscaricata."
            return
        }

        let url = paths.audioURL(filename: filename)
        do {
            let audio = try await Task.detached(priority: .userInitiated) {
                try AudioDecoder.decode(url: url)
            }.value
            // Nel frattempo l'utente può aver caricato un'altra traccia su questo deck.
            guard self.track?.id == track.id else { return }
            engine.load(audio)
            cueSeconds = engine.cueSeconds
            isAudioReady = true
            // Dopo `load`, che azzera la griglia insieme al resto.
            applyQuantize()
        } catch {
            playbackError = Self.describe(error)
        }
    }

    /// Ricarica la cache dopo un ricalcolo, tenendo ferma la posizione.
    func reloadPeaks(track: Track, analyzer: TrackAnalyzer?) async {
        guard self.track?.id == track.id, let analyzer else { return }
        self.track = track
        applyQuantize()
        loadError = nil
        peaks = try? await analyzer.loadPeaks(for: track)
    }

    /// Rimette in pari la copia della traccia dopo una scrittura fatta altrove — un titolo
    /// corretto nell'ispettore, un BPM rilevato da un'analisi in coda.
    ///
    /// Senza, il deck continuerebbe a mostrare i metadati di quando la traccia è stata caricata e
    /// a quantizzare su una griglia vecchia. La chiama `AppModel` dall'osservazione della libreria.
    func refreshTrack(from tracks: [Track]) {
        guard let current = track,
              let updated = tracks.first(where: { $0.id == current.id }),
              updated != current
        else { return }
        track = updated
        applyQuantize()
    }

    func clear() {
        stopTicker()
        engine?.unload()
        isPlaying = false
        track = nil
        peaks = nil
        playheadSeconds = 0
        loadError = nil
        playbackError = nil
        cueSeconds = 0
        loop = nil
        isAudioReady = false
        cuePoints = []
        isBending = false
    }

    // MARK: - Trasporto

    func togglePlay() {
        guard let engine, engine.hasTrack else { return }
        engine.togglePlay()
        syncAfterTransport()
    }

    /// I tre comportamenti del tasto stanno in `DeckEngine.pressCue`: qui si ricopia solo ciò che
    /// il motore ha deciso.
    func pressCue() {
        guard let engine, engine.hasTrack else { return }
        engine.pressCue()
        syncAfterTransport()
    }

    func releaseCue() {
        guard let engine, engine.hasTrack else { return }
        engine.releaseCue()
        syncAfterTransport()
    }

    // MARK: - Pitch, gain, nudge

    /// Posizione del fader di pitch, in percento. Il varispeed lega velocità e tonalità: alzando
    /// il pitch sale anche la nota, come sul piatto.
    var pitchPercent: Double {
        get { storedPitchPercent }
        set {
            followPitch(newValue)
            onEvent?(.pitchMovedByHand)
        }
    }

    /// Lo stesso fader mosso dal sync: si vede andare al suo posto, ma non conta come una mano che
    /// riprende il comando.
    func followPitch(_ percent: Double) {
        let range = DeckEngine.pitchRangePercent
        storedPitchPercent = min(max(-range, percent), range)
        engine?.pitchPercent = storedPitchPercent
    }

    /// Porta le battute di questo deck su quelle del master.
    func alignPhase(to master: DeckState) {
        guard let engine, let grid = beatgrid,
              let masterEngine = master.engine, let masterGrid = master.beatgrid
        else { return }
        engine.alignPhase(grid: grid, to: masterEngine, masterGrid: masterGrid)
    }

    var gain: Double {
        get { storedGain }
        set {
            storedGain = min(max(0, newValue), 1)
            engine?.gain = storedGain
        }
    }

    /// Il BPM che si sentirebbe adesso, cioè quello della traccia corretto dal fader. `nil`
    /// finché l'analisi del tempo non c'è (arriva in M6).
    ///
    /// La spinta momentanea **non** entra nel conto: farebbe ballare il numero proprio mentre si
    /// sta cercando di leggerlo, e quello che serve sapere è dove si è messo il fader.
    var effectiveBPM: Double? {
        guard let bpm = track?.bpm, bpm > 0 else { return nil }
        return bpm * (1 + storedPitchPercent / 100)
    }

    /// Di quanto si sposta il pitch con un colpo dei pulsantini `−` e `+`.
    ///
    /// Cinque centesimi di percento: a 128 BPM sono 0,064 BPM, cioè lo scarto che si sente come
    /// una fase che scivola piano e non come un cambio di velocità. È la rifinitura che si fa
    /// **dopo** aver messo il fader a occhio, e che con un fader lungo 200 punti non si otterrebbe
    /// — un punto di corsa vale già 0,08%.
    static let pitchStepPercent = 0.05
    /// Con ⇧ il passo si fa dieci volte più grosso, come sui campi numerici di macOS.
    static let pitchCoarseStepPercent = 0.5

    /// Sposta il pitch di un passo fine, senza toccare la spinta momentanea.
    func stepPitch(up: Bool, coarse: Bool) {
        let step = coarse ? Self.pitchCoarseStepPercent : Self.pitchStepPercent
        pitchPercent += up ? step : -step
    }

    /// Un colpetto: sposta la testina di un passo esatto.
    func nudge(forward: Bool) {
        guard let engine, engine.hasTrack else { return }
        engine.nudge(bySeconds: forward ? DeckEngine.nudgeSeconds : -DeckEngine.nudgeSeconds)
        playheadSeconds = engine.positionSeconds
    }

    /// Spinta: accelera o rallenta finché il tasto resta premuto, senza toccare il fader.
    ///
    /// **Parte alla pressione, non dopo una soglia.** Prima si aspettava un quarto di secondo per
    /// distinguere il colpetto dalla spinta, e tenendo premuto si sentiva il ritardo — segnalato
    /// da Gabriel il 2026-09-06: una spinta che arriva in ritardo è inservibile, perché la si dà
    /// guardando le due waveform e si corregge a orecchio mentre dura.
    func startBend(forward: Bool) {
        guard let engine, engine.hasTrack else { return }
        engine.setBend(forward ? DeckEngine.bendRangePercent : -DeckEngine.bendRangePercent)
        isBending = true
    }

    /// Chiude la spinta e, se è stata troppo breve per spostare quanto sposta un colpetto,
    /// **completa la differenza**.
    ///
    /// È così che i due gesti convivono senza una soglia da spiegare: la spinta parte sempre
    /// subito, e il colpetto diventa il minimo garantito. Il conto è esatto — a ±3% la spinta
    /// sposta 30 ms ogni secondo, quindi dopo un terzo di secondo ha già spostato i 10 ms del
    /// colpetto e non c'è più niente da aggiungere. Prima di quel punto si aggiunge solo il
    /// pezzo che manca, così un tocco veloce vale un colpetto esatto e non uno e mezzo.
    ///
    /// **In pausa la spinta non sposta niente** — cambia la velocità di una testina ferma — e
    /// allora il colpetto vale pieno.
    func endBend(forward: Bool, heldFor seconds: Double = 0) {
        engine?.clearBend()
        isBending = false
        guard let engine, engine.hasTrack else { return }
        let drift = isPlaying ? max(0, seconds) * DeckEngine.bendRangePercent / 100 : 0
        let remaining = DeckEngine.nudgeSeconds - drift
        guard remaining > 0 else { return }
        engine.nudge(bySeconds: forward ? remaining : -remaining)
        playheadSeconds = engine.positionSeconds
    }

    // MARK: - Hot cue

    /// Il pad di uno slot.
    ///
    /// **Pad pieno**: porta la testina lì e fa suonare, sia che il deck stesse suonando sia che
    /// fosse in pausa — è il comportamento del CDJ, dove il pad serve ad ascoltare quel punto.
    /// Diverso dal tasto CUE, che in pausa sul cue suona solo finché lo si tiene premuto.
    ///
    /// **Pad vuoto**: memorizza il punto in cui si è adesso — agganciato alla battuta se il
    /// quantize è acceso — col colore dello slot.
    func pressHotCue(slot: Int) {
        guard track != nil else { return }

        if let cue = hotCues[slot] {
            // Anche il salto passa dalla griglia: un cue piazzato a mano prima che ci fosse la
            // beatgrid — o con il quantize spento — atterra comunque in battuta, che è il caso
            // che conta quando si salta con l'altro deck che gira.
            seek(toSeconds: quantized(cue.positionSeconds))
            engine?.play()
            syncAfterTransport()
            onEvent?(.jumped)
        } else {
            setHotCue(slot: slot, atSeconds: exactPlayheadSeconds)
        }
    }

    func deleteHotCue(slot: Int) {
        guard let repository, let cue = hotCues[slot] else { return }
        remove(cueID: cue.id)
        Task {
            do {
                try await repository.deleteCuePoint(id: cue.id)
            } catch {
                reportError?("Non ho potuto cancellare l'hot cue: \(Self.describe(error))")
                await loadCues(trackID: cue.trackID)
            }
        }
    }

    /// Salva nome e nota di un hot cue già esistente.
    func update(cue: CuePoint) {
        guard let repository else { return }
        upsert(cue)
        Task {
            do {
                try await repository.save(cue)
            } catch {
                reportError?("Non ho potuto salvare la nota: \(Self.describe(error))")
                await loadCues(trackID: cue.trackID)
            }
        }
    }

    private func setHotCue(slot: Int, atSeconds seconds: Double) {
        guard let repository, let track else { return }
        let cue = CuePoint(
            trackID: track.id,
            positionSeconds: quantized(min(max(0, seconds), max(0, durationSeconds))),
            colorIndex: slot - 1,
            hotcueSlot: slot
        )
        // Aggiornamento ottimistico: il pad si accende sotto il dito, la scrittura segue.
        upsert(cue)
        Task {
            do {
                try await repository.assignHotCue(cue, toSlot: slot)
            } catch {
                reportError?("Non ho potuto salvare l'hot cue: \(Self.describe(error))")
                await loadCues(trackID: track.id)
            }
        }
    }

    /// Rilegge i cue point dal database. Serve al caricamento e a rimettere in pari lo stato
    /// dopo una scrittura fallita.
    ///
    /// Non c'è `ValueObservation` qui, a differenza delle liste di `AppModel`: il deck è l'unico
    /// che scrive i propri cue. L'unico caso che resta scoperto è la stessa traccia caricata sui
    /// due deck, dove i pad dell'altro restano indietro fino al ricaricamento — e servirà
    /// un'osservazione quando l'ispettore permetterà di modificare i cue da fuori.
    private func loadCues(trackID: String) async {
        guard let repository else { return }
        do {
            let cues = try await repository.cuePoints(trackID: trackID)
            guard track?.id == trackID else { return }
            cuePoints = cues
        } catch {
            reportError?("Non ho potuto leggere i cue point: \(Self.describe(error))")
        }
    }

    /// Inserisce o sostituisce un cue point, tenendo la lista in ordine di posizione.
    ///
    /// Se il cue occupa uno slot già preso, il vecchio occupante **diventa un memory cue** invece
    /// di sparire: è quello che fa `TrackRepository.assignHotCue` nel database, e le due copie
    /// devono raccontare la stessa cosa.
    private func upsert(_ cue: CuePoint) {
        if let slot = cue.hotcueSlot {
            for index in cuePoints.indices
            where cuePoints[index].hotcueSlot == slot && cuePoints[index].id != cue.id {
                cuePoints[index].hotcueSlot = nil
            }
        }
        if let index = cuePoints.firstIndex(where: { $0.id == cue.id }) {
            cuePoints[index] = cue
        } else {
            cuePoints.append(cue)
        }
        cuePoints.sort { $0.positionSeconds < $1.positionSeconds }
    }

    private func remove(cueID: String) {
        cuePoints.removeAll { $0.id == cueID }
    }

    // MARK: - Griglia

    /// Corsa del BPM scritto a mano.
    ///
    /// **Più larga di quella in cui cerca il rilevamento automatico** (70–200), e non per
    /// distrazione: ÷2 su un pezzo a 128 deve poter dare 64. L'analisi si tiene stretta perché
    /// allargarsi le farebbe solo prendere più ottave per l'altra; qui invece chi scrive il numero
    /// sa cosa sta ascoltando.
    static let bpmRange = 40.0...250.0

    /// Sostituisce la griglia della traccia caricata e la scrive in tabella.
    ///
    /// `nil` la toglie: è il modo di dire che il pezzo non ha un tempo utile — un parlato, un
    /// field recording — senza lasciare in tabella un numero che il quantize prenderebbe per buono.
    func setBeatgrid(_ grid: Beatgrid?) {
        guard let current = track, let repository else { return }
        var updated = current
        updated.bpm = grid?.bpm
        updated.beatgridOffsetSeconds = grid?.offsetSeconds
        // Aggiornamento ottimistico come per gli hot cue: la griglia si sposta sotto il dito, la
        // scrittura segue.
        track = updated
        applyQuantize()
        // Un loop in corso è lungo un certo numero di battute, e le battute sono appena cambiate.
        if loop != nil {
            if grid == nil { exitLoop() } else { setLoopSize(loopSize) }
        }

        // **Scrittura ritardata**, come i campi dell'ispettore. Trascinando la griglia sulla
        // waveform arrivano decine di aggiornamenti al secondo: una transazione per ciascuno
        // vorrebbe dire centinaia di scritture su SQLite per un gesto solo, e ogni scrittura fa
        // ripartire l'osservazione della libreria. Quello che conta è dove il dito si ferma.
        let trackID = updated.id
        gridSaveTask?.cancel()
        gridSaveTask = Task {
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            do {
                try await repository.updateBeatgrid(
                    trackID: trackID,
                    bpm: grid?.bpm,
                    beatgridOffsetSeconds: grid?.offsetSeconds
                )
            } catch {
                reportError?("Non ho potuto salvare la griglia: \(Self.describe(error))")
            }
        }
    }

    /// Cambia il BPM lasciando il downbeat dov'è.
    func setBPM(_ bpm: Double) {
        let clamped = min(max(Self.bpmRange.lowerBound, bpm), Self.bpmRange.upperBound)
        guard let grid = beatgrid else {
            setBeatgrid(Beatgrid(bpm: clamped, offsetSeconds: 0))
            return
        }
        setBeatgrid(grid.withBPM(clamped))
    }

    /// Dimezza o raddoppia il tempo: è la correzione dell'errore di ottava, quello che il
    /// rilevamento automatico sbaglia più spesso e che l'orecchio riconosce in un secondo.
    ///
    /// Il downbeat resta dov'è, perché in entrambi i casi continua a cadere su una battuta.
    func scaleBPM(by factor: Double) {
        guard let grid = beatgrid else { return }
        setBPM(grid.bpm * factor)
    }

    /// Porta il primo downbeat sulla testina: è il gesto per rimettere in fase una griglia il cui
    /// BPM è giusto ma che parte mezza battuta più in là.
    func alignDownbeatToPlayhead() {
        guard let grid = beatgrid else { return }
        setBeatgrid(grid.alignedDownbeat(toSeconds: exactPlayheadSeconds))
    }

    /// Sposta la griglia intera, senza toccare il BPM.
    func shiftGrid(bySeconds delta: Double) {
        guard let grid = beatgrid else { return }
        setBeatgrid(grid.shifted(bySeconds: delta))
    }

    /// Di quanto sposta la griglia un colpo delle frecce nell'editor: un millesimo di secondo per
    /// clic, un centesimo tenendo ⇧. Sono i due ordini di grandezza che servono — rifinire un
    /// downbeat già quasi giusto, e recuperare uno scarto che si vede a occhio sulla waveform.
    static let gridNudgeSeconds = 0.001
    static let gridCoarseNudgeSeconds = 0.01

    // MARK: - Posizione

    func seek(toSeconds seconds: Double) {
        let clamped = min(max(0, seconds), max(0, durationSeconds))
        playheadSeconds = clamped
        engine?.seek(toSeconds: clamped)
        // Uscendo dal loop il motore lo spegne: qui si ricopia, o resterebbe disegnato.
        loop = engine?.loop
        onEvent?(.scrubbed)
    }

    /// Il salto di battute ha senso solo con una griglia: senza, «otto battute» non vuol dire
    /// niente. I comandi si disabilitano, come i pad senza traccia — non falliscono in silenzio.
    var canBeatJump: Bool { hasBeatgrid }

    /// Sposta la testina di `beats` battute, in avanti o all'indietro.
    ///
    /// **Passa dalla griglia** anche a quantize acceso a metà lavoro: è ciò che impedisce alla
    /// testina di scivolare fuori battuta dopo due salti, ed è la stessa scelta fatta per il salto
    /// a un hot cue. Il punto d'arrivo si ferma agli estremi della traccia, come ogni altro seek:
    /// saltare oltre la fine porta in fondo, non ferma il comando.
    func jump(beats: Int) {
        guard let beatgrid else { return }
        seek(
            toSeconds: beatgrid.seconds(
                afterJumping: beats,
                fromSeconds: exactPlayheadSeconds,
                snappingTo: isQuantizeEnabled ? quantizeResolution : nil
            )
        )
        onEvent?(.jumped)
    }

    /// Un colpo dei due tasti di salto, della taglia scelta per questo deck.
    func jump(forward: Bool) {
        jump(beats: forward ? beatJumpSize.beats : -beatJumpSize.beats)
    }

    // MARK: - Loop

    /// Come il salto: «quattro battute» senza griglia non vuol dire niente. E serve l'audio, perché
    /// il loop lo fa il motore.
    var canLoop: Bool { hasBeatgrid && isAudioReady }

    /// Accende un loop della taglia scelta da dove si è, o spegne quello in corso.
    ///
    /// L'inizio si aggancia alla griglia se il quantize è acceso, come i cue; la lunghezza è un
    /// numero intero di battute in ogni caso.
    func toggleLoop() {
        guard let engine, canLoop, let beatgrid else { return }
        if engine.loop != nil {
            exitLoop()
            return
        }
        // Verso la fine del brano la taglia scelta può non starci: si scende alla più lunga che ci
        // sta, invece di premere un tasto che non fa niente.
        var size: LoopSize? = loopSize
        while let candidate = size {
            let wanted = beatgrid.loop(
                of: candidate,
                fromSeconds: exactPlayheadSeconds,
                snappingTo: isQuantizeEnabled ? quantizeResolution : nil
            )
            if let wanted, engine.setLoop(wanted) {
                loop = wanted
                if candidate != loopSize { loopSize = candidate }
                return
            }
            size = candidate.halved
        }
    }

    private func exitLoop() {
        engine?.setLoop(nil)
        loop = nil
    }

    /// Cambia la taglia. Con un loop in corso lo ridimensiona al volo tenendo fermo l'inizio: è il
    /// gesto di stringere da 4 a 2 a 1 prima del cambio.
    func setLoopSize(_ size: LoopSize) {
        guard let engine, let current = engine.loop, let beatgrid else {
            loopSize = size
            return
        }
        let resized = DeckLoop(
            startSeconds: current.startSeconds,
            lengthSeconds: Double(size.beats) * beatgrid.beatDuration
        )
        // Allungandolo oltre la fine del brano non ci sta: resta com'è, taglia compresa.
        guard let resized, engine.setLoop(resized) else { return }
        loopSize = size
        loop = resized
        playheadSeconds = engine.positionSeconds
    }

    func resizeLoop(longer: Bool) {
        guard let size = longer ? loopSize.doubled : loopSize.halved else { return }
        setLoopSize(size)
    }

    func zoom(byFactor factor: Double) {
        visibleSeconds = min(64, max(1, visibleSeconds / factor))
    }

    // MARK: - Sincronizzazione con il motore

    /// Ricopia la posizione dal motore 20 volte al secondo mentre suona, e si spegne da sé
    /// quando il thread audio si ferma — cosa che decide lui, alla fine della traccia.
    private func startTicker() {
        guard ticker == nil else { return }
        ticker = Task { @MainActor [weak self] in
            while let self, self.isPlaying {
                self.syncFromEngine()
                try? await Task.sleep(for: .milliseconds(50))
            }
            self?.ticker = nil
        }
    }

    private func stopTicker() {
        ticker?.cancel()
        ticker = nil
    }

    /// Riallinea lo stato osservabile dopo un comando di trasporto. Serve perché il motore vive
    /// fuori da `@Observable`: se qualcosa non si aggiorna nella fascia del deck, è quasi sempre
    /// una chiamata al motore senza questa riga dietro.
    private func syncAfterTransport() {
        // Senza audio caricato `positionSeconds` vale 0: ricopiarlo cancellerebbe la posizione
        // raggiunta trascinando la waveform di una traccia con i soli peaks.
        guard let engine, engine.hasTrack else { return }
        isPlaying = engine.isPlaying
        playheadSeconds = engine.positionSeconds
        cueSeconds = engine.cueSeconds
        loop = engine.loop
        isAudioReady = engine.hasTrack
        playbackError = engine.lastError
        if isPlaying { startTicker() }
    }

    private func syncFromEngine() {
        guard let engine else { return }
        playheadSeconds = engine.positionSeconds
        if !engine.isPlaying { isPlaying = false }
    }

    private static func describe(_ error: Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    }
}
