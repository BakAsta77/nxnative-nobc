// Launcher: the settings screen shown before the game starts (front_ios.m dm_show_launcher). Its settings come from the app's dm/launcher.json (an app of several programs: dm/p<N>/launcher.json),
// which build_ipa.sh writes for this game from dm/games/settings.tsv (dm/games/settings.py): each sets an environment variable the host reads when the game starts. A variable an env file set
// (Documents/env.txt, the bundle's dm/env.txt; main.m lists them in DM_ENV_FILE_KEYS) is shown but kept. Shares the Switch-style card/row system and Basic/Advanced split with the Mac settings
// window (LauncherRow.swift). Choices that differ from the game's default are kept in UserDefaults; Reset to Tested Defaults shows the defaults, and Play then forgets them. DM_LAUNCHER=0 in
// Documents/env.txt starts the game at once with the saved choices; DM_SAVED_CHOICES=0 ignores them (and keeps them).
import SwiftUI
import UIKit
import ImageIO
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
    /// Show the animated GIF hero background behind the launcher (Sword).
    let heroArt: Bool

    static var current: LauncherTheme {
        switch ((info("DMGameTitleID") as? String) ?? "").uppercased() {
        case "0100ABF008968000":   // Pokemon Sword
            // Matched to the animated GIF background: Greninja cyan-blue,
            // green energy accent, deep forest-teal wash.
            return LauncherTheme(accent: Color(red: 0.05, green: 0.72, blue: 0.95),
                                 secondary: Color(red: 0.38, green: 0.95, blue: 0.45),
                                 washTop: Color(red: 0.02, green: 0.20, blue: 0.17),
                                 washBottom: Color(red: 0.01, green: 0.05, blue: 0.04),
                                 tagline: "A GALAR ADVENTURE AWAITS", subtitle: "Galar Region", heroArt: true)
        case "0100B8E016F76000":   // NieR Automata
            return LauncherTheme(accent: Color(red: 0.85, green: 0.72, blue: 0.45),
                                 secondary: Color(red: 0.75, green: 0.78, blue: 0.82),
                                 washTop: Color(red: 0.16, green: 0.14, blue: 0.10),
                                 washBottom: Color(red: 0.03, green: 0.03, blue: 0.03),
                                 tagline: "GLORY TO MANKIND", subtitle: "YoRHa", heroArt: false)
        default:
            return LauncherTheme(accent: .blue, secondary: .gray,
                                 washTop: Color(red: 0.08, green: 0.09, blue: 0.14),
                                 washBottom: Color(red: 0.02, green: 0.02, blue: 0.04),
                                 tagline: "READY TO PLAY", subtitle: "", heroArt: false)
        }
    }
}

/// Animated GIF launcher background (Sword): frames decoded one at a time
/// with ImageIO from the embedded GIF (LauncherGIFData.swift), off the main
/// thread, and played at the GIF's own frame timing, looping forever. Only
/// the frame on screen (plus the next, while it decodes) is ever held: the
/// old all-frames UIImage kept ~87 MB of decoded frames in a static for the
/// whole session, gameplay included. The view releases its source when it
/// leaves the window / is dismantled, so Play frees everything. Aspect-fill
/// covers every screen aspect (the 16:9 art crops at the sides in portrait,
/// never stretches). Animation toggle off / Reduce Motion shows frame one.
private final class LauncherGIFView: UIImageView {
    private var source: CGImageSource?
    private var delays: [TimeInterval] = []
    private var index = 0
    private var displayedIndex = 0   // frame actually on screen (a decode may be in flight)
    private var link: CADisplayLink?
    private var nextAt: CFTimeInterval = 0
    private var generation = 0   // bumped on release/stop: stale decodes are dropped
    private var decoding = false
    private var loading = false
    var wantsAnimated = true {
        didSet { if wantsAnimated != oldValue { refresh() } }
    }
    /// Which background to play: "camp" | "greninja" | "custom"
    /// (LauncherGIFRow). Changing it drops the old source/frame and
    /// loads the new one; frames still stream one at a time.
    var choice = "camp" {
        didSet { if choice != oldValue { release(); refresh() } }
    }
    /// Custom GIF imported by the player, copied into Documents so it
    /// survives relaunches (LauncherGIFRow.importGIF).
    static var customURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("launcher-background.gif")
    }
    private func gifData() -> Data? {
        switch choice {
        case "greninja": return Data(base64Encoded: (LauncherGIFGreninjaData.chunks + LauncherGIFGreninjaData2.chunks).joined())
        case "custom": return (try? Data(contentsOf: Self.customURL)) ?? LauncherGIFData.data
        default: return LauncherGIFData.data
        }
    }
    private let decodeQueue = DispatchQueue(label: "launcher.gif.decode", qos: .userInitiated)

    override init(frame: CGRect) {
        super.init(frame: frame)
        contentMode = .scaleAspectFill
        clipsToBounds = true
        backgroundColor = .clear
        isUserInteractionEnabled = false
        accessibilityElementsHidden = true
    }
    // No intrinsic size: the 720x405 frame must never size this view.
    // SwiftUI gives it the full screen (heroBackground), and aspect-fill
    // crops the art to that frame; an intrinsic size let the layout
    // settle on the art's own size / the safe area, leaving black bars
    // at the sides in landscape.
    override var intrinsicContentSize: CGSize {
        CGSize(width: UIView.noIntrinsicMetric, height: UIView.noIntrinsicMetric)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func willMove(toWindow newWindow: UIWindow?) {
        super.willMove(toWindow: newWindow)
        if newWindow == nil { release() }
    }
    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { refresh() }
    }

    /// Drop the decoded frame, the image source and the display link.
    /// Called on dismantle and on leaving the window (Play dismisses the
    /// launcher), so nothing GIF-sized is retained through gameplay.
    func release() {
        generation += 1
        link?.invalidate()
        link = nil
        source = nil
        delays = []
        image = nil
        index = 0
        displayedIndex = 0
        decoding = false
        loading = false
    }

    func refresh() {
        if source == nil { load() }
        if wantsAnimated, window != nil, delays.count > 1 {
            if link == nil {
                let l = CADisplayLink(target: self, selector: #selector(tick(_:)))
                l.add(to: .main, forMode: .common)
                link = l
                nextAt = 0
            }
        } else {
            link?.invalidate()
            link = nil
            // Still means frame one on screen, not merely index 0: a
            // non-first frame may be displayed or still decoding (its
            // completion re-checks wantsAnimated and lands frame 0).
            if !wantsAnimated {
                index = 0
                if displayedIndex != 0 { showFrame(0) }
            }
        }
    }

    private func load() {
        guard !loading else { return }
        loading = true
        generation += 1
        let gen = generation
        decodeQueue.async { [weak self] in
            // A failed load must not stick: clear `loading` (for this
            // generation) so the next refresh() — animation toggle,
            // view reappearing — retries instead of showing the wash
            // for the rest of the session.
            func fail() {
                DispatchQueue.main.async {
                    guard let self, self.generation == gen else { return }
                    self.loading = false
                }
            }
            guard let data = self?.gifData(),
                  let src = CGImageSourceCreateWithData(data as CFData, nil) else { fail(); return }
            let count = CGImageSourceGetCount(src)
            guard count > 0 else { fail(); return }
            var delays: [TimeInterval] = []
            delays.reserveCapacity(count)
            for i in 0..<count {
                var delay = 0.1
                if let props = CGImageSourceCopyPropertiesAtIndex(src, i, nil) as? [CFString: Any],
                   let gif = props[kCGImagePropertyGIFDictionary] as? [CFString: Any],
                   let d = gif[kCGImagePropertyGIFDelayTime] as? Double, d > 0 {
                    delay = d
                }
                delays.append(delay)
            }
            let first = Self.decode(src, 0)
            DispatchQueue.main.async {
                guard let self, self.generation == gen, self.source == nil else { return }
                self.loading = false
                self.source = src
                self.delays = delays
                self.index = 0
                self.displayedIndex = 0
                if let first { self.image = first } else { self.showFrame(0) }
                self.refresh()
            }
        }
    }

    /// Decode one frame, downsampled to at most 960px on the long side
    /// (the art is 720x405, so this never upscales; it only bounds a
    /// larger future GIF). Runs on decodeQueue, never the main thread.
    private static func decode(_ source: CGImageSource, _ i: Int) -> UIImage? {
        // Native-size frames decode exactly as before; only a larger
        // future GIF goes through the thumbnail downsampler.
        var longSide = 0
        if let props = CGImageSourceCopyPropertiesAtIndex(source, i, nil) as? [CFString: Any] {
            let w = props[kCGImagePropertyPixelWidth] as? Int ?? 0
            let h = props[kCGImagePropertyPixelHeight] as? Int ?? 0
            longSide = max(w, h)
        }
        if longSide > 960 {
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: 960,
                kCGImageSourceShouldCacheImmediately: true,
            ]
            guard let cg = CGImageSourceCreateThumbnailAtIndex(source, i, options as CFDictionary) else { return nil }
            return UIImage(cgImage: cg)
        }
        let options: [CFString: Any] = [kCGImageSourceShouldCacheImmediately: true]
        guard let cg = CGImageSourceCreateImageAtIndex(source, i, options as CFDictionary) else { return nil }
        return UIImage(cgImage: cg)
    }

    private func showFrame(_ i: Int) {
        guard let source, !decoding else { return }
        decoding = true
        let gen = generation
        decodeQueue.async { [weak self] in
            let frame = Self.decode(source, i)
            DispatchQueue.main.async {
                guard let self, self.generation == gen else { return }
                self.decoding = false
                // Animation was turned off while this frame decoded:
                // a non-first frame must not land as the "still".
                if !self.wantsAnimated, i != 0 {
                    self.index = 0
                    if self.displayedIndex != 0 { self.showFrame(0) }
                    return
                }
                if let frame { self.image = frame; self.displayedIndex = i }
            }
        }
    }

    @objc private func tick(_ link: CADisplayLink) {
        guard wantsAnimated, delays.count > 1 else { return }
        if nextAt == 0 { nextAt = link.timestamp + delays[index]; return }
        guard link.timestamp >= nextAt, !decoding else { return }
        index = (index + 1) % delays.count
        // Advance from the schedule, not from now, so a slow decode does
        // not stretch every later frame; resync if badly behind.
        nextAt += delays[index]
        if nextAt < link.timestamp { nextAt = link.timestamp + delays[index] }
        showFrame(index)
    }
}

