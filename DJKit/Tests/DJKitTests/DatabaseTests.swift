import Foundation
import GRDB
import Testing
@testable import DJKit

@Suite("Schema e persistenza")
struct DatabaseTests {

    private func makeTrack(youtubeID: String = "dQw4w9WgXcQ") -> Track {
        Track(
            youtubeID: youtubeID,
            youtubeURL: "https://www.youtube.com/watch?v=\(youtubeID)",
            title: "Test",
            artist: "Artista"
        )
    }

    @Test("Le migrazioni girano su un database vuoto e la traccia fa round-trip")
    func migrateAndRoundTrip() async throws {
        let database = try AppDatabase.inMemory()
        let repository = TrackRepository(database: database)

        let track = makeTrack()
        try await repository.save(track)

        let fetched = try #require(try await repository.track(id: track.id))
        #expect(fetched.youtubeID == track.youtubeID)
        #expect(fetched.title == "Test")
        #expect(fetched.analysisState == .pending)
        #expect(fetched.bpm == nil)
    }

    @Test("Una libreria di prima della chiave si apre, e non perde niente")
    func keyMigrationKeepsExistingRows() async throws {
        // Un database fermo alla v2, com'è quello vero prima di questo aggiornamento.
        let queue = try DatabaseQueue()
        try Migrations.migrator.migrate(queue, upTo: "v2-tags")
        try await queue.write { db in
            try db.execute(
                sql: """
                    INSERT INTO track (id, youtubeID, youtubeURL, title, bpm, beatgridOffsetSeconds, addedAt)
                    VALUES ('t', 'v', 'u', 'Titolo', 124.5, 0.25, '2026-09-04 10:00:00.000')
                    """
            )
        }

        try Migrations.migrator.migrate(queue)
        let track = try #require(try await queue.read { try Track.fetchOne($0, key: "t") })
        #expect(track.title == "Titolo")
        #expect(track.bpm == 124.5)
        #expect(track.beatgridOffsetSeconds == 0.25)
        #expect(track.musicalKey == nil)
    }

    @Test("La tonalità si scrive da sola, senza toccare la griglia")
    func keyRoundTrip() async throws {
        let database = try AppDatabase.inMemory()
        let repository = TrackRepository(database: database)
        var track = makeTrack()
        track.bpm = 126
        try await repository.save(track)

        let detected = try #require(MusicalKey(rawValue: "8A"))
        try await repository.fillKey(trackID: track.id, key: detected)
        var fetched = try #require(try await repository.track(id: track.id))
        #expect(fetched.musicalKey == detected)
        #expect(fetched.bpm == 126)

        // Quella scelta a mano vince sul completamento in sottofondo.
        let byHand = try #require(MusicalKey(rawValue: "9B"))
        try await repository.updateKey(trackID: track.id, key: byHand)
        try await repository.fillKey(trackID: track.id, key: detected)
        fetched = try #require(try await repository.track(id: track.id))
        #expect(fetched.musicalKey == byHand)

        try await repository.updateKey(trackID: track.id, key: nil)
        fetched = try #require(try await repository.track(id: track.id))
        #expect(fetched.musicalKey == nil)
    }

    @Test("youtubeID è unico: lo stesso video non entra due volte")
    func youtubeIDIsUnique() async throws {
        let database = try AppDatabase.inMemory()
        let repository = TrackRepository(database: database)

        try await repository.save(makeTrack())
        await #expect(throws: (any Error).self) {
            try await repository.save(makeTrack())
        }
    }

    @Test("Eliminando la traccia spariscono anche i suoi cue point")
    func deletingTrackCascadesToCuePoints() async throws {
        let database = try AppDatabase.inMemory()
        let repository = TrackRepository(database: database)

        let track = makeTrack()
        try await repository.save(track)
        try await repository.save(CuePoint(trackID: track.id, positionSeconds: 12, label: "drop"))
        #expect(try await repository.cuePoints(trackID: track.id).count == 1)

        try await repository.deleteTrack(id: track.id)
        #expect(try await repository.cuePoints(trackID: track.id).isEmpty)
    }

    @Test("I memory cue sono illimitati, gli hot cue occupano uno slot solo")
    func hotCueSlotsAreExclusiveButMemoryCuesAreNot() async throws {
        let database = try AppDatabase.inMemory()
        let repository = TrackRepository(database: database)
        let track = makeTrack()
        try await repository.save(track)

        // Tre memory cue: nessun conflitto, hotcueSlot resta NULL.
        for second in [10.0, 20.0, 30.0] {
            try await repository.save(CuePoint(trackID: track.id, positionSeconds: second))
        }
        #expect(try await repository.cuePoints(trackID: track.id).count == 3)

        // Assegnare lo slot 1 a un secondo cue libera il primo, non fallisce.
        let first = CuePoint(trackID: track.id, positionSeconds: 40)
        let second = CuePoint(trackID: track.id, positionSeconds: 50)
        try await repository.assignHotCue(first, toSlot: 1)
        try await repository.assignHotCue(second, toSlot: 1)

        let cues = try await repository.cuePoints(trackID: track.id)
        let withSlot1 = cues.filter { $0.hotcueSlot == 1 }
        #expect(withSlot1.count == 1)
        #expect(withSlot1.first?.id == second.id)
    }

    @Test("Cancellare una traccia lascia in scaletta un segnaposto, non un buco")
    func deletingTrackLeavesPlaceholderInPlaylist() async throws {
        let database = try AppDatabase.inMemory()
        let tracks = TrackRepository(database: database)
        let playlists = PlaylistRepository(database: database)

        let track = makeTrack()
        try await tracks.save(track)
        let playlist = try await playlists.createPlaylist(name: "Sabato")
        try await playlists.appendTrack(track.id, to: playlist.id)

        try await tracks.deleteTrack(id: track.id)

        let entries = try await playlists.entries(playlistID: playlist.id)
        #expect(entries.count == 1)
        #expect(entries[0].item.kind == .track)
        #expect(entries[0].item.trackID == nil)
        #expect(entries[0].track == nil)
    }
}
