import SwiftUI
import UIKit
import UniformTypeIdentifiers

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
///
/// Players can also import their own codes as a .txt file (Atmosphère
/// format: an optional [Name] header, then lines of 8-digit hex words;
/// import only, no paste box, Banana's call). Imported codes are
/// validated the way the engine parses them
/// (whole hex words only; a line mixing words with prose would break the
/// cheat there), saved in UserDefaults, and written into the same cheat
/// file with their own toggles. A code that writes outside the heap is
/// saved with a warning, not refused: the engine itself decides at load
/// and keeps a cheat it cannot run switched off.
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

    /// A cheat the player imported themselves.
    struct CustomCheat: Codable, Identifiable {
        var id: UUID
        var name: String
        var code: String   // normalized: lines of uppercase 8-digit hex words
        var enabled: Bool
    }

    private static let buildID = "A3B75BCD3311385A"
    private static let marker = "[Banana Cheats]"
    private static let customKey = "launcher.customCheats.v1"
    static let maxCustom = 50

    static func isOn(_ cheat: Cheat) -> Bool {
        UserDefaults.standard.bool(forKey: "launcher.cheat.\(cheat.id)")
    }

    @discardableResult
    static func setOn(_ cheat: Cheat, _ on: Bool) -> Bool {
        UserDefaults.standard.set(on, forKey: "launcher.cheat.\(cheat.id)")
        return apply()
    }

    static var customCheats: [CustomCheat] {
        get {
            guard let data = UserDefaults.standard.data(forKey: customKey),
                  let list = try? JSONDecoder().decode([CustomCheat].self, from: data) else { return [] }
            return list
        }
        set {
            if let data = try? JSONEncoder().encode(newValue) {
                UserDefaults.standard.set(data, forKey: customKey)
            }
        }
    }

    static var masterOn: Bool {
        !FileManager.default.fileExists(atPath: folder.appendingPathComponent(".cheats-off-0100ABF008968000").path)
    }
    static func setMasterOn(_ on: Bool) {
        let flag = folder.appendingPathComponent(".cheats-off-0100ABF008968000")
        if on { try? FileManager.default.removeItem(at: flag) }
        else {
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: flag.path, contents: Data())
        }
    }

    static var anyOn: Bool {
        catalogue.contains { isOn($0) } || customCheats.contains { $0.enabled }
    }

    @discardableResult
    static func allOff() -> Bool {
        for cheat in catalogue { UserDefaults.standard.set(false, forKey: "launcher.cheat.\(cheat.id)") }
        var custom = customCheats
        for i in custom.indices { custom[i].enabled = false }
        customCheats = custom
        return apply()
    }

    // MARK: - Parsing imported codes

    struct ParsedCheat {
        let name: String
        let code: String
    }

    enum ParseError: LocalizedError {
        case empty
        case line(Int, String)
        case noCode(String)
        case tooManyWords(String)

        var errorDescription: String? {
            switch self {
            case .empty:
                return "No cheat code found in that file. It needs lines like 04100000 45072DF4 000F423F, with or without a [Name] header."
            case .line(let n, let token):
                return "Line \(n): \"\(token)\" is not a whole 8-digit hex word. Check for typos or extra text on that line."
            case .noCode(let name):
                return "\"\(name)\" has no code lines under it."
            case .tooManyWords(let name):
                return "\"\(name)\" is over 8192 code words, more than the cheat engine runs."
            }
        }
    }

    /// The engine stores a name in char[128] (hle_cheats.c NAME_MAX), so
    /// the limit is 127 UTF-8 bytes, not a character count: 80 CJK
    /// characters are 240 bytes and were truncated mid-name (possibly
    /// mid-character) by the engine, breaking the .enabled match.
    static let maxNameBytes = 127
    static func truncateName(_ name: String, maxBytes: Int) -> String {
        var name = name
        while !name.isEmpty, name.utf8.count > maxBytes { name.removeLast() }
        return name.trimmingCharacters(in: .whitespaces)
    }

    private static func cleanName(_ raw: String, fallback: String) -> String {
        var name = raw.filter { !"[]{}".contains($0) && $0 != "\u{FEFF}" }
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty { name = fallback }
        name = truncateName(name, maxBytes: maxNameBytes)
        return name.isEmpty ? truncateName(fallback, maxBytes: maxNameBytes) : name
    }

    /// Parse Atmosphère cheat text the way dm/host/hle_cheats.c does:
    /// [Name] / {Name} headers start a cheat (code words may follow the
    /// header on the same line), a token of hex digits whose length is a
    /// multiple of 8 is that many words (glued words split), a line of
    /// pure prose is ignored, and a line mixing words with prose or with
    /// hex that is not whole words is malformed. Words before any header
    /// belong to one cheat named `defaultName`. Returns the cheats plus
    /// warnings worth showing (master codes, non-heap writes).
    static func parse(_ text: String, defaultName: String) -> Result<([ParsedCheat], [String]), ParseError> {
        // A UTF-8 BOM (Windows editors) otherwise glues itself to the
        // first [Name] header / code word and breaks the import.
        let text = text.hasPrefix("\u{FEFF}") ? String(text.dropFirst()) : text
        var sections: [(name: String, lines: [String], words: Int)] = []
        var warnings: [String] = []
        var proseLines = 0

        func startSection(_ name: String) {
            sections.append((name: name, lines: [], words: 0))
        }

        // Validate one line of code tokens; returns normalized words or
        // the offending token. nil words + nil token = pure prose line.
        func codeWords(_ line: String) -> (words: [String]?, bad: String?) {
            var words: [String] = []
            var bad: String? = nil
            var prose = false
            for token in line.split(whereSeparator: { $0 == " " || $0 == "\t" }) {
                let t = String(token)
                if t.allSatisfy({ $0.isHexDigit }) {
                    if t.count % 8 == 0 {
                        var i = t.startIndex
                        while i < t.endIndex {
                            let j = t.index(i, offsetBy: 8)
                            words.append(String(t[i..<j]).uppercased())
                            i = j
                        }
                    } else if bad == nil {
                        bad = t
                    }
                } else {
                    prose = true
                    if bad == nil { bad = t }
                }
            }
            if words.isEmpty && prose {
                // A title/comment line, not broken code — unless it holds
                // a long hex token that is not whole words (a typo'd code).
                let typo = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
                    .map(String.init)
                    .first { $0.count >= 4 && $0.count % 8 != 0 && $0.allSatisfy({ $0.isHexDigit }) }
                return typo.map { (nil, $0) } ?? (nil, nil)
            }
            if bad != nil { return (nil, bad) }
            return (words.isEmpty ? nil : words, nil)
        }

        let rawLines = text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")
        for (index, raw) in rawLines.enumerated() {
            let lineNo = index + 1
            var line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") || line.hasPrefix("//") { continue }
            if line.hasPrefix("[") || line.hasPrefix("{") {
                let close: Character = line.hasPrefix("[") ? "]" : "}"
                if let end = line.firstIndex(of: close) {
                    let inside = String(line[line.index(after: line.startIndex)..<end])
                    let name = cleanName(inside, fallback: defaultName)
                    if close == "}" {
                        warnings.append("\"\(name)\" was a {master} code; saved as a normal toggle so you can switch it off.")
                    }
                    startSection(name)
                    line = String(line[line.index(after: end)...]).trimmingCharacters(in: .whitespaces)
                    if line.isEmpty { continue }
                }
            }
            let (words, bad) = codeWords(line)
            if let bad {
                return .failure(.line(lineNo, bad))
            }
            guard let words else { proseLines += 1; continue }
            if sections.isEmpty { startSection(cleanName(defaultName, fallback: "Custom Cheat")) }
            sections[sections.count - 1].lines.append(words.joined(separator: " "))
            sections[sections.count - 1].words += words.count
        }
        if proseLines > 0 {
            warnings.append("\(proseLines) text line\(proseLines == 1 ? "" : "s") ignored (not code).")
        }
        let filled = sections.filter { !$0.lines.isEmpty }
        if let empty = sections.first(where: { $0.lines.isEmpty }), !filled.isEmpty {
            return .failure(.noCode(empty.name))
        }
        guard !filled.isEmpty else { return .failure(.empty) }
        for section in filled where section.words > 8192 {
            return .failure(.tooManyWords(section.name))
        }
        // Warn only on an actual store instruction whose region nybble
        // is not heap (1): that usually patches game code, which signed
        // pages on iPhone refuse, so the engine keeps the cheat off.
        // Walk the instruction stream with the engine's own lengths
        // (dm/host/hle_cheats.c ins_dec) so operand words — an address
        // or a value like 000F423F — are never mistaken for a store.
        for section in filled {
            let words = section.lines.flatMap { $0.split(separator: " ").map(String.init) }
            func nybble(_ word: String, _ i: Int) -> Character { word[word.index(word.startIndex, offsetBy: i)] }
            var i = 0
            var outsideHeap = false
            // Register-addressed stores (6, and A with offset type 0-2) name no region:
            // the address is whatever the register holds. Track the registers this walk
            // can prove hold a literal (set by 4, a loop counter, arithmetic on one):
            // storing through one of those is an absolute-address write, outside the
            // heap. A register loaded from memory (5, the usual pointer chase into a
            // heap object) is not flagged, so ordinary heap pointer codes stay quiet.
            var regLiteral = [Bool](repeating: false, count: 16)
            while i < words.count {
                let w = words[i]
                func reg(_ n: Int) -> Int { Int(String(nybble(w, n)), radix: 16) ?? 0 }
                let length: Int
                switch nybble(w, 0) {
                case "0":   // 0TMR00AA …: store, region M at nybble 2
                    if nybble(w, 2) != "1" { outsideHeap = true }
                    length = nybble(w, 1) == "8" ? 4 : 3
                case "1": length = nybble(w, 1) == "8" ? 4 : 3
                case "2", "8": length = 1
                case "3":   // 300R0000 loop start: R is the counter
                    if nybble(w, 1) == "0" { regLiteral[reg(3)] = true }
                    length = nybble(w, 1) == "0" ? 2 : 1
                case "4":   // 400R0000: R = the literal that follows
                    regLiteral[reg(3)] = true
                    length = 3
                case "5":   // 5TMR…: R = a value loaded from memory (a chased pointer)
                    regLiteral[reg(3)] = false
                    length = 2
                case "6":   // 6T0RIor0: store a literal at reg[R] (+ reg[x])
                    if regLiteral[reg(3)] { outsideHeap = true }
                    length = 3
                case "7": length = 2   // arithmetic on R in place: provenance unchanged
                case "9":   // 9TCRSIs0: R = reg[S] op operand
                    regLiteral[reg(3)] = regLiteral[reg(4)]
                    length = nybble(w, 5) != "0" ? (nybble(w, 1) == "8" ? 3 : 2) : 1
                case "A":   // ATSRIOxa: store reg; offset type O (nybble 5) >= 3 names region x (nybble 6), 0-2 address through reg[R]
                    let o = nybble(w, 5)
                    if o == "3" || o == "4" || o == "5" {
                        if nybble(w, 6) != "1" { outsideHeap = true }
                    } else if o == "0" || o == "1" || o == "2" {
                        if regLiteral[reg(3)] { outsideHeap = true }
                    }
                    length = o == "2" || o == "4" || o == "5" ? 2
                        : o == "0" || o == "1" || o == "3" ? 1 : 0   // O > 5: engine refuses it; stop, don't guess
                case "C":
                    switch nybble(w, 1) {
                    case "0":   // C0TcSX..: operand type X (nybble 5) is 0-5 in the engine
                        let o = nybble(w, 5)
                        length = o == "0" || o == "2" ? 2
                            : o == "4" ? (nybble(w, 2) == "8" ? 3 : 2)
                            : o == "1" || o == "3" || o == "5" ? 1 : 0   // X > 5: invalid, stop rather than walk it as length 1
                    case "4": length = 3
                    case "1", "2", "3":   // saved/static registers: provenance unknown again
                        regLiteral = [Bool](repeating: false, count: 16)
                        length = 1
                    default: length = 0   // unknown: engine refuses it; stop, don't guess
                    }
                default: length = 0
                }
                guard length > 0 else { break }
                i += length
            }
            if outsideHeap {
                warnings.append("\"\(section.name)\" writes outside the heap (code patch); on iPhone it will probably stay off. Heap codes start 04100000.")
            }
        }
        return .success((filled.map { ParsedCheat(name: $0.name, code: $0.lines.joined(separator: "\n")) }, warnings))
    }

    /// Save parsed cheats (switched on), names made unique against the
    /// built-in catalogue and existing custom cheats so the engine's
    /// .enabled list can tell them apart. Returns how many were saved
    /// and whether apply() wrote them (so the sheet need not rewrite).
    @discardableResult
    static func addCustom(_ parsed: [ParsedCheat]) -> (added: Int, applied: Bool) {
        var custom = customCheats
        var taken = Set(catalogue.map(\.name) + custom.map(\.name))
        var added = 0
        for cheat in parsed {
            guard custom.count < maxCustom else { break }
            var name = truncateName(cheat.name, maxBytes: maxNameBytes)
            var suffix = 2
            while taken.contains(name) {
                let tail = " (\(suffix))"
                name = truncateName(cheat.name, maxBytes: maxNameBytes - tail.utf8.count) + tail
                suffix += 1
            }
            taken.insert(name)
            custom.append(CustomCheat(id: UUID(), name: name, code: cheat.code, enabled: true))
            added += 1
        }
        customCheats = custom
        return (added, apply())
    }

    @discardableResult
    static func setCustomOn(_ id: UUID, _ on: Bool) -> Bool {
        var custom = customCheats
        guard let i = custom.firstIndex(where: { $0.id == id }) else { return apply() }
        custom[i].enabled = on
        customCheats = custom
        return apply()
    }

    @discardableResult
    static func deleteCustom(_ ids: [UUID]) -> Bool {
        let drop = Set(ids)
        customCheats = customCheats.filter { !drop.contains($0.id) }
        return apply()
    }

    /// The in-game menu toggled cheats live in the engine (which rewrote
    /// <build>.enabled itself): mirror the whole batch into the
    /// launcher's saved state without apply(), so the next Play keeps
    /// the in-game choices. One decode and at most one encode of the
    /// custom list for the batch: mirroring row by row re-decoded and
    /// re-encoded the full JSON per cheat on the main thread, so a
    /// safe-mode restore with 50 imported cheats froze the menu.
    static func noteEngineToggles(_ states: [(name: String, on: Bool)]) {
        let catalogueIDs = Dictionary(uniqueKeysWithValues: catalogue.map { ($0.name, $0.id) })
        var custom: [CustomCheat]? = nil   // decoded once, on first custom row
        var customIndex: [String: Int] = [:]
        var customChanged = false
        for state in states {
            if let id = catalogueIDs[state.name] {
                UserDefaults.standard.set(state.on, forKey: "launcher.cheat.\(id)")
                continue
            }
            if custom == nil {
                let decoded = customCheats
                custom = decoded
                for (i, cheat) in decoded.enumerated() where customIndex[cheat.name] == nil {
                    customIndex[cheat.name] = i   // first match, as firstIndex did
                }
            }
            guard let i = customIndex[state.name], var list = custom, list[i].enabled != state.on else { continue }
            list[i].enabled = state.on
            custom = list
            customChanged = true
        }
        if customChanged, let custom { customCheats = custom }
    }

    /// DM_CHEATS wins when set (env.txt; main.m defaults it to
    /// Documents/cheats only when env.txt did not set it), so the
    /// launcher writes where the engine will actually read.
    static var folder: URL {
        if let env = getenv("DM_CHEATS"), env[0] != 0 {
            return URL(fileURLWithPath: String(cString: env), isDirectory: true)
        }
        return FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("cheats", isDirectory: true)
    }

    /// Pre-fix imported names can exceed 127 UTF-8 bytes, contain
    /// []{}, or collide; migrate saved names before any apply()
    /// writes them (sheet, Play, and no-launcher paths alike).
    static func migrateCustomNames() {
        var custom = customCheats
        guard !custom.isEmpty else { return }
        var taken = Set(catalogue.map { $0.name.lowercased() })
        var changed = false
        for i in custom.indices {
            var name = custom[i].name.filter { !"[]{}".contains($0) && $0 != "\u{FEFF}" }
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if name.isEmpty { name = "Imported cheat" }
            name = truncateName(name, maxBytes: maxNameBytes)
            if name.isEmpty { name = "Imported cheat" }
            var suffix = 2
            var unique = name
            while taken.contains(unique.lowercased()) {
                let tail = " (\(suffix))"
                unique = truncateName(name, maxBytes: maxNameBytes - tail.utf8.count) + tail
                suffix += 1
            }
            taken.insert(unique.lowercased())
            if unique != custom[i].name { custom[i].name = unique; changed = true }
        }
        if changed { customCheats = custom }
    }

    /// A cheat file the player put there themselves (no marker) is theirs:
    /// never overwrite it. Returns false when such a file is in the way.
    @discardableResult
    static func apply() -> Bool {
        guard isSword else { return true }
        migrateCustomNames()
        let fm = FileManager.default
        let file = folder.appendingPathComponent("\(buildID).txt")
        // Only the head is read: our file starts with the marker, and a
        // player-placed file of any size must not be loaded whole.
        let head = (try? FileHandle(forReadingFrom: file)).flatMap { handle -> String? in
            defer { try? handle.close() }
            return (try? handle.read(upToCount: 8192)).map { String(decoding: $0, as: UTF8.self) }
        }
        if fm.fileExists(atPath: file.path), !(head?.contains(marker) ?? false) {
            fputs("launcher: cheats: custom \(buildID).txt kept, toggles not written\n", stderr)
            return false
        }
        do {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            var text = marker + "\n"
            for cheat in catalogue {
                text += "\n[\(cheat.name)]\n\(cheat.code)\n"
            }
            let custom = customCheats
            for cheat in custom {
                text += "\n[\(cheat.name)]\n\(cheat.code)\n"
            }
            try text.write(to: file, atomically: true, encoding: .utf8)
            var enabled = catalogue.filter { isOn($0) }.map(\.name)
            enabled += custom.filter { $0.enabled }.map(\.name)
            try (enabled.isEmpty ? "" : enabled.joined(separator: "\n") + "\n")
                .write(to: folder.appendingPathComponent("\(buildID).enabled"), atomically: true, encoding: .utf8)
            fputs("launcher: cheats: \(enabled.isEmpty ? "none on" : enabled.joined(separator: ", "))\n", stderr)
            return true
        } catch {
            fputs("launcher: cheats: write failed: \(error.localizedDescription)\n", stderr)
            return false
        }
    }
}

