// DmSwordHUDGlue.h — Sword custom HUD hookup for front_ios.m (2026-12-23)
// front_ios.m is not in the mod-menu source zip, so this glue keeps the
// remaining front_ios.m change to a few lines: ask dm_sword_hud_enabled(),
// attach with a delegate that forwards to the existing touch->HID path,
// hide/release with the classic overlay (controller, background, layout).
#import <UIKit/UIKit.h>
#import "DmSwordHUD.h"

NS_ASSUME_NONNULL_BEGIN

/// YES only for Sword (DMGameTitleID 0100ABF008968000) with DM_HUD=sword.
/// DM_HUD comes from Documents/env.txt, or the launcher's Touch HUD row
/// (persisted as launcher.DM_HUD, applied by Launcher.swift / main.m).
BOOL dm_sword_hud_enabled(void);

/// Create the HUD filling `parent` (above the game view, below menus).
/// Returns nil when dm_sword_hud_enabled() is NO. Caller owns hiding it
/// with the classic overlay and calling releaseAllInputs on switch.
DmSwordHUDView *_Nullable dm_sword_hud_attach(UIView *parent,
                                              id<DmSwordHUDDelegate> delegate);

/// Shared delegate forwarding HUD buttons/sticks into DmGamepad.m's publish()
/// path (dm_touch_hud_set, DmGameMenu.h): DM_BTN_* bits (dm_input.h), axes
/// scaled to +-32767, up positive. Gear/Map/Party are no-ops here: the gear
/// touch falls through to the classic menu button (DmSwordHUD.m hitTest),
/// Map/Party macros stay off (showMapParty defaults NO).
id<DmSwordHUDDelegate> dm_sword_hud_delegate(void);

NS_ASSUME_NONNULL_END
