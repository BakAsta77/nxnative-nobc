// DmSwordHUD.m — draft implementation. Plain UIKit/CoreGraphics, no assets.
// Geometry: fractions of safe-area size from the approved mockup (HUD_CUSTOM.md).
#import "DmSwordHUD.h"

@interface DmSwordHUDView ()
@property (nonatomic) NSMutableDictionary<NSNumber *, NSNumber *> *touchButton; // touch ptr -> button
@property (nonatomic) UITouch *stickTouch;
@property (nonatomic) UITouch *cameraTouch;
@property (nonatomic) CGPoint cameraStart;
@property (nonatomic) CGPoint knobOffset; // points from joystick centre
@property (nonatomic) NSMutableSet<NSNumber *> *pressed;
@end

@implementation DmSwordHUDView

- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        _labelY = @"Y-Comm";
        _showDpad = YES;
        _touchButton = [NSMutableDictionary dictionary];
        _pressed = [NSMutableSet set];
        self.backgroundColor = UIColor.clearColor;
        self.opaque = NO;
        self.multipleTouchEnabled = YES;
        self.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    }
    return self;
}

// Each entry: button, centre-x frac, centre-y frac, diameter frac of height, label.
- (NSArray<NSArray *> *)layout {
    NSMutableArray *items = [NSMutableArray arrayWithArray:@[
        @[@(DmSwordHUDButtonA), @0.905, @0.72, @0.34, @"Interact"],
        @[@(DmSwordHUDButtonX), @0.808, @0.63, @0.19, @"Menu"],
        @[@(DmSwordHUDButtonY), @0.737, @0.75, @0.19, self.labelY ?: @""],
        @[@(DmSwordHUDButtonB), @0.808, @0.87, @0.19, @"Run"],
        @[@(DmSwordHUDButtonMinus), @0.455, @0.065, @0.11, @""],
        @[@(DmSwordHUDButtonGear),  @0.500, @0.065, @0.11, @""],
        @[@(DmSwordHUDButtonPlus),  @0.545, @0.065, @0.11, @""],
        @[@(DmSwordHUDButtonZL), @0.815, @0.065, @0.10, @""],
        @[@(DmSwordHUDButtonL),  @0.875, @0.065, @0.10, @""],
        @[@(DmSwordHUDButtonR),  @0.925, @0.065, @0.10, @""],
        @[@(DmSwordHUDButtonZR), @0.968, @0.065, @0.10, @""],
    ]];
    if (self.showMapParty) {
        [items addObjectsFromArray:@[
            @[@(DmSwordHUDButtonMap),   @0.062, @0.13, @0.17, @"Map"],
            @[@(DmSwordHUDButtonParty), @0.152, @0.13, @0.17, @"Party"],
        ]];
    }
    if (self.showDpad) { // small, above joystick; needed for menus
        [items addObjectsFromArray:@[
            @[@(DmSwordHUDButtonDpadUp),    @0.250, @0.55, @0.11, @""],
            @[@(DmSwordHUDButtonDpadDown),  @0.250, @0.71, @0.11, @""],
            @[@(DmSwordHUDButtonDpadLeft),  @0.205, @0.63, @0.11, @""],
            @[@(DmSwordHUDButtonDpadRight), @0.295, @0.63, @0.11, @""],
        ]];
    }
    return items;
}

- (CGRect)rectForItem:(NSArray *)item in:(CGRect)safe {
    CGFloat d = [item[3] doubleValue] * safe.size.height;
    CGPoint c = CGPointMake(safe.origin.x + [item[1] doubleValue] * safe.size.width,
                            safe.origin.y + [item[2] doubleValue] * safe.size.height);
    return CGRectMake(c.x - d / 2, c.y - d / 2, d, d);
}
- (CGRect)joystickRectIn:(CGRect)safe {
    return [self rectForItem:@[@0, @0.12, @0.78, @0.42, @""] in:safe];
}
- (CGRect)safeRect {
    UIEdgeInsets i = self.safeAreaInsets;
    return CGRectMake(i.left, i.top,
                      self.bounds.size.width - i.left - i.right,
                      self.bounds.size.height - i.top - i.bottom);
}

#pragma mark - Drawing

