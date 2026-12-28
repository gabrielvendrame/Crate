import SwiftUI

/// Il tastino dei comandi di un deck: riquadro col bordo, che da acceso prende un colore.
///
/// Non è `.buttonStyle(.bordered)` per la ragione già vista nella colonna del pitch: quello
/// aggiunge sei punti di margine per lato, e in queste righe i punti sono contati.
struct DeckChip<Content: View>: View {
    static var cornerRadius: CGFloat { 4 }

    var isLit = false
    var tint: Color = .accentColor
    var width: CGFloat?
    let height: CGFloat
    @ViewBuilder let content: Content

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Self.cornerRadius)
        content
            .lineLimit(1)
            .foregroundStyle(isLit ? AnyShapeStyle(.black.opacity(0.85)) : AnyShapeStyle(.primary))
            .frame(width: width, height: height)
            .background(isLit ? AnyShapeStyle(tint) : AnyShapeStyle(Color(nsColor: .controlColor)), in: shape)
            .overlay(shape.strokeBorder(.separator))
            .contentShape(shape)
    }
}
