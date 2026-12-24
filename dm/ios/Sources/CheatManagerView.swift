import SwiftUI

/// Cheat codes (Sword 1.3.2, build A3B75BCD3311385A): toggles for the
/// host's Atmosphère cheat engine (dm/host/hle_cheats.c), which is compiled
/// into iOS but had no folder or front end there. The launcher writes
/// Documents/cheats/<build>.txt plus <build>.enabled (the engine's own
/// toggle state) and main.m points DM_CHEATS at Documents/cheats unless
/// env.txt sets it. Only heap/data writes are listed: code-write cheats
/// (shiny, EXP multiplier, catch rate — 04000000 main patches) cannot run
/// on iPhone because the app's code pages are signed, so offering them
/// would be a dead toggle. Heap offsets are the community 1.3.x codes
/// (Sword/Shield share them); region 1 (heap), not the 041F main form some
/// sites list, which this host refuses as past the game image.
enum SwordCheats {
    static var isSword: Bool {
        ((Bundle.main.object(forInfoDictionaryKey: "DMGameTitleID") as? String) ?? "").uppercased() == "0100ABF008968000"
    }

    struct Cheat: Identifiable {
        let id: String
        let name: String
        let detail: String
        let code: String
    }

    static let catalogue: [Cheat] = [
        Cheat(id: "money", name: "Max Money",
              detail: "Poké Dollars stay at 999,999.",
              code: "04100000 45072DF4 000F423F"),
        Cheat(id: "watts", name: "Max Watts",
              detail: "Watts stay at 99,999.",
              code: "04100000 45068FE8 0001869F"),
        Cheat(id: "rarecandy", name: "Rare Candy x999",
              detail: "999 Rare Candies in the Other Items pocket. Replaces that pocket slot, so move anything you want to keep out of it first.",
              code: "04100000 45067DA4 01F38032"),
    ]

    private static let buildID = "A3B75BCD3311385A"
    private static let marker = "[Banana Cheats]"

    static func isOn(_ cheat: Cheat) -> Bool {
        UserDefaults.standard.bool(forKey: "launcher.cheat.\(cheat.id)")
    }

    static func setOn(_ cheat: Cheat, _ on: Bool) {
        UserDefaults.standard.set(on, forKey: "launcher.cheat.\(cheat.id)")
        apply()
    }

    static var anyOn: Bool { catalogue.contains { isOn($0) } }

    static func allOff() {
        for cheat in catalogue { UserDefaults.standard.set(false, forKey: "launcher.cheat.\(cheat.id)") }
        apply()
    }

    private static var folder: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("cheats", isDirectory: true)
    }

    /// A cheat file the player put there themselves (no marker) is theirs:
    /// never overwrite it. Returns false when such a file is in the way.
    @discardableResult
    static func apply() -> Bool {
        guard isSword else { return true }
        let fm = FileManager.default
        let file = folder.appendingPathComponent("\(buildID).txt")
        if let existing = try? String(contentsOf: file, encoding: .utf8), !existing.contains(marker) {
            fputs("launcher: cheats: custom \(buildID).txt kept, toggles not written\n", stderr)
            return false
        }
        do {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            var text = marker + "\n"
            for cheat in catalogue {
                text += "\n[\(cheat.name)]\n\(cheat.code)\n"
            }
            try text.write(to: file, atomically: true, encoding: .utf8)
            let enabled = catalogue.filter { isOn($0) }.map(\.name).joined(separator: "\n")
            try (enabled.isEmpty ? "" : enabled + "\n")
                .write(to: folder.appendingPathComponent("\(buildID).enabled"), atomically: true, encoding: .utf8)
            fputs("launcher: cheats: \(enabled.isEmpty ? "none on" : enabled.replacingOccurrences(of: "\n", with: ", "))\n", stderr)
            return true
        } catch {
            fputs("launcher: cheats: write failed: \(error.localizedDescription)\n", stderr)
            return false
        }
    }
}

struct CheatManagerView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var refresh = 0
    @State private var customFile = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(SwordCheats.catalogue) { cheat in
                        Toggle(isOn: Binding(
                            get: { _ = refresh; return SwordCheats.isOn(cheat) },
                            set: { on in
                                SwordCheats.setOn(cheat, on)
                                customFile = !SwordCheats.apply()
                                refresh += 1
                            }
                        )) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(cheat.name)
                                Text(cheat.detail).font(.footnote).foregroundStyle(.secondary)
                            }
                        }
                    }
                } header: {
                    Text("Cheat Codes")
                } footer: {
                    Text("Changes apply when you press Play. Back up your save first and consider turning autosave off in-game while testing. Shiny / EXP / catch-rate codes patch game code, which iPhone signed apps cannot do, so only data cheats are listed.")
                }
                if customFile {
                    Section {
                        Text("A custom cheat file is in Documents/cheats, so these toggles were not written over it.")
                            .foregroundStyle(.secondary)
                    }
                }
                Section {
                    Button("Turn All Cheats Off", role: .destructive) {
                        SwordCheats.allOff()
                        customFile = !SwordCheats.apply()
                        refresh += 1
                    }.disabled(!SwordCheats.anyOn)
                }
            }
            .navigationTitle("Cheats")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .onAppear { customFile = !SwordCheats.apply() }
    }
}
