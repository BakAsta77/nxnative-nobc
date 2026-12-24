// Launcher: the settings screen shown before the game starts (front_ios.m dm_show_launcher). Its settings come from the app's dm/launcher.json (an app of several programs: dm/p<N>/launcher.json),
// which build_ipa.sh writes for this game from dm/games/settings.tsv (dm/games/settings.py): each sets an environment variable the host reads when the game starts. A variable an env file set
// (Documents/env.txt, the bundle's dm/env.txt; main.m lists them in DM_ENV_FILE_KEYS) is shown but kept. Shares the Switch-style card/row system and Basic/Advanced split with the Mac settings
// window (LauncherRow.swift). Choices that differ from the game's default are kept in UserDefaults; Reset to Tested Defaults shows the defaults, and Play then forgets them. DM_LAUNCHER=0 in
// Documents/env.txt starts the game at once with the saved choices; DM_SAVED_CHOICES=0 ignores them (and keeps them).
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import os

private func info(_ key: String) -> Any? { Bundle.main.object(forInfoDictionaryKey: key) }

/// Per-title launcher theme: each ported app gets its own accent, secondary
/// colour and background wash, keyed by title ID (DMGameTitleID in Info.plist).
/// The app icon itself is already per-title (bundle AppIcon); the theme rings
/// it in the accent and tints Play, toggles, pickers and links to match.
/// Add a title by adding one case below; unknown titles keep the neutral
/// Switch-style default. Sword is the first themed title (Zacian blue + gold
/// on a deep navy wash).
private struct LauncherTheme {
    let accent: Color
    let secondary: Color
    let washTop: Color
    let washBottom: Color
    let tagline: String
    let subtitle: String

    static var current: LauncherTheme {
        switch ((info("DMGameTitleID") as? String) ?? "").uppercased() {
        case "0100ABF008968000":   // Pokemon Sword
            return LauncherTheme(accent: Color(red: 0.16, green: 0.55, blue: 1.00),
                                 secondary: Color(red: 0.98, green: 0.78, blue: 0.25),
                                 washTop: Color(red: 0.05, green: 0.13, blue: 0.30),
                                 washBottom: Color(red: 0.02, green: 0.04, blue: 0.10),
                                 tagline: "A GALAR ADVENTURE AWAITS", subtitle: "Galar Region")
        case "0100B8E016F76000":   // NieR Automata
            return LauncherTheme(accent: Color(red: 0.85, green: 0.72, blue: 0.45),
                                 secondary: Color(red: 0.75, green: 0.78, blue: 0.82),
                                 washTop: Color(red: 0.16, green: 0.14, blue: 0.10),
                                 washBottom: Color(red: 0.03, green: 0.03, blue: 0.03),
                                 tagline: "GLORY TO MANKIND", subtitle: "YoRHa")
        default:
            return LauncherTheme(accent: .blue, secondary: .gray,
                                 washTop: Color(red: 0.08, green: 0.09, blue: 0.14),
                                 washBottom: Color(red: 0.02, green: 0.02, blue: 0.04),
                                 tagline: "READY TO PLAY", subtitle: "")
        }
    }
}

/// Premium glass surface: frosted material under a dark tint, hairline edge.
/// One treatment for the room panel, bottom cards and the top pill so the
/// launcher reads as a single designed surface over the hero art.
private extension View {
    func launcherGlass(radius: CGFloat = 20) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        return background {
            ZStack {
                shape.fill(.ultraThinMaterial)
                shape.fill(Color.black.opacity(0.38))
            }
            .shadow(color: .black.opacity(0.35), radius: 24, y: 12)
        }
        .overlay(shape.strokeBorder(Color.white.opacity(0.12), lineWidth: 1))
    }
}

/// Cloud saves: an iCloud Drive folder shared with the Mac app (chosen in its settings window's
/// Cloud saves row too). The host brings the save in from there when the game starts and
/// sends it there after each save (dm/host/save_sync.h); the folder is a bookmark (CloudSaves.m).
private struct IOSCloudSavesRow: View {
    let checking: Bool
    let folder: String
    let note: String
    let choose: () -> Void
    let clear: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            RowLabel(icon: "icloud", changed: !folder.isEmpty, changedHelp: "Cloud saves enabled") {
                HStack(spacing: 6) {
                    Text("Cloud saves")
                    InfoButton(title: "Cloud saves",
                               text: "Choose a folder in iCloud Drive, and the same one in the Mac app's Cloud saves. The save comes in when the game starts and goes out after each save; a save that is replaced is kept in save-backups.")
                }
                if !folder.isEmpty {
                    Text((folder as NSString).lastPathComponent)
                        .font(.footnote).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
                if !note.isEmpty {
                    Text(note).font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            if folder.isEmpty {
                Button("Choose Folder…", action: choose).disabled(checking)
            } else {
                Menu("Change…") {
                    Button("Choose Another Folder…", action: choose)
                    Button("Turn Off Cloud Saves", role: .destructive, action: clear)
                }
                .disabled(checking)
                .fixedSize()
            }
        }
    }
}

/// Sword custom touch HUD (DmSwordHUD): a dedicated row, not launcher.json, so it
/// only appears for Sword and needs no settings.tsv change. The choice persists as
/// launcher.DM_HUD (like launcher.DM_METAL_HUD) and Play sets DM_HUD for
/// front_ios.m (dm_sword_hud_enabled). DM_HUD in env.txt wins: it lands in
/// m.fixed (DM_ENV_FILE_KEYS) and the picker is shown disabled.
private struct SwordHUDRow: View {
    @Binding var choice: String   // "classic" | "sword"
    let fixedByEnv: Bool

