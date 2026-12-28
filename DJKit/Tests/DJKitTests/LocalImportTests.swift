import AVFoundation
import Foundation
import Testing
@testable import DJKit

@Suite("Import di un file dal disco")
@MainActor
struct LocalImportTests {

    @Test("Artista e titolo dal nome del file", arguments: [
        ("Paul Johnson - Get Get Down", "Paul Johnson", "Get Get Down"),
        ("01 - Alkemy - Get Into The Music", "Alkemy", "Get Into The Music"),
        ("03. Alkemy - Get Into The Music (Dub Mix)", "Alkemy", "Get Into The Music (Dub Mix)"),
        ("07 Alkemy - Get Into The Music", "Alkemy", "Get Into The Music"),
        ("Alkemy_-_Get_Into_The_Music", "Alkemy", "Get Into The Music"),
        ("808 State - Pacific", "808 State", "Pacific"),
        ("99 Luftballons", "", "99 Luftballons"),
        ("senza trattino", "", "senza trattino"),
    ])
    func filenames(name: String, artist: String, title: String) {
        let parsed = LocalAudioFile.parse(filename: name)
        #expect(parsed.artist == artist)
        #expect(parsed.title == title)
    }

    @Test("Un file che si apre ma non si legge va convertito, uno sano no")
    func readableNotJustOpenable() throws {
        let folder = URL(filePath: NSTemporaryDirectory())
            .appending(path: "CrateTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let healthy = folder.appending(path: "sano.flac")
        do {
            let file = try AVAudioFile(forWriting: healthy, settings: [
                AVFormatIDKey: kAudioFormatFLAC, AVSampleRateKey: 44_100, AVNumberOfChannelsKey: 2,
                AVLinearPCMBitDepthKey: 16,
            ])
            let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 44_100)!
            buffer.frameLength = 44_100
            try file.write(from: buffer)
        }
        #expect(AudioConverter.isNativelyDecodable(healthy))

        // Blocchi da 47 campioni dichiarati nello STREAMINFO, come li scrive un certo ffmpeg:
        // AVFoundation apre il file, ne dà la durata, e fallisce alla prima lettura.
        var data = try Data(contentsOf: healthy)
        data.replaceSubrange(8..<12, with: [0x00, 0x2F, 0x00, 0x2F])
        let unreadable = folder.appending(path: "blocchi-corti.flac")
        try data.write(to: unreadable)
        #expect((try? AVAudioFile(forReading: unreadable)) != nil)
        #expect(!AudioConverter.isNativelyDecodable(unreadable))
    }

    // MARK: - Dalla coda alla libreria

    private struct Library {
        let root: URL
        let paths: LibraryPaths
        let repository: TrackRepository
        let queue: ImportQueue
    }

    private func makeLibrary() throws -> Library {
        let root = URL(filePath: NSTemporaryDirectory())
            .appending(path: "CrateTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        let paths = LibraryPaths(root: root.appending(path: "Libreria", directoryHint: .isDirectory))
        try paths.createDirectories()
        let repository = TrackRepository(database: try AppDatabase.inMemory())
        let locator = ToolLocator(paths: paths)
        let queue = ImportQueue(
            runner: YtDlpRunner(locator: locator),
            converter: AudioConverter(locator: locator),
            repository: repository,
            paths: paths
        )
        return Library(root: root, paths: paths, repository: repository, queue: queue)
    }

    private func writeTone(to url: URL, frequency: Double = 440) throws {
        let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 88_200)!
        buffer.frameLength = 88_200
        for channel in 0..<2 {
            for frame in 0..<88_200 {
                buffer.floatChannelData![channel][frame] =
                    Float(0.5 * sin(2 * .pi * frequency * Double(frame) / 44_100))
            }
        }
        try AVAudioFile(forWriting: url, settings: format.settings).write(from: buffer)
    }

    private func finish(_ queue: ImportQueue) async throws {
        let deadline = ContinuousClock.now + .seconds(20)
        while queue.activeCount > 0 {
            try #require(ContinuousClock.now < deadline, "la coda non finisce")
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    @Test("Entra in libreria una copia, analizzata, e l'originale resta com'era")
    func importsCopy() async throws {
        let library = try makeLibrary()
        defer { try? FileManager.default.removeItem(at: library.root) }
        let original = library.root.appending(path: "Alkemy - Get Into The Music.wav")
        try writeTone(to: original)
        let before = try Data(contentsOf: original)

        var imported: [Track] = []
        library.queue.onTrackImported = { imported.append($0) }
        library.queue.enqueue(fileURL: original)
        try await finish(library.queue)

        #expect(library.queue.jobs.first?.state == .finished)
        #expect(imported.count == 1)
        let track = try #require(try await library.repository.allTracks().first)
        #expect(track.isLocalFile)
        #expect(track.artist == "Alkemy")
        #expect(track.title == "Get Into The Music")
        #expect(track.youtubeURL.isEmpty)
        #expect(track.analysisState == .ready)
        #expect(abs(track.durationSeconds - 2) < 0.01)
        let filename = try #require(track.audioFilename)
        #expect(FileManager.default.fileExists(atPath: library.paths.audioURL(filename: filename).path))
        #expect(track.peaksFilename != nil)

        #expect(try Data(contentsOf: original) == before)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: library.paths.scratchDirectory.path)
        #expect(leftovers.isEmpty)
    }

    @Test("Lo stesso file con un altro nome è un doppione")
    func rejectsDuplicates() async throws {
        let library = try makeLibrary()
        defer { try? FileManager.default.removeItem(at: library.root) }
        let first = library.root.appending(path: "uno.wav")
        let second = library.root.appending(path: "due.wav")
        let other = library.root.appending(path: "tre.wav")
        try writeTone(to: first)
        try FileManager.default.copyItem(at: first, to: second)
        try writeTone(to: other, frequency: 330)

        for url in [first, second, other] { library.queue.enqueue(fileURL: url) }
        try await finish(library.queue)

        #expect(library.queue.jobs.map(\.state) == [.finished, .failed, .finished])
        #expect(library.queue.jobs[1].message?.contains("Già in libreria") == true)
        #expect(try await library.repository.allTracks().count == 2)
    }

    @Test("Un file che non è audio dà un errore e non lascia niente in giro")
    func rejectsGarbage() async throws {
        let library = try makeLibrary()
        defer { try? FileManager.default.removeItem(at: library.root) }
        let fake = library.root.appending(path: "finto.mp3")
        try Data("non sono musica".utf8).write(to: fake)

        library.queue.enqueue(fileURL: fake)
        library.queue.enqueue(fileURL: library.root.appending(path: "non-esiste.mp3"))
        try await finish(library.queue)

        #expect(library.queue.jobs.map(\.state) == [.failed, .failed])
        #expect(try await library.repository.allTracks().isEmpty)
        let audio = try FileManager.default.contentsOfDirectory(atPath: library.paths.audioDirectory.path)
        #expect(audio.isEmpty)
    }

    @Test("L'impronta del file non sporca la ricerca")
    func hashIsNotSearchable() {
        let track = Track(youtubeID: "file:deadbeef808", youtubeURL: "", title: "Pacific")
        #expect(LibraryFilter(text: "808").apply(to: [track]).isEmpty)
        #expect(LibraryFilter(text: "pacific").apply(to: [track]).count == 1)
    }
}
