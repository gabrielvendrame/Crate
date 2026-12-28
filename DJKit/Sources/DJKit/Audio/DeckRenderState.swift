import AVFoundation
import Synchronization

/// Il punto d'incontro fra il main actor e il thread audio, e l'unico pezzo di codice che gira
/// dentro il render callback.
///
/// Tutto ciò che i due thread si scambiano passa da un'atomica: la traccia (come puntatore al
/// descrittore), il rate, play/pausa, la richiesta di seek in una direzione e la posizione
/// raggiunta nell'altra. Nessun lock, nessuna coda, nessuna allocazione.
///
/// **Le regole del callback**, da rileggere prima di toccare `render`: niente allocazioni, niente
/// lock, niente ARC, niente Objective-C, niente `print`. Anche una sola violazione produce un
/// glitch che si sente solo a caso e non si vede in nessun test.
final class DeckRenderState: @unchecked Sendable {
    /// Stato che appartiene **solo** al thread audio: la posizione fra un buffer e il successivo,
    /// il descrittore adottato e l'ultimo seek visto. Sta in memoria raw perché mutarlo da dentro
    /// il callback non deve passare da ARC né dall'isolamento degli actor.
    private struct Scratch {
        var playhead: Double
        var seenSeek: UInt64
        var refBits: UInt
        var ref: DeckTrackRef
        /// Il loop adottato, in frame di traccia. Lunghezza zero vuol dire nessun loop.
        var loopStart: Double
        var loopLength: Double
        var seenLoop: UInt64
    }

    // Main → audio.
    /// Bit del puntatore al `DeckTrackRef` corrente, 0 quando il deck è vuoto.
    private let trackRefBits = Atomic<UInt>(0)
    private let rateBits = Atomic<UInt64>((1.0 as Double).bitPattern)
    private let playing = Atomic<Bool>(false)
    private let seekTargetBits = Atomic<UInt64>((0.0 as Double).bitPattern)
    /// Cambia a ogni seek: è così che il callback distingue "nuova richiesta" da "stesso valore
    /// di prima", senza che il main debba scrivere il playhead che il callback sta aggiornando.
    private let seekCounter = Atomic<UInt64>(0)
    /// Spostamento relativo ancora da applicare, in frame: lo consuma il callback, sommandolo al
    /// playhead **che sta usando in quel momento**. Vedi `requestShift`.
    private let pendingShiftBits = Atomic<UInt64>(0)
    /// Inizio e lunghezza del loop. Sono due numeri e vanno letti insieme — inizio vecchio e
    /// lunghezza nuova sarebbe un salto in un punto qualsiasi — quindi li protegge una sequenza:
    /// dispari mentre il main scrive, pari a scrittura finita.
    private let loopStartBits = Atomic<UInt64>(0)
    private let loopLengthBits = Atomic<UInt64>(0)
    private let loopSequence = Atomic<UInt64>(0)
    /// Frequenza del file in suono, ripetuta qui perché la posizione in secondi va potuta leggere
    /// da qualsiasi thread — il renderer Metal la chiede 60 volte al secondo.
    private let sampleRateBits = Atomic<UInt64>((0.0 as Double).bitPattern)

    // Audio → main.
    private let playheadBits = Atomic<UInt64>((0.0 as Double).bitPattern)
    /// Avanza alla fine di ogni render. Il main lo usa per sapere quando il thread audio ha
    /// smesso di guardare il descrittore vecchio e la memoria si può liberare.
    private let renderTick = Atomic<UInt64>(0)
    /// L'istante del grafo a cui il playhead pubblicato si riferisce: il primo campione del buffer
    /// **successivo**. Con la sua sequenza, stessa tecnica del loop nell'altra direzione.
    private let sampleTimeBits = Atomic<UInt64>(0)
    private let snapshotSequence = Atomic<UInt64>(0)
    /// Il callback ha raggiunto la fine della traccia e si è fermato da sé.
    private let endReached = Atomic<Bool>(false)

    private let scratch: UnsafeMutablePointer<Scratch>

    init() {
        scratch = .allocate(capacity: 1)
        scratch.initialize(
            to: Scratch(
                playhead: 0,
                seenSeek: 0,
                refBits: 0,
                ref: DeckTrackRef(
                    left: nil, right: nil, frameCount: 0, baseStep: 1, sampleRate: 0
                ),
                loopStart: 0,
                loopLength: 0,
                seenLoop: 0
            )
        )
    }

    deinit {
        scratch.deinitialize(count: 1)
        scratch.deallocate()
    }

    // MARK: - Lato main