private struct LauncherGIFBackground: UIViewRepresentable {
    let animated: Bool
    let choice: String

    func makeUIView(context: Context) -> LauncherGIFView {
        let view = LauncherGIFView(frame: .zero)
        view.choice = choice
        view.wantsAnimated = animated
        return view
    }

    func updateUIView(_ view: LauncherGIFView, context: Context) {
        view.choice = choice
        view.wantsAnimated = animated
        view.refresh()
    }

    /// Take exactly the size SwiftUI proposes (the full screen, safe
    /// area ignored by the caller) — never the GIF's intrinsic size,
    /// which is what left dark bars at the edges.
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: LauncherGIFView, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions()
    }

    static func dismantleUIView(_ view: LauncherGIFView, coordinator: ()) {
        view.release()
    }
}

/// Premium glass surface: frosted material under a dark tint, hairline edge.
/// One treatment for the room panel, bottom cards and the top pill so the
/// launcher reads as a single designed surface over the hero art.
private extension View {
    func launcherGlass(radius: CGFloat = 20) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        let theme = LauncherTheme.current
        return background {
            shape.fill(LinearGradient(colors: [theme.washTop.opacity(0.96),
                                               theme.washBottom.opacity(0.97)],
                                      startPoint: .topLeading, endPoint: .bottomTrailing))
        }
        .overlay(shape.strokeBorder(LinearGradient(colors: [theme.secondary.opacity(0.38),
                                                            Color.white.opacity(0.10),
                                                            theme.accent.opacity(0.22)],
                                                   startPoint: .topLeading, endPoint: .bottomTrailing),
                                    lineWidth: 1))
    }
}

/// Press feedback for launcher buttons: a quick scale + dim, no shadow or
/// blur, so taps feel alive and scrolling never pays for it.
private struct LauncherPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .opacity(configuration.isPressed ? 0.85 : 1)
            .animation(.snappy(duration: 0.16, extraBounce: 0), value: configuration.isPressed)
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
                Button("Choose Folder…", action: choose).lineLimit(1).minimumScaleFactor(0.85).disabled(checking)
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
    /// DM_SAVED_CHOICES=0 ignores saved choices (and keeps them), as
    /// LauncherModel does for launcher.json rows: start from the classic
    /// default and do not overwrite the saved pick on Play.
    static var ignoreSaved: Bool {
        getenv("DM_SAVED_CHOICES").map { String(cString: $0) } == "0"
    }
    static var saved: String {
        if let env = getenv("DM_HUD") { return String(cString: env) == "sword" ? "sword" : "classic" }
        if ignoreSaved { return "classic" }
        return UserDefaults.standard.string(forKey: "launcher.DM_HUD") == "sword" ? "sword" : "classic"
    }
    static func apply(choice: String, fixedByEnv: Bool) {
        guard isSword, !fixedByEnv else { return }
        if !ignoreSaved { UserDefaults.standard.set(choice, forKey: "launcher.DM_HUD") }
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
            .frame(minWidth: 140, maxWidth: 170)
            .disabled(fixedByEnv)
        }
    }
}

/// Launcher hero animation (the slow Zacian glow/drift): a dedicated row, not
/// launcher.json, since only the launcher reads it. Persists immediately as
/// launcher.DM_LAUNCHER_ANIMATION (absent = on); Reduce Motion still wins.
private struct LauncherAnimationRow: View {
    @Binding var on: Bool
    static var saved: Bool {
        UserDefaults.standard.object(forKey: "launcher.DM_LAUNCHER_ANIMATION") as? Bool ?? true
    }
    var body: some View {
        HStack(spacing: 12) {
            RowLabel(icon: "sparkles", changed: !on, changedHelp: "Launcher animation off") {
                HStack(spacing: 6) {
                    Text("Launcher animation")
                    InfoButton(title: "Launcher animation",
                               text: "The animated GIF background and its glow. Turn it off for a still first frame; the system Reduce Motion setting also keeps it still.")
                }
            }
            Spacer(minLength: 8)
            Toggle("Launcher animation", isOn: $on).labelsHidden()
        }
    }
}


