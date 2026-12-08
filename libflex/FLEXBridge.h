// SPDX-License-Identifier: BSD-3-Clause
//
//  FLEXBridge.h
//  libflex
//
//  A line-delimited JSON command socket that exposes FLEX's introspection to
//  an MCP server running on a paired Mac. Loopback peers (so: usbmuxd/iproxy)
//  are trusted; anything else needs the token set via `set_token`.
//

#import <Foundation/Foundation.h>

/// The block the device binds. FLEXBridgePortFirst is reserved for the
/// directory, which SpringBoard hosts: SpringBoard is not jetsammed, so that
/// one port is the only address on the device that outlives an app being
/// killed, relaunched or reinstalled. Apps bind the ports above it and tell the
/// directory where they are, so the Mac asks rather than scanning and guessing
/// from whoever answered.
#define FLEXBridgePortFirst 47300
#define FLEXBridgePortCount 16

NS_ASSUME_NONNULL_BEGIN

/// Handlers run on the main queue. Return a JSON-safe object, or nil plus *error.
typedef id _Nullable (^FLEXBridgeHandler)(NSDictionary *args, NSError *__autoreleasing _Nullable *error);

@interface FLEXBridge : NSObject

@property (nonatomic, readonly, class) FLEXBridge *sharedBridge;

/// The bound port, or 0 if nothing bound.
@property (nonatomic, readonly) uint16_t port;
/// YES in the process hosting the directory, which answers `apps`.
@property (nonatomic, readonly) BOOL isDirectory;
/// Non-loopback clients must present this. Nil means loopback-only.
@property (nonatomic, readonly, copy, nullable) NSString *token;

/// Binds the first free port in the range. Idempotent.
- (void)start;

/// Sets and persists the token that unlocks non-loopback (Wi-Fi) access.
/// Pass nil to lock it back down.
- (void)setRemoteToken:(nullable NSString *)token;

- (void)registerCommand:(NSString *)name handler:(FLEXBridgeHandler)handler;
- (nullable FLEXBridgeHandler)handlerForCommand:(NSString *)name;
@property (nonatomic, readonly) NSArray<NSString *> *commandNames;

@end

/// Defined in FLEXBridgeCommands.m
void FLEXBridgeRegisterCommands(FLEXBridge *bridge);

/// Whether this process is the one hosting the directory, which is SpringBoard.
/// The command file needs it to refuse what would cost the whole device rather
/// than one app.
BOOL FLEXBridgeHostsDirectory(void);

/// Shared helpers, used by the command file.
NSError *FLEXBridgeError(NSString *format, ...) NS_FORMAT_FUNCTION(1, 2);

/// Which command is running, so the on-device preview can caption itself with
/// it. Set by the bridge just before a handler runs; handlers are serial on the
/// main queue, so one value is enough.
void FLEXBridgeNoteCommand(NSString *_Nullable name);

NS_ASSUME_NONNULL_END