    /// Mette in suono un nuovo descrittore e restituisce i bit di quello sostituito, che il
    /// chiamante deve mandare in pensione (non liberare subito: il callback può averlo in mano).
    func exchangeTrackRef(_ bits: UInt) -> UInt {
        endReached.store(false, ordering: .relaxed)
        return trackRefBits.exchange(bits, ordering: .releasing)
    }

    var currentTrackRefBits: UInt { trackRefBits.load(ordering: .relaxed) }

    func setSampleRate(_ value: Double) {
        sampleRateBits.store(value.bitPattern, ordering: .relaxed)
    }

    /// Posizione della testina in secondi di traccia, leggibile da qualsiasi thread: due letture
    /// atomiche e una divisione.
    var positionSeconds: Double {
        let rate = Double(bitPattern: sampleRateBits.load(ordering: .relaxed))
        guard rate > 0 else { return 0 }
        return playheadFrame / rate
    }

    var isPlaying: Bool { playing.load(ordering: .relaxed) }

    func setPlaying(_ value: Bool) {
        if value { endReached.store(false, ordering: .relaxed) }
        playing.store(value, ordering: .relaxed)
    }

    var hasReachedEnd: Bool { endReached.load(ordering: .relaxed) }

    /// Rapporto di velocità: 1 è il pitch a zero. Include già il varispeed, non la conversione di
    /// frequenza, che sta in `DeckTrackRef.baseStep`.
    func setRate(_ value: Double) {
        rateBits.store(value.bitPattern, ordering: .relaxed)
    }

    /// Frame frazionario a cui si trova la testina.
    var playheadFrame: Double {
        Double(bitPattern: playheadBits.load(ordering: .acquiring))
    }

    /// Sposta la testina. Il playhead visibile si aggiorna subito, così la UI non aspetta il
    /// prossimo buffer per mostrare dove è finito il dito.
    func requestSeek(toFrame frame: Double) {
        let target = max(0, frame)
        // Uno spostamento relativo non ancora consumato riguardava la posizione di prima.
        pendingShiftBits.store(0, ordering: .relaxed)
        seekTargetBits.store(target.bitPattern, ordering: .relaxed)
        playheadBits.store(target.bitPattern, ordering: .releasing)
        endReached.store(false, ordering: .relaxed)
        _ = seekCounter.wrappingAdd(1, ordering: .releasing)
    }

    /// Sposta la testina **di quanto**, invece che **dove**.
    ///
    /// Mentre il deck suona sono due cose diverse. Leggere la posizione sul main, sommarci
    /// qualcosa e chiedere un seek perde ciò che il thread audio ha suonato nel frattempo — fino a
    /// un buffer, dieci millisecondi, che è più dello scarto di fase che si sta correggendo. Qui
    /// la somma la fa il callback sul playhead vero, quindi lo spostamento è esatto qualunque sia
    /// il momento in cui arriva.
    func requestShift(byFrames delta: Double) {
        guard delta.isFinite, delta != 0 else { return }
        var current = pendingShiftBits.load(ordering: .relaxed)
        while true {
            let total = Double(bitPattern: current) + delta
            let (exchanged, original) = pendingShiftBits.compareExchange(
                expected: current, desired: total.bitPattern, ordering: .relaxed
            )
            if exchanged { return }
            current = original
        }
    }

    /// Accende, sposta o spegne il loop. Lunghezza zero lo spegne.
    func setLoop(startFrame: Double, lengthFrames: Double) {
        _ = loopSequence.wrappingAdd(1, ordering: .relaxed)
        // `releasing` anche qui e non solo in fondo: impedisce che questi valori diventino
        // visibili prima della sequenza dispari che li dichiara in scrittura.
        loopStartBits.store(max(0, startFrame).bitPattern, ordering: .releasing)
        loopLengthBits.store(max(0, lengthFrames).bitPattern, ordering: .releasing)
        _ = loopSequence.wrappingAdd(1, ordering: .releasing)
    }

    /// Dove sta la testina **e a quale istante del grafo**: due deck letti uno dopo l'altro
    /// possono avere un buffer di mezzo, e senza l'istante quella differenza passerebbe per uno
    /// scarto di fase.
    struct Snapshot {
        let playheadFrame: Double
        let sampleTime: Double
    }

