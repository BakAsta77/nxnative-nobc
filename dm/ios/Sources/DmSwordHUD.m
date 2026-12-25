// DmSwordHUD.m — plain UIKit/CoreGraphics, no assets.
// Geometry: centre fractions of the safe area, diameter as a fraction of
// safe-area height. Defaults are spread so no two controls overlap on a
// landscape phone (the first layout packed ZL/L/R/ZR, -/gear/+ and the
// face diamond into each other). Every control except the fixed gear can
// be dragged/pinched in edit mode; layout persists per name as "x,y,scale".
#import "DmSwordHUD.h"
#include <math.h>
#include <stdint.h>   // uintptr_t (touch identity keys)
#include <stdio.h>
#include <stdlib.h>   // getenv (DM_TOUCH_HAPTICS, DM_SAVED_CHOICES)
#include <string.h>   // strcmp

int front_web_touch(void);   // web_apple.m: an offline HTML page is shown (front_ios.m front_web_attach)
int dm_pad_scale(void);      // DmGamepad.m: classic controls size, 80/100/120 (percent); the gear matches its menu button

static NSString *const kLayoutKey = @"DmSwordHUDLayout.v1";
static NSString *const kStick = @"Stick";
static NSString *const kSizeKey = @"DmSwordHUDSize.v1";       // global scale 0.6-1.6
static NSString *const kOpacityKey = @"DmSwordHUDOpacity.v1"; // 0.25-1.0
static NSString *const kFloatingKey = @"DmSwordHUDFloating.v1";

typedef struct { DmSwordHUDButton button; const char *name; CGFloat x, y, d; } DmHUDDef;
// button -1 = joystick. Letter-only glyphs, no text labels.
static const DmHUDDef kDefs[] = {
    {DmSwordHUDButtonA, "A", 0.928, 0.700, 0.26},
    {DmSwordHUDButtonX, "X", 0.838, 0.555, 0.155},
    {DmSwordHUDButtonY, "Y", 0.752, 0.700, 0.155},
    {DmSwordHUDButtonB, "B", 0.838, 0.845, 0.155},
    {DmSwordHUDButtonMinus, "Minus", 0.420, 0.065, 0.095},
    {DmSwordHUDButtonGear, "Gear", 0.500, 0.065, 0.095},
    {DmSwordHUDButtonPlus, "Plus", 0.580, 0.065, 0.095},
    {DmSwordHUDButtonZL, "ZL", 0.725, 0.065, 0.095},
    {DmSwordHUDButtonL, "L", 0.805, 0.065, 0.095},
    {DmSwordHUDButtonR, "R", 0.885, 0.065, 0.095},
    {DmSwordHUDButtonZR, "ZR", 0.960, 0.065, 0.095},
    {DmSwordHUDButtonMap, "Map", 0.062, 0.130, 0.15},
    {DmSwordHUDButtonParty, "Party", 0.155, 0.130, 0.15},
    {DmSwordHUDButtonDpadUp, "DpadUp", 0.228, 0.515, 0.09},
    {DmSwordHUDButtonDpadDown, "DpadDown", 0.228, 0.665, 0.09},
    {DmSwordHUDButtonDpadLeft, "DpadLeft", 0.183, 0.590, 0.09},
    {DmSwordHUDButtonDpadRight, "DpadRight", 0.273, 0.590, 0.09},
    {(DmSwordHUDButton)-1, "Stick", 0.105, 0.760, 0.34},
};
static const NSUInteger kDefCount = sizeof(kDefs) / sizeof(kDefs[0]);

@interface DmSwordHUDView ()
@property (nonatomic) NSMutableDictionary<NSString *, NSMutableArray<NSNumber *> *> *pos; // name -> [x, y, scale]
@property (nonatomic) NSMutableDictionary<NSNumber *, NSNumber *> *touchButton; // touch ptr -> button
@property (nonatomic) UITouch *stickTouch;
@property (nonatomic) UITouch *cameraTouch;
@property (nonatomic) CGPoint cameraStart;
@property (nonatomic) CGPoint knobOffset;
@property (nonatomic) NSMutableSet<NSNumber *> *pressed;
@property (nonatomic) BOOL editing;
@property (nonatomic) NSString *dragName;
@property (nonatomic) NSString *selectedName; // tapped control: Size slider resizes ONLY this one
@property (nonatomic) UILabel *editTitle;
@property (nonatomic) UITouch *dragTouch;
@property (nonatomic) CGPoint dragGrab; // centre - touch point
@property (nonatomic) UIView *editBar;
@property (nonatomic) UIScrollView *editScroll;
@property (nonatomic) UIStackView *editCol;
@property (nonatomic) UIStackView *editBody;
@property (nonatomic) UIStackView *editSliders; // side by side wide, stacked narrow (layoutSubviews)
@property (nonatomic) UIStackView *editFoot;    // stick segment + buttons, ditto
@property (nonatomic) UIButton *editCollapse;
@property (nonatomic) UIPinchGestureRecognizer *pinch;
@property (nonatomic) NSString *pinchName;
@property (nonatomic) CGFloat pinchFrom;
@property (nonatomic) CGFloat hudScale;
@property (nonatomic) CGFloat hudOpacity;
@property (nonatomic) BOOL floatingStick;
@property (nonatomic) NSDictionary *editSnapshot;
@property (nonatomic) UISlider *sizeSlider;
@property (nonatomic) UISlider *opacitySlider;
@property (nonatomic) UILabel *sizeValue;
@property (nonatomic) UILabel *opacityValue;
@property (nonatomic) UISegmentedControl *stickSeg;
@property (nonatomic) NSArray<NSNumber *> *stickHome;
@property (nonatomic) UIImpactFeedbackGenerator *touchFeedback; // press-edge haptic, mirrors DmGamepad classic HUD
@property (nonatomic) BOOL ignoreSaved; // DM_SAVED_CHOICES=0: defaults for this run, saved HUD choices left alone (as DmGamepad.m)
@property (nonatomic) NSTimer *padWatch; // polls dm_pad_scale: the classic Size setting resizes the gear, nothing invalidated this view
@property (nonatomic) int lastPadScale;
- (void)syncEditControls;
- (NSDictionary *)posSnapshot;
- (void)cancelEditing;
- (void)endEditing;
- (void)resetLayout;
@end

@implementation DmSwordHUDView

- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        _showDpad = YES;
        const char *savedChoices = getenv("DM_SAVED_CHOICES");
        _ignoreSaved = savedChoices && !strcmp(savedChoices, "0");
        NSUserDefaults *ud0 = NSUserDefaults.standardUserDefaults;
        _hudScale = !_ignoreSaved && [ud0 objectForKey:kSizeKey] ? MIN(MAX([ud0 doubleForKey:kSizeKey], 0.6), 1.6) : 1.0;
        _hudOpacity = !_ignoreSaved && [ud0 objectForKey:kOpacityKey] ? MIN(MAX([ud0 doubleForKey:kOpacityKey], 0.25), 1.0) : 1.0;
        _floatingStick = !_ignoreSaved && [ud0 boolForKey:kFloatingKey];
        _touchButton = [NSMutableDictionary dictionary];
        _touchFeedback = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
        [_touchFeedback prepare];
        _pressed = [NSMutableSet set];
        _pos = [NSMutableDictionary dictionary];
        [self loadLayout];
        self.backgroundColor = UIColor.clearColor;
        self.opaque = NO;
        self.multipleTouchEnabled = YES;
        self.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        _pinch = [[UIPinchGestureRecognizer alloc] initWithTarget:self action:@selector(editPinch:)];
        _pinch.enabled = NO;
        // Holding a control with one finger and pinching with the other
        // must resize it, not cancel the drag touch out from under it.
        _pinch.cancelsTouchesInView = NO;
        _pinch.delaysTouchesEnded = NO;
        [self addGestureRecognizer:_pinch];
        _lastPadScale = dm_pad_scale();
    }
    return self;
}

