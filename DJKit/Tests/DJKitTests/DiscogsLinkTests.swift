import Foundation
import Testing
@testable import DJKit

@Suite("Link di Discogs")
struct DiscogsLinkTests {

    @Test("Release e master si distinguono, in tutte le forme in cui si copiano", arguments: [
        ("https://www.discogs.com/it/release/452821-Alkemy-Get-Into-The-Music", DiscogsLink.release(452_821)),
        ("https://www.discogs.com/it/master/90947-Paul-Johnson-Get-Get-Down-Remixes", .master(90_947)),
        ("https://www.discogs.com/release/452821", .release(452_821)),
        ("https://www.discogs.com/master/90947?format=Vinyl#images", .master(90_947)),
        ("  www.discogs.com/pt_BR/release/452821-Alkemy\n", .release(452_821)),
        ("discogs.com/master/90947", .master(90_947)),
        ("https://www.discogs.com/sell/release/452821", .release(452_821)),
        ("https://www.discogs.com/Alkemy-Get-Into-The-Music/release/452821", .release(452_821)),
        ("https://api.discogs.com/masters/90947", .master(90_947)),
        ("[r452821]", .release(452_821)),
        ("m90947", .master(90_947)),
    ])
    func recognises(text: String, link: DiscogsLink) {
        #expect(DiscogsLink(text) == link)
    }

    @Test("Tutto il resto non è un disco", arguments: [
        "", "Alkemy - Get Into The Music", "452821",
        "https://www.discogs.com/it/artist/1234-Paul-Johnson",
        "https://www.discogs.com/label/56-Peacefrog",
        "https://www.discogs.com/release/",
        "https://www.discogs.com/release/alkemy",
        "https://www.youtube.com/watch?v=dQw4w9WgXcQ",
        "https://discogs.com.example.org/release/1",
        "https://notdiscogs.com/release/1",
    ])
    func rejects(text: String) {
        #expect(DiscogsLink(text) == nil)
    }

    @Test("Ognuno va all'indirizzo giusto delle API")
    func endpoints() {
        #expect(DiscogsClient.url(for: .release(1)).absoluteString == "https://api.discogs.com/releases/1")
        #expect(DiscogsClient.url(for: .master(2)).absoluteString == "https://api.discogs.com/masters/2")
    }

    @Test("Una release si legge con copertina, etichetta e titolo dell'album")
    func decodesRelease() throws {
        let data = Data("""
        {"id": 452821, "title": "Get Into The Music", "year": 1996, "country": "Italy",
         "artists": [{"name": "Alkemy (2)", "anv": "", "join": ""}],
         "labels": [{"name": "Etichetta", "catno": "ET 01"}],
         "formats": [{"name": "Vinyl", "descriptions": ["12\\""]}],
         "images": [
           {"type": "secondary", "uri": "https://i.discogs.invalid/retro.jpg", "uri150": "https://i.discogs.invalid/retro150.jpg"},
           {"type": "primary", "uri": "https://i.discogs.invalid/fronte.jpg", "uri150": "https://i.discogs.invalid/fronte150.jpg"}
         ]}
        """.utf8)
        let (release, main) = try DiscogsClient.decodePage(data)
        #expect(release.title == "Alkemy - Get Into The Music")
        #expect(release.albumTitle == "Get Into The Music")
        #expect(release.coverURL?.lastPathComponent == "fronte.jpg")
        #expect(release.isVinyl)
        #expect(release.details == "Etichetta · ET 01 · 1996 · Italy · Vinyl 12\"")
        #expect(main == nil)
    }

    @Test("Un master senza immagini dice qual è la sua edizione principale")
    func decodesMaster() throws {
        let data = Data("""
        {"id": 90947, "title": "Get Get Down (Remixes)", "year": 0, "main_release": 7,
         "artists": [{"name": "Paul Johnson", "anv": "", "join": ""}]}
        """.utf8)
        let (release, main) = try DiscogsClient.decodePage(data)
        #expect(release.coverURL == nil)
        #expect(release.year == nil)
        #expect(main == 7)

        let other = DiscogsRelease(id: 7, title: "x", coverURL: URL(string: "https://i.discogs.invalid/7.jpg"))
        #expect(release.withImages(of: other).coverURL?.lastPathComponent == "7.jpg")
        #expect(release.withImages(of: other).albumTitle == "Get Get Down (Remixes)")
    }

    @Test("Più artisti si leggono come li scrive Discogs")
    func artistCredit() {
        #expect(DiscogsClient.artistCredit([("A", "&"), ("B (3)", ",")]) == "A & B")
        #expect(DiscogsClient.artistCredit([("A", ","), ("B", ""), ("C", "")]) == "A, B, C")
        #expect(DiscogsClient.artistCredit([]) == "")
    }
}
