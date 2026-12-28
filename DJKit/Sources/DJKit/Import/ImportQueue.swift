import Foundation
import Observation

public enum ImportJobState: Sendable, Equatable {
    case queued
    case fetchingInfo
    case downloading
    case converting
    case importing
    case analyzing
    case finished
    case failed

    public var isTerminal: Bool { self == .finished || self == .failed }
}

public struct ImportJob: Identifiable, Sendable, Equatable {
    public let id: String
    public let source: ImportSource
    public var videoID: String?
    public var displayTitle: String
    public var state: ImportJobState
    public var progress: Double
    public var message: String?

    init(source: ImportSource) {
        self.id = UUID().uuidString
        self.source = source
        self.displayTitle = switch source {
        case .youtube(let input): input
        case .file(let url): url.lastPathComponent
        }
        self.state = .queued
        self.progress = 0
    }
}

public enum ImportError: LocalizedError {
    case notAYouTubeLink
    case alreadyInLibrary(title: String)
    case unreadableFile(name: String)

    public var errorDescription: String? {
        switch self {
        case .notAYouTubeLink:
            "Non sembra un link di YouTube."
        case .alreadyInLibrary(let title):
            "Già in libreria: \(title)"
        case .unreadableFile(let name):
            "«\(name)» non è un file audio che si riesce ad aprire."
        }
    }
}

/// Coda di import, seriale.
///
/// Seriale di proposito: due download in parallelo si contendono la banda senza finire prima, e
/// l'analisi che segue è comunque legata alla CPU. Un lavoro fallito non blocca la coda — viene
/// marcato e si passa al successivo.
@MainActor
@Observable
public final class ImportQueue {
    public private(set) var jobs: [ImportJob] = []

    /// Chiamato quando un brano è entrato in libreria ed è stato analizzato.
    ///
    /// La coda si ferma all'audio: cosa succede dopo — cercare la copertina su Discogs, per
    /// esempio — non la riguarda, e infilarcelo dentro legherebbe l'import a un servizio che
    /// può non essere configurato.
    public var onTrackImported: ((Track) -> Void)?

    private let runner: YtDlpRunner
    private let converter: AudioConverter
    private let repository: TrackRepository
    private let paths: LibraryPaths
    private let analyzer: TrackAnalyzer
    private var isDraining = false

    public init(
        runner: YtDlpRunner,
        converter: AudioConverter,
        repository: TrackRepository,
        paths: LibraryPaths
    ) {
        self.runner = runner
        self.converter = converter
        self.repository = repository
        self.paths = paths
        self.analyzer = TrackAnalyzer(paths: paths, repository: repository)
    }

    public var activeCount: Int {
        jobs.filter { !$0.state.isTerminal }.count
    }

    public func enqueue(_ input: String) {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        jobs.append(ImportJob(source: .youtube(trimmed)))
        drainIfNeeded()
    }

    /// Accoda un file audio del disco. L'originale non viene toccato: in libreria ne entra una copia.
    public func enqueue(fileURL: URL) {
        jobs.append(ImportJob(source: .file(fileURL)))
        drainIfNeeded()
    }

    public func clearFinished() {
        jobs.removeAll { $0.state == .finished }
    }

    public func remove(id: String) {
        jobs.removeAll { $0.id == id && $0.state.isTerminal }
    }

    private func drainIfNeeded() {
        guard !isDraining else { return }
        isDraining = true
        Task {
            while let next = jobs.first(where: { $0.state == .queued }) {
                await process(jobID: next.id)
            }
            isDraining = false
        }
    }

    // MARK: - Esecuzione di un lavoro

    private func process(jobID: String) async {
        guard let source = job(jobID)?.source else { return }
        do {
            update(jobID) { $0.state = .fetchingInfo }
            let track = switch source {
            case .youtube(let input): try await importVideo(input, jobID: jobID)
            case .file(let url): try await importFile(url, jobID: jobID)
            }
            update(jobID) {
                $0.displayTitle = track.displayName
                $0.progress = 1
                $0.state = .finished
                $0.message = nil
            }
            onTrackImported?(track)
        } catch {
            let description = Self.describe(error)
            update(jobID) {
                $0.state = .failed
                $0.message = description
            }
        }
    }

    private func importVideo(_ input: String, jobID: String) async throws -> Track {
        guard let videoID = YouTubeURL.videoID(from: input) else {
            throw ImportError.notAYouTubeLink
        }
        update(jobID) { $0.videoID = videoID }
        try await rejectDuplicate(of: videoID)

        let info = try await runner.fetchInfo(url: YouTubeURL.canonicalURL(videoID: videoID))
        let parsed = MetadataParser.parse(videoTitle: info.title, uploader: info.uploader)

        let track = Track(
            youtubeID: info.id,
            youtubeURL: info.webpageURL,
            title: parsed.title,
            artist: parsed.artist,
            durationSeconds: info.durationSeconds,
            analysisState: .downloading
        )
        // La riga nasce prima del download, che può durare minuti: così in libreria si vede che
        // qualcosa sta arrivando, e se va storto resta scritto perché.
        try await repository.save(track)
        update(jobID) {
            $0.displayTitle = track.displayName
            $0.state = .downloading
        }

        do {
            return try await withWorkingDirectory(for: track) { directory in
                let downloaded = try await self.runner.downloadAudio(
                    url: YouTubeURL.canonicalURL(videoID: videoID),
                    into: directory,
                    onProgress: { [weak self] fraction in
                        Task { @MainActor in
                            self?.update(jobID) { $0.progress = fraction }
                        }
                    }
                )
                return try await self.addToLibrary(track, audio: downloaded, jobID: jobID)
            }
        } catch {
            try? await repository.updateAnalysisState(
                trackID: track.id, to: .failed, error: Self.describe(error)
            )
            throw error
        }
    }

