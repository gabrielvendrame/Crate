import AppKit
import Foundation
import GRDB
import Observation
import DJKit

/// Cosa è selezionato nella barra laterale.
enum SidebarSelection: Hashable {
    case library
    case playlist(String)
    /// Un tag scelto nella barra laterale: mostra la libreria vista da lì.
    case tag(String)
}

/// Stato condiviso dell'applicazione: database aperto, repository, coda di import e le liste che
/// alimentano la UI.
///
/// Le liste si aggiornano da sole tramite `ValueObservation`: nessuna vista deve ricaricare a mano
/// dopo una scrittura.
@MainActor
@Observable
final class AppModel {
    /// **L'unica istanza, raggiunta direttamente dalle viste invece che dall'`environment`.**
    ///
    /// Non è una scorciatoia: `@Environment(AppModel.self)` in questa app **fa cadere il
    /// processo**, e per un motivo strutturale. Su macOS diversi pezzi di interfaccia vivono in
    /// una `NSHostingView` propria — la toolbar, l'ispettore, i fogli, i popover — e quando uno di
    /// quei pezzi scrive nel modello, SwiftUI rivaluta il `body` del proprietario **dentro
    /// l'hosting view secondaria**, dove l'ambiente iniettato alla radice della scena non c'è.
    /// Il property wrapper allora chiama `fatalError`, e non c'è modo di intercettarlo.
    ///
    /// Misurato: bastava scrivere un carattere nel campo di ricerca in toolbar. Reiniettare
    /// `.environment(model)` sui contenuti ospitati copre un caso alla volta e ne lascia scoperti
    /// altri — è la toppa che era già stata messa all'ispettore il 2026-09-04, e che qui non
    /// bastava più. Con un riferimento diretto il problema non esiste: l'osservazione di
    /// `@Observable` funziona sulla **lettura della proprietà**, non su come si è ottenuto
    /// l'oggetto, quindi le viste continuano ad aggiornarsi come prima.
    ///
    /// Il prezzo è che il modello non è più sostituibile per una preview o un test di interfaccia.
    /// In questo progetto non è un prezzo: i test coprono la logica in `DJKit`, e di preview non
    /// ce ne sono.
    static let shared = AppModel()

    private(set) var paths: LibraryPaths?
    private(set) var database: AppDatabase?
    private(set) var tracks: TrackRepository?
    private(set) var playlists: PlaylistRepository?
    private(set) var tags: TagRepository?
    private(set) var importQueue: ImportQueue?
    private(set) var analyzer: TrackAnalyzer?
    private(set) var toolLocator: ToolLocator?
    private(set) var discogsToken: DiscogsToken?
    /// Il grafo audio. `nil` solo se l'uscita non si è potuta configurare: in quel caso la
    /// libreria resta usabile e sono i deck a restare muti.
    private(set) var audioGraph: AudioGraph?

    /// I due deck, impilati in fondo alla finestra: A sopra, B sotto.
    let deckA = DeckState(slot: .a)
    let deckB = DeckState(slot: .b)

    /// Chi comanda il tempo fra i due, e se l'altro lo segue.
    let sync: DeckSyncCoordinator

    /// Il deck su cui agiscono i tasti `1`–`8`. Due deck e una tastiera sola: senza un deck
    /// "attivo" le scorciatoie non saprebbero a chi parlare. Cambia caricando una traccia o
    /// toccando un controllo di quel deck, e si vede dalla barra accesa sul suo bordo.
    private(set) var focusedDeckSlot: DeckState.Slot = .a

    private var keyMonitor: DeckKeyMonitor?

    /// Altezza della fascia dei deck, decisa trascinando la maniglia e ricordata fra un avvio e
    /// l'altro. È un numero nostro e non una divisione calcolata da `VSplitView`, che cambiando
    /// vista la rifaceva a modo suo.
    /// L'altezza della fascia dei deck. È **esattamente** quella che la fascia riceve: la
    /// maniglia la scrive, e nient'altro la corregge dietro le quinte.
    var deckBarHeight: Double {
        get { storedDeckBarHeight }
        set {
            storedDeckBarHeight = min(max(deckLayout.minimumBarHeight, newValue), 900)
            UserDefaults.standard.set(storedDeckBarHeight, forKey: "deckBarHeight")
        }
    }

    /// La fascia dice quanto spazio ha davvero occupato, e se ha dovuto debordare la si allarga.
    ///
    /// **Solo verso l'alto, e solo quando deborda.** Il contenuto della fascia non si comprime:
    /// proponendogli meno spazio di quanto gli serve, esce dalla cornice invece di stringersi.
    /// Quindi una misura più grande della cornice è il suo minimo vero, e va portata nella
    /// cornice; una misura uguale alla cornice non dice niente di nuovo — è la fascia che riempie
    /// lo spazio che le è stato dato.
    ///
    /// Distinguere i due casi è tutto il punto. Tenendo un "pavimento" aggiornato **anche** nel
    /// secondo caso, ogni allargamento lo alzava e la fascia non tornava più piccola: era il
    /// difetto per cui il ridimensionamento sembrava non funzionare più. Così invece il minimo si
    /// riscopre da solo ogni volta che si prova a stringere, e non resta appeso alla
    /// configurazione di prima — deck pieni o vuoti, impilati o affiancati.
    func noteDeckBarContentHeight(_ height: Double) {
        guard height > storedDeckBarHeight + 0.5 else { return }
        deckBarHeight = height
    }

    private var storedDeckBarHeight: Double =
        UserDefaults.standard.object(forKey: "deckBarHeight") as? Double ?? 400

    /// Come stanno i due deck nella fascia.
    ///
    /// **L'impilata resta il predefinito**, e non è una preferenza estetica: affiancandoli ogni
    /// waveform ha metà larghezza, cioè metà della risoluzione temporale che serve proprio per
    /// decidere dove attaccare. L'alternativa esiste perché l'ha chiesta Gabriel il 2026-09-04,
    /// non perché sia equivalente. Le waveform restano orizzontali in tutti e due i casi.
    enum DeckLayout: String, CaseIterable {
        case stacked
        case sideBySide