/// Launcher background GIF switcher (Sword): Camp (embedded), Greninja
/// (embedded) or a GIF the player imports, copied to Documents and
/// kept across launches. Choice persists immediately as
/// launcher.gifChoice; the animation toggle / Reduce Motion still
/// freeze it on frame one, and frames stream one at a time either way.
private struct LauncherGIFRow: View {
    @Binding var choice: String   // "camp" | "greninja" | "custom"
    @State private var picking = false
    @State private var note = ""
    static var saved: String {
        let v = UserDefaults.standard.string(forKey: "launcher.gifChoice") ?? "camp"
        return ["camp", "greninja", "custom"].contains(v) ? v : "camp"
    }
    static var hasCustom: Bool {
        FileManager.default.fileExists(atPath: LauncherGIFView.customURL.path)
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                RowLabel(icon: "photo.on.rectangle.angled", changed: choice != "camp",
                         changedHelp: "Custom launcher background") {
                    HStack(spacing: 6) {
                        Text("Launcher background")
                        InfoButton(title: "Launcher background",
                                   text: "The animated GIF behind the launcher. Camp and Greninja are built in; Import GIF uses your own GIF file, kept on this iPhone. It fills the whole screen; turn Launcher animation off for a still frame.")
                    }
                    if !note.isEmpty {
                        Text(note).font(.footnote).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 8)
                Button("Import GIF…") { picking = true }.lineLimit(1)
            }
            Picker("Launcher background", selection: $choice) {
                Text("Camp").tag("camp")
                Text("Greninja").tag("greninja")
                Text("Custom").tag("custom")
            }
            .pickerStyle(.segmented)
            .frame(minHeight: 44)
            .onChange(of: choice) { _, v in
                if v == "custom", !Self.hasCustom {
                    note = "Import a GIF first — showing Camp until then."
                } else {
                    note = ""
                }
                UserDefaults.standard.set(v, forKey: "launcher.gifChoice")
            }
        }
        .fileImporter(isPresented: $picking, allowedContentTypes: [.gif]) { result in
            switch result {
            case .success(let url):
                importGIF(url)
            case .failure(let error):
                let ns = error as NSError
                if error is CancellationError || (ns.domain == NSCocoaErrorDomain && ns.code == NSUserCancelledError) { return }
                note = "That GIF could not be opened — try a different one."
            }
        }
    }
    private func importGIF(_ url: URL) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url), data.count <= 20 * 1024 * 1024,
              let src = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(src) > 0,
              (CGImageSourceGetType(src) as String?) == UTType.gif.identifier else {
            note = "That file is not a GIF under 20 MB — nothing changed."
            return
        }
        do {
            try data.write(to: LauncherGIFView.customURL, options: .atomic)
        } catch {
            note = "That GIF could not be saved — nothing changed."
            return
        }
        note = "Custom GIF saved."
        if choice == "custom" {
            // Force the background view to reload the replaced file.
            choice = "camp"
            DispatchQueue.main.async { choice = "custom" }
        } else {
            choice = "custom"
        }
    }
}

/// LANywhere Online Room: explicit Host (Generate Code in launcher; Play within the window below) vs Join (enter host's 6-letter code). Persists as
/// launcher.DM_ROOM / launcher.DM_LANYWHERE / launcher.DM_ROOM_MODE;
/// env.txt DM_ROOM/DM_NETWORK win.
/// Result box for the bounded getaddrinfo in createHostRoom: the
/// resolver thread writes it, the waiter reads it after the semaphore.
private final class RoomResolveBox {
    var res: UnsafeMutablePointer<addrinfo>? = nil
    var code: Int32 = -1
}

private struct RoomCodeRow: View {
    @Binding var enabled: Bool
    @Binding var mode: String   // "host" | "join"
    @Binding var code: String
    let fixedByEnv: Bool
    /// Seconds a generated host code stays usable from the launcher. The
    /// relay keeps the seat ~60s; 50 leaves margin for Play/startup, and
    /// every label/alert uses this one value so they cannot disagree.
    static let hostWindow: TimeInterval = 50
    /// Room codes are 6 ASCII letters A-Z only. Character.isLetter also
    /// admits non-ASCII letters (é, ß, CJK…), which the relay never
    /// issues and the backend would reject or mangle; digits likewise.
    static func cleanCode(_ raw: String) -> String {
        // Filter before uppercasing: "ß".uppercased() is "SS", which
        // would smuggle a non-ASCII letter in as two ASCII ones.
        String(raw.filter { ($0 >= "A" && $0 <= "Z") || ($0 >= "a" && $0 <= "z") }
            .uppercased().prefix(6))
    }
    static var savedEnabled: Bool { UserDefaults.standard.bool(forKey: "launcher.DM_LANYWHERE") }
    static var savedCode: String {
        if let env = getenv("DM_ROOM") { return cleanCode(String(cString: env)) }
        return cleanCode(UserDefaults.standard.string(forKey: "launcher.DM_ROOM") ?? "")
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
        let clean = cleanCode(code)
        UserDefaults.standard.set(clean, forKey: "launcher.DM_ROOM")
        guard enabled else { unsetenv("DM_ROOM"); unsetenv("DM_LANYWHERE_TOKEN"); return }
        // An incomplete join code or an ungenerated/expired host code must
        // not fall through to the backend with no DM_ROOM: that silently
        // creates a fresh room nobody has the code for. Leave DM_NETWORK
        // as model.apply() set it (lan/off) and say so in the log. Play
        // blocks earlier with an alert; this covers DM_LAUNCHER=0.
        let host = mode == "host" ? freshHostRoom() : nil
        guard (mode == "join" && clean.count == 6) || host != nil else {
            unsetenv("DM_ROOM"); unsetenv("DM_LANYWHERE_TOKEN")
            fputs("launcher: Online Room on but \(mode == "join" ? "join code is not 6 characters" : "no fresh host code"); not starting a room\n", stderr)
            return
        }
        setenv("DM_NETWORK", "lanywhere", 1)
        unsetenv("DM_LANYWHERE_TOKEN")
        if mode == "join" { setenv("DM_ROOM", clean, 1) }
        else if let host {
            setenv("DM_ROOM", host.code, 1); setenv("DM_LANYWHERE_TOKEN", String(host.token), 1)
        }
        fputs("launcher: DM_NETWORK=lanywhere mode=\(mode) DM_ROOM=\(getenv("DM_ROOM").map { String(cString: $0) } ?? "(host/create)")\n", stderr)
    }