    static var isSword: Bool {
        ((info("DMGameTitleID") as? String) ?? "").uppercased() == "0100ABF008968000"
    }
    static var saved: String {
        if let env = getenv("DM_HUD") { return String(cString: env) == "sword" ? "sword" : "classic" }
        return UserDefaults.standard.string(forKey: "launcher.DM_HUD") == "sword" ? "sword" : "classic"
    }
    static func apply(choice: String, fixedByEnv: Bool) {
        guard isSword, !fixedByEnv else { return }
        UserDefaults.standard.set(choice, forKey: "launcher.DM_HUD")
        setenv("DM_HUD", choice, 1)
        fputs("launcher: DM_HUD=\(choice)\n", stderr)
    }

    var body: some View {
        HStack(spacing: 12) {
            RowLabel(icon: "gamecontroller", changed: choice == "sword", changedHelp: "Sword HUD on") {
                HStack(spacing: 6) {
                    Text("Touch HUD")
                    InfoButton(title: "Touch HUD",
                               text: "Sword HUD is the custom glassy layout (Poké Ball A button, Y = Y-Comm, + = Rotom Bike). Classic is the standard touch controls. A controller still hides touch controls.")
                }
                if fixedByEnv {
                    Text("Set by env.txt (DM_HUD)").font(.footnote).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 8)
            Picker("Touch HUD", selection: $choice) {
                Text("Classic").tag("classic")
                Text("Sword").tag("sword")
            }
            .pickerStyle(.segmented)
            .fixedSize()
            .disabled(fixedByEnv)
        }
    }
}

/// LANywhere Online Room: explicit Host (Generate Code in launcher; Play within 60s) vs Join (enter host's 6-letter code). Persists as
/// launcher.DM_ROOM / launcher.DM_LANYWHERE / launcher.DM_ROOM_MODE;
/// env.txt DM_ROOM/DM_NETWORK win.
private struct RoomCodeRow: View {
    @Binding var enabled: Bool
    @Binding var mode: String   // "host" | "join"
    @Binding var code: String
    let fixedByEnv: Bool
    static var savedEnabled: Bool { UserDefaults.standard.bool(forKey: "launcher.DM_LANYWHERE") }
    static var savedCode: String {
        if let env = getenv("DM_ROOM") { return String(cString: env).uppercased() }
        return UserDefaults.standard.string(forKey: "launcher.DM_ROOM") ?? ""
    }
    static var savedMode: String {
        if getenv("DM_ROOM") != nil { return "join" }
        if let m = UserDefaults.standard.string(forKey: "launcher.DM_ROOM_MODE"), m == "host" || m == "join" { return m }
        return savedCode.count == 6 ? "join" : "host"   // migrate pre-toggle saves
    }
    static func apply(enabled: Bool, mode: String, code: String, fixedByEnv: Bool) {
        guard !fixedByEnv else { return }
        UserDefaults.standard.set(enabled, forKey: "launcher.DM_LANYWHERE")
        UserDefaults.standard.set(mode == "join" ? "join" : "host", forKey: "launcher.DM_ROOM_MODE")
        let clean = code.uppercased().filter { $0.isLetter || $0.isNumber }
        UserDefaults.standard.set(clean, forKey: "launcher.DM_ROOM")
        guard enabled else { return }
        setenv("DM_NETWORK", "lanywhere", 1)
        unsetenv("DM_LANYWHERE_TOKEN")
        if mode == "join" && clean.count == 6 { setenv("DM_ROOM", clean, 1) }
        else if mode == "host", let host = freshHostRoom() {
            setenv("DM_ROOM", host.code, 1); setenv("DM_LANYWHERE_TOKEN", String(host.token), 1)
        } else { unsetenv("DM_ROOM") }
        fputs("launcher: DM_NETWORK=lanywhere mode=\(mode) DM_ROOM=\(getenv("DM_ROOM").map { String(cString: $0) } ?? "(host/create)")\n", stderr)
    }

