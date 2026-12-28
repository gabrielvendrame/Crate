import AVFoundation
import Testing
@testable import DJKit

/// Buffer di uscita finto: fa girare il render callback senza device audio, come lo chiamerebbe
/// `AVAudioSourceNode`. È il modo di verificare il varispeed e il playhead con `swift test`,
/// senza dipendere dall'hardware.
private final class RenderProbe {
    let capacity: Int
    private let list: UnsafeMutableAudioBufferListPointer
    private let left: UnsafeMutablePointer<Float>
    private let right: UnsafeMutablePointer<Float>

    init(capacity: Int) {
        self.capacity = capacity
        list = AudioBufferList.allocate(maximumBuffers: 2)
        left = .allocate(capacity: capacity)
        right = .allocate(capacity: capacity)
        left.initialize(repeating: .nan, count: capacity)
        right.initialize(repeating: .nan, count: capacity)
        let bytes = UInt32(capacity * MemoryLayout<Float>.size)
        list[0] = AudioBuffer(
            mNumberChannels: 1, mDataByteSize: bytes, mData: UnsafeMutableRawPointer(left)
        )
        list[1] = AudioBuffer(
            mNumberChannels: 1, mDataByteSize: bytes, mData: UnsafeMutableRawPointer(right)
        )
    }

    deinit {
        left.deallocate()
        right.deallocate()
        free(list.unsafeMutablePointer)
    }

    /// Restituisce il flag di silenzio che il callback ha alzato.
    @discardableResult
    func render(_ state: DeckRenderState, frames: Int? = nil, sampleTime: Double = 0) -> Bool {
        var silence = ObjCBool(false)
        _ = withUnsafeMutablePointer(to: &silence) { flag in
            state.render(
                frameCount: frames ?? capacity,
                into: list.unsafeMutablePointer,
                isSilence: flag,
                sampleTime: sampleTime
            )
        }
        return silence.boolValue
    }

    func left(_ index: Int) -> Float { left[index] }
    func right(_ index: Int) -> Float { right[index] }
}

/// Tiene in vita traccia e descrittore per la durata di un test, come fa `DeckEngine` sul main.
private final class LoadedFixture {
    let track: DecodedTrack
    let reference: UnsafeMutablePointer<DeckTrackRef>

    init(frameCount: Int, channels: Int = 2, baseStep: Double = 1, sampleRate: Double = 44_100) {
        let data = (0..<channels).map { channel in
            (0..<frameCount).map { Float($0) * (channel == 0 ? 1 : -1) }
        }
        track = DecodedTrack(
            audio: DecodedAudio(channels: data, sampleRate: sampleRate, frameCount: frameCount)
        )
        reference = .allocate(capacity: 1)
        reference.initialize(
            to: DeckTrackRef(
                left: track.base(ofChannel: 0),
                right: track.channelCount > 1 ? track.base(ofChannel: 1) : nil,
                frameCount: track.frameCount,
                baseStep: baseStep,
                sampleRate: sampleRate
            )
        )
    }

    deinit {
        reference.deinitialize(count: 1)
        reference.deallocate()
    }

    var bits: UInt { UInt(bitPattern: UnsafeMutableRawPointer(reference)) }
}

@Suite("Render callback del deck")
struct DeckRenderStateTests {
    private func prepared(
        _ fixture: LoadedFixture,
        playing: Bool = true,
        fromFrame: Double = 0
    ) -> DeckRenderState {
        let state = DeckRenderState()
        _ = state.exchangeTrackRef(fixture.bits)
        state.requestSeek(toFrame: fromFrame)
        state.setPlaying(playing)
        return state
    }

    @Test("A pitch zero esce il sample esatto, uno per frame")
    func unityRate() {
        let fixture = LoadedFixture(frameCount: 1024)
        let state = prepared(fixture)
        let probe = RenderProbe(capacity: 128)

        #expect(probe.render(state) == false)
        for index in 0..<128 {
            #expect(probe.left(index) == Float(index))
            #expect(probe.right(index) == -Float(index))
        }
        #expect(abs(state.playheadFrame - 128) < 1e-9)
    }

