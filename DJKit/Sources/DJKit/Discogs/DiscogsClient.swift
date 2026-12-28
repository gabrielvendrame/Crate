import Foundation

public enum DiscogsError: LocalizedError {
    case missingToken
    case invalidToken
    case rateLimited
    case notFound
    case unsupportedLink
    case noCover
    case httpStatus(Int)
    case transport(String)
    case malformedResponse

    public var errorDescription: String? {
        switch self {
        case .missingToken:
            "Manca il token di Discogs: mettilo nelle impostazioni (⌘,)."
        case .invalidToken:
            "Discogs ha rifiutato il token: controlla di averlo copiato per intero."
        case .rateLimited:
            "Discogs ha messo un limite alle richieste: riprova fra un minuto."
        case .notFound:
            "Su Discogs quel disco non c'è: controlla di aver copiato il link per intero."
        case .unsupportedLink:
            "Non è la pagina di un disco: serve un link di Discogs con dentro /release/ o /master/."
        case .noCover:
            "Quella pagina di Discogs non ha una copertina: prova con un'altra edizione dello stesso disco."
        case .httpStatus(let code):
            "Discogs ha risposto \(code)."
        case .transport(let detail):
            "Non riesco a raggiungere Discogs: \(detail)"
        case .malformedResponse:
            "La risposta di Discogs non è nel formato atteso."
        }
    }
}

/// Il minimo che serve delle API di Discogs: cercare edizioni, leggerne una dal suo link e scaricarne
/// la copertina.
///
/// **Richiede un token personale**, ed è il motivo per cui il confine «nessun account» di
/// `CLAUDE.md` si è spostato: senza autenticazione Discogs non restituisce gli URL delle immagini,
/// che sono esattamente la cosa che serve. Il token lo genera Gabriel dal suo profilo e lo incolla
/// nell'app; non esce da questa macchina se non verso `api.discogs.com`.
public struct DiscogsClient: Sendable {
    /// Discogs chiede uno User-Agent che identifichi l'applicazione, e rifiuta quelli generici.
    static let userAgent = "Crate/1.0 (+local vinyl set preparation tool)"
    static let endpoint = URL(string: "https://api.discogs.com")!
    static let searchEndpoint = endpoint.appending(path: "database/search")

    private let token: String
    private let session: URLSession

    public init(token: String, session: URLSession = .shared) {
        self.token = token
        self.session = session
    }

    /// Esegue i tentativi in ordine e restituisce i risultati del primo che ne produce.
    ///
    /// Si ferma al primo con risultati invece di unirli tutti: i tentativi sono ordinati dal più
    /// preciso al più largo, e mescolarli metterebbe accanto al disco giusto altri nove omonimi.
    public func search(
        attempts: [DiscogsQuery.Attempt],
        limit: Int = 12
    ) async throws -> [DiscogsRelease] {
        for attempt in attempts {
            let releases = try await search(attempt, limit: limit)
            if !releases.isEmpty { return releases }
        }
        return []
    }

    public func search(
        _ attempt: DiscogsQuery.Attempt,
        limit: Int = 12
    ) async throws -> [DiscogsRelease] {
        var components = URLComponents(url: Self.searchEndpoint, resolvingAgainstBaseURL: false)!
        var items = attempt.parameters.map { URLQueryItem(name: $0.key, value: $0.value) }
        items.append(URLQueryItem(name: "type", value: "release"))
        items.append(URLQueryItem(name: "per_page", value: String(limit)))
        if attempt.vinylOnly {
            items.append(URLQueryItem(name: "format", value: "Vinyl"))
        }
        // Ordine stabile: senza, due esecuzioni identiche producono URL diversi e il confronto nei
        // test diventa un terno al lotto.
        components.queryItems = items.sorted { $0.name < $1.name }

        let data = try await get(components.url!)
        return try Self.decodeSearch(data)
    }

    /// Il disco di un link incollato a mano: un'edizione precisa o un master.
    ///
    /// Un master può non avere immagini sue; in quel caso la copertina è quella della sua edizione
    /// principale, che è ciò che Discogs stesso mostra sulla pagina.
    public func release(for link: DiscogsLink) async throws -> DiscogsRelease {
        let page = try await Self.decodePage(get(Self.url(for: link)))
        guard page.release.coverURL == nil, case .master = link, let main = page.mainReleaseID else {
            return page.release
        }
        let fallback = try await Self.decodePage(get(Self.url(for: .release(main))))
        return page.release.withImages(of: fallback.release)
    }

    static func url(for link: DiscogsLink) -> URL {
        switch link {
        case .release(let id): endpoint.appending(path: "releases/\(id)")
        case .master(let id): endpoint.appending(path: "masters/\(id)")
        }
    }

    /// Scarica un'immagine di copertina.
    ///
    /// Passa dallo stesso client e con le stesse intestazioni: le immagini di Discogs stanno su un
    /// dominio suo che rifiuta le richieste senza User-Agent.
    public func imageData(from url: URL) async throws -> Data {
        try await get(url)
    }