    /// Host room pre-created from the launcher: server assigns the code on
    /// CREATE; we keep code+token and hand them to the backend, which RESUMEs
    /// the same seat (60s grace) when Play is pressed promptly.
    static func freshHostRoom() -> (code: String, token: UInt32)? {
        let d = UserDefaults.standard
        guard let code = d.string(forKey: "launcher.DM_HOST_CODE"), code.count == 6 else { return nil }
        let token = UInt32(d.integer(forKey: "launcher.DM_HOST_TOKEN"))
        let at = d.double(forKey: "launcher.DM_HOST_AT")
        guard token != 0, Date().timeIntervalSince1970 - at < 50 else { return nil }
        return (code, token)
    }
    static func createHostRoom(completion: @escaping (String?) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            var result: String? = nil
            defer { DispatchQueue.main.async { completion(result) } }
            let server = getenv("DM_LANYWHERE_SERVER").map { String(cString: $0) } ?? "129.38.114.182:11460"
            let parts = server.split(separator: ":"); guard parts.count == 2, let port = UInt16(parts[1]) else { return }
            let fd = socket(AF_INET, SOCK_STREAM, 0); guard fd >= 0 else { return }
            defer { close(fd) }
            var tv = timeval(tv_sec: 5, tv_usec: 0)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            var addr = sockaddr_in(); addr.sin_family = sa_family_t(AF_INET); addr.sin_port = port.bigEndian
            guard inet_pton(AF_INET, String(parts[0]), &addr.sin_addr) == 1 else { return }
            let ok = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
            guard ok == 0 else { return }
            // CREATE frame: u16le len | 0x01 | u64le game=0 | nick[32] | feat=1
            var frame: [UInt8] = [42, 0, 0x01] + [UInt8](repeating: 0, count: 8)
            var nick = [UInt8](repeating: 0, count: 32)
            for (i, b) in "Banana".utf8.enumerated() { nick[i] = b }
            frame += nick + [1]
            guard frame.withUnsafeBufferPointer({ send(fd, $0.baseAddress, frame.count, 0) }) == frame.count else { return }
            var buf = [UInt8](repeating: 0, count: 4096); var got = 0
            while got < 27 {
                let n = recv(fd, &buf[got], buf.count - got, 0); guard n > 0 else { return }; got += n
                if got >= 3, buf[2] != 0x81 { return }   // not ROOM (ERROR etc.)
            }
            // ROOM body at buf[3...]: code[6], index, ip u32le, token u32le
            let code = String(bytes: buf[3..<9], encoding: .ascii) ?? ""
            let token = UInt32(buf[14]) | UInt32(buf[15]) << 8 | UInt32(buf[16]) << 16 | UInt32(buf[17]) << 24
            guard code.count == 6, token != 0 else { return }
            let d = UserDefaults.standard
            d.set(code, forKey: "launcher.DM_HOST_CODE"); d.set(Int(token), forKey: "launcher.DM_HOST_TOKEN")
            d.set(Date().timeIntervalSince1970, forKey: "launcher.DM_HOST_AT")
            result = code
        }
    }
    @State private var hostCode: String? = RoomCodeRow.freshHostRoom()?.code
    @State private var creating = false
    @State private var createFailed = false
    private let theme = LauncherTheme.current

    private var subtitle: String {
        if fixedByEnv { return "Set by env.txt (DM_ROOM)" }
        if mode == "host" {
            if hostCode != nil { return "Share the code, then Play within 60s" }
            return createFailed ? "Could not create room — try again" : "Generate a code and share it"
        }
        return "Enter the host's 6-letter code"
    }

