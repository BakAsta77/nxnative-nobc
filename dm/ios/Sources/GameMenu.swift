// The in-game menu, opened by the gamepad's menu button (DmGamepad.m): the controller layout, then the settings-screen settings the running game takes at once
// (front_ios.m dm_setting_live), grouped as on the settings screen but without its headings, one row each, so the menu stays short over the game (its text size is fixed: front_ios.m
// startGame). A pick is saved as Play saves it (LauncherModel.choose), so the settings screen shows it at the next start; a setting an env file fixes is shown, not changed. Settings
// that need the next start (language, pipelines, the frame rate and so on), and ranges without live support, stay on the settings screen, which the menu's title points to.
import UIKit

var gameMenuModel: LauncherModel?   // the settings screen's model (Launcher.swift); nil in an app without one: the menu has the layout only

// Front ends supply DM_GAME_MENU_TEXT in this order. Keep each position stable for older front ends.
enum GameMenuText: Int, CaseIterable {
    case moreSettings, controllerLayout, tap, fixedSetting, screenshot, touchControls, editTouchControls, quitGame, cheats

    var english: String {
        switch self {
        case .moreSettings: return "More settings on the start screen"
        case .controllerLayout: return "Controller layout"
        case .tap: return "Tap"
        case .fixedSetting: return "Set in env.txt"
        case .screenshot: return "Take Screenshot"
        case .touchControls: return "Touch controls"
        case .editTouchControls: return "Edit Touch Controls"
        case .quitGame: return "Quit Game"
        case .cheats: return "Cheats"
        }
    }

    static func line(_ label: GameMenuText, in payload: String?) -> String {
        let lines = (payload ?? "").replacingOccurrences(of: "\\n", with: "\n").components(separatedBy: "\n")
        guard label.rawValue < lines.count else { return label.english }
        let text = lines[label.rawValue].trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? label.english : text
    }

    var text: String { Self.line(self, in: getenv("DM_GAME_MENU_TEXT").flatMap { String(validatingCString: $0) }) }
}

@_cdecl("dm_game_menu")
public func dmGameMenu() -> UnsafeMutableRawPointer {
    let title = gameMenuModel != nil ? GameMenuText.moreSettings.text : ""
    let menu = UIMenu(title: title, children: [UIDeferredMenuElement.uncached { done in done(gameMenuItems()) }])   // built each time it opens, so it shows the current choices
    return Unmanaged.passRetained(menu).toOpaque()
}

private func gameMenuItems() -> [UIMenuElement] {
    var controls: [UIMenuElement] = []
    if dm_pad_tap_offered() {
        let tapOn = dm_pad_tap()
        controls.append(UIAction(title: GameMenuText.tap.text, image: UIImage(systemName: "hand.tap"), state: tapOn ? .on : .off) { _ in dm_pad_tap_set(!tapOn) })
    }
    if dm_pad_custom_offered() { controls.append(touchControlsMenu()) }
    if dm_touch_edit_offered() {   // touch controls on screen: move, resize and fade the controls (DmGamepad.m)
        controls.append(UIAction(title: GameMenuText.editTouchControls.text, image: UIImage(systemName: "hand.draw")) { _ in dm_touch_edit_begin() })
    }
    var items: [UIMenuElement] = []
    var placed = false
    if let m = gameMenuModel {
        for section in m.sections {
            var rows: [UIMenuElement] = section == "Controls" ? controls : []
            if section == "Controls" { placed = true }
            for s in m.rows(in: section) where dm_setting_live(s.env, nil) {
                if s.kind == "choice" || s.kind == "toggle" {
                    rows.append(gameMenuRow(m, s))
                } else if let range = gameMenuRange(m, s) {
                    rows.append(range)
                }
            }
            if !rows.isEmpty { items.append(UIMenu(options: .displayInline, children: rows)) }
        }
    }
    if !placed && !controls.isEmpty { items.insert(UIMenu(options: .displayInline, children: controls), at: 0) }
    if PrewarmUpload.available {
        let upload = UIAction(title: PrewarmUpload.label, state: PrewarmUpload.enabled ? .on : .off) { _ in
            PrewarmUpload.setEnabled(!PrewarmUpload.enabled)
        }
        upload.subtitle = PrewarmUpload.detail
        items.append(UIMenu(options: .displayInline, children: [upload]))
    }
    // First, above the layout and the settings: it is the one mid-game action a player reaches for often
    let shot = UIAction(title: GameMenuText.screenshot.text, image: UIImage(systemName: "camera")) { _ in front_screenshot_take() }
    items.insert(UIMenu(options: .displayInline, children: [shot]), at: 0)
    // Cheats live, right under the screenshot: toggles apply to the running game at once (hle_cheats.c), no relaunch.
    // Sword always shows it (Play writes its cheat file first); other games only when a cheat file is loaded.
    if SwordCheats.isSword || dm_cheats_found() != 0 {
        items.insert(UIMenu(options: .displayInline, children: [cheatsMenu()]), at: 1)
    }
    // Last, away from the everyday rows: confirms first, then the game is asked to flush its save before the app closes (front_ios.m)
    let quit = UIAction(title: GameMenuText.quitGame.text, image: UIImage(systemName: "power"), attributes: .destructive) { _ in front_quit_game() }
    quit.subtitle = "Save in-game first"
    items.append(UIMenu(options: .displayInline, children: [quit]))
    return items
}