    // MARK: - Trasporto

    private func get(_ url: URL) async throws -> Data {
        var request = URLRequest(url: url)
        request.setValue("Discogs token=\(token)", forHTTPHeaderField: "Authorization")
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw DiscogsError.transport(error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse else { return data }
        switch http.statusCode {
        case 200..<300: return data
        case 401, 403: throw DiscogsError.invalidToken
        case 404: throw DiscogsError.notFound
        case 429: throw DiscogsError.rateLimited
        default: throw DiscogsError.httpStatus(http.statusCode)
        }
    }

    // MARK: - Decodifica

    /// Separata dal trasporto perché è la parte che si può provare senza rete, su una risposta
    /// vera salvata a mano.
    static func decodeSearch(_ data: Data) throws -> [DiscogsRelease] {
        struct Payload: Decodable {
            struct Result: Decodable {
                let id: Int
                let title: String
                let year: String?
                let label: [String]?
                let catno: String?
                let format: [String]?
                let country: String?
                let thumb: String?
                let coverImage: String?

                enum CodingKeys: String, CodingKey {
                    case id, title, year, label, catno, format, country, thumb
                    case coverImage = "cover_image"
                }
            }
            let results: [Result]
        }

        let payload: Payload
        do {
            payload = try JSONDecoder().decode(Payload.self, from: data)
        } catch {
            throw DiscogsError.malformedResponse
        }

        return payload.results.map { result in
            DiscogsRelease(
                id: result.id,
                title: result.title,
                year: result.year,
                label: result.label?.first,
                catalogNumber: result.catno,
                formats: result.format ?? [],
                country: result.country,
                // Discogs manda stringhe vuote quando l'immagine non c'è, e `URL(string: "")` è
                // `nil` ma `URL(string: " ")` no: meglio filtrare prima.
                thumbnailURL: Self.url(result.thumb),
                coverURL: Self.url(result.coverImage)
            )
        }
    }

    /// La pagina di un disco. Release e master hanno la stessa forma per ciò che serve qui; il master
    /// non ha etichetta, formato e paese — sono cose dell'edizione.
    static func decodePage(_ data: Data) throws -> (release: DiscogsRelease, mainReleaseID: Int?) {
        struct Payload: Decodable {
            struct Artist: Decodable {
                let name: String
                let anv: String?
                let join: String?
            }
            struct Label: Decodable {
                let name: String
                let catno: String?
            }
            struct Format: Decodable {
                let name: String
                let descriptions: [String]?
            }
            struct Image: Decodable {
                let type: String?
                let uri: String?
                let uri150: String?
            }
            let id: Int
            let title: String
            let artists: [Artist]?
            let year: Int?
            let country: String?
            let labels: [Label]?
            let formats: [Format]?
            let images: [Image]?
            let mainRelease: Int?

            enum CodingKeys: String, CodingKey {
                case id, title, artists, year, country, labels, formats, images
                case mainRelease = "main_release"
            }
        }

        let payload: Payload
        do {
            payload = try JSONDecoder().decode(Payload.self, from: data)
        } catch {
            throw DiscogsError.malformedResponse
        }

        let artist = Self.artistCredit(
            (payload.artists ?? []).map { ($0.anv.flatMap { $0.isEmpty ? nil : $0 } ?? $0.name, $0.join ?? "") }
        )
        let images = payload.images ?? []
        let cover = images.first { $0.type == "primary" } ?? images.first
        let release = DiscogsRelease(
            id: payload.id,
            // La stessa forma dei risultati di ricerca, «Artista - Titolo»: è da lì che
            // `albumTitle` sa togliere l'artista.
            title: artist.isEmpty ? payload.title : "\(artist) - \(payload.title)",
            year: payload.year.flatMap { $0 > 0 ? String($0) : nil },
            label: payload.labels?.first?.name,
            catalogNumber: payload.labels?.first?.catno,
            formats: (payload.formats ?? []).flatMap { [$0.name] + ($0.descriptions ?? []) },
            country: payload.country,
            thumbnailURL: Self.url(cover?.uri150),
            coverURL: Self.url(cover?.uri)
        )
        return (release, payload.mainRelease)
    }

    /// «Paul Johnson», «Armand Van Helden & Common», «Foo, Bar»: i nomi con ciò che li lega.
    ///
    /// Discogs numera gli omonimi — «Alkemy (2)» — per distinguerli nel suo catalogo: fuori di lì il
    /// numero non è parte del nome.
    static func artistCredit(_ artists: [(name: String, join: String)]) -> String {
        var credit = ""
        for (index, artist) in artists.enumerated() {
            credit += artist.name.replacingOccurrences(
                of: #"\s*\(\d+\)$"#, with: "", options: .regularExpression
            )
            guard index < artists.count - 1 else { break }
            let join = artist.join.trimmingCharacters(in: .whitespaces)
            credit += join.isEmpty || join == "," ? ", " : " \(join) "
        }
        return credit
    }

    private static func url(_ value: String?) -> URL? {
        guard let value, !value.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        return URL(string: value)
    }
}
