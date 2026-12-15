import SwiftUI

private let testVideo = CastMedia(
    url: URL(string: "https://storage.googleapis.com/cpe-sample-media/content/big_buck_bunny/prog/big_buck_bunny_prog.mp4")!,
    title: "Big Buck Bunny (test)",
    contentType: "video/mp4"
)

struct ContentView: View {
    @StateObject private var discovery = CastDiscovery()
    @StateObject private var cast = CastClient()
    @StateObject private var link = MirrorLink()
    @AppStorage("selectedDeviceID") private var selectedID = ""
    @AppStorage("lowLatency") private var lowLatency = true
    @AppStorage("lowLatencySound") private var lowLatencySound = true
    @AppStorage("fillScreen") private var fillScreen = true

    /// Sent to the broadcast extension: "hls", "cs" (low-latency) or "csa" (low-latency with sound).
    private var mirrorMode: String {
        guard lowLatency else { return "hls" }
        return lowLatencySound ? "csa" : "cs"
    }

    private var selected: CastDevice? {
        discovery.devices.first { $0.id == selectedID }
    }

    private let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
    private let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if discovery.devices.isEmpty {
                        HStack(spacing: 12) {
                            ProgressView()
                            Text(discovery.state).foregroundStyle(.secondary)
                        }
                    }
                    ForEach(discovery.devices) { device in
                        Button { selectedID = device.id } label: {
                            HStack {
                                VStack(alignment: .leading) {
                                    Text(device.name)
                                    if let model = device.model {
                                        Text(model).font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                                Spacer()
                                if selectedID == device.id {
                                    Image(systemName: "checkmark").foregroundStyle(.tint)
                                }
                            }
                        }
                        .foregroundStyle(.primary)
                    }
                } header: {
                    Text("Chromecasts")
                } footer: {
                    Text("Used for both the test video and screen mirroring. Tap another one while mirroring to switch TV.")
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

                    Button {
                        if let selected { cast.probeMirroring(on: selected) }
                    } label: {
                        Label("Probe Cast Streaming (experiment)", systemImage: "testtube.2")
                    }
                    .disabled(selected == nil)

                    LabeledContent("Status", value: cast.status)
                    if let state = cast.playerState {
                        LabeledContent("Player", value: state)
                    }
                }

                Section {
                    if link.isMirroring {
                        Label("Mirroring to \(selected?.name ?? "TV")", systemImage: "dot.radiowaves.left.and.right")
                            .foregroundStyle(.green)
                    }
                    HStack {
                        BroadcastPicker().frame(width: 60, height: 60)
                        Text(lowLatency
                             ? "Mirrors your screen\(lowLatencySound ? " and sound" : "") to the selected Chromecast with under a second of delay. Turn the phone sideways for full-screen video."
                             : "Mirrors your screen and sound to the selected Chromecast (1080p, about 3–6 s delay). Turn the phone sideways for full-screen video.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    Toggle("Low-latency mode", isOn: $lowLatency)
                    if lowLatency {
                        Toggle("Sound in low-latency mode", isOn: $lowLatencySound)
                    }
                    Toggle("Fill TV screen", isOn: $fillScreen)
                } header: {
                    Text("Screen mirroring")
                } footer: {
                    Text("Fill TV screen: with the phone sideways, crops the screen's sides slightly so it fills the TV without black bars (16:9 videos fit exactly). Low-latency mode off uses the older HLS stream, with 3–6 s delay. Troubleshooting: while mirroring, open http://localhost:8080/log in Safari.")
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
        .onAppear {
            discovery.start()
            link.start()
            link.mode = mirrorMode
            link.fillsScreen = fillScreen
            if !selectedID.isEmpty { link.targetID = selectedID }
        }
        .onChange(of: discovery.devices) { devices in
            if selectedID.isEmpty, let first = devices.first { selectedID = first.id }
        }
        .onChange(of: selectedID) { id in
            link.targetID = id.isEmpty ? nil : id
        }
        .onChange(of: lowLatency) { _ in
            link.mode = mirrorMode
        }
        .onChange(of: lowLatencySound) { _ in
            link.mode = mirrorMode
        }
        .onChange(of: fillScreen) { on in
            link.fillsScreen = on
        }
    }
}