- (void)didMoveToWindow {
    [super didMoveToWindow];
    [self.padWatch invalidate];
    self.padWatch = nil;
    if (!self.window) return;
    self.lastPadScale = dm_pad_scale();
    // The classic pad Size (80/100/120) is changed from the in-game
    // menu over this HUD; hit-testing reads dm_pad_scale() live but
    // the drawn gear kept the old size until some other redraw.
    // Poll cheaply while on screen and redraw only on a change
    // (NSUserDefaults notification misses DM_SAVED_CHOICES=0 runs,
    // where the size is not persisted).
    __weak DmSwordHUDView *w = self;
    self.padWatch = [NSTimer scheduledTimerWithTimeInterval:0.25 repeats:YES block:^(NSTimer *t) {
        int scale = dm_pad_scale();
        if (scale != w.lastPadScale) {
            w.lastPadScale = scale;
            [w setNeedsLayout];
            [w setNeedsDisplay];
        }
    }];
}

#pragma mark - Layout storage

- (void)loadLayout {
    [self.pos removeAllObjects];
    for (NSUInteger i = 0; i < kDefCount; i++)
        self.pos[@(kDefs[i].name)] = [NSMutableArray arrayWithArray:@[@(kDefs[i].x), @(kDefs[i].y), @1.0]];
    NSDictionary *saved = self.ignoreSaved ? nil : [NSUserDefaults.standardUserDefaults dictionaryForKey:kLayoutKey];
    for (NSString *name in saved) {
        if (!self.pos[name] || [name isEqualToString:@"Gear"]) continue; // gear stays fixed
        double x, y, s;
        NSString *v = saved[name];
        if (![v isKindOfClass:NSString.class] ||
            sscanf(v.UTF8String, "%lf,%lf,%lf", &x, &y, &s) != 3 ||
            !isfinite(x) || !isfinite(y) || !isfinite(s)) continue;
        if (x < 0 || x > 1 || y < 0 || y > 1) continue;
        self.pos[name] = [NSMutableArray arrayWithArray:@[@(x), @(y), @(MIN(MAX(s, 0.6), 1.6))]];
    }
}
- (void)saveLayout {
    if (self.ignoreSaved) return;   // this run's layout only; the saved one stays as it was
    NSMutableDictionary *out = [NSMutableDictionary dictionary];
    for (NSUInteger i = 0; i < kDefCount; i++) {
        NSString *name = @(kDefs[i].name);
        // A floating stick held right now has displaced pos[Stick]; its home is what persists.
        NSArray<NSNumber *> *p = [name isEqualToString:kStick] && self.stickHome ? self.stickHome : self.pos[name];
        if (fabs(p[0].doubleValue - kDefs[i].x) > 1e-4 ||
            fabs(p[1].doubleValue - kDefs[i].y) > 1e-4 ||
            fabs(p[2].doubleValue - 1) > 1e-3)
            out[name] = [NSString stringWithFormat:@"%.4f,%.4f,%.3f",
                         p[0].doubleValue, p[1].doubleValue, p[2].doubleValue];
    }
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    if (out.count) [ud setObject:out forKey:kLayoutKey];
    else [ud removeObjectForKey:kLayoutKey];
    // Defaults are stored as absence, so Reset (which removes the keys) stays reset
    // instead of Done re-persisting explicit 1.0/1.0/NO values over it.
    if (fabs(self.hudScale - 1) > 1e-3) [ud setDouble:self.hudScale forKey:kSizeKey];
    else [ud removeObjectForKey:kSizeKey];
    if (fabs(self.hudOpacity - 1) > 1e-3) [ud setDouble:self.hudOpacity forKey:kOpacityKey];
    else [ud removeObjectForKey:kOpacityKey];
    if (self.floatingStick) [ud setBool:YES forKey:kFloatingKey];
    else [ud removeObjectForKey:kFloatingKey];
}
- (void)resetLayout {
    [self releaseAllInputs];   // a held floating stick must not restore its old home over the reset; also drops any drag/pinch touch
    if (!self.ignoreSaved) {
        NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
        [ud removeObjectForKey:kLayoutKey]; [ud removeObjectForKey:kSizeKey];
        [ud removeObjectForKey:kOpacityKey]; [ud removeObjectForKey:kFloatingKey];
    }
    self.hudScale = 1.0; self.hudOpacity = 1.0; self.floatingStick = NO;
    [self loadLayout];
    self.dragName = nil; self.selectedName = nil;
    // Reset persists at once and becomes the new Cancel snapshot: Cancel after Reset
    // used to resurrect the pre-reset layout from the edit snapshot.
    if (self.editing)
        self.editSnapshot = @{@"scale": @1.0, @"opacity": @1.0, @"floating": @NO, @"layout": @{}, @"pos": [self posSnapshot]};
    [self syncEditControls];
    [self setNeedsDisplay];
}