    private func segment(_ title: String, _ value: String) -> some View {
        Button { mode = value } label: {
            Text(title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(mode == value ? Color.white : Color.white.opacity(0.55))
                .frame(width: 64, height: 32)
                .background(Capsule().fill(mode == value ? theme.accent : Color.clear))
        }
        .buttonStyle(.plain)
        .disabled(fixedByEnv || !enabled)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Circle().fill(enabled ? Color.green : Color.white.opacity(0.35))
                            .frame(width: 8, height: 8)
                        Text("Online Room")
                            .font(.system(size: 15, weight: .semibold)).foregroundStyle(.white)
                            .lineLimit(1).fixedSize()
                        InfoButton(title: "Online Room",
                                   text: "Play over the internet: Host taps Generate Code and shares it; Join enters that 6-letter code here. Host presses Play within 60 seconds of generating. Then Y-Comm Link Trade with the same trade code.")
                    }
                    Text(subtitle)
                        .font(.system(size: 12)).foregroundStyle(.white.opacity(0.6)).lineLimit(1)
                }
                Spacer(minLength: 8)
                Toggle("", isOn: $enabled).labelsHidden().disabled(fixedByEnv).tint(theme.accent)
            }
            HStack(spacing: 8) {
                HStack(spacing: 4) {
                    segment("Host", "host")
                    segment("Join", "join")
                }
                .padding(4)
                .background(Capsule().fill(Color.black.opacity(0.4)))
                .overlay(Capsule().strokeBorder(Color.white.opacity(0.1), lineWidth: 1))
                .opacity(enabled ? 1 : 0.45)
                Spacer(minLength: 8)
                if mode == "host" {
                    Button {
                        creating = true; createFailed = false
                        RoomCodeRow.createHostRoom { code in
                            creating = false; hostCode = code; createFailed = code == nil
                            if code != nil { enabled = true }
                        }
                    } label: {
                        HStack(spacing: 6) {
                            if creating { ProgressView().controlSize(.small).tint(.white) }
                            Text(creating ? "Creating…" : (hostCode == nil ? "Generate Code" : "New Code"))
                                .font(.system(size: 13, weight: .semibold)).lineLimit(1)
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 16).frame(height: 36)
                        .background(Capsule().fill(theme.accent))
                    }
                    .buttonStyle(.plain)
                    .disabled(fixedByEnv || creating)
                    .opacity(fixedByEnv || creating ? 0.5 : 1)
                } else {
                    TextField("CODE", text: $code)
                        .font(.system(size: 17, weight: .semibold, design: .monospaced))
                        .kerning(2)
                        .foregroundStyle(.white)
                        .textInputAutocapitalization(.characters).autocorrectionDisabled()
                        .multilineTextAlignment(.center).frame(width: 128, height: 36)
                        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.black.opacity(0.4)))
                        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.14), lineWidth: 1))
                        .disabled(fixedByEnv || !enabled)
                        .opacity(enabled ? 1 : 0.45)
                        .onChange(of: code) { _, v in
                            let clean = String(v.uppercased().filter { $0.isLetter || $0.isNumber }.prefix(6))
                            if clean != v { code = clean }
                        }
                }
            }
            if mode == "host", let hostCode {
                HStack(spacing: 12) {
                    Text(hostCode)
                        .font(.system(size: 22, weight: .bold, design: .monospaced))
                        .kerning(3).foregroundStyle(.white).lineLimit(1)
                        .textSelection(.enabled)
                    Spacer(minLength: 8)
                    Text("Play within 60s")
                        .font(.system(size: 11, weight: .medium)).foregroundStyle(.white.opacity(0.55))
                        .lineLimit(1)
                    Button { UIPasteboard.general.string = hostCode } label: {
                        Image(systemName: "doc.on.doc")
                            .font(.system(size: 13, weight: .semibold)).foregroundStyle(.white)
                            .frame(width: 36, height: 36)
                            .background(Circle().fill(Color.white.opacity(0.1)))
                            .overlay(Circle().strokeBorder(Color.white.opacity(0.14), lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Copy room code")
                    .disabled(fixedByEnv || !enabled)
                }
                .padding(.horizontal, 16).padding(.vertical, 8)
                .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.black.opacity(0.4)))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(theme.accent.opacity(0.35), lineWidth: 1))
            }
        }
    }
}

private struct LauncherView: View {
    @ObservedObject var m: LauncherModel
    let play: () -> Void
    @State private var memory = os_proc_available_memory()
    @State private var inAdvanced = false
    @State private var checking = false
    @State private var check = 0   // which Play the running check is for: one the player went on from without it is dropped
    @State private var report: SaveSyncReport?
    @State private var asking: SaveSyncReport.Step?
    @State private var pickingCloudFolder = false
    @State private var cloudFolder = ""
    @State private var cloudNote = ""
    @State private var showingMods = false
    @State private var hudChoice = SwordHUDRow.saved
    @State private var roomEnabled = RoomCodeRow.savedEnabled
    @State private var roomMode = RoomCodeRow.savedMode
    @State private var roomCode = RoomCodeRow.savedCode
    @State private var tab = "play"
    @State private var card = "multiplayer"
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private let theme = LauncherTheme.current

    private var advancedChangedCount: Int {
        m.settings.filter { !$0.basic && !m.fixed.contains($0.env) && !$0.isDefault(m.values[$0.env] ?? $0.def) }.count
    }

    private func openAdvanced() {
        if reduceMotion { inAdvanced = true } else { withAnimation(.snappy(duration: 0.24, extraBounce: 0)) { inAdvanced = true } }
    }