        var label: String {
            switch self {
            case .stacked: "Impilati"
            case .sideBySide: "Affiancati"
            }
        }

        /// L'altezza sotto la quale il contenuto della fascia non entra più, **misurata**.
        ///
        /// Non stimata: con la fascia messa a un'altezza volutamente troppo bassa, il contenuto
        /// deborda e riporta quanto gli serve — **348 impilati** (due deck da 156 più il mixer) e
        /// **209 affiancati**, rimisurati il 2026-09-05 dopo i tasti di salto, che affiancati
        /// stanno su una riga propria e l'hanno alzata di sei punti. Per rimisurarli basta
        /// scrivere un'altezza piccola in preferenze e leggere a quale valore l'app la corregge
        /// da sé al primo disegno.
        ///
        /// Il numero serve a far **fermare il trascinamento** dove ha senso, subito e senza
        /// scatti. Se un giorno diventa sbagliato — una riga in più in un deck — non taglia
        /// niente: `noteDeckBarContentHeight` se ne accorge e alza la fascia. È una rete, non
        /// l'unica difesa.
        var minimumBarHeight: Double {
            switch self {
            case .stacked: 348
            case .sideBySide: 209
            }
        }
    }

    var deckLayout: DeckLayout {
        get { storedDeckLayout }
        set {
            storedDeckLayout = newValue
            UserDefaults.standard.set(newValue.rawValue, forKey: "deckLayout")
        }
    }

    private var storedDeckLayout: DeckLayout =
        UserDefaults.standard.string(forKey: "deckLayout")
            .flatMap(DeckLayout.init(rawValue:)) ?? .stacked

    func toggleDeckLayout() {
        deckLayout = deckLayout == .stacked ? .sideBySide : .stacked
    }

    /// Posizione del crossfader: 0 tutto sul deck A, 1 tutto sul B, 0,5 entrambi.
    ///
    /// Copia osservabile di `AudioGraph.crossfader`, che vive fuori da `@Observable`. Il fermo al
    /// centro sta qui e non nella vista: vale per qualunque cosa lo muova.
    var crossfader: Double {
        get { storedCrossfader }
        set {
            let clamped = min(max(0, newValue), 1)
            storedCrossfader = abs(clamped - 0.5) < 0.03 ? 0.5 : clamped
            audioGraph?.crossfader = storedCrossfader
        }
    }

    private var storedCrossfader: Double = 0.5

    /// Il quantize: acceso, i cue si agganciano alla battuta più vicina della griglia.
    ///
    /// **Uno solo per tutta l'app, non uno per deck.** Sui CDJ è per lettore, ma lì si sta
    /// suonando davanti a un pubblico e capita di volerlo spento solo di là; qui si prepara, e due
    /// interruttori identici a due centimetri di distanza sarebbero solo un modo di non ricordare
    /// più quale dei due si è toccato.
    var isQuantizeEnabled: Bool {
        get { storedQuantizeEnabled }
        set {
            storedQuantizeEnabled = newValue
            UserDefaults.standard.set(newValue, forKey: "quantizeEnabled")
            applyQuantizeToDecks()
        }
    }

    var quantizeResolution: QuantizeResolution {
        get { storedQuantizeResolution }
        set {
            storedQuantizeResolution = newValue
            UserDefaults.standard.set(newValue.rawValue, forKey: "quantizeResolution")
            applyQuantizeToDecks()
        }
    }

    private var storedQuantizeEnabled: Bool =
        UserDefaults.standard.object(forKey: "quantizeEnabled") as? Bool ?? true

    private var storedQuantizeResolution: QuantizeResolution =
        (UserDefaults.standard.string(forKey: "quantizeResolution"))
            .flatMap(QuantizeResolution.init(rawValue:)) ?? .beat

    private func applyQuantizeToDecks() {
        for deck in [deckA, deckB] {
            deck.isQuantizeEnabled = storedQuantizeEnabled
            deck.quantizeResolution = storedQuantizeResolution
        }
    }

    /// Se l'apertura della libreria fallisce lo diciamo, invece di mostrare un'app vuota e muta.
    private(set) var startupError: String?
    /// Errori recuperabili durante l'uso (foto illeggibile, salvataggio fallito).
    var transientError: String?

    var trackList: [Track] = []
    /// Ricerca e sottoinsieme scelti nella libreria. Il testo lo scrive `.searchable`, il
    /// sottoinsieme il menu del filtro.
    var libraryFilter = LibraryFilter()
    var playlistList: [Playlist] = []
    /// I tag esistenti, in ordine di `position`.
    var tagList: [Tag] = []
    /// Quali tag porta ogni traccia. Una mappa sola e non una lista per traccia: la tabella la
    /// interroga mentre disegna, e il filtro per tag la usa a ogni battuta di ricerca.
    var tagIDsByTrack: [String: Set<String>] = [:]
    /// Cosa si sta guardando. **La scelta del tag vive qui e non in un secondo comando**: il
    /// filtro per tag è la stessa domanda che si fa scegliendo la libreria o una scaletta —
    /// «quali dischi guardo» — mentre il picker in toolbar risponde a «in che stato sono». Tenere
    /// le due cose in due posti diversi evita di dover sincronizzare due controlli che dicono lo
    /// stesso.
    var selection: SidebarSelection? = .library {
        didSet {
            guard selection != oldValue else { return }
            libraryFilter.tagID = if case .tag(let id) = selection { id } else { nil }
        }
    }
    var selectedTrackIDs: Set<String> = []
    var isImportSheetPresented = false
    var isSettingsSheetPresented = false
    var isShortcutsSheetPresented = false
    var isInspectorPresented = true
    /// Tracce su cui è in corso un ricalcolo manuale della waveform.
    private(set) var analyzingTrackIDs: Set<String> = []

