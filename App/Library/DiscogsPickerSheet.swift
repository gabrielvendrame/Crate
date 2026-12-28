import AppKit
import DJKit
import SwiftUI

/// Scelta della copertina fra le edizioni che Discogs conosce.
///
/// Le copertine si guardano, non si leggono: la griglia mette le immagini grandi abbastanza da
/// riconoscere il disco, e il testo sotto serve solo a distinguere due ristampe — etichetta,
/// numero di catalogo, anno, paese, formato.
///
/// In fondo c'è sempre il campo per **incollare il link del disco**: la ricerca parte dal titolo del
/// video, che spesso non è quello stampato sull'etichetta, e chi ha già trovato la pagina giusta non
/// deve convincere la ricerca a trovarla anche lei.
///
/// **Le edizioni in vinile vengono per prime.** Questa app prepara set da suonare sui piatti: fra
/// una ristampa digitale e il 12" originale, quello che si vuole in libreria è il secondo.
struct DiscogsPickerSheet: View {
    /// Il modello dell'app. Riferimento diretto e non `@Environment`: vedi `AppModel.shared`.
    @MainActor private var model: AppModel { .shared }

    let choice: AppModel.ArtworkChoice

    @State private var isApplying = false
    @State private var link = ""
    @State private var linkError: String?
    @FocusState private var isLinkFocused: Bool

    private var releases: [DiscogsRelease] {
        choice.releases.sorted { first, second in
            first.isVinyl && !second.isVinyl
        }
    }

    private let columns = [GridItem(.adaptive(minimum: 150, maximum: 190), spacing: 14)]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()

            if !releases.isEmpty {
                ScrollView {
                    LazyVGrid(columns: columns, spacing: 14) {
                        ForEach(releases) { release in
                            ReleaseCell(release: release) { choose(release) }
                                .disabled(isApplying)
                        }
                    }
                    .padding(16)
                }
                Divider()
            }

            linkField
            Divider()
            footer
        }
        .frame(width: 720)
        .frame(height: releases.isEmpty ? nil : 600)
        // Senza edizioni da guardare l'unica cosa da fare è incollare.
        .onAppear { isLinkFocused = releases.isEmpty }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("Copertina per «\(choice.track.displayName)»")
                .font(.headline)
                .lineLimit(2)
            Text(explanation)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
    }

    private var explanation: String {
        let outcome = "diventa la foto dell'etichetta del lato A, e il suo titolo riempie il campo Album."
        switch releases.count {
        case 0:
            return "La ricerca su Discogs non ha trovato niente. Se conosci la pagina del disco, incolla qui il link: la copertina \(outcome)"
        case 1:
            return "Discogs conosce un'edizione sola. Se è quella che hai in mano, sceglila: \(outcome)"
        case let count:
            return "Discogs conosce \(count) edizioni. Scegli quella che hai in mano: \(outcome)"
        }
    }

    private var linkField: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !releases.isEmpty {
                Text("Non c'è? Incolla il link del disco")
                    .font(.callout.weight(.medium))
            }
            HStack(spacing: 8) {
                TextField(
                    "Link della pagina su Discogs", text: $link,
                    // `verbatim`, o SwiftUI ci riconosce un indirizzo e lo dipinge di blu, col resto
                    // della riga che diventa illeggibile.
                    prompt: Text(verbatim: "https://www.discogs.com/release/…  o  /master/…")
                )
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .focused($isLinkFocused)
                .onSubmit(applyLink)

                Button("Incolla", systemImage: "doc.on.clipboard") {
                    guard let text = NSPasteboard.general.string(forType: .string) else { return }
                    link = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    applyLink()
                }
                .labelStyle(.iconOnly)
                .help("Incolla dagli appunti e prendi la copertina")

                Button("Usa il link", action: applyLink)
                    .disabled(link.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            .disabled(isApplying)

            if let linkError {
                Text(linkError)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(16)
    }

    private var footer: some View {
        HStack {
            if isApplying {
                ProgressView().controlSize(.small)
                Text("Scarico la copertina…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            // Niente `dismiss()`: il foglio mostra la testa della coda, quindi togliere la scelta
            // **è** chiuderlo. Chiamando anche `dismiss()` si chiudeva pure quella successiva, che
            // nel frattempo aveva preso il suo posto.
            Button(releases.isEmpty ? "Lascia senza copertina" : "Nessuna di queste") {
                model.dismissArtworkChoice(for: choice.track)
            }
            .keyboardShortcut(.cancelAction)
            .disabled(isApplying)
        }
        .padding(16)
    }

    private func choose(_ release: DiscogsRelease) {
        isApplying = true
        Task {
            // Scelta a mano: da qui l'album si scrive anche sopra a quello che c'era, perché
            // indicare questa edizione fra dieci è già la conferma di quale disco sia.
            await model.applyArtwork(release, to: choice.track, chosenByHand: true)
            isApplying = false
        }
    }

    private func applyLink() {
        let text = link.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !isApplying else { return }
        isApplying = true
        linkError = nil
        Task {
            do {
                try await model.applyArtwork(fromLink: text, to: choice.track)
            } catch {
                linkError = AppModel.describe(error)
            }
            isApplying = false
        }
    }
}

/// Una copertina nella griglia.
private struct ReleaseCell: View {
    let release: DiscogsRelease
    let onChoose: () -> Void

    var body: some View {
        Button(action: onChoose) {
            VStack(alignment: .leading, spacing: 6) {
                cover
                Text(release.title)
                    .font(.caption.weight(.medium))
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                Text(release.details)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(.plain)
        .help("Usa questa copertina")
    }

    /// `AsyncImage` e non un download nostro: sono miniature piccole, servono solo qui e non
    /// vanno tenute — scaricata è quella che si sceglie.
    @ViewBuilder
    private var cover: some View {
        ZStack(alignment: .topTrailing) {
            AsyncImage(url: release.thumbnailURL ?? release.coverURL) { phase in
                switch phase {
                case .success(let image):
                    image.resizable().aspectRatio(contentMode: .fill)
                case .failure:
                    placeholder(symbol: "photo.badge.exclamationmark")
                default:
                    placeholder(symbol: "photo")
                }
            }
            .frame(width: 150, height: 150)
            .clipShape(RoundedRectangle(cornerRadius: 6))

            if release.isVinyl {
                Text("VINILE")
                    .font(.system(size: 8, weight: .bold))
                    .padding(.horizontal, 4)
                    .padding(.vertical, 2)
                    .background(.tint, in: Capsule())
                    .foregroundStyle(.white)
                    .padding(5)
            }
        }
    }

    private func placeholder(symbol: String) -> some View {
        ZStack {
            Rectangle().fill(.quaternary)
            Image(systemName: symbol).foregroundStyle(.tertiary)
        }
    }
}