    /// Host room pre-created from the launcher: server assigns the code on
    /// CREATE; we keep code+token and hand them to the backend, which RESUMEs
    /// the same seat (60s grace) when Play is pressed within hostWindow.
    static func freshHostRoom() -> (code: String, token: UInt32)? {
        let d = UserDefaults.standard
        guard let code = d.string(forKey: "launcher.DM_HOST_CODE"), code.count == 6, cleanCode(code) == code else { return nil }
        let token = UInt32(exactly: d.integer(forKey: "launcher.DM_HOST_TOKEN")) ?? 0
        let at = d.double(forKey: "launcher.DM_HOST_AT")
        guard token != 0, at > 0, Date().timeIntervalSince1970 - at < hostWindow else { return nil }
        return (code, token)
    }
    static func createHostRoom(completion: @escaping (String?) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            var result: String? = nil
            defer { DispatchQueue.main.async { completion(result) } }
            // One overall deadline for connect+send+ROOM: per-call 5s
            // timeouts alone let a trickling relay hold "Creating…" (and
            // a late success re-enable the room) for far longer.
            // getaddrinfo itself cannot be interrupted; the deadline is
            // re-checked as soon as it returns.
            let deadline = Date().addingTimeInterval(10)
            func remainingMs() -> Int32 {
                let ms = deadline.timeIntervalSinceNow * 1000
                return ms > 0 ? Int32(min(ms, 10_000)) : 0
            }
            let server = getenv("DM_LANYWHERE_SERVER").map { String(cString: $0) } ?? "129.38.114.182:11460"
            // Same host:port split as the backend (hle_net_backend.c:
            // last colon, port defaults to 11460), plus [IPv6]:port.
            // getaddrinfo below accepts hostnames and IPv6, not only
            // dotted IPv4.
            var host = server.trimmingCharacters(in: .whitespaces)
            var service = "11460"
            if host.hasPrefix("["), let closeBracket = host.firstIndex(of: "]") {
                let rest = host[host.index(after: closeBracket)...]
                if rest.hasPrefix(":"), rest.count > 1 { service = String(rest.dropFirst()) }
                else if !rest.isEmpty { return }
                host = String(host[host.index(after: host.startIndex)..<closeBracket])
            } else if host.filter({ $0 == ":" }).count == 1,
                      let colon = host.lastIndex(of: ":"), host.index(after: colon) < host.endIndex {
                // One colon: host:port. Several: a bare IPv6 address
                // (port needs [addr]:port) -- splitting its last
                // colon mangled it into a bogus host and service.
                service = String(host[host.index(after: colon)...])
                host = String(host[..<colon])
            }
            guard !host.isEmpty, UInt16(service) != nil else { return }
            var hints = addrinfo()
            hints.ai_family = AF_UNSPEC
            hints.ai_socktype = SOCK_STREAM
            hints.ai_protocol = IPPROTO_TCP
            hints.ai_flags = AI_NUMERICSERV
            // Numeric hosts (the default relay) never touch DNS.
            var numeric = in_addr()
            var numeric6 = in6_addr()
            if inet_pton(AF_INET, host, &numeric) == 1 || inet_pton(AF_INET6, host, &numeric6) == 1 {
                hints.ai_flags |= AI_NUMERICHOST
            }
            // getaddrinfo cannot be interrupted, and a hung resolver
            // wedged "Creating..." forever: run it aside and give up
            // after 5s (the blocked thread frees its result whenever
            // it eventually returns; completion still fires once).
            let box = RoomResolveBox()
            let resolved = DispatchSemaphore(value: 0)
            let hintsCopy = hints
            DispatchQueue.global(qos: .userInitiated).async {
                var h = hintsCopy
                box.code = getaddrinfo(host, service, &h, &box.res)
                resolved.signal()
            }
            let dnsWait = min(max(remainingMs(), 0), 5000)
            if resolved.wait(timeout: .now() + .milliseconds(Int(dnsWait))) != .success {
                // Timed out: do not touch box (the resolver thread
                // owns it); a waiter frees the result if it lands.
                DispatchQueue.global(qos: .utility).async {
                    resolved.wait()
                    if let late = box.res { freeaddrinfo(late) }
                }
                return
            }
            guard box.code == 0, let first = box.res else {
                if let failed = box.res { freeaddrinfo(failed) }
                return
            }
            defer { freeaddrinfo(first) }
            // Try IPv4 before IPv6 (stable within each family): a
            // blackholed AAAA first used to eat the whole deadline
            // before the working A record was attempted.
            var addresses: [UnsafeMutablePointer<addrinfo>] = []
            var walk: UnsafeMutablePointer<addrinfo>? = first
            while let ai = walk { addresses.append(ai); walk = ai.pointee.ai_next }
            func familyRank(_ ai: UnsafeMutablePointer<addrinfo>) -> Int {
                if ai.pointee.ai_family == AF_INET { return 0 }
                if ai.pointee.ai_family == AF_INET6 { return 1 }
                return 2
            }
            addresses = addresses.enumerated()
                .sorted { (familyRank($0.element), $0.offset) < (familyRank($1.element), $1.offset) }
                .map { $0.element }
            var fd: Int32 = -1
            var addressIndex = 0
            while fd < 0, addressIndex < addresses.count {
                let ai = addresses[addressIndex]
                addressIndex += 1
                guard remainingMs() > 0 else { return }
                // One address gets at most 2.5s while others remain,
                // so a silent first address cannot starve the rest;
                // the last address may use what is left.
                let connectMs = addressIndex < addresses.count
                    ? min(remainingMs(), 2500) : remainingMs()
                let s = socket(ai.pointee.ai_family, ai.pointee.ai_socktype, ai.pointee.ai_protocol)
                guard s >= 0 else { continue }
                // A relay RST must surface as a send/recv error, not
                // SIGPIPE killing the app (the backend sets this too).
                var one: Int32 = 1
                setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
                let secs = max(1, remainingMs() / 1000)
                var tv = timeval(tv_sec: Int(min(secs, 5)), tv_usec: 0)
                setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
                setsockopt(s, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
                _ = fcntl(s, F_SETFL, O_NONBLOCK)
                if connect(s, ai.pointee.ai_addr, ai.pointee.ai_addrlen) != 0 {
                    guard errno == EINPROGRESS else { close(s); continue }
                    var pfd = pollfd(fd: s, events: Int16(POLLOUT), revents: 0)
                    guard poll(&pfd, 1, connectMs) > 0 else { close(s); continue }
                    var err: Int32 = 0; var elen = socklen_t(MemoryLayout<Int32>.size)
                    guard getsockopt(s, SOL_SOCKET, SO_ERROR, &err, &elen) == 0, err == 0 else { close(s); continue }
                }
                _ = fcntl(s, F_SETFL, 0)
                fd = s
            }
            guard fd >= 0 else { return }
            defer { close(fd) }
            // CREATE frame: u16le len | 0x01 | u64le game=0 | nick[32] | feat=1
            var frame: [UInt8] = [42, 0, 0x01] + [UInt8](repeating: 0, count: 8)
            var nick = [UInt8](repeating: 0, count: 32)
            // Same nick the backend JOIN/CREATE uses (hle_net_backend.c
            // lw_nick): DM_LANYWHERE_NICK, else a non-numeric DM_USER
            // (a bare slot digit is not a name), else Banana.
            var name = getenv("DM_LANYWHERE_NICK").map { String(cString: $0) } ?? ""
            if name.isEmpty { name = getenv("DM_USER").map { String(cString: $0) } ?? "" }
            // Backend lw_nick rejects only a single ASCII digit byte;
            // Character.isNumber also rejects non-ASCII digits the
            // backend keeps, so CREATE and RESUME nicks differed.
            if name.isEmpty || (name.count == 1 && name.first! >= "0" && name.first! <= "9") { name = "Banana" }
            // Truncate by scalar, not grapheme: removeLast() drops a
            // whole ZWJ cluster, which could empty the nick entirely
            // when one cluster exceeds 31 bytes.
            var truncated = ""
            for scalar in name.unicodeScalars {
                if truncated.utf8.count + scalar.utf8.count > 31 { break }
                truncated.unicodeScalars.append(scalar)
            }
            name = truncated.isEmpty ? "Banana" : truncated
            for (i, b) in name.utf8.enumerated() { nick[i] = b }
            frame += nick + [1]
            var sent = 0
            while sent < frame.count {
                guard remainingMs() > 0 else { return }
                var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                guard poll(&pfd, 1, remainingMs()) > 0 else { return }
                let n = frame.withUnsafeBufferPointer { send(fd, $0.baseAddress! + sent, frame.count - sent, 0) }
                guard n > 0 else { return }
                sent += n
            }
            var buf = [UInt8](repeating: 0, count: 4096); var got = 0
            while got < 27 {
                guard remainingMs() > 0 else { return }
                var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                guard poll(&pfd, 1, remainingMs()) > 0 else { return }
                let n = recv(fd, &buf[got], buf.count - got, 0); guard n > 0 else { return }; got += n
                if got >= 3, buf[2] != 0x81 { return }   // not ROOM (ERROR etc.)
                if got >= 2, Int(buf[0]) | Int(buf[1]) << 8 < 25 { return }   // ROOM frame too short
            }
            // ROOM body at buf[3...]: code[6], index, ip u32le, token u32le
            let code = String(bytes: buf[3..<9], encoding: .ascii) ?? ""
            let token = UInt32(buf[14]) | UInt32(buf[15]) << 8 | UInt32(buf[16]) << 16 | UInt32(buf[17]) << 24
            guard code.count == 6, cleanCode(code) == code, token != 0 else { return }
            let d = UserDefaults.standard
            d.set(code, forKey: "launcher.DM_HOST_CODE"); d.set(Int(token), forKey: "launcher.DM_HOST_TOKEN")
            d.set(Date().timeIntervalSince1970, forKey: "launcher.DM_HOST_AT")
            result = code
        }
    }
    // Owned by LauncherView and bound in: the inline panel and the
    // Multiplayer sheet both show this row, and a code generated in one
    // must be the code the other shows (no per-instance copy to go stale).
    @Binding var hostCode: String?
    @Binding var creating: Bool
    @Binding var createFailed: Bool
    @Binding var hostExpired: Bool
    private let theme = LauncherTheme.current

    private func refreshHostCode() {
        if let fresh = RoomCodeRow.freshHostRoom() {
            if hostCode != fresh.code { hostCode = fresh.code; createFailed = false; hostExpired = false }
        } else if hostCode != nil {
            hostCode = nil; hostExpired = true
        }
    }

    private var subtitle: String {
        if fixedByEnv { return "Set by env.txt (DM_ROOM)" }
        if !enabled { return "Turn on to host or join" }
        if mode == "host" {
            if hostCode != nil { return "Share the code, then Play within \(Int(RoomCodeRow.hostWindow))s" }
            if hostExpired { return "Code expired — generate a new one" }
            return createFailed ? "Could not create room — try again" : "Generate a code and share it"
        }
        let entered = RoomCodeRow.cleanCode(code).count
        if entered == 6 { return "Ready — press Play" }
        return entered == 0 ? "Enter the host's 6-letter code" : "Enter all 6 characters (\(entered)/6)"
    }

