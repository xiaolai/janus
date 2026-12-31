import SwiftUI

extension View {
    @ViewBuilder
    func adaptiveGlassProminentButton(reduceTransparency: Bool) -> some View {
        if !reduceTransparency, #available(macOS 26, *) {
            self.buttonStyle(.glassProminent)
        } else {
            self.buttonStyle(.borderedProminent)
        }
    }

    @ViewBuilder
    func adaptiveGlassButton(reduceTransparency: Bool) -> some View {
        if !reduceTransparency, #available(macOS 26, *) {
            self.buttonStyle(.glass)
        } else {
            self.buttonStyle(.bordered)
        }
    }
}
