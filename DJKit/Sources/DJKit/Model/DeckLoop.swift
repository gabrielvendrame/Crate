import Foundation

/// Un loop in corso su un deck: da dove a dove, in secondi di traccia.
///
/// Vive in RAM e non in tabella, come il cue di lavoro: è un gesto che si fa mentre si suona, non
/// un punto annotato.
public struct DeckLoop: Hashable, Sendable {
    public let startSeconds: Double
    public let lengthSeconds: Double

    public init?(startSeconds: Double, lengthSeconds: Double) {
        guard startSeconds.isFinite, lengthSeconds.isFinite,
              startSeconds >= 0, lengthSeconds > 0
        else { return nil }
        self.startSeconds = startSeconds
        self.lengthSeconds = lengthSeconds
    }

    public var endSeconds: Double { startSeconds + lengthSeconds }

    public func contains(_ seconds: Double) -> Bool {
        seconds >= startSeconds && seconds < endSeconds
    }
}