    private var observers: [AnyDatabaseCancellable] = []

    init() {
        sync = DeckSyncCoordinator(deckA: deckA, deckB: deckB)
        do {
            let paths = try LibraryPaths.standard()
            try paths.createDirectories()
            try paths.clearScratch()
            let database = try AppDatabase.open(at: paths.databaseURL)
            let trackRepository = TrackRepository(database: database)
            let locator = ToolLocator(paths: paths)

            self.toolLocator = locator
            self.discogsToken = DiscogsToken(paths: paths)
            self.paths = paths
            self.database = database
            self.tracks = trackRepository
            self.playlists = PlaylistRepository(database: database)
            self.tags = TagRepository(database: database)
            self.analyzer = TrackAnalyzer(paths: paths, repository: trackRepository)
            self.importQueue = ImportQueue(
                runner: YtDlpRunner(locator: locator),
                converter: AudioConverter(locator: locator),
                repository: trackRepository,
                paths: paths
            )
            startObserving(database: database)
        } catch {
            startupError = Self.describe(error)
        }

        if let paths, let tracks {
            for deck in [deckA, deckB] {
                deck.configure(paths: paths, repository: tracks)
                deck.reportError = { [weak self] message in self?.transientError = message }
            }
        }

        // Il grafo audio si crea a parte: un device di uscita che manca non deve impedire di
        // importare e catalogare, che sono metà del lavoro.
        do {
            let graph = try AudioGraph()
            audioGraph = graph
            deckA.attach(engine: graph.makeDeck())
            deckB.attach(engine: graph.makeDeck())
        } catch {
            transientError = Self.describe(error)
        }

        // Appena un brano è dentro, si va a cercargli la copertina.
        importQueue?.onTrackImported = { [weak self] track in
            self?.findArtwork(for: track, showEvenIfSingle: false)
        }

        applyQuantizeToDecks()
        fillMissingKeys()

        keyMonitor = DeckKeyMonitor { [weak self] action, phase, isShifted in
            self?.handle(action, phase: phase, isShifted: isShifted)
        }
        keyMonitor?.install()
    }

    private func startObserving(database: AppDatabase) {
        guard let tracks, let playlists, let tags else { return }

        observers.append(
            tracks.observeAllTracks().start(
                in: database.reader,
                onError: { [weak self] error in
                    self?.transientError = "La libreria non si aggiorna: \(Self.describe(error))"
                },
                onChange: { [weak self] value in
                    self?.trackList = value
                    // I deck tengono una copia della traccia caricata: senza questa riga
                    // continuerebbero a mostrare i metadati di quando è stata caricata e a
                    // quantizzare su un BPM vecchio.
                    self?.deckA.refreshTrack(from: value)
                    self?.deckB.refreshTrack(from: value)
                }
            )
        )
        observers.append(
            playlists.observeAllPlaylists().start(
                in: database.reader,
                onError: { [weak self] error in
                    self?.transientError = "Le scalette non si aggiornano: \(Self.describe(error))"
                },
                onChange: { [weak self] value in self?.playlistList = value }
            )
        )
        observers.append(
            tags.observeAllTags().start(
                in: database.reader,
                onError: { [weak self] error in
                    self?.transientError = "I tag non si aggiornano: \(Self.describe(error))"
                },
                onChange: { [weak self] value in self?.tagList = value }
            )
        )
        observers.append(
            tags.observeTagIDsByTrack().start(
                in: database.reader,
                onError: { [weak self] error in
                    self?.transientError = "I tag non si aggiornano: \(Self.describe(error))"
                },
                onChange: { [weak self] value in self?.tagIDsByTrack = value }
            )
        )
    }

    // MARK: - Selezione

    var selectedPlaylist: Playlist? {
        guard case .playlist(let id) = selection else { return nil }
        return playlistList.first { $0.id == id }
    }

    /// L'ispettore riguarda **una traccia**, e in una scaletta non c'è una traccia selezionata:
    /// il pulsante in toolbar e ⌥⌘I lì non facevano niente, che è peggio che non esserci —
    /// segnalato da Gabriel il 2026-09-06. Libreria e vista di un tag sì, scaletta no.
    var showsInspector: Bool {
        if case .playlist = selection { return false }
        return true
    }

    var selectedTag: Tag? {
        guard case .tag(let id) = selection else { return nil }
        return tagList.first { $0.id == id }
    }

    /// La libreria come la vede la tabella: filtrata, non ordinata — l'ordinamento è della
    /// vista, che ha le sue intestazioni di colonna.
    var filteredTracks: [Track] {
        libraryFilter.apply(to: trackList, tagIDsByTrack: tagIDsByTrack)
    }

    /// L'ispettore lavora su una traccia sola: con selezione multipla non mostra nulla.
    var selectedTrack: Track? {
        guard selectedTrackIDs.count == 1, let id = selectedTrackIDs.first else { return nil }
        return trackList.first { $0.id == id }
    }

    // MARK: - Tracce

    func save(track: Track) {
        guard let tracks else { return }
        Task {
            do { try await tracks.save(track) }
            catch { transientError = "Salvataggio non riuscito: \(error.localizedDescription)" }
        }
    }

    /// Corregge il BPM di una traccia dalla libreria, lasciando il downbeat dov'è.
    ///
    /// `nil` toglie la griglia insieme al BPM: un downbeat senza tempo non definisce niente.
    /// Il deck su cui la traccia è caricata si aggiorna da sé, dall'osservazione della libreria.
    func setBPM(_ bpm: Double?, for track: Track) {
        guard let tracks else { return }
        let offset = bpm == nil ? nil : track.beatgridOffsetSeconds
        Task {
            do {
                try await tracks.updateBeatgrid(
                    trackID: track.id,
                    bpm: bpm,
                    beatgridOffsetSeconds: offset
                )
            } catch {
                transientError = "Non ho potuto salvare il BPM: \(error.localizedDescription)"
            }
        }
    }

