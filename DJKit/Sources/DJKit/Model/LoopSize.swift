import Foundation

/// Quante battute dura un loop.
///
/// **Battute, cioè quarti**, come le taglie di `BeatJumpSize`: 16 sono quattro misure. Le taglie
/// vanno a raddoppio perché è così che si usano — si stringe un 4 a 2 e poi a 1 prima del cambio —
/// e sotto la battuta non si scende: da lì in giù è un effetto, non un modo di allungare un pezzo.
public enum LoopSize: Int, CaseIterable, Codable, Sendable {
    case one = 1
    case two = 2
    case four = 4
    case eight = 8
    case sixteen = 16

    public var beats: Int { rawValue }

    public var label: String { "\(rawValue)" }

    /// La taglia dimezzata, o `nil` se è già la più corta.
    public var halved: LoopSize? { LoopSize(rawValue: rawValue / 2) }
    /// La taglia raddoppiata, o `nil` se è già la più lunga.
    public var doubled: LoopSize? { LoopSize(rawValue: rawValue * 2) }
}