- (BOOL)visible:(NSString *)name {
    if ([name isEqualToString:@"Map"] || [name isEqualToString:@"Party"]) return self.showMapParty;
    if ([name hasPrefix:@"Dpad"]) return self.showDpad;
    return YES;
}
- (const DmHUDDef *)defForName:(NSString *)name {
    for (NSUInteger i = 0; i < kDefCount; i++)
        if ([name isEqualToString:@(kDefs[i].name)]) return &kDefs[i];
    return NULL;
}
- (CGRect)safeRect {
    UIEdgeInsets i = self.safeAreaInsets;
    return CGRectMake(i.left, i.top,
                      MAX(self.bounds.size.width - i.left - i.right, 1),
                      MAX(self.bounds.size.height - i.top - i.bottom, 1));
}
- (void)setSeparatedControls:(BOOL)separated {
    if (_separatedControls == separated) return;
    _separatedControls = separated;
    [self releaseAllInputs];   // geometry changes under any held finger
    [self setNeedsLayout];
    [self setNeedsDisplay];
}
- (CGRect)rectForName:(NSString *)name in:(CGRect)safe {
    const DmHUDDef *def = [self defForName:name];
    NSArray<NSNumber *> *p = self.pos[name];
    if ([name isEqualToString:@"Gear"]) {
        // The gear is a window onto DmGamepad.m's classic menu button
        // (hitTest lets its circle fall through), so its centre and
        // radius are that button's, in every layout: defaultMenuCenter
        // (safe mid-x, 22 units down, at least 14 separated) and
        // menuHitRadius MAX(15u*1.6, 22), with u the classic unit
        // (separated: min(safe height/430, safe width/700) capped 1.3;
        // overlay: bounds height/430 capped 1.3; both scaled by the
        // classic pad size, not hudScale). Sized from the safe height
        // and hudScale instead, the gear outgrew the classic hit
        // circle at hudScale 1.6 / pad 80, on iPad landscape and TV
        // portrait (ref uncapped, centre offset): its outer ring fell
        // through onto nothing, the hidden classic -/+ pills, or the
        // offline web page. Now the drawn circle is the hit circle.
        CGFloat base = self.separatedControls
            ? MIN(MIN(safe.size.height / 430.0, safe.size.width / 700.0), 1.3)
            : MIN(self.bounds.size.height / 430.0, 1.3);
        CGFloat u = base * (dm_pad_scale() / 100.0);
        CGFloat hitR = MAX(15 * u * 1.6, 22);
        CGPoint c = CGPointMake(CGRectGetMidX(safe),
                                CGRectGetMinY(safe) + MAX(22 * u, self.separatedControls ? 14 : 0));
        // Narrow portrait: the 22pt floor overlaps the visible
        // Sword -/+ circles, and hitTest lets the whole gear circle
        // fall through to the classic menu, so tapping the inner
        // edge of -/+ opened the menu instead. Cap the drawn/hit
        // radius clear of -/+ (the classic button underneath keeps
        // its own radius; this HUD simply claims the overlap ring
        // for -/+ picking). 12pt floor keeps the gear tappable.
        for (NSString *side in @[@"Minus", @"Plus"]) {
            CGRect r = [self rectForName:side in:safe];
            CGFloat allowed = hypot(c.x - CGRectGetMidX(r), c.y - CGRectGetMidY(r))
                              - r.size.width / 2 - 2;
            hitR = MIN(hitR, MAX(allowed, 12));
        }
        return CGRectMake(c.x - hitR, c.y - hitR, hitR * 2, hitR * 2);
    }
    // Separated (this view is DmLayout.controls, below the picture): cap the
    // diameter reference by width as DmGamepad.m's separated unit does
    // (min(height/430, width/700)), or portrait controls balloon with the
    // controls rect's height and spill off its sides. Overlay is unchanged.
    CGFloat ref = safe.size.height;
    if (self.separatedControls) ref = MIN(ref, safe.size.width * 430.0 / 700.0);
    CGFloat d = def->d * p[2].doubleValue * self.hudScale * ref;
    CGPoint c = CGPointMake(safe.origin.x + p[0].doubleValue * safe.size.width,
                            safe.origin.y + p[1].doubleValue * safe.size.height);
    // Keep the whole circle inside the safe rect: the stored fractions are
    // one layout for every orientation, so a centre that fits landscape
    // can clip in separated/portrait (the big A at x 0.928 hung ~1% of
    // the width off the right edge there), and a scale-up can push any
    // edge control out. Dragging already clamps this way; drawing and
    // picking share this rect, so they stay in agreement. A control
    // wider than the safe rect is centred instead.
    CGFloat mx = MIN(d / 2, safe.size.width / 2), my = MIN(d / 2, safe.size.height / 2);
    c.x = MIN(MAX(c.x, CGRectGetMinX(safe) + mx), CGRectGetMaxX(safe) - mx);
    c.y = MIN(MAX(c.y, CGRectGetMinY(safe) + my), CGRectGetMaxY(safe) - my);
    return CGRectMake(c.x - d / 2, c.y - d / 2, d, d);
}

// Nearest control whose circle (plus a little slop) contains the point,
// judged by absolute distance to its centre: among overlapping controls
// (a custom layout, the big A beside X/Y/B) the one whose centre the
// finger is nearest wins, where a distance/radius ratio let a big
// neighbour steal a touch that landed on a small button. Gear is never
// picked: its touch falls through to the classic menu button (hitTest),
// in edit mode too.
- (NSString *)pickAt:(CGPoint)point includeStick:(BOOL)stick {
    CGRect safe = self.safeRect;
    NSString *best = nil;
    CGFloat bestDist = CGFLOAT_MAX;
    for (NSUInteger i = 0; i < kDefCount; i++) {
        NSString *name = @(kDefs[i].name);
        if (![self visible:name] || [name isEqualToString:@"Gear"]) continue;
        if (!stick && [name isEqualToString:kStick]) continue;
        CGRect r = [self rectForName:name in:safe];
        CGFloat radius = r.size.width / 2;
        // Capped hit regions in play: cap the radius at half the distance
        // to the nearest other visible centre (custom layouts included),
        // then add slop below -- so the capped cores do not overlap, but
        // the slop rings can, and the nearest-centre test below is what
        // finally disambiguates a point two regions both contain. In edit
        // mode use the full circle instead: the cap shrank the joystick
        // (D-pad neighbour) so its visible edge could not be grabbed to
        // drag it.
        for (NSUInteger j = 0; !self.editing && j < kDefCount; j++) {
            if (j == i) continue;
            NSString *other = @(kDefs[j].name);
            if (![self visible:other] || [other isEqualToString:@"Gear"]) continue;
            if (!stick && [other isEqualToString:kStick]) continue;
            CGRect or_ = [self rectForName:other in:safe];
            CGFloat half = hypot(CGRectGetMidX(r) - CGRectGetMidX(or_),
                                 CGRectGetMidY(r) - CGRectGetMidY(or_)) / 2;
            if (half > 0) radius = MIN(radius, half);
        }
        CGFloat slop = MIN(14, radius * 0.4);
        CGFloat dist = hypot(point.x - CGRectGetMidX(r), point.y - CGRectGetMidY(r));
        if (dist <= radius + slop && dist < bestDist) {
            bestDist = dist;
            best = name;
        }
    }
    return best;
}

#pragma mark - Drawing