    func setKey(_ key: MusicalKey?, for track: Track) {
        guard let tracks else { return }
        Task {
            do { try await tracks.updateKey(trackID: track.id, key: key) }
            catch { transientError = "Non ho potuto salvare la chiave: \(Self.describe(error))" }
        }
    }

    /// Le tracce che una conferma di eliminazione sta aspettando. Vuoto = nessuna conferma
    /// aperta.
    ///
    /// **L'eliminazione si conferma sempre**, anche per una traccia sola: porta via un file audio
    /// che è costato minuti di download, e non c'è un annulla — il file sparisce dal disco.
    var pendingDeletion: [Track] = []

    func requestDeletion(of trackIDs: Set<String>) {
        let ordered = trackList.filter { trackIDs.contains($0.id) }
        guard !ordered.isEmpty else { return }
        pendingDeletion = ordered
    }

    func requestDeletion(of track: Track) {
        pendingDeletion = [track]
    }

    /// Quanto spazio su disco libera l'eliminazione in attesa: è il numero che fa decidere.
    var pendingDeletionBytes: Int64 {
        guard let paths else { return 0 }
        return pendingDeletion.reduce(0) { total, track in
            total + Self.fileSizes(of: track, paths: paths).reduce(0, +)
        }
    }

    func confirmPendingDeletion() {
        let tracks = pendingDeletion
        pendingDeletion = []
        for track in tracks { deleteTrack(track) }
    }

    /// Elimina la traccia e i file che le appartengono. I cue point spariscono a cascata dal
    /// database; audio, peaks e foto vanno rimossi a mano perché stanno sul disco.
    func deleteTrack(_ track: Track) {
        guard let tracks, let paths else { return }
        let filesToRemove = Self.fileURLs(of: track, paths: paths)

        Task {
            do {
                try await tracks.deleteTrack(id: track.id)
                selectedTrackIDs.remove(track.id)
                if deckA.track?.id == track.id { deckA.clear() }
                if deckB.track?.id == track.id { deckB.clear() }
                for url in filesToRemove {
                    try? FileManager.default.removeItem(at: url)
                }
            } catch {
                transientError = "Eliminazione non riuscita: \(Self.describe(error))"
            }
        }
    }

    /// Tutti i file che appartengono a una traccia: audio, cache dei peaks e le due foto.
    private static func fileURLs(of track: Track, paths: LibraryPaths) -> [URL] {
        [
            track.audioFilename.map { paths.audioURL(filename: $0) },
            track.peaksFilename.map { paths.peaksURL(filename: $0) },
            track.labelImageAFilename.map { paths.artworkURL(filename: $0) },
            track.labelImageBFilename.map { paths.artworkURL(filename: $0) },
        ].compactMap(\.self)
    }

    private static func fileSizes(of track: Track, paths: LibraryPaths) -> [Int64] {
        fileURLs(of: track, paths: paths).compactMap { url in
            let values = try? url.resourceValues(forKeys: [.fileSizeKey])
            return values?.fileSize.map(Int64.init)
        }
    }

    /// Il messaggio da mostrare per un errore.
    ///
    /// `String(describing:)` su un errore di GRDB stampa la struttura interna del tipo — utile a
    /// chi legge un log, illeggibile in un avviso. `errorDescription` è la frase scritta apposta,
    /// e i nostri errori ce l'hanno tutti.
    static func describe(_ error: Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    }

    // MARK: - Deck

    func deck(_ slot: DeckState.Slot) -> DeckState {
        slot == .a ? deckA : deckB
    }

    /// Carica una traccia su un deck. Senza waveform calcolata il deck lo dice invece di restare
    /// vuoto senza spiegazioni: il ricalcolo è a un clic di distanza dalla libreria.
    func load(_ track: Track, on slot: DeckState.Slot) {
        let deck = deck(slot)
        // Chi carica vuole lavorare su quel deck: il fuoco lo segue.
        focus(slot)
        Task { await deck.load(track: track, analyzer: analyzer) }
    }

    func focus(_ slot: DeckState.Slot) {
        focusedDeckSlot = slot
    }

    /// Il deck che ha il fuoco cambia, e con lui a chi parlano i tasti.
    func toggleFocusedDeck() {
        focusedDeckSlot = focusedDeckSlot == .a ? .b : .a
    }

    /// ⌘F chiede il fuoco al campo di ricerca. Un segnale e non un `FocusState` condiviso: il
    /// campo vive nella libreria, il comando nel menu, e i due si parlano dal modello — come fa
    /// già `gridEditorRequest` con l'editor della griglia.
    var searchFocusRequest = false

    /// Quando è cominciata la spinta da tastiera, per deck: al rilascio serve a sapere quanto la
    /// spinta ha già spostato, e quindi quanto manca al colpetto.
    private var bendStartedAt: [DeckState.Slot: Date] = [:]

    /// Quale deck ha chiesto di aprire l'editor della griglia. La fascia dei deck lo osserva e
    /// apre il popover; azzerarlo subito dopo è compito suo.
    var gridEditorRequest: DeckState.Slot?

