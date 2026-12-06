// SPDX-License-Identifier: BSD-3-Clause
//
//  FLEXBridgePreview.m
//  libflex
//

#import "FLEXBridgePreview.h"

/// Non-interactive by construction. A window that returns nil from hitTest
/// cannot be tapped, cannot steal a touch from the app underneath, and cannot
/// be got wrong later by someone adding a control to it.
@interface FLEXBridgePreviewWindow : UIWindow
@end

@implementation FLEXBridgePreviewWindow
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    return nil;
}
@end

@interface FLEXBridgePreview ()
@property (nonatomic, nullable) UIWindow *window;
@property (nonatomic, nullable) UILabel *caption;
@property (nonatomic) NSMutableArray<UIView *> *outlines;
@property (nonatomic) NSArray<UIView *> *targets;
@property (nonatomic, nullable) CADisplayLink *follow;
@end

@implementation FLEXBridgePreview

+ (instancetype)shared {
    static FLEXBridgePreview *shared;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ shared = [FLEXBridgePreview new]; });
    return shared;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _enabled = YES;
        _outlines = [NSMutableArray new];
        _targets = @[];
    }
    return self;
}

#pragma mark - The window

static UIWindowScene *FLEXBridgeActiveScene(void) {
    UIWindowScene *fallback = nil;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) {
            continue;
        }
        if (scene.activationState == UISceneActivationStateForegroundActive) {
            return (UIWindowScene *)scene;
        }
        fallback = fallback ?: (UIWindowScene *)scene;
    }
    return fallback;
}

- (void)build {
    if (self.window) {
        return;
    }
    UIWindowScene *scene = FLEXBridgeActiveScene();
    UIWindow *window = scene
        ? [[FLEXBridgePreviewWindow alloc] initWithWindowScene:scene]
        : [[FLEXBridgePreviewWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];

    window.backgroundColor = UIColor.clearColor;
    window.userInteractionEnabled = NO;
    window.opaque = NO;
    // Above FLEX's own explorer, so the preview is never hidden behind it.
    window.windowLevel = UIWindowLevelStatusBar + 100;
    window.rootViewController = [UIViewController new];
    window.rootViewController.view.backgroundColor = UIColor.clearColor;
    window.rootViewController.view.userInteractionEnabled = NO;

    UILabel *caption = [UILabel new];
    caption.numberOfLines = 2;
    caption.font = [UIFont monospacedDigitSystemFontOfSize:12 weight:UIFontWeightSemibold];
    caption.textColor = UIColor.whiteColor;
    caption.backgroundColor = [UIColor colorWithWhite:0 alpha:0.78];
    caption.textAlignment = NSTextAlignmentCenter;
    caption.layer.cornerRadius = 7;
    caption.layer.masksToBounds = YES;
    caption.lineBreakMode = NSLineBreakByTruncatingMiddle;
    [window.rootViewController.view addSubview:caption];
    self.caption = caption;
    self.window = window;
}

- (void)layOutCaption {
    UIView *host = self.window.rootViewController.view;
    CGFloat inset = 10;
    CGFloat top = host.safeAreaInsets.top + 4;
    CGFloat width = CGRectGetWidth(host.bounds) - inset * 2;
    CGSize fits = [self.caption sizeThatFits:CGSizeMake(width - 16, CGFLOAT_MAX)];
    self.caption.frame = CGRectMake(inset, top, width, MIN(fits.height + 10, 46));
}

#pragma mark - Drawing

static UIColor *FLEXBridgePreviewColour(NSUInteger index) {
    static NSArray<UIColor *> *palette;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        palette = @[
            [UIColor colorWithRed:0.00 green:0.78 blue:0.42 alpha:1],
            [UIColor colorWithRed:0.99 green:0.55 blue:0.00 alpha:1],
            [UIColor colorWithRed:0.33 green:0.56 blue:1.00 alpha:1],
            [UIColor colorWithRed:0.93 green:0.26 blue:0.49 alpha:1],
            [UIColor colorWithRed:0.64 green:0.41 blue:0.94 alpha:1],
            [UIColor colorWithRed:0.95 green:0.80 blue:0.10 alpha:1],
        ];
    });
    return palette[index % palette.count];
}