- (void)drawGlassCircle:(CGRect)r pressed:(BOOL)pressed ctx:(CGContextRef)ctx {
    CGFloat op = self.hudOpacity;
    CGContextSaveGState(ctx);
    CGContextSetShadowWithColor(ctx, CGSizeMake(0, 3), 8,
                                [UIColor.blackColor colorWithAlphaComponent:0.45 * op].CGColor);
    CGContextAddEllipseInRect(ctx, r); CGContextClip(ctx);
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGFloat locs[] = {0, 0.55, 1};
    NSArray *cols = @[(id)[UIColor colorWithRed:0.55 green:0.75 blue:1.0 alpha:(pressed ? 0.80 : 0.34) * op].CGColor,
                      (id)[UIColor colorWithRed:0.10 green:0.22 blue:0.45 alpha:(pressed ? 0.85 : 0.42) * op].CGColor,
                      (id)[UIColor colorWithRed:0.03 green:0.07 blue:0.18 alpha:(pressed ? 0.90 : 0.52) * op].CGColor];
    CGGradientRef grad = CGGradientCreateWithColors(cs, (__bridge CFArrayRef)cols, locs);
    CGContextDrawLinearGradient(ctx, grad, CGPointMake(CGRectGetMidX(r), CGRectGetMinY(r)),
                                CGPointMake(CGRectGetMidX(r), CGRectGetMaxY(r)), 0);
    CGGradientRelease(grad); CGColorSpaceRelease(cs);
    // top gloss highlight
    [[UIColor.whiteColor colorWithAlphaComponent:(pressed ? 0.65 : 0.34) * op] setFill];
    CGContextFillEllipseInRect(ctx, CGRectMake(r.origin.x + r.size.width * 0.16,
                                               r.origin.y + r.size.height * 0.07,
                                               r.size.width * 0.68, r.size.height * 0.34));
    CGContextRestoreGState(ctx);
    [[UIColor colorWithRed:0.65 green:0.85 blue:1.0 alpha:(pressed ? 1.0 : 0.85) * op] setStroke];
    CGContextSetLineWidth(ctx, MAX(1.5, r.size.width * (pressed ? 0.040 : 0.022)));
    CGContextStrokeEllipseInRect(ctx, CGRectInset(r, 1, 1));
    [[UIColor.whiteColor colorWithAlphaComponent:0.35 * op] setStroke];
    CGContextSetLineWidth(ctx, 1);
    CGContextStrokeEllipseInRect(ctx, CGRectInset(r, r.size.width * 0.055, r.size.height * 0.055));
}
- (void)drawText:(NSString *)s centredIn:(CGRect)r size:(CGFloat)size color:(UIColor *)color {
    if (!s.length) return;
    UIFont *f = [UIFont boldSystemFontOfSize:size];
    NSShadow *sh = [NSShadow new];
    sh.shadowColor = [UIColor.blackColor colorWithAlphaComponent:0.6];
    sh.shadowOffset = CGSizeMake(0, 1); sh.shadowBlurRadius = 3;
    NSDictionary *a = @{NSFontAttributeName: f, NSForegroundColorAttributeName: color,
                        NSShadowAttributeName: sh};
    CGSize ts = [s sizeWithAttributes:a];
    [s drawAtPoint:CGPointMake(CGRectGetMidX(r) - ts.width / 2,
                               CGRectGetMidY(r) - ts.height / 2) withAttributes:a];
}
- (NSString *)glyphForButton:(DmSwordHUDButton)b {
    switch (b) {
        case DmSwordHUDButtonA: return @"A"; case DmSwordHUDButtonB: return @"B";
        case DmSwordHUDButtonX: return @"X"; case DmSwordHUDButtonY: return @"Y";
        case DmSwordHUDButtonL: return @"L"; case DmSwordHUDButtonR: return @"R";
        case DmSwordHUDButtonZL: return @"ZL"; case DmSwordHUDButtonZR: return @"ZR";
        case DmSwordHUDButtonMinus: return @"−"; case DmSwordHUDButtonPlus: return @"+";
        case DmSwordHUDButtonGear: return @"⚙";
        case DmSwordHUDButtonDpadUp: return @"▲"; case DmSwordHUDButtonDpadDown: return @"▼";
        case DmSwordHUDButtonDpadLeft: return @"◀"; case DmSwordHUDButtonDpadRight: return @"▶";
        case DmSwordHUDButtonMap: return @"M"; case DmSwordHUDButtonParty: return @"P";
        default: return @"";
    }
}

// Generic ball geometry drawn in code: red top, white bottom, black band.
- (void)drawPokeBallA:(CGRect)r pressed:(BOOL)pressed ctx:(CGContextRef)ctx {
    CGFloat a = (pressed ? 0.97 : 0.90) * self.hudOpacity;
    CGContextSaveGState(ctx);
    CGContextAddEllipseInRect(ctx, r); CGContextClip(ctx);
    [[UIColor colorWithRed:0.90 green:0.15 blue:0.18 alpha:a] setFill];
    CGContextFillRect(ctx, CGRectMake(r.origin.x, r.origin.y, r.size.width, r.size.height / 2));
    [[UIColor.whiteColor colorWithAlphaComponent:a] setFill];
    CGContextFillRect(ctx, CGRectMake(r.origin.x, CGRectGetMidY(r), r.size.width, r.size.height / 2));
    [[UIColor.blackColor colorWithAlphaComponent:0.85] setFill];
    CGFloat band = r.size.height * 0.07;
    CGContextFillRect(ctx, CGRectMake(r.origin.x, CGRectGetMidY(r) - band / 2, r.size.width, band));
    CGContextRestoreGState(ctx);
    [[UIColor.whiteColor colorWithAlphaComponent:0.95] setStroke];
    CGContextSetLineWidth(ctx, MAX(2, r.size.width * 0.02));
    CGContextStrokeEllipseInRect(ctx, CGRectInset(r, 1, 1));
    CGFloat cd = r.size.width * 0.34;
    CGRect c = CGRectMake(CGRectGetMidX(r) - cd / 2, CGRectGetMidY(r) - cd / 2, cd, cd);
    [[UIColor.whiteColor colorWithAlphaComponent:a] setFill];
    CGContextFillEllipseInRect(ctx, c);
    [[UIColor.blackColor colorWithAlphaComponent:0.85] setStroke];
    CGContextStrokeEllipseInRect(ctx, c);
    [[UIColor.whiteColor colorWithAlphaComponent:0.35 * self.hudOpacity] setFill];
    CGContextFillEllipseInRect(ctx, CGRectMake(r.origin.x + r.size.width * 0.18,
                                               r.origin.y + r.size.height * 0.08,
                                               r.size.width * 0.55, r.size.height * 0.26));
    [self drawText:@"A" centredIn:c size:cd * 0.55 color:UIColor.blackColor];
}

- (void)drawRect:(CGRect)rect {
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    CGRect safe = self.safeRect;
    if (self.editing) {
        [[UIColor.blackColor colorWithAlphaComponent:0.30] setFill];
        CGContextFillRect(ctx, self.bounds);
    }
    // Joystick base + knob
    CGRect joy = [self rectForName:kStick in:safe];
    [self drawGlassCircle:joy pressed:self.stickTouch != nil ctx:ctx];
    CGFloat kd = joy.size.width * 0.45;
    CGPoint kc = CGPointMake(CGRectGetMidX(joy) + self.knobOffset.x,
                             CGRectGetMidY(joy) + self.knobOffset.y);
    [self drawGlassCircle:CGRectMake(kc.x - kd / 2, kc.y - kd / 2, kd, kd)
                  pressed:self.stickTouch != nil ctx:ctx];

    for (NSUInteger i = 0; i < kDefCount; i++) {
        NSString *name = @(kDefs[i].name);
        if ([name isEqualToString:kStick] || ![self visible:name]) continue;
        DmSwordHUDButton b = kDefs[i].button;
        CGRect r = [self rectForName:name in:safe];
        BOOL pressed = [self.pressed containsObject:@(b)];
        // Press feedback must read around the fingertip covering the
        // button: shrink the face (press-down) and ring the original
        // outline bright. Alpha-only was invisible under a finger.
        CGRect face = pressed ? CGRectInset(r, r.size.width * 0.045, r.size.height * 0.045) : r;
        if (b == DmSwordHUDButtonA) {
            [self drawPokeBallA:face pressed:pressed ctx:ctx];
        } else {
            [self drawGlassCircle:face pressed:pressed ctx:ctx];
            NSString *g = [self glyphForButton:b];
            [self drawText:g centredIn:face
                      size:face.size.width * (g.length > 1 ? 0.30 : 0.38)
                     color:UIColor.whiteColor];
        }
        if (pressed) {
            [[UIColor colorWithRed:0.45 green:0.80 blue:1.0 alpha:0.95 * self.hudOpacity] setStroke];
            CGContextSetLineWidth(ctx, MAX(2.5, r.size.width * 0.035));
            CGContextStrokeEllipseInRect(ctx, CGRectInset(r, -2, -2));
        }
    }
    if (self.editing) { // dashed outline on everything draggable
        for (NSUInteger i = 0; i < kDefCount; i++) {
            NSString *name = @(kDefs[i].name);
            if (![self visible:name] || [name isEqualToString:@"Gear"]) continue;
            CGRect r = CGRectInset([self rectForName:name in:safe], -4, -4);
            BOOL sel = [name isEqualToString:self.selectedName] || [name isEqualToString:self.dragName] || [name isEqualToString:self.pinchName];
            CGContextSaveGState(ctx);
            CGFloat dash[] = {6, 4};
            CGContextSetLineDash(ctx, 0, dash, 2);
            [(sel ? UIColor.systemOrangeColor : UIColor.whiteColor) setStroke];
            CGContextSetLineWidth(ctx, sel ? 3 : 1.5);
            CGContextStrokeEllipseInRect(ctx, r);
            CGContextRestoreGState(ctx);
        }
    }
}