    /// Traduce un tasto in un comando del deck attivo.
    ///
    /// Sta qui e non nel monitor perché il monitor conosce solo la tastiera: quale deck sia
    /// quello attivo, e cosa significhi «nudge» per lui, lo sa il modello.
    private func handle(_ action: DeckKeyMonitor.Action, phase: DeckKeyMonitor.Phase, isShifted: Bool) {
        let deck = deck(focusedDeckSlot)

        switch action {
        case .hotCue(let slot):
            guard phase == .down else { return }
            if isShifted { deck.deleteHotCue(slot: slot) } else { deck.pressHotCue(slot: slot) }

        case .togglePlay:
            guard phase == .down else { return }
            deck.togglePlay()

        case .cue:
            switch phase {
            case .down: deck.pressCue()
            case .held: break
            case .up: deck.releaseCue()
            }

        case .nudge(let forward):
            // **La spinta parte al tasto premuto**, come sul pulsante: aspettare la ripetizione
            // automatica del sistema voleva dire mezzo secondo di ritardo, e una spinta che
            // arriva in ritardo non serve a niente. Il colpetto è il minimo che `endBend`
            // completa al rilascio, quindi i due gesti non si contendono più il tasto.
            switch phase {
            case .down:
                bendStartedAt[focusedDeckSlot] = Date()
                deck.startBend(forward: forward)
            case .held:
                break
            case .up:
                let started = bendStartedAt.removeValue(forKey: focusedDeckSlot)
                deck.endBend(
                    forward: forward,
                    heldFor: started.map { Date().timeIntervalSince($0) } ?? 0
                )
            }

        case .switchDeck:
            guard phase == .down else { return }
            toggleFocusedDeck()

        case .beatgrid:
            guard phase == .down else { return }
            gridEditorRequest = focusedDeckSlot

        case .zoom(let closer):
            guard phase == .down else { return }
            deck.zoom(byFactor: closer ? 2 : 0.5)

        case .beatJump(let forward):
            // Anche le ripetizioni arrivano come `.down`: tenere premuto il tasto è il modo di
            // attraversare il brano a salti, e ogni ripetizione è un salto.
            guard phase == .down else { return }
            deck.jump(forward: forward)

        case .toggleLoop:
            guard phase == .down else { return }
            deck.toggleLoop()

        case .resizeLoop(let longer):
            guard phase == .down else { return }
            deck.resizeLoop(longer: longer)

        case .toggleSync:
            guard phase == .down else { return }
            sync.toggleSync(deck)

        case .makeMaster:
            guard phase == .down else { return }
            sync.makeMaster(deck)
        }
    }

    // MARK: - Analisi

    func isAnalyzing(_ track: Track) -> Bool {
        analyzingTrackIDs.contains(track.id)
    }

    /// Ricalcola la waveform di una traccia già in libreria.
    ///
    /// Serve alle tracce importate prima che l'analisi esistesse e a quelle il cui file `.peaks`
    /// è stato cancellato o è illeggibile.
    func reanalyze(_ track: Track) {
        guard let analyzer, !analyzingTrackIDs.contains(track.id) else { return }
        analyzingTrackIDs.insert(track.id)
        Task {
            defer { analyzingTrackIDs.remove(track.id) }
            do {
                let updated = try await analyzer.analyze(track: track)
                await deckA.reloadPeaks(track: updated, analyzer: analyzer)
                await deckB.reloadPeaks(track: updated, analyzer: analyzer)
            } catch {
                transientError = (error as? LocalizedError)?.errorDescription
                    ?? error.localizedDescription
            }
        }
    }

    /// Le tracce a cui manca la waveform **oppure** il BPM: l'analisi produce entrambi in una
    /// passata sola, quindi non ha senso distinguere due elenchi.
    var tracksWithoutAnalysis: [Track] {
        trackList.filter {
            $0.audioFilename != nil && ($0.peaksFilename == nil || $0.bpm == nil)
        }
    }

    /// Analizza in fila tutte le tracce a cui manca qualcosa.
    ///
    /// In fila e non in parallelo: ogni analisi tiene in RAM la traccia decodificata per intero —
    /// oltre 100 MB — e farne partire dieci insieme svuoterebbe la memoria senza finire prima.
    func analyzeTracksWithoutAnalysis() {
        guard let analyzer else { return }
        let pending = tracksWithoutAnalysis.filter { !analyzingTrackIDs.contains($0.id) }
        guard !pending.isEmpty else { return }

        analyzingTrackIDs.formUnion(pending.map(\.id))
        Task {
            for track in pending {
                defer { analyzingTrackIDs.remove(track.id) }
                do {
                    let updated = try await analyzer.analyze(track: track)
                    await deckA.reloadPeaks(track: updated, analyzer: analyzer)
                    await deckB.reloadPeaks(track: updated, analyzer: analyzer)
                } catch {
                    // Una traccia rotta non deve fermare le altre: il motivo resta sulla riga,
                    // che la tabella mostra come stato "Errore".
                    continue
                }
            }
        }
    }

    /// Completa la tonalità dei brani analizzati quando ancora non si rilevava.
    ///
    /// **Da sé e all'avvio**, senza un comando da scoprire: è un dato che manca per colpa
    /// dell'aggiornamento, non di chi usa l'app. Calcola solo quello — rifare l'analisi intera
    /// riscriverebbe BPM e griglie corretti a mano. In fila, per la ragione scritta qui sopra.
    /// Un brano su cui non si decide si riprova al prossimo avvio: è un secondo di lavoro.
    private func fillMissingKeys() {
        guard let analyzer, let tracks else { return }
        Task(priority: .utility) {
            let missing = ((try? await tracks.allTracks()) ?? []).filter {
                $0.musicalKey == nil && $0.audioFilename != nil && $0.analysisState == .ready
            }
            for track in missing { _ = try? await analyzer.analyzeKey(track: track) }
        }
    }

    // MARK: - Aggiornamento di yt-dlp

    /// A che punto è l'aggiornamento di yt-dlp.
    ///
    /// Serve uno stato e non un semplice booleano: il download è di 124 MB e dura un minuto, e
    /// senza il progresso l'unica cosa che si può mostrare è una rotella che non dice niente.
    enum ToolsUpdateState: Equatable {
        case idle
        case running(Double)
        case succeeded(String)
        case failed(String)
    }

    private(set) var toolsUpdateState: ToolsUpdateState = .idle
    /// La versione che si sta usando adesso, chiesta al binario stesso.
    private(set) var installedYtDlpVersion: String?

    func refreshInstalledYtDlpVersion() {
        guard let toolLocator else { return }
        Task {
            installedYtDlpVersion = await ToolsUpdater.installedVersion(locator: toolLocator)
        }
    }