    private func segment(_ title: String, _ value: String) -> some View {
        let selected = mode == value
        return Button { mode = value } label: {
            HStack(spacing: 6) {
                Image(systemName: value == "host" ? "person.badge.plus" : "arrow.right.circle")
                    .font(.system(size: 12, weight: .bold))
                Text(title).font(.system(size: 14, weight: .bold))
            }
            .foregroundStyle(selected && enabled ? (value == "host" ? Color(red: 0.02, green: 0.16, blue: 0.05) : Color.white)
                                      : Color.white.opacity(0.55))
            .frame(maxWidth: .infinity, minHeight: 44, maxHeight: 44)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(selected && enabled ? (value == "host"
                    ? LinearGradient(colors: [Color(red: 0.65, green: 1, blue: 0.55), theme.secondary],
                                     startPoint: .top, endPoint: .bottom)
                    : LinearGradient(colors: [theme.accent, theme.washTop],
                                     startPoint: .top, endPoint: .bottom))
                    : LinearGradient(colors: [Color.white.opacity(0.06), Color.white.opacity(0.06)],
                                     startPoint: .top, endPoint: .bottom)))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(selected ? Color.white.opacity(0.45) : Color.white.opacity(0.14), lineWidth: 1))
        }
        .buttonStyle(LauncherPressStyle())
        .disabled(fixedByEnv || !enabled)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Circle().fill(theme.secondary)
                            .frame(width: 8, height: 8)
                        Text("Online Room")
                            .font(.system(size: 15, weight: .semibold)).foregroundStyle(.white)
                            .lineLimit(1).fixedSize()
                        InfoButton(title: "Online Room",
                                   text: "Play over the internet: Host taps Generate Code and shares it; Join enters that 6-letter code here. Host presses Play within \(Int(RoomCodeRow.hostWindow)) seconds of generating. Then Y-Comm Link Trade with the same trade code.")
                    }
                    Text(subtitle)
                        .font(.system(size: 12)).foregroundStyle(.white.opacity(0.6)).lineLimit(1).minimumScaleFactor(0.8)
                }
                Spacer(minLength: 8)
                HStack(spacing: 5) {
                    Circle().fill(enabled ? Color.green : Color.white.opacity(0.3)).frame(width: 7, height: 7)
                    Text(enabled ? "ONLINE" : "OFF")
                        .font(.system(size: 10, weight: .bold)).tracking(1)
                        .foregroundStyle(enabled ? Color.green : Color.white.opacity(0.5))
                }
                Toggle("", isOn: $enabled).labelsHidden().disabled(fixedByEnv).tint(theme.secondary)
            }
            HStack(spacing: 8) {
                segment("Host", "host")
                segment("Join", "join")
            }
            .opacity(enabled ? 1 : 0.45)
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                if mode == "host" {
                    Button {
                        creating = true; createFailed = false; hostExpired = false
                        RoomCodeRow.createHostRoom { code in
                            creating = false
                            // Always record the result, even if the
                            // player switched to Join or turned the
                            // room off meanwhile: recording the code
                            // does not undo their mode/enabled choice,
                            // and dropping it left Play using a code
                            // the UI never showed ("Generate a code"
                            // subtitle over a live room). The expiry
                            // task below still retires it on time.
                            hostCode = code; createFailed = code == nil; hostExpired = false
                            // No auto-enable: Generate is disabled while
                            // the room is OFF, so reaching here means the
                            // player already turned it on themselves.
                        }
                    } label: {
                        HStack(spacing: 6) {
                            if creating { ProgressView().controlSize(.small).tint(.white) }
                            Text(creating ? "Creating…" : (hostCode == nil ? "Generate Code" : "New Code"))
                                .font(.system(size: 13, weight: .semibold)).lineLimit(1).minimumScaleFactor(0.85)
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 16).frame(maxWidth: .infinity, minHeight: 40, maxHeight: 40)
                        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(LinearGradient(colors: [theme.accent, theme.washTop], startPoint: .leading, endPoint: .trailing)))
                        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(theme.secondary.opacity(0.6), lineWidth: 1))
                    }
                    .buttonStyle(LauncherPressStyle())
                    // Disabled while OFF (like Host|Join and the code
                    // field): generating must not silently turn the
                    // room on. The subtitle says to turn it on first.
                    .disabled(fixedByEnv || creating || !enabled)
                    .opacity(fixedByEnv || creating || !enabled ? 0.5 : 1)
                } else {
                    TextField("CODE", text: $code,
                              prompt: Text("6-LETTER CODE").foregroundStyle(Color.white.opacity(0.35)))
                        .font(.system(size: 17, weight: .semibold, design: .monospaced))
                        .kerning(2)
                        .foregroundStyle(.white)
                        .textInputAutocapitalization(.characters).autocorrectionDisabled()
                        .multilineTextAlignment(.center).frame(maxWidth: .infinity, minHeight: 44, maxHeight: 44)
                        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.white.opacity(0.08)))
                        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(!enabled ? Color.white.opacity(0.12)
                                          : code.count == 6 ? theme.secondary.opacity(0.7)
                                          : code.isEmpty ? theme.accent.opacity(0.55) : Color.orange.opacity(0.8), lineWidth: 1))
                        .disabled(fixedByEnv || !enabled)
                        .opacity(enabled ? 1 : 0.45)
                        .onChange(of: code) { _, v in
                            let clean = RoomCodeRow.cleanCode(v)
                            if clean != v { code = clean }
                        }
                }
            }
            if mode == "host", let hostCode {
                HStack(spacing: 12) {
                    Text(hostCode)
                        .font(.system(size: 30, weight: .heavy, design: .monospaced))
                        .kerning(3).foregroundStyle(.white).lineLimit(1)
                        .textSelection(.enabled)
                    Spacer(minLength: 8)
                    Text("Play within \(Int(RoomCodeRow.hostWindow))s")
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
        // A shown host code must not outlive its window: clear it (with an
        // "expired" subtitle) instead of leaving a dead code shareable.
        .task(id: hostCode) {
            guard let shown = hostCode else { return }
            while RoomCodeRow.freshHostRoom()?.code == shown {
                try? await Task.sleep(for: .seconds(1))
                if Task.isCancelled { return }
            }
            if hostCode == shown { hostCode = nil; hostExpired = true }
        }
        .onAppear { refreshHostCode() }
        // Switching back to Host / turning the room back on re-reads
        // the saved room, so a code generated while on Join/OFF (or
        // in the other panel) is the code shown and used.
        .onChange(of: mode) { _, _ in refreshHostCode() }
        .onChange(of: enabled) { _, _ in refreshHostCode() }
    }
}

