import Foundation
import ZIPFoundation

struct ModSelection: Codable, Equatable {
    var order: [String] = []
    var enabled: [String] = []
}

// A named snapshot of the mod order + enabled set, so a whole setup swaps in one tap.
struct ModPreset: Codable, Equatable, Identifiable {
    var name: String
    var selection: ModSelection
    var id: String { name }
}

struct ModState: Codable {
    var order: [String] = []
    var enabled: [String] = []
    var previous: ModSelection?
    var presets: [ModPreset]?   // optional: state files written before presets decode as none
    var presetList: [ModPreset] {
        get { presets ?? [] }
        set { presets = newValue.isEmpty ? nil : newValue }
    }
    var selection: ModSelection {
        get { ModSelection(order: order, enabled: enabled) }
        set { order = newValue.order; enabled = newValue.enabled }
    }
}

struct ModError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
    init(_ message: String) { self.message = message }
}

// The manager owns only its state and installed copies. Imported ZIPs and the base RomFS stay in place.
struct ModStore {
    let root: URL
    let titleID: String?
    private let fm = FileManager.default
    init(root: URL, titleID: String? = nil) {
        self.root = root
        self.titleID = titleID?.uppercased()
    }
    private var stateURL: URL { root.appendingPathComponent(".manager.json") }
    private var trash: URL { root.appendingPathComponent(".manager-trash", isDirectory: true) }
    static var documents: URL { FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0] }
    static var current: ModStore {
        ModStore(root: documents.appendingPathComponent("Mods", isDirectory: true),
                 titleID: Bundle.main.object(forInfoDictionaryKey: "DMGameTitleID") as? String)
    }

    private func isTitleID(_ value: String) -> Bool {
        value.count == 16 && value.unicodeScalars.allSatisfy { CharacterSet(charactersIn: "0123456789abcdefABCDEF").contains($0) }
    }

    private func checkTitle(_ value: String) throws {
        guard isTitleID(value) else { throw ModError("The ZIP has an invalid game title ID.") }
        guard let titleID else { throw ModError("This port has no title ID for matching this ZIP.") }
        guard value.uppercased() == titleID else { throw ModError("This archive is for a different game.") }
    }

    private func directory(_ url: URL) -> Bool {
        guard let a = try? fm.attributesOfItem(atPath: url.path) else { return false }
        return a[.type] as? FileAttributeType == .typeDirectory
    }

    private func folders() throws -> [String] {
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        return try fm.contentsOfDirectory(atPath: root.path).filter { name in
            !name.hasPrefix(".") && !name.contains(":") &&
                directory(root.appendingPathComponent(name)) &&
                directory(root.appendingPathComponent(name).appendingPathComponent("romfs"))
        }.sorted { $0.compare($1, options: .literal) == .orderedAscending }
    }

    /// Plain load for the mutating operations. A recovery here must
    /// never be silent: the toggle/preset/install/delete that tripped
    /// over the corrupt file is aborted with the recovery notice
    /// (presets/undo are already gone in the reset state), and the
    /// player retries the action knowingly against the reset state.
    func load() throws -> ModState {
        let result = try loadRecovering()
        if let notice = result.notice { throw ModError(notice + " Nothing was changed; try again.") }
        return result.state
    }

    /// Load, recovering from a corrupt .manager.json instead
    /// of bricking the Mods sheet (every load threw, so Import stayed
    /// disabled and there was no way back). The bad file is moved aside
    /// as .manager.json.corrupt-<id> (kept for inspection, ignored by
    /// folders()), state resets to the installed mods all switched
    /// OFF, and that fresh state is written at once so the next load
    /// does not re-enable everything as "new" mods. The returned
    /// notice is for the sheet to show once; load() turns it into an error.
    func loadRecovering() throws -> (state: ModState, notice: String?) {
        let names = try folders()
        var state = ModState()
        var notice: String? = nil
        var recovered = false
        var corruptBackup: URL? = nil
        if fm.fileExists(atPath: stateURL.path) {
            // A read failure (permissions, transient I/O) is not
            // corruption: surface it and leave the file -- and the
            // presets/undo in it -- untouched instead of wiping them.
            // Only bytes that were read but do not decode recover.
            let data = try Data(contentsOf: stateURL)
            do {
                state = try JSONDecoder().decode(ModState.self, from: data)
            } catch {
                recovered = true
                let backup = root.appendingPathComponent(".manager.json.corrupt-\(UUID().uuidString)")
                if (try? fm.moveItem(at: stateURL, to: backup)) != nil {
                    corruptBackup = backup
                    notice = "The mod settings file was corrupt, so it was backed up as \(backup.lastPathComponent) and reset. Installed mods are kept and switched off; turn on the ones you want."
                } else {
                    // Could not move it aside: overwriting it with the
                    // fresh state below still unbricks the sheet.
                    notice = "The mod settings file was corrupt and has been reset. Installed mods are kept and switched off; turn on the ones you want."
                }
                NSLog("mods: recovered from corrupt .manager.json (%@)", error.localizedDescription)
                state = ModState()
            }
        }
        let oldOrder = state.order
        var seen = Set<String>()
        state.order = (oldOrder.filter { names.contains($0) } + names).filter { seen.insert($0).inserted }
        // Recovered state stays all-off (above); otherwise mods not in
        // the saved order are new installs and start enabled.
        state.enabled = recovered ? [] : state.order.filter { state.enabled.contains($0) || !oldOrder.contains($0) }
        // Presets keep only mods still installed; order follows the preset, then any newer mods after.
        var presetNames = Set<String>()
        state.presetList = state.presetList.filter { presetNames.insert($0.name.lowercased()).inserted }.map { preset in
            var p = preset
            var kept = Set<String>()
            p.selection.order = (p.selection.order.filter { names.contains($0) } + state.order)
                .filter { kept.insert($0).inserted }
            p.selection.enabled = p.selection.order.filter { p.selection.enabled.contains($0) }
            return p
        }
        if recovered {
            // Persist the reset before returning. If the write fails
            // (disk full) and the corrupt file was moved aside, the
            // next load would see no state file and auto-enable every
            // installed mod as "new" -- the opposite of the all-off
            // notice. Fall back to a direct (non-atomic) write, then
            // put the corrupt file back so the next load retries the
            // recovery instead, and report the failure.
            do { try write(state) } catch {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                let direct = (try? encoder.encode(state)).flatMap {
                    try? $0.write(to: stateURL)
                }
                if direct == nil {
                    if let corruptBackup, !fm.fileExists(atPath: stateURL.path) {
                        try? fm.moveItem(at: corruptBackup, to: stateURL)
                    }
                    throw ModError("The mod settings file was corrupt, but the reset could not be saved (\(error.localizedDescription)). Free up space and reopen Game Mods; no mods were changed.")
                }
            }
        }
        return (state, notice)
    }

    private func write(_ state: ModState) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(state).write(to: stateURL, options: .atomic)
    }

    func change(_ selection: ModSelection) throws {
        var state = try load()
        guard state.selection != selection else { return }
        state.previous = state.selection
        state.selection = selection
        try write(state)
    }

    func undo() throws {
        var state = try load()
        guard let previous = state.previous else { throw ModError("There is no change to undo.") }
        let current = state.selection
        state.selection = previous
        state.previous = current
        try write(state)
    }

    static let maxPresets = 20

    // Save the current order + enabled set under a name; the same name (any case) replaces that preset.
    func savePreset(_ rawName: String) throws {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw ModError("Give the preset a name.") }
        var state = try load()
        var list = state.presetList
        if let i = list.firstIndex(where: { $0.name.lowercased() == name.lowercased() }) {
            list[i] = ModPreset(name: name, selection: state.selection)
        } else {
            guard list.count < Self.maxPresets else { throw ModError("Preset limit reached (\(Self.maxPresets)). Delete one first.") }
            list.append(ModPreset(name: name, selection: state.selection))
        }
        state.presetList = list
        try write(state)
    }

    // Applying goes through change(), so Undo Last Change brings the old setup back.
    func applyPreset(_ name: String) throws {
        let state = try load()
        guard let preset = state.presetList.first(where: { $0.name == name }) else {
            throw ModError("Preset not found.")
        }
        try change(preset.selection)
    }

    func deletePreset(_ name: String) throws {
        var state = try load()
        state.presetList.removeAll { $0.name == name }
        try write(state)
    }

    func delete(_ name: String) throws {
        var state = try load()
        guard state.order.contains(name) else { throw ModError("Mod not found.") }
        state.enabled.removeAll { $0 == name }
        state.presetList = state.presetList.map { preset in
            var p = preset
            p.selection.order.removeAll { $0 == name }
            p.selection.enabled.removeAll { $0 == name }
            return p
        }
        state.previous = nil
        try write(state) // disable before moving the installed copy
        try fm.createDirectory(at: trash, withIntermediateDirectories: true)
        let original = root.appendingPathComponent(name)
        let removed = trash.appendingPathComponent(UUID().uuidString)
        try fm.moveItem(at: original, to: removed)
        state.order.removeAll { $0 == name }
        do { try write(state) }
        catch {
            try? fm.moveItem(at: removed, to: original)
            throw error
        }
        try? fm.removeItem(at: removed) // retried when the manager opens
    }

    func finishDeletion() {
        guard directory(trash), let entries = try? fm.contentsOfDirectory(at: trash, includingPropertiesForKeys: nil) else { return }
        for entry in entries { try? fm.removeItem(at: entry) }
    }

    // Install limits: enough for large texture mods, bounded so a hostile
    // or corrupt ZIP cannot exhaust memory/disk or overflow the counters.
    static let maxEntries = 40_000          // every entry, romfs or not
    static let maxFiles = 20_000            // installed romfs files
    static let maxTotalBytes: UInt64 = 4_000_000_000
    static let maxPathLength = 1024
    static let maxPathDepth = 32

    /// Reject a hostile/corrupt ZIP before Archive() parses its whole
    /// central directory into memory: the entry cap in install() only
    /// runs after that parse, so a directory claiming millions of
    /// entries was fully materialised first. Read only the end-of-
    /// central-directory record (and the ZIP64 record when its fields
    /// are saturated) and bound entries / directory size / offsets
    /// against the file size before handing the file to ZIPFoundation.
    private func preflightZip(_ zip: URL, fileSize: UInt64) throws {
        func le16(_ b: [UInt8], _ o: Int) -> Int { Int(b[o]) | Int(b[o + 1]) << 8 }
        func le32(_ b: [UInt8], _ o: Int) -> UInt64 {
            UInt64(b[o]) | UInt64(b[o + 1]) << 8 | UInt64(b[o + 2]) << 16 | UInt64(b[o + 3]) << 24
        }
        func le64(_ b: [UInt8], _ o: Int) -> UInt64 { le32(b, o) | le32(b, o + 4) << 32 }
        func sig(_ b: [UInt8], _ o: Int, _ c: UInt8, _ d: UInt8) -> Bool {
            b[o] == 0x50 && b[o + 1] == 0x4B && b[o + 2] == c && b[o + 3] == d
        }
        guard fileSize >= 22, let handle = try? FileHandle(forReadingFrom: zip) else {
            throw ModError("That file is not a valid ZIP.")
        }
        defer { try? handle.close() }
        let tailCount = Int(min(fileSize, UInt64(22 + 65_535)))
        try handle.seek(toOffset: fileSize - UInt64(tailCount))
        guard let tail = try handle.read(upToCount: tailCount), tail.count == tailCount else {
            throw ModError("That file is not a valid ZIP.")
        }
        let bytes = [UInt8](tail)
        var eocd: Int? = nil
        var i = bytes.count - 22
        while i >= 0 {
            if sig(bytes, i, 0x05, 0x06), le16(bytes, i + 20) == bytes.count - (i + 22) { eocd = i; break }
            i -= 1
        }
        guard let eocd else { throw ModError("That file is not a valid ZIP.") }
        var entries = UInt64(le16(bytes, eocd + 10))
        var cdSize = le32(bytes, eocd + 12)
        var cdOffset = le32(bytes, eocd + 16)
        if entries == 0xFFFF || cdSize == 0xFFFF_FFFF || cdOffset == 0xFFFF_FFFF {
            // ZIP64: locator (20 bytes) sits just before the EOCD and
            // points at the 56-byte ZIP64 end record.
            guard eocd >= 20, sig(bytes, eocd - 20, 0x06, 0x07) else {
                throw ModError("That file is not a valid ZIP.")
            }
            let recordOffset = le64(bytes, eocd - 20 + 8)
            guard recordOffset <= fileSize, fileSize - recordOffset >= 56 else { throw ModError("That file is not a valid ZIP.") }
            try handle.seek(toOffset: recordOffset)
            guard let record = try handle.read(upToCount: 56), record.count == 56 else {
                throw ModError("That file is not a valid ZIP.")
            }
            let rb = [UInt8](record)
            guard sig(rb, 0, 0x06, 0x06) else { throw ModError("That file is not a valid ZIP.") }
            entries = le64(rb, 32)
            cdSize = le64(rb, 40)
            cdOffset = le64(rb, 48)
        }
        // Each directory entry is 46 fixed bytes + name (capped at
        // maxPathLength in install) + extra/comment; bound the whole
        // directory so the parse Archive() is about to do is bounded.
        let maxCDSize = UInt64(Self.maxEntries) * UInt64(46 + Self.maxPathLength + 256)
        let (cdEnd, overflow) = cdOffset.addingReportingOverflow(cdSize)
        guard entries <= UInt64(Self.maxEntries), cdSize <= maxCDSize,
              !overflow, cdEnd <= fileSize else {
            throw ModError("The ZIP has too many files to install.")
        }
        // Bounding bytes is not bounding records: the EOCD entry count
        // can lie low (entries=1 over a 53 MB directory of ~47-byte
        // records) and Archive() then materialises ~1.1M entries
        // before install()'s cap runs. A record is at least its
        // 46 fixed bytes, so cdSize/46 bounds how many records the
        // directory could hold; when that bound is over the cap,
        // count the records exactly by walking their headers (seek
        // past each name/extra/comment, nothing materialised) and
        // reject over the cap before Archive(). Walking only in
        // that case keeps a legit archive with long names -- few
        // records, large directory -- installable.
        if cdSize / 46 > UInt64(Self.maxEntries) {
            var offset = cdOffset
            var records = 0
            while offset < cdEnd {
                records += 1
                guard records <= Self.maxEntries else {
                    throw ModError("The ZIP has too many files to install.")
                }
                guard cdEnd - offset >= 46 else { throw ModError("That file is not a valid ZIP.") }
                try handle.seek(toOffset: offset)
                guard let header = try handle.read(upToCount: 46), header.count == 46 else {
                    throw ModError("That file is not a valid ZIP.")
                }
                let hb = [UInt8](header)
                guard sig(hb, 0, 0x01, 0x02) else { throw ModError("That file is not a valid ZIP.") }
                let recordSize = UInt64(46 + le16(hb, 28) + le16(hb, 30) + le16(hb, 32))
                guard recordSize <= cdEnd - offset else { throw ModError("That file is not a valid ZIP.") }
                offset += recordSize
            }
        }
    }

    func install(_ zip: URL) throws {
        let scoped = zip.startAccessingSecurityScopedResource()
        defer { if scoped { zip.stopAccessingSecurityScopedResource() } }
        let size = (try? zip.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        guard size > 0 else { throw ModError("That file is not a valid ZIP.") }
        guard UInt64(size) <= Self.maxTotalBytes else {
            throw ModError("The ZIP is too large to install.")
        }
        try preflightZip(zip, fileSize: UInt64(size))
        let archive = try Archive(url: zip, accessMode: .read)
        var files: [(Entry, [String])] = []
        var prefix: String?
        var paths = Set<String>()
        var totalBytes: UInt64 = 0
        var entryCount = 0
        for entry in archive {
            entryCount += 1
            guard entryCount <= Self.maxEntries, entry.path.count <= Self.maxPathLength else {
                throw ModError("The ZIP has too many files to install.")
            }
            let parts = entry.path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
            guard let index = parts.firstIndex(where: { $0.lowercased() == "romfs" }) else { continue }
            if let contents = parts[..<index].firstIndex(where: { ["contents", "titles"].contains($0.lowercased()) }) {
                guard contents + 1 < index else { throw ModError("The mod folder is missing a game title ID.") }
                try checkTitle(parts[contents + 1])
            } else if parts[..<index].contains(where: { $0.lowercased() == "atmosphere" }) {
                throw ModError("The Atmosphère folder is missing a game title ID.")
            } else if index > 0, isTitleID(parts[index - 1]) {
                try checkTitle(parts[index - 1])
            }
            let candidate = parts.prefix(index + 1).joined(separator: "/")
            if let prefix, prefix != candidate { throw ModError("The ZIP contains multiple RomFS roots.") }
            prefix = candidate
            let relative = Array(parts.dropFirst(index + 1))
            if relative.isEmpty || entry.type == .directory { continue }
            guard entry.type == .file, !entry.path.contains("\\"), relative.count <= Self.maxPathDepth,
                  !relative.contains(where: { $0 == "." || $0 == ".." || $0.contains(":") }) else {
                throw ModError("The ZIP contains an unsupported file path.")
            }
            guard paths.insert(relative.joined(separator: "/")).inserted else { throw ModError("The ZIP contains duplicate files.") }
            let (sum, overflow) = totalBytes.addingReportingOverflow(entry.uncompressedSize)
            guard !overflow, files.count < Self.maxFiles, sum <= Self.maxTotalBytes else {
                throw ModError("The ZIP is too large to install.")
            }
            totalBytes = sum
            files.append((entry, relative))
        }
        guard !files.isEmpty else { throw ModError("No compatible romfs files were found in the ZIP.") }
        var state = try load()
        let base = zip.deletingPathExtension().lastPathComponent
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        let stem = base.isEmpty ? "Mod" : base
        var name = stem
        var number = 2
        while fm.fileExists(atPath: root.appendingPathComponent(name).path) {
            name = "\(stem) \(number)"; number += 1
        }
        let stage = root.appendingPathComponent(".install-\(UUID().uuidString)", isDirectory: true)
        let romfs = stage.appendingPathComponent("romfs", isDirectory: true)
        try fm.createDirectory(at: romfs, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: stage) }
        var extractedBytes: UInt64 = 0
        for (entry, relative) in files {
            let destination = relative.reduce(romfs) { $0.appendingPathComponent($1) }
            try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            guard !fm.fileExists(atPath: destination.path) else { throw ModError("The ZIP contains conflicting files.") }
            _ = try archive.extract(entry, to: destination)
            // Declared sizes were capped above; verify what actually landed
            // so a lying header cannot write past the total limit.
            let actual = ((try? fm.attributesOfItem(atPath: destination.path))?[.size] as? NSNumber)?.uint64Value ?? 0
            let (sum, overflow) = extractedBytes.addingReportingOverflow(actual)
            guard !overflow, actual <= entry.uncompressedSize, sum <= Self.maxTotalBytes else {
                throw ModError("The ZIP is too large to install.")
            }
            extractedBytes = sum
        }
        let installed = root.appendingPathComponent(name, isDirectory: true)
        let before = state.selection
        try fm.moveItem(at: stage, to: installed)
        state.order.insert(name, at: 0)
        state.enabled.insert(name, at: 0)
        var undo = before
        undo.order.append(name) // undo disables the imported copy
        state.previous = undo
        do { try write(state) }
        catch {
            try? fm.removeItem(at: installed)
            throw error
        }
    }
}
