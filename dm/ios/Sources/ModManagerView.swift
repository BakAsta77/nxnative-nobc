import SwiftUI
import UniformTypeIdentifiers

/// The launcher Game Mods sheet, themed like the Cheats sheet
/// (CheatManagerView): cyan/green on deep teal-navy glass, no blur over
/// the animated background. Presentation only — import, toggles, order,
/// presets, restore/undo and the last-opened list keep ModStore's logic.
struct ModManagerView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var state = ModState()
    @State private var picking = false
    @State private var busy = false
    @State private var notice: String?
    @State private var deleting: String?
    @State private var restoring = false
    @State private var namingPreset = false
    @State private var presetName = ""
    @State private var opened: [String] = []
    @State private var loadFailed = false
    private let store = ModStore.current

    // Same tokens as CheatManagerView so the two sheets read as one menu.
    private let accent = Color(red: 0.35, green: 0.95, blue: 0.55)
    private let cyan = Color(red: 0.35, green: 0.85, blue: 1.0)
    private let panel = Color(red: 0.03, green: 0.10, blue: 0.13).opacity(0.92)
    private var sheetBackground: LinearGradient {
        LinearGradient(colors: [Color(red: 0.02, green: 0.07, blue: 0.10),
                                Color(red: 0.01, green: 0.04, blue: 0.06)],
                       startPoint: .top, endPoint: .bottom)
    }

    private func rowIcon(_ name: String) -> some View {
        Image(systemName: name)
            .font(.system(size: 15, weight: .semibold))
            .foregroundStyle(cyan)
            .frame(width: 36, height: 36)
            .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
            .accessibilityHidden(true)
    }

    /// Icon chip + title/subtitle row shared by the plain action rows.
    private func actionRow(_ icon: String, _ title: String, _ subtitle: String? = nil) -> some View {
        HStack(spacing: 12) {
            rowIcon(icon)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).fontWeight(.semibold).foregroundStyle(.primary)
                if let subtitle {
                    Text(subtitle).font(.footnote).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 8)
        }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack(spacing: 12) {
                        rowIcon("puzzlepiece.extension.fill")
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Game Mods").font(.headline)
                            Text("Toggle and reorder mods; changes apply on Play.")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                    .frame(minHeight: 44)
                    .listRowBackground(panel)
                }

                Section {
                    Button { picking = true } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "square.and.arrow.down.fill")
                                .font(.system(size: 17, weight: .semibold))
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Import ZIP").fontWeight(.bold)
                                Text("RomFS replacement ZIP from Files")
                                    .font(.footnote).opacity(0.85)
                            }
                            Spacer()
                            Image(systemName: "chevron.right").font(.footnote.weight(.bold)).opacity(0.7)
                        }
                        .foregroundStyle(Color.black.opacity(0.85))
                        .padding(.vertical, 6)
                    }
                    .frame(minHeight: 52)
                    .listRowBackground(LinearGradient(colors: [cyan, accent],
                                                       startPoint: .leading, endPoint: .trailing))
                    .accessibilityLabel("Import mod ZIP file")
                    if busy {
                        HStack(spacing: 12) {
                            ProgressView().tint(accent)
                            Text("Installing mod…").fontWeight(.semibold)
                        }
                        .frame(minHeight: 44)
                        .listRowBackground(panel)
                    }
                } header: {
                    Text("Add a Mod")
                } footer: {
                    Text("Import a RomFS replacement ZIP for this game from Files.")
                }

                Section {
                    ForEach(Array(state.order.enumerated()), id: \.element) { index, name in
                        HStack(spacing: 12) {
                            rowIcon("puzzlepiece.fill")
                            VStack(alignment: .leading, spacing: 2) {
                                Text(name).fontWeight(.semibold).lineLimit(2)
                                Text("Priority \(index + 1) · \(state.enabled.contains(name) ? "On" : "Off")")
                                    .font(.footnote).foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 8)
                            Toggle(name, isOn: Binding(
                                get: { state.enabled.contains(name) },
                                set: { on in change { s in
                                    s.enabled.removeAll { $0 == name }
                                    if on { s.enabled.append(name) }
                                } }
                            ))
                            .labelsHidden()
                            .tint(accent)
                            Menu {
                                Button("Move Up") { move(name, by: -1) }.disabled(index == 0)
                                Button("Move Down") { move(name, by: 1) }.disabled(index + 1 == state.order.count)
                                Button("Use Only This Mod") { change { $0.enabled = [name] } }
                                Button("Delete Mod", role: .destructive) { deleting = name }
                            } label: {
                                Image(systemName: "ellipsis.circle")
                                    .font(.system(size: 18, weight: .semibold))
                                    .foregroundStyle(cyan)
                                    .frame(width: 44, height: 44)
                            }
                            .accessibilityLabel("Options for \(name)")
                        }
                        .frame(minHeight: 52)
                        .listRowBackground(panel)
                    }
                    if loadFailed {
                        Button { reload() } label: {
                            actionRow("exclamationmark.triangle", "Couldn't load mods", "Tap to try again.")
                        }
                        .frame(minHeight: 44)
                        .listRowBackground(panel)
                    } else if state.order.isEmpty {
                        actionRow("tray", "No installed mods", "Import a ZIP above to add one.")
                            .frame(minHeight: 44)
                            .listRowBackground(panel)
                    }
                } header: {
                    Text("Installed Mods")
                } footer: {
                    Text("Higher mods win when files overlap. Changes apply when you press Play.")
                }

                Section {
                    ForEach(state.presetList) { preset in
                        Button { run { try store.applyPreset(preset.name) } } label: {
                            HStack(spacing: 12) {
                                rowIcon("bookmark.fill")
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(preset.name).fontWeight(.semibold).foregroundStyle(.primary)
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
                                    Image(systemName: "checkmark")
                                        .fontWeight(.bold)
                                        .foregroundStyle(accent)
                                        .accessibilityLabel("Current preset")
                                }
                            }
                        }
                        .frame(minHeight: 44)
                        .listRowBackground(panel)
                        .swipeActions {
                            Button("Delete", role: .destructive) { run { try store.deletePreset(preset.name) } }
                        }
                    }
                    if state.presetList.isEmpty {
                        actionRow("bookmark", "No presets", "Save the current setup below.")
                            .frame(minHeight: 44)
                            .listRowBackground(panel)
                    }
                    Button { presetName = ""; namingPreset = true } label: {
                        actionRow("bookmark", "Save Current as Preset")
                    }
                    .disabled(state.order.isEmpty)
                    .frame(minHeight: 44)
                    .listRowBackground(panel)
                } header: {
                    Text("Presets")
                } footer: {
                    Text("A preset saves which mods are on and their order. Tap one to apply it; swipe to delete.")
                }

                Section {
                    Button { restoring = true } label: {
                        actionRow("arrow.counterclockwise", "Restore Original Files",
                                  "Turn every installed mod off.")
                    }
                    .disabled(state.enabled.isEmpty)
                    .frame(minHeight: 44)
                    .listRowBackground(panel)
                    Button { run { try store.undo() } } label: {
                        actionRow("arrow.uturn.backward", "Undo Last Change")
                    }
                    .disabled(state.previous == nil)
                    .frame(minHeight: 44)
                    .listRowBackground(panel)
                    NavigationLink {
                        List {
                            if opened.isEmpty {
                                Text("No mod-file opens recorded in the previous session.")
                                    .foregroundStyle(.secondary)
                                    .frame(minHeight: 44)
                                    .listRowBackground(panel)
                            }
                            ForEach(Array(opened.enumerated()), id: \.offset) { _, line in
                                Text(line).font(.system(.footnote, design: .monospaced)).textSelection(.enabled)
                                    .listRowBackground(panel)
                            }
                        }
                        .scrollContentBackground(.hidden)
                        .background(sheetBackground)
                        .navigationTitle("Last Opened Mod Files")
                    } label: {
                        actionRow("clock.arrow.circlepath", "Last Opened Mod Files",
                                  "What the game loaded last session.")
                    }
                    .frame(minHeight: 44)
                    .listRowBackground(panel)
                } header: {
                    Text("Manage")
                }
            }
            .scrollContentBackground(.hidden)
            .background(sheetBackground)
            // Only busy disables the sheet: a failed load must not
            // brick Import (the way back from a corrupt state file).
            // With no loaded state the toggles/presets are empty and
            // their actions stay disabled by their own conditions.
            .disabled(busy)
            .navigationTitle("Game Mods")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }.fontWeight(.semibold).disabled(busy)
                }
            }
        }
        .preferredColorScheme(.dark)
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
        do {
            let result = try store.loadRecovering()
            state = result.state
            loadFailed = false
            // Never suppress the recovery notice behind an earlier
            // one: append it so the reset is always explained.
            if let recovery = result.notice {
                if let existing = notice, existing != recovery {
                    notice = existing + "\n\n" + recovery
                } else {
                    notice = recovery
                }
            }
        } catch {
            // Clear stale state: toggles/presets left enabled against
            // a state that no longer matches disk would write over
            // whatever is actually there. Import stays available.
            state = ModState()
            loadFailed = true
            notice = error.localizedDescription
        }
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
            notice = nil
            reload()
            // Keep a recovery notice from reload() instead of
            // overwriting it with the install result.
            let outcome = result ?? "Mod installed and enabled."
            if let existing = notice {
                notice = outcome + "\n\n" + existing
            } else {
                notice = outcome
            }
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