/// The Cheats submenu: the engine's loaded rows (catalogue + imported .txt cheats), toggled live.
/// A toggle also updates the launcher's saved state, so the next Play does not undo it.
private func cheatsMenu() -> UIMenu {
    let masterOn = dm_cheats_master() != 0
    var rows: [UIMenuElement] = []
    let master = UIAction(title: "Cheats On", image: UIImage(systemName: "sparkles"),
                          state: masterOn ? .on : .off) { _ in dm_cheats_master_set(masterOn ? 0 : 1) }
    master.subtitle = masterOn ? "Tap a cheat to switch it live" : "All cheats paused"
    rows.append(master)
    var onCount = 0
    var cheatRows: [UIMenuElement] = []
    for i in 0..<max(0, Int(dm_cheats_ncheats())) {
        let flags = dm_cheat_flags_at(Int32(i))
        if flags & (16 | 2 | 4) != 0 { continue }   // off half of a pair, section markers: no row of their own
        let name = String(cString: dm_cheat_name_at(Int32(i)))
        let kind = dm_cheat_kind_at(Int32(i))
        let on = kind == 1 || (kind == 0 && dm_cheat_on_at(Int32(i)) != 0)
        if on && kind == 0 { onCount += 1 }
        let why = String(cString: dm_cheat_why_at(Int32(i)))
        let detail = SwordCheats.catalogue.first { $0.name == name }?.detail
        // if/else, not a ternary chain: Swift does not propagate the String? context into a
        // nested ternary, so String branches vs the String? detail fail to type-check.
        let subtitle: String?
        if kind == 1 {
            subtitle = "Master code, always on"
        } else if !why.isEmpty {
            subtitle = why.trimmingCharacters(in: .whitespaces)
        } else if flags & 32 != 0 {
            subtitle = "Apply once"
        } else {
            subtitle = detail
        }
        if kind == 0 {
            let index = Int32(i)
            let action = UIAction(title: name, state: on ? .on : .off) { _ in
                dm_cheat_toggle(index)
                // Mirror every plain row, not only the tapped one: in
                // safe mode turning a cheat on also restores all saved
                // toggles in the engine (and a pair's other half flips),
                // and mirroring only this row left the launcher's saved
                // state disagreeing with the engine, so the next Play
                // rewrote <build>.enabled and undid the restore. One
                // batch: row-by-row mirroring re-decoded/re-encoded the
                // whole custom-cheat JSON per row on the main thread.
                var states: [(name: String, on: Bool)] = []
                for j in 0..<max(0, Int(dm_cheats_ncheats())) {
                    if dm_cheat_flags_at(Int32(j)) & (16 | 2 | 4) != 0 { continue }
                    if dm_cheat_kind_at(Int32(j)) != 0 { continue }
                    states.append((name: String(cString: dm_cheat_name_at(Int32(j))),
                                   on: dm_cheat_on_at(Int32(j)) != 0))
                }
                SwordCheats.noteEngineToggles(states)
            }
            action.subtitle = subtitle
            cheatRows.append(action)
        } else {
            let action = UIAction(title: name, attributes: .disabled, state: on ? .on : .off) { _ in }
            action.subtitle = subtitle
            cheatRows.append(action)
        }
    }
    if cheatRows.isEmpty {
        let none = UIAction(title: "No cheats loaded", attributes: .disabled) { _ in }
        none.subtitle = "Import a .txt in the launcher Cheats card"
        cheatRows.append(none)
    }
    rows.append(UIMenu(options: .displayInline, children: cheatRows))
    let subtitle = !masterOn ? "Off" : onCount == 0 ? "None on" : "\(onCount) on"
    return UIMenu(title: GameMenuText.cheats.text, subtitle: subtitle,
                  image: UIImage(systemName: "sparkles"), children: rows)
}