- (void)removeOutlines {
    for (UIView *outline in self.outlines) {
        [outline removeFromSuperview];
    }
    [self.outlines removeAllObjects];
    self.targets = @[];
}

- (void)positionOutlines {
    UIView *host = self.window.rootViewController.view;
    NSUInteger count = MIN(self.targets.count, self.outlines.count);
    for (NSUInteger i = 0; i < count; i++) {
        UIView *target = self.targets[i];
        UIView *outline = self.outlines[i];
        if (!target.window) {
            outline.hidden = YES;
            continue;
        }
        CGRect inWindow = [target convertRect:target.bounds toView:nil];
        outline.hidden = NO;
        outline.frame = [host convertRect:inWindow fromView:nil];
        // A zero-size view would otherwise draw as nothing at all.
        if (CGRectIsEmpty(outline.frame)) {
            outline.frame = CGRectInset(outline.frame, -3, -3);
        }
    }
}

/// Views move: a scroll, a push, a keyboard. Gluing the outlines to them for a
/// few seconds is what makes this a live preview rather than a stale snapshot.
- (void)startFollowing {
    [self.follow invalidate];
    self.follow = [CADisplayLink displayLinkWithTarget:self selector:@selector(positionOutlines)];
    self.follow.preferredFramesPerSecond = 30;
    [self.follow addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
}

#pragma mark - API

- (void)showViews:(NSArray<UIView *> *)views caption:(NSString *)caption {
    if (!self.enabled) {
        return;
    }
    [self build];
    [self removeOutlines];

    UIView *host = self.window.rootViewController.view;
    NSArray<UIView *> *targets = views.count > 24 ? [views subarrayWithRange:NSMakeRange(0, 24)] : views;
    self.targets = targets;

    [targets enumerateObjectsUsingBlock:^(UIView *target, NSUInteger index, BOOL *stop) {
        UIColor *colour = FLEXBridgePreviewColour(index);
        UIView *outline = [UIView new];
        outline.userInteractionEnabled = NO;
        outline.backgroundColor = [colour colorWithAlphaComponent:0.16];
        outline.layer.borderColor = colour.CGColor;
        outline.layer.borderWidth = targets.count == 1 ? 2.5 : 1.5;
        [host addSubview:outline];
        [self.outlines addObject:outline];
    }];

    self.caption.text = caption ?: @"";
    self.caption.hidden = caption.length == 0;
    [self layOutCaption];
    [self positionOutlines];
    [self startFollowing];
    self.window.hidden = NO;
}

- (void)showCaption:(NSString *)caption {
    [self showViews:@[] caption:caption];
}

- (void)clear {
    [self.follow invalidate];
    self.follow = nil;
    [self removeOutlines];
    // Torn down, not hidden: FLEX's own hierarchy tree lists every window the
    // app has, hidden ones included, and the debugger's overlay has no business
    // showing up in a tree of the app. -build puts it back on the next preview.
    self.caption = nil;
    // Dropping our own reference is not enough. The scene holds its windows, and
    // reading self.window autoreleases it, so the overlay outlived this call:
    // long enough to pile up and to show as a row in FLEX's own tree, which is
    // built the moment after. Taken apart and drained here, it is gone when we
    // return, which is what the next walk and the next tree have to see.
    @autoreleasepool {
        UIWindow *window = self.window;
        self.window = nil;
        window.rootViewController = nil;
        window.hidden = YES;
        window.windowScene = nil;
    }
}

- (void)setEnabled:(BOOL)enabled {
    _enabled = enabled;
    if (!enabled) {
        [self clear];
    }
}

@end