    /// A differenza di un video, qui la riga si scrive **solo quando l'audio è già in libreria**: un
    /// file che non si apre non ha niente da riprovare, e una riga vuota sarebbe solo da cancellare.
    private func importFile(_ url: URL, jobID: String) async throws -> Track {
        // L'impronta legge il file intero: fuori dal main actor.
        let identifier = try await Task.detached(priority: .userInitiated) {
            try LocalAudioFile.identifier(for: url)
        }.value
        try await rejectDuplicate(of: identifier)

        let metadata = await LocalAudioFile.metadata(of: url)
        let track = Track(
            youtubeID: identifier,
            youtubeURL: "",
            title: metadata.title,
            artist: metadata.artist,
            album: metadata.album,
            analysisState: .analyzing
        )
        update(jobID) { $0.displayTitle = track.displayName }

        return try await withWorkingDirectory(for: track) { directory in
            // Si lavora su una copia: l'originale resta dov'è, com'è.
            let copy = directory.appending(path: "originale.\(url.pathExtension.lowercased())")
            try await Task.detached(priority: .userInitiated) {
                try FileManager.default.copyItem(at: url, to: copy)
            }.value
            do {
                return try await self.addToLibrary(track, audio: copy, jobID: jobID)
            } catch is AudioConverterError {
                // Cosa ne pensa ffmpeg di un file che non è audio non aiuta nessuno.
                throw ImportError.unreadableFile(name: url.lastPathComponent)
            }
        }
    }

    // MARK: - Passi comuni

    private func rejectDuplicate(of identifier: String) async throws {
        if let existing = try await repository.track(youtubeID: identifier) {
            throw ImportError.alreadyInLibrary(title: existing.displayName)
        }
    }

    /// Una cartella di lavoro usa e getta: la libreria non deve mai vedere file parziali.
    private func withWorkingDirectory(
        for track: Track, _ work: (URL) async throws -> Track
    ) async throws -> Track {
        let directory = paths.scratchDirectory.appending(path: track.id, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        return try await work(directory)
    }

    /// Dal file pronto alla traccia finita: conversione se serve, spostamento, riga, analisi.
    private func addToLibrary(_ track: Track, audio: URL, jobID: String) async throws -> Track {
        var track = track
        var audio = audio

        // Opus in WebM, per esempio: AVFoundation non lo apre, va portato in ALAC.
        if !AudioConverter.isNativelyDecodable(audio) {
            update(jobID) { $0.state = .converting }
            let converted = audio.deletingLastPathComponent().appending(path: "\(track.id).m4a")
            audio = try await converter.convertToALAC(source: audio, destination: converted)
        }

        update(jobID) { $0.state = .importing }
        try await repository.updateAnalysisState(trackID: track.id, to: .analyzing)

        let fileInfo = try await probe(audio)
        guard fileInfo.frameCount > 0 else { throw AudioDecoderError.emptyFile }
        let filename = paths.audioFilename(
            trackID: track.id,
            fileExtension: audio.pathExtension.isEmpty ? "m4a" : audio.pathExtension
        )
        let finalURL = paths.audioURL(filename: filename)
        try? FileManager.default.removeItem(at: finalURL)
        try FileManager.default.moveItem(at: audio, to: finalURL)

        track.audioFilename = filename
        track.durationSeconds = fileInfo.durationSeconds
        track.sampleRate = fileInfo.sampleRate
        track.channelCount = fileInfo.channelCount
        track.analysisState = .analyzing
        do {
            try await repository.save(track)
        } catch {
            // Senza la riga nessuno saprebbe più di chi è quel file.
            try? FileManager.default.removeItem(at: finalURL)
            throw error
        }

        // Analisi: è l'ultimo passo perché è l'unico che si può rifare da solo in seguito, e una
        // traccia senza waveform resta comunque in libreria.
        update(jobID) {
            $0.displayTitle = track.displayName
            $0.state = .analyzing
            $0.progress = 0
        }
        return try await analyzer.analyze(track: track) { [weak self] fraction in
            Task { @MainActor in
                self?.update(jobID) { $0.progress = fraction }
            }
        }
    }

    private static func describe(_ error: Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    }

    /// Apertura e lettura dell'intestazione fuori dal main actor: è I/O su disco.
    private nonisolated func probe(_ url: URL) async throws -> AudioFileInfo {
        try await Task.detached(priority: .userInitiated) {
            try AudioFileInfo.read(from: url)
        }.value
    }

    private func job(_ id: String) -> ImportJob? {
        jobs.first { $0.id == id }
    }

    private func update(_ id: String, _ transform: (inout ImportJob) -> Void) {
        guard let index = jobs.firstIndex(where: { $0.id == id }) else { return }
        transform(&jobs[index])
    }
}