- (void)drawGlassCircle:(CGRect)r pressed:(BOOL)pressed ctx:(CGContextRef)ctx {
    CGContextSaveGState(ctx);
    CGContextSetShadowWithColor(ctx, CGSizeMake(0, 2), 6,
                                [UIColor.blackColor colorWithAlphaComponent:0.35].CGColor);
    [[UIColor.whiteColor colorWithAlphaComponent:pressed ? 0.45 : 0.22] setFill];
    CGContextFillEllipseInRect(ctx, r);
    CGContextRestoreGState(ctx);
    [[UIColor.whiteColor colorWithAlphaComponent:pressed ? 1.0 : 0.85] setStroke];
    CGContextSetLineWidth(ctx, MAX(1.5, r.size.width * 0.02));
    CGContextStrokeEllipseInRect(ctx, CGRectInset(r, 1, 1));
}

- (void)drawText:(NSString *)s centredIn:(CGRect)r size:(CGFloat)size bold:(BOOL)bold {
    if (!s.length) return;
    UIFont *f = bold ? [UIFont boldSystemFontOfSize:size] : [UIFont systemFontOfSize:size];
    NSDictionary *a = @{NSFontAttributeName: f, NSForegroundColorAttributeName: UIColor.whiteColor,
                        NSShadowAttributeName: [self textShadow]};
    CGSize ts = [s sizeWithAttributes:a];
    [s drawAtPoint:CGPointMake(CGRectGetMidX(r) - ts.width / 2,
                               CGRectGetMidY(r) - ts.height / 2) withAttributes:a];
}
- (NSShadow *)textShadow {
    NSShadow *sh = [NSShadow new];
    sh.shadowColor = [UIColor.blackColor colorWithAlphaComponent:0.6];
    sh.shadowOffset = CGSizeMake(0, 1); sh.shadowBlurRadius = 3;
    return sh;
}

- (void)drawRect:(CGRect)rect {
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    CGRect safe = self.safeRect;
    CGFloat h = safe.size.height;

    // Joystick base + knob
    CGRect joy = [self joystickRectIn:safe];
    [self drawGlassCircle:joy pressed:self.stickTouch != nil ctx:ctx];
    CGFloat kd = h * 0.18;
    CGPoint kc = CGPointMake(CGRectGetMidX(joy) + self.knobOffset.x,
                             CGRectGetMidY(joy) + self.knobOffset.y);
    [self drawGlassCircle:CGRectMake(kc.x - kd / 2, kc.y - kd / 2, kd, kd)
                  pressed:self.stickTouch != nil ctx:ctx];

    for (NSArray *item in [self layout]) {
        DmSwordHUDButton b = [item[0] integerValue];
        CGRect r = [self rectForItem:item in:safe];
        BOOL pressed = [self.pressed containsObject:@(b)];
        if (b == DmSwordHUDButtonA) {
            [self drawPokeBallA:r pressed:pressed ctx:ctx];
        } else {
            [self drawGlassCircle:r pressed:pressed ctx:ctx];
            [self drawText:[self glyphForButton:b] centredIn:r
                      size:r.size.width * 0.38 bold:YES];
        }
        NSString *label = item[4];
        if (label.length) {
            CGRect lr = CGRectMake(r.origin.x - 20, CGRectGetMaxY(r) + 2,
                                   r.size.width + 40, h * 0.05);
            [self drawText:label centredIn:lr size:MAX(11, h * 0.035) bold:NO];
        }
    }
}

// Generic ball geometry drawn in code: red top, white bottom, black band.
- (void)drawPokeBallA:(CGRect)r pressed:(BOOL)pressed ctx:(CGContextRef)ctx {
    CGFloat a = pressed ? 0.95 : 0.85;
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
    [self drawText:@"A" centredIn:c size:cd * 0.55 bold:YES];
    // black text would read better on white centre; redraw:
    // (kept white-with-shadow in draft; adjust at integration)
}

- (NSString *)glyphForButton:(DmSwordHUDButton)b {
    switch (b) {
        case DmSwordHUDButtonB: return @"B"; case DmSwordHUDButtonX: return @"X";
        case DmSwordHUDButtonY: return @"Y"; case DmSwordHUDButtonL: return @"L";
        case DmSwordHUDButtonR: return @"R"; case DmSwordHUDButtonZL: return @"ZL";
        case DmSwordHUDButtonZR: return @"ZR"; case DmSwordHUDButtonMinus: return @"−";
        case DmSwordHUDButtonPlus: return @"+"; case DmSwordHUDButtonGear: return @"⚙";
        case DmSwordHUDButtonDpadUp: return @"▲"; case DmSwordHUDButtonDpadDown: return @"▼";
        case DmSwordHUDButtonDpadLeft: return @"◀"; case DmSwordHUDButtonDpadRight: return @"▶";
        case DmSwordHUDButtonMap: return @"🗺"; case DmSwordHUDButtonParty: return @"●";
        default: return @"";
    }
}

