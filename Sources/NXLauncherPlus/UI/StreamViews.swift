import AppKit
import SwiftUI

/// Status + quick controls, shared by the toolbar popover and the menu bar.
struct StreamPanel: View {
    @Environment(StreamServer.self) private var server

    var body: some View {
        @Bindable var server = server
        VStack(alignment: .leading, spacing: 10) {
            Toggle(isOn: Binding(get: { server.enabled }, set: { server.setEnabled($0) })) {
                Text("LAN Streaming").font(.headline)
            }
            .toggleStyle(.switch)

            if server.enabled {
                VStack(alignment: .leading, spacing: 4) {
                    Label(server.statusText, systemImage: server.isStreaming ? "play.circle.fill" : "checkmark.circle")
                        .foregroundStyle(server.isStreaming ? .green : .secondary)
                    if !server.addresses.isEmpty {
                        Text("Add “\(server.hostName)” in Moonlight or Nightjar, or enter \(server.addresses.joined(separator: ", ")).")
                            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
                if let err = server.lastError {
                    Label(err, systemImage: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if !server.permissionsMissing.isEmpty {
                    ForEach(server.permissionsMissing, id: \.self) { p in
                        Button { server.openPrivacySettings(p) } label: {
                            Label("Allow \(p.title)", systemImage: "lock.shield").font(.caption)
                        }
                        .buttonStyle(.link)
                    }
                }
                if server.isStreaming {
                    if !server.controllers.isEmpty {
                        VStack(alignment: .leading, spacing: 3) {
                            ForEach(server.controllers) { c in ControllerRow(info: c) }
                        }
                    }
                    Button("End Stream", role: .destructive) { server.endSession() }
                }
            } else {
                Text("Stream games to Moonlight or Nightjar on your network.").font(.caption).foregroundStyle(.secondary)
            }
            Divider()
            SettingsLink { Text("Streaming Settings…") }.buttonStyle(.link)
        }
    }
}

/// A battery icon and its level, orange when low.
struct BatteryLabel: View {
    let battery: ControllerBattery

    var body: some View {
        Label(battery.text, systemImage: battery.symbol)
            .foregroundStyle(battery.isLow ? Color.orange : .secondary)
            .help("Battery: \(battery.text)")
    }
}

struct ControllerRow: View {
    let info: ControllerInfo

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: symbol).frame(width: 18).foregroundStyle(.secondary)
            Text("Player \(info.index + 1)").font(.caption.weight(.semibold))
            Text(info.kindName).font(.caption)
            if !info.featureSummary.isEmpty {
                Text("· \(info.featureSummary)").font(.caption).foregroundStyle(.secondary)
            }
            if let b = info.battery { BatteryLabel(battery: b).font(.caption) }
        }
        .lineLimit(1)
    }

    private var symbol: String {
        switch info.kind {
        case .xbox: return "xbox.logo"
        case .playStation: return "playstation.logo"
        default: return "gamecontroller"
        }
    }
}

struct StreamMenu: View {
    @Environment(StreamServer.self) private var server
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Text(server.statusText)
        ForEach(server.controllers) { c in
            Text("Player \(c.index + 1): \(c.kindName)\(c.battery.map { " · battery \($0.text)" } ?? "")")
        }
        if server.isStreaming { Button("End Stream") { server.endSession() } }
        Divider()
        Button("Show Library") { NSApp.activate(); openWindow(id: "library") }
        SettingsLink { Text("Settings…") }
        Divider()
        Button("Turn Streaming Off") { server.setEnabled(false) }
        Button("Quit NX Launcher+") { NSApp.terminate(nil) }.keyboardShortcut("q")
    }
}