#pragma mark - Edit mode

- (void)syncEditControls {
    if (!self.sizeSlider) return;
    // Size is per-control: it reads/writes only the tapped (selected)
    // button's own scale, never every control at once.
    BOOL hasSel = self.selectedName && self.pos[self.selectedName];
    double selScale = hasSel ? self.pos[self.selectedName][2].doubleValue : 1.0;
    self.sizeSlider.value = selScale;
    self.sizeSlider.enabled = hasSel;
    self.sizeSlider.alpha = hasSel ? 1.0 : 0.35;
    self.opacitySlider.value = self.hudOpacity;
    self.sizeValue.text = hasSel ? [NSString stringWithFormat:@"%d%%", (int)lround(selScale * 100)] : @"--";
    if (self.editTitle)
        self.editTitle.text = hasSel ? [NSString stringWithFormat:@"%@ selected - drag, pinch or Size", self.selectedName]
                                     : @"Tap a control to select it";
    self.opacityValue.text = [NSString stringWithFormat:@"%d%%", (int)lround(self.hudOpacity * 100)];
    self.stickSeg.selectedSegmentIndex = self.floatingStick ? 0 : 1;
}
- (void)buildEditBar {
    // Classic editor panel: Size + Opacity sliders, Floating/Fixed stick,
    // Reset / Cancel / Done (matches DmGamepad.m Edit Touch Controls).
    // Compact solid panel (no blur): the old tall centred panel covered
    // the D-pad / face buttons in landscape. Sliders sit side by side,
    // segment + buttons share one row, and the chevron collapses the
    // body to a slim bar so every control stays reachable.
    UIView *bar = [UIView new];
    bar.backgroundColor = [UIColor colorWithWhite:0.08 alpha:0.94];
    bar.layer.cornerRadius = 16; bar.clipsToBounds = YES;
    bar.layer.borderWidth = 1;
    bar.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.14].CGColor;
    __weak DmSwordHUDView *w = self;
    UILabel *(^label)(NSString *) = ^UILabel *(NSString *t) {
        UILabel *l = [UILabel new]; l.text = t; l.textColor = UIColor.whiteColor;
        l.font = [UIFont preferredFontForTextStyle:UIFontTextStyleSubheadline]; return l;
    };
    UILabel *title = label(@"Tap a control to select it"); _editTitle = title;
    title.numberOfLines = 1;
    title.adjustsFontSizeToFitWidth = YES;   // narrow panel: shrink/truncate the title, never squeeze the chevron out
    title.minimumScaleFactor = 0.7;
    title.lineBreakMode = NSLineBreakByTruncatingTail;
    _sizeSlider = [UISlider new]; _sizeSlider.minimumValue = 0.6; _sizeSlider.maximumValue = 1.6;
    _opacitySlider = [UISlider new]; _opacitySlider.minimumValue = 0.25; _opacitySlider.maximumValue = 1.0;
    _sizeValue = label(@"100%"); _opacityValue = label(@"100%");
    _sizeValue.textAlignment = NSTextAlignmentRight; _opacityValue.textAlignment = NSTextAlignmentRight;
    [_sizeSlider addAction:[UIAction actionWithHandler:^(UIAction *a) {
        if (w.selectedName && w.pos[w.selectedName])
            w.pos[w.selectedName][2] = @(MIN(MAX(w.sizeSlider.value, 0.6), 1.6));
        [w syncEditControls]; [w setNeedsDisplay]; }]
        forControlEvents:UIControlEventValueChanged];
    [_opacitySlider addAction:[UIAction actionWithHandler:^(UIAction *a) {
        w.hudOpacity = w.opacitySlider.value; [w syncEditControls]; [w setNeedsDisplay]; }]
        forControlEvents:UIControlEventValueChanged];
    _stickSeg = [[UISegmentedControl alloc] initWithItems:@[@"Floating stick", @"Fixed stick"]];
    [_stickSeg addAction:[UIAction actionWithHandler:^(UIAction *a) {
        w.floatingStick = w.stickSeg.selectedSegmentIndex == 0; }]
        forControlEvents:UIControlEventValueChanged];
    UIButton *(^button)(NSString *, BOOL, void (^)(void)) = ^UIButton *(NSString *name, BOOL main, void (^act)(void)) {
        UIButtonConfiguration *c = main ? [UIButtonConfiguration filledButtonConfiguration]
                                        : [UIButtonConfiguration grayButtonConfiguration];
        c.title = name; c.cornerStyle = UIButtonConfigurationCornerStyleCapsule;
        return [UIButton buttonWithConfiguration:c
            primaryAction:[UIAction actionWithHandler:^(UIAction *a) { (void)a; act(); }]];
    };
    UIStackView *(^sliderRow)(NSString *, UISlider *, UILabel *) =
        ^UIStackView *(NSString *name, UISlider *slider, UILabel *value) {
            UILabel *n = label(name);
            UIStackView *head = [[UIStackView alloc] initWithArrangedSubviews:@[n, value]];
            head.spacing = 6; head.alignment = UIStackViewAlignmentCenter;
            UIStackView *r = [[UIStackView alloc] initWithArrangedSubviews:@[head, slider]];
            r.axis = UILayoutConstraintAxisVertical; r.spacing = 0; return r;
        };
    UIStackView *buttons = [[UIStackView alloc] initWithArrangedSubviews:@[
        button(@"Reset", NO, ^{ [w resetLayout]; }),
        button(@"Cancel", NO, ^{ [w cancelEditing]; }),
        button(@"Done", YES, ^{ [w endEditing]; })]];
    buttons.spacing = 10; buttons.distribution = UIStackViewDistributionFillEqually;
    _editCollapse = [UIButton buttonWithType:UIButtonTypeSystem];
    [_editCollapse setImage:[UIImage systemImageNamed:@"chevron.up"] forState:UIControlStateNormal];
    _editCollapse.tintColor = UIColor.whiteColor;
    [_editCollapse setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [_editCollapse setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    _editCollapse.accessibilityLabel = @"Collapse editor panel";
    [_editCollapse addAction:[UIAction actionWithHandler:^(UIAction *a) {
        BOOL hide = !w.editBody.hidden;
        w.editBody.hidden = hide;
        [w.editCollapse setImage:[UIImage systemImageNamed:hide ? @"chevron.down" : @"chevron.up"]
                        forState:UIControlStateNormal];
        [w setNeedsLayout];
    }] forControlEvents:UIControlEventTouchUpInside];
    UIStackView *head = [[UIStackView alloc] initWithArrangedSubviews:@[title, _editCollapse]];
    head.spacing = 8; head.alignment = UIStackViewAlignmentCenter;
    UIStackView *sliders = [[UIStackView alloc] initWithArrangedSubviews:@[
        sliderRow(@"Selected size", _sizeSlider, _sizeValue),
        sliderRow(@"Opacity", _opacitySlider, _opacityValue)]];
    sliders.spacing = 18; sliders.distribution = UIStackViewDistributionFillEqually;
    _editSliders = sliders;
    UIStackView *foot = [[UIStackView alloc] initWithArrangedSubviews:@[_stickSeg, buttons]];
    foot.spacing = 12; foot.alignment = UIStackViewAlignmentCenter;
    _editFoot = foot;
    [_stickSeg.widthAnchor constraintGreaterThanOrEqualToConstant:190].active = YES;
    _editBody = [[UIStackView alloc] initWithArrangedSubviews:@[sliders, foot]];
    _editBody.axis = UILayoutConstraintAxisVertical; _editBody.spacing = 6;
    UIStackView *col = [[UIStackView alloc] initWithArrangedSubviews:@[head, _editBody]];
    col.axis = UILayoutConstraintAxisVertical; col.spacing = 4;
    col.translatesAutoresizingMaskIntoConstraints = NO;
    // Scrollable body: in a short separated strip the full panel is
    // taller than the strip, and an unclamped height pushed
    // Done/Cancel past the safe rect, untouchable. layoutSubviews
    // clamps the panel into the safe rect and this scroll view
    // keeps every control reachable.
    _editCol = col;
    UIScrollView *scroll = [UIScrollView new];
    _editScroll = scroll;
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    scroll.showsVerticalScrollIndicator = YES;
    scroll.alwaysBounceVertical = NO;
    [bar addSubview:scroll];
    [scroll addSubview:col];
    [NSLayoutConstraint activateConstraints:@[
        [scroll.leadingAnchor constraintEqualToAnchor:bar.leadingAnchor],
        [scroll.trailingAnchor constraintEqualToAnchor:bar.trailingAnchor],
        [scroll.topAnchor constraintEqualToAnchor:bar.topAnchor],
        [scroll.bottomAnchor constraintEqualToAnchor:bar.bottomAnchor],
        [col.leadingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.leadingAnchor constant:16],
        [col.trailingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.trailingAnchor constant:-16],
        [col.topAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.topAnchor constant:8],
        [col.bottomAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor constant:-8],
        [col.widthAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.widthAnchor constant:-32]]];
    _editBar = bar;
    [self addSubview:bar];
    [self syncEditControls];
}
- (void)cancelEditing {
    if (!self.editing) { [self releaseAllInputs]; return; }
    [self releaseAllInputs];   // restores a displaced floating stick before the snapshot reload
    NSDictionary *snap = self.editSnapshot;
    if (snap) {
        self.hudScale = [snap[@"scale"] doubleValue];
        self.hudOpacity = [snap[@"opacity"] doubleValue];
        self.floatingStick = [snap[@"floating"] boolValue];
        if (self.ignoreSaved) {
            // Restore this run's in-memory layout only; saved choices stay untouched.
            NSDictionary *pos = snap[@"pos"];
            if (pos) {
                [self.pos removeAllObjects];
                for (NSString *name in pos) self.pos[name] = [pos[name] mutableCopy];
            }
        } else {
            NSDictionary *saved = snap[@"layout"];
            NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
            if (saved.count) [ud setObject:saved forKey:kLayoutKey];
            else [ud removeObjectForKey:kLayoutKey];
            [ud setDouble:self.hudScale forKey:kSizeKey];
            [ud setDouble:self.hudOpacity forKey:kOpacityKey];
            [ud setBool:self.floatingStick forKey:kFloatingKey];
            [self loadLayout];
        }
    }
    self.editing = NO; self.dragName = nil; self.dragTouch = nil; self.pinchName = nil; self.selectedName = nil;
    self.editBar.hidden = YES; self.pinch.enabled = NO;
    [self setNeedsDisplay];
}
- (NSDictionary *)posSnapshot {
    NSMutableDictionary *copy = [NSMutableDictionary dictionary];
    for (NSString *name in self.pos) copy[name] = [self.pos[name] copy];
    return copy;
}
- (void)beginEditing {
    if (self.editing) return;
    [self releaseAllInputs];
    self.editing = YES;
    self.editSnapshot = @{@"scale": @(self.hudScale), @"opacity": @(self.hudOpacity),
                          @"floating": @(self.floatingStick), @"pos": [self posSnapshot],
                          @"layout": self.ignoreSaved ? @{} : [NSUserDefaults.standardUserDefaults dictionaryForKey:kLayoutKey] ?: @{}};
    if (!self.editBar) [self buildEditBar];
    [self syncEditControls];
    self.editBar.hidden = NO;
    self.pinch.enabled = YES;
    [self setNeedsLayout];
    [self setNeedsDisplay];
    fprintf(stderr, "hud: editing Sword touch controls (drag/pinch, Done saves)\n");
}
- (void)endEditing {
    if (!self.editing) return;
    self.editing = NO;
    self.dragName = nil; self.dragTouch = nil; self.pinchName = nil; self.selectedName = nil;
    self.editBar.hidden = YES;
    self.pinch.enabled = NO;
    [self saveLayout];
    [self setNeedsDisplay];
    fprintf(stderr, "hud: Sword touch controls saved\n");
}
- (void)editPinch:(UIPinchGestureRecognizer *)pinch {
    if (!self.editing) return;
    if (pinch.state == UIGestureRecognizerStateBegan) {
        // Resize the held control, else whatever either finger (or the
        // midpoint) is on -- a wide pinch on the joystick has its
        // midpoint off the stick, so midpoint-only picking missed it.
        NSString *name = self.dragName;
        if (!name) name = [self pickAt:[pinch locationInView:self] includeStick:YES];
        for (NSUInteger i = 0; !name && i < pinch.numberOfTouches; i++)
            name = [self pickAt:[pinch locationOfTouch:i inView:self] includeStick:YES];
        self.pinchName = name;
        if (name) { self.selectedName = name; [self syncEditControls]; }
        self.pinchFrom = self.pinchName ? self.pos[self.pinchName][2].doubleValue : 1;
    }
    if (!self.pinchName) return;
    if (pinch.state == UIGestureRecognizerStateBegan ||
        pinch.state == UIGestureRecognizerStateChanged) {
        self.pos[self.pinchName][2] = @(MIN(MAX(self.pinchFrom * pinch.scale, 0.6), 1.6));
        [self syncEditControls];
        [self setNeedsDisplay];
    } else {
        self.pinchName = nil;   // Done saves; Cancel must be able to undo
        // The holding finger may have drifted while the pinch owned the
        // control (drags are suppressed meanwhile): rebase the grab on
        // where that finger is now, or the next move snaps the control
        // by the drift.
        if (self.dragTouch && self.dragName) {
            CGRect r = [self rectForName:self.dragName in:self.safeRect];
            CGPoint p = [self.dragTouch locationInView:self];
            self.dragGrab = CGPointMake(CGRectGetMidX(r) - p.x, CGRectGetMidY(r) - p.y);
        }
        [self setNeedsDisplay];
    }
}

#pragma mark - Touch

- (void)setButton:(DmSwordHUDButton)b pressed:(BOOL)p {
    if (p == [self.pressed containsObject:@(b)]) return;
    if (p) [self.pressed addObject:@(b)]; else [self.pressed removeObject:@(b)];
    if (p && !(getenv("DM_TOUCH_HAPTICS") && !strcmp(getenv("DM_TOUCH_HAPTICS"), "0"))) { [self.touchFeedback impactOccurredWithIntensity:0.6]; [self.touchFeedback prepare]; }
    [self.delegate swordHUD:self button:b pressed:p];
    [self setNeedsDisplay];
}
// Release only when no other finger still holds the same button.
- (void)releaseButton:(NSNumber *)b {
    if (![self.touchButton.allValues containsObject:b])
        [self setButton:b.integerValue pressed:NO];
}

- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    CGRect safe = self.safeRect;
    for (UITouch *t in touches) {
        CGPoint p = [t locationInView:self];
        if (self.editing) {
            if (!self.dragTouch) {
                NSString *name = [self pickAt:p includeStick:YES];
                if (name) {
                    CGRect r = [self rectForName:name in:safe];
                    self.dragName = name; self.dragTouch = t; self.selectedName = name;
                    [self syncEditControls];
                    self.dragGrab = CGPointMake(CGRectGetMidX(r) - p.x, CGRectGetMidY(r) - p.y);
                    [self setNeedsDisplay];
                }
            }
            continue;
        }
        NSString *name = [self pickAt:p includeStick:NO];
        if (name) {
            DmSwordHUDButton b = [self defForName:name]->button;
            self.touchButton[@((uintptr_t)t)] = @(b);
            [self setButton:b pressed:YES];
            continue;
        }
        CGRect joy = [self rectForName:kStick in:safe];
        if (!self.stickTouch && self.floatingStick && p.x < self.bounds.size.width * 0.45) {
            self.stickHome = [self.pos[kStick] copy];
            CGFloat r = joy.size.width / 2;
            CGPoint c = CGPointMake(MIN(MAX(p.x, CGRectGetMinX(safe) + MIN(r, safe.size.width / 2)),
                                        CGRectGetMaxX(safe) - MIN(r, safe.size.width / 2)),
                                    MIN(MAX(p.y, CGRectGetMinY(safe) + MIN(r, safe.size.height / 2)),
                                        CGRectGetMaxY(safe) - MIN(r, safe.size.height / 2)));
            self.pos[kStick][0] = @((c.x - safe.origin.x) / safe.size.width);
            self.pos[kStick][1] = @((c.y - safe.origin.y) / safe.size.height);
            self.stickTouch = t; [self.touchFeedback impactOccurredWithIntensity:0.4]; [self.touchFeedback prepare]; [self updateStick:t];
        } else if (!self.stickTouch &&
            hypot(p.x - CGRectGetMidX(joy), p.y - CGRectGetMidY(joy)) <= joy.size.width / 2 + 36) {
            self.stickTouch = t; [self.touchFeedback impactOccurredWithIntensity:0.4]; [self.touchFeedback prepare]; [self updateStick:t];
        } else if (!self.cameraTouch && p.x > self.bounds.size.width * 0.45) {
            self.cameraTouch = t; self.cameraStart = p; // R-stick swipe
        }
    }
}

