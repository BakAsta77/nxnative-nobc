// DmSwordHUDGlue.m — see DmSwordHUDGlue.h. ARC (project.yml CLANG_ENABLE_OBJC_ARC=YES).
#import "DmSwordHUDGlue.h"
#import "DmGameMenu.h"   // dm_touch_hud_set / dm_gamepad_hud_mode / hidden notification
#include "dm_input.h"     // DM_BTN_* (same header DmGamepad.m uses)
#include <dispatch/dispatch.h>   // dispatch_once
#include <math.h>
#include <stdio.h>       // fprintf
#include <stdlib.h>
#include <string.h>

BOOL dm_sword_hud_enabled(void) {
    NSString *title = [NSBundle.mainBundle objectForInfoDictionaryKey:@"DMGameTitleID"];
    if (![title isKindOfClass:NSString.class] ||
        [title caseInsensitiveCompare:@"0100ABF008968000"] != NSOrderedSame) return NO;
    const char *hud = getenv("DM_HUD");
    return hud && strcmp(hud, "sword") == 0;
}

@interface DmSwordHUDDelegateImpl : NSObject <DmSwordHUDDelegate>
@property (nonatomic, weak) DmSwordHUDView *hud;
@end
@implementation DmSwordHUDDelegateImpl {
    unsigned long long _buttons;
    int _lx, _ly, _rx, _ry;
}
- (void)push { dm_touch_hud_set(_buttons, _lx, _ly, _rx, _ry); }
- (void)swordHUD:(UIView *)hud button:(DmSwordHUDButton)button pressed:(BOOL)pressed {
    unsigned long long bit = 0;
    switch (button) {
        case DmSwordHUDButtonA: bit = DM_BTN_A; break;
        case DmSwordHUDButtonB: bit = DM_BTN_B; break;
        case DmSwordHUDButtonX: bit = DM_BTN_X; break;
        case DmSwordHUDButtonY: bit = DM_BTN_Y; break;
        case DmSwordHUDButtonL: bit = DM_BTN_L; break;
        case DmSwordHUDButtonR: bit = DM_BTN_R; break;
        case DmSwordHUDButtonZL: bit = DM_BTN_ZL; break;
        case DmSwordHUDButtonZR: bit = DM_BTN_ZR; break;
        case DmSwordHUDButtonMinus: bit = DM_BTN_MINUS; break;
        case DmSwordHUDButtonPlus: bit = DM_BTN_PLUS; break;
        case DmSwordHUDButtonDpadUp: bit = DM_BTN_UP; break;
        case DmSwordHUDButtonDpadDown: bit = DM_BTN_DOWN; break;
        case DmSwordHUDButtonDpadLeft: bit = DM_BTN_LEFT; break;
        case DmSwordHUDButtonDpadRight: bit = DM_BTN_RIGHT; break;
        case DmSwordHUDButtonMap:
        case DmSwordHUDButtonParty:
        case DmSwordHUDButtonGear: return;   // macros off; gear falls through to the classic menu button
    }
    if (pressed) _buttons |= bit; else _buttons &= ~bit;
    [self push];
}
static int axis(float v) { if (!isfinite(v)) v = 0; return (int)lrintf(MAX(-1, MIN(1, v)) * 32767); }
- (void)swordHUD:(UIView *)hud leftStickX:(float)x y:(float)y { _lx = axis(x); _ly = axis(y); [self push]; }
- (void)swordHUD:(UIView *)hud rightStickX:(float)x y:(float)y { _rx = axis(x); _ry = axis(y); [self push]; }
- (void)controlsHidden:(NSNotification *)note {
    // Controller connected / keyboard hid the classic controls / Tap / reset (DmGamepad.m):
    // release everything so nothing sticks, and hide with the classic controls.
    if ([note.userInfo[@"release"] boolValue] || [note.userInfo[@"hidden"] boolValue])
        [self.hud releaseAllInputs];
    if ([note.userInfo[@"hidden"] boolValue]) [self.hud cancelEditing];
    _buttons = 0; _lx = _ly = _rx = _ry = 0; [self push];
    self.hud.hidden = [note.userInfo[@"hidden"] boolValue];
}
- (void)editBegin:(NSNotification *)note {
    (void)note;   // gear menu -> Edit Touch Controls while the Sword HUD is up
    if (self.hud.hidden) return;   // Tap/controller: no editor over hidden controls
    [self.hud beginEditing];
}
@end

id<DmSwordHUDDelegate> dm_sword_hud_delegate(void) {
    static DmSwordHUDDelegateImpl *impl;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ impl = [DmSwordHUDDelegateImpl new]; });
    return impl;
}

DmSwordHUDView *dm_sword_hud_attach(UIView *parent, id<DmSwordHUDDelegate> delegate) {
    if (!parent || !dm_sword_hud_enabled()) return nil;
    // Starts filling the parent; front_ios.m then frames it to
    // DmLayout.controls on every layout (the lower rect when separated).
    DmSwordHUDView *hud = [[DmSwordHUDView alloc] initWithFrame:parent.bounds];
    hud.delegate = delegate;
    hud.autoresizingMask = UIViewAutoresizingNone;
    hud.backgroundColor = UIColor.clearColor;
    hud.opaque = NO;
    [parent addSubview:hud];
    if ([delegate isKindOfClass:DmSwordHUDDelegateImpl.class]) {
        DmSwordHUDDelegateImpl *impl = (DmSwordHUDDelegateImpl *)delegate;
        [impl.hud removeFromSuperview];
        impl.hud = hud;
        [NSNotificationCenter.defaultCenter removeObserver:impl];
        [NSNotificationCenter.defaultCenter addObserver:impl selector:@selector(controlsHidden:)
            name:@DM_TOUCH_CONTROLS_HIDDEN_NOTIFICATION object:nil];
        [NSNotificationCenter.defaultCenter addObserver:impl selector:@selector(editBegin:)
            name:@DM_TOUCH_EDIT_NOTIFICATION object:nil];
    }
    hud.hidden = dm_pad_tap();   // saved Tap mode: the HUD must not show over it, even if the pad posts before this attach
    dm_gamepad_hud_mode(true);   // classic controls off, classic gear centred under the HUD gear; posts the current hidden state
    fprintf(stderr, "hud: Sword custom touch HUD on (DM_HUD=sword)\n");
    return hud;
}
