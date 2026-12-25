import SwiftUI
import UniformTypeIdentifiers

struct ModManagerView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var state = ModState()
    @State private var loaded = false
    @State private var picking = false
    @State private var busy = false
    @State private var notice: String?
    @State private var deleting: String?
    @State private var restoring = false
    @State private var namingPreset = false
    @State private var presetName = ""
    @State private var opened: [String] = []
    private let store = ModStore.current

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button { picking = true } label: { Label("Import ZIP", systemImage: "square.and.arrow.down") }
                    if busy { ProgressView("Installing mod…") }
                } footer: {
                    Text("Import a RomFS replacement ZIP for this game from Files.")
                }
                Section {
                    ForEach(Array(state.order.enumerated()), id: \.element) { index, name in
                        HStack {
                            Toggle(name, isOn: Binding(
                                get: { state.enabled.contains(name) },
                                set: { on in change { s in
                                    s.enabled.removeAll { $0 == name }
                                    if on { s.enabled.append(name) }
                                } }
                            ))
                            Menu {
                                Button("Move Up") { move(name, by: -1) }.disabled(index == 0)
                                Button("Move Down") { move(name, by: 1) }.disabled(index + 1 == state.order.count)
                                Button("Use Only This Mod") { change { $0.enabled = [name] } }
                                Button("Delete Mod", role: .destructive) { deleting = name }
                            } label: {
                                Image(systemName: "ellipsis.circle").padding(.leading, 8)
                            }
                        }
                    }
                    if state.order.isEmpty { Text("No installed mods").foregroundStyle(.secondary) }
                } header: {
                    Text("Installed Mods")
                } footer: {
                    Text("Higher mods win when files overlap. Changes apply when you press Play.")
                }
                Section {
                    ForEach(state.presetList) { preset in
                        Button { run { try store.applyPreset(preset.name) } } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(preset.name).foregroundStyle(.primary)
                                    Text(preset.selection.enabled.isEmpty
                                         ? "No mods enabled"
                                         : preset.selection.enabled.joined(separator: ", "))
                                        .font(.footnote).foregroundStyle(.secondary).lineLimit(1)
                                }
                                Spacer()
                                // Enabled order changes when a mod is toggled
                                // off/on; compare it as a set (order, which
                                // sets priority, still must match exactly).
                                if preset.selection.order == state.order,
                                   Set(preset.selection.enabled) == Set(state.enabled) {
                                    Image(systemName: "checkmark").foregroundStyle(.tint)
                                }
                            }
                        }
                        .swipeActions {
                            Button("Delete", role: .destructive) { run { try store.deletePreset(preset.name) } }
                        }
                    }
                    if state.presetList.isEmpty { Text("No presets").foregroundStyle(.secondary) }
                    Button { presetName = ""; namingPreset = true } label: {
                        Label("Save Current as Preset", systemImage: "bookmark")
                    }.disabled(state.order.isEmpty)
                } header: {
                    Text("Presets")
                } footer: {
                    Text("A preset saves which mods are on and their order. Tap one to apply it; swipe to delete.")
                }
                Section {
                    Button("Restore Original Files") { restoring = true }.disabled(state.enabled.isEmpty)
                    Button("Undo Last Change") { run { try store.undo() } }.disabled(state.previous == nil)
                    NavigationLink("Last Opened Mod Files") {
                        List {
                            if opened.isEmpty { Text("No mod-file opens recorded in the previous session.") }
                            ForEach(Array(opened.enumerated()), id: \.offset) { _, line in
                                Text(line).font(.system(.footnote, design: .monospaced)).textSelection(.enabled)
                            }
                        }.navigationTitle("Last Opened Mod Files")
                    }
                }
            }
            .disabled(busy || !loaded)
            .navigationTitle("Game Mods")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }.disabled(busy)
                }
            }
        }
        .interactiveDismissDisabled(busy)
        .onAppear {
            store.finishDeletion()
            reload()
            opened = Self.previousOpenedFiles()
        }
        .fileImporter(isPresented: $picking, allowedContentTypes: [.zip]) { result in
            switch result {
            case .success(let url): install(url)
            case .failure(let error):
                let ns = error as NSError
                if !(error is CancellationError) && !(ns.domain == NSCocoaErrorDomain && ns.code == NSUserCancelledError) {
                    notice = error.localizedDescription
                }
            }
        }
        .alert("Game Mods", isPresented: Binding(get: { notice != nil }, set: { if !$0 { notice = nil } })) {
            Button("OK", role: .cancel) { notice = nil }
        } message: { Text(notice ?? "") }
        .confirmationDialog("Delete installed mod?", isPresented: Binding(
            get: { deleting != nil }, set: { if !$0 { deleting = nil } }
        ), titleVisibility: .visible, presenting: deleting) { name in
            Button("Delete \(name)", role: .destructive) { run { try store.delete(name) }; deleting = nil }
            Button("Cancel", role: .cancel) { deleting = nil }
        } message: { _ in Text("Only the installed copy will be removed.") }
        .alert("Save Preset", isPresented: $namingPreset) {
            TextField("Preset name", text: $presetName)
            Button("Save") { run { try store.savePreset(presetName) } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Saves the current mods and order. Using an existing name replaces that preset.")
        }
        .confirmationDialog("Restore original files?", isPresented: $restoring, titleVisibility: .visible) {
            Button("Disable All Documents Mods") { change { $0.enabled = [] } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Your installed mods remain available. Other configured overlays are unchanged.")
        }
    }

    private func reload() {
        do { state = try store.load(); loaded = true }
        catch { loaded = false; notice = error.localizedDescription }
    }

    private func run(_ action: () throws -> Void) {
        do { try action(); reload() }
        catch { notice = error.localizedDescription; reload() }
    }

    private func change(_ edit: (inout ModSelection) -> Void) {
        var selection = state.selection
        edit(&selection)
        run { try store.change(selection) }
    }

    private func move(_ name: String, by offset: Int) {
        change { selection in
            guard let i = selection.order.firstIndex(of: name), selection.order.indices.contains(i + offset) else { return }
            selection.order.swapAt(i, i + offset)
        }
    }

    private func install(_ url: URL) {
        busy = true
        let store = self.store
        Task {
            let result = await Task.detached(priority: .userInitiated) {
                do { try store.install(url); return nil as String? }
                catch { return error.localizedDescription }
            }.value
            busy = false
            reload()
            notice = result ?? "Mod installed and enabled."
        }
    }

    // Only read the tail of the previous log; long game sessions can produce large logs.
    private static func previousOpenedFiles() -> [String] {
        let url = ModStore.documents.appendingPathComponent("log.prev.txt")
        guard let file = try? FileHandle(forReadingFrom: url) else { return [] }
        defer { try? file.close() }
        guard let size = try? file.seekToEnd(),
              (try? file.seek(toOffset: size > 2_097_152 ? size - 2_097_152 : 0)) != nil,
              let data = try? file.readToEnd() else { return [] }
        let lines = String(decoding: data, as: UTF8.self).components(separatedBy: .newlines)
            .compactMap { line -> String? in
                guard let marker = line.range(of: "[mods] opened ") else { return nil }
                return String(line[marker.upperBound...])
            }
        return Array(lines.suffix(100).reversed())
    }
}