#pragma mark - Touch

- (void)setButton:(DmSwordHUDButton)b pressed:(BOOL)p {
    if (p == [self.pressed containsObject:@(b)]) return;
    if (p) [self.pressed addObject:@(b)]; else [self.pressed removeObject:@(b)];
    [self.delegate swordHUD:self button:b pressed:p];
    [self setNeedsDisplay];
}

- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    CGRect safe = self.safeRect;
    for (UITouch *t in touches) {
        CGPoint p = [t locationInView:self];
        BOOL handled = NO;
        // Smallest circle first so big A never steals X/Y/B; circular hitbox (no square corners)
        NSArray *sorted = [[self layout] sortedArrayUsingComparator:^NSComparisonResult(NSArray *a, NSArray *b){ return [a[3] compare:b[3]]; }];
        for (NSArray *item in sorted) {
            CGRect r = [self rectForItem:item in:safe];
            CGFloat rad = r.size.width * 0.575; // 15% hit-slop
            if (hypot(p.x - CGRectGetMidX(r), p.y - CGRectGetMidY(r)) <= rad) {
                DmSwordHUDButton b = [item[0] integerValue];
                self.touchButton[@((uintptr_t)t)] = @(b);
                [self setButton:b pressed:YES];
                handled = YES; break;
            }
        }
        if (handled) continue;
        if (!self.stickTouch && hypot(p.x - CGRectGetMidX([self joystickRectIn:safe]), p.y - CGRectGetMidY([self joystickRectIn:safe])) <= [self joystickRectIn:safe].size.width * 0.5 + 20) {
            self.stickTouch = t; [self updateStick:t];
        } else if (!self.cameraTouch && p.x > self.bounds.size.width * 0.45) {
            self.cameraTouch = t; self.cameraStart = p; // R-stick swipe
        }
        // touches elsewhere fall through conceptually: host may forward
        // to game touch screen if its classic layout does so.
    }
}

- (void)updateStick:(UITouch *)t {
    CGRect joy = [self joystickRectIn:self.safeRect];
    CGPoint c = CGPointMake(CGRectGetMidX(joy), CGRectGetMidY(joy));
    CGPoint p = [t locationInView:self];
    CGFloat maxR = joy.size.width * 0.30;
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
        if (t == self.stickTouch) [self updateStick:t];
        else if (t == self.cameraTouch) {
            CGPoint p = [t locationInView:self];
            CGFloat scale = 90.0; // points of swipe = full deflection; tune on device
            float x = MAX(-1, MIN(1, (p.x - self.cameraStart.x) / scale));
            float y = MAX(-1, MIN(1, -(p.y - self.cameraStart.y) / scale));
            [self.delegate swordHUD:self rightStickX:x y:y];
        }
        // buttons: keep held even if finger slides off (classic behaviour TBD)
    }
}

- (void)endTouches:(NSSet<UITouch *> *)touches {
    for (UITouch *t in touches) {
        NSNumber *b = self.touchButton[@((uintptr_t)t)];
        if (b) { [self.touchButton removeObjectForKey:@((uintptr_t)t)];
                 if (![self.touchButton.allValues containsObject:b])
                     [self setButton:b.integerValue pressed:NO]; }
        if (t == self.stickTouch) {
            self.stickTouch = nil; self.knobOffset = CGPointZero;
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
    [self.delegate swordHUD:self leftStickX:0 y:0];
    [self.delegate swordHUD:self rightStickX:0 y:0];
    [self setNeedsDisplay];
}

- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    // The gear circle is a window onto DmGamepad.m's classic menu button underneath
    // (front_ios.m attaches this HUD above the pad; dm_gamepad_hud_mode keeps the gear
    // centred under this circle): let that touch fall through so the in-game menu opens.
    CGRect safe = self.safeRect;
    CGRect gear = [self rectForItem:@[@(DmSwordHUDButtonGear), @0.500, @0.065, @0.11, @""] in:safe];
    if (CGRectContainsPoint(CGRectInset(gear, -6, -6), point)) return nil;
    return [super hitTest:point withEvent:event];
}
- (void)layoutSubviews { [super layoutSubviews]; [self setNeedsDisplay]; }
@end