- (void)updateStick:(UITouch *)t {
    CGRect joy = [self rectForName:kStick in:self.safeRect];
    CGPoint c = CGPointMake(CGRectGetMidX(joy), CGRectGetMidY(joy));
    CGPoint p = [t locationInView:self];
    CGFloat maxR = joy.size.width * 0.31;
    CGFloat dx = p.x - c.x, dy = p.y - c.y;
    CGFloat len = hypot(dx, dy);
    if (len > maxR) { dx *= maxR / len; dy *= maxR / len; }
    self.knobOffset = CGPointMake(dx, dy);
    float x = dx / maxR, y = -dy / maxR; // y up positive
    if (hypotf(x, y) < 0.12f) { x = 0; y = 0; } // dead-zone
    [self.delegate swordHUD:self leftStickX:x y:y];
    [self setNeedsDisplay];
}

- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    for (UITouch *t in touches) {
        CGPoint p = [t locationInView:self];
        if (self.editing) {
            // While pinching, the holding finger must not also drag the
            // control around; pinch owns it until it ends.
            if (t == self.dragTouch && self.dragName && !self.pinchName) {
                CGRect safe = self.safeRect;
                CGRect r = [self rectForName:self.dragName in:safe];
                CGFloat mx = MIN(r.size.width / 2, safe.size.width / 2);
                CGFloat my = MIN(r.size.height / 2, safe.size.height / 2);
                CGPoint c = CGPointMake(
                    MIN(MAX(p.x + self.dragGrab.x, CGRectGetMinX(safe) + mx), CGRectGetMaxX(safe) - mx),
                    MIN(MAX(p.y + self.dragGrab.y, CGRectGetMinY(safe) + my), CGRectGetMaxY(safe) - my));
                self.pos[self.dragName][0] = @((c.x - safe.origin.x) / safe.size.width);
                self.pos[self.dragName][1] = @((c.y - safe.origin.y) / safe.size.height);
                [self setNeedsDisplay];
            }
            continue;
        }
        if (t == self.stickTouch) { [self updateStick:t]; continue; }
        if (t == self.cameraTouch) {
            CGFloat scale = 90.0; // points of swipe = full deflection
            float x = MAX(-1, MIN(1, (p.x - self.cameraStart.x) / scale));
            float y = MAX(-1, MIN(1, -(p.y - self.cameraStart.y) / scale));
            [self.delegate swordHUD:self rightStickX:x y:y];
            continue;
        }
        NSNumber *cur = self.touchButton[@((uintptr_t)t)];
        if (cur) {
            // Per-touch ownership: a touch owns the button it started on
            // until end/cancel. Sliding off it releases that button and
            // acquires nothing -- transferring to a neighbour is how a
            // Y tap could become an unintended B/back press.
            CGRect safe = self.safeRect;
            const DmHUDDef *curDef = NULL;
            for (NSUInteger i = 0; i < kDefCount; i++)
                if (kDefs[i].button == cur.integerValue) curDef = &kDefs[i];
            if (curDef) {
                CGRect cr = [self rectForName:@(curDef->name) in:safe];
                if (hypot(p.x - CGRectGetMidX(cr), p.y - CGRectGetMidY(cr)) > cr.size.width * 0.625) {
                    [self.touchButton removeObjectForKey:@((uintptr_t)t)];
                    [self releaseButton:cur];   // refcounted: other fingers keep it
                }
            }
        }
    }
}