struct PairingSheet: View {
    let request: PairingRequest
    @Environment(StreamServer.self) private var server
    @State private var pin = ""
    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "lock.iphone").font(.system(size: 36)).foregroundStyle(.tint)
            Text("Pair “\(request.clientName)”").font(.title3.weight(.semibold))
            Text("Enter the PIN shown on the device (\(request.address)).")
                .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
            TextField("PIN", text: $pin)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 28, weight: .semibold, design: .monospaced))
                .multilineTextAlignment(.center)
                .frame(width: 160)
                .focused($focused)
                .onSubmit(submit)
                .onChange(of: pin) { _, v in pin = String(v.filter(\.isNumber).prefix(8)) }
            HStack {
                Button("Cancel", role: .cancel) { server.cancelPairing() }.keyboardShortcut(.cancelAction)
                Button("Pair", action: submit).keyboardShortcut(.defaultAction).disabled(pin.count < 4)
            }
        }
        .padding(24)
        .frame(width: 340)
        .onAppear { focused = true; NSApp.activate() }
    }

    private func submit() { if pin.count >= 4 { server.submitPIN(pin) } }
}

struct SettingsView: View {
    var body: some View {
        TabView {
            GeneralSettings().tabItem { Label("General", systemImage: "gearshape") }
            DefaultsSettings().tabItem { Label("Defaults", systemImage: "slider.horizontal.3") }
            StreamingSettings().tabItem { Label("Streaming", systemImage: "antenna.radiowaves.left.and.right") }
        }
        .frame(width: 540, height: 560)
    }
}

private struct GeneralSettings: View {
    @Environment(AppModel.self) private var model
    @Environment(GameLibrary.self) private var library
    @AppStorage("ui.startFullScreen") private var startFullScreen = false
    @Environment(ExitCombos.self) private var exitsEnv