    private func closeAdvanced() {
        if reduceMotion { inAdvanced = false } else { withAnimation(.snappy(duration: 0.24, extraBounce: 0)) { inAdvanced = false } }
    }

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                heroBackground
                VStack(spacing: 0) {
                    topBar
                    if tab == "settings" {
                        settingsPane
                    } else if geometry.size.width >= geometry.size.height {
                        playLandscape
                    } else {
                        playPortrait
                    }
                }
            }
        }
        .background {
            ZStack {
                Surface.ground
                LinearGradient(colors: [theme.washTop.opacity(0.55), theme.washBottom.opacity(0.35)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
            }.ignoresSafeArea()
        }
        .tint(theme.accent)
        .preferredColorScheme(.dark)
        .sheet(isPresented: $showingMods) { ModManagerView() }
        // Native fileImporter above the landscape/portrait split: presents UIDocumentPickerViewController directly (not embedded as a child of a SwiftUI sheet host), avoids per-row Section modifiers (LNPANDY/NX2Apple#315), and keeps picker identity across orientation changes (seedds/nxnative#3278).
        .fileImporter(isPresented: $pickingCloudFolder, allowedContentTypes: [.folder]) { result in
            switch result {
            case .success(let url):
                if dm_store_cloud_saves(url) {
                    cloudNote = "Saved. The game uses this folder when you press Play."
                    refreshCloudSaves()
                } else {
                    cloudNote = "That folder could not be remembered — try a different one."
                }
            case .failure(let error):
                let ns = error as NSError
                if error is CancellationError || (ns.domain == NSCocoaErrorDomain && ns.code == NSUserCancelledError) { return }
                fputs("launcher: cloud-save folder picker failed: \(error.localizedDescription)\n", stderr)
                cloudNote = "That folder could not be opened — try a different one."
            }
        }
        .confirmationDialog(SaveSyncReport.chooseTitle, isPresented: isAsking(.choose), titleVisibility: .visible, presenting: report) { r in
            Button(r.localLabel(here: "iPhone")) { go(r.localChoice) }
            Button(r.cloudLabel) { go(r.cloudChoice) }
            Button("Cancel", role: .cancel) {}
        } message: { r in Text(r.chooseMessage(here: "iPhone")) }
        .confirmationDialog(SaveSyncReport.unreadableTitle, isPresented: isAsking(.unreadable), titleVisibility: .visible, presenting: report) { r in
            Button("Play This iPhone's Save") { go("offline") }   // the mount does not wait for the cloud again
            Button("Try Again") { DispatchQueue.main.async { start() } }
            Button("Cancel", role: .cancel) {}
        } message: { r in Text(r.unreadableMessage(here: "iPhone")) }
        .confirmationDialog(SaveSyncReport.missingTitle, isPresented: isAsking(.missing), titleVisibility: .visible, presenting: report) { r in
            Button("Try Again") { DispatchQueue.main.async { start() } }
            Button("Play Without Sending") { go("offline") }   // this iPhone's save, not sent: the next start compares again
            Button(r.sendLabel(here: "iPhone"), role: .destructive) { go(r.localChoice) }   // local:none
            Button("Cancel", role: .cancel) {}
        } message: { r in Text(r.missingMessage(here: "iPhone")) }
        .task {
            while !Task.isCancelled {
                memory = os_proc_available_memory()
                try? await Task.sleep(for: .seconds(2))
            }
        }
        // Rotation turns the screen as soon as it is picked, before Play (front_ios.m dm_rotation_set); the saved pick at once when the screen shows
        .onAppear {
            refreshCloudSaves()
            LanPlay.follow(m)
            if let v = m.values["DM_ROTATION"] { dm_rotation_set(v) }
        }
        .onChange(of: m.values["DM_NETWORK"] ?? "") { _, _ in LanPlay.follow(m) }
        .onChange(of: m.values["DM_ROTATION"]) { _, v in if let v { dm_rotation_set(v) } }
    }

    private func refreshCloudSaves() {
        var stale: ObjCBool = false
        cloudFolder = dm_cloud_saves_path(&stale) ?? ""
        if stale.boolValue && cloudFolder.isEmpty {
            cloudNote = "The folder you chose before is no longer readable. Please choose it again."
        }
    }

    // MARK: - Cinematic launcher (per-title theme, hero, cards)
    //
    // Design: 8pt grid, one dominant action (PLAY), restraint everywhere
    // else. The per-title app icon is the hero art, full-bleed on the right
    // and faded into the wash with scrims (never a cropped logo tile);
    // panels and cards share one glass treatment with hairline edges.
    private var heroBackground: some View {
        ZStack {
            LinearGradient(colors: [theme.washTop, theme.washBottom],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
            GeometryReader { g in
                ZStack {
                    if let icon = appIcon() {
                        HStack(spacing: 0) {
                            Spacer(minLength: 0)
                            Image(uiImage: icon)
                                .resizable().interpolation(.high).scaledToFill()
                                .frame(width: g.size.width * 0.62, height: g.size.height)
                                .clipped()
                                .saturation(1.1)
                        }
                        // Fade the art into the wash on its leading edge.
                        LinearGradient(colors: [theme.washBottom, theme.washBottom.opacity(0.85),
                                                theme.washBottom.opacity(0.25), .clear],
                                       startPoint: .leading, endPoint: .trailing)
                    }
                    // Accent glow behind the hero, top-trailing.
                    Circle()
                        .fill(RadialGradient(colors: [theme.accent.opacity(0.32), .clear],
                                             center: .center, startRadius: 0,
                                             endRadius: g.size.height * 0.75))
                        .frame(width: g.size.height * 1.5, height: g.size.height * 1.5)
                        .position(x: g.size.width * 0.88, y: g.size.height * 0.18)
                }
            }
            // Scrims: text side and bottom stay legible over any art.
            LinearGradient(colors: [.black.opacity(0.45), .clear, .clear],
                           startPoint: .leading, endPoint: .trailing)
            LinearGradient(colors: [.clear, .clear, .black.opacity(0.55)],
                           startPoint: .top, endPoint: .bottom)
        }.ignoresSafeArea()
    }

    private var topBar: some View {
        HStack(spacing: 16) {
            HStack(spacing: 4) {
                tabButton("PLAY", icon: "play.fill", value: "play")
                tabButton("SETTINGS", icon: "gearshape.fill", value: "settings")
            }
            .padding(4)
            .launcherGlass(radius: 24)
            Spacer(minLength: 8)
            Text((info("CFBundleDisplayName") as? String) ?? "Game")
                .font(.system(size: 13, weight: .semibold)).foregroundStyle(.white.opacity(0.9))
                .lineLimit(1)
            GameIcon(art: appIcon().map { Image(uiImage: $0) }, side: 32)
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.2), lineWidth: 1))
        }
        .padding(.horizontal, 24).padding(.vertical, 12)
    }

    private func tabButton(_ title: String, icon: String, value: String) -> some View {
        Button { tab = value } label: {
            HStack(spacing: 6) {
                Image(systemName: icon).font(.system(size: 11, weight: .bold))
                Text(title).font(.system(size: 13, weight: .bold)).tracking(1)
            }
            .foregroundStyle(tab == value ? Color.white : Color.white.opacity(0.6))
            .padding(.horizontal, 16).frame(height: 32)
            .background(Capsule().fill(tab == value ? theme.accent : Color.clear))
        }.buttonStyle(.plain)
    }

    private var heroTitle: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Rectangle().fill(theme.secondary).frame(width: 24, height: 2)
                Text(theme.tagline)
                    .font(.system(size: 11, weight: .bold)).tracking(2.5)
                    .foregroundStyle(theme.secondary).lineLimit(1)
            }
            Text((info("CFBundleDisplayName") as? String) ?? "Game")
                .font(.system(size: 40, weight: .heavy, design: .rounded))
                .foregroundStyle(.white).lineLimit(1).minimumScaleFactor(0.65)
                .shadow(color: .black.opacity(0.4), radius: 12, y: 4)
            HStack(spacing: 8) {
                Circle().fill(roomEnabled ? Color.green : Color.white.opacity(0.4))
                    .frame(width: 8, height: 8)
                Text(roomEnabled ? "ONLINE ROOM ON" : "READY")
                    .font(.system(size: 11, weight: .bold)).tracking(1)
                    .foregroundStyle(.white.opacity(0.85))
                Text("•").foregroundStyle(.white.opacity(0.35))
                Text("Version \((info("CFBundleShortVersionString") as? String) ?? "1.0")" + (theme.subtitle.isEmpty ? "" : "  •  " + theme.subtitle))
                    .font(.system(size: 12)).foregroundStyle(.white.opacity(0.6)).lineLimit(1)
            }
            playButton.padding(.top, 8)
            if checking {
                Button("Play Without It") { check += 1; go("offline") }
                    .font(.system(size: 13, weight: .medium)).foregroundStyle(.white.opacity(0.7))
            }
        }
    }

    private var roomPanel: some View {
        RoomCodeRow(enabled: $roomEnabled, mode: $roomMode, code: $roomCode,
                    fixedByEnv: m.fixed.contains("DM_ROOM") || m.fixed.contains("DM_NETWORK"))
            .padding(16)
            .launcherGlass(radius: 20)
    }

    private func bottomCard(_ title: String, _ sub: String, _ icon: String, _ value: String) -> some View {
        Button {
            card = value
            if value == "mods" { showingMods = true }
            else if value == "controls" || value == "graphics" { tab = "settings" }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .font(.system(size: 17, weight: .semibold)).foregroundStyle(theme.accent)
                    .frame(width: 40, height: 40)
                    .background(RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(theme.accent.opacity(0.16)))
                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(theme.accent.opacity(0.3), lineWidth: 1))
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 13, weight: .bold)).foregroundStyle(.white).lineLimit(1)
                    Text(sub)
                        .font(.system(size: 11)).foregroundStyle(.white.opacity(0.55)).lineLimit(1)
                }
                Spacer(minLength: 4)
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .bold)).foregroundStyle(.white.opacity(0.35))
            }
            .padding(.horizontal, 16).padding(.vertical, 12)
            .frame(maxWidth: .infinity, minHeight: 64, alignment: .leading)
            .launcherGlass(radius: 16)
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(card == value ? theme.accent.opacity(0.7) : Color.clear, lineWidth: 1))
        }.buttonStyle(.plain)
    }

    private var bottomCards: some View {
        HStack(spacing: 12) {
            bottomCard("Multiplayer", "Battle • Trade", "person.2.fill", "multiplayer")
            bottomCard("Controls", "Touch layout", "gamecontroller.fill", "controls")
            bottomCard("Graphics", "Quality • FPS", "display", "graphics")
            bottomCard("Game Mods", "Skins • More", "puzzlepiece.extension.fill", "mods")
        }
    }

    private var playLandscape: some View {
        VStack(spacing: 16) {
            HStack(alignment: .bottom, spacing: 24) {
                heroTitle.frame(maxWidth: 360, alignment: .leading)
                Spacer(minLength: 8)
                roomPanel.frame(width: 368)
            }
            .frame(maxHeight: .infinity, alignment: .bottom)
            bottomCards
        }
        .padding(.horizontal, 24).padding(.top, 8).padding(.bottom, 16)
    }

    private var playPortrait: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                heroTitle
                roomPanel
                HStack(spacing: 12) {
                    bottomCard("Multiplayer", "Battle • Trade", "person.2.fill", "multiplayer")
                    bottomCard("Controls", "Touch layout", "gamecontroller.fill", "controls")
                }
                HStack(spacing: 12) {
                    bottomCard("Graphics", "Quality • FPS", "display", "graphics")
                    bottomCard("Game Mods", "Skins • More", "puzzlepiece.extension.fill", "mods")
                }
            }.padding(24)
        }
    }

    private var settingsPane: some View {
        ZStack {
            if inAdvanced {
                advancedPage
                    .transition(reduceMotion ? .opacity : .asymmetric(insertion: .move(edge: .trailing), removal: .move(edge: .trailing)))
            } else {
                mainPage
                    .transition(reduceMotion ? .opacity : .asymmetric(insertion: .move(edge: .leading), removal: .move(edge: .leading)))
            }
        }
        .clipped()
    }

    private var mainPage: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text("Settings").font(.headline).foregroundStyle(.white)
                Spacer()
                Button(action: openAdvanced) {
                    Label("Advanced", systemImage: "slider.horizontal.3")
                        .font(.system(size: 14, weight: .semibold))
                }
                .buttonStyle(.borderedProminent).tint(theme.accent)
            }
            .padding(.horizontal, 24).padding(.vertical, 12)
            .background(Color.black.opacity(0.25))
            ScrollView {
                VStack(spacing: 12) {
                    Box(inset: false) {
                        AdvancedNavRow(changed: advancedChangedCount, open: openAdvanced)
                    }
                    Box {
                        ForEach(m.settings.filter { $0.basic && m.visible($0) }) { SettingLine($0, m).equatable() }
                        AccountUserRow(checking: checking)
                        IOSCloudSavesRow(
                            checking: checking,
                            folder: cloudFolder,
                            note: cloudNote,
                            choose: { pickingCloudFolder = true },
                            clear: { dm_clear_cloud_saves(); refreshCloudSaves(); cloudNote = "" }
                        )
                        if SwordHUDRow.isSword {
                            SwordHUDRow(choice: $hudChoice, fixedByEnv: m.fixed.contains("DM_HUD"))
                        }
                    }
                    if PrewarmManifestUpdate.available || PrewarmUpload.available {
                        Box {
                            if PrewarmManifestUpdate.available { PrewarmManifestRow() }
                            if PrewarmUpload.available { PrewarmUploadRow() }
                        }
                    }
                    Box {
                        HStack(spacing: 12) {
                            RowLabel(icon: "memorychip") { Text("Memory available") }
                            Spacer(minLength: 8)
                            Text(ByteCountFormatter.string(fromByteCount: Int64(memory), countStyle: .memory))
                                .monospacedDigit().foregroundStyle(.secondary)
                        }
                    }
                }
                .padding(.horizontal, 24).padding(.vertical, 16)
            }
        }
        .background(Color.black.opacity(0.35))
    }

    private var advancedPage: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Button(action: closeAdvanced) {
                    Label("Back", systemImage: "chevron.left")
                }
                .accessibilityLabel("Back to game settings")
                Text("Advanced settings").font(.headline).lineLimit(1)
                Spacer(minLength: 8)
            }
            .padding(.horizontal, 16).padding(.vertical, 12)
            .background(Surface.ground)
            .overlay(alignment: .bottom) { Divider() }
            ScrollView {
                AdvancedSettingsContent(m: m)
            }
        }
    }

    @ViewBuilder var playButton: some View {
        Button(action: start) {
            HStack(spacing: 16) {
                ZStack {
                    Circle().fill(Color.white.opacity(0.22)).frame(width: 36, height: 36)
                    Image(systemName: "play.fill")
                        .font(.system(size: 15, weight: .bold)).foregroundStyle(.white)
                        .offset(x: 1)
                }
                Text(checking ? "CHECKING…" : "PLAY")
                    .font(.system(size: 22, weight: .heavy, design: .rounded)).tracking(2)
                    .foregroundStyle(.white)
                Spacer(minLength: 8)
                Image(systemName: "chevron.right")
                    .font(.system(size: 15, weight: .bold)).foregroundStyle(.white.opacity(0.8))
            }
            .padding(.horizontal, 16)
            .frame(maxWidth: 320, minHeight: 56, maxHeight: 56)
            .background(Capsule().fill(LinearGradient(
                colors: [theme.accent.opacity(0.85), theme.accent, theme.washTop],
                startPoint: .leading, endPoint: .trailing)))
            .overlay(Capsule().strokeBorder(Color.white.opacity(0.35), lineWidth: 1))
            .shadow(color: theme.accent.opacity(0.55), radius: 20, y: 8)
        }.buttonStyle(.plain).disabled(checking).opacity(checking ? 0.7 : 1)
        if checking {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small).tint(.white)
                Text("Checking the cloud save…")
                    .font(.system(size: 12)).foregroundStyle(.white.opacity(0.8))
            }
        }
    }

    private func isAsking(_ step: SaveSyncReport.Step) -> Binding<Bool> {
        Binding(get: { asking == step }, set: { if !$0 && asking == step { asking = nil } })
    }

    /// Play, once the cloud's save is compared with this iPhone's (save_sync_report, SaveSyncReport): a save that changed on both sides is the player's pick, not the
    /// newer file's, and a cloud save that did not come is said so before the game starts without it.
    private func start() {
        dm_cloud_saves_env()   // DM_SAVE_SYNC from the picked folder, as the game's mount will read it (front_ios.m calls it again at the start)
        let folder = getenv("DM_SAVE_SYNC").map { String(cString: $0) }
        guard let folder, SaveSyncReport.syncEnabled(folder) else { go(nil); return }
        check += 1; checking = true; asking = nil
        let mine = check
        DispatchQueue.global(qos: .userInitiated).async {
            let r = Self.compare(folder: folder)
            DispatchQueue.main.async {
                guard checking, check == mine else { return }   // the player played without it
                checking = false
                switch SaveSyncReport.step(r) {
                case .play(let choice): go(choice)
                case let step: report = r; asking = step
                }
            }
        }
    }

    /// Blocks while the cloud's file downloads (SaveSyncReport.waitMs at most). nil: no report (the host then decides as it always did)
    private static func compare(folder: String) -> SaveSyncReport? {
        // getenv, not ProcessInfo.environment: main.m sets DM_SAVE and applies env.txt after that snapshot
        let slot = AccountUsers.effectiveSlot()
        guard let save = AccountUsers.saveDir(slot: slot) else { fputs("launcher: save sync: no DM_SAVE\n", stderr); return nil }
        var buf = [CChar](repeating: 0, count: 1024)
        let r = save.withCString { savePtr in
            folder.withCString { save_sync_report_user(savePtr, dm_save_title(), $0, Int32(slot), SaveSyncReport.waitMs, &buf, buf.count) }
        }
        guard r == 0 else {
            fputs("launcher: save sync: no report on \(save)\n", stderr)
            return nil
        }
        let line = String(cString: buf)
        fputs("launcher: save sync: \(line)\n", stderr)
        return SaveSyncReport(line: line)
    }

    private func go(_ choice: String?) {
        asking = nil
        SwordHUDRow.apply(choice: hudChoice, fixedByEnv: m.fixed.contains("DM_HUD"))
        RoomCodeRow.apply(enabled: roomEnabled, mode: roomMode, code: roomCode, fixedByEnv: m.fixed.contains("DM_ROOM") || m.fixed.contains("DM_NETWORK"))
        AccountUsers.applyToEnv()
        if let choice { setenv("DM_SAVE_SYNC_CHOICE", choice, 1); fputs("launcher: DM_SAVE_SYNC_CHOICE=\(choice)\n", stderr) }
        play()
    }

    private func appIcon() -> UIImage? {
        if let i = UIImage(named: "AppIcon") { return i }
        guard let icons = info("CFBundleIcons") as? [String: Any], let primary = icons["CFBundlePrimaryIcon"] as? [String: Any],
              let files = primary["CFBundleIconFiles"] as? [String], let last = files.last else { return nil }
        return UIImage(named: last)
    }
}

