import SwiftUI

private let testVideo = CastMedia(
    url: URL(string: "https://storage.googleapis.com/cpe-sample-media/content/big_buck_bunny/prog/big_buck_bunny_prog.mp4")!,
    title: "Big Buck Bunny (test)",
    contentType: "video/mp4"
)

struct ContentView: View {
    @StateObject private var discovery = CastDiscovery()
    @StateObject private var cast = CastClient()
    @State private var selected: CastDevice?

    private let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
    private let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"

    var body: some View {
        NavigationStack {
            List {
                Section("Chromecasts") {
                    if discovery.devices.isEmpty {
                        HStack(spacing: 12) {
                            ProgressView()
                            Text(discovery.state).foregroundStyle(.secondary)
                        }
                    }
                    ForEach(discovery.devices) { device in
                        Button { selected = device } label: {
                            HStack {
                                VStack(alignment: .leading) {
                                    Text(device.name)
                                    if let model = device.model {
                                        Text(model).font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                                Spacer()
                                if selected?.id == device.id {
                                    Image(systemName: "checkmark").foregroundStyle(.tint)
                                }
                            }
                        }
                        .foregroundStyle(.primary)
                    }
                }

                Section("Test cast") {
                    Button {
                        if let selected { cast.cast(testVideo, to: selected) }
                    } label: {
                        Label("Cast test video", systemImage: "play.tv")
                    }
                    .disabled(selected == nil)

                    HStack(spacing: 32) {
                        Button { cast.play() } label: { Image(systemName: "play.fill") }
                        Button { cast.pause() } label: { Image(systemName: "pause.fill") }
                        Button { cast.stop() } label: { Image(systemName: "stop.fill") }
                    }
                    .buttonStyle(.borderless)
                    .font(.title2)
                    .frame(maxWidth: .infinity)

                    LabeledContent("Status", value: cast.status)
                    if let state = cast.playerState {
                        LabeledContent("Player", value: state)
                    }
                }

                Section {
                    HStack {
                        BroadcastPicker().frame(width: 60, height: 60)
                        Text("Mirrors your screen and sound to the first Chromecast found (1080p, about 3–6 s delay). Turn the phone sideways for full-screen video.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                } header: {
                    Text("Screen mirroring")
                } footer: {
                    Text("Troubleshooting: while mirroring, open http://localhost:8080/log in Safari.")
                }

                Section("Log") {
                    if cast.log.isEmpty {
                        Text("Nothing yet").foregroundStyle(.secondary)
                    }
                    ForEach(Array(cast.log.enumerated().reversed()), id: \.offset) { _, line in
                        Text(line).font(.caption.monospaced())
                    }
                }
            }
            .navigationTitle("Beam")
            .toolbar {
                ToolbarItem(placement: .bottomBar) {
                    Text("v\(version) (build \(build))").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .onAppear { discovery.start() }
        .onChange(of: discovery.devices) { devices in
            if selected == nil { selected = devices.first }
        }
    }
}