    var body: some View {
        @Bindable var exits = exitsEnv
        Form {
            LibraryFolderSettings(library: library) { model.addLibraryFolders() }
            Toggle("Open the library in full screen", isOn: $startFullScreen)
            Section {
                Picker("Open with", selection: $exits.trigger) {
                    ForEach(OverlayTrigger.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                Picker("Keyboard shortcut to quit", selection: $exits.keyboard) {
                    ForEach(KeyboardExitCombo.allCases, id: \.self) { Text($0.title).tag($0) }
                }
            } header: {
                Text("In-Game Menu")
            } footer: {
                Text(ExitCombos.triggerNote + " The keyboard shortcut quits the game in front, here or from a streaming client's keyboard.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            ControllerSettings(controllers: model.controllers)
            Text("A game's Settings… edits its own launch options, the same ones its Option-click window in Finder shows. Settings › Defaults sets them for every game.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .formStyle(.grouped)
    }
}

/// The library folders: add, remove, move up (the order picks between copies of one game).
private struct LibraryFolderSettings: View {
    let library: GameLibrary
    let add: () -> Void

    var body: some View {
        Section {
            ForEach(Array(library.folders.enumerated()), id: \.element) { i, folder in
                HStack {
                    Image(systemName: folder.path.hasPrefix("/Volumes/") ? "externaldrive" : "folder")
                        .foregroundStyle(.secondary).frame(width: 18)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(PathDisplay.display(folder.path)).lineLimit(1).truncationMode(.middle)
                        Text(status(folder)).font(.caption)
                            .foregroundStyle(library.isAvailable(folder) ? Color.secondary : Color.orange)
                    }
                    Spacer()
                    Group {
                        Button("Move Up", systemImage: "arrow.up") { library.move(fromOffsets: [i], toOffset: i - 1) }
                            .disabled(i == 0)
                        Button("Show in Finder", systemImage: "magnifyingglass") { NSWorkspace.shared.open(folder) }
                            .disabled(!library.isAvailable(folder))
                        Button("Remove", systemImage: "minus.circle") { library.remove(folder) }
                    }
                    .labelStyle(.iconOnly).buttonStyle(.borderless)
                }
            }
            Button("Add Folder…", action: add)
        } header: {
            Text("Library Folders")
        } footer: {
            Text("\(library.games.count) games. A game in more than one folder shows once: its newest version, else the copy in the folder higher in the list. An nxnative game keeps its saves in the folder it is played from.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func status(_ folder: URL) -> String {
        guard let count = library.counts[folder.path] else { return "Not connected" }
        return count == 1 ? "1 game" : "\(count) games"
    }
}

private struct ControllerSettings: View {
    @Bindable var controllers: LocalControllers

    var body: some View {
        Section {
            Picker("Read controllers with", selection: $controllers.backend) {
                ForEach(ControllerBackend.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            Toggle(isOn: $controllers.swapFaceButtons) {
                Text("Swap A/B and X/Y in games")
                Text(LocalControllers.swapNote).font(.caption)
            }
            if controllers.backend != .system {
                Toggle(isOn: $controllers.bridgeOutside) {
                    Text("Also in games opened elsewhere")
                    Text(LocalControllers.bridgeNote).font(.caption)
                }
            }
            ForEach(controllers.connected) { pad in
                LabeledContent {
                    Text(pad.summary).foregroundStyle(pad.problem == nil ? .secondary : Color.orange)
                        .multilineTextAlignment(.trailing)
                } label: {
                    HStack(spacing: 6) {
                        Text(pad.name)
                        if let b = pad.battery { BatteryLabel(battery: b).font(.caption) }
                    }
                }
            }
        } header: {
            Text("Controllers")
        } footer: {
            Text(controllers.backendNote).font(.caption).foregroundStyle(.secondary)
        }
    }
}

private struct StreamingSettings: View {
    @Environment(StreamServer.self) private var server

    var body: some View {
        @Bindable var server = server
        @Bindable var config = server.config
        Form {
            Section {
                Toggle("Enable LAN streaming", isOn: Binding(get: { server.enabled }, set: { server.setEnabled($0) }))
                TextField("Host name", text: $config.hostName)
                LabeledContent("Status", value: server.statusText)
            } footer: {
                Text("Speaks the Moonlight (GameStream) protocol: works with Nightjar and vanilla Moonlight clients.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Video") {
                Picker("Preferred codec", selection: $config.preferHEVC) {
                    Text("HEVC when the client supports it").tag(true)
                    Text("H.264 always").tag(false)
                }
                Picker("Bitrate cap", selection: $config.maxBitrateKbps) {
                    ForEach([10_000, 20_000, 40_000, 60_000, 80_000, 150_000], id: \.self) { Text("\($0 / 1000) Mbps").tag($0) }
                }
                Toggle(isOn: $config.virtualDisplay) {
                    Text("Play streamed games on their own display")
                    Text("A game started from a stream plays on a virtual display the client's size, in the background: the Mac's screen and its apps stay as they are.")
                }
                Toggle("Start streamed games in fullscreen", isOn: $config.fullscreenGames)
                    .disabled(config.virtualDisplay)
            }
            Section {
                Toggle("Offer the launcher as an app", isOn: $config.offerLauncher)
                Toggle("Offer the whole desktop as an app", isOn: $config.offerDesktop)
            } header: {
                Text("Apps")
            } footer: {
                Text("“NX Launcher+” streams the big-screen library: pick a game with the controller and the stream switches to it. Press Home/Guide (or Back+Start) in a game to return to the library.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Paired devices") {
                if server.pairedClients.isEmpty {
                    Text("None yet. Add this Mac in Moonlight or Nightjar and enter the PIN it shows.").foregroundStyle(.secondary)
                }
                ForEach(server.pairedClients) { c in
                    HStack {
                        Image(systemName: "display")
                        VStack(alignment: .leading) {
                            Text(c.name)
                            Text("Paired \(c.pairedAt.formatted(date: .abbreviated, time: .shortened))").font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Unpair", role: .destructive) { server.unpair(c) }
                    }
                }
            }
            Section("Permissions") {
                ForEach(StreamPermission.allCases, id: \.self) { p in
                    LabeledContent(p.title) {
                        if server.permissionsMissing.contains(p) {
                            Button("Open Settings") { server.openPrivacySettings(p) }
                        } else {
                            Label("Allowed", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                        }
                    }
                    .help(p.why)
                }
            }
        }
        .formStyle(.grouped)
    }
}
