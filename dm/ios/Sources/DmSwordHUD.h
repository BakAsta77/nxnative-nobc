// DmSwordHUD.h — custom Pokémon Sword touch HUD (draft, 2026-12-23)
// Original code written to Banana's approved mockup. Not yet integrated:
// see INTEGRATION.md. Sword-only; do not reuse for other titles as-is.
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
    DmSwordHUDButtonGear,   // in-game menu / layout switch (host-handled)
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
// Labels are configurable: e.g. Y is "Whistle" in Sword (bike is +).
@property (nonatomic, copy) NSString *labelY;      // default @"Whistle"
@property (nonatomic) BOOL showMapParty;           // default NO (macros)
@property (nonatomic) BOOL showDpad;               // default YES (menus)
- (void)releaseAllInputs; // layout switch / background / controller connect
@end

NS_ASSUME_NONNULL_END
