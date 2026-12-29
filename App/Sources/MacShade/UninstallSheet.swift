import SwiftUI

struct UninstallTarget: Identifiable {
    enum Kind { case original, copy, profile, banner }
    let kind: Kind, title: String, url: URL
    var id: URL { url }

    /// Only known app-owned locations and the explicitly added .app are eligible.
    /// Never walk launch arguments or follow a symlink to its target.
    static func targets(_ game: Game, among games: [Game] = []) -> [Self] {
        let source = URL(fileURLWithPath: game.sourcePath).standardizedFileURL
        var entries = [
            Self(kind: .copy, title: L("Game copy"), url: Paths.copy(for: game)),
            Self(kind: .profile, title: L("Profile and screenshots"), url: Paths.instance(for: game)),
            Self(kind: .banner, title: L("Banner"), url: Paths.banner(for: game))
        ]
        // A Duke profile owns neither the Raze engine nor its GRP. A different
        // profile also must not remove an engine that another game still uses.
        let shared = games.contains { $0.id != game.id && URL(fileURLWithPath: $0.sourcePath).standardizedFileURL == source }
        if source.pathExtension.lowercased() == "app", !shared, !Duke3D.matches(game) {
            entries.insert(Self(kind: .original, title: L("Original game"), url: source), at: 0)
        }
        return entries.filter { FileManager.default.fileExists(atPath: $0.url.path) }
    }
}

struct UninstallSheet: View {
    let game: Game, onRemove: () -> Void
    @EnvironmentObject var launcher: Launcher
    @EnvironmentObject var store: Store
    @Environment(\.dismiss) private var dismiss
    @State private var choices: [UninstallTarget] = []
    @State private var selected = Set<URL>()
    @State private var confirm = false
    @State private var error: String?

    private var confirmed: [URL] { choices.map(\.url).filter { selected.contains($0) } }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(L("Uninstall “%@”?", game.name)).font(.title2.bold())
            Text("Select items to move to the Trash.")
            ForEach(choices) { target in
                Toggle(isOn: Binding(get: { selected.contains(target.url) }, set: { on in
                    if on { selected.insert(target.url) } else { selected.remove(target.url) }
                })) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(target.title).bold().foregroundStyle(target.kind == .original ? Theme.bad : Theme.text)
                        Text(target.url.path).font(.caption).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            Text("Shared data and folders from launch arguments stay untouched.").font(.callout).foregroundStyle(Theme.muted)
            if let error { Text(error).foregroundStyle(Theme.bad) }
            HStack {
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button("Continue …") { confirm = true }.disabled(confirmed.isEmpty || launcher.isBusy(game.id))
            }
        }
        .padding(24).frame(width: 520).background(Theme.rail).preferredColorScheme(.dark)
        .onAppear { choices = UninstallTarget.targets(game, among: store.games) }
        .alert(L("Really uninstall “%@”?", game.name), isPresented: $confirm, presenting: confirmed) { urls in
            Button("Cancel", role: .cancel) {}
            Button("Move to Trash", role: .destructive) { trash(urls) }
        } message: { urls in
            Text(L("The items above go to the Trash and the game leaves your list. You can still restore them from the Trash.") + "\n\n" + urls.map(\.path).joined(separator: "\n"))
        }
    }

    private func trash(_ urls: [URL]) {
        guard !launcher.isBusy(game.id), !urls.isEmpty else { return }
        let current = UninstallTarget.targets(game, among: store.games)
        let allowed = Set(current.map(\.url))
        guard Set(urls).isSubset(of: allowed) else {
            choices = current
            selected.formIntersection(allowed)
            return
        }
        do {
            for url in urls {
                try FileManager.default.trashItem(at: url, resultingItemURL: nil)
                choices.removeAll { $0.url == url }
                selected.remove(url)
            }
            dismiss()
            onRemove()
        } catch { self.error = error.localizedDescription }
    }
}