    /// `nil` solo se il callback sta scrivendo a ogni tentativo, cosa che in pratica non succede:
    /// la scrittura dura nanosecondi, ogni dieci millisecondi.
    func snapshot() -> Snapshot? {
        for _ in 0..<16 {
            let before = snapshotSequence.load(ordering: .acquiring)
            guard before & 1 == 0 else { continue }
            let playhead = Double(bitPattern: playheadBits.load(ordering: .acquiring))
            let time = Double(bitPattern: sampleTimeBits.load(ordering: .acquiring))
            guard snapshotSequence.load(ordering: .relaxed) == before else { continue }
            return Snapshot(playheadFrame: playhead, sampleTime: time)
        }
        return nil
    }

    var tick: UInt64 { renderTick.load(ordering: .acquiring) }

    // MARK: - Lato audio (thread real-time)

    func render(
        frameCount: Int,
        into audioBufferList: UnsafeMutablePointer<AudioBufferList>,
        isSilence: UnsafeMutablePointer<ObjCBool>,
        sampleTime: Double = 0
    ) -> OSStatus {
        let buffers = UnsafeMutableAudioBufferListPointer(audioBufferList)
        let out0 = buffers.count > 0
            ? buffers[0].mData?.assumingMemoryBound(to: Float.self) : nil
        let out1 = buffers.count > 1
            ? buffers[1].mData?.assumingMemoryBound(to: Float.self) : nil

        adoptTrackRef()
        adoptSeek()
        adoptLoop()
        adoptShift()

        let ref = scratch.pointee.ref
        var playhead = max(0, scratch.pointee.playhead)
        var produced = 0

        if playing.load(ordering: .relaxed), ref.frameCount > 0, let source = ref.left {
            let isMono = ref.right == nil
            let right = ref.right ?? source
            // Il passo non può essere negativo: il playhead uscirebbe dalla cornice di zeri e
            // leggerebbe memoria di qualcun altro. Un controllo per buffer, non per sample.
            let step = max(0, ref.baseStep * Double(bitPattern: rateBits.load(ordering: .relaxed)))
            let limit = Double(ref.frameCount)

            // Il loop vale solo se ci si è dentro o prima: oltre la sua fine la testina è uscita,
            // e riportarcela sarebbe un salto che nessuno ha chiesto.
            let loopStart = scratch.pointee.loopStart
            let loopLength = scratch.pointee.loopLength
            let loopEnd = loopStart + loopLength
            let isLooping = loopLength > 0 && playhead < loopEnd
            let wrapPoint = isLooping ? loopEnd : Double.infinity
            // Gli ultimi cinque millisecondi si mescolano con quelli che precedono l'inizio del
            // loop: al salto le due forme d'onda coincidono già, e non resta lo schiocco che un
            // taglio netto farebbe a ogni giro. Se prima dell'inizio non c'è abbastanza traccia
            // il taglio resta netto.
            let fadeFrames = ref.sampleRate * 0.005
            let canFade = isLooping && fadeFrames >= 1 && loopStart >= fadeFrames + 1
                && loopLength > fadeFrames
            let fadeStart = canFade ? loopEnd - fadeFrames : Double.infinity

            while produced < frameCount, playhead < limit {
                let index = Int(playhead)
                let fraction = Float(playhead - Double(index))
                var left = CubicInterpolator.sample(
                    source[index - 1], source[index], source[index + 1], source[index + 2],
                    fraction
                )
                var rightValue = isMono
                    ? left
                    : CubicInterpolator.sample(
                        right[index - 1], right[index], right[index + 1], right[index + 2],
                        fraction
                    )

                if playhead >= fadeStart {
                    let weight = Float((playhead - fadeStart) / fadeFrames)
                    let twin = playhead - loopLength
                    let twinIndex = Int(twin)
                    let twinFraction = Float(twin - Double(twinIndex))
                    let twinLeft = CubicInterpolator.sample(
                        source[twinIndex - 1], source[twinIndex],
                        source[twinIndex + 1], source[twinIndex + 2],
                        twinFraction
                    )
                    let twinRight = isMono
                        ? twinLeft
                        : CubicInterpolator.sample(
                            right[twinIndex - 1], right[twinIndex],
                            right[twinIndex + 1], right[twinIndex + 2],
                            twinFraction
                        )
                    left += (twinLeft - left) * weight
                    rightValue += (twinRight - rightValue) * weight
                }

                out0?[produced] = left
                out1?[produced] = rightValue
                playhead += step
                // Si sottrae la lunghezza invece di tornare all'inizio: la parte frazionaria che
                // ha scavalcato la fine resta, e dopo mille giri il loop è ancora in battuta.
                if playhead >= wrapPoint { playhead -= loopLength }
                produced += 1
            }

            if playhead >= limit {
                // Fine della traccia: si ferma qui, come un piatto che arriva in fondo al solco.
                playhead = limit
                playing.store(false, ordering: .relaxed)
                endReached.store(true, ordering: .relaxed)
            }
        }

        if produced < frameCount {
            var index = produced
            while index < frameCount {
                out0?[index] = 0
                out1?[index] = 0
                index += 1
            }
        }

        scratch.pointee.playhead = playhead
        _ = snapshotSequence.wrappingAdd(1, ordering: .relaxed)
        playheadBits.store(playhead.bitPattern, ordering: .releasing)
        sampleTimeBits.store((sampleTime + Double(frameCount)).bitPattern, ordering: .releasing)
        _ = snapshotSequence.wrappingAdd(1, ordering: .releasing)
        isSilence.pointee = ObjCBool(produced == 0)
        // Per ultimo: il main legge questo contatore per sapere che il descrittore vecchio non è
        // più in uso, quindi va alzato quando il render ha davvero finito di leggerlo.
        _ = renderTick.wrappingAdd(1, ordering: .releasing)
        return noErr
    }