    /// Scarica l'ultima release di yt-dlp e la installa fra gli strumenti aggiornati.
    ///
    /// Serve più spesso di quanto sembri: YouTube cambia e la copia impacchettata smette di
    /// scaricare, di solito con un errore che non dice che è colpa della versione.
    func updateYtDlp() {
        guard let paths else { return }
        if case .running = toolsUpdateState { return }

        toolsUpdateState = .running(0)
        Task {
            do {
                let result = try await ToolsUpdater(paths: paths).update { fraction in
                    Task { @MainActor in self.toolsUpdateState = .running(fraction) }
                }
                toolsUpdateState = .succeeded(result.version)
                refreshInstalledYtDlpVersion()
            } catch {
                toolsUpdateState = .failed(Self.describe(error))
            }
        }
    }

    // MARK: - Copertine da Discogs

    /// Una scelta in attesa: la traccia e le edizioni fra cui decidere.
    struct ArtworkChoice: Identifiable {
        let track: Track
        let releases: [DiscogsRelease]
        var id: String { track.id }
    }

    /// Le scelte in coda, una per traccia.
    ///
    /// **Una coda e non un foglio che si apre da solo a metà import**: importando dieci link, dieci
    /// finestre che saltano su mentre si sta guardando altro sono un modo di far perdere il lavoro.
    /// Il foglio mostra la prima e passa alla successiva, e si può chiudere lasciandole lì.
    private(set) var artworkChoices: [ArtworkChoice] = []
    /// Tracce su cui una ricerca è in corso, per non lanciarne due.
    private(set) var artworkSearchIDs: Set<String> = []

    var isSearchingArtwork: Bool { !artworkSearchIDs.isEmpty }

    var hasDiscogsToken: Bool { discogsToken?.read() != nil }

    func isSearchingArtwork(for track: Track) -> Bool {
        artworkSearchIDs.contains(track.id)
    }

    /// Cerca su Discogs le copertine di una traccia.
    ///
    /// Con **un solo risultato la copertina si applica da sé**: è la decisione di Gabriel del
    /// 2026-09-05, e ha senso — se Discogs conosce una sola edizione in vinile di quel brano, non
    /// c'è niente da scegliere. Con più di uno la scelta va in coda.
    ///
    /// `showEvenIfSingle` serve al comando manuale: chiedendola apposta si vuole vedere cosa c'è,
    /// anche se è uno solo.
    ///
    /// Con **nessun risultato** il foglio si apre lo stesso, vuoto e col campo per il link, anche
    /// dopo un import: è lì che la copertina manca, ed è lì che ha senso chiederla.
    func findArtwork(for track: Track, showEvenIfSingle: Bool) {
        guard let token = discogsToken?.read() else { return }
        guard !artworkSearchIDs.contains(track.id) else { return }
        // Automatico: solo se la traccia non ha già una foto. Non si sovrascrive quello che
        // Gabriel ha già fotografato o scelto.
        if !showEvenIfSingle, track.labelImageAFilename != nil { return }

        artworkSearchIDs.insert(track.id)
        Task {
            defer { artworkSearchIDs.remove(track.id) }
            do {
                let client = DiscogsClient(token: token)
                let releases = try await client.search(attempts: DiscogsQuery.attempts(for: track))
                if releases.count == 1, !showEvenIfSingle {
                    await applyArtwork(releases[0], to: track, chosenByHand: false)
                } else {
                    artworkChoices.removeAll { $0.track.id == track.id }
                    artworkChoices.append(ArtworkChoice(track: track, releases: releases))
                }
            } catch {
                // Un fallimento di Discogs non deve interrompere niente: l'import è già finito e
                // la foto si può sempre mettere a mano.
                if showEvenIfSingle { transientError = Self.describe(error) }
            }
        }
    }

    /// Prende dall'edizione scelta la copertina **e il nome dell'album**.
    ///
    /// L'album è la seconda metà di ciò che si è appena scelto, e fino al 2026-09-06 andava
    /// perduta: si apriva il foglio per dire «il disco è questo» e restava da scriverne il titolo
    /// a mano, con Discogs che lo sapeva. `chosenByHand` distingue i due modi in cui si arriva
    /// qui: indicare un'edizione fra dieci **è** la conferma, quindi l'album si scrive anche sopra
    /// a quello che c'era; l'edizione unica applicata da sola non ha avuto nessuna conferma,
    /// quindi riempie solo il campo vuoto.
    ///
    /// Sono le due scritture di **una** riga sola: `save` parte una volta, o la seconda
    /// sovrascriverebbe la prima ripartendo dalla copia vecchia.
    func applyArtwork(_ release: DiscogsRelease, to track: Track, chosenByHand: Bool) async {
        guard let paths, let token = discogsToken?.read() else { return }
        defer { dismissArtworkChoice(for: track) }

        // La riga può essere cambiata nel frattempo: si riparte da quella in tabella, non dalla
        // copia che avevamo in mano quando è partita la ricerca.
        var updated = trackList.first { $0.id == track.id } ?? track

        if let album = release.albumTitle, chosenByHand || updated.album.isEmpty {
            updated.album = album
        }

        guard let url = release.coverURL ?? release.thumbnailURL else {
            // Niente copertina non vuol dire niente da fare: il nome del disco è già un guadagno.
            if updated != track { save(track: updated) }
            transientError = "Questa edizione su Discogs non ha una copertina."
            return
        }

        do {
            let data = try await DiscogsClient(token: token).imageData(from: url)
            updated.labelImageAFilename = try ArtworkStore.save(
                data: data, trackID: track.id, side: .a, paths: paths
            )
        } catch {
            transientError = "Non ho potuto scaricare la copertina: \(Self.describe(error))"
        }
        save(track: updated)
    }