private var launcherPlayOverrides: (() -> Void)?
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
    @State private var showingCheats = false
    @State private var showingMultiplayer = false
    @State private var roomAlert: String? = nil
    @State private var hudChoice = SwordHUDRow.saved
    @State private var roomEnabled = RoomCodeRow.savedEnabled
    @State private var roomMode = RoomCodeRow.savedMode
    @State private var roomCode = RoomCodeRow.savedCode
    @State private var roomHostCode: String? = RoomCodeRow.freshHostRoom()?.code
    @State private var roomCreating = false
    @State private var roomCreateFailed = false
    @State private var roomHostExpired = false
    @State private var tab = "play"
    @State private var card = "multiplayer"
    @State private var heroGlow = false   // slow Zacian glow pulse (transform/opacity only)
    @State private var animationOn = LauncherAnimationRow.saved
    @State private var gifChoice = LauncherGIFRow.saved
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
        // Hero is a sibling BEHIND the GeometryReader, not inside it:
        // GeometryReader is sized to the safe area, and a child
        // .ignoresSafeArea() inside it was clipped back to that
        // safe-area frame by .clipped(), leaving the dark wash visible
        // as a frame at the screen edges (V19 screenshot). As a ZStack
        // sibling with ignoresSafeArea it truly covers the screen.
        ZStack {
            heroBackground
            GeometryReader { geometry in
                VStack(spacing: 0) {
                    topBar
                    if tab == "settings" {
                        settingsPane
                    } else if geometry.size.width >= geometry.size.height {
                        playLandscape(geometry.size.width)
                    } else {
                        playPortrait(geometry.size.width)
                    }
                }
            }
        }
        .background {
            LinearGradient(colors: [theme.washTop, theme.washBottom],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
                .ignoresSafeArea()
        }
        .tint(theme.accent)
        .preferredColorScheme(.dark)
        .sheet(isPresented: $showingMods) { ModManagerView() }
        .sheet(isPresented: $showingCheats) { CheatManagerView() }
        .sheet(isPresented: $showingMultiplayer) { multiplayerSheet }
        .alert("Online Room", isPresented: Binding(get: { roomAlert != nil }, set: { if !$0 { roomAlert = nil } })) { Button("OK", role: .cancel) {} } message: { Text(roomAlert ?? "") }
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
            // The readout lives on Settings (not Advanced, not Play):
            // updating @State every 2s anywhere else re-rendered the
            // whole launcher for a number nobody could see. Refresh
            // only while it is on screen, and only on a visible change.
            while !Task.isCancelled {
                if tab == "settings", !inAdvanced {
                    let now = os_proc_available_memory()
                    if now > memory + (1 << 20) || memory > now + (1 << 20) { memory = now }
                }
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
        // FPS overlay persists the moment it is toggled (not only on Play), on or off;
        // choose() stores it like Play does and an env-fixed value stays untouched
        .onChange(of: m.values["DM_SHOW_FPS"]) { _, v in
            if let v, let s = m.settings.first(where: { $0.env == "DM_SHOW_FPS" }) { m.choose(s, v) }
        }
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
    // else. For themed titles the bundled app icon (Sword: Zacian) is the
    // hero art. It is drawn aspect-fit at 96% of the short screen side, so
    // the whole square is always inside the safe area on every aspect —
    // never zoomed or cropped — anchored trailing in landscape and top in
    // portrait, feathered into the wash with a radial mask (no hard edge,
    // no blur/material/shadow, so no scroll lag). Panels and cards share
    // one glass treatment with hairline edges. The hero art breathes very
    // slowly: an accent glow behind it pulses while the art drifts a few
    // points and scales 1.5%. Only transforms and opacity animate (GPU
    // composited, no layout, no blur/shadow redraw), the background sits
    // outside the scroll content, and Reduce Motion keeps it still. The
    // 96% sizing leaves headroom, so the scale/drift can never crop the
    // art on any aspect.
    private func startHeroAnimation() {
        guard theme.heroArt, animationOn, !reduceMotion, !heroGlow else { return }
        withAnimation(.easeInOut(duration: 4).repeatForever(autoreverses: true)) {
            heroGlow = true
        }
    }

    private var heroBackground: some View {
        ZStack {
            LinearGradient(colors: [theme.washTop, theme.washBottom],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            if theme.heroArt {
                // Full-bleed animated GIF at full opacity on Play (dimmed
                // on Settings), targeted text scrims below.
                // NOT .frame(width: size.width, …): `size` is the
                // GeometryReader's safe-area size, so pinning the GIF to
                // it left black bars outside the safe area (left/right
                // in landscape, by the notch/home indicator). Flexible
                // frame + ignoresSafeArea on the GIF itself makes the
                // aspect-fill art cover the whole screen in both
                // orientations, clipped, with no bars.
                LauncherGIFBackground(animated: animationOn && !reduceMotion, choice: gifChoice)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .ignoresSafeArea()
                    .opacity(tab == "settings" ? 0.16 : 1)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                if tab != "settings" {
                    // Targeted scrims behind text only (top tabs + left
                    // title block); right/bottom GIF stays vivid. Full
                    // opacity with no scrim washed PLAY/SETTINGS/tagline
                    // out over the bright sky (V19 screenshot).
                    LinearGradient(colors: [.black.opacity(0.55), .clear],
                                   startPoint: .top, endPoint: .bottom)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .ignoresSafeArea()
                        .allowsHitTesting(false)
                    LinearGradient(colors: [.black.opacity(0.50), .black.opacity(0.18), .clear],
                                   startPoint: .leading, endPoint: .trailing)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .ignoresSafeArea()
                        .allowsHitTesting(false)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .ignoresSafeArea()
        .onAppear { startHeroAnimation() }
        .onChange(of: animationOn) { _, on in
            UserDefaults.standard.set(on, forKey: "launcher.DM_LAUNCHER_ANIMATION")
            if on { startHeroAnimation() }
            else { withAnimation(.easeInOut(duration: 0.3)) { heroGlow = false } }
        }
    }

    private var topBar: some View {
        HStack(alignment: .bottom, spacing: 20) {
            tabButton("PLAY", value: "play")
            tabButton("SETTINGS", value: "settings")
            Spacer(minLength: 8)
            HStack(spacing: 6) {
                Circle().fill(roomEnabled ? Color.green : theme.secondary).frame(width: 7, height: 7)
                Text(roomEnabled ? "ONLINE" : "TOUCH READY")
                    .font(.system(size: 10, weight: .bold)).tracking(1.5)
                    .foregroundStyle(.white.opacity(0.75)).lineLimit(1).minimumScaleFactor(0.7)
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .launcherGlass(radius: 14)
        }
        .padding(.horizontal, 24).padding(.top, 10).padding(.bottom, 6)
        .overlay(alignment: .bottom) {
            Rectangle().fill(LinearGradient(colors: [theme.secondary.opacity(0.7), theme.accent.opacity(0.25), .clear],
                                             startPoint: .leading, endPoint: .trailing))
                .frame(height: 1).padding(.horizontal, 24)
        }
    }

    private func tabButton(_ title: String, value: String) -> some View {
        let selected = tab == value
        return Button {
            if reduceMotion { tab = value }
            else { withAnimation(.snappy(duration: 0.24, extraBounce: 0)) { tab = value } }
        } label: {
            VStack(spacing: 5) {
                Text(title)
                    .font(.system(size: 19, weight: .heavy, design: .rounded)).italic().tracking(1)
                    .foregroundStyle(selected ? Color.white : Color.white.opacity(0.75))
                    .lineLimit(1).minimumScaleFactor(0.8)
                ZStack {
                    Capsule().fill(selected ? theme.secondary : Color.clear).frame(height: 3)
                    if selected {
                        Rectangle().fill(theme.secondary).frame(width: 7, height: 7)
                            .rotationEffect(.degrees(45)).offset(y: 2)
                    }
                }
            }
            .fixedSize(horizontal: true, vertical: false)
        }.buttonStyle(LauncherPressStyle())
    }

    private func heroTitle(compact: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: compact ? 6 : 8) {
            HStack(spacing: 10) {
                Rectangle().fill(LinearGradient(colors: [.clear, theme.secondary],
                                                startPoint: .leading, endPoint: .trailing))
                    .frame(width: 28, height: 2)
                Text(theme.tagline)
                    .font(.system(size: 11, weight: .bold)).tracking(2)
                    .foregroundStyle(Color(red: 0.70, green: 1, blue: 0.78)).lineLimit(1).minimumScaleFactor(0.65)
                Rectangle().fill(LinearGradient(colors: [theme.secondary, .clear],
                                                startPoint: .leading, endPoint: .trailing))
                    .frame(width: 28, height: 2)
            }
            Text((info("CFBundleDisplayName") as? String) ?? "Game")
                .font(.system(size: compact ? 40 : 46, weight: .heavy, design: .rounded)).italic()
                .foregroundStyle(LinearGradient(colors: [.white, .white, Color(red: 0.72, green: 0.97, blue: 1)],
                                                startPoint: .top, endPoint: .bottom))
                .lineLimit(1).minimumScaleFactor(0.55)
            HStack(spacing: 8) {
                Circle().fill(roomEnabled ? Color.green : Color.white.opacity(0.4))
                    .frame(width: 8, height: 8)
                Text(roomEnabled ? "ONLINE ROOM ON" : "READY")
                    .font(.system(size: 11, weight: .bold)).tracking(1)
                    .foregroundStyle(.white.opacity(0.85)).lineLimit(1).minimumScaleFactor(0.8)
                Text("•").foregroundStyle(.white.opacity(0.35))
                Text("Version \((info("CFBundleShortVersionString") as? String) ?? "1.0")" + (theme.subtitle.isEmpty ? "" : "  •  " + theme.subtitle))
                    .font(.system(size: 12)).foregroundStyle(.white.opacity(0.6)).lineLimit(1).minimumScaleFactor(0.75)
            }
            playButton(compact: compact).padding(.top, compact ? 4 : 8)
            if checking {
                Button("Play Without It") { check += 1; go("offline") }
                    .font(.system(size: 13, weight: .medium)).foregroundStyle(.white.opacity(0.7))
            }
        }
        // Legibility over the bright full-opacity GIF (no dark scrim).
        .shadow(color: .black.opacity(0.45), radius: 6, y: 2)
    }

    private var roomPanel: some View {
        RoomCodeRow(enabled: $roomEnabled, mode: $roomMode, code: $roomCode,
                    fixedByEnv: m.fixed.contains("DM_ROOM") || m.fixed.contains("DM_NETWORK"),
                    hostCode: $roomHostCode, creating: $roomCreating,
                    createFailed: $roomCreateFailed, hostExpired: $roomHostExpired)
            .padding(16)
            .launcherGlass(radius: 20)
    }

    /// Multiplayer card sheet, like Game Mods / Cheats: the same
    /// roomPanel (same bindings and env gating), so Host/Join,
    /// Generate Code, the code field and the toggle all live here;
    /// the home screen has no duplicate inline panel.
    private var multiplayerSheet: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    HStack(spacing: 12) {
                        Image(systemName: "person.2.fill")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(theme.accent)
                            .frame(width: 36, height: 36)
                            .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Multiplayer").font(.headline).foregroundStyle(.white)
                            Text("Battle and trade over the internet.")
                                .font(.footnote).foregroundStyle(.white.opacity(0.6))
                        }
                    }
                    roomPanel
                    Text("Host: Generate Code, share it, then press Play within \(Int(RoomCodeRow.hostWindow)) seconds. Join: enter the host's 6-letter code, then press Play. In-game, use Y-Comm Link Trade with the same trade code.")
                        .font(.footnote).foregroundStyle(.white.opacity(0.6))
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(20)
                .frame(maxWidth: 560)
                .frame(maxWidth: .infinity)
            }
            .background {
                LinearGradient(colors: [theme.washTop, theme.washBottom],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                    .ignoresSafeArea()
            }
            .navigationTitle("Multiplayer")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { showingMultiplayer = false }.fontWeight(.semibold)
                }
            }
        }
        .preferredColorScheme(.dark)
    }

    private func bottomCard(_ title: String, _ sub: String, _ icon: String, _ value: String, compact: Bool = false) -> some View {
        Button {
            card = value
            if value == "multiplayer" { openMultiplayer() }
            if value == "mods" { showingMods = true }
            if value == "cheats" { showingCheats = true }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(theme.accent)
                    .frame(width: 44, height: 44)
                    .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.white.opacity(0.08)))
                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.10), lineWidth: 1))
                VStack(alignment: .leading, spacing: 2) {
                    Text(title.uppercased())
                        .font(.system(size: 14, weight: .heavy, design: .rounded)).tracking(0.5)
                        .foregroundStyle(.white).lineLimit(1).minimumScaleFactor(0.7)
                    Text(sub)
                        .font(.system(size: 11)).foregroundStyle(.white.opacity(0.62))
                        .lineLimit(1).minimumScaleFactor(0.75)
                }
                Spacer(minLength: 4)
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .bold)).foregroundStyle(.white.opacity(0.45))
            }
            .frame(maxWidth: .infinity, minHeight: compact ? 68 : 76, alignment: .leading)
            .padding(.horizontal, 12).padding(.vertical, 10)
            .launcherGlass(radius: 16)
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(card == value ? theme.secondary.opacity(0.7) : Color.clear, lineWidth: 1.5))
        }.buttonStyle(LauncherPressStyle())
        .accessibilityLabel(title)
    }

    // Two cards side by side, stacked when the width would truncate them
    // (small portrait phones, narrow split view).
    @ViewBuilder private func bottomCards(width: CGFloat, compact: Bool = true) -> some View {
        // Three cards (Sword adds Cheats) need ~560pt side by side or the
        // titles truncate; below that they stack and the page scrolls.
        if width < 560 {
            VStack(spacing: 12) {
                bottomCard("Multiplayer", "Battle · Trade", "person.2.fill", "multiplayer", compact: compact)
                bottomCard("Game Mods", "Skins · More", "puzzlepiece.extension.fill", "mods", compact: compact)
                if SwordCheats.isSword {
                    bottomCard("Cheats", "Money · Items", "wand.and.stars", "cheats", compact: compact)
                }
            }
        } else {
            HStack(spacing: 12) {
                bottomCard("Multiplayer", "Battle · Trade", "person.2.fill", "multiplayer", compact: compact)
                bottomCard("Game Mods", "Skins · More", "puzzlepiece.extension.fill", "mods", compact: compact)
                if SwordCheats.isSword {
                    bottomCard("Cheats", "Money · Items", "wand.and.stars", "cheats", compact: compact)
                }
            }
        }
    }

    private func playLandscape(_ width: CGFloat) -> some View {
        // Scrollable so short landscape heights (incl. host-code row) can
        // never crop the title/cards off-screen; compact sizing fits a
        // typical phone landscape height without scrolling. Below 700pt
        // wide (small phones in landscape, split view) the hero and room
        // panel stack full-width: side by side the room row (Host|Join +
        // Generate Code) does not fit its share and overflows. Content is
        // capped and centred so iPad landscape does not stretch the cards.
        ScrollView {
            VStack(spacing: 12) {
                // No inline Online Room panel on the home screen: the
                // Multiplayer card sheet is the only room entry (same
                // shared room state/bindings), so home stays clean.
                heroTitle(compact: true).frame(maxWidth: .infinity, alignment: .leading)
                bottomCards(width: width)
            }
            .padding(.horizontal, 24).padding(.top, 4).padding(.bottom, 12)
            .frame(maxWidth: 1128)
            .frame(maxWidth: .infinity)
        }
    }

    /// Multiplayer card: open its sheet only. Opening must not
    /// force-enable the Online Room — the toggle inside the sheet
    /// is the player's explicit choice, and Play
    /// with the room on but no code blocks with an alert.
    private func openMultiplayer() {
        showingMultiplayer = true
    }

    private func playPortrait(_ width: CGFloat) -> some View {
        // Capped and centred like Settings (760pt) so iPad portrait does
        // not stretch the room panel/cards edge to edge.
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                heroTitle()
                bottomCards(width: width, compact: false)
            }
            .padding(.horizontal, 20).padding(.vertical, 16)
            .frame(maxWidth: 800)
            .frame(maxWidth: .infinity)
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
                        if theme.heroArt {
                            LauncherAnimationRow(on: $animationOn)
                            LauncherGIFRow(choice: $gifChoice)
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
                .frame(maxWidth: 760)
                .padding(.horizontal, 20).padding(.vertical, 16)
                .frame(maxWidth: .infinity)
            }
        }
    }

    private var advancedPage: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Button(action: closeAdvanced) {
                    Label("Back", systemImage: "chevron.left")
                }
                .accessibilityLabel("Back to game settings")
                Text("ADVANCED").font(.system(size: 18, weight: .heavy, design: .rounded)).italic().tracking(1).lineLimit(1)
                Spacer(minLength: 8)
            }
            .padding(.horizontal, 20).padding(.vertical, 12)
            .foregroundStyle(.white)
            ScrollView {
                AdvancedSettingsContent(m: m)
                    .frame(maxWidth: 760)
                    .frame(maxWidth: .infinity)
            }
        }
    }

    @ViewBuilder func playButton(compact: Bool = false) -> some View {
        Button(action: start) {
            HStack(spacing: 12) {
                Image(systemName: "play.fill")
                    .font(.system(size: 20, weight: .heavy)).foregroundStyle(.white)
                Text(checking ? "CHECKING…" : "PLAY")
                    .font(.system(size: compact ? 26 : 30, weight: .heavy, design: .rounded)).italic().tracking(3)
                    .foregroundStyle(.white).lineLimit(1).minimumScaleFactor(0.8)
                Spacer(minLength: 8)
                ZStack {
                    Circle().strokeBorder(theme.secondary, lineWidth: 2).frame(width: 38, height: 38)
                    Circle().fill(Color.black.opacity(0.35)).frame(width: 34, height: 34)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 15, weight: .heavy)).foregroundStyle(theme.secondary)
                }
            }
            .padding(.horizontal, 20)
            .frame(maxWidth: 320, minHeight: compact ? 58 : 64, maxHeight: compact ? 58 : 64)
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(LinearGradient(
                colors: [Color(red: 0.02, green: 0.55, blue: 0.85), theme.accent, Color(red: 0.02, green: 0.35, blue: 0.30)],
                startPoint: .topLeading, endPoint: .bottomTrailing)))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(LinearGradient(colors: [Color(red: 0.65, green: 1, blue: 0.55), theme.secondary],
                                             startPoint: .top, endPoint: .bottom), lineWidth: 2))
        }.buttonStyle(LauncherPressStyle()).disabled(checking).opacity(checking ? 0.7 : 1)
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
        let roomFixed = m.fixed.contains("DM_ROOM") || m.fixed.contains("DM_NETWORK")
        if roomEnabled && !roomFixed {
            // Clear checking on the way out: "Play Without It" reaches
            // here with a cloud check still in flight, and its late
            // completion is dropped by the check counter — without this
            // PLAY stayed wedged in CHECKING for the session.
            if roomMode == "join" && RoomCodeRow.cleanCode(roomCode).count != 6 {
                checking = false; check += 1
                roomAlert = "Enter the host's 6-letter code, or turn Online Room off."; return
            }
            if roomMode == "host" && RoomCodeRow.freshHostRoom() == nil {
                checking = false; check += 1
                roomAlert = "Generate a code first, then press Play within \(Int(RoomCodeRow.hostWindow)) seconds — or turn Online Room off."; return
            }
        }
        let hud = hudChoice, hudFixed = m.fixed.contains("DM_HUD")
        let enabled = roomEnabled, mode = roomMode, code = roomCode
        // model.apply() in dmShowLauncher setenvs DM_NETWORK (lan/off) after this;
        // re-apply these overrides there so lanywhere/HUD/user choices win.
        launcherPlayOverrides = {
            SwordHUDRow.apply(choice: hud, fixedByEnv: hudFixed)
            migrateCustomCheatNames()
            SwordCheats.apply()
            RoomCodeRow.apply(enabled: enabled, mode: mode, code: code, fixedByEnv: roomFixed)
            AccountUsers.applyToEnv()
        }
        launcherPlayOverrides?()
        if let choice { setenv("DM_SAVE_SYNC_CHOICE", choice, 1); fputs("launcher: DM_SAVE_SYNC_CHOICE=\(choice)\n", stderr) }
        play()
    }

}