// Shows the launcher over the root view controller and calls done once the settings are in the environment; false (done is not called) when there is no launcher
@_cdecl("dm_show_launcher")
public func dmShowLauncher(_ viewController: UnsafeMutableRawPointer, _ done: @convention(c) () -> Void) -> Bool {
    // a game of several programs (main.m): the running program's settings, in its dm/p<N>
    let dir = getenv("DM_APP_DM").map { URL(fileURLWithPath: String(cString: $0)) } ?? Bundle.main.resourceURL?.appendingPathComponent("dm")
    guard let url = dir?.appendingPathComponent("launcher.json"), let data = try? Data(contentsOf: url) else { return false }
    guard let file = try? JSONDecoder().decode(SettingsFile.self, from: data), !file.settings.isEmpty else { fputs("[RED] launcher: dm/launcher.json cannot be read; starting the game\n", stderr); return false }
    let model = LauncherModel(file.settings)
    gameMenuModel = model   // the in-game menu shows and saves the same choices (GameMenu.swift)
    if ProcessInfo.processInfo.environment["DM_LAUNCHER"] == "0" { fputs("launcher: off (DM_LAUNCHER=0)\n", stderr); model.apply(persist: false); return false }
    let parent = Unmanaged<UIViewController>.fromOpaque(viewController).takeUnretainedValue()
    var host: UIViewController?
    let view = LauncherView(m: model) {
        guard let h = host else { return }
        model.apply()
        LanPlay.finish()
        host = nil
        h.dismiss(animated: false) { done() }
    }
    let h = DmHostingController(rootView: view)
    h.modalPresentationStyle = .fullScreen
    host = h
    parent.present(h, animated: false)
    fputs("launcher: \(file.settings.count) settings shown\n", stderr)
    return true
}
