import Foundation

/// Da dove arriva un brano.
public enum ImportSource: Sendable, Equatable {
    /// Il testo incollato, così com'è: se sia davvero un link lo decide la coda.
    case youtube(String)
    case file(URL)
}
