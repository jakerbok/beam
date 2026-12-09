import SwiftUI

struct ContentView: View {
    private let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
    private let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"

    var body: some View {
        VStack(spacing: 24) {
            Text("Beam").font(.largeTitle.bold())
            Text("Tap the button to start screen broadcast")
                .foregroundStyle(.secondary)
            BroadcastPicker()
                .frame(width: 80, height: 80)
            Text("Extension: \(BroadcastPicker.extensionBundleID ?? "not found")")
                .font(.footnote.monospaced())
                .foregroundStyle(.secondary)
            Text("v\(version) (build \(build))")
                .font(.footnote)
                .foregroundStyle(.tertiary)
        }
        .padding()
    }
}