- (void)endTouches:(NSSet<UITouch *> *)touches {
    for (UITouch *t in touches) {
        if (t == self.dragTouch) {
            self.dragTouch = nil; self.dragName = nil;
            [self setNeedsDisplay];
        }
        NSNumber *b = self.touchButton[@((uintptr_t)t)];
        if (b) {
            [self.touchButton removeObjectForKey:@((uintptr_t)t)];
            [self releaseButton:b];
        }
        if (t == self.stickTouch) {
            self.stickTouch = nil; self.knobOffset = CGPointZero;
            if (self.stickHome) { self.pos[kStick] = [self.stickHome mutableCopy]; self.stickHome = nil; }
            [self.delegate swordHUD:self leftStickX:0 y:0];
            [self setNeedsDisplay];
        }
        if (t == self.cameraTouch) {
            self.cameraTouch = nil;
            [self.delegate swordHUD:self rightStickX:0 y:0];
        }
    }
}
- (void)touchesEnded:(NSSet<UITouch *> *)t withEvent:(UIEvent *)e { [self endTouches:t]; }
- (void)touchesCancelled:(NSSet<UITouch *> *)t withEvent:(UIEvent *)e { [self endTouches:t]; }

- (void)releaseAllInputs {
    for (NSNumber *b in [self.pressed copy])
        [self.delegate swordHUD:self button:b.integerValue pressed:NO];
    [self.pressed removeAllObjects];
    [self.touchButton removeAllObjects];
    self.stickTouch = nil; self.cameraTouch = nil; self.knobOffset = CGPointZero;
    // No edit touch survives a release (reset, layout switch, controls
    // hidden): a stale dragTouch blocked the next drag until that finger
    // lifted, and a stale pinchName kept blocking drags / resizing from
    // the pre-reset scale. Toggling the recognizer cancels a live pinch.
    self.dragTouch = nil; self.dragName = nil; self.pinchName = nil;
    if (self.pinch.enabled) { self.pinch.enabled = NO; if (self.editing) self.pinch.enabled = YES; }
    if (self.stickHome) { self.pos[kStick] = [self.stickHome mutableCopy]; self.stickHome = nil; }
    [self.delegate swordHUD:self leftStickX:0 y:0];
    [self.delegate swordHUD:self rightStickX:0 y:0];
    [self setNeedsDisplay];
}

