import SwiftUI

struct Look: Identifiable {
    let name: String, preset: INI, ids: [String], template: Bool
    var id: String { name }

    var entry: Int {
        if name == Presets.defaultName { return 0 }
        if name == "Sharp-Only.ini" { return 1 }
        if template && name.hasSuffix("-Retro.ini") { return 2 }
        return template ? 4 : 3
    }
    @MainActor var title: String {
        if entry == 2 { return "Retro" }
        if template && name.hasPrefix("Look-") { return String(name.dropFirst(5).dropLast(4)) }
        return Presets.displayName(name)
    }

    @MainActor var summary: String {
        let details = Presets.explain(preset, ids: ids)
        if ids.isEmpty { return L("No shader selected: the game stays as it is.") }
        if entry == 2 && ids.contains("AdvancedCRT@CRT.fx") { return L("Classic CRT scanlines") }
        switch name {
        case "Look-Soft.ini": return L("Gentle sharpening and subtle bloom")
        case "Look-Cinematic.ini": return L("Soft glow and muted colours")
        case "Look-Vivid.ini": return L("Richer colours and sharper textures")
        default: break
        }
        if preset.macLookMode == 2 && ids.contains("ContrastAdaptiveSharpen@CAS.fx") { return L("CAS sharpening and soft light") }
        let names = details.map { $0.detail.isEmpty ? $0.title : $0.detail }
        return names.prefix(2).joined(separator: " · ")
    }
}

struct LookRow: View {
    let look: Look, selected: Bool, catalog: TechniqueCatalog?
    let game: Game
    let select: () -> Void
    @State private var hovering = false

    var body: some View {
        let full = look.name == "Sharp-Only.ini" && look.template &&
            SharpProfile.override(name: look.name, data: Data(look.preset.text.utf8), for: game) != nil
        Button(action: select) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 18)).foregroundStyle(selected ? Theme.accent : Theme.muted)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        Text(look.title).font(.system(size: 15, weight: .semibold)).lineLimit(2)
                        Spacer(minLength: 3)
                        if !look.template { Text("Own").font(.caption).foregroundStyle(Theme.accent) }
                    }
                    Text(look.summary).font(.system(size: 12.5)).foregroundStyle(Theme.muted)
                        .fixedSize(horizontal: false, vertical: true)
                    if full {
                        Text("Original sharpening for uncapped ioquake3 on M5")
                            .font(.caption).foregroundStyle(Theme.muted)
                    }
                    if let catalog {
                        if let m = catalog.metrics(look.preset, ids: look.ids, fullMacLook: full), m.passes > 0 {
                            Text((m.passes == 1 && m.full == 1 ? L("One full-screen pass") : L("%d passes · %d full-screen", m.passes, m.full)) + (m.depth ? " · " + L("Depth") : ""))
                                .font(.caption.monospacedDigit()).foregroundStyle(m.depth ? Theme.warn : Theme.muted)
                        } else if look.ids.contains(where: { !catalog.contains($0) }) {
                            Label("Missing effects", systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(Theme.warn)
                        }
                    }
                }
            }
            .padding(.horizontal, 14).padding(.vertical, 12).frame(maxWidth: .infinity, alignment: .leading)
            .background(selected ? Theme.accent.opacity(0.14) : hovering ? Theme.raised : Theme.card, in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(selected ? Theme.accent.opacity(0.8) : Theme.line))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).onHover { hovering = $0 }
        .accessibilityAddTraits(selected ? .isSelected : [])
        .help(look.name)
    }
}

/// Keep pending slider movement local, then commit a single undoable edit.
struct StrengthControl: View {
    let title: String, value: Double, range: ClosedRange<Double>, save: (Double) -> Void
    @State private var drag: Double?
    @State private var tracking = false
    var body: some View {
        HStack(spacing: 10) {
            Text(LocalizedStringKey(title)).frame(minWidth: 75, alignment: .leading)
            Slider(value: Binding(get: { drag ?? value }, set: { v in
                if tracking { drag = v } else if v != value { save(v) }
            }), in: range, step: 0.05, onEditingChanged: { active in
                tracking = active
                if !active, let pending = drag {
                    drag = nil
                    if pending != value { save(pending) }
                }
            }).accessibilityLabel(Text(LocalizedStringKey(title)))
            Text((drag ?? value).formatted(.number.precision(.fractionLength(2)))).monospacedDigit().frame(minWidth: 36, alignment: .trailing)
        }.font(.system(size: 12.5)).tint(Theme.accent)
    }
}

struct LookEditor: View {
    let look: Look, catalog: TechniqueCatalog?, filter: Bool
    let edit: (@escaping (inout INI) -> Void) -> Void
    let nameLook: (Bool) -> Void
    @State private var adding = false
    @State private var search = ""
    @State private var tuning = true

