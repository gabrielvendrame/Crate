import DJKit
import SwiftUI

/// MASTER e SYNC di un deck, sulla riga del suo nome.
///
/// Stanno lì perché dicono **che ruolo ha quel deck**, ed è la riga che si legge per sapere quale
/// dei due si sta guardando. Accesi, i due colori sono quelli di rekordbox: arancio chi comanda,
/// azzurro chi segue.
struct DeckSyncButtons: View {
    /// Il modello dell'app. Riferimento diretto e non `@Environment`: vedi `AppModel.shared`.
    @MainActor private var model: AppModel { .shared }
    let deck: DeckState

    private static let height: CGFloat = 15
    private static let masterTint = Color(red: 1.0, green: 0.62, blue: 0.15)
    private static let syncTint = Color(red: 0.35, green: 0.75, blue: 1.0)

    var body: some View {
        let isMaster = model.sync.isMaster(deck)
        let isFollowing = model.sync.isFollowing(deck)
        let problem = model.sync.problem(for: deck)

        HStack(spacing: 3) {
            Button {
                model.focus(deck.slot)
                model.sync.makeMaster(deck)
            } label: {
                DeckChip(isLit: isMaster, tint: Self.masterTint, width: 32, height: Self.height) {
                    Text("MST").font(.system(size: 8, weight: .bold))
                }
            }
            .accessibilityLabel("Master")
            .accessibilityValue(isMaster ? "acceso" : "spento")
            .help(masterHelp(isMaster: isMaster))

            Button {
                model.focus(deck.slot)
                model.sync.toggleSync(deck)
            } label: {
                // Rosso quando è acceso ma non può agganciarsi: il perché è scritto sotto.
                DeckChip(
                    isLit: isFollowing,
                    tint: problem == nil ? Self.syncTint : .red,
                    width: 34,
                    height: Self.height
                ) {
                    Text("SYNC").font(.system(size: 8, weight: .bold))
                }
            }
            .accessibilityLabel("Sync")
            .accessibilityValue(isFollowing ? "acceso" : "spento")
            .help(syncHelp(isFollowing: isFollowing, problem: problem))
        }
        .buttonStyle(.plain)
        .disabled(!deck.hasBeatgrid)
        .opacity(deck.hasBeatgrid ? 1 : 0.4)
    }

    private static let noGrid = "Nessuna griglia: senza BPM non c'è un tempo da agganciare"

    private func masterHelp(isMaster: Bool) -> String {
        guard deck.hasBeatgrid else { return Self.noGrid }
        return isMaster
            ? "Questo deck dà il tempo all'altro"
            : "Fai comandare il tempo a questo deck · tasto M"
    }

    private func syncHelp(isFollowing: Bool, problem: String?) -> String {
        if let problem { return problem }
        guard deck.hasBeatgrid else { return Self.noGrid }
        return isFollowing
            ? "Segue il master · clic o un tocco al pitch per tornare a mano"
            : "Va al tempo dell'altro deck, con le battute insieme · tasto S"
    }
}