/// The launcher Cheats sheet, themed to the GIF launcher (cyan/green on
/// deep teal-navy glass, no blur over the animated background): built-in
/// toggles, imported .txt cheats with their own toggles, import only.
/// The same cheats toggle live in-game from the menu (GameMenu.swift).
struct CheatManagerView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var refresh = 0
    @State private var customFile = false
    @State private var custom: [SwordCheats.CustomCheat] = SwordCheats.customCheats
    @State private var message: String? = nil
    @State private var messageIsError = false
    @State private var importing = false

    private let accent = Color(red: 0.35, green: 0.95, blue: 0.55)
    private let cyan = Color(red: 0.35, green: 0.85, blue: 1.0)
    private let panel = Color(red: 0.03, green: 0.10, blue: 0.13).opacity(0.92)

    /// Refresh the sheet. `applied` is the result of the apply() the
    /// toggle/import/delete already ran; passing it avoids rewriting
    /// the cheat file a second time for one change. nil (sheet
    /// appearing) applies once, which also detects a custom file.
    private func reload(applied: Bool? = nil) {
        custom = SwordCheats.customCheats
        customFile = !(applied ?? SwordCheats.apply())
        refresh += 1
    }

    private func importText(_ text: String, fileName: String) {
        let fallback = (fileName as NSString).deletingPathExtension
        switch SwordCheats.parse(text, defaultName: fallback.isEmpty ? "Custom Cheat" : fallback) {
        case .failure(let error):
            message = error.localizedDescription
            messageIsError = true
        case .success(let (parsed, warnings)):
            let (added, applied) = SwordCheats.addCustom(parsed)
            if added == 0 {
                message = "Custom cheat list is full (\(SwordCheats.maxCustom)). Delete one first."
                messageIsError = true
                return
            }
            var text = "Imported \(added) cheat\(added == 1 ? "" : "s") from \(fileName), switched on. Applies on Play, and live in-game from the menu."
            if added < parsed.count {
                text += " \(parsed.count - added) skipped: list full."
            }
            if !warnings.isEmpty {
                text += "\n" + warnings.joined(separator: "\n")
            }
            message = text
            messageIsError = false
            reload(applied: applied)
        }
    }

    private func rowIcon(_ name: String) -> some View {
        Image(systemName: name)
            .font(.system(size: 15, weight: .semibold))
            .foregroundStyle(cyan)
            .frame(width: 36, height: 36)
            .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
            .accessibilityHidden(true)
    }

    /// Cheat .txt as text: UTF-8 (BOM stripped by SwordCheats.parse),
    /// or UTF-16 when its BOM says so (Windows Notepad's default).
    private static func decodeCheatText(_ data: Data) -> String? {
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]) {
            return String(data: data, encoding: .utf16)
        }
        return String(data: data, encoding: .utf8)
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack(spacing: 12) {
                        rowIcon("sparkles")
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Cheat Codes").font(.headline)
                            Text("Toggle here or live in-game from the menu.")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                    .listRowBackground(panel)
                }

                Section {
                    Toggle(isOn: Binding(get: { _ = refresh; return SwordCheats.masterOn },
                                         set: { SwordCheats.setMasterOn($0); reload() })) {
                        HStack(spacing: 12) {
                            rowIcon("sparkles")
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Cheats On").fontWeight(.semibold)
                                Text("Master switch, same as in-game menu.").font(.footnote).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .tint(accent).frame(minHeight: 44).listRowBackground(panel)
                }
                Section {
                    ForEach(SwordCheats.catalogue) { cheat in
                        Toggle(isOn: Binding(
                            get: { _ = refresh; return SwordCheats.isOn(cheat) },
                            set: { on in reload(applied: SwordCheats.setOn(cheat, on)) }
                        )) {
                            HStack(spacing: 12) {
                                rowIcon(cheat.id == "money" ? "banknote" : cheat.id == "watts" ? "bolt.fill" : "pills.fill")
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(cheat.name).fontWeight(.semibold)
                                    Text(cheat.detail).font(.footnote).foregroundStyle(.secondary)
                                }
                            }
                        }
                        .tint(accent)
                        .frame(minHeight: 44)
                        .listRowBackground(panel)
                    }
                } header: {
                    Text("Built-in")
                } footer: {
                    Text("Back up your save first and consider turning autosave off in-game while testing. Shiny / EXP / catch-rate codes patch game code, which iPhone signed apps cannot do, so only data cheats are listed.")
                }

                Section {
                    if custom.isEmpty {
                        HStack(spacing: 12) {
                            rowIcon("doc.text")
                            VStack(alignment: .leading, spacing: 2) {
                                Text("No imported cheats yet").fontWeight(.semibold)
                                Text("Import a .txt cheat file below.")
                                    .font(.footnote).foregroundStyle(.secondary)
                            }
                        }
                        .listRowBackground(panel)
                    }
                    ForEach(custom) { cheat in
                        Toggle(isOn: Binding(
                            get: { cheat.enabled },
                            set: { on in reload(applied: SwordCheats.setCustomOn(cheat.id, on)) }
                        )) {
                            HStack(spacing: 12) {
                                rowIcon("doc.text.fill")
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(cheat.name).fontWeight(.semibold)
                                    Text("\(cheat.code.components(separatedBy: "\n").count) code line(s) — swipe to delete")
                                        .font(.footnote).foregroundStyle(.secondary)
                                }
                            }
                        }
                        .tint(accent)
                        .frame(minHeight: 44)
                        .listRowBackground(panel)
                    }
                    .onDelete { offsets in
                        reload(applied: SwordCheats.deleteCustom(offsets.map { custom[$0].id }))
                    }
                } header: {
                    Text("Your Cheats")
                }

                Section {
                    Button {
                        importing = true
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "square.and.arrow.down.fill")
                                .font(.system(size: 17, weight: .semibold))
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Import .txt").fontWeight(.bold)
                                Text("Atmosphère cheat file, e.g. A3B75BCD3311385A.txt")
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
                    .accessibilityLabel("Import cheat text file")
                    if let message {
                        Text(message)
                            .font(.footnote)
                            .foregroundStyle(messageIsError ? Color.red : Color.secondary)
                            .listRowBackground(panel)
                    }
                } header: {
                    Text("Add Your Own")
                } footer: {
                    Text("One .txt can hold several [Name] cheats; each gets its own toggle. Codes must match Sword 1.3.2 — a code for another version can crash the game or corrupt a save, so back up first.")
                }

                if customFile {
                    Section {
                        Text("A custom cheat file is in \(SwordCheats.folder.lastPathComponent), so these toggles were not written over it.")
                            .foregroundStyle(.secondary)
                            .listRowBackground(panel)
                    }
                }
                Section {
                    Button("Turn All Cheats Off", role: .destructive) {
                        reload(applied: SwordCheats.allOff())
                    }
                    .disabled(!SwordCheats.anyOn)
                    .frame(minHeight: 44)
                    .listRowBackground(panel)
                }
            }
            .scrollContentBackground(.hidden)
            .background(LinearGradient(colors: [Color(red: 0.02, green: 0.07, blue: 0.10),
                                                Color(red: 0.01, green: 0.04, blue: 0.06)],
                                       startPoint: .top, endPoint: .bottom))
            .navigationTitle("Cheats")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }.fontWeight(.semibold)
                }
            }
            .fileImporter(isPresented: $importing,
                          allowedContentTypes: [.plainText, .text],
                          allowsMultipleSelection: false) { result in
                switch result {
                case .success(let urls):
                    guard let url = urls.first else { return }
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    // Bounded read: never load the whole picked file on a
                    // size hint alone (missing/lying sizes read unbounded).
                    let limit = 2_000_000
                    let data = (try? FileHandle(forReadingFrom: url)).flatMap { handle -> Data? in
                        defer { try? handle.close() }
                        return try? handle.read(upToCount: limit + 1)
                    }
                    if let data, data.count > limit {
                        message = "That file is too large for a cheat file."
                        messageIsError = true
                    } else if let data, let text = Self.decodeCheatText(data), !text.isEmpty {
                        importText(text, fileName: url.lastPathComponent)
                    } else {
                        message = "Could not read that file as text."
                        messageIsError = true
                    }
                case .failure(let error):
                    // Cancelling the picker is not an error to show in red.
                    let ns = error as NSError
                    if error is CancellationError || (ns.domain == NSCocoaErrorDomain && ns.code == NSUserCancelledError) { return }
                    message = error.localizedDescription
                    messageIsError = true
                }
            }
        }
        .preferredColorScheme(.dark)
        .onAppear { reload() }
    }
}
