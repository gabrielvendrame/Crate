import AVFoundation
import CryptoKit
import Foundation

/// Un file audio scelto dal disco: chi è, e cosa dice di sé.
public enum LocalAudioFile {

    /// L'identificativo con cui entra in tabella, nella colonna che per gli altri brani porta quello
    /// di YouTube.
    ///
    /// È l'impronta del **contenuto** e non il nome: la colonna è unica, quindi lo stesso mp3
    /// ricaricato da un'altra cartella, o rinominato, si riconosce come doppione. Il prefisso ha i
    /// due punti, che un identificativo di YouTube non può contenere.
    public static func identifier(for url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hash = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            hash.update(data: chunk)
        }
        return Track.localFilePrefix + hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Titolo, artista e album: prima i tag del file, poi il nome.
    public static func metadata(of url: URL) async -> (title: String, artist: String, album: String) {
        let items = (try? await AVURLAsset(url: url).load(.commonMetadata)) ?? []
        func value(_ identifier: AVMetadataIdentifier) async -> String {
            guard let item = AVMetadataItem.metadataItems(
                from: items, filteredByIdentifier: identifier
            ).first else { return "" }
            let text = (try? await item.load(.stringValue)) ?? ""
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let title = await value(.commonIdentifierTitle)
        let artist = await value(.commonIdentifierArtist)
        let album = await value(.commonIdentifierAlbumName)

        let fromName = parse(filename: url.deletingPathExtension().lastPathComponent)
        guard !title.isEmpty else {
            return (fromName.title, artist.isEmpty ? fromName.artist : artist, album)
        }
        // Col titolo nei tag il nome del file serve solo per l'artista, e solo se è davvero un
        // «Artista - Titolo».
        return (title, artist.isEmpty ? fromName.artist : artist, album)
    }

    /// Dal nome del file. È lo stesso mestiere del titolo di un video, con in più il numero di
    /// traccia davanti e i trattini bassi al posto degli spazi.
    static func parse(filename: String) -> ParsedMetadata {
        var text = filename
        if !text.contains(" ") { text = text.replacingOccurrences(of: "_", with: " ") }
        // «01 - », «03. », «7) »: il numero va tolto solo se è chiaramente un numero di traccia,
        // o «808 State» resterebbe senza nome e «99 Luftballons» senza palloncini.
        text = text.replacingOccurrences(
            of: #"^\s*(0\d[\s.)-]+|\d{1,2}\s*[.)-]\s+)(?=\S)"#, with: "", options: .regularExpression
        )
        return MetadataParser.parse(videoTitle: text)
    }
}
