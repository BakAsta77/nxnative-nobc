// DmSwordHUD.h — custom Pokémon Sword touch HUD (2026-12-23)
// Original code written to Banana's approved mockup. Sword-only; do not
// reuse for other titles as-is. Controls are letter-only (no text labels)
// and individually draggable: gear menu -> Edit Touch Controls, drag or
// pinch each button/stick, Reset restores defaults, Done saves. Positions
// persist in NSUserDefaults (DmSwordHUDLayout.v1). The gear itself stays
// fixed top-centre: it is a window onto DmGamepad.m's classic menu button.
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, DmSwordHUDButton) {
    DmSwordHUDButtonA, DmSwordHUDButtonB, DmSwordHUDButtonX, DmSwordHUDButtonY,
    DmSwordHUDButtonL, DmSwordHUDButtonR, DmSwordHUDButtonZL, DmSwordHUDButtonZR,
    DmSwordHUDButtonMinus, DmSwordHUDButtonPlus,
    DmSwordHUDButtonDpadUp, DmSwordHUDButtonDpadDown,
    DmSwordHUDButtonDpadLeft, DmSwordHUDButtonDpadRight,
    DmSwordHUDButtonMap,    // macro, off unless delegate implements it
    DmSwordHUDButtonParty,  // macro, off unless delegate implements it
    DmSwordHUDButtonGear,   // in-game menu (host-handled, fixed position)
};

@protocol DmSwordHUDDelegate <NSObject>
// Forward to the existing touch->HID path in front_ios.m.
- (void)swordHUD:(UIView *)hud button:(DmSwordHUDButton)button pressed:(BOOL)pressed;
// L stick, x/y in [-1, 1], y up positive (flip at HID boundary if needed).
- (void)swordHUD:(UIView *)hud leftStickX:(float)x y:(float)y;
// R stick swipe on empty right-side area; called with (0,0) on release.
- (void)swordHUD:(UIView *)hud rightStickX:(float)x y:(float)y;
@end

@interface DmSwordHUDView : UIView
@property (nonatomic, weak, nullable) id<DmSwordHUDDelegate> delegate;
@property (nonatomic) BOOL showMapParty;           // default NO (macros)
@property (nonatomic) BOOL showDpad;               // default YES (menus)
// front_ios.m frames this view to DmLayout.controls and sets this when that
// rect is separated from the picture (portrait / iPad / Duo fold): control
// diameters are then capped by the controls rect's width (as DmGamepad.m's
// separated unit is) and the gear centre aligns with the classic menu
// button's centre in that rect, instead of scaling with the full height.
@property (nonatomic) BOOL separatedControls;
@property (nonatomic, readonly) BOOL editing;
- (void)beginEditing;   // drag/pinch controls; game gets no input meanwhile
- (void)endEditing;     // save layout and leave edit mode
- (void)cancelEditing;  // restore snapshot, leave edit mode
- (void)resetLayout;    // built-in positions/sizes, saved layout cleared
- (void)releaseAllInputs; // layout switch / background / controller connect
@end

NS_ASSUME_NONNULL_END