    /// Prende la copertina, e il nome dell'album, dalla pagina di Discogs incollata a mano.
    ///
    /// Gli errori si **lanciano** invece di finire nell'avviso: chi ha incollato il link sta
    /// guardando quel campo, ed è lì accanto che va detto cosa non va, senza chiudergli il foglio.
    func applyArtwork(fromLink text: String, to track: Track) async throws {
        guard let token = discogsToken?.read() else { throw DiscogsError.missingToken }
        guard let link = DiscogsLink(text) else { throw DiscogsError.unsupportedLink }
        let release = try await DiscogsClient(token: token).release(for: link)
        guard release.coverURL != nil else { throw DiscogsError.noCover }
        await applyArtwork(release, to: track, chosenByHand: true)
    }

    func dismissArtworkChoice(for track: Track) {
        artworkChoices.removeAll { $0.track.id == track.id }
    }

    func saveDiscogsToken(_ token: String) {
        do {
            try discogsToken?.write(token)
        } catch {
            transientError = "Non ho potuto salvare il token: \(Self.describe(error))"
        }
    }

    // MARK: - Foto delle etichette

    func setLabelImage(contentsOf url: URL, side: VinylSide, for track: Track) {
        guard let paths else { return }
        applyLabelImage(side: side, for: track) {
            try ArtworkStore.save(contentsOf: url, trackID: track.id, side: side, paths: paths)
        }
    }

    func setLabelImageFromPasteboard(side: VinylSide, for track: Track) {
        guard let paths else { return }
        guard let image = ArtworkStore.imageFromPasteboard() else {
            transientError = "Negli appunti non c'è un'immagine."
            return
        }
        applyLabelImage(side: side, for: track) {
            try ArtworkStore.save(image: image, trackID: track.id, side: side, paths: paths)
        }
    }

    func removeLabelImage(side: VinylSide, for track: Track) {
        guard let paths else { return }
        let existing = side == .a ? track.labelImageAFilename : track.labelImageBFilename
        if let existing { ArtworkStore.remove(filename: existing, paths: paths) }

        var updated = track
        switch side {
        case .a: updated.labelImageAFilename = nil
        case .b: updated.labelImageBFilename = nil
        }
        save(track: updated)
    }

    private func applyLabelImage(
        side: VinylSide,
        for track: Track,
        write: () throws -> String
    ) {
        do {
            let filename = try write()
            var updated = track
            switch side {
            case .a: updated.labelImageAFilename = filename
            case .b: updated.labelImageBFilename = filename
            }
            save(track: updated)
        } catch {
            transientError = Self.describe(error)
        }
    }

    /// Toglie ogni filtro, **tag compreso**: e quindi riporta anche la barra laterale sulla
    /// libreria, o resterebbe evidenziato un tag che non filtra più niente.
    func clearLibraryFilter() {
        libraryFilter = LibraryFilter()
        if case .tag = selection { selection = .library }
    }

    // MARK: - Tag

    /// I tag di una traccia, nell'ordine in cui stanno nella barra laterale.
    func tags(of track: Track) -> [Tag] {
        let ids = tagIDsByTrack[track.id] ?? []
        return tagList.filter { ids.contains($0.id) }
    }

    /// Quanti dischi portano questo tag. Serve al badge nella barra laterale: un tag su cui non
    /// c'è più niente si vede e si può togliere.
    func trackCount(for tag: Tag) -> Int {
        tagIDsByTrack.values.count { $0.contains(tag.id) }
    }

    /// Vero se **tutte** le tracce indicate portano il tag: è ciò che decide se la voce di menu
    /// mostra la spunta, e se premerla toglie invece di mettere.
    func allTracks(_ ids: Set<String>, have tag: Tag) -> Bool {
        guard !ids.isEmpty else { return false }
        return ids.allSatisfy { tagIDsByTrack[$0]?.contains(tag.id) ?? false }
    }

    @discardableResult
    func createTag(named name: String) -> Task<Tag?, Never>? {
        guard let tags else { return nil }
        return Task {
            do {
                return try await tags.createTag(name: name)
            } catch {
                transientError = Self.describe(error)
                return nil
            }
        }
    }

    /// Mette o toglie il tag su tutta la selezione, in un colpo solo.
    ///
    /// Il verso lo decide lo stato della selezione: se ce l'hanno già tutte, si toglie. È il
    /// comportamento di una casella a tre stati senza doverne disegnare una.
    func toggleTag(_ tag: Tag, on trackIDs: Set<String>) {
        guard let tags, !trackIDs.isEmpty else { return }
        let ids = Array(trackIDs)
        let removing = allTracks(trackIDs, have: tag)
        Task {
            do {
                if removing {
                    try await tags.removeTag(id: tag.id, fromTracks: ids)
                } else {
                    try await tags.addTag(id: tag.id, toTracks: ids)
                }
            } catch {
                transientError = "Non ho potuto cambiare i tag: \(Self.describe(error))"
            }
        }
    }

    /// Crea un tag e lo mette subito sulla selezione: è il gesto che si fa dal menu contestuale,
    /// dove il tag nuovo nasce perché serve **a quei dischi lì**.
    func createTag(named name: String, andAssignTo trackIDs: Set<String>) {
        guard let tags, let created = createTag(named: name) else { return }
        let ids = Array(trackIDs)
        guard !ids.isEmpty else { return }
        Task {
            guard let tag = await created.value else { return }
            do {
                try await tags.addTag(id: tag.id, toTracks: ids)
            } catch {
                transientError = "Non ho potuto assegnare il tag: \(Self.describe(error))"
            }
        }
    }

    /// Riscrive in blocco i tag di una traccia sola: è come lavora l'ispettore.
    func setTags(_ tagIDs: Set<String>, for track: Track) {
        guard let tags else { return }
        Task {
            do {
                try await tags.setTags(ids: tagIDs, forTrack: track.id)
            } catch {
                transientError = "Non ho potuto cambiare i tag: \(Self.describe(error))"
            }
        }
    }

