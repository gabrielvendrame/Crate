import DJKit
import SwiftUI

/// Il loop di un deck: `LOOP − 4 +`.
///
/// Accanto al salto di battute e disegnato come lui, perché è lo stesso tipo di comando: una
/// quantità decisa in anticipo, in battute. Il tasto accende e spegne; `−` e `+` dimezzano e
/// raddoppiano, anche mentre il loop gira.
struct LoopControl: View {
    /// Il modello dell'app. Riferimento diretto e non `@Environment`: vedi `AppModel.shared`.
    @MainActor private var model: AppModel { .shared }
    let deck: DeckState

    private static let height: CGFloat = 18

    private var isActive: Bool { deck.loop != nil }

    var body: some View {
        HStack(spacing: 2) {
            toggle
            resizeButton(longer: false)
            sizeMenu
            resizeButton(longer: true)
        }
        .opacity(deck.canLoop ? 1 : 0.4)
        .disabled(!deck.canLoop)
    }

    private var toggle: some View {
        Button {
            model.focus(deck.slot)
            deck.toggleLoop()
        } label: {
            DeckChip(
                isLit: isActive, tint: WaveformPalette.loop, width: 38, height: Self.height
            ) {
                Text("LOOP").font(.system(size: 9, weight: .bold))
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Loop")
        .accessibilityValue(isActive ? "acceso" : "spento")
        .help(toggleHelp)
    }

    private func resizeButton(longer: Bool) -> some View {
        let target = longer ? deck.loopSize.doubled : deck.loopSize.halved
        return Button {
            model.focus(deck.slot)
            deck.resizeLoop(longer: longer)
        } label: {
            DeckChip(width: 18, height: Self.height) {
                Image(systemName: longer ? "plus" : "minus").font(.system(size: 8, weight: .bold))
            }
        }
        .buttonStyle(.plain)
        .disabled(target == nil)
        .opacity(target == nil ? 0.4 : 1)
        .accessibilityLabel(longer ? "Raddoppia il loop" : "Dimezza il loop")
        .help(longer ? "Raddoppia il loop · tasto K" : "Dimezza il loop · tasto J")
    }

    private var sizeMenu: some View {
        Menu {
            ForEach(LoopSize.allCases, id: \.self) { size in
                Button(size == .one ? "1 battuta" : "\(size.label) battute") {
                    model.focus(deck.slot)
                    deck.setLoopSize(size)
                }
            }
        } label: {
            Text(deck.loopSize.label)
                .font(.caption2.monospacedDigit().weight(.semibold))
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .frame(width: 26, height: Self.height)
        .background(Color(nsColor: .controlColor), in: RoundedRectangle(cornerRadius: DeckChip<Text>.cornerRadius))
        .overlay(RoundedRectangle(cornerRadius: DeckChip<Text>.cornerRadius).strokeBorder(.separator))
        .accessibilityLabel("Taglia del loop")
        .help("Quante battute dura il loop")
    }

    private var toggleHelp: String {
        guard deck.canLoop else {
            return deck.hasBeatgrid
                ? "Nessun audio caricato"
                : "Nessuna griglia: senza BPM non si sa quanto dura una battuta"
        }
        return isActive ? "Esci dal loop · tasto L" : "Loop di \(deck.loopSize.label) battute da qui · tasto L"
    }
}