    private var ids: [String] { look.ids }
    private func strength(_ title: String, _ key: String, _ fallback: Double, _ range: ClosedRange<Double>) -> some View {
        let value = look.preset.get("MacLook.fx", key).flatMap(Double.init) ?? fallback
        return StrengthControl(title: title, value: value, range: range) { newValue in
            edit { $0.set("MacLook.fx", key, String(format: "%.6f", newValue)) }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if look.template {
                Label("Your first edit creates a personal copy.", systemImage: "doc.on.doc")
                    .font(.caption).foregroundStyle(Theme.muted)
            }
            if ids.contains("MacLook@MacLook.fx") || ids.contains("MacLook") {
                DisclosureGroup("Intensity", isExpanded: $tuning) {
                    VStack(spacing: 6) {
                        if look.preset.macLookMode != 2 { strength("Sharpening", "SharpStrength", 1, 0...3) }
                        if look.preset.macLookMode != 1 {
                            strength("Bloom", "BloomIntensity", 0.8, 0...3)
                            strength("Vibrance", "Vibrance", 0.25, -1...1)
                            strength("Vignette", "VignetteAmount", 0.4, 0...1)
                        }
                        if [1, 2].contains(look.preset.macLookMode) {
                            Button("Enable all MacLook controls") { edit { $0.enableFullMacLook() } }
                                .buttonStyle(.link).font(.caption)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .help("The full shader uses more GPU resources. You can undo this change.")
                        }
                    }.padding(.top, 5)
                }
                Divider()
            }
            Text("Effect order").font(.system(size: 13, weight: .semibold))
            if ids.isEmpty { Text("No shader selected: the game stays as it is.").font(.caption).foregroundStyle(Theme.muted) }
            ForEach(Array(ids.enumerated()), id: \.element) { index, id in
                technique(index, id)
            }
            Flow(spacing: 6) {
                Button { adding = true } label: { Label("Add shader …", systemImage: "plus") }
                    .popover(isPresented: $adding) { picker }
                Menu {
                    Button("Save as new look") { nameLook(false) }
                    if !look.template { Button("Rename") { nameLook(true) } }
                } label: { Image(systemName: "ellipsis.circle") }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().accessibilityLabel(Text("More …"))
            }.buttonStyle(QuietButton())
            if let catalog {
                let missing = ids.filter { !catalog.contains($0) }
                if !missing.isEmpty {
                    Text(L("Missing effects: %@", missing.joined(separator: ", "))).font(.caption).foregroundStyle(Theme.warn)
                }
                if filter && ids.contains(where: { catalog.find($0)?.depth == true }) {
                    Text("The screen filter has no depth data.").font(.caption).foregroundStyle(Theme.warn)
                }
            }
        }
    }

    private func setIDs(_ updated: [String]) {
        guard ids != updated else { return }
        edit { $0.setTechniques(updated) }
    }
    private func move(_ from: Int, to: Int) {
        guard ids.indices.contains(from), ids.indices.contains(to) else { return }
        var result = ids
        result.insert(result.remove(at: from), at: to)
        setIDs(result)
    }

    private func technique(_ i: Int, _ id: String) -> some View {
        HStack(spacing: 7) {
            Text("\(i + 1)").font(.caption.monospacedDigit()).foregroundStyle(Theme.accent).frame(width: 16)
            Text(String(id.prefix { $0 != "@" })).lineLimit(2).fontWeight(.medium)
            Spacer(minLength: 0)
            Button { move(i, to: i - 1) } label: { Image(systemName: "arrow.up") }
                .disabled(i == 0).accessibilityLabel(Text("Move up")).help(L("Move up"))
            Button { move(i, to: i + 1) } label: { Image(systemName: "arrow.down") }
                .disabled(i + 1 == ids.count).accessibilityLabel(Text("Move down")).help(L("Move down"))
            Button { setIDs(ids.filter { $0 != id }) } label: { Image(systemName: "minus.circle") }
                .accessibilityLabel(Text("Remove")).help(L("Remove"))
        }
        .buttonStyle(.borderless).padding(.vertical, 3).contentShape(Rectangle()).help(id)
        .accessibilityElement(children: .contain)
        .draggable(id)
        .dropDestination(for: String.self) { payload, _ in
            guard let first = payload.first, let from = ids.firstIndex(of: first) else { return false }
            move(from, to: i)
            return true
        }
    }

    private var picker: some View {
        VStack(alignment: .leading, spacing: 10) {
            TextField(L("Search shaders"), text: $search).textFieldStyle(.roundedBorder)
            if let catalog {
                let free = catalog.items.filter { item in
                    !ids.contains(item.id) && !ids.contains(item.name) &&
                    (search.isEmpty || item.id.localizedCaseInsensitiveContains(search))
                }
                if free.isEmpty { Text("No matching effects").foregroundStyle(Theme.muted) }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 3) {
                        ForEach(free) { item in
                            Button {
                                adding = false
                                setIDs(ids + [item.id])
                            } label: {
                                HStack {
                                    Text(item.name).fontWeight(.medium)
                                    Spacer()
                                    Text(item.file).font(.caption).foregroundStyle(Theme.muted)
                                }.padding(5).contentShape(Rectangle())
                            }.buttonStyle(.plain)
                        }
                    }
                }
                if !catalog.unreadable.isEmpty {
                    Text(L("Could not index: %@", catalog.unreadable.joined(separator: ", "))).font(.caption).lineLimit(3).foregroundStyle(Theme.warn)
                }
            } else { ProgressView() }
        }.padding(14).frame(width: 400, height: 350)
    }
}