/// Custom cheats imported before the name fix can carry names the
/// engine cannot store (over 127 UTF-8 bytes, containing []{}, or
/// colliding with a built-in/another custom): the written file and
/// .enabled list then disagree with the saved names and toggles
/// silently stop matching. Migrate the saved names once, here,
/// before apply() writes them (the Cheats sheet is not the only
/// path to Play). IDs and enabled state are preserved.
private func migrateCustomCheatNames() {
    var custom = SwordCheats.customCheats
    guard !custom.isEmpty else { return }
    var taken = Set(SwordCheats.catalogue.map { $0.name.lowercased() })
    var changed = false
    for i in custom.indices {
        var name = custom[i].name.filter { !"[]{}".contains($0) && $0 != "\u{FEFF}" }
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty { name = "Imported cheat" }
        name = SwordCheats.truncateName(name, maxBytes: SwordCheats.maxNameBytes)
        if name.isEmpty { name = "Imported cheat" }
        var suffix = 2
        var unique = name
        while taken.contains(unique.lowercased()) {
            let tail = " (\(suffix))"
            unique = SwordCheats.truncateName(name, maxBytes: SwordCheats.maxNameBytes - tail.utf8.count) + tail
            suffix += 1
        }
        taken.insert(unique.lowercased())
        if unique != custom[i].name { custom[i].name = unique; changed = true }
    }
    if changed { SwordCheats.customCheats = custom }
}