    /// Adotta il descrittore pubblicato dal main, se è cambiato. Copiarlo nello scratch evita di
    /// rileggere memoria condivisa a ogni sample.
    private func adoptTrackRef() {
        let bits = trackRefBits.load(ordering: .acquiring)
        guard bits != scratch.pointee.refBits else { return }
        scratch.pointee.refBits = bits

        if let pointer = UnsafeMutablePointer<DeckTrackRef>(bitPattern: bits) {
            scratch.pointee.ref = pointer.pointee
        } else {
            // Deck svuotato. I campi si azzerano a mano invece di assegnare un valore statico:
            // il primo accesso a una `static let` farebbe partire l'inizializzazione lazy, che
            // nel callback è una chiamata di runtime in più.
            scratch.pointee.ref.left = nil
            scratch.pointee.ref.right = nil
            scratch.pointee.ref.frameCount = 0
            scratch.pointee.ref.sampleRate = 0
        }
        // La posizione pubblicata non si tocca qui: la scrive la fine del render, quando un
        // eventuale seek arrivato nello stesso istante è già stato adottato.
        scratch.pointee.playhead = 0
    }

    private func adoptSeek() {
        let counter = seekCounter.load(ordering: .acquiring)
        guard counter != scratch.pointee.seenSeek else { return }
        scratch.pointee.seenSeek = counter
        scratch.pointee.playhead = Double(bitPattern: seekTargetBits.load(ordering: .relaxed))
    }

    /// Adotta il loop pubblicato dal main. Se la scrittura è a metà si tiene quello di prima e si
    /// riprova al buffer dopo: aspettare, qui, non si può.
    private func adoptLoop() {
        let sequence = loopSequence.load(ordering: .acquiring)
        guard sequence != scratch.pointee.seenLoop, sequence & 1 == 0 else { return }
        let start = Double(bitPattern: loopStartBits.load(ordering: .acquiring))
        let length = Double(bitPattern: loopLengthBits.load(ordering: .acquiring))
        guard loopSequence.load(ordering: .relaxed) == sequence else { return }

        let oldStart = scratch.pointee.loopStart
        let oldLength = scratch.pointee.loopLength
        scratch.pointee.seenLoop = sequence
        scratch.pointee.loopStart = start
        scratch.pointee.loopLength = length

        // Loop accorciato mentre la testina era nella parte tagliata: rientra di un numero intero
        // di giri, così resta in battuta. Farlo dal main non sarebbe sicuro — fra la lettura della
        // posizione e l'adozione passa un buffer, che può bastare a scavalcare la fine nuova.
        let playhead = scratch.pointee.playhead
        guard length > 0, oldLength > 0,
              playhead >= oldStart, playhead < oldStart + oldLength,
              playhead >= start + length
        else { return }
        scratch.pointee.playhead = playhead
            - ((playhead - start) / length).rounded(.down) * length
    }

    private func adoptShift() {
        // Prima una lettura semplice: quasi sempre non c'è niente, e lo scambio è una scrittura.
        guard pendingShiftBits.load(ordering: .relaxed) != 0 else { return }
        let shift = Double(bitPattern: pendingShiftBits.exchange(0, ordering: .relaxed))
        let playhead = scratch.pointee.playhead
        var target = max(0, playhead + shift)

        // Dentro un loop si resta dentro: un colpetto di nudge sull'ultimo quarto non deve farne
        // uscire.
        let length = scratch.pointee.loopLength
        let end = scratch.pointee.loopStart + length
        if length > 0, playhead < end, target >= end { target -= length }
        scratch.pointee.playhead = target
    }
}
