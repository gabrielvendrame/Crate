import AVFoundation
import Foundation

public enum AudioConverterError: LocalizedError {
    case conversionFailed(String)

    public var errorDescription: String? {
        switch self {
        case .conversionFailed(let detail):
            "Conversione audio fallita: \(detail)"
        }
    }
}

/// Porta in un contenitore leggibile i file che AVFoundation non apre.
///
/// Succede quando YouTube serve solo Opus in WebM. La conversione va in **ALAC**, che è lossless:
/// ricomprimere in un formato con perdita sommerebbe una seconda degradazione a quella già subita
/// dalla sorgente.
public struct AudioConverter: Sendable {
    private let locator: ToolLocator

    public init(locator: ToolLocator) {
        self.locator = locator
    }

    /// Prova ad aprire il file: è la stessa domanda che si porrà il deck al caricamento, quindi la
    /// risposta più affidabile è provarci davvero invece di indovinare dall'estensione.
    ///
    /// **Aprirlo non basta, bisogna leggerne un pezzo**: ci sono FLAC — quelli scritti a blocchi
    /// molto corti — di cui AVFoundation accetta l'intestazione e dà pure la durata, per poi
    /// rifiutarsi alla prima lettura. Fermandosi all'apertura entravano in libreria muti.
    public static func isNativelyDecodable(_ url: URL) -> Bool {
        guard let file = try? AVAudioFile(forReading: url),
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 4096),
              (try? file.read(into: buffer)) != nil
        else { return false }
        return buffer.frameLength > 0
    }

    public func convertToALAC(source: URL, destination: URL) async throws -> URL {
        let ffmpeg = try locator.require(.ffmpeg)
        let result = try await ProcessRunner.run(
            executable: ffmpeg,
            arguments: [
                "-nostdin",
                "-loglevel", "error",
                "-y",
                "-i", source.path,
                "-vn",                  // scarta l'eventuale copertina incorporata
                "-c:a", "alac",
                destination.path,
            ]
        )
        guard result.didSucceed else {
            throw AudioConverterError.conversionFailed(
                YtDlpRunner.lastMeaningfulLine(result.standardError)
            )
        }
        return destination
    }
}
