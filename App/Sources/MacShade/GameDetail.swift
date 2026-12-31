import SwiftUI
import UniformTypeIdentifiers

/// First start / empty list: three steps and the two ways to add games.
struct WelcomeView: View {
    let pick: () -> Void, find: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 32) {
            VStack(alignment: .leading, spacing: 12) {
                Text("WELCOME").font(.system(size: 13, weight: .bold)).tracking(1.2).foregroundStyle(Theme.accent)
                Text("Better looking games.\nIn three steps.").font(.system(size: 46, weight: .heavy)).lineSpacing(0)
                Text("ReShade improves colours, sharpness and light in your games on the Mac. Your original stays untouched.").font(.system(size: 17)).foregroundStyle(Theme.muted).frame(maxWidth: 520, alignment: .leading)
            }
            VStack(alignment: .leading, spacing: 18) {
                step(1, "Add games", "We search for them, or you choose them yourself.")
                step(2, "Choose a look", "Every game gets fitting looks. You can switch any time.")
                step(3, "Start ReShade", "In the game, a key opens the ReShade menu.")
            }
            HStack(spacing: 12) {
                Button("Search games automatically", action: find).buttonStyle(BigButton())
                Button("Choose a game yourself …", action: pick).buttonStyle(SoftButton()).controlSize(.large)
            }
            Text("Drop a game (.app) here").font(.system(size: 13)).foregroundStyle(Theme.muted)
        }
        .padding(48).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }
    private func step(_ n: Int, _ title: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Text("\(n)").font(.system(size: 14, weight: .heavy)).foregroundStyle(Theme.accent).frame(width: 30, height: 30).background(Theme.raised, in: Circle())
            VStack(alignment: .leading, spacing: 2) {
                Text(LocalizedStringKey(title)).font(.system(size: 16, weight: .bold))
                Text(LocalizedStringKey(text)).font(.system(size: 14)).foregroundStyle(Theme.muted)
            }
        }
    }
}

struct GameDetail: View {
    @Binding var game: Game
    var onRemove: () -> Void
    @EnvironmentObject var launcher: Launcher
    @State private var info: GameInfo?
    @State private var open = Set<String>()
    @State private var inspectorVisible = true
    @State private var showReShadeLog = true
    @State private var reviewingReport = false
    @State private var looks: [Look] = []
    @State private var catalog: TechniqueCatalog?
    @State private var activePreset = ""
    @State private var initialLook: String?
    @State private var history: [Presets.Edit] = []
    @State private var error: String?
    @State private var search = ""
    @State private var action: LookAction?
    @State private var typedName = ""
    @State private var renaming = false
    @State private var naming = false
    @State private var copyUsage: Int64 = 0
    @State private var captureAllowed = CGPreflightScreenCaptureAccess()
    @State private var uninstalling = false
    @State private var effectiveKeys: (overlay: String, effects: String)?
    @State private var showPackages = false

