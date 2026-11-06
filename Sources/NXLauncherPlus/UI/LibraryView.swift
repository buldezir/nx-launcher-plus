import AppKit
import SwiftUI

struct LibraryView: View {
    @Environment(AppModel.self) private var model
    @Environment(GameLibrary.self) private var library
    @Environment(GameRunner.self) private var runner
    @Environment(StreamServer.self) private var server
    @State private var selection: Game.ID?
    @State private var settingsFor: Game?
    @State private var search = ""

    private var shown: [Game] {
        search.isEmpty ? library.games : library.games.filter { $0.name.localizedCaseInsensitiveContains(search) || $0.id.localizedCaseInsensitiveContains(search) }
    }

    var body: some View {
        Group {
            if library.games.isEmpty {
                emptyState
            } else {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 132, maximum: 160), spacing: 18)], spacing: 22) {
                        ForEach(shown) { game in
                            GameTile(game: game, selected: selection == game.id, running: runner.isRunning(game),
                                     play: { model.play(game) }, settings: { settingsFor = game })
                                .onTapGesture(count: 2) { model.play(game) }
                                .simultaneousGesture(TapGesture().onEnded { selection = game.id })
                                .contextMenu { menu(for: game) }
                        }
                    }
                    .padding(20)
                }
                .background(Color(nsColor: .windowBackgroundColor))
                .onKeyPress(.return) {
                    if let id = selection, let g = library.game(id: id) { model.play(g); return .handled }
                    return .ignored
                }
            }
        }
        .navigationTitle("NX Launcher+")
        .navigationSubtitle(subtitle)
        .searchable(text: $search, placement: .toolbar, prompt: "Filter")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                StreamToolbarButton()
            }
        }
        .sheet(item: $settingsFor) { game in
            GameSettingsSheet(game: game)
        }
    }

    private var subtitle: String {
        let n = library.games.count
        return "\(n) game\(n == 1 ? "" : "s") · \((library.folder.path as NSString).abbreviatingWithTildeInPath)"
    }

    @ViewBuilder private func menu(for game: Game) -> some View {
        if runner.isRunning(game) {
            Button("Bring to Front") { runner.activate(game) }
            Button("Quit Game") { runner.stop(game) }
        } else {
            Button("Play") { model.play(game) }
        }
        Button("Settings…") { settingsFor = game }
        Divider()
        Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([game.bundleURL]) }
        Button("Open Saves Folder") { NSWorkspace.shared.open(game.saveFolder(library: library.folder)) }
            .disabled(!FileManager.default.fileExists(atPath: game.saveFolder(library: library.folder).path))
        Button("Open Log") { NSWorkspace.shared.open(game.logFile(library: library.folder)) }
            .disabled(!FileManager.default.fileExists(atPath: game.logFile(library: library.folder).path))
        Divider()
        Button("Copy Title ID") {
            NSPasteboard.general.clearContents(); NSPasteboard.general.setString(game.id, forType: .string)
        }
    }

    private var emptyState: some View {
        ContentUnavailableView {
            Label("No Games", systemImage: "gamecontroller")
        } description: {
            Text("Nothing built for the Mac in \((library.folder.path as NSString).abbreviatingWithTildeInPath).\nBuild a game with NX2Apple for “This Mac”, or choose its library folder.")
        } actions: {
            Button("Choose Folder…") { model.chooseLibraryFolder() }
        }
    }
}

private struct GameTile: View {
    let game: Game
    let selected: Bool
    let running: Bool
    let play: () -> Void
    let settings: () -> Void
    @State private var hover = false

    var body: some View {
        VStack(spacing: 8) {
            ZStack(alignment: .bottomTrailing) {
                Image(nsImage: GameIcons.icon(for: game))
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(1, contentMode: .fit)
                    .frame(width: 112, height: 112)
                    .shadow(color: .black.opacity(0.25), radius: hover ? 8 : 4, y: 2)
                    .scaleEffect(hover ? 1.04 : 1)
                if hover {
                    HStack(spacing: 6) {
                        Button(action: settings) { Image(systemName: "slider.horizontal.3") }
                            .help("Settings")
                        Button(action: play) { Image(systemName: running ? "arrow.up.forward.app" : "play.fill") }
                            .help(running ? "Bring to front" : "Play")
                    }
                    .buttonStyle(.borderless)
                    .padding(6)
                    .background(.regularMaterial, in: Capsule())
                    .offset(x: 6, y: 6)
                    .transition(.opacity)
                }
            }
            HStack(spacing: 4) {
                if running { Circle().fill(.green).frame(width: 6, height: 6) }
                Text(game.name)
                    .font(.callout.weight(.medium))
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: 140)
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 12).fill(selected ? Color.accentColor.opacity(0.18) : .clear))
        .contentShape(RoundedRectangle(cornerRadius: 12))
        .onHover { h in withAnimation(.easeOut(duration: 0.12)) { hover = h } }
        .help("\(game.name)\n\(game.id) · \(game.version)")
    }
}
