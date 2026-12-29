import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @EnvironmentObject var store: Store
    @EnvironmentObject var launcher: Launcher
    @State private var selection: UUID?
    @State private var showPackages = false
    @State private var showDiscover = false
    private enum Page { case games, settings, hub }
    @State private var page: Page = .games
    @State private var renaming: Game?
    @AppStorage("sidebarWidth") private var sidebarWidth = 264.0
    @State private var dragStartWidth: Double?

    private var selectedGame: Game? { page == .games ? store.games.first { $0.id == selection } : nil }

    private func selectGame(_ id: UUID) {
        selection = id
        page = .games
    }

    private func addGame(_ url: URL) {
        if let id = store.add(appURL: url) { selectGame(id) }
    }

    var body: some View {
        VStack(spacing: 0) {
            GameBanner(game: selectedGame, title: page == .hub ? L("Game Hub") : (page == .settings ? L("Settings") : nil), addGame: addGame).id(selectedGame?.id)
            Rectangle().fill(Theme.line).frame(height: 1)
            GeometryReader { geo in
                let visibleWidth = min(sidebarWidth, max(200, geo.size.width - 730))
                HStack(spacing: 0) {
                    sidebar.frame(width: visibleWidth).background(Theme.rail)
                    ZStack { Rectangle().fill(Theme.line).frame(width: 1) }   // the sidebar's edge: draggable, 9 pt wide hit area
                        .frame(width: 9).background(Theme.bg).contentShape(Rectangle())
                        .onHover { inside in if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() } }
                        .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                            .onChanged { v in
                                if dragStartWidth == nil { dragStartWidth = visibleWidth }
                                sidebarWidth = min(max((dragStartWidth ?? 264) + Double(v.translation.width), 200), 420)
                            }
                            .onEnded { _ in dragStartWidth = nil })
                    VStack(spacing: 0) {
                        if let error = store.storageError {
                            HStack { Image(systemName: "exclamationmark.triangle.fill"); Text(error).font(.callout); Spacer(); Button("Dismiss") { store.storageError = nil } }
                                .padding(8).background(.orange.opacity(0.25))
                        }
                        if page == .hub {
                            GameHubView(addGame: pickApp, addInstalled: addGame)
                        } else if page == .settings {
                            ScrollView { SettingsView(showPackages: { showPackages = true }, findGames: { showDiscover = true }) }
                        } else if store.games.isEmpty {
                            ScrollView {
                                WelcomeView(pick: pickApp, find: { showDiscover = true }).frame(minHeight: geo.size.height)
                            }
                        } else if let id = selection, let i = store.games.firstIndex(where: { $0.id == id }) {
                            GameDetail(game: $store.games[i], onRemove: { remove(id) }).id(id)
                        } else {
                            Text("Select a game").foregroundStyle(Theme.muted).frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                    }.frame(maxWidth: .infinity)
                }
            }
        }
        .background(Theme.bg).foregroundStyle(Theme.text).preferredColorScheme(.dark)
        .focusedSceneValue(\.showMacShadeSettings, { page = .settings })
        .onAppear { if selection == nil { selection = store.games.first?.id } }
        .task {
            // `MacShade --start "<Spielname>"` selects and launches a game right away (handy for scripts).
            if let i = CommandLine.arguments.firstIndex(of: "--install-package"), i + 1 < CommandLine.arguments.count {   // headless check of the package download
                let name = CommandLine.arguments[i + 1]
                do {
                    guard let p = try await PackageManager.fetchList().first(where: { $0.name == name }) else { print("package not found"); return }
                    try await PackageManager.install(name: p.name, from: p.downloadURL); print("installed \(p.name)")
                } catch { print("failed: \(error)") }
            }
            if CommandLine.arguments.contains("--scan-games") {   // headless check of the game search: prints what the "Find games" sheet would list
                let games = store.games
                let result = await Task.detached { GameDiscovery.scan(GameDiscovery.defaultFolders(), existing: games) }.value
                for c in result.candidates { print("\(c.name) | \(c.path) | \(c.info.archs) | \(c.info.api.label)") }
                for path in result.unreadable { print(L("Could not search %@", path)) }
                print("scan done"); exit(0)
            }
            if CommandLine.arguments.contains("--hub") { page = .hub }
            for g in store.games where g.autoStart { launcher.start(g) }
            let a = CommandLine.arguments
            if let i = a.firstIndex(of: "--select"), i + 1 < a.count, let g = store.games.first(where: { $0.name == a[i + 1] }) { selectGame(g.id) }
            if let i = a.firstIndex(of: "--start"), i + 1 < a.count, let g = store.games.first(where: { $0.name == a[i + 1] }) { selectGame(g.id); launcher.start(g) }
        }
        .sheet(isPresented: $showPackages) { PackagesView() }
        .sheet(item: $renaming) { g in RenameSheet(game: g) { name in if let i = store.games.firstIndex(where: { $0.id == g.id }) { store.games[i].name = name } } }
        .sheet(isPresented: $showDiscover) { DiscoverView(onAdded: selectGame) }
        .onDrop(of: [.fileURL], isTargeted: nil) { providers in
            for p in providers {
                _ = p.loadObject(ofClass: URL.self) { url, _ in
                    guard let url else { return }
                    Task { @MainActor in addGame(url) }
                }
            }
            return true
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("MY GAMES").font(.system(size: 11, weight: .bold)).tracking(1).foregroundStyle(Theme.muted).padding(.horizontal, 10)
            ScrollViewReader { reader in
                ScrollView {
                    VStack(spacing: 2) {
                        ForEach(store.games) { g in
                            let on = g.id == selection && page == .games
                            let running = launcher.phase(of: g.id) == .running
                            Button { selectGame(g.id) } label: {
                                HStack(spacing: 12) {
                                    GameTile(name: g.name, path: g.sourcePath, size: 48)
                                    Text(g.name).font(.system(size: 14, weight: .bold)).lineLimit(1)
                                    Spacer(minLength: 4)
                                    Circle().fill(running ? Theme.good : Theme.lineStrong).frame(width: 8, height: 8)
                                }
                                .padding(.horizontal, 10).padding(.vertical, 6).contentShape(Rectangle())
                                .background(on ? Theme.raised : .clear, in: RoundedRectangle(cornerRadius: 12))
                            }.buttonStyle(.plain)
                            .accessibilityLabel(g.name)
                            .accessibilityValue(running ? L("Running") : "")
                            .accessibilityAddTraits(on ? .isSelected : [])
                            .id(g.id)
                            .contextMenu {
                                if running {
                                    Button("Quit game") { launcher.stop(g) }
                                } else {
                                    Button(g.captureMode ? L("Start with screen filter") : L("Start with ReShade")) {
                                        selectGame(g.id)
                                        launcher.start(g)
                                    }.disabled(launcher.isBusy(g.id))
                                }
                                Button("Rename game …") { renaming = g }
                                Divider()
                                Button("Remove from list", role: .destructive) { remove(g.id) }.disabled(launcher.isBusy(g.id))
                            }
                        }
                    }
                }
                .onChange(of: selection) { if let id = $0 { reader.scrollTo(id) } }
            }
            VStack(spacing: 8) {
                Button { page = .hub } label: { Label("Game Hub", systemImage: "square.grid.2x2").frame(maxWidth: .infinity) }.buttonStyle(SoftButton(tint: page == .hub ? Theme.accent : Theme.text))
                HStack(spacing: 8) {   // icons only: they save space and have tooltips
                    Button { pickApp() } label: { Label("Add game", systemImage: "plus").frame(maxWidth: .infinity) }
                        .buttonStyle(SoftButton()).help(L("Add game")).keyboardShortcut("o")
                    Button { showDiscover = true } label: { Label("Find games", systemImage: "magnifyingglass").frame(maxWidth: .infinity) }
                        .buttonStyle(SoftButton()).help(L("Find games")).keyboardShortcut("f", modifiers: [.command, .shift])
                    Button { page = page == .settings ? .games : .settings } label: { Label("Settings", systemImage: "gearshape").frame(maxWidth: .infinity) }
                        .buttonStyle(SoftButton(tint: page == .settings ? Theme.accent : Theme.text)).help(L("Settings"))
                }
                .labelStyle(.iconOnly)
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 18)
    }

    private func remove(_ id: UUID) {
        guard !launcher.isBusy(id) else { return }
        store.remove(id)
        guard !store.games.contains(where: { $0.id == id }) else { return }
        if selection == id { selection = store.games.first?.id }
    }

    private func pickApp() {
        let panel = NSOpenPanel()
        panel.message = L("Choose a game (.app)"); panel.allowedContentTypes = [.applicationBundle]; panel.directoryURL = URL(fileURLWithPath: "/Applications")
        if panel.runModal() == .OK, let url = panel.url { addGame(url) }
    }
}

@MainActor private var iconCache: [String: NSImage] = [:]
@MainActor func gameIcon(_ path: String) -> NSImage {
    if let i = iconCache[path] { return i }
    let i = NSWorkspace.shared.icon(forFile: path); iconCache[path] = i; return i
}

struct RenameSheet: View {
    let game: Game
    var done: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Rename game").font(.system(size: 18, weight: .heavy))
            TextField("Name", text: $name).textFieldStyle(.roundedBorder).onSubmit(save)
            HStack { Spacer(); Button("Cancel") { dismiss() }.buttonStyle(SoftButton()); Button("Save", action: save).buttonStyle(SoftButton(tint: Theme.accent)).disabled(name.trimmingCharacters(in: .whitespaces).isEmpty) }
        }
        .padding(22).frame(width: 380).background(Theme.bg).preferredColorScheme(.dark).onAppear { name = game.name }
    }
    private func save() { let n = name.trimmingCharacters(in: .whitespaces); guard !n.isEmpty else { return }; done(n); dismiss() }
}
