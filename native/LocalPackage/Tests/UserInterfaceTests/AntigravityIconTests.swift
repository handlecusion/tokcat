import AppKit
import Testing
import UserInterface

@Suite struct AntigravityIconTests {
    @Test @MainActor func loadsBundledAntigravityMark() {
        let style = ClientRegistry.style(for: "antigravity")
        #expect(style.displayName == "Antigravity")
        #expect(style.iconType == .mono)
        #expect(ClientIconAssets.image(for: style.id) != nil)
    }
}
