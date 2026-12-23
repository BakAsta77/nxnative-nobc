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
            case .failure(let error): if !(error is CancellationError) { notice = error.localizedDescription }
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