/// A setting row's SF Symbol (LauncherRow.swift Symbols), nil for the drawn ones the menu cannot use.
private func menuIcon(_ env: String) -> UIImage? {
    guard let name = Symbols.rows[env], Symbols.drawn[name] == nil else { return nil }
    return UIImage(systemName: name)
}

private func touchControlsMenu() -> UIMenu {
    let curScale = dm_pad_scale()
    let scales = [80, 100, 120].map { pct in
        UIAction(title: "\(pct)%", state: curScale == pct ? .on : .off) { _ in dm_pad_scale_set(Int32(pct)) }
    }
    let size = UIMenu(title: "Size", options: .singleSelection, children: scales)
    let curOpacity = dm_pad_opacity()
    let opacities = [25, 50, 75, 100].map { pct in
        UIAction(title: "\(pct)%", state: curOpacity == pct ? .on : .off) { _ in dm_pad_opacity_set(Int32(pct)) }
    }
    let opacity = UIMenu(title: "Opacity", options: .singleSelection, children: opacities)
    let swapOn = dm_pad_swap_face()
    let swap = UIAction(title: "Swap A/B and X/Y", state: swapOn ? .on : .off) { _ in dm_pad_swap_face_set(!swapOn) }
    let toggles = [(Int32(0), "Left stick"), (Int32(1), "D-pad"), (Int32(2), "Right stick"), (Int32(3), "L3 / R3")].map { id, title in
        let on = dm_pad_control_shown(id)
        return UIAction(title: title, state: on ? .on : .off) { _ in dm_pad_control_set(id, !on) }
    }
    var groups: [UIMenuElement] = [
        UIMenu(options: .displayInline, children: [size, opacity]),
        UIMenu(options: .displayInline, children: [swap] + toggles)
    ]
    if dm_pad_custom_changed() {
        groups.append(UIMenu(options: .displayInline, children: [
            UIAction(title: "Reset", attributes: .destructive) { _ in dm_pad_custom_reset() }
        ]))
    }
    return UIMenu(title: GameMenuText.touchControls.text, image: UIImage(systemName: "gamecontroller"), children: groups)
}

private func gameMenuRow(_ m: LauncherModel, _ s: Setting) -> UIMenuElement {
    let now = m.values[s.env] ?? s.def, fixed = m.fixed.contains(s.env)
    let attributes: UIMenuElement.Attributes = fixed ? .disabled : []
    func pick(_ v: String) { m.choose(s, v); _ = dm_setting_live(s.env, v) }
    if s.kind == "toggle" {
        let a = UIAction(title: s.label, image: menuIcon(s.env), attributes: attributes, state: now == s.onValue ? .on : .off) { _ in pick(now == s.onValue ? s.offValue : s.onValue) }
        if fixed { a.subtitle = GameMenuText.fixedSetting.text }
        return a
    }
    let options = offeredOptions(s, current: now)
    let current = options.first { $0[0] == now }?[1] ?? now
    let actions = options.map { o in UIAction(title: o[1], attributes: attributes, state: o[0] == now ? .on : .off) { _ in pick(o[0]) } }
    return UIMenu(title: s.label, subtitle: fixed ? "\(current) · \(GameMenuText.fixedSetting.text)" : nil, image: menuIcon(s.env), options: .singleSelection, children: actions)
}

private func gameMenuRange(_ m: LauncherModel, _ s: Setting) -> UIMenuElement? {
    guard let spec = s.rangeSpec else { return nil }
    let now = m.values[s.env] ?? s.def
    if m.fixed.contains(s.env) {
        let label = s.validRangeValue(now).map { m.rangeLabel(s, $0) } ?? now
        let action = UIAction(title: s.label, image: menuIcon(s.env), attributes: .disabled) { _ in }
        action.subtitle = "\(label) · \(GameMenuText.fixedSetting.text)"
        return action
    }
    let span = (spec.bounds.upperBound - spec.bounds.lowerBound) / spec.step
    guard span.isFinite, let steps = Int(exactly: span.rounded()), (1...100).contains(steps) else { return nil }
    let actions = (0...steps).map { i in
        let raw = min(spec.bounds.upperBound, spec.bounds.lowerBound + Double(i) * spec.step)
        let n = abs(raw) < 1e-9 ? 0.0 : raw
        let value = String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), n)
        let selected = abs((Double(now) ?? .nan) - n) < 1e-6
        return UIAction(title: m.rangeLabel(s, n), state: selected ? .on : .off) { _ in
            m.choose(s, value)
            _ = dm_setting_live(s.env, value)
        }
    }
    return UIMenu(title: s.label, image: menuIcon(s.env), options: .singleSelection, children: actions)
}