- (BOOL)view:(UIView *)v containsControlAt:(CGPoint)point {
    // point is in v's superview coordinates.
    if (v.hidden || v.alpha < 0.01 || !v.userInteractionEnabled) return NO;
    if (!CGRectContainsPoint(v.frame, point)) return NO;
    if ([v isKindOfClass:UIControl.class]) return ((UIControl *)v).enabled;
    CGPoint inner = [v convertPoint:point fromView:v.superview];
    for (UIView *sub in v.subviews)
        if ([self view:sub containsControlAt:inner]) return YES;
    return NO;
}
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    // Edit panel: only its real controls (sliders, segment, buttons)
    // take touches. Its background passes through to this view so a
    // control underneath/behind the panel can still be dragged or
    // pinched -- the centred panel used to swallow joystick touches.
    if (self.editing && self.editBar && !self.editBar.hidden &&
        CGRectContainsPoint(self.editBar.frame, point) &&
        ![self view:self.editBar containsControlAt:point]) {
        // Short strip: the panel content is taller than its clamped
        // frame and must scroll to Done/Cancel, so the scroll view
        // takes background touches then; otherwise pass through.
        if (self.editScroll.contentSize.height > self.editScroll.bounds.size.height + 1)
            return [super hitTest:point withEvent:event];
        return self;
    }
    // The gear circle is a window onto DmGamepad.m's classic menu button
    // underneath (front_ios.m attaches this HUD above the pad; the gear
    // rect is that button's centre and hit radius, rectForName): let
    // that touch fall through so the in-game menu opens. No slop past
    // the circle: a ring beyond the classic hit radius fell through
    // onto the hidden classic -/+ pills or the web page. In edit mode
    // the gear is not draggable and still falls through, so the menu
    // stays reachable.
    CGRect gear = [self rectForName:@"Gear" in:self.safeRect];
    if (hypot(point.x - CGRectGetMidX(gear), point.y - CGRectGetMidY(gear)) <= gear.size.width / 2)
        return nil;
    // An offline HTML page is shown under the pad (front_ios.m
    // front_web_attach): a touch on no HUD control goes through to it
    // (DmGamepad.m hitTest passes it on in HUD mode), or the page is
    // unclickable while this HUD is up. Buttons and the stick still
    // claim their touches; the camera-swipe empty area clicks the page.
    if (!self.editing && front_web_touch() && ![self pickAt:point includeStick:YES])
        return nil;
    return [super hitTest:point withEvent:event];
}
- (void)layoutSubviews {
    [super layoutSubviews];
    if (self.editBar && !self.editBar.hidden) {
        CGRect safe = self.safeRect;
        // Compact and docked top-centre (below the -/gear/+ row), not
        // centred: the old 560pt centred panel covered the joystick
        // and face buttons, so they could not be dragged at all.
        CGFloat w = MIN(MAX(safe.size.width - 32, 1), 560);
        // Narrow (portrait phone): the side-by-side sliders and the
        // segment+buttons row squeeze to unusable widths (three buttons
        // in ~150pt), so stack both rows vertically instead. Wide keeps
        // the approved compact two-row panel exactly as it was.
        BOOL narrow = w < 480;
        UILayoutConstraintAxis axis = narrow ? UILayoutConstraintAxisVertical : UILayoutConstraintAxisHorizontal;
        if (self.editSliders.axis != axis) {
            self.editSliders.axis = axis;
            self.editSliders.spacing = narrow ? 6 : 18;
        }
        if (self.editFoot.axis != axis) {
            self.editFoot.axis = axis;
            self.editFoot.alignment = narrow ? UIStackViewAlignmentFill : UIStackViewAlignmentCenter;
        }
        // Measure the content column, not the bar: the scroll view
        // deliberately does not size the bar to its content.
        CGFloat h = [self.editCol systemLayoutSizeFittingSize:CGSizeMake(MAX(w - 32, 1), 0)
            withHorizontalFittingPriority:UILayoutPriorityRequired
            verticalFittingPriority:UILayoutPriorityFittingSizeLevel].height + 16;
        // Below the gear circle in every layout (its bottom is the
        // classic hit circle's: 22u + MAX(24u, 22), past 44 at pad
        // 100+), or the panel covers the gear it must not block.
        CGFloat top = MAX(44, CGRectGetMaxY([self rectForName:@"Gear" in:safe]) - CGRectGetMinY(safe) + 8);
        // Clamp the height into the safe rect (short strip: the
        // panel scrolls, see buildEditBar) instead of letting the
        // bottom -- Done/Cancel -- fall past it and over the gear.
        h = MIN(h, MAX(safe.size.height - 16, 1));
        CGFloat y = CGRectGetMinY(safe) + MIN(top, MAX(8, safe.size.height - h - 8));
        self.editBar.frame = CGRectMake(CGRectGetMidX(safe) - w / 2, y, w, h);
        [self bringSubviewToFront:self.editBar];
    }
    [self setNeedsDisplay];
}
@end
