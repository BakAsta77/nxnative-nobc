// The in-game menu: GameMenu.swift builds it, and the gamepad's menu button opens it (DmGamepad.m). It holds the controller layout and the launcher
// settings the running game takes at once (front_ios.m dm_setting_live); the other settings stay on the settings screen before the game starts.
#pragma once
#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif
void *dm_game_menu(void);   // GameMenu.swift: a retained UIMenu, rebuilt each time it opens
void front_screenshot_take(void);   // front_ios.m: clean async screenshot of the next presented frame → Photos (fallback: DM_ALBUM_DIR / Documents/album)
void front_quit_game(void);   // front_ios.m: confirm, ask the game to flush its save (exit request), flush cloud saves, then graceful shutdown
bool dm_pad_tap(void);   // DmGamepad.m: Tap mode (no controls, every touch to the game)
bool dm_pad_tap_offered(void);   // Tap only in handheld mode
void dm_pad_tap_set(bool on);   // releases every touch first, and is saved for the next start
bool dm_touch_edit_offered(void);   // DmGamepad.m: touch controls are current and shown (not Tap, no controller connected, not hidden by keyboard use)
void dm_touch_edit_begin(void);   // Edit touch controls: drag, resize, fade, stick mode, reset; Done saves
bool dm_pad_custom_offered(void);   // touch controls are active (not in Tap, no controller connected, not hidden by keyboard use)
bool dm_pad_swap_face(void);   // A/B and X/Y swapped on the touch diamond
void dm_pad_swap_face_set(bool on);
bool dm_pad_control_shown(int control);   // 0 = left stick, 1 = D-pad, 2 = right stick, 3 = L3 / R3
void dm_pad_control_set(int control, bool on);
int dm_pad_scale(void);   // 80, 100 or 120 (percent)
void dm_pad_scale_set(int pct);
int dm_pad_opacity(void);   // 25, 50, 75 or 100 (percent)
void dm_pad_opacity_set(int pct);
bool dm_pad_custom_changed(void);   // any touch customization differs from default
void dm_pad_custom_reset(void);   // restores all touch customizations to defaults
void dm_gamepad_touch_feedback(bool on);   // DM_TOUCH_HAPTICS
// Sword custom touch HUD (DmSwordHUDGlue.m, DM_HUD=sword, Sword title only): an external touch
// source OR'd into DmGamepad.m's publish() beside the classic touch gamepad, keyboard and shake,
// so dm_input_set keeps one writer. Buttons are DM_BTN_* bits (dm_input.h); axes -32767..32767, up positive.
void dm_touch_hud_set(unsigned long long buttons, int lx, int ly, int rx, int ry);
void dm_touch_hud_clear(void);
void dm_gamepad_hud_mode(bool on);   // classic controls hidden, classic gear kept centred (the HUD gear touch falls through to it); the HUD hides/releases with the classic controls via the notification below
#define DM_TOUCH_CONTROLS_HIDDEN_NOTIFICATION "DmTouchControlsHidden"   // userInfo: @"hidden" (controller/keyboard/Tap), @"release" (reset/inactive: release held HUD inputs)
#define DM_TOUCH_EDIT_NOTIFICATION "DmTouchEditBegin"   // Edit Touch Controls picked while the Sword HUD is up: the HUD opens its own drag/pinch editor (DmSwordHUDGlue.m)
// Cheats (hle_cheats.c, dm.h): the loaded cheat file's rows, toggled live in the in-game menu (GameMenu.swift)
int dm_cheats_found(void);
int dm_cheats_ncheats(void);
const char *dm_cheat_name_at(int i);
const char *dm_cheat_why_at(int i);   // disabled reason, "" when plain
int dm_cheat_kind_at(int i);          // 0 plain (click toggles), 1 master (always on), 2 disabled, 3 label
int dm_cheat_flags_at(int i);         // DM_CHEAT_* (dm.h): pair off half 16, section markers 2/4, once 32
int dm_cheat_on_at(int i);
void dm_cheat_toggle(int i);          // flips live and rewrites <build>.enabled
int dm_cheats_master(void);
void dm_cheats_master_set(int on);
bool dm_setting_live(const char *env, const char *value);   // front_ios.m: value NULL asks whether the running game takes env at once; otherwise applies it
#ifdef __cplusplus
}
#endif
