import Testing
import SwiftUI
import Foundation

/// Isolates why ImageRenderer produced a blank bitmap: the renderer, or the container.
@MainActor
@Suite(.enabled(if: ProcessInfo.processInfo.environment["PRAXIS_PROBE"] == "1"))
struct RenderProbe {

    private func nonBlankFraction(_ view: some View) -> Double {
        let renderer = ImageRenderer(content: view.frame(width: 400, height: 200))
        renderer.scale = 1
        guard let image = renderer.cgImage,
              let data = image.dataProvider?.data,
              let bytes = CFDataGetBytePtr(data) else { return -1 }
        let count = CFDataGetLength(data)
        var differing = 0
        let first = (bytes[0], bytes[1], bytes[2])
        var samples = 0
        for offset in stride(from: 0, to: count - 3, by: 4) {
            samples += 1
            if (bytes[offset], bytes[offset + 1], bytes[offset + 2]) != first { differing += 1 }
        }
        return Double(differing) / Double(max(samples, 1))
    }

    @Test("probe: bare Text")
    func bareText() {
        print("PROBE bare-text: \(nonBlankFraction(Text("Hello Praxis").font(.largeTitle)))")
    }

    @Test("probe: Text in VStack with background")
    func vstack() {
        print("PROBE vstack: \(nonBlankFraction(VStack { Text("Hello"); Text("World") }))")
    }

    @Test("probe: Text inside ScrollView")
    func scrollView() {
        print("PROBE scrollview: \(nonBlankFraction(ScrollView { Text("Hello Praxis") }))")
    }

    @Test("probe: shape only, no text")
    func shape() {
        print("PROBE shape: \(nonBlankFraction(Rectangle().fill(.blue).frame(width: 100, height: 50)))")
    }

    @Test("probe: NSApplication state")
    func appState() {
        print("PROBE NSApp: \(String(describing: NSApplication.shared.activationPolicy()))")
    }

    @Test("probe: text after raising the activation policy")
    func textAfterPolicy() {
        let app = NSApplication.shared
        let changed = app.setActivationPolicy(.accessory)
        app.finishLaunching()
        print("PROBE policy-changed: \(changed) now \(app.activationPolicy().rawValue)")
        print("PROBE text-after-policy: \(nonBlankFraction(Text("Hello Praxis").font(.largeTitle)))")
        print("PROBE scroll-after-policy: \(nonBlankFraction(ScrollView { Text("Hello Praxis") }))")
    }
}
