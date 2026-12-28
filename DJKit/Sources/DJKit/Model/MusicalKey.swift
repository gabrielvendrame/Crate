import Foundation
import GRDB

/// La tonalità di un brano, nella notazione Camelot: un numero da 1 a 12 e una lettera.
///
/// È la «chiave armonica numerica» che si legge sui software da DJ. I numeri stanno in cerchio come
/// le ore, e due pezzi legano se sono **sullo stesso numero o su numeri vicini**: è tutta la teoria
/// che serve davanti a una cassa di dischi, e la ragione per cui si mostra «8A» e non «La minore».
/// La lettera dice il modo: `A` minore, `B` maggiore.
///
/// Vale a pitch zero. Qui il pitch è solo varispeed, quindi muovendolo la tonalità si sposta
/// insieme alla velocità: un ±6% è circa un semitono.
public struct MusicalKey: Hashable, Sendable {
    public enum Mode: String, Sendable, CaseIterable {
        case minor = "A"
        case major = "B"
    }

    /// 1…12.
    public let number: Int
    public let mode: Mode

    public init?(number: Int, mode: Mode) {
        guard (1...12).contains(number) else { return nil }
        self.number = number
        self.mode = mode
    }

    /// Dalla tonica, in semitoni sopra il Do.
    ///
    /// Il numero avanza di uno a ogni **quinta**, non a ogni semitono: è ciò che mette vicine le
    /// tonalità che hanno quasi le stesse note. Una minore sta sul numero della sua relativa
    /// maggiore, tre semitoni sopra, perché le note sono proprio le stesse.
    init(tonic pitchClass: Int, mode: Mode) {
        let major = mode == .major ? pitchClass : pitchClass + 3
        let fifths = ((major * 7) % 12 + 12) % 12
        number = (fifths + 7) % 12 + 1
        self.mode = mode
    }

    /// La tonica in semitoni sopra il Do: l'inverso del conto qui sopra.
    var tonic: Int {
        let fifths = (number + 4) % 12
        let major = (fifths * 7) % 12
        return mode == .major ? major : (major + 9) % 12
    }

    /// Il nome per esteso, per chi ha davanti una tastiera.
    public var name: String {
        "\(Self.noteNames[tonic]) \(mode == .major ? "maggiore" : "minore")"
    }

    /// Con le alterazioni che si usano di solito per le tonalità: Si♭ e non La♯.
    private static let noteNames = [
        "Do", "Re♭", "Re", "Mi♭", "Mi", "Fa", "Fa♯", "Sol", "La♭", "La", "Si♭", "Si",
    ]
}

extension MusicalKey: RawRepresentable, CustomStringConvertible {
    public init?(rawValue: String) {
        guard let letter = rawValue.last,
              let mode = Mode(rawValue: String(letter).uppercased()),
              let number = Int(rawValue.dropLast())
        else { return nil }
        self.init(number: number, mode: mode)
    }

    public var rawValue: String { "\(number)\(mode.rawValue)" }
    public var description: String { rawValue }
}

extension MusicalKey: CaseIterable {
    /// Nell'ordine del cerchio: 1A, 1B, 2A…
    public static var allCases: [MusicalKey] {
        (1...12).flatMap { number in
            Mode.allCases.compactMap { MusicalKey(number: number, mode: $0) }
        }
    }
}

extension MusicalKey: Comparable {
    /// Per numero e poi per lettera. Ordinando il testo, «10A» finirebbe prima di «2A».
    public static func < (lhs: MusicalKey, rhs: MusicalKey) -> Bool {
        (lhs.number, lhs.mode.rawValue) < (rhs.number, rhs.mode.rawValue)
    }
}

/// In tabella ci va il testo, `8A`: si legge anche aprendo il database a mano.
extension MusicalKey: Codable, DatabaseValueConvertible {}
