import Foundation

/// Un link a una pagina di Discogs.
///
/// Le pagine di un disco sono di due specie, e i link si somigliano: **release** è un'edizione
/// precisa — quella stampa, di quell'anno —, **master** è il disco in sé, che raccoglie tutte le sue
/// edizioni. Hanno numerazioni separate, quindi il numero da solo non basta: lo stesso numero è un
/// disco diverso nell'una e nell'altra.
public enum DiscogsLink: Equatable, Sendable {
    case release(Int)
    case master(Int)

    /// Riconosce ciò che si copia davvero: l'indirizzo della pagina, con o senza lingua e con o
    /// senza il titolo in coda, il codice `[r123]` che Discogs mostra accanto al disco, e il link
    /// alla pagina di vendita di un'edizione. `nil` per tutto il resto — un artista, un'etichetta,
    /// un altro sito.
    public init?(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)

        if let code = trimmed.wholeMatch(of: /\[?([rm])(\d+)\]?/.ignoresCase()) {
            self.init(kind: code.1.lowercased() == "r" ? "release" : "master", digits: code.2)
            return
        }

        let address = trimmed.contains("://") ? trimmed : "https://" + trimmed
        guard let components = URLComponents(string: address),
              let host = components.host?.lowercased(),
              host == "discogs.com" || host.hasSuffix(".discogs.com")
        else { return nil }

        let path = components.path.split(separator: "/").map(String.init)
        guard let index = path.firstIndex(where: { Self.kinds.contains($0.lowercased()) }),
              index + 1 < path.count
        else { return nil }
        // «452821-Alkemy-Get-Into-The-Music»: il numero è l'inizio, il resto è per chi legge.
        self.init(kind: path[index].lowercased(), digits: path[index + 1].prefix { $0.isASCII && $0.isNumber })
    }

    /// Al singolare nelle pagine, al plurale nelle API.
    private static let kinds: Set<String> = ["release", "releases", "master", "masters"]

    private init?(kind: String, digits: Substring) {
        guard let id = Int(digits), id > 0 else { return nil }
        self = kind.hasPrefix("release") ? .release(id) : .master(id)
    }
}