/// Saved choices that live outside launcher.json (HUD, cheats, Online
/// Room, account), applied after model.apply() so the room's DM_NETWORK
/// wins over the model's lan/off. Used at Play (via launcherPlayOverrides)
/// and on every no-launcher start, so DM_LAUNCHER=0 does not skip them.
private func applySavedOverrides(hudFixed: Bool, roomFixed: Bool) {
    SwordHUDRow.apply(choice: SwordHUDRow.saved, fixedByEnv: hudFixed)
    migrateCustomCheatNames()
    SwordCheats.apply()
    RoomCodeRow.apply(enabled: RoomCodeRow.savedEnabled, mode: RoomCodeRow.savedMode,
                      code: RoomCodeRow.savedCode, fixedByEnv: roomFixed)
    AccountUsers.applyToEnv()
    LanPlay.finish()   // saved DM_NETWORK=lan still starts discovery
}

// Shows the launcher over the root view controller and calls done once the settings are in the environment; false (done is not called) when there is no launcher
@_cdecl("dm_show_launcher")
public func dmShowLauncher(_ viewController: UnsafeMutableRawPointer, _ done: @convention(c) () -> Void) -> Bool {
    // a game of several programs (main.m): the running program's settings, in its dm/p<N>
    let dir = getenv("DM_APP_DM").map { URL(fileURLWithPath: String(cString: $0)) } ?? Bundle.main.resourceURL?.appendingPathComponent("dm")
    guard let url = dir?.appendingPathComponent("launcher.json"), let data = try? Data(contentsOf: url),
          let file = try? JSONDecoder().decode(SettingsFile.self, from: data), !file.settings.isEmpty else {
        // No settings list to apply, but the saved HUD/cheats/room/account
        // choices still apply; env-set values stay fixed.
        fputs("[RED] launcher: dm/launcher.json cannot be read; starting the game\n", stderr)
        applySavedOverrides(hudFixed: getenv("DM_HUD") != nil,
                            roomFixed: getenv("DM_ROOM") != nil || getenv("DM_NETWORK") != nil)
        return false
    }
    let model = LauncherModel(file.settings)
    gameMenuModel = model   // the in-game menu shows and saves the same choices (GameMenu.swift)
    // getenv, not ProcessInfo.environment: main.m setenvs DM_LAUNCHER=0
    // (env.txt, multi-program restart) after that snapshot was taken.
    if getenv("DM_LAUNCHER").map({ String(cString: $0) }) == "0" {
        fputs("launcher: off (DM_LAUNCHER=0)\n", stderr)
        model.apply(persist: false)
        applySavedOverrides(hudFixed: model.fixed.contains("DM_HUD"),
                            roomFixed: model.fixed.contains("DM_ROOM") || model.fixed.contains("DM_NETWORK"))
        return false
    }
    let parent = Unmanaged<UIViewController>.fromOpaque(viewController).takeUnretainedValue()
    var host: UIViewController?
    let view = LauncherView(m: model) {
        guard let h = host else { return }
        model.apply()
        launcherPlayOverrides?(); launcherPlayOverrides = nil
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