    @Test("Il playhead riprende da dove il buffer precedente si era fermato")
    func continuesAcrossBuffers() {
        let fixture = LoadedFixture(frameCount: 1024)
        let state = prepared(fixture)
        let probe = RenderProbe(capacity: 64)

        probe.render(state)
        probe.render(state)
        #expect(probe.left(0) == 64)
        #expect(abs(state.playheadFrame - 128) < 1e-9)
    }

    /// Il varispeed **è** il passo del playhead: a +8% il rate vale 1,08 e il playhead consuma
    /// 1,08 frame di traccia per ogni frame di uscita. Su una rampa l'interpolazione è esatta,
    /// quindi il valore atteso si può scrivere in chiaro.
    @Test("Il rate cambia il passo del playhead, non la catena audio", arguments: [0.5, 1.08, 2.0])
    func varispeed(rate: Double) {
        let fixture = LoadedFixture(frameCount: 4096)
        let state = prepared(fixture, fromFrame: 100)
        state.setRate(rate)
        let probe = RenderProbe(capacity: 64)

        probe.render(state)
        for index in 0..<64 {
            let expected = Float(100 + rate * Double(index))
            #expect(abs(probe.left(index) - expected) < 0.01)
        }
        #expect(abs(state.playheadFrame - (100 + rate * 64)) < 1e-6)
    }

    /// Il resampling verso il device è lo stesso meccanismo: un file a 44,1 kHz su un grafo a
    /// 48 kHz avanza di 0,919 frame per frame di uscita, senza nessun nodo in più.
    @Test("La conversione di frequenza passa dallo stesso passo frazionario")
    func sampleRateConversion() {
        let fixture = LoadedFixture(frameCount: 4096, baseStep: 44_100 / 48_000)
        let state = prepared(fixture, fromFrame: 10)
        let probe = RenderProbe(capacity: 32)

        probe.render(state)
        for index in 0..<32 {
            let expected = Float(10 + 44_100 / 48_000 * Double(index))
            #expect(abs(probe.left(index) - expected) < 0.01)
        }
    }