    enum LookAction: String, Identifiable {
        case restore, delete
        var id: String { rawValue }
    }
    private var phase: Phase { launcher.phase(of: game.id) }
    private var busy: Bool { launcher.isBusy(game.id) }
    private var instance: URL { Paths.instance(for: game) }
    private var hasLog: Bool { !(launcher.log[game.id] ?? "").isEmpty || !(launcher.reshadeLog[game.id] ?? "").isEmpty }
    private var failed: Bool { if case .failed = phase { return true }; return false }
    private var selected: Look? { looks.first { $0.name == activePreset } }
    private var status: RenderStatus { launcher.renderStatus[game.id] ?? RenderStatus() }
    private var directUnavailable: Bool {
        guard let info else { return false }
        return info.api == .staticVulkan || (info.archs != "?" && !info.archs.contains("arm64"))
    }
    private var canStart: Bool {
        !busy && (game.captureMode || (info != nil && !directUnavailable)) && !looks.isEmpty
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            HStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 0) {
                    lookControls.padding(.horizontal, 20).padding(.top, 16).padding(.bottom, 10)
                    ScrollViewReader { reader in
                        ScrollView { lookList.padding(.horizontal, 20).padding(.top, 2).padding(.bottom, 16) }
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .onChange(of: activePreset) { name in
                                if !name.isEmpty { reader.scrollTo(name) }
                            }
                    }
                }
                if inspectorVisible {
                    Divider()
                    inspector.frame(width: 336)
                }
            }
            Divider()
            footer
        }
        .task(id: game.sourcePath) {
            let path = game.sourcePath
            launcher.loadReport(for: game.id)
            captureAllowed = CGPreflightScreenCaptureAccess()
            refresh(prepare: !busy)
            async let inspected = Task.detached(priority: .userInitiated) { inspectGame(path) }.value
            async let usage = Task.detached(priority: .utility) { [u = Paths.copy(for: game)] in Paths.diskUsage(u) }.value
            await loadCatalog()
            let result = await inspected
            guard !Task.isCancelled else { return }
            info = result
            launcher.inspections[game.id] = result
            if !busy, !FileManager.default.fileExists(atPath: instance.appendingPathComponent(".depthdefs").path) { refresh(prepare: true) }
            copyUsage = await usage
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            captureAllowed = CGPreflightScreenCaptureAccess()
            if !busy { refresh(); Task { await loadCatalog() } }
        }
        .onChange(of: phase) { phase in
            if phase == .running { history = []; error = nil }
            if !busy || failed { refresh() }
            if failed { inspectorVisible = true }
            if phase == .running || phase == .idle {
                Task { copyUsage = await Task.detached { [u = Paths.copy(for: game)] in Paths.diskUsage(u) }.value }
            }
        }
        .onChange(of: status) { state in
            if !state.failedShortcuts.isEmpty { inspectorVisible = true; open.insert("Hotkeys in the game") }
            if state.shaderError { inspectorVisible = true; if game.diagnosticLogging { open.insert("Advanced") } }
        }
        .onReceive(NotificationCenter.default.publisher(for: .effectsChanged)) { _ in
            Task { await loadCatalog() }
        }
        .onChange(of: game.overlayKey) { _ in effectiveKeys = nil }
        .onChange(of: game.effectsKey) { _ in effectiveKeys = nil }
        .onChange(of: game.screenshotKey) { _ in effectiveKeys = nil }
        .sheet(isPresented: $uninstalling) { UninstallSheet(game: game, onRemove: onRemove) }
        .sheet(isPresented: $reviewingReport) {
            if let entry = launcher.reports[game.id] {
                DiagnosticPreview(entry: entry)
            }
        }
        .sheet(isPresented: $showPackages, onDismiss: { Task { await loadCatalog() } }) { PackagesView() }
        .alert(renaming ? L("Rename") : L("Save as new look"), isPresented: $naming) {
            TextField("Look name", text: $typedName)
            Button("Cancel", role: .cancel) {}
            Button(renaming ? L("Rename") : L("Save as new look")) {
                perform {
                    if renaming { try Presets.rename(activePreset, to: typedName, for: game) }
                    else {
                        let data = try Data(contentsOf: Presets.url(activePreset, for: game))
                        try Presets.create(data, named: Presets.fileName(from: typedName), for: game)
                    }
                }
            }
        }
        .alert(item: $action) { choice in
            let reset = choice == .restore
            return Alert(title: Text(reset ? L("Restore default preset") : L("Delete selected preset")),
                         message: Text(reset ? L("Only Look.ini will be reset. A backup is saved first.") : activePreset),
                         primaryButton: .destructive(Text(reset ? L("Reset") : L("Move to Trash"))) {
                perform {
                    if reset { try Presets.restoreDefault(for: game) }
                    else { try Presets.delete(activePreset, for: game) }
                }
            }, secondaryButton: .cancel())
        }
    }

    private var predictedPath: String {
        guard let info else { return L("Preparing …") }
        if info.api == .bridge && info.linksGL != info.linksMetal { return info.linksGL ? "OpenGL" : "Metal" }
        return info.api == .unknown ? L("Compatibility unknown") : info.api.shortLabel
    }

    private var header: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 5) {
                Text(selected?.title ?? (looks.isEmpty ? L("Choose your look") : L("External preset"))).font(.system(size: 18, weight: .bold)).lineLimit(1)
                HStack(spacing: 6) {
                    Image(systemName: game.captureMode ? "macwindow" : "gamecontroller")
                    Text(game.captureMode ? L("Screen filter") : predictedPath)
                        .lineLimit(1)
                }.font(.caption).foregroundStyle(Theme.muted)
            }
            Spacer(minLength: 0)
            VStack(alignment: .trailing, spacing: 5) {
                shortcut("Open overlay", game.captureMode ? game.overlayKey.label : effectiveKeys?.overlay ?? game.overlayKey.label)
                shortcut("Effects on/off", game.captureMode ? game.effectsKey.label : effectiveKeys?.effects ?? game.effectsKey.label)
            }
            Button { inspectorVisible.toggle() } label: {
                Image(systemName: "sidebar.right").foregroundStyle(inspectorVisible ? Theme.accent : Theme.text)
                    .frame(width: 26, height: 28).contentShape(Rectangle())
            }.buttonStyle(.plain).help(L("Start & performance")).accessibilityLabel(Text("Start & performance"))
            .accessibilityValue(Text(inspectorVisible ? L("Hide details") : L("Details")))
        }.padding(.horizontal, 22).padding(.vertical, 12).background(Theme.rail)
    }

    private func shortcut(_ title: String, _ key: String) -> some View {
        HStack(spacing: 7) {
            Text(LocalizedStringKey(title)).foregroundStyle(Theme.muted)
            Text(key).fontWeight(.semibold).padding(.horizontal, 6).padding(.vertical, 2)
                .background(Theme.raised, in: RoundedRectangle(cornerRadius: 4))
        }.font(.caption)
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let error {
                HStack(alignment: .top) {
                    Label(error, systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(Theme.bad).textSelection(.enabled)
                    Spacer()
                    if error.hasPrefix(L("Missing effects: %@", "")) {
                        Button("Effect packages") { showPackages = true }.buttonStyle(.link)
                    } else {
                        Button("Reload") { self.error = nil; refresh(prepare: !busy) }.buttonStyle(.link)
                    }
                    Button { self.error = nil; refresh() } label: { Image(systemName: "xmark.circle") }
                        .buttonStyle(.plain).accessibilityLabel(Text("Close"))
                }
            }
            if failed {
                HStack {
                    statusView
                    Spacer()
                    if game.diagnosticLogging && launcher.reports[game.id] != nil {
                        reviewButton
                    } else if !game.diagnosticLogging {
                        Toggle("Diagnostic logging", isOn: $game.diagnosticLogging)
                            .toggleStyle(.switch).controlSize(.small).disabled(busy)
                    }
                }
            }
            HStack(spacing: 10) {
                if !failed { statusView }
                Spacer(minLength: 2)
                if phase == .running {
                    Button { launcher.stop(game) } label: { Label("Quit game", systemImage: "stop.fill") }.buttonStyle(BigButton(stop: true, small: true))
                } else {
                    Button("Start without effects") { launcher.startPlain(game) }.buttonStyle(QuietButton()).disabled(busy)
                    Button { launcher.start(game) } label: {
                        Label(game.captureMode ? L("Start with screen filter") : L("Start with ReShade"), systemImage: "play.fill")
                    }.buttonStyle(BigButton(small: true)).disabled(!canStart).keyboardShortcut(.return, modifiers: .command)
                }
            }
        }.padding(.horizontal, 20).padding(.vertical, 12).background(Theme.rail)
    }

    @ViewBuilder private var statusView: some View {
        switch phase {
        case .idle:
            if !game.captureMode && directUnavailable { Text("Not supported").foregroundStyle(Theme.warn) }
            else if game.captureMode && !captureAllowed { Text("Screen Recording: not allowed yet").foregroundStyle(Theme.warn) }
            else if info == nil { ProgressView().controlSize(.small) }
            else if let path = status.path { Text(L("Last start: %@", path.label)).font(.caption).foregroundStyle(Theme.muted) }
            else { Label("Ready", systemImage: "checkmark.circle").foregroundStyle(Theme.good) }
        case .preparing(let m): HStack(spacing: 6) { ProgressView().controlSize(.small); Text(m).font(.caption) }
        case .running:
            if status.shaderError { Label(game.diagnosticLogging ? L("Check the shader log") : L("Shader error"), systemImage: "exclamationmark.triangle").foregroundStyle(Theme.warn) }
            else if !status.failedShortcuts.isEmpty { Label("Hotkeys in the game", systemImage: "exclamationmark.triangle").foregroundStyle(Theme.warn) }
            else if let path = status.path, !game.captureMode || path == .filter || path == .filterPipeline || path == .filterFailed {
                let active = status.effects == .active && path != .filterFailed
                let effect = active ? L("Effects active") : status.effects == .off ? L("Effects off") : L("Preparing …")
                let mode = path == .vulkan ? "" : " · " + (path.pipelined ? L("Buffered") : L("Synchronous"))
                Label(path == .filterFailed ? path.label : effect + " · " + path.label + mode,
                      systemImage: active ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(active ? Theme.good : Theme.warn)
            } else if status.metalPresented {
                Label("Metal detected · waiting for processing", systemImage: "clock").foregroundStyle(Theme.warn)
            } else { Label("Game running · waiting for the first frame", systemImage: "clock").foregroundStyle(Theme.warn) }
        case .failed(let m): Text(m).font(.caption).foregroundStyle(Theme.bad).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var lookControls: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Choose your look").font(.system(size: 17, weight: .bold))
                Spacer()
                Menu {
                    Button("Import preset …") { importPreset() }.disabled(catalog == nil)
                    Button("Show folder") { NSWorkspace.shared.open(instance) }
                    Button("Restore default preset") { action = .restore }
                    Divider()
                    Button("Delete selected preset", role: .destructive) { action = .delete }.disabled(selected?.template != false)
                } label: { Label("More …", systemImage: "ellipsis.circle") }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().disabled(busy)
            }
            if looks.count > 6 || !search.isEmpty {
                TextField("Search looks", text: $search).textFieldStyle(.roundedBorder)
            }
        }
    }

    private var lookList: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !game.captureMode {
                let advice = PortAdvice.incompatible(game.name)
                if directUnavailable {
                    Text(info?.api == .staticVulkan ? GraphicsAPI.staticVulkan.label : L("The game has no arm64 version; ReShade is arm64 and cannot be loaded."))
                        .font(.callout).foregroundStyle(Theme.warn)
                } else if let advice {
                    Text(advice).foregroundStyle(Theme.warn).font(.callout)
                }
                if directUnavailable || advice != nil || status.shouldSuggestScreenFilter(phase: phase, captureMode: game.captureMode) {
                    Button("Use the screen filter mode") { setCapture(true) }.buttonStyle(SoftButton()).disabled(busy)
                }
            }
            let filtered = looks.filter { search.isEmpty || $0.title.localizedCaseInsensitiveContains(search) || $0.name.localizedCaseInsensitiveContains(search) }
            if filtered.isEmpty && !search.isEmpty { Text("No matching looks").foregroundStyle(Theme.muted) }
            ForEach(filtered) { look in
                LookRow(look: look, selected: look.name == activePreset, catalog: catalog, game: game) {
                    guard look.name != activePreset else { inspectorVisible = true; return }
                    perform { try Presets.activate(look.name, for: game) }
                }.disabled(busy).id(look.name)
            }
            if let b = PortAdvice.better(for: game.name) {
                Link(L("Better experience: %@", b.name), destination: b.url).foregroundStyle(Theme.accent).help(b.why)
            }
            Text("Pass counts are estimates, not FPS.").font(.caption).foregroundStyle(Theme.muted)
        }
    }

    private func loadCatalog() async {
        let value = await CatalogCache.shared.current()
        if !Task.isCancelled { catalog = value }
    }

    private func refresh(prepare: Bool = false) {
        do {
            if prepare { try Launcher.prepareInstance(game, info: info) }
            let config = try INI(reading: instance.appendingPathComponent("ReShade.ini"), create: true)
            let fallback = config.ids("TechniqueSorting", section: "GENERAL")
            let templates = Presets.bundledNames(for: game).union([Presets.defaultName])
            var files = [Look]()
            for name in Presets.list(for: game) {
                do {
                    let preset = try INI(reading: Presets.url(name, for: game))
                    files.append(Look(name: name, preset: preset, ids: preset.orderedTechniques(fallback: fallback), template: templates.contains(name)))
                } catch { self.error = error.localizedDescription }
            }
            activePreset = Presets.active(for: game) ?? ""
            // Start with the saved choice in view. Don't move the clicked row under the pointer.
            if initialLook == nil && !activePreset.isEmpty { initialLook = activePreset }
            looks = files.sorted {
                ($0.name == initialLook ? -1 : $0.entry, $0.name) < ($1.name == initialLook ? -1 : $1.entry, $1.name)
            }
            let wanted = "\(game.overlayKey.iniValue);\(game.screenshotKey.iniValue);\(game.effectsKey.iniValue)"
            if (try? String(contentsOf: instance.appendingPathComponent(".keys"), encoding: .utf8)) == wanted {
                func label(_ name: String, _ fallback: KeyBinding) -> String {
                    let values = (config.get("INPUT", name) ?? "").split(separator: ",").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
                    guard values.count == 4 else { return fallback.label }
                    return KeyBinding(vk: values[0], ctrl: values[1] != 0, shift: values[2] != 0, alt: values[3] != 0).label
                }
                effectiveKeys = (label("KeyOverlay", game.overlayKey), label("KeyEffects", game.effectsKey))
            }
        } catch { self.error = error.localizedDescription }
    }

    private func perform(_ body: () throws -> Void) {
        guard !busy else { return }
        do { try body(); history = []; error = nil; search = "" }
        catch { self.error = error.localizedDescription }
        refresh()
    }

    private func importPreset() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.init(filenameExtension: "ini")!, .plainText]
        panel.message = L("Choose a ReShade preset (.ini)")
        guard panel.runModal() == .OK, let url = panel.url, let catalog else { return }
        perform { _ = try Presets.importPreset(url, for: game, catalog: catalog) }
    }

    private func edit(_ look: Look, update: (inout INI) -> Void) {
        guard !busy, activePreset == look.name else { return }
        do {
            let change = try Presets.edit(look.name, for: game, expected: look.preset, update: update)
            history.append(change)
            if history.count > 25 { history.removeFirst() }
            search = ""
            error = nil
        } catch { self.error = error.localizedDescription }
        refresh()
    }

    private func undo() {
        guard !busy, let change = history.last, change.target == activePreset else { return }
        do { try change.undo(for: game); history.removeLast(); error = nil }
        catch { self.error = error.localizedDescription }
        refresh()
    }

    private var inspector: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text("Start & performance").font(.system(size: 17, weight: .bold))
                performanceSection.disabled(busy)
                diagnostics
                Divider()
                if let look = selected {
                    HStack {
                        Text("Effect settings").font(.system(size: 15, weight: .bold))
                        Spacer()
                        if history.last?.target == activePreset {
                            Button("Undo", action: undo).buttonStyle(.link).keyboardShortcut("z").disabled(busy)
                        }
                    }
                    LookEditor(look: look, catalog: catalog, filter: game.captureMode, edit: { edit(look, update: $0) }, nameLook: { rename in
                        typedName = rename ? String(activePreset.dropLast(4)) : L("%@ copy", String(activePreset.dropLast(4)))
                        renaming = rename
                        naming = true
                    }).id(look.name).disabled(busy)
                }
                section("Start") { startTab.disabled(busy) }
                section("Hotkeys in the game") { keysSection.disabled(busy) }
                section("Advanced") { advancedTab }
            }.padding(16)
        }.background(Theme.rail)
    }
    private func section<C: View>(_ title: String, @ViewBuilder _ content: () -> C) -> some View {
        let isOpen = open.contains(title)
        return VStack(alignment: .leading, spacing: 12) {
            Button { if isOpen { open.remove(title) } else { open.insert(title) } } label: {
                HStack {
                    Text(LocalizedStringKey(title)).font(.system(size: 14, weight: .bold))
                    Spacer()
                    Image(systemName: "chevron.right").font(.system(size: 11, weight: .bold)).rotationEffect(.degrees(isOpen ? 90 : 0)).foregroundStyle(Theme.muted)
                }.contentShape(Rectangle())
            }.buttonStyle(.plain)
            if isOpen { content().fixedSize(horizontal: false, vertical: true) }
        }
        .padding(14).frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 14)).overlay(RoundedRectangle(cornerRadius: 14).stroke(Theme.line))
    }

    /// Turns the screen filter mode on or off; switching it on asks for the Screen Recording permission right away, not at the first start.
    private func setCapture(_ on: Bool) {
        game.captureMode = on
        inspectorVisible = true
        if on && !CGPreflightScreenCaptureAccess() { _ = CGRequestScreenCaptureAccess() }
        captureAllowed = CGPreflightScreenCaptureAccess()
    }

    private var performanceSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker("Start mode", selection: Binding(get: { game.captureMode }, set: setCapture)) {
                Text("In game").tag(false)
                Text("Screen filter").tag(true)
            }.pickerStyle(.segmented).labelsHidden()
            let modes = LaunchOptions.suggestions(for: game).filter { $0.display != nil }
            if !modes.isEmpty {
                Picker("Display mode", selection: Binding(get: {
                    LaunchOptions.displayMode(modes, arguments: game.arguments)
                }, set: { mode in
                    if let choice = modes.first(where: { $0.display == mode }) {
                        game.arguments = LaunchOptions.adding(choice, to: game.arguments)
                    } else {
                        game.arguments = LaunchOptions.resetDisplay(game.arguments)
                    }
                })) {
                    Text("Default").tag(LaunchSuggestion.DisplayMode.automatic)
                    ForEach(modes) { choice in
                        Text(LocalizedStringKey(choice.title)).tag(choice.display ?? .automatic)
                    }
                }.pickerStyle(.menu)
            }
            if game.captureMode {
                Text("Captures the game window. No game copy or depth effects.").font(.caption).foregroundStyle(Theme.muted)
                if !captureAllowed {
                    Text("Screen Recording: not allowed yet").foregroundStyle(Theme.warn)
                    Button("Open System Settings") {
                        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
                    }.buttonStyle(.link)
                }
                Picker("Resolution", selection: $game.captureSize) {
                    Text("Original").tag(Game.CaptureSize.original)
                    Text("Dynamic · 100 / 90 / 75 %").tag(Game.CaptureSize.dynamic)
                    Text("Half size · 25 % of pixels").tag(Game.CaptureSize.half)
                }
                if game.captureSize != .original { Text("Reduced resolution softens the image.").font(.caption).foregroundStyle(Theme.warn) }
                Toggle("Buffer frames", isOn: $game.pipelineFilter)
            } else if info?.api != .vulkan && !directUnavailable {
                if info?.linksGL == true || info?.linksMetal != true {
                    Toggle("Buffer OpenGL frames", isOn: $game.pipeline)
                }
                if (info?.linksMetal == true || info?.linksGL != true) && status.path != .metal4 {
                    Toggle("Buffer Metal frames", isOn: $game.pipelineMetal)
                }
            }
            if game.captureMode || (info?.api != .vulkan && !directUnavailable) {
                Text("Buffering adds about two frames of input delay.").font(.caption).foregroundStyle(Theme.muted)
            }
            let steps = Array(Set([0, 30, 60, 120, 144, game.fpsLimit])).sorted()
            Picker(game.captureMode ? L("Filter frame rate") : L("Frame rate limit"), selection: $game.fpsLimit) {
                ForEach(steps, id: \.self) { Text($0 == 0 ? L("No limit") : "\($0) FPS").tag($0) }
            }
            if !directUnavailable && game.suggestUnrealLimit(executable: info?.executable, gpu: SharpProfile.deviceName) {
                Button("Try 120 FPS for steadier frame times in Unreal with Metal") {
                    game.fpsLimit = 120
                }.buttonStyle(.link).font(.caption).fixedSize(horizontal: false, vertical: true)
            }
        }.tint(Theme.accent)
    }

    private var startTab: some View {
        VStack(alignment: .leading, spacing: 12) {
            LaunchOptionsBox(game: $game)
            Toggle("Start this game automatically when the app opens", isOn: $game.autoStart).tint(Theme.accent)
        }
    }

    private func suggest(_ key: KeyBinding) {
        guard key != game.screenshotKey && key != game.effectsKey else {
            error = L("Another action already uses this shortcut.")
            return
        }
        game.overlayKey = key
    }

    private var keysSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Click a key, then press the combination you want.").font(.system(size: 12.5)).foregroundStyle(Theme.muted)
            Card {
                KeyRecorder(title: "Open overlay", binding: $game.overlayKey, conflicts: [game.screenshotKey, game.effectsKey], registrationFailed: status.failedShortcuts.contains(1))
                Divider().overlay(Theme.line)
                KeyRecorder(title: "Screenshot", binding: $game.screenshotKey, conflicts: [game.overlayKey, game.effectsKey], registrationFailed: status.failedShortcuts.contains(3))
                Divider().overlay(Theme.line)
                KeyRecorder(title: "Effects on/off", binding: $game.effectsKey, conflicts: [game.overlayKey, game.screenshotKey], registrationFailed: status.failedShortcuts.contains(2))
            }
            Text("Suggestions for the overlay key").font(.system(size: 13)).foregroundStyle(Theme.muted)
            Flow {
                Button("Home (Fn + ←)") { suggest(.home) }.buttonStyle(SoftButton())
                Button("F10") { suggest(KeyBinding(vk: 0x79)) }.buttonStyle(SoftButton())
                Button("Ctrl + Shift + O") { suggest(KeyBinding(vk: 0x4F, ctrl: true, shift: true)) }.buttonStyle(SoftButton())
            }
            Text("Applied at the next start. Changes made later inside ReShade (Settings) are kept as long as you change nothing here.").font(.caption).foregroundStyle(Theme.muted)
            Button("Screenshots") { NSWorkspace.shared.open(instance.appendingPathComponent("Screenshots")) }.buttonStyle(SoftButton())
        }
    }

    private var advancedTab: some View {
        VStack(alignment: .leading, spacing: 12) {
            Card {
                Text("Name").font(.system(size: 15, weight: .bold))
                TextField("Name", text: $game.name).textFieldStyle(.roundedBorder).frame(maxWidth: 360)
            }
            VStack(alignment: .leading, spacing: 12) {
                Card {
                    Text("Game copy").font(.system(size: 15, weight: .bold))
                    if game.captureMode { Text("Not used in screen filter mode: the original app is started.").font(.system(size: 13)).foregroundStyle(Theme.accent) }
                    Text(copyUsage == 0 ? L("There is no copy yet.") : L("Frees %@. It is made again at the next start.", ByteCountFormatter.string(fromByteCount: copyUsage, countStyle: .file))).font(.system(size: 13)).foregroundStyle(Theme.muted)
                    Flow {
                        Button("Recreate the game copy") { launcher.start(game, force: true) }.buttonStyle(SoftButton()).disabled(busy || game.captureMode)
                        Button("Delete the game copy") { Paths.deleteCopy(of: game); copyUsage = 0 }.buttonStyle(SoftButton(tint: Theme.bad)).disabled(busy || copyUsage == 0)
                    }
                    Divider().overlay(Theme.line)
                    Toggle("Suppress the macOS restore-windows dialog (-ApplePersistenceIgnoreState)", isOn: $game.suppressRestoreDialog).toggleStyle(.switch).tint(Theme.accent).font(.system(size: 13))
                }
                Card {
                    Text("Folders").font(.system(size: 15, weight: .bold))
                    Text("Add your own effects (.fx) as a folder with “Shaders” and “Textures” to the collections.").font(.system(size: 13)).foregroundStyle(Theme.muted)
                    Flow {
                        Button("Effect collections") { NSWorkspace.shared.open(Paths.collections) }.buttonStyle(SoftButton())
                        Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: game.sourcePath)]) }.buttonStyle(SoftButton())
                    }
                    Divider().overlay(Theme.line)
                    Button("Remove from list", role: .destructive, action: onRemove).buttonStyle(SoftButton(tint: Theme.bad)).disabled(busy)
                }
            }
            Button { uninstalling = true } label: { Label("Uninstall game …", systemImage: "trash") }
                .buttonStyle(SoftButton(tint: Theme.bad)).disabled(busy)
            if hasLog { logBox }
        }
    }

    private var reviewButton: some View {
        Button { reviewingReport = true } label: {
            Label("Review report", systemImage: "envelope")
        }.buttonStyle(.link)
    }

    private var diagnostics: some View {
        VStack(alignment: .leading, spacing: 7) {
            Toggle(isOn: $game.diagnosticLogging) {
                Label("Diagnostic logging", systemImage: "doc.text.magnifyingglass")
            }.toggleStyle(.switch).controlSize(.small).tint(Theme.accent).disabled(busy)
                .help(L("Record game and ReShade logs locally on launches with effects."))
            if busy && game.diagnosticLogging {
                Label("Recording diagnostics", systemImage: "record.circle").foregroundStyle(Theme.warn)
            } else {
                if game.diagnosticLogging {
                    Text("Record game and ReShade logs locally on launches with effects.").foregroundStyle(Theme.muted)
                } else if failed {
                    Text("Logging is off. Enable it before the next launch with effects.").foregroundStyle(Theme.muted)
                }
                if let entry = launcher.reports[game.id] {
                    Text(L("Last recorded launch") + " · " + entry.date.formatted(date: .numeric, time: .shortened))
                        .foregroundStyle(Theme.muted)
                    reviewButton
                    if launcher.reportSaveFailed.contains(game.id) {
                        Text("Log file is not writable.").foregroundStyle(Theme.warn)
                    }
                }
            }
        }.font(.callout).fixedSize(horizontal: false, vertical: true)
    }

    private var logBox: some View {
        Card {
            HStack {
                Text("Log").font(.system(size: 15, weight: .bold))
                Spacer()
                Picker("Log", selection: $showReShadeLog) { Text("ReShade").tag(true); Text("Game").tag(false) }.pickerStyle(.segmented).frame(maxWidth: 155).labelsHidden()
            }
            let text = (showReShadeLog ? launcher.reshadeLog[game.id] : launcher.log[game.id]) ?? ""
            ScrollView { Text(verbatim: text.isEmpty ? L("No log entries for this launch.") : text).font(.system(size: 11.5, design: .monospaced)).foregroundStyle(Color(hex: 0xB9C1D0)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                .frame(height: 180).padding(10).background(Color(hex: 0x0B0D11), in: RoundedRectangle(cornerRadius: 10))
            Text("Local logs may contain private information. They are not attached.").font(.caption).foregroundStyle(Theme.muted)
            Button("Show in Finder") {
                let file = showReShadeLog ? instance.appendingPathComponent("ReShade.log") : Paths.logs.appendingPathComponent(game.id.uuidString + ".log")
                NSWorkspace.shared.activateFileViewerSelecting([file])
            }.buttonStyle(.link).disabled(text.isEmpty)
        }
    }
}