    func rename(_ tag: Tag, to name: String) {
        guard let tags else { return }
        var updated = tag
        updated.name = name
        Task {
            do { try await tags.save(updated) }
            catch { transientError = Self.describe(error) }
        }
    }

    func setColorIndex(_ index: Int, for tag: Tag) {
        guard let tags else { return }
        var updated = tag
        updated.colorIndex = index
        Task {
            do { try await tags.save(updated) }
            catch { transientError = Self.describe(error) }
        }
    }

    /// Cancella il tag e con lui i legami, per cascata nel database. **Senza conferma**, a
    /// differenza dell'eliminazione di una traccia: qui non si perde nessun file, e rimetterlo
    /// costa quanto scriverne il nome.
    func deleteTag(_ tag: Tag) {
        guard let tags else { return }
        if case .tag(let id) = selection, id == tag.id { selection = .library }
        Task {
            do { try await tags.deleteTag(id: tag.id) }
            catch { transientError = "Non ho potuto cancellare il tag: \(Self.describe(error))" }
        }
    }

    /// Riordino a mano dei tag, riscrivendo `position` in modo denso su tutti: sono pochi, come
    /// le righe di una scaletta, e così non resta nessuna deriva da rimediare.
    func moveTags(fromOffsets source: IndexSet, toOffset destination: Int) {
        guard let tags else { return }
        var ordered = tagList
        ordered.move(fromOffsets: source, toOffset: destination)
        // Aggiornamento ottimistico: la lista si riordina sotto il dito, la scrittura segue.
        tagList = ordered
        let ids = ordered.map(\.id)
        Task {
            do { try await tags.reorderTags(idsInOrder: ids) }
            catch { transientError = "Non ho potuto riordinare i tag: \(Self.describe(error))" }
        }
    }

    // MARK: - Scalette

    /// Chiede il nome della scaletta prima di crearla. Lo mostra la barra laterale, che c'è
    /// sempre: il comando può arrivare dal suo pulsante o da ⇧⌘N nel menu.
    var isNamingNewPlaylist = false

    /// Crea la scaletta col nome scelto e ci entra dentro.
    ///
    /// **Il nome si chiede prima**, invece di creare «Nuova scaletta» e lasciarla da rinominare:
    /// una scaletta nasce perché si ha in testa una serata o un giro di dischi, quindi il nome
    /// c'è già — e rinominare dopo è un secondo gesto che si finisce per non fare, lasciando in
    /// barra laterale due righe che si chiamano uguale. Segnalato da Gabriel il 2026-09-06.
    func createPlaylist(named name: String) {
        guard let playlists else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = trimmed.isEmpty ? "Scaletta senza nome" : trimmed
        Task {
            do {
                let playlist = try await playlists.createPlaylist(name: finalName)
                selection = .playlist(playlist.id)
            } catch {
                transientError = "Creazione non riuscita: \(error.localizedDescription)"
            }
        }
    }

    func deletePlaylist(id: String) {
        guard let playlists else { return }
        Task {
            try? await playlists.deletePlaylist(id: id)
            if selection == .playlist(id) { selection = .library }
        }
    }

    // MARK: - Righe di scaletta

    /// Accoda dei brani in fondo alla scaletta, nell'ordine dato.
    func appendTracks(_ trackIDs: [String], to playlistID: String) {
        guard let playlists, !trackIDs.isEmpty else { return }
        Task {
            do {
                for trackID in trackIDs {
                    try await playlists.appendTrack(trackID, to: playlistID)
                }
            } catch {
                transientError = "Non ho potuto aggiungere il brano: \(error.localizedDescription)"
            }
        }
    }

    /// Inserisce dei brani a una certa altezza della scaletta, facendo scorrere il resto.
    func insertTracks(_ trackIDs: [String], into playlistID: String, at index: Int) {
        guard let playlists, !trackIDs.isEmpty else { return }
        Task {
            do {
                for (offset, trackID) in trackIDs.enumerated() {
                    try await playlists.insertTrack(trackID, into: playlistID, at: index + offset)
                }
            } catch {
                transientError = "Non ho potuto inserire il brano: \(error.localizedDescription)"
            }
        }
    }

    /// Aggiunge una riga di nota. `index` a `nil` la mette in fondo.
    func addNote(to playlistID: String, at index: Int? = nil) {
        guard let playlists else { return }
        Task {
            do {
                try await playlists.insertNote(into: playlistID, at: index)
            } catch {
                transientError = "Non ho potuto aggiungere la nota: \(error.localizedDescription)"
            }
        }
    }

    func save(item: PlaylistItem) {
        guard let playlists else { return }
        Task {
            do { try await playlists.save(item) }
            catch { transientError = "Salvataggio non riuscito: \(error.localizedDescription)" }
        }
    }

    func deleteItems(ids: Set<String>, in playlistID: String) {
        guard let playlists, !ids.isEmpty else { return }
        Task {
            do {
                for id in ids {
                    try await playlists.deleteItem(id: id, in: playlistID)
                }
            } catch {
                transientError = "Non ho potuto eliminare la riga: \(error.localizedDescription)"
            }
        }
    }

    func reorderPlaylist(_ playlistID: String, orderedIDs: [String]) {
        guard let playlists else { return }
        Task {
            do { try await playlists.reorder(playlistID: playlistID, orderedItemIDs: orderedIDs) }
            catch { transientError = "Riordino non riuscito: \(error.localizedDescription)" }
        }
    }

    /// Carica sul deck la traccia con questo identificativo, se esiste ancora in libreria.
    func loadTrack(id: String, on slot: DeckState.Slot) {
        guard let track = trackList.first(where: { $0.id == id }) else { return }
        load(track, on: slot)
    }

    func rename(playlist: Playlist, to name: String) {
        guard let playlists else { return }
        var updated = playlist
        updated.name = name
        Task { try? await playlists.save(updated) }
    }
}