    @Test("In pausa esce silenzio e la posizione non si muove")
    func pausedIsSilent() {
        let fixture = LoadedFixture(frameCount: 1024)
        let state = prepared(fixture, playing: false, fromFrame: 200)
        let probe = RenderProbe(capacity: 32)

        #expect(probe.render(state) == true)
        for index in 0..<32 { #expect(probe.left(index) == 0) }
        #expect(abs(state.playheadFrame - 200) < 1e-9)
    }

    @Test("Un deck vuoto non suona niente")
    func emptyDeckIsSilent() {
        let state = DeckRenderState()
        state.setPlaying(true)
        let probe = RenderProbe(capacity: 16)

        #expect(probe.render(state) == true)
        for index in 0..<16 { #expect(probe.left(index) == 0) }
    }

    @Test("Alla fine della traccia si ferma da sé e azzera il resto del buffer")
    func stopsAtEnd() {
        let fixture = LoadedFixture(frameCount: 100)
        let state = prepared(fixture, fromFrame: 90)
        let probe = RenderProbe(capacity: 32)

        probe.render(state)
        #expect(probe.left(9) == 99)
        #expect(probe.left(10) == 0, "oltre la fine il buffer va azzerato, non lasciato sporco")
        #expect(probe.left(31) == 0)
        #expect(state.isPlaying == false)
        #expect(state.hasReachedEnd == true)
        #expect(abs(state.playheadFrame - 100) < 1e-9)
    }

    @Test("Il seek viene adottato al buffer successivo e visto subito dalla UI")
    func seekIsAdopted() {
        let fixture = LoadedFixture(frameCount: 4096)
        let state = prepared(fixture)
        let probe = RenderProbe(capacity: 16)

        probe.render(state)
        state.requestSeek(toFrame: 500)
        // La posizione pubblicata cambia prima del render: la testina nella UI non aspetta il
        // buffer successivo per seguire il dito.
        #expect(abs(state.playheadFrame - 500) < 1e-9)

        probe.render(state)
        #expect(probe.left(0) == 500)
        #expect(abs(state.playheadFrame - 516) < 1e-9)
    }

    @Test("Cambiare traccia riparte da zero senza sporcare la nuova")
    func trackSwapRestarts() {
        let first = LoadedFixture(frameCount: 1024)
        let second = LoadedFixture(frameCount: 1024)
        let state = prepared(first, fromFrame: 700)
        let probe = RenderProbe(capacity: 8)

        probe.render(state)
        #expect(probe.left(0) == 700)

        let previous = state.exchangeTrackRef(second.bits)
        #expect(previous == first.bits, "lo scambio restituisce il descrittore da mandare in pensione")
        state.setPlaying(true)
        probe.render(state)
        #expect(probe.left(0) == 0)
    }

    @Test("Un file mono esce su entrambi i canali")
    func monoFeedsBothChannels() {
        let fixture = LoadedFixture(frameCount: 512, channels: 1)
        let state = prepared(fixture)
        let probe = RenderProbe(capacity: 16)

        probe.render(state)
        for index in 0..<16 {
            #expect(probe.left(index) == Float(index))
            #expect(probe.right(index) == Float(index))
        }
    }

    @Test("Il contatore di render avanza a ogni buffer, anche in pausa")
    func tickAdvances() {
        let fixture = LoadedFixture(frameCount: 512)
        let state = prepared(fixture, playing: false)
        let probe = RenderProbe(capacity: 8)

        let before = state.tick
        probe.render(state)
        probe.render(state)
        #expect(state.tick == before + 2, "è il segnale che il main aspetta per liberare la traccia vecchia")
    }

    // MARK: - Loop

    /// Il loop corto sta sotto la durata della dissolvenza, quindi il taglio è netto e i valori
    /// attesi si scrivono in chiaro.
    @Test("Alla fine del loop si torna all'inizio, sul sample giusto")
    func loopWraps() {
        let fixture = LoadedFixture(frameCount: 4096)
        let state = prepared(fixture, fromFrame: 390)
        state.setLoop(startFrame: 300, lengthFrames: 100)
        let probe = RenderProbe(capacity: 128)

        probe.render(state)
        #expect(probe.left(9) == 399)
        #expect(probe.left(10) == 300)
        #expect(probe.left(109) == 399)
        #expect(probe.left(110) == 300)
        #expect(abs(state.playheadFrame - 318) < 1e-9)
    }

    /// È il motivo per cui si sottrae la lunghezza invece di riportare la testina all'inizio: con
    /// un passo frazionario ogni giro perderebbe un pezzetto, e dopo un minuto il loop sarebbe
    /// fuori fase con l'altro deck.
    @Test("Dopo molti giri a pitch frazionario il loop non ha perso niente")
    func loopKeepsPhase() {
        let fixture = LoadedFixture(frameCount: 4096)
        let state = prepared(fixture, fromFrame: 300)
        state.setRate(1.037)
        state.setLoop(startFrame: 300, lengthFrames: 250)
        let probe = RenderProbe(capacity: 512)

        for _ in 0..<400 { probe.render(state) }
        let travelled = 1.037 * 512 * 400
        let expected = 300 + travelled.truncatingRemainder(dividingBy: 250)
        #expect(abs(state.playheadFrame - expected) < 1e-4)
    }

    @Test("Il salto del loop è continuo: niente schiocco a ogni giro")
    func loopCrossfades() {
        let fixture = LoadedFixture(frameCount: 8192)
        let state = prepared(fixture, fromFrame: 1_900)
        state.setLoop(startFrame: 1_000, lengthFrames: 1_000)
        let probe = RenderProbe(capacity: 256)

        probe.render(state)
        // Sul taglio netto fra 1999 e 1000 ci sarebbero 999 di salto.
        for index in 1..<256 {
            #expect(abs(probe.left(index) - probe.left(index - 1)) < 10)
        }
        #expect(probe.left(100) == 1_000)
        #expect(probe.right(100) == -1_000)
    }

    @Test("Una testina oltre la fine del loop non viene riportata dentro")
    func loopDoesNotCaptureFromOutside() {
        let fixture = LoadedFixture(frameCount: 4096)
        let state = prepared(fixture, fromFrame: 900)
        state.setLoop(startFrame: 300, lengthFrames: 100)
        let probe = RenderProbe(capacity: 32)

        probe.render(state)
        #expect(probe.left(0) == 900)
        #expect(abs(state.playheadFrame - 932) < 1e-9)
    }

    @Test("Spento il loop, si prosegue oltre la fine")
    func loopReleases() {
        let fixture = LoadedFixture(frameCount: 4096)
        let state = prepared(fixture, fromFrame: 390)
        state.setLoop(startFrame: 300, lengthFrames: 100)
        let probe = RenderProbe(capacity: 64)
        probe.render(state)
        #expect(abs(state.playheadFrame - 354) < 1e-9)

        state.setLoop(startFrame: 0, lengthFrames: 0)
        probe.render(state)
        #expect(abs(state.playheadFrame - 418) < 1e-9)
    }

    @Test("Accorciando il loop la testina rientra di giri interi, non all'inizio")
    func shrinkingLoopKeepsThePhase() {
        let fixture = LoadedFixture(frameCount: 4096)
        let state = prepared(fixture, fromFrame: 300)
        state.setLoop(startFrame: 300, lengthFrames: 160)
        let probe = RenderProbe(capacity: 130)
        probe.render(state)
        #expect(abs(state.playheadFrame - 430) < 1e-9)

        // 130 frame dentro, il loop diventa di 40: tre giri interi più 10.
        state.setLoop(startFrame: 300, lengthFrames: 40)
        probe.render(state, frames: 1)
        #expect(probe.left(0) == 310)
    }

    // MARK: - Spostamento relativo

    @Test("Lo spostamento relativo parte da dove il callback è arrivato davvero")
    func shiftIsRelativeToTheAudioThread() {
        let fixture = LoadedFixture(frameCount: 4096)
        let state = prepared(fixture, fromFrame: 1_000)
        let probe = RenderProbe(capacity: 64)
        probe.render(state)

        state.requestShift(byFrames: 100)
        state.requestShift(byFrames: -30)
        probe.render(state)
        #expect(probe.left(0) == 1_134, "due richieste prima dello stesso buffer si sommano")

        probe.render(state)
        #expect(probe.left(0) == 1_198, "e si applicano una volta sola")
    }

    @Test("Un seek cancella lo spostamento che riguardava la posizione di prima")
    func seekDropsPendingShift() {
        let fixture = LoadedFixture(frameCount: 4096)
        let state = prepared(fixture)
        let probe = RenderProbe(capacity: 16)
        state.requestShift(byFrames: 500)
        state.requestSeek(toFrame: 200)
        probe.render(state)
        #expect(probe.left(0) == 200)
    }

    @Test("Uno spostamento non fa uscire dal loop né prima dell'inizio della traccia")
    func shiftRespectsBounds() {
        let fixture = LoadedFixture(frameCount: 4096)
        let probe = RenderProbe(capacity: 1)

        let looping = prepared(fixture, fromFrame: 390)
        looping.setLoop(startFrame: 300, lengthFrames: 100)
        looping.requestShift(byFrames: 20)
        probe.render(looping)
        #expect(probe.left(0) == 310)

        let atStart = prepared(fixture, fromFrame: 5)
        atStart.requestShift(byFrames: -50)
        probe.render(atStart)
        #expect(probe.left(0) == 0)
    }

    @Test("La fotografia lega la posizione all'istante del grafo")
    func snapshotCarriesTheTime() throws {
        let fixture = LoadedFixture(frameCount: 4096)
        let state = prepared(fixture, fromFrame: 10)
        let probe = RenderProbe(capacity: 32)
        probe.render(state, sampleTime: 9_000)

        let snapshot = try #require(state.snapshot())
        #expect(snapshot.playheadFrame == 42)
        #expect(snapshot.sampleTime == 9_032, "è l'istante del buffer successivo")
    }
}
