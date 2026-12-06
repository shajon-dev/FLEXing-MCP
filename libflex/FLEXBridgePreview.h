// SPDX-License-Identifier: BSD-3-Clause
//
//  FLEXBridgePreview.h
//  libflex
//
//  The device's half of the bridge: a window that shows what the agent is
//  looking at, and does nothing else.
//
//  Nobody taps this. It carries no controls, takes no touches, and never has
//  to be dismissed: every MCP command refreshes it, so the phone always shows
//  the result of the last thing that was asked. That is the whole job.
//

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface FLEXBridgePreview : NSObject

@property (nonatomic, readonly, class) FLEXBridgePreview *shared;

/// Outline these views and say what produced them. Replaces whatever was up.
- (void)showViews:(NSArray<UIView *> *)views caption:(NSString *)caption;

/// Caption with no outlines, for a command that isn't about a view.
- (void)showCaption:(NSString *)caption;

- (void)clear;

/// Whether the preview draws at all. On by default; the UI is the point.
@property (nonatomic) BOOL enabled;

/// So the hierarchy walks can leave it out: an overlay of our own has no
/// business turning up in the app's view tree.
@property (nonatomic, readonly, nullable) UIWindow *window;

@end

NS_ASSUME_NONNULL_END
