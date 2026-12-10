// SPDX-License-Identifier: BSD-3-Clause
//
//  FLEXBridgeCommands.m
//  libflex
//
//  Every command the bridge exposes. Handlers run on the main queue and must
//  return a JSON-safe object (or nil + *error).
//

#import "FLEXBridge.h"
#import "FLEXBridgePreview.h"
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <setjmp.h>
#import <signal.h>
#import <sys/sysctl.h>
#import <dlfcn.h>

#import "FLEXUtility.h"
#import "FLEXObjcInternal.h"
#import "FLEXMirror.h"
#import "FLEXProperty.h"
#import "FLEXIvar.h"
#import "FLEXMethod.h"
#import "FLEXProtocol.h"
#import "FLEXHeapEnumerator.h"
#import "FLEXObjectRef.h"
#import "FLEXManager.h"
#import "FLEXManager+Extensibility.h"
#import "FLEXNetworkRecorder.h"
#import "FLEXNetworkTransaction.h"
#import "FLEXOSLogController.h"
#import "FLEXManager+Private.h"
#import "FLEXExplorerViewController.h"
#import "FLEXExplorerToolbar.h"
#import "FLEXObjectExplorerFactory.h"
#import "FLEXObjectExplorerViewController.h"
#import "FLEXSystemLogMessage.h"
#import "FLEXPropertyAttributes.h"
#import "FLEXManager+Networking.h"
#import "FLEXTableViewController.h"
#import "FLEXNavigationController.h"

/// FLEXExplorerMode, which lives in the explorer's .m
static const NSUInteger FLEXBridgeModeSelect = 1;

/// The explorer keeps its selection state private, but driving that exact state
/// is the whole point of `select`: setting it is what draws the overlay, fills
/// the toolbar and lights up the arrows, same as a human tap.
@interface FLEXExplorerViewController (FLEXBridgePrivate)
- (UIView *)selectedView;
- (void)setSelectedView:(UIView *)view;
- (NSArray<UIView *> *)viewsAtTapPoint;
- (void)setViewsAtTapPoint:(NSArray<UIView *> *)views;
- (NSUInteger)currentMode;
- (void)setCurrentMode:(NSUInteger)mode;
- (void)updateOutlineViewsForSelectionPoint:(CGPoint)pointInWindow;
- (void)removeAndClearOutlineViews;
/// Presents FLEX's hierarchy tree at the current selection, or dismisses it if
/// something is already up. The same call the "views" toolbar button makes.
- (void)toggleViewsTool;
/// Puts a screen up over the app, replacing whatever the explorer already
/// shows. What the tree's ⓘ button does with an object explorer.
- (void)presentTool:(UINavigationController *(^)(void))future
         completion:(void (^)(void))completion;
@end

#pragma mark - Small helpers

static NSString *FLEXBridgeAddress(id object) {
    return object ? [NSString stringWithFormat:@"0x%llx", (unsigned long long)(uintptr_t)object] : nil;
}

/// The model identifier, e.g. "iPhone12,8". UIDevice.name is the device's own
/// name only for a system process: since iOS 16 a sandboxed app is handed the
/// generic model instead, so with two phones attached this is the field that
/// tells them apart.
/// The app's shared App Group containers. A search rooted at the home directory
/// cannot see them, so a tweak writing its trace into a group container looks
/// like a tweak that is not writing at all.
///
/// SecTask is public on macOS and hidden on iOS, but it is in the dylib, and the
/// entitlement is the only place the group ids are written down.
static NSArray<NSString *> *FLEXBridgeGroupContainers(void) {
    typedef struct __SecTask *TaskRef;
    static TaskRef (*createFromSelf)(CFAllocatorRef);
    static CFTypeRef (*copyEntitlement)(TaskRef, CFStringRef, CFErrorRef *);
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *security = dlopen("/System/Library/Frameworks/Security.framework/Security",
                                RTLD_LAZY);
        if (security) {
            createFromSelf = dlsym(security, "SecTaskCreateFromSelf");
            copyEntitlement = dlsym(security, "SecTaskCopyValueForEntitlement");
        }
    });

    NSMutableArray<NSString *> *paths = [NSMutableArray new];
    if (!createFromSelf || !copyEntitlement) {
        return paths;
    }
    TaskRef task = createFromSelf(NULL);
    if (!task) {
        return paths;
    }
    CFTypeRef groups = copyEntitlement(task, CFSTR("com.apple.security.application-groups"), NULL);
    CFRelease(task);
    if (groups) {
        if (CFGetTypeID(groups) == CFArrayGetTypeID()) {
            for (id group in (__bridge NSArray *)groups) {
                if (![group isKindOfClass:NSString.class]) {
                    continue;
                }
                NSURL *url = [NSFileManager.defaultManager
                    containerURLForSecurityApplicationGroupIdentifier:group];
                if (url.path) {
                    [paths addObject:url.path];
                }
            }
        }
        CFRelease(groups);
    }
    return paths;
}

static NSString *FLEXBridgeHardware(void) {
    char value[64] = {0};
    size_t size = sizeof(value);
    if (sysctlbyname("hw.machine", value, &size, NULL, 0) != 0) {
        return nil;
    }
    return [NSString stringWithUTF8String:value];
}

static NSInteger FLEXBridgeInt(NSDictionary *args, NSString *key, NSInteger fallback) {
    id value = args[key];
    return [value isKindOfClass:NSNumber.class] ? [value integerValue] : fallback;
}

static BOOL FLEXBridgeBool(NSDictionary *args, NSString *key, BOOL fallback) {
    id value = args[key];
    return [value isKindOfClass:NSNumber.class] ? [value boolValue] : fallback;
}

static NSString *FLEXBridgeString(NSDictionary *args, NSString *key) {
    id value = args[key];
    return [value isKindOfClass:NSString.class] && [value length] ? value : nil;
}

static NSDictionary *FLEXBridgeRectDict(CGRect rect) {
    return @{
        @"x": @(rect.origin.x), @"y": @(rect.origin.y),
        @"width": @(rect.size.width), @"height": @(rect.size.height)
    };
}

/// Hex-encodes a pointer-sized blob we can't describe any better.
static NSString *FLEXBridgeHex(const void *bytes, NSUInteger length) {
    NSMutableString *hex = [NSMutableString stringWithString:@"0x"];
    const uint8_t *b = bytes;
    for (NSUInteger i = 0; i < length; i++) {
        [hex appendFormat:@"%02x", b[i]];
    }
    return hex;
}

#pragma mark - Object resolution

/// Accepts "0x7f...", or one of a few aliases so a caller can get started
/// without an address in hand.
static id FLEXBridgeResolve(id spec, NSError **error) {
    if ([spec isKindOfClass:NSDictionary.class]) {
        spec = spec[@"address"] ?: spec[@"class"];
    }
    if (![spec isKindOfClass:NSString.class] || ![spec length]) {
        *error = FLEXBridgeError(@"expected an address string");
        return nil;
    }

    NSString *text = spec;
    if ([text isEqualToString:@"app"]) {
        return UIApplication.sharedApplication;
    }
    if ([text isEqualToString:@"keyWindow"]) {
        return FLEXUtility.appKeyWindow;
    }
    if ([text isEqualToString:@"rootViewController"]) {
        return FLEXUtility.appKeyWindow.rootViewController;
    }
    if ([text isEqualToString:@"topViewController"]) {
        return [FLEXUtility topViewControllerInWindow:FLEXUtility.appKeyWindow];
    }
    if ([text isEqualToString:@"userDefaults"]) {
        return NSUserDefaults.standardUserDefaults;
    }
    if ([text isEqualToString:@"bundle"]) {
        return NSBundle.mainBundle;
    }
    if (![text hasPrefix:@"0x"]) {
        Class cls = NSClassFromString(text);
        if (cls) {
            return cls;
        }
        *error = FLEXBridgeError(@"'%@' is neither an address nor a known class", text);
        return nil;
    }

    unsigned long long pointer = 0;
    NSScanner *scanner = [NSScanner scannerWithString:[text substringFromIndex:2]];
    if (![scanner scanHexLongLong:&pointer] || pointer == 0) {
        *error = FLEXBridgeError(@"could not parse address '%@'", text);
        return nil;
    }

    void *raw = (void *)(uintptr_t)pointer;
    if (!FLEXPointerIsValidObjcObject(raw)) {
        *error = FLEXBridgeError(@"%@ is not a live object (freed, or never was one)", text);
        return nil;
    }
    return (__bridge id)raw;
}

static NSString *FLEXBridgeRunningCommand = nil;

void FLEXBridgeNoteCommand(NSString *name) {
    FLEXBridgeRunningCommand = [name copy];
}

/// Every command that lands on a view says so on the phone, without being
/// asked and without anything to dismiss. That is what the device UI is for
/// here: an instant preview of what the agent just looked at, nothing else.
/// Pass preview=false on a call that should leave the screen alone.
static void FLEXBridgePreviewShow(NSDictionary *args, NSArray<UIView *> *views, NSString *format, ...)
    NS_FORMAT_FUNCTION(3, 4);
static void FLEXBridgePreviewShow(NSDictionary *args, NSArray<UIView *> *views, NSString *format, ...) {
    if (args[@"preview"] && ![args[@"preview"] boolValue]) {
        return;
    }
    va_list list;
    va_start(list, format);
    NSString *caption = [[NSString alloc] initWithFormat:format arguments:list];
    va_end(list);
    [FLEXBridgePreview.shared showViews:views ?: @[] caption:caption];
}

/// The object a command resolved, drawn on the phone with the command's own
/// name. Covers get, set, call, details, highlight and the rest in one place,
/// so no command can quietly fail to show its work.
static void FLEXBridgePreviewObject(NSDictionary *args, id object, NSString *detail) {
    UIView *view = nil;
    if ([object isKindOfClass:UIView.class]) {
        view = object;
    } else if ([object isKindOfClass:UIViewController.class]) {
        view = [(UIViewController *)object viewIfLoaded];
    }
    NSString *name = view ? NSStringFromClass(view.class)
                          : (object ? NSStringFromClass([object class]) : @"nothing");
    FLEXBridgePreviewShow(args, view ? @[view] : @[], @"%@%@ - %@",
                          FLEXBridgeRunningCommand ?: @"", detail ? detail : @"", name);
}

static id FLEXBridgeTarget(NSDictionary *args, NSError **error) {
    id target = FLEXBridgeResolve(args[@"address"] ?: args[@"target"] ?: @"keyWindow", error);
    if (target && !(error && *error)) {
        FLEXBridgePreviewObject(args, target, nil);
    }
    return target;
}

#pragma mark - Value serialization

static id FLEXBridgeSummarize(id value, NSInteger depth);
/// Defined with the signal guard further down; needed here to call into CK.
static id FLEXBridgeSafeValue(id (^read)(void));

/// One case-insensitive substring test, used by every command that searches.
static BOOL FLEXBridgeMatches(NSString *haystack, NSString *needle) {
    if (!needle.length) {
        return YES;
    }
    return haystack.length &&
        [haystack rangeOfString:needle options:NSCaseInsensitiveSearch].location != NSNotFound;
}


/// Per-app, like the token, and it has to be a file: a walk that kills the
/// process leaves no reply and no memory to remember it in.
static NSString *FLEXBridgeClassWalkMarkPath(void) {
    NSString *caches = NSSearchPathForDirectoriesInDomains(
        NSCachesDirectory, NSUserDomainMask, YES
    ).firstObject;
    return [caches stringByAppendingPathComponent:@"flexbridge.classwalk"];
}

/// Run a walk over every loaded class, refusing one that has killed this app.
///
/// objc_copyClassList realizes every class, and realizing a Swift class can
/// resolve a symbolic type reference that hits a Swift fatalError. That calls
/// abort: there is no exception to catch and no class to skip, because the
/// process is gone inside libobjc. Reported from Messenger during a call, where
/// RTCAndSpark resolves its plugin entry types lazily and realizing them aborts.
///
/// Neither obvious repair works. objc_getClassList realizes exactly the same
/// set, and longjmping out of a SIGABRT handler would leave libobjc's runtime
/// lock held, which trades a crash for a process that hangs on its next class
/// lookup. So the guard is to notice rather than to survive: the mark is written
/// before the walk and removed after it returns, and finding one on the way in
/// means the last attempt never came back.
static id FLEXBridgeGuardedClassWalk(NSDictionary *args, NSError **error, id (^walk)(void)) {
    // SpringBoard first, because its death is not one app's: the walk aborted it
    // on an iPhone SE and the phone crash-looped into safe mode. Every other app
    // gets one chance and is then remembered; SpringBoard never gets the first.
    if (FLEXBridgeHostsDirectory() && !FLEXBridgeBool(args, @"force", NO)) {
        *error = FLEXBridgeError(
            @"this reads every loaded class, and doing that in SpringBoard costs the "
             "whole phone rather than one app: realizing a Swift class can abort the "
             "process, and a SpringBoard that keeps aborting puts the device into safe "
             "mode. Measured on an iPhone SE. Ask an ordinary app instead, or use "
             "find_views and element_details here, which do not read the class list"
        );
        return nil;
    }

    NSString *path = FLEXBridgeClassWalkMarkPath();
    if ([NSFileManager.defaultManager fileExistsAtPath:path] &&
        !FLEXBridgeBool(args, @"force", NO)) {
        *error = FLEXBridgeError(
            @"this reads every loaded class, and that killed this app the last time: "
             "realizing a Swift class can abort the process from inside libobjc, which "
             "nothing in here can catch. inspect_class with an exact name, find_views "
             "and element_details answer most of the same questions without walking the "
             "class list. Pass force=true to walk anyway and risk the app"
        );
        return nil;
    }
    [@"" writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
    id value = walk();
    [NSFileManager.defaultManager removeItemAtPath:path error:nil];
    return value;
}


/// Turns any ObjC value into something JSON can carry, keeping the address so
/// the caller can drill in with `describe`.
/// How many objects handed back by a command stay retained.
static const NSUInteger FLEXBridgeKeepAliveCount = 256;

/// Keep an object alive long enough for the next command to use its address.
///
/// A command's return value is usually autoreleased, and the agent reads the
/// reply, then sends a second command: by then the pool has drained. The
/// address now points at freed memory, FLEXPointerIsValidObjcObject cannot tell
/// (the isa is still intact right after a free, so the check passes) and the
/// message kills the process. Asking SpringBoard for an LSApplicationProxy and
/// then for its applicationType resprings the phone, which is how this was
/// found. Capped, so it is a grace period rather than a leak, and only for what
/// a reply actually hands out, so a hierarchy walk does not pin the tree.
static NSString *FLEXBridgeKeepAlive(id object) {
    static NSMutableArray *recent = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ recent = [NSMutableArray new]; });

    if (object && !object_isClass(object)) {
        @synchronized (recent) {
            [recent addObject:object];
            if (recent.count > FLEXBridgeKeepAliveCount) {
                [recent removeObjectsInRange:NSMakeRange(0, recent.count - FLEXBridgeKeepAliveCount)];
            }
        }
    }
    return FLEXBridgeAddress(object);
}

static id FLEXBridgeSummarize(id value, NSInteger depth) {
    if (!value) {
        return NSNull.null;
    }
    if ([value isKindOfClass:NSString.class]) {
        NSString *string = value;
        return string.length > 4096 ? [string substringToIndex:4096] : string;
    }
    if ([value isKindOfClass:NSNumber.class]) {
        NSNumber *number = value;
        double d = number.doubleValue;
        // JSON has no NaN/Inf; keep them readable instead of failing the reply.
        return isfinite(d) ? number : [number stringValue];
    }
    if ([value isKindOfClass:NSNull.class]) {
        return NSNull.null;
    }

    if (depth <= 0) {
        return @{
            @"__class": NSStringFromClass([value class]),
            @"__address": FLEXBridgeKeepAlive(value) ?: NSNull.null
        };
    }

    if ([value isKindOfClass:NSArray.class] || [value isKindOfClass:NSSet.class]) {
        NSMutableArray *out = [NSMutableArray new];
        NSInteger budget = 200;
        for (id element in value) {
            if (budget-- <= 0) {
                [out addObject:@"...truncated"];
                break;
            }
            [out addObject:FLEXBridgeSummarize(element, depth - 1)];
        }
        return out;
    }
    if ([value isKindOfClass:NSDictionary.class]) {
        NSMutableDictionary *out = [NSMutableDictionary new];
        NSInteger budget = 200;
        for (id key in value) {
            if (budget-- <= 0) {
                out[@"...truncated"] = @YES;
                break;
            }
            NSString *name = [key isKindOfClass:NSString.class] ? key : [key description];
            out[name ?: @"(nil key)"] = FLEXBridgeSummarize([value objectForKey:key], depth - 1);
        }
        return out;
    }
    if ([value isKindOfClass:NSDate.class] || [value isKindOfClass:NSURL.class]) {
        return [value description];
    }

    // A frame, a centre, safe-area insets and a transform are among the most
    // asked-for values on a view, and every one of them is an NSValue. Left to
    // the generic branch below they came back as
    // {"__class":"NSConcreteValue","description":"NSRect: {{0, 0}, {390, 844}}"},
    // which an agent can only use by parsing that string: and which is not the
    // shape `set` accepts either. Unbox them into exactly that shape, so a value
    // read here can be written straight back.
    if ([value isKindOfClass:NSValue.class]) {
        NSValue *boxed = value;
        const char *encoded = boxed.objCType ?: "";
        if (strcmp(encoded, @encode(CGRect)) == 0) {
            CGRect r = boxed.CGRectValue;
            return @{ @"type": @"rect", @"x": @(r.origin.x), @"y": @(r.origin.y),
                      @"width": @(r.size.width), @"height": @(r.size.height) };
        }
        if (strcmp(encoded, @encode(CGPoint)) == 0) {
            CGPoint pt = boxed.CGPointValue;
            return @{ @"type": @"point", @"x": @(pt.x), @"y": @(pt.y) };
        }
        if (strcmp(encoded, @encode(CGSize)) == 0) {
            CGSize size = boxed.CGSizeValue;
            return @{ @"type": @"size", @"width": @(size.width), @"height": @(size.height) };
        }
        if (strcmp(encoded, @encode(UIEdgeInsets)) == 0) {
            UIEdgeInsets i = boxed.UIEdgeInsetsValue;
            return @{ @"type": @"insets", @"top": @(i.top), @"left": @(i.left),
                      @"bottom": @(i.bottom), @"right": @(i.right) };
        }
        if (strcmp(encoded, @encode(CGAffineTransform)) == 0) {
            CGAffineTransform t = boxed.CGAffineTransformValue;
            return @{ @"type": @"transform", @"a": @(t.a), @"b": @(t.b), @"c": @(t.c),
                      @"d": @(t.d), @"tx": @(t.tx), @"ty": @(t.ty),
                      @"isIdentity": @(CGAffineTransformIsIdentity(t)) };
        }
        if (strcmp(encoded, @encode(NSRange)) == 0) {
            NSRange range = boxed.rangeValue;
            return @{ @"type": @"range", @"location": @(range.location), @"length": @(range.length) };
        }
        // Anything else still falls through to the generic description below.
    }

    if ([value isKindOfClass:UIColor.class]) {
        CGFloat r = 0, g = 0, b = 0, a = 0;
        if ([(UIColor *)value getRed:&r green:&g blue:&b alpha:&a]) {
            return @{
                @"type": @"color", @"r": @(r), @"g": @(g), @"b": @(b), @"a": @(a),
                @"hex": [NSString stringWithFormat:@"#%02X%02X%02X",
                         (unsigned)roundf(MAX(0, MIN(1, r)) * 255),
                         (unsigned)roundf(MAX(0, MIN(1, g)) * 255),
                         (unsigned)roundf(MAX(0, MIN(1, b)) * 255)]
            };
        }
        // Pattern and catalog colours have no RGB components; describe them.
    }
    if ([value isKindOfClass:NSData.class]) {
        NSData *data = value;
        return @{ @"__class": @"NSData", @"length": @(data.length),
                  @"base64": [[data subdataWithRange:NSMakeRange(0, MIN(data.length, 4096u))]
                              base64EncodedStringWithOptions:0] };
    }

    BOOL isClass = object_isClass(value);
    NSMutableDictionary *out = [@{
        @"__class": isClass ? @"Class" : NSStringFromClass([value class]),
        @"__address": FLEXBridgeKeepAlive(value) ?: NSNull.null
    } mutableCopy];
    if (isClass) {
        out[@"name"] = NSStringFromClass(value);
    }
    @try {
        NSString *description = [value description];
        if (description.length > 2048) {
            description = [description substringToIndex:2048];
        }
        out[@"description"] = description ?: @"(nil)";
    } @catch (NSException *exception) {
        out[@"description"] = [NSString stringWithFormat:@"(-description threw %@)", exception.name];
    }
    return out;
}

/// An NSValue of exactly this struct, laid out from an ordered array of numbers.
///
/// The encoding already says what is wanted: {CGAffineTransform=dddddd} is six
/// doubles, and naming each struct by hand would be work the type is doing
/// already. CATransform3D, CGVector, UIOffset, NSRange and CMTime all arrive the
/// same way, and an array is the shape a caller reaches for first.
///
/// This matters most in a ComponentKit app, where setting a frame is reverted
/// before the next call and a transform is the only change that survives a
/// re-mount: without this, the one lever that sticks could not be expressed.
static NSValue *FLEXBridgeStructFromScalars(const char *encoding, NSArray *scalars,
                                            NSError **error) {
    const char *fields = strchr(encoding, '=');
    if (!fields) {
        *error = FLEXBridgeError(@"%s carries no field types, so an array of numbers "
                                  "cannot be laid out into it", encoding);
        return nil;
    }

    NSUInteger total = 0;
    NSGetSizeAndAlignment(encoding, &total, NULL);
    if (!total) {
        *error = FLEXBridgeError(@"%s has no size the runtime will report", encoding);
        return nil;
    }
    void *buffer = calloc(1, total);
    NSUInteger offset = 0;
    NSUInteger taken = 0;

    for (const char *field = fields + 1; *field && *field != '}'; field++) {
        if (!strchr("cCsSiIlLqQfdB", *field)) {
            free(buffer);
            *error = FLEXBridgeError(@"%s holds a field of type '%c'; only a struct of "
                                      "plain numbers can be built from an array",
                                     encoding, *field);
            return nil;
        }
        if (taken >= scalars.count) {
            free(buffer);
            *error = FLEXBridgeError(@"%s wants more numbers than the %lu given",
                                     encoding, (unsigned long)scalars.count);
            return nil;
        }
        id entry = scalars[taken];
        if (![entry isKindOfClass:NSNumber.class]) {
            free(buffer);
            *error = FLEXBridgeError(@"%s wants numbers; item %lu is %@", encoding,
                                     (unsigned long)taken, [entry class]);
            return nil;
        }

        char one[2] = { *field, 0 };
        NSUInteger size = 0, align = 1;
        NSGetSizeAndAlignment(one, &size, &align);
        offset = align ? (offset + align - 1) / align * align : offset;
        void *slot = (uint8_t *)buffer + offset;
        NSNumber *number = entry;
        switch (*field) {
            // Integers go through longLongValue: a doubleValue round trip loses
            // the low bits of anything past 2^53, and CMTime counts in those.
            case 'c': *(char *)slot = (char)number.longLongValue; break;
            case 'C': *(unsigned char *)slot = (unsigned char)number.longLongValue; break;
            case 'B': *(bool *)slot = number.boolValue; break;
            case 's': *(short *)slot = (short)number.longLongValue; break;
            case 'S': *(unsigned short *)slot = (unsigned short)number.longLongValue; break;
            case 'i': *(int *)slot = (int)number.longLongValue; break;
            case 'I': *(unsigned int *)slot = (unsigned int)number.longLongValue; break;
            case 'l': *(long *)slot = (long)number.longLongValue; break;
            case 'L': *(unsigned long *)slot = (unsigned long)number.unsignedLongLongValue; break;
            case 'q': *(long long *)slot = number.longLongValue; break;
            case 'Q': *(unsigned long long *)slot = number.unsignedLongLongValue; break;
            case 'f': *(float *)slot = number.floatValue; break;
            case 'd': *(double *)slot = number.doubleValue; break;
        }
        offset += size;
        taken++;
    }

    if (taken != scalars.count) {
        free(buffer);
        *error = FLEXBridgeError(@"%s takes %lu numbers; %lu were given", encoding,
                                 (unsigned long)taken, (unsigned long)scalars.count);
        return nil;
    }
    NSValue *value = [NSValue valueWithBytes:buffer objCType:encoding];
    free(buffer);
    return value;
}

/// The struct encoding of a member, so an array can be laid out into it without
/// the caller naming the type. The property first, then the ivar: a struct
/// written straight to an ivar is the fallback `set` already has.
static NSString *FLEXBridgeStructEncodingFor(Class cls, NSString *name) {
    for (Class step = cls; step; step = class_getSuperclass(step)) {
        objc_property_t property = class_getProperty(step, name.UTF8String);
        if (property) {
            char *declared = property_copyAttributeValue(property, "T");
            NSString *encoding = declared ? @(declared) : nil;
            free(declared);
            return [encoding hasPrefix:@"{"] ? encoding : nil;
        }
    }
    FLEXIvar *ivar = [FLEXIvar named:name onClass:cls]
        ?: [FLEXIvar named:[@"_" stringByAppendingString:name] onClass:cls];
    NSString *encoding = ivar.typeEncoding;
    return [encoding hasPrefix:@"{"] ? encoding : nil;
}

/// The inverse: a JSON argument becomes an ObjC object.
static id FLEXBridgeUnbox(id json, NSError **error) {
    if (!json || [json isKindOfClass:NSNull.class]) {
        return nil;
    }
    if ([json isKindOfClass:NSString.class] || [json isKindOfClass:NSNumber.class] ||
        [json isKindOfClass:NSArray.class]) {
        return json;
    }
    if ([json isKindOfClass:NSDictionary.class]) {
        NSDictionary *spec = json;
        NSString *type = FLEXBridgeString(spec, @"type");

        if (spec[@"address"] || spec[@"class"]) {
            return FLEXBridgeResolve(spec, error);
        }
        if ([type isEqualToString:@"rect"]) {
            return [NSValue valueWithCGRect:CGRectMake(
                [spec[@"x"] doubleValue], [spec[@"y"] doubleValue],
                [spec[@"width"] doubleValue], [spec[@"height"] doubleValue])];
        }
        if ([type isEqualToString:@"point"]) {
            return [NSValue valueWithCGPoint:CGPointMake(
                [spec[@"x"] doubleValue], [spec[@"y"] doubleValue])];
        }
        if ([type isEqualToString:@"size"]) {
            return [NSValue valueWithCGSize:CGSizeMake(
                [spec[@"width"] doubleValue], [spec[@"height"] doubleValue])];
        }
        if ([type isEqualToString:@"insets"]) {
            return [NSValue valueWithUIEdgeInsets:UIEdgeInsetsMake(
                [spec[@"top"] doubleValue], [spec[@"left"] doubleValue],
                [spec[@"bottom"] doubleValue], [spec[@"right"] doubleValue])];
        }
        if ([type isEqualToString:@"color"]) {
            return [UIColor colorWithRed:[spec[@"r"] doubleValue] green:[spec[@"g"] doubleValue]
                                   blue:[spec[@"b"] doubleValue]
                                  alpha:spec[@"a"] ? [spec[@"a"] doubleValue] : 1.0];
        }
        if ([type isEqualToString:@"dictionary"]) {
            return spec[@"value"];
        }
        *error = FLEXBridgeError(@"don't know how to build a value from %@. A struct "
                                  "with no name here, a transform among them, is an "
                                  "ordered array of its numbers instead: the member's "
                                  "own type says how to lay it out", spec);
        return nil;
    }
    *error = FLEXBridgeError(@"unsupported argument %@", json);
    return nil;
}

#pragma mark - View tree

/// Text a view carries, whatever kind of view it is.
static NSString *FLEXBridgeViewText(UIView *view) {
    if ([view isKindOfClass:UIButton.class]) {
        return [(UIButton *)view currentTitle];
    }
    if ([view respondsToSelector:@selector(text)]) {
        id text = [view valueForKey:@"text"];
        return [text isKindOfClass:NSString.class] ? text : nil;
    }
    return nil;
}

/// Whether this view alone would show, ignoring its ancestors. The tree walk
/// descends from a window, so by the time it asks, the ancestors have answered.
static BOOL FLEXBridgeViewIsVisibleHere(UIView *view) {
    return !view.hidden && view.alpha > 0.01 &&
        view.bounds.size.width > 0 && view.bounds.size.height > 0;
}

/// Why `view` is not on screen, or nil when it is, with the view at fault in
/// `blocker`. Asking only about the view itself is the wrong question: a label
/// inside a hidden container is not visible, however visible the label is.
static NSString *FLEXBridgeHiddenBecause(UIView *view, UIView **blocker) {
    for (UIView *node = view; node; node = node.superview) {
        NSString *reason = nil;
        if (node.hidden) {
            reason = @"hidden";
        } else if (node.alpha <= 0.01) {
            reason = @"alpha is 0";
        } else if (node.bounds.size.width <= 0 || node.bounds.size.height <= 0) {
            reason = @"zero size";
        } else if (!node.superview && ![node isKindOfClass:UIWindow.class]) {
            reason = @"not in a window";
        }
        if (reason) {
            if (blocker) {
                *blocker = node;
            }
            return node == view ? reason
                : [NSString stringWithFormat:@"an ancestor %@ (%@)", reason,
                   NSStringFromClass(node.class)];
        }
    }
    return nil;
}

static BOOL FLEXBridgeViewIsVisible(UIView *view) {
    return FLEXBridgeHiddenBecause(view, NULL) == nil;
}

typedef struct {
    NSInteger remaining;   // node budget, shared across the whole walk
    NSInteger maxDepth;
    BOOL includeHidden;
    BOOL includeText;
    NSInteger hiddenSkipped;            // so the reply can admit what it dropped
    __unsafe_unretained NSString *ckOwner;  // nearest ComponentKit ancestor
} FLEXBridgeWalk;

/// ComponentKit mounts and unmounts plain UIViews, so twenty levels of UIView
/// inside UIView say nothing about who owns them or what will reset them.
///
/// A hosting view is one conforming to CKInspectableView, which is the test CK
/// itself uses; the class prefix is kept only for a hosting view that does not
/// conform.
static BOOL FLEXBridgeIsComponentKitClass(Class cls) {
    Protocol *inspectable = NSProtocolFromString(@"CKInspectableView");
    if (inspectable && [cls conformsToProtocol:inspectable]) {
        return YES;
    }
    NSString *name = NSStringFromClass(cls);
    return [name hasPrefix:@"CK"] || [name hasPrefix:@"FBComponent"];
}

/// The class of the component mounted in this view, or nil.
///
/// Read out of the ivar, never by calling -mountedLayout. RCLayout holds a
/// shared_ptr<const std::vector<RCLayoutChild>>, so the getter returns it by
/// value and nothing here can run its destructor: every node inspected leaked a
/// reference to a whole layout tree, which on a feed mounting thousands of
/// components is not small, and calling into CK on a view that is mid-mount can
/// trap. Reading the slot copies nothing and runs none of the app's code.
///
/// The first field is the component:
///   {RCLayout=@{CGSize=dd}{shared_ptr<const std::vector<RCLayoutChild>>=...}@}
/// The encoding is checked before the pointer is read, so a reordered struct
/// says nothing rather than handing back whatever now sits in the first slot.
/// The component is not retained by the view, so it is validated before being
/// messaged and nothing is kept.
static BOOL FLEXBridgeIsLayoutEncoding(const char *type) {
    if (!type || type[0] != '{') {
        return NO;
    }
    const char *equals = strchr(type, '=');
    if (!equals || (strncmp(type, "{RCLayout=", 10) != 0 &&
                    strncmp(type, "{CKComponentLayout=", 19) != 0)) {
        return NO;
    }
    // A field name is quoted ahead of its type when the encoding carries names.
    const char *field = equals + 1;
    if (*field == '"') {
        const char *close = strchr(field + 1, '"');
        if (!close) {
            return NO;
        }
        field = close + 1;
    }
    return *field == '@';
}

static NSString *FLEXBridgeMountedComponent(UIView *view, BOOL *hasLayout) {
    Ivar layout = NULL;
    for (Class cls = view.class; cls && !layout; cls = class_getSuperclass(cls)) {
        unsigned int count = 0;
        Ivar *ivars = class_copyIvarList(cls, &count);
        for (unsigned int i = 0; i < count; i++) {
            if (FLEXBridgeIsLayoutEncoding(ivar_getTypeEncoding(ivars[i]))) {
                layout = ivars[i];
                break;
            }
        }
        free(ivars);
    }
    if (!layout) {
        return nil;
    }
    *hasLayout = YES;

    void *slot = (uint8_t *)(__bridge void *)view + ivar_getOffset(layout);
    return FLEXBridgeSafeValue(^id{
        void *first = *(void **)slot;
        if (!first || !FLEXPointerIsValidObjcObject(first)) {
            return nil;
        }
        return NSStringFromClass([(__bridge id)first class]);
    });
}

/// Stamp a node with what ComponentKit says about this view, and hand back the
/// component subtree it sits in.
///
/// `componentOwner` is only ever a component class. It used to fall back to the
/// view's own class when no component could be read, which reads as "this is the
/// component": a session looking for the component that mounts a Reels card was
/// handed CKAnimationComponentPassthroughView, a view class, and went hunting
/// for a component by that name. A ComponentKit view with nothing readable now
/// says that instead of claiming to be a root.
static NSString *FLEXBridgeStampComponentKit(UIView *view,
                                             NSMutableDictionary *node,
                                             NSString *inherited) {
    NSString *owner = inherited;
    if (FLEXBridgeIsComponentKitClass(view.class)) {
        BOOL hasLayout = NO;
        NSString *component = FLEXBridgeMountedComponent(view, &hasLayout);
        if (component) {
            node[@"componentRoot"] = @YES;
            node[@"mountedComponent"] = component;
            owner = component;
        } else if (hasLayout) {
            // A modern ComponentKit app is largely C++ components with no
            // registered ObjC class, so there is often no name to give even
            // with the layout in hand. Saying which of the two it is saves the
            // reader deciding whether to keep looking.
            node[@"componentView"] = @"ComponentKit mounts this, but its component is "
                                      "not an Objective-C object: either a C++ component, "
                                      "of which a modern ComponentKit app has many, or "
                                      "nothing is mounted here at the moment";
        } else {
            node[@"componentView"] = @"ComponentKit's by name, but not a hosting view: "
                                      "there is no mounted layout here to read, so the "
                                      "component is on an ancestor";
        }
    }
    if (owner) {
        node[@"componentOwner"] = owner;
    }
    return owner;
}

static NSDictionary *FLEXBridgeViewNode(UIView *view, NSInteger depth, FLEXBridgeWalk *walk) {
    if (walk->remaining-- <= 0) {
        return @{ @"truncated": @YES };
    }

    NSMutableDictionary *node = [@{
        @"address": FLEXBridgeAddress(view),
        @"class": NSStringFromClass(view.class),
        @"frame": FLEXBridgeRectDict(view.frame)
    } mutableCopy];

    if (!FLEXBridgeViewIsVisibleHere(view)) {
        node[@"visible"] = @NO;
        if (view.hidden) node[@"hidden"] = @YES;
        if (view.alpha <= 0.01) node[@"alpha"] = @(view.alpha);
    }
    if (view.tag != 0) {
        node[@"tag"] = @(view.tag);
    }
    // Which window is in front is a number, not an ordering you can read off
    // the roots: a call screen sits above the app's own windows by level, and
    // the tree used to say only that both existed.
    if ([view isKindOfClass:UIWindow.class]) {
        UIWindow *window = (UIWindow *)view;
        node[@"windowLevel"] = @(window.windowLevel);
        if (window.isKeyWindow) {
            node[@"keyWindow"] = @YES;
        }
    }
    if (view.accessibilityIdentifier.length) {
        node[@"accessibilityIdentifier"] = view.accessibilityIdentifier;
    }
    if (view.accessibilityLabel.length) {
        node[@"accessibilityLabel"] = view.accessibilityLabel;
    }
    if (walk->includeText) {
        NSString *text = FLEXBridgeViewText(view);
        if (text.length) {
            node[@"text"] = text.length > 512 ? [text substringToIndex:512] : text;
        }
    }
    // Where this view sits in the controller tree is usually the first thing
    // you want to know, so name the controller that owns it.
    UIViewController *controller = [FLEXUtility viewControllerForView:view];
    if (controller) {
        node[@"viewController"] = NSStringFromClass(controller.class);
        node[@"viewControllerAddress"] = FLEXBridgeAddress(controller);
    }

    if (depth >= walk->maxDepth) {
        if (view.subviews.count) {
            node[@"subviewCount"] = @(view.subviews.count);
            node[@"truncated"] = @YES;
        }
        return node;
    }

    NSMutableArray *children = [NSMutableArray new];
    NSString *outerOwner = walk->ckOwner;
    walk->ckOwner = FLEXBridgeStampComponentKit(view, node, walk->ckOwner);
    for (UIView *subview in view.subviews) {
        if (!walk->includeHidden && subview.hidden) {
            walk->hiddenSkipped++;
            continue;
        }
        [children addObject:FLEXBridgeViewNode(subview, depth + 1, walk)];
    }
    walk->ckOwner = outerOwner;
    if (children.count) {
        node[@"subviews"] = children;
    }
    return node;
}

static NSDictionary *FLEXBridgeControllerNode(UIViewController *controller, NSInteger depth) {
    NSMutableDictionary *node = [@{
        @"address": FLEXBridgeAddress(controller),
        @"class": NSStringFromClass(controller.class),
        @"viewLoaded": @(controller.isViewLoaded),
        @"visible": @(controller.viewIfLoaded.window != nil)
    } mutableCopy];

    if (controller.isViewLoaded) {
        node[@"viewAddress"] = FLEXBridgeAddress(controller.view);
        node[@"frame"] = FLEXBridgeRectDict(controller.view.frame);
    }
    if (controller.title.length) {
        node[@"title"] = controller.title;
    }
    if (depth <= 0) {
        return node;
    }

    NSMutableArray *children = [NSMutableArray new];
    for (UIViewController *child in controller.childViewControllers) {
        [children addObject:FLEXBridgeControllerNode(child, depth - 1)];
    }
    if (children.count) {
        node[@"children"] = children;
    }
    if (controller.presentedViewController) {
        node[@"presented"] = FLEXBridgeControllerNode(controller.presentedViewController, depth - 1);
    }
    return node;
}

#pragma mark - Images

/// Composites every window, so the result matches what's actually on screen.
/// Layers the renderer cannot draw.
///
/// A capture walks the layer tree and composites what Core Animation holds, so a
/// layer whose contents live on the GPU or in another process has nothing there
/// and comes back as a hole. An empty area that is a capture limit and an empty
/// area that is an empty screen looked identical in the reply, which cost a
/// session three trips back to its user to ask what was on the phone.
static BOOL FLEXBridgeLayerCannotRender(CALayer *layer) {
    static NSArray<NSString *> *names = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        names = @[@"AVPlayerLayer", @"AVSampleBufferDisplayLayer", @"CAMetalLayer",
                  @"CAEAGLLayer", @"CALayerHost", @"CARemoteLayer"];
    });
    for (NSString *name in names) {
        Class cls = NSClassFromString(name);
        if (cls && [layer isKindOfClass:cls]) {
            return YES;
        }
    }
    return NO;
}

static void FLEXBridgeCollectBlankRegions(UIView *view, NSMutableArray *out) {
    if (view.hidden || view.alpha < 0.01 || out.count >= 32) {
        return;
    }
    if (FLEXBridgeLayerCannotRender(view.layer)) {
        [out addObject:@{ @"class": NSStringFromClass(view.class),
                          @"layer": NSStringFromClass(view.layer.class),
                          @"address": FLEXBridgeAddress(view),
                          @"windowRect": FLEXBridgeRectDict([view convertRect:view.bounds
                                                                      toView:nil]) }];
    }
    for (UIView *subview in view.subviews) {
        FLEXBridgeCollectBlankRegions(subview, out);
    }
}

static UIImage *FLEXBridgeScreenImage(void) {
    CGRect bounds = UIScreen.mainScreen.bounds;
    UIGraphicsBeginImageContextWithOptions(bounds.size, NO, 0.0);
    for (UIWindow *window in FLEXUtility.allWindows) {
        if (window.hidden || window.alpha <= 0.01) {
            continue;
        }
        CGContextRef context = UIGraphicsGetCurrentContext();
        CGContextSaveGState(context);
        CGContextTranslateCTM(context, window.frame.origin.x, window.frame.origin.y);
        [window drawViewHierarchyInRect:window.bounds afterScreenUpdates:YES];
        CGContextRestoreGState(context);
    }
    UIImage *image = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return image;
}

/// Whether every pixel is the same colour. A screenshot taken before the screen
/// has drawn comes back flat white, and without a flag that reads as "the screen
/// is blank" rather than "the render missed".
static BOOL FLEXBridgeImageLooksBlank(UIImage *image) {
    CGImageRef cgImage = image.CGImage;
    if (!cgImage) {
        return NO;
    }
    const size_t side = 8;
    uint8_t pixels[side * side * 4];
    memset(pixels, 0, sizeof(pixels));
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    CGContextRef context = CGBitmapContextCreate(pixels, side, side, 8, side * 4, space,
                                                 kCGImageAlphaPremultipliedLast);
    CGColorSpaceRelease(space);
    if (!context) {
        return NO;
    }
    CGContextDrawImage(context, CGRectMake(0, 0, side, side), cgImage);
    CGContextRelease(context);
    for (size_t i = 4; i < sizeof(pixels); i += 4) {
        if (memcmp(pixels, pixels + i, 4) != 0) {
            return NO;
        }
    }
    return YES;
}

static UIImage *FLEXBridgeScaled(UIImage *image, CGFloat maxDimension) {
    CGSize size = image.size;
    CGFloat longest = MAX(size.width, size.height) * image.scale;
    if (maxDimension <= 0 || longest <= maxDimension) {
        return image;
    }

    CGFloat ratio = maxDimension / longest;
    CGSize target = CGSizeMake(floor(size.width * image.scale * ratio),
                               floor(size.height * image.scale * ratio));
    UIGraphicsBeginImageContextWithOptions(target, NO, 1.0);
    [image drawInRect:CGRectMake(0, 0, target.width, target.height)];
    UIImage *scaled = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return scaled ?: image;
}

static NSDictionary *FLEXBridgeEncodeImage(UIImage *image, NSDictionary *args, NSError **error) {
    if (!image || CGSizeEqualToSize(image.size, CGSizeZero)) {
        *error = FLEXBridgeError(@"nothing to render (zero-sized view?)");
        return nil;
    }

    // Agents pay per pixel, so default to something readable but not huge.
    image = FLEXBridgeScaled(image, FLEXBridgeInt(args, @"max_dimension", 1200));

    NSString *format = FLEXBridgeString(args, @"format") ?: @"jpeg";
    NSData *data = nil;
    if ([format isEqualToString:@"png"]) {
        data = UIImagePNGRepresentation(image);
    } else {
        CGFloat quality = FLEXBridgeInt(args, @"quality", 70) / 100.0;
        data = UIImageJPEGRepresentation(image, MAX(0.1, MIN(1.0, quality)));
        format = @"jpeg";
    }
    if (!data) {
        *error = FLEXBridgeError(@"could not encode the image as %@", format);
        return nil;
    }

    return @{
        @"format": format,
        @"width": @(image.size.width * image.scale),
        @"height": @(image.size.height * image.scale),
        @"bytes": @(data.length),
        @"base64": [data base64EncodedStringWithOptions:0]
    };
}

#pragma mark - Dynamic method calls

/// Writes one JSON argument into the invocation, coerced to the selector's own
/// type encoding. `keepAlive` holds temporaries until after -invoke.
static BOOL FLEXBridgeSetArgument(NSInvocation *invocation, NSInteger index,
                                  const char *type, id json,
                                  NSMutableArray *keepAlive, NSError **error) {
    #define FLEX_SET_SCALAR(encoding, ctype) \
        case encoding: { ctype v = (ctype)[number doubleValue]; \
            [invocation setArgument:&v atIndex:index]; return YES; }

    if (type[0] == '@') {
        id object = FLEXBridgeUnbox(json, error);
        if (*error) {
            return NO;
        }
        if (object) {
            [keepAlive addObject:object];
        }
        [invocation setArgument:&object atIndex:index];
        return YES;
    }
    if (type[0] == '#') {
        Class cls = NSClassFromString([json description]);
        if (!cls) {
            *error = FLEXBridgeError(@"no class named '%@'", json);
            return NO;
        }
        [invocation setArgument:&cls atIndex:index];
        return YES;
    }
    if (type[0] == ':') {
        SEL selector = NSSelectorFromString([json description]);
        [invocation setArgument:&selector atIndex:index];
        return YES;
    }
    if (type[0] == '*') {
        NSString *string = [json description];
        [keepAlive addObject:string];
        const char *raw = string.UTF8String;
        [invocation setArgument:&raw atIndex:index];
        return YES;
    }
    if (type[0] == '{') {
        NSValue *value = nil;
        if ([json isKindOfClass:NSArray.class]) {
            // The encoding is right here, so any struct of numbers can be built
            // without a name of its own.
            value = FLEXBridgeStructFromScalars(type, json, error);
            if (*error) {
                return NO;
            }
        } else {
            id boxed = FLEXBridgeUnbox(json, error);
            if (*error) {
                return NO;
            }
            if (![boxed isKindOfClass:NSValue.class]) {
                *error = FLEXBridgeError(@"argument %ld wants struct %s; pass an ordered "
                                          "array of its numbers, or "
                                          "{\"type\":\"rect|point|size|insets\",...}",
                                         (long)(index - 2), type);
                return NO;
            }
            value = boxed;
        }
        NSUInteger size = 0;
        NSGetSizeAndAlignment(value.objCType, &size, NULL);
        void *buffer = calloc(1, size);
        [value getValue:buffer];
        [invocation setArgument:buffer atIndex:index];
        free(buffer);
        return YES;
    }

    NSNumber *number = [json isKindOfClass:NSNumber.class] ? json : @([[json description] doubleValue]);
    switch (type[0]) {
        FLEX_SET_SCALAR('c', char)
        FLEX_SET_SCALAR('C', unsigned char)
        FLEX_SET_SCALAR('B', bool)
        FLEX_SET_SCALAR('s', short)
        FLEX_SET_SCALAR('S', unsigned short)
        FLEX_SET_SCALAR('i', int)
        FLEX_SET_SCALAR('I', unsigned int)
        FLEX_SET_SCALAR('l', long)
        FLEX_SET_SCALAR('L', unsigned long)
        FLEX_SET_SCALAR('q', long long)
        FLEX_SET_SCALAR('Q', unsigned long long)
        FLEX_SET_SCALAR('f', float)
        FLEX_SET_SCALAR('d', double)
        default:
            *error = FLEXBridgeError(@"argument %ld has unsupported type '%s'",
                                     (long)(index - 2), type);
            return NO;
    }
    #undef FLEX_SET_SCALAR
}

static id FLEXBridgeReturnValue(NSInvocation *invocation, NSMethodSignature *signature) {
    const char *type = signature.methodReturnType;
    if (type[0] == 'v') {
        return NSNull.null;
    }

    NSUInteger length = signature.methodReturnLength;
    void *buffer = calloc(1, length);
    [invocation getReturnValue:buffer];

    id result = nil;
    switch (type[0]) {
        case '@': {
            id object = *(id __unsafe_unretained *)buffer;
            // A +alloc/-copy/-new return is already retained; anything else we
            // only read, and we never release, so nothing is over-freed here.
            result = FLEXBridgeSummarize(object, 1);
            break;
        }
        case '#': {
            Class cls = *(Class *)buffer;
            result = cls ? NSStringFromClass(cls) : NSNull.null;
            break;
        }
        case ':': {
            SEL selector = *(SEL *)buffer;
            result = selector ? NSStringFromSelector(selector) : NSNull.null;
            break;
        }
        case '*': {
            const char *string = *(const char **)buffer;
            result = string ? @(string) : NSNull.null;
            break;
        }
        case 'B': result = @(*(bool *)buffer); break;
        case 'c': result = @(*(char *)buffer); break;
        case 'C': result = @(*(unsigned char *)buffer); break;
        case 's': result = @(*(short *)buffer); break;
        case 'S': result = @(*(unsigned short *)buffer); break;
        case 'i': result = @(*(int *)buffer); break;
        case 'I': result = @(*(unsigned int *)buffer); break;
        case 'l': result = @(*(long *)buffer); break;
        case 'L': result = @(*(unsigned long *)buffer); break;
        case 'q': result = @(*(long long *)buffer); break;
        case 'Q': result = @(*(unsigned long long *)buffer); break;
        case 'f': result = @(*(float *)buffer); break;
        case 'd': result = @(*(double *)buffer); break;
        case '{': {
            NSValue *value = [NSValue valueWithBytes:buffer objCType:type];
            if (strncmp(type, "{CGRect", 7) == 0) {
                result = FLEXBridgeRectDict(value.CGRectValue);
            } else if (strncmp(type, "{CGPoint", 8) == 0) {
                CGPoint point = value.CGPointValue;
                result = @{ @"x": @(point.x), @"y": @(point.y) };
            } else if (strncmp(type, "{CGSize", 7) == 0) {
                CGSize size = value.CGSizeValue;
                result = @{ @"width": @(size.width), @"height": @(size.height) };
            } else if (strncmp(type, "{UIEdgeInsets", 13) == 0) {
                UIEdgeInsets insets = value.UIEdgeInsetsValue;
                result = @{ @"top": @(insets.top), @"left": @(insets.left),
                            @"bottom": @(insets.bottom), @"right": @(insets.right) };
            } else {
                result = @{ @"__struct": @(type), @"bytes": FLEXBridgeHex(buffer, length) };
            }
            break;
        }
        default:
            result = @{ @"__encoding": @(type), @"bytes": FLEXBridgeHex(buffer, length) };
    }

    free(buffer);
    return result ?: NSNull.null;
}

static id FLEXBridgeInvoke(id target, NSString *selectorName, NSArray *jsonArgs, NSError **error) {
    SEL selector = NSSelectorFromString(selectorName);
    if (!selector) {
        *error = FLEXBridgeError(@"'%@' is not a selector", selectorName);
        return nil;
    }

    NSMethodSignature *signature = [target methodSignatureForSelector:selector];
    if (!signature) {
        *error = FLEXBridgeError(@"%@ does not respond to %@",
                                 object_isClass(target) ? NSStringFromClass(target)
                                                        : NSStringFromClass([target class]),
                                 selectorName);
        return nil;
    }

    NSInteger expected = (NSInteger)signature.numberOfArguments - 2;
    if ((NSInteger)jsonArgs.count != expected) {
        *error = FLEXBridgeError(@"%@ takes %ld argument(s), got %lu",
                                 selectorName, (long)expected, (unsigned long)jsonArgs.count);
        return nil;
    }

    NSInvocation *invocation = [NSInvocation invocationWithMethodSignature:signature];
    invocation.target = target;
    invocation.selector = selector;

    NSMutableArray *keepAlive = [NSMutableArray new];
    for (NSInteger i = 0; i < expected; i++) {
        const char *type = [signature getArgumentTypeAtIndex:i + 2];
        if (!FLEXBridgeSetArgument(invocation, i + 2, type, jsonArgs[i], keepAlive, error)) {
            return nil;
        }
    }

    [invocation invoke];
    return FLEXBridgeReturnValue(invocation, signature);
}

#pragma mark - Accessibility + synthetic taps

/// UIAccessibilityTraits is a bitmask, and a reply of "traits": 4194304 tells
/// nobody anything. Decode against the real constants rather than bit numbers.
static NSArray<NSString *> *FLEXBridgeTraitNames(UIAccessibilityTraits traits) {
    const struct { UIAccessibilityTraits bit; __unsafe_unretained NSString *name; } known[] = {
        { UIAccessibilityTraitButton, @"button" },
        { UIAccessibilityTraitLink, @"link" },
        { UIAccessibilityTraitImage, @"image" },
        { UIAccessibilityTraitSelected, @"selected" },
        { UIAccessibilityTraitPlaysSound, @"playsSound" },
        { UIAccessibilityTraitKeyboardKey, @"keyboardKey" },
        { UIAccessibilityTraitStaticText, @"staticText" },
        { UIAccessibilityTraitSummaryElement, @"summaryElement" },
        { UIAccessibilityTraitNotEnabled, @"notEnabled" },
        { UIAccessibilityTraitUpdatesFrequently, @"updatesFrequently" },
        { UIAccessibilityTraitSearchField, @"searchField" },
        { UIAccessibilityTraitStartsMediaSession, @"startsMediaSession" },
        { UIAccessibilityTraitAdjustable, @"adjustable" },
        { UIAccessibilityTraitAllowsDirectInteraction, @"allowsDirectInteraction" },
        { UIAccessibilityTraitCausesPageTurn, @"causesPageTurn" },
        { UIAccessibilityTraitHeader, @"header" },
        { UIAccessibilityTraitTabBar, @"tabBar" },
    };
    NSMutableArray *names = [NSMutableArray new];
    for (size_t i = 0; i < sizeof(known) / sizeof(known[0]); i++) {
        if ((traits & known[i].bit) == known[i].bit && known[i].bit != 0) {
            [names addObject:known[i].name];
        }
    }
    return names;
}

/// UIKit computes -accessibilityFrame lazily and returns CGRectZero for a view
/// that is not itself an accessibility element, so the whole tree came back
/// with zero frames. Fall back to the view's own rect in screen coordinates,
/// which is what the frame was meant to say in the first place.
static NSDictionary *FLEXBridgeAccessibilityFrame(id element) {
    CGRect frame = CGRectZero;
    if ([element respondsToSelector:@selector(accessibilityFrame)]) {
        frame = [element accessibilityFrame];
    }
    if (CGRectIsEmpty(frame) && [element isKindOfClass:UIView.class]) {
        UIView *view = element;
        frame = [view convertRect:view.bounds toView:nil];
    }
    return FLEXBridgeRectDict(frame);
}

static NSDictionary *FLEXBridgeAccessibilityNode(id element, NSInteger depth, NSInteger *budget) {
    if ((*budget)-- <= 0) {
        return @{ @"truncated": @YES };
    }

    NSMutableDictionary *node = [@{
        @"address": FLEXBridgeAddress(element) ?: NSNull.null,
        @"class": NSStringFromClass([element class])
    } mutableCopy];

    if ([element respondsToSelector:@selector(accessibilityLabel)]) {
        NSString *label = [element accessibilityLabel];
        if (label.length) node[@"label"] = label;
    }
    if ([element respondsToSelector:@selector(accessibilityValue)]) {
        NSString *value = [element accessibilityValue];
        if (value.length) node[@"value"] = value;
    }
    if ([element respondsToSelector:@selector(accessibilityIdentifier)]) {
        NSString *identifier = [element accessibilityIdentifier];
        if (identifier.length) node[@"identifier"] = identifier;
    }
    if ([element respondsToSelector:@selector(isAccessibilityElement)]) {
        node[@"isElement"] = @([element isAccessibilityElement]);
    }
    if ([element respondsToSelector:@selector(accessibilityTraits)]) {
        UIAccessibilityTraits traits = [element accessibilityTraits];
        NSArray<NSString *> *names = FLEXBridgeTraitNames(traits);
        if (names.count) {
            node[@"traits"] = names;
        }
    }
    node[@"frame"] = FLEXBridgeAccessibilityFrame(element);

    if (depth <= 0) {
        return node;
    }

    NSMutableArray *children = [NSMutableArray new];
    // Views expose children through subviews; synthetic elements through the
    // accessibilityElement API, so walk whichever the object actually has.
    if ([element isKindOfClass:UIView.class]) {
        for (UIView *subview in [(UIView *)element subviews]) {
            if (subview.hidden) continue;
            [children addObject:FLEXBridgeAccessibilityNode(subview, depth - 1, budget)];
        }
    }
    if ([element respondsToSelector:@selector(accessibilityElementCount)]) {
        NSInteger count = [element accessibilityElementCount];
        if (count != NSNotFound && count > 0) {
            for (NSInteger i = 0; i < MIN(count, 200); i++) {
                id child = [element accessibilityElementAtIndex:i];
                if (child) {
                    [children addObject:FLEXBridgeAccessibilityNode(child, depth - 1, budget)];
                }
            }
        }
    }
    if (children.count) {
        node[@"children"] = children;
    }
    return node;
}

/// FLEX can't synthesize a real touch, so "tapping" means firing whatever the
/// view would have fired: a control's actions, or a recognizer's target/action.
/// Everything `view` could fire, split by whether it answers a tap at all: a
/// control's own action and a single-tap recognizer go in `labels`, a long
/// press, a double tap and the rest in `rest`. Keeping them apart is what lets
/// `tap` fire one thing and have it be the right one, instead of sending a long
/// press and a double tap along with the tap and navigating the app somewhere
/// nobody asked -- and it lets the caller walk past a view that can only answer
/// something other than a tap.
static void FLEXBridgeCollectActions(UIView *view,
                                     NSMutableArray<NSString *> *labels,
                                     NSMutableArray *blocks,
                                     NSMutableArray<NSString *> *rest,
                                     NSMutableArray *restBlocks) {
    if ([view isKindOfClass:UIControl.class]) {
        UIControl *control = (UIControl *)view;
        if (control.allTargets.count) {
            [labels addObject:@"UIControlEventTouchUpInside"];
            [blocks addObject:^{
                [control sendActionsForControlEvents:UIControlEventTouchUpInside];
            }];
        }
    }

    for (UIGestureRecognizer *recognizer in view.gestureRecognizers) {
        if (!recognizer.isEnabled) {
            continue;
        }
        BOOL singleTap = [recognizer isKindOfClass:UITapGestureRecognizer.class] &&
            ((UITapGestureRecognizer *)recognizer).numberOfTapsRequired <= 1;
        // UIGestureRecognizer keeps (target, action) pairs in a private ivar;
        // there is no public way to fire one.
        FLEXIvar *targetsIvar = [FLEXIvar named:@"_targets" onClass:UIGestureRecognizer.class];
        NSArray *targets = targetsIvar ? [targetsIvar getValue:recognizer] : nil;
        for (id pair in targets) {
            FLEXIvar *targetIvar = [FLEXIvar named:@"_target" onClass:[pair class]];
            FLEXIvar *actionIvar = [FLEXIvar named:@"_action" onClass:[pair class]];
            if (!targetIvar || !actionIvar) {
                continue;
            }
            id target = [targetIvar getValue:pair];
            // -getValue: would box the SEL as a string; read the slot directly.
            Ivar raw = actionIvar.objc_ivar;
            SEL action = raw
                ? *(SEL *)((uint8_t *)(__bridge void *)pair + ivar_getOffset(raw))
                : NULL;
            if (target && action && [target respondsToSelector:action]) {
                NSString *label = [NSString stringWithFormat:@"%@ -> %@",
                                   NSStringFromClass([recognizer class]),
                                   NSStringFromSelector(action)];
                void (^fire)(void) = ^{
                    NSMethodSignature *signature = [target methodSignatureForSelector:action];
                    if (signature.numberOfArguments == 3) {
                        ((void (*)(id, SEL, id))objc_msgSend)(target, action, recognizer);
                    } else {
                        ((void (*)(id, SEL))objc_msgSend)(target, action);
                    }
                };
                [(singleTap ? labels : rest) addObject:label];
                [(singleTap ? blocks : restBlocks) addObject:fire];
            }
        }
    }

}

#pragma mark - Describe

/// Reading a property runs its getter, which can do anything: hence the @try.
#pragma mark - Surviving a getter

// Reading a live property means running its getter, and a getter is arbitrary
// code. An Objective-C exception is catchable; a Swift one is not: a failed
// precondition compiles to `brk`, which arrives as SIGTRAP and kills the
// process no matter what @try is wrapped around it. That is what a RemoteUI
// category on UIView did to the demo app while describing a plain UILabel.
//
// So: catch the signal, and jump back out. Nothing in the app is expecting the
// trap, so a jump leaks whatever the getter had allocated and, if it died
// holding a lock, that lock stays held. Both are worse than a clean return and
// far better than the app disappearing mid-session. The handler is installed
// only for the duration of one read and restored afterwards, so the app's own
// crashes still behave exactly as they would have.
//
// Handlers run on the thread that trapped, and bridge commands run one at a
// time on the main queue, so one jump buffer is enough.

static sigjmp_buf FLEXBridgeTrapJump;
static volatile sig_atomic_t FLEXBridgeInsideRead = 0;
static const int FLEXBridgeTrapSignals[] = { SIGTRAP, SIGILL, SIGSEGV, SIGBUS };
static const int FLEXBridgeTrapSignalCount =
    (int)(sizeof(FLEXBridgeTrapSignals) / sizeof(FLEXBridgeTrapSignals[0]));

static void FLEXBridgeTrapHandler(int signo) {
    if (FLEXBridgeInsideRead) {
        FLEXBridgeInsideRead = 0;
        siglongjmp(FLEXBridgeTrapJump, signo);
    }
    // Not ours: put the default back and let the process die as it meant to.
    struct sigaction fallback;
    memset(&fallback, 0, sizeof(fallback));
    fallback.sa_handler = SIG_DFL;
    sigemptyset(&fallback.sa_mask);
    sigaction(signo, &fallback, NULL);
    raise(signo);
}

static const char *FLEXBridgeSignalName(int signo) {
    switch (signo) {
        case SIGTRAP: return "SIGTRAP (a Swift precondition or fatalError)";
        case SIGILL:  return "SIGILL";
        case SIGSEGV: return "SIGSEGV (a bad pointer)";
        case SIGBUS:  return "SIGBUS";
        default:      return "a fatal signal";
    }
}

/// Holds the getter's result across the sigsetjmp, since a local written
/// between sigsetjmp and siglongjmp is indeterminate afterwards.
static id FLEXBridgeReadResult = nil;

static id FLEXBridgeSafeValue(id (^read)(void)) {
    struct sigaction guard;
    struct sigaction previous[4];
    memset(&guard, 0, sizeof(guard));
    guard.sa_handler = FLEXBridgeTrapHandler;
    sigemptyset(&guard.sa_mask);
    guard.sa_flags = SA_NODEFER;

    for (int i = 0; i < FLEXBridgeTrapSignalCount; i++) {
        sigaction(FLEXBridgeTrapSignals[i], &guard, &previous[i]);
    }

    FLEXBridgeReadResult = nil;
    id outcome = nil;
    int trapped = sigsetjmp(FLEXBridgeTrapJump, 1);
    if (trapped == 0) {
        FLEXBridgeInsideRead = 1;
        @try {
            FLEXBridgeReadResult = FLEXBridgeSummarize(read(), 1);
        } @catch (NSException *exception) {
            FLEXBridgeReadResult = @{ @"__error": [NSString stringWithFormat:@"%@: %@",
                                                   exception.name, exception.reason ?: @""] };
        }
        FLEXBridgeInsideRead = 0;
        outcome = FLEXBridgeReadResult;
    } else {
        outcome = @{ @"__error": [NSString stringWithFormat:
                                  @"the getter raised %s; the read was abandoned, the app kept running",
                                  FLEXBridgeSignalName(trapped)] };
    }

    for (int i = 0; i < FLEXBridgeTrapSignalCount; i++) {
        sigaction(FLEXBridgeTrapSignals[i], &previous[i], NULL);
    }
    FLEXBridgeReadResult = nil;
    return outcome;
}

/// A property added to a class by a category in SOME OTHER binary is the one
/// real hazard in reading live values: its getter is often Swift, and a Swift
/// precondition failure raises SIGTRAP, which @try/@catch cannot catch: it
/// takes the whole app down. A RemoteUI category on UIView killed the demo app
/// this way while describing a plain UILabel. So list those properties but
/// don't call their getters unless asked; get_property still reads any one of
/// them on demand, where the risk is the caller's own choice.
static BOOL FLEXBridgeGetterIsForeign(FLEXProperty *property, NSString *owner) {
    NSString *propertyImage = property.imagePath;
    if (!propertyImage.length) {
        return NO;  // defined at runtime, so not a category in another image
    }
    Class cls = NSClassFromString(owner);
    const char *classImage = cls ? class_getImageName(cls) : NULL;
    if (!classImage) {
        return NO;
    }
    return ![propertyImage isEqualToString:@(classImage)];
}

static NSDictionary *FLEXBridgeDescribe(id object, NSDictionary *args) {
    BOOL readValues = FLEXBridgeBool(args, @"values", YES);
    BOOL wantMethods = FLEXBridgeBool(args, @"methods", NO);
    BOOL riskyGetters = FLEXBridgeBool(args, @"risky_getters", NO);

    NSMutableDictionary *result = [NSMutableDictionary new];
    BOOL isClass = object_isClass(object);
    // A UIKit leaf class has hundreds of properties once the chain is walked.
    // One JSON object per member, name, owner, attribute string, value, ran
    // past 100 KB for a plain UILabel, which is both unreadable and most of an
    // agent's context. Compact collapses the members to name -> value, where
    // the owner and the attribute string are a class question anyway and
    // inspect_class answers it. `verbose` gets the long form back.
    BOOL compact = !FLEXBridgeBool(args, @"verbose", NO) && readValues && !isClass;
    // And reading the WHOLE chain is rarely what was wanted: a UIButton has 493
    // properties, of which its own class declares about thirty. So read one
    // scope and report what the other scopes hold, instead of spending the
    // caller's context, and several hundred getter calls, on all of it.
    //   own (default)  just the object's own class
    //   all            the whole chain, stopping before NSObject
    //   none           counts only
    //   <class name>   that one class in the chain
    NSString *members = FLEXBridgeString(args, @"members") ?: @"own";
    BOOL allMembers = [members isEqualToString:@"all"];
    BOOL noMembers = [members isEqualToString:@"none"];
    BOOL ownMembers = [members isEqualToString:@"own"];
    NSMutableDictionary *declaringClasses = [NSMutableDictionary new];
    // "which property holds the title" shouldn't mean reading all 493 of them.
    NSString *nameFilter = FLEXBridgeString(args, @"name_contains");
    if (nameFilter.length) {
        members = @"all";  // searching the whole chain is the point of searching
        allMembers = YES;
        ownMembers = NO;
        noMembers = NO;
    }
    result[@"address"] = FLEXBridgeAddress(object);
    result[@"class"] = isClass ? NSStringFromClass(object) : NSStringFromClass([object class]);
    result[@"isClass"] = @(isClass);

    NSMutableArray *chain = [NSMutableArray new];
    for (Class cls = isClass ? object : [object class]; cls; cls = class_getSuperclass(cls)) {
        [chain addObject:NSStringFromClass(cls)];
    }
    result[@"superclasses"] = chain;

    @try {
        NSString *description = [object description];
        result[@"description"] = description.length > 4096
            ? [description substringToIndex:4096] : (description ?: @"");
    } @catch (NSException *exception) {
        result[@"description"] = [NSString stringWithFormat:@"(threw %@)", exception.name];
    }

    if ([object isKindOfClass:UIView.class]) {
        UIView *view = object;
        result[@"view"] = @{
            @"frame": FLEXBridgeRectDict(view.frame),
            @"bounds": FLEXBridgeRectDict(view.bounds),
            @"hidden": @(view.hidden),
            @"alpha": @(view.alpha),
            @"userInteractionEnabled": @(view.userInteractionEnabled),
            @"clipsToBounds": @(view.clipsToBounds),
            @"subviewCount": @(view.subviews.count),
            @"superview": FLEXBridgeAddress(view.superview) ?: NSNull.null,
            @"window": FLEXBridgeAddress(view.window) ?: NSNull.null
        };
    }

    NSMutableArray *properties = [NSMutableArray new];
    NSMutableArray *ivars = [NSMutableArray new];
    NSMutableArray *methods = [NSMutableArray new];
    NSMutableDictionary *propertyValues = compact ? [NSMutableDictionary new] : nil;
    NSMutableDictionary *ivarValues = compact ? [NSMutableDictionary new] : nil;

    NSString *leafClass = result[@"class"];
    for (FLEXMirror *mirror = [FLEXMirror reflect:object]; mirror; mirror = mirror.superMirror) {
        NSString *owner = mirror.className;
        if ([owner isEqualToString:@"NSObject"]) {
            break;  // NSObject's members say nothing about this object
        }
        declaringClasses[owner] = @{
            @"properties": @(mirror.properties.count), @"ivars": @(mirror.ivars.count)
        };
        BOOL wanted = allMembers
            || (ownMembers && [owner isEqualToString:leafClass])
            || [owner isEqualToString:members];
        if (noMembers || !wanted) {
            continue;
        }

        for (FLEXProperty *property in mirror.properties) {
            NSMutableDictionary *entry = [@{
                @"name": property.name, @"owner": owner,
                @"attributes": property.attributes.string ?: @""
            } mutableCopy];
            if (readValues && !isClass) {
                if (!riskyGetters && FLEXBridgeGetterIsForeign(property, owner)) {
                    entry[@"value"] = @{
                        @"__skipped": [NSString stringWithFormat:
                            @"added to %@ by a category in %@; its getter may trap the app. "
                            @"Read it with get_property, or pass risky_getters=true.",
                            owner, property.imageName ?: @"another image"]
                    };
                } else {
                    entry[@"value"] = FLEXBridgeSafeValue(^{
                        return [property getPotentiallyUnboxedValue:object];
                    });
                }
            }
            if (nameFilter.length && !FLEXBridgeMatches(property.name, nameFilter)) {
                continue;
            }
            if (compact) {
                // A subclass redeclaring a property wins, since the walk starts
                // at the leaf; a genuine clash across unrelated classes is
                // disambiguated by its owner.
                NSString *key = propertyValues[property.name] && ![owner isEqualToString:result[@"class"]]
                    ? [NSString stringWithFormat:@"%@.%@", owner, property.name]
                    : property.name;
                if (!propertyValues[key]) {
                    propertyValues[key] = entry[@"value"] ?: NSNull.null;
                }
            } else {
                [properties addObject:entry];
            }
        }

        for (FLEXIvar *ivar in mirror.ivars) {
            if (nameFilter.length && !FLEXBridgeMatches(ivar.name, nameFilter)) {
                continue;
            }
            NSString *backed = [ivar.name hasPrefix:@"_"] ? [ivar.name substringFromIndex:1] : ivar.name;
            if (compact && propertyValues[backed]) {
                continue;  // just the backing store of a property already listed
            }
            NSMutableDictionary *entry = [@{
                @"name": ivar.name, @"owner": owner,
                @"type": ivar.typeEncoding ?: @"?"
            } mutableCopy];
            if (readValues && !isClass) {
                entry[@"value"] = FLEXBridgeSafeValue(^{
                    return [ivar getPotentiallyUnboxedValue:object];
                });
            }
            if (compact) {
                if (!ivarValues[ivar.name]) {
                    ivarValues[ivar.name] = entry[@"value"] ?: NSNull.null;
                }
            } else {
                [ivars addObject:entry];
            }
        }

        if (wantMethods) {
            for (FLEXMethod *method in mirror.methods) {
                [methods addObject:@{
                    @"selector": method.selectorString ?: @"?",
                    @"owner": owner,
                    @"signature": method.signatureString ?: @"?"
                }];
            }
        }

    }

    result[@"properties"] = compact ? (id)propertyValues : (id)properties;
    result[@"ivars"] = compact ? (id)ivarValues : (id)ivars;
    result[@"members"] = members;
    result[@"declaringClasses"] = declaringClasses;
    if (!allMembers) {
        result[@"moreMembers"] = @"declaringClasses lists what every class in the chain holds. "
                                 @"Pass members=<class name> for one of them, or members=all "
                                 @"for the lot (large).";
    }
    if (compact) {
        result[@"form"] = @"compact: name -> live value, ivars that only back a listed "
                          @"property left out. Pass verbose=true for owner and attributes.";
    }
    if (wantMethods) {
        result[@"methods"] = methods;
    }
    return result;
}

/// Whether a view belongs to the debugger rather than to the app: FLEX's own
/// explorer and our preview overlay. Neither is part of what the caller is
/// looking at, so no walk and no hit stack should report them. Takes any view,
/// because -window is nil on a UIWindow itself and the windows are candidates
/// in the hit stack too.
static BOOL FLEXBridgeIsDebuggerView(UIView *view) {
    if (!view) {
        return NO;
    }
    UIWindow *window = [view isKindOfClass:UIWindow.class] ? (UIWindow *)view : view.window;
    if (!window) {
        return NO;
    }
    if (window == FLEXBridgePreview.shared.window) {
        return YES;
    }
    Class flexWindow = NSClassFromString(@"FLEXWindow");
    return flexWindow && [window isKindOfClass:flexWindow];
}

/// FLEX's own explorer lives in a FLEXWindow. The moment an agent opens the
/// tree on the device, every window walk starts returning FLEX's own chrome:
/// its nav-bar buttons come back from find_views, its table rows from the
/// hierarchy. None of it is what the caller asked about. Screenshots still
/// composite every window, so the overlay stays visible in a picture.
static NSArray<UIWindow *> *FLEXBridgeWindows(NSDictionary *args) {
    NSArray<UIWindow *> *all = FLEXUtility.allWindows;
    if (FLEXBridgeBool(args, @"include_flex", NO)) {
        return all;
    }
    NSMutableArray *kept = [NSMutableArray arrayWithCapacity:all.count];
    for (UIWindow *window in all) {
        if (!FLEXBridgeIsDebuggerView(window)) {
            [kept addObject:window];
        }
    }
    return kept;
}

#pragma mark - Selection

/// A one-line reference to a view, the shape the tree rows use.
/// A class report is unbounded by nature: UIView's own runs past 300 KB, more
/// than any reply ceiling will hold, so an uncapped one could only ever fail.
/// Each section is capped separately and says what it cut, because "there are
/// 1200 methods, here are the first 200" is useful and "too large" is not.
static NSArray *FLEXBridgeCap(NSArray *all, NSInteger limit, NSString *label,
                              NSMutableArray *cut) {
    if (limit <= 0 || (NSInteger)all.count <= limit) {
        return all;
    }
    [cut addObject:[NSString stringWithFormat:@"%@: %ld of %lu", label, (long)limit,
                    (unsigned long)all.count]];
    return [all subarrayWithRange:NSMakeRange(0, (NSUInteger)limit)];
}

static NSDictionary *FLEXBridgeViewRef(UIView *view) {
    if (!view) {
        return nil;
    }
    UIViewController *controller = [FLEXUtility viewControllerForAncestralView:view];
    NSMutableDictionary *ref = [@{
        @"address": FLEXBridgeAddress(view),
        @"class": NSStringFromClass(view.class),
        @"frame": FLEXBridgeRectDict(view.frame),
        @"frameInWindow": FLEXBridgeRectDict([view convertRect:view.bounds toView:nil]),
        @"visible": @(FLEXBridgeViewIsVisible(view))
    } mutableCopy];
    NSString *text = FLEXBridgeViewText(view);
    if (text.length) {
        ref[@"text"] = text.length > 256 ? [text substringToIndex:256] : text;
    }
    if (view.accessibilityLabel.length) {
        ref[@"accessibilityLabel"] = view.accessibilityLabel;
    }
    if (controller) {
        ref[@"viewController"] = NSStringFromClass(controller.class);
    }
    return ref;
}

static FLEXExplorerViewController *FLEXBridgeExplorer(void) {
    // A tap on the phone could select FLEX's own chrome or our preview overlay,
    // which no walk and no hit stack is ever allowed to report. Upstream takes a
    // predicate for exactly this. It is registered here, not at load, because
    // setting it reaches for the explorer and would build its window too early.
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        if ([FLEXManager respondsToSelector:@selector(setSkippedViewPredicate:)]) {
            [FLEXManager setSkippedViewPredicate:^BOOL(UIView *view) {
                return FLEXBridgeIsDebuggerView(view);
            }];
        }
    });
    return FLEXManager.sharedManager.explorerViewController;
}

/// UIKit does its window and presentation bookkeeping at the end of a runloop
/// turn, but a command has to answer with what is on screen now. Runs the
/// runloop until `done` or the deadline, whichever comes first.
static void FLEXBridgeSettle(NSTimeInterval seconds, BOOL (^done)(void)) {
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:seconds];
    do {
        [NSRunLoop.currentRunLoop runMode:NSDefaultRunLoopMode
                               beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.02]];
    } while (!done() && deadline.timeIntervalSinceNow > 0);
}

/// Opens FLEX's own info page for an object on the device: the screen the ⓘ
/// button at the right of each tree row leads to, with every property, ivar and
/// method of that object. Silently does nothing for an object FLEX cannot
/// explore, since this only mirrors the data the caller is already getting.
static FLEXObjectExplorerViewController *FLEXBridgeShowInfoPage(id object) {
    if (!object) {
        return nil;
    }
    FLEXObjectExplorerViewController *info =
        [FLEXObjectExplorerFactory explorerViewControllerForObject:object];
    if (!info) {
        return nil;
    }
    [FLEXManager.sharedManager showExplorer];
    UIViewController *presented = FLEXBridgeExplorer().presentedViewController;
    if ([presented isKindOfClass:UINavigationController.class] && !presented.isBeingDismissed) {
        // Pushed, not swapped: tapping the row's ⓘ leaves the tree underneath
        // with a Back button, and so should this.
        [(UINavigationController *)presented pushViewController:info animated:YES];
        return info;
    }
    [FLEXBridgeExplorer() presentTool:^UINavigationController *{
        return [FLEXNavigationController withRootViewController:info];
    } completion:nil];
    return info;
}

/// Whatever FLEX has on screen over the app (its tree, an object explorer),
/// unwrapped from the navigation controller it is presented in.
static UIViewController *FLEXBridgePresentedTool(void) {
    UIViewController *presented = FLEXBridgeExplorer().presentedViewController;
    if (presented.isBeingDismissed) {
        return nil;  // on its way out; to a caller it is already gone
    }
    if ([presented isKindOfClass:UINavigationController.class]) {
        return ((UINavigationController *)presented).topViewController;
    }
    return presented;
}

/// The rows a FLEX table is showing, read through its own data source so the
/// answer is exactly what is on screen: filter applied, nothing else.
static NSArray *FLEXBridgeTableRows(UITableView *table, NSUInteger limit, NSUInteger *total) {
    NSMutableArray *rows = [NSMutableArray new];
    NSUInteger counted = 0;
    for (NSInteger section = 0; section < table.numberOfSections; section++) {
        NSInteger count = [table numberOfRowsInSection:section];
        counted += (NSUInteger)count;
        for (NSInteger row = 0; row < count && rows.count < limit; row++) {
            NSIndexPath *path = [NSIndexPath indexPathForRow:row inSection:section];
            UITableViewCell *cell = [table.dataSource tableView:table cellForRowAtIndexPath:path];
            NSMutableDictionary *entry = [NSMutableDictionary dictionaryWithDictionary:@{
                @"section": @(section),
                @"row": @(row),
                @"title": cell.textLabel.text ?: @""
            }];
            if (cell.detailTextLabel.text.length) {
                entry[@"detail"] = cell.detailTextLabel.text;
            }
            [rows addObject:entry];
        }
    }
    if (total) {
        *total = counted;
    }
    return rows;
}

/// Puts the explorer into the state a tap at `point` would, then forces the
/// exact view when the caller named one. This is FLEX's own code path, so the
/// device shows the outlined stack, the overlay and the toolbar description.
static NSDictionary *FLEXBridgeSelectView(UIView *view, CGPoint point, BOOL havePoint) {
    FLEXExplorerViewController *explorer = FLEXBridgeExplorer();

    // FLEX's own explorer is deliberately NOT brought on screen. It is a UI to
    // be tapped, modes, a toolbar, screens with a Done button, and nothing
    // here is meant to be tapped. We still drive its selection state, so
    // current_selection is real and a person who opens FLEX by hand finds what
    // the agent picked; the thing the screen actually shows is the preview.
    if (explorer.currentMode != FLEXBridgeModeSelect) {
        explorer.currentMode = FLEXBridgeModeSelect;
    }

    CGPoint selectionPoint = point;
    if (!havePoint && view) {
        // The view's own centre, in window coordinates.
        selectionPoint = [view convertPoint:CGPointMake(CGRectGetMidX(view.bounds),
                                                        CGRectGetMidY(view.bounds))
                                     toView:nil];
    }
    [explorer updateOutlineViewsForSelectionPoint:selectionPoint];

    // That gathers the views under the point across every window, the
    // debugger's own included, and FLEX keeps the array: it is what the
    // hierarchy tree lists when it opens. Strip ourselves out of it here, once,
    // so neither the tree on the device nor any reply ever mentions the
    // debugger's own overlay.
    NSArray<UIView *> *gathered = explorer.viewsAtTapPoint;
    if (gathered.count) {
        NSMutableArray<UIView *> *appOnly = [NSMutableArray arrayWithCapacity:gathered.count];
        for (UIView *candidate in gathered) {
            if (!FLEXBridgeIsDebuggerView(candidate)) {
                [appOnly addObject:candidate];
            }
        }
        if (appOnly.count != gathered.count) {
            explorer.viewsAtTapPoint = appOnly;
        }
    }

    // viewForSelectionAtPoint: picks the topmost interesting view, which is not
    // necessarily the one asked for.
    if (view && explorer.selectedView != view) {
        if (![explorer.viewsAtTapPoint containsObject:view]) {
            explorer.viewsAtTapPoint = nil;
            [explorer removeAndClearOutlineViews];
        }
        explorer.selectedView = view;
    }

    UIView *selected = explorer.selectedView;
    // FLEX gathers views at a tap across every window, the debugger's own
    // included, so the stack came back with our preview overlay and FLEX's
    // table in it. Every other walk here leaves those out; this one should too.
    NSMutableArray *stack = [NSMutableArray new];
    NSInteger selectedIndex = NSNotFound;
    for (UIView *candidate in explorer.viewsAtTapPoint) {
        if (FLEXBridgeIsDebuggerView(candidate)) {
            continue;
        }
        if (candidate == selected) {
            selectedIndex = (NSInteger)stack.count;
        }
        [stack addObject:FLEXBridgeViewRef(candidate)];
    }

    return @{
        @"selected": FLEXBridgeViewRef(selected) ?: NSNull.null,
        @"selectedIndexInStack": selectedIndex == NSNotFound ? NSNull.null : @(selectedIndex),
        @"toolbarDescription": explorer.explorerToolbar.selectedViewDescription ?: @"",
        @"point": @{ @"x": @(selectionPoint.x), @"y": @(selectionPoint.y) },
        // Deepest last, matching what the tree shows for this point.
        @"stackAtPoint": stack
    };
}

#pragma mark - Details

static NSArray *FLEXBridgeConstraintStrings(UIView *view) {
    NSMutableArray *out = [NSMutableArray new];
    for (NSLayoutConstraint *constraint in view.constraints) {
        [out addObject:constraint.description ?: @"?"];
        if (out.count >= 60) {
            break;
        }
    }
    return out;
}

/// Everything about one element in a single reply, so an agent does not have to
/// chain six calls to understand what it is looking at.
/// Keeps only the sections asked for, plus the few that say what the reply is
/// about. The whole thing runs past a hundred lines for a plain container, most
/// of it Auto Layout, which makes it unusable in a loop.
static NSDictionary *FLEXBridgeOnlySections(NSMutableDictionary *out, NSString *wanted) {
    if (!wanted.length) {
        return out;
    }
    NSMutableSet *keep = [NSMutableSet setWithArray:@[
        @"address", @"class", @"isClass", @"description", @"flexDescription"
    ]];
    for (NSString *name in [wanted componentsSeparatedByString:@","]) {
        NSString *trimmed = [name stringByTrimmingCharactersInSet:
            NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (trimmed.length) {
            [keep addObject:trimmed];
        }
    }
    for (NSString *key in out.allKeys) {
        if (![keep containsObject:key]) {
            [out removeObjectForKey:key];
        }
    }
    out[@"sections"] = [wanted componentsSeparatedByString:@","];
    return out;
}

static NSDictionary *FLEXBridgeDetails(id object, NSDictionary *args) {
    NSMutableDictionary *out = [FLEXBridgeDescribe(object, args) mutableCopy];
    NSString *sections = FLEXBridgeString(args, @"sections");

    if (![object isKindOfClass:UIView.class]) {
        return FLEXBridgeOnlySections(out, sections);
    }
    UIView *view = object;

    out[@"flexDescription"] = [FLEXUtility detailDescriptionForView:view] ?: @"";

    out[@"geometry"] = @{
        @"frame": FLEXBridgeRectDict(view.frame),
        @"bounds": FLEXBridgeRectDict(view.bounds),
        @"frameInWindow": FLEXBridgeRectDict([view convertRect:view.bounds toView:nil]),
        @"center": @{ @"x": @(view.center.x), @"y": @(view.center.y) },
        @"safeAreaInsets": @{ @"top": @(view.safeAreaInsets.top), @"left": @(view.safeAreaInsets.left),
                              @"bottom": @(view.safeAreaInsets.bottom), @"right": @(view.safeAreaInsets.right) },
        @"isIdentityTransform": @(CGAffineTransformIsIdentity(view.transform))
    };

    out[@"flags"] = @{
        @"hidden": @(view.hidden),
        @"alpha": @(view.alpha),
        @"opaque": @(view.isOpaque),
        @"clipsToBounds": @(view.clipsToBounds),
        @"userInteractionEnabled": @(view.userInteractionEnabled),
        @"multipleTouchEnabled": @(view.isMultipleTouchEnabled),
        @"tag": @(view.tag),
        @"contentMode": @(view.contentMode),
        @"semanticContentAttribute": @(view.semanticContentAttribute)
    };

    CALayer *layer = view.layer;
    out[@"layer"] = @{
        @"address": FLEXBridgeAddress(layer) ?: NSNull.null,
        @"class": NSStringFromClass(layer.class),
        @"cornerRadius": @(layer.cornerRadius),
        @"borderWidth": @(layer.borderWidth),
        @"masksToBounds": @(layer.masksToBounds),
        @"zPosition": @(layer.zPosition),
        @"shadowOpacity": @(layer.shadowOpacity),
        @"backgroundColor": view.backgroundColor
            ? [view.backgroundColor description] : @"(nil)"
    };

    NSMutableArray *ancestors = [NSMutableArray new];
    for (UIView *parent = view.superview; parent; parent = parent.superview) {
        [ancestors addObject:@{ @"address": FLEXBridgeAddress(parent),
                                @"class": NSStringFromClass(parent.class) }];
    }
    UIViewController *controller = [FLEXUtility viewControllerForAncestralView:view];
    NSMutableArray *controllers = [NSMutableArray new];
    for (UIViewController *c = controller; c; c = c.parentViewController) {
        [controllers addObject:@{ @"address": FLEXBridgeAddress(c),
                                  @"class": NSStringFromClass(c.class) }];
    }
    out[@"hierarchy"] = @{
        @"superviewChain": ancestors,
        @"indexInSuperview": view.superview
            ? @([view.superview.subviews indexOfObject:view]) : NSNull.null,
        @"subviewCount": @(view.subviews.count),
        @"window": FLEXBridgeAddress(view.window) ?: NSNull.null,
        @"viewControllerChain": controllers
    };

    out[@"accessibility"] = @{
        @"isElement": @(view.isAccessibilityElement),
        @"label": view.accessibilityLabel ?: NSNull.null,
        @"value": view.accessibilityValue ?: NSNull.null,
        @"hint": view.accessibilityHint ?: NSNull.null,
        @"identifier": view.accessibilityIdentifier ?: NSNull.null,
        @"traits": FLEXBridgeTraitNames(view.accessibilityTraits),
        @"frame": FLEXBridgeAccessibilityFrame(view)
    };

    out[@"autoLayout"] = @{
        @"translatesAutoresizingMaskIntoConstraints": @(view.translatesAutoresizingMaskIntoConstraints),
        @"hasAmbiguousLayout": @(view.hasAmbiguousLayout),
        @"intrinsicContentSize": @{ @"width": @(view.intrinsicContentSize.width),
                                    @"height": @(view.intrinsicContentSize.height) },
        @"constraintCount": @(view.constraints.count),
        @"constraints": FLEXBridgeConstraintStrings(view)
    };

    NSMutableArray *gestures = [NSMutableArray new];
    for (UIGestureRecognizer *recognizer in view.gestureRecognizers) {
        [gestures addObject:@{ @"address": FLEXBridgeAddress(recognizer),
                               @"class": NSStringFromClass(recognizer.class),
                               @"enabled": @(recognizer.isEnabled) }];
    }
    out[@"gestureRecognizers"] = gestures;

    // What a tap would actually run: the reason you selected a button at all.
    if ([view isKindOfClass:UIControl.class]) {
        UIControl *control = (UIControl *)view;
        NSMutableArray *actions = [NSMutableArray new];
        for (id target in control.allTargets) {
            for (NSString *action in [control actionsForTarget:target
                                             forControlEvent:UIControlEventTouchUpInside] ?: @[]) {
                [actions addObject:@{ @"target": NSStringFromClass([target class]),
                                      @"targetAddress": FLEXBridgeAddress(target),
                                      @"action": action }];
            }
        }
        NSMutableDictionary *info = [@{
            @"enabled": @(control.isEnabled),
            @"selected": @(control.isSelected),
            @"highlighted": @(control.isHighlighted),
            @"controlEvents": @(control.allControlEvents),
            @"touchUpInsideActions": actions
        } mutableCopy];
        if ([view isKindOfClass:UIButton.class]) {
            UIButton *button = (UIButton *)view;
            info[@"currentTitle"] = button.currentTitle ?: NSNull.null;
            info[@"titleForNormal"] = [button titleForState:UIControlStateNormal] ?: NSNull.null;
            info[@"titleForDisabled"] = [button titleForState:UIControlStateDisabled] ?: NSNull.null;
        }
        out[@"control"] = info;
    }

    NSMutableArray *responders = [NSMutableArray new];
    for (UIResponder *responder = view.nextResponder; responder && responders.count < 12;
         responder = responder.nextResponder) {
        [responders addObject:NSStringFromClass(responder.class)];
    }
    out[@"responderChain"] = responders;

    return FLEXBridgeOnlySections(out, sections);
}

#pragma mark - Registration

#pragma mark - Watching a property

/// KVO rather than a swizzled setter: it carries every property type without a
/// per-signature trampoline, and its callback runs on the thread that made the
/// change, so the stack is the caller's. That is the half of "what moved this"
/// that nothing else here can answer.
///
/// The subject is held strongly on purpose. KVO raises if an observed object is
/// deallocated while an observer is still registered, and keeping a view alive
/// until `stop` is a far smaller problem than crashing the app under debug.
@interface FLEXBridgeWatcher : NSObject
@property (nonatomic, strong) id subject;
@property (nonatomic, copy) NSString *keyPath;
@property (nonatomic, strong) NSMutableArray *changes;
@end

@implementation FLEXBridgeWatcher

- (void)observeValueForKeyPath:(NSString *)keyPath
                      ofObject:(id)object
                        change:(NSDictionary *)change
                       context:(void *)context {
    if (self.changes.count >= 200) {
        [self.changes removeObjectAtIndex:0];
    }
    // Frame 0 is this method and the next few are KVO's own machinery; the
    // caller starts after them.
    NSArray<NSString *> *stack = NSThread.callStackSymbols;
    NSMutableArray<NSString *> *caller = [NSMutableArray new];
    for (NSUInteger i = 4; i < MIN(stack.count, (NSUInteger)14); i++) {
        [caller addObject:stack[i]];
    }
    [self.changes addObject:@{
        @"at": [NSDate.date description] ?: @"",
        @"old": FLEXBridgeSummarize(change[NSKeyValueChangeOldKey], 1) ?: NSNull.null,
        @"new": FLEXBridgeSummarize(change[NSKeyValueChangeNewKey], 1) ?: NSNull.null,
        @"caller": caller
    }];
}

@end

void FLEXBridgeRegisterCommands(FLEXBridge *bridge) {
    __weak FLEXBridge *weakBridge = bridge;

    #define FLEX_CMD(name) [bridge registerCommand:@name handler:^id(NSDictionary *args, NSError *__autoreleasing *error)

    FLEX_CMD("info") {
        FLEXBridge *bridge = weakBridge;
        UIScreen *screen = UIScreen.mainScreen;
        return @{
            @"bundleIdentifier": NSBundle.mainBundle.bundleIdentifier ?: @"(none)",
            @"bundleName": [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleName"] ?: @"",
            @"executable": NSProcessInfo.processInfo.arguments.firstObject ?: @"",
            @"pid": @(NSProcessInfo.processInfo.processIdentifier),
            @"systemVersion": UIDevice.currentDevice.systemVersion,
            @"deviceModel": UIDevice.currentDevice.model,
            @"deviceName": UIDevice.currentDevice.name,
            @"hardware": FLEXBridgeHardware() ?: @"",
            @"port": @(bridge.port),
            @"directory": @(bridge.isDirectory),
            @"remoteAccessEnabled": @(bridge.token != nil),
            @"screen": @{ @"width": @(screen.bounds.size.width),
                          @"height": @(screen.bounds.size.height),
                          @"scale": @(screen.scale) },
            @"windowCount": @(FLEXUtility.allWindows.count),
            @"commands": bridge.commandNames
        };
    }];

    FLEX_CMD("set_token") {
        FLEXBridge *bridge = weakBridge;
        id raw = args[@"token"];
        NSString *token = [raw isKindOfClass:NSString.class] && [raw length] ? raw : nil;
        [bridge setRemoteToken:token];
        return @{ @"remoteAccessEnabled": @(bridge.token != nil), @"port": @(bridge.port) };
    }];

    FLEX_CMD("hierarchy") {
        FLEXBridgeWalk walk = {
            .remaining = FLEXBridgeInt(args, @"max_nodes", 2000),
            .maxDepth = FLEXBridgeInt(args, @"depth", 40),
            .includeHidden = FLEXBridgeBool(args, @"include_hidden", NO),
            .includeText = FLEXBridgeBool(args, @"include_text", YES)
        };

        NSMutableArray *roots = [NSMutableArray new];
        if (args[@"address"]) {
            id target = FLEXBridgeResolve(args[@"address"], error);
            if (*error) {
                return nil;
            }
            if (![target isKindOfClass:UIView.class]) {
                *error = FLEXBridgeError(@"%@ is not a UIView", args[@"address"]);
                return nil;
            }
            [roots addObject:FLEXBridgeViewNode(target, 0, &walk)];
            FLEXBridgePreviewShow(args, @[(UIView *)target], @"view_hierarchy from %@",
                                  NSStringFromClass([target class]));

            // The subtree alone doesn't say where the element sits. The chain
            // above it is a dozen one-line refs and answers "what is this
            // inside of" without pulling the whole window down.
            if (FLEXBridgeBool(args, @"ancestors", YES)) {
                NSMutableArray<UIView *> *chain = [NSMutableArray new];
                for (UIView *up = [target superview]; up; up = up.superview) {
                    [chain insertObject:up atIndex:0];
                }
                [chain addObject:(UIView *)target];

                // Root first, each step carrying its depth and which subview it
                // is, so "how far down is this" is a read and not a count. The
                // chain is also where the ComponentKit question gets asked
                // first, so it answers it: which step CK mounts, and which
                // component subtree the element is therefore inside of.
                NSMutableArray *steps = [NSMutableArray new];
                NSString *ckOwner = nil;
                for (NSUInteger i = 0; i < chain.count; i++) {
                    UIView *step_view = chain[i];
                    NSMutableDictionary *step =
                        [(FLEXBridgeViewRef(step_view) ?: @{}) mutableCopy];
                    step[@"depth"] = @(i);
                    step[@"subviewIndex"] = step_view.superview
                        ? @([step_view.superview.subviews indexOfObject:step_view])
                        : NSNull.null;
                    ckOwner = FLEXBridgeStampComponentKit(step_view, step, ckOwner);
                    [steps addObject:step];
                }
                NSMutableDictionary *leaf = steps.lastObject;
                [steps removeLastObject];
                return @{
                    @"roots": roots, @"ancestors": steps, @"self": leaf,
                    @"depthFromRoot": @(steps.count),
                    @"hiddenOmitted": @(walk.hiddenSkipped),
                    @"nodeBudgetLeft": @(MAX(walk.remaining, 0))
                };
            }
        } else {
            for (UIWindow *window in FLEXBridgeWindows(args)) {
                [roots addObject:FLEXBridgeViewNode(window, 0, &walk)];
            }
        }
        return @{
            @"roots": roots,
            @"hiddenOmitted": @(walk.hiddenSkipped),
            @"note": walk.hiddenSkipped
                ? @"nodes with hidden=YES were left out; pass include_hidden=true "
                   "to see them. An element missing from this tree is not "
                   "necessarily missing from the app"
                : @"",
            @"nodeBudgetLeft": @(MAX(walk.remaining, 0))
        };
    }];

    FLEX_CMD("view_controllers") {
        NSInteger depth = FLEXBridgeInt(args, @"depth", 20);
        NSMutableArray *roots = [NSMutableArray new];
        for (UIWindow *window in FLEXBridgeWindows(args)) {
            if (!window.rootViewController) {
                continue;
            }
            [roots addObject:@{
                @"window": FLEXBridgeAddress(window),
                @"windowClass": NSStringFromClass(window.class),
                @"root": FLEXBridgeControllerNode(window.rootViewController, depth)
            }];
        }
        UIViewController *top = [FLEXUtility topViewControllerInWindow:FLEXUtility.appKeyWindow];
        return @{
            @"windows": roots,
            @"topViewController": top ? NSStringFromClass(top.class) : NSNull.null,
            @"topViewControllerAddress": FLEXBridgeAddress(top) ?: NSNull.null
        };
    }];

    FLEX_CMD("describe") {
        id target = FLEXBridgeTarget(args, error);
        return *error ? nil : FLEXBridgeDescribe(target, args);
    }];

    FLEX_CMD("get") {
        id target = FLEXBridgeTarget(args, error);
        if (*error) {
            return nil;
        }
        NSString *name = FLEXBridgeString(args, @"name") ?: FLEXBridgeString(args, @"keyPath");
        if (!name) {
            *error = FLEXBridgeError(@"'name' is required");
            return nil;
        }

        @try {
            id value = [name containsString:@"."]
                ? [target valueForKeyPath:name]
                : [target valueForKey:name];
            return @{ @"name": name, @"value": FLEXBridgeSummarize(value, 2) };
        } @catch (NSException *exception) {
            // KVC refuses plenty of real ivars; fall back to the ivar itself.
            FLEXIvar *ivar = [FLEXIvar named:name onClass:[target class]];
            if (!ivar) {
                ivar = [FLEXIvar named:[@"_" stringByAppendingString:name]
                               onClass:[target class]];
            }
            if (ivar) {
                return @{ @"name": ivar.name, @"viaIvar": @YES,
                          @"value": FLEXBridgeSummarize([ivar getPotentiallyUnboxedValue:target], 2) };
            }
            *error = FLEXBridgeError(@"%@ has no '%@' (%@)",
                                     NSStringFromClass([target class]), name, exception.reason);
            return nil;
        }
    }];

    FLEX_CMD("set") {
        id target = FLEXBridgeTarget(args, error);
        if (*error) {
            return nil;
        }
        NSString *name = FLEXBridgeString(args, @"name");
        if (!name) {
            *error = FLEXBridgeError(@"'name' is required");
            return nil;
        }

        id raw = args[@"value"];
        id value = nil;
        if ([raw isKindOfClass:NSArray.class]) {
            NSString *encoding = FLEXBridgeStructEncodingFor([target class], name);
            if (encoding) {
                value = FLEXBridgeStructFromScalars(encoding.UTF8String, raw, error);
                if (*error) {
                    return nil;
                }
            }
        }
        if (!value) {
            value = FLEXBridgeUnbox(raw, error);
            if (*error) {
                return nil;
            }
        }

        BOOL forceIvar = [FLEXBridgeString(args, @"kind") isEqualToString:@"ivar"];
        if (!forceIvar) {
            @try {
                [target setValue:value forKey:name];
                return @{ @"name": name, @"set": @YES, @"via": @"kvc" };
            } @catch (NSException *exception) {
                forceIvar = YES;
            }
        }

        FLEXIvar *ivar = [FLEXIvar named:name onClass:[target class]]
            ?: [FLEXIvar named:[@"_" stringByAppendingString:name] onClass:[target class]];
        if (!ivar) {
            *error = FLEXBridgeError(@"%@ has no settable '%@'",
                                     NSStringFromClass([target class]), name);
            return nil;
        }
        [ivar setValue:value onObject:target];
        return @{ @"name": ivar.name, @"set": @YES, @"via": @"ivar" };
    }];

    FLEX_CMD("call") {
        id target = FLEXBridgeTarget(args, error);
        if (*error) {
            return nil;
        }
        NSString *selector = FLEXBridgeString(args, @"selector");
        if (!selector) {
            *error = FLEXBridgeError(@"'selector' is required");
            return nil;
        }
        NSArray *callArgs = [args[@"args"] isKindOfClass:NSArray.class] ? args[@"args"] : @[];

        // Under the signal guard, like a property read. The first thing invoking
        // does is message the target, so an address that has gone stale since
        // the agent was given it takes the app down here, and FLEX's validity
        // check cannot see it coming.
        __block NSError *failure = nil;
        id value = FLEXBridgeSafeValue(^id{
            return FLEXBridgeInvoke(target, selector, callArgs, &failure);
        });
        if (failure) {
            *error = failure;
            return nil;
        }
        return @{ @"selector": selector, @"returnValue": value };
    }];

    FLEX_CMD("hit_test") {
        CGPoint point = CGPointMake([args[@"x"] doubleValue], [args[@"y"] doubleValue]);
        NSMutableArray *hits = [NSMutableArray new];
        NSMutableArray<UIView *> *hitViews = [NSMutableArray new];
        // Front-most window first, so hits[0] is what a real touch would reach.
        for (UIWindow *window in FLEXBridgeWindows(args).reverseObjectEnumerator) {
            if (window.hidden) {
                continue;
            }
            UIView *hit = [window hitTest:[window convertPoint:point fromView:nil] withEvent:nil];
            if (!hit) {
                continue;
            }
            NSMutableArray *chain = [NSMutableArray new];
            for (UIView *view = hit; view; view = view.superview) {
                [chain addObject:@{
                    @"address": FLEXBridgeAddress(view),
                    @"class": NSStringFromClass(view.class),
                    @"frame": FLEXBridgeRectDict(view.frame)
                }];
            }
            [hits addObject:@{
                @"window": NSStringFromClass(window.class),
                @"hit": chain.firstObject,
                @"text": FLEXBridgeViewText(hit) ?: NSNull.null,
                @"superviewChain": chain
            }];
            [hitViews addObject:hit];
        }
        FLEXBridgePreviewShow(args, hitViews, @"hit_test (%.0f, %.0f) - %@", point.x, point.y,
                              hitViews.firstObject
                                  ? NSStringFromClass(hitViews.firstObject.class) : @"nothing");
        return @{ @"point": @{ @"x": @(point.x), @"y": @(point.y) }, @"hits": hits };
    }];

    FLEX_CMD("find_views") {
        NSString *className = FLEXBridgeString(args, @"class");
        NSString *text = FLEXBridgeString(args, @"text");
        NSString *label = FLEXBridgeString(args, @"accessibilityLabel");
        NSString *identifier = FLEXBridgeString(args, @"accessibilityIdentifier");
        // What a search box does: one string, matched against anything the row
        // would have shown. The named fields above are ANDed and exact where it
        // matters; this is the loose one you reach for first.
        NSString *query = FLEXBridgeString(args, @"query");
        if (!className && !text && !label && !identifier && !query) {
            *error = FLEXBridgeError(@"give query, or one of class, text, "
                                      "accessibilityLabel, accessibilityIdentifier");
            return nil;
        }

        NSInteger limit = FLEXBridgeInt(args, @"limit", 50);
        BOOL visibleOnly = FLEXBridgeBool(args, @"visible_only", YES);
        NSMutableArray *matches = [NSMutableArray new];
        NSMutableArray<UIView *> *matchedViews = [NSMutableArray new];

        // `under` searches one element's subtree. Without it the only way to ask
        // "what does this cell contain" was to walk the tree by hand.
        NSArray<UIView *> *searchRoots = nil;
        if (args[@"under"]) {
            id root = FLEXBridgeResolve(args[@"under"], error);
            if (*error) {
                return nil;
            }
            if ([root isKindOfClass:UIViewController.class]) {
                root = [root view];
            }
            if (![root isKindOfClass:UIView.class]) {
                *error = FLEXBridgeError(@"under needs a UIView or a controller, got %@",
                                         NSStringFromClass([root class]));
                return nil;
            }
            searchRoots = @[(UIView *)root];
        } else {
            searchRoots = FLEXBridgeWindows(args);
        }

        // Explicit stack instead of recursion: these trees can be deep. Depth
        // rides along so a hit can say how far below the root it is.
        NSMutableArray<UIView *> *stack = [searchRoots mutableCopy];
        NSMutableArray<NSNumber *> *depths = [NSMutableArray new];
        for (NSUInteger i = 0; i < searchRoots.count; i++) {
            [depths addObject:@0];
        }
        BOOL exact = FLEXBridgeBool(args, @"exact", NO);
        NSInteger total = 0;
        while (stack.count) {
            UIView *view = stack.lastObject;
            NSInteger depth = depths.lastObject.integerValue;
            [stack removeLastObject];
            [depths removeLastObject];
            for (UIView *child in view.subviews) {
                [stack addObject:child];
                [depths addObject:@(depth + 1)];
            }

            if (visibleOnly) {
                UIView *blocker = nil;
                if (FLEXBridgeHiddenBecause(view, &blocker)) {
                    continue;
                }
            }
            NSString *viewText = FLEXBridgeViewText(view);
            // `exact` is the difference between "a label called Reels" and any
            // label containing it, which a hashtag does.
            BOOL matched = exact
                ? ((!className || [NSStringFromClass(view.class) isEqualToString:className]) &&
                   (!text || [viewText isEqualToString:text]) &&
                   (!label || [view.accessibilityLabel isEqualToString:label]) &&
                   (!identifier || [view.accessibilityIdentifier isEqualToString:identifier]))
                : ((!className || [NSStringFromClass(view.class) rangeOfString:className
                        options:NSCaseInsensitiveSearch].location != NSNotFound) &&
                   (!text || (viewText && [viewText rangeOfString:text
                        options:NSCaseInsensitiveSearch].location != NSNotFound)) &&
                   (!label || (view.accessibilityLabel && [view.accessibilityLabel
                        rangeOfString:label options:NSCaseInsensitiveSearch].location != NSNotFound)) &&
                   (!identifier || [view.accessibilityIdentifier isEqualToString:identifier]));
            if (matched && query) {
                matched = exact
                    ? ([NSStringFromClass(view.class) isEqualToString:query] ||
                       [viewText isEqualToString:query] ||
                       [view.accessibilityLabel isEqualToString:query] ||
                       [view.accessibilityIdentifier isEqualToString:query])
                    : (FLEXBridgeMatches(NSStringFromClass(view.class), query) ||
                       FLEXBridgeMatches(viewText, query) ||
                       FLEXBridgeMatches(view.accessibilityLabel, query) ||
                       FLEXBridgeMatches(view.accessibilityIdentifier, query));
            }
            if (!matched) {
                continue;
            }
            total++;
            if ((NSInteger)matches.count >= limit) {
                continue;  // counted, not returned: `count` must not read as a total
            }

            UIViewController *controller = [FLEXUtility viewControllerForAncestralView:view];
            [matches addObject:@{
                @"depth": @(depth),
                @"address": FLEXBridgeAddress(view),
                @"class": NSStringFromClass(view.class),
                @"frame": FLEXBridgeRectDict(view.frame),
                @"frameInWindow": FLEXBridgeRectDict([view convertRect:view.bounds toView:nil]),
                @"text": viewText ?: NSNull.null,
                @"accessibilityLabel": view.accessibilityLabel ?: NSNull.null,
                @"viewController": controller ? NSStringFromClass(controller.class) : NSNull.null
            }];
            [matchedViews addObject:view];
        }
        NSString *criteria = query ?: className ?: text ?: label ?: identifier;
        FLEXBridgePreviewShow(args, matchedViews, @"find_views \"%@\" - %lu %@",
                              criteria, (unsigned long)matchedViews.count,
                              matchedViews.count == 1 ? @"match" : @"matches");
        return @{
            @"matches": matches,
            @"count": @(matches.count),
            @"total": @(total),
            @"truncated": @(total > (NSInteger)matches.count),
            @"exact": @(exact)
        };
    }];

    FLEX_CMD("screenshot") {
        UIImage *image = nil;
        UIView *subject = nil;
        if (args[@"address"]) {
            id target = FLEXBridgeResolve(args[@"address"], error);
            if (*error) {
                return nil;
            }
            if ([target isKindOfClass:UIView.class]) {
                subject = target;
                image = [FLEXUtility previewImageForView:target];
            } else if ([target isKindOfClass:CALayer.class]) {
                image = [FLEXUtility previewImageForLayer:target];
            } else if ([target isKindOfClass:UIViewController.class]) {
                subject = [target view];
                image = [FLEXUtility previewImageForView:subject];
            } else if ([target isKindOfClass:UIImage.class]) {
                image = target;
            } else {
                *error = FLEXBridgeError(@"%@ is not a view, layer, controller or image",
                                         NSStringFromClass([target class]));
                return nil;
            }
        } else {
            image = FLEXBridgeScreenImage();
        }
        NSDictionary *encoded = FLEXBridgeEncodeImage(image, args, error);
        if (!encoded) {
            return nil;
        }

        // What was in the frame but could not be drawn, so a hole in the picture
        // can be told from nothing being there.
        NSMutableArray *holes = [NSMutableArray new];
        if (subject) {
            FLEXBridgeCollectBlankRegions(subject, holes);
        } else {
            for (UIWindow *window in FLEXUtility.allWindows) {
                if (!window.hidden && !FLEXBridgeIsDebuggerView(window)) {
                    FLEXBridgeCollectBlankRegions(window, holes);
                }
            }
        }
        if (holes.count) {
            NSMutableDictionary *withHoles = [encoded mutableCopy];
            withHoles[@"blankRegions"] = holes;
            withHoles[@"note"] = @"the areas in `blankRegions` are empty in this "
                "picture because their contents are on the GPU or in another "
                "process, not because nothing is there: video, Metal, OpenGL and "
                "hosted layers are not part of what a layer-tree capture can "
                "draw. Judge those areas by geometry, or have someone look at "
                "the screen";
            if (FLEXBridgeImageLooksBlank(image)) {
                withHoles[@"blank"] = @YES;
            }
            return withHoles;
        }
        if (!FLEXBridgeImageLooksBlank(image)) {
            return encoded;
        }
        NSMutableDictionary *flagged = [encoded mutableCopy];
        flagged[@"blank"] = @YES;
        flagged[@"note"] = @"every pixel is one colour, so the render came back "
            "empty rather than the screen being empty. Taken too soon after a "
            "relaunch is the usual cause: try again, and check view_controllers "
            "to see what is actually loaded";
        return flagged;
    }];

    FLEX_CMD("highlight") {
        // Used to add an overlay subview to the target, which put a view of
        // ours into the app's own hierarchy: where it then showed up in every
        // walk. The preview window draws outside the app entirely.
        id target = FLEXBridgeTarget(args, error);
        if (*error) {
            return nil;
        }
        if (![target isKindOfClass:UIView.class]) {
            *error = FLEXBridgeError(@"highlight needs a UIView");
            return nil;
        }
        UIView *view = target;
        FLEXBridgePreviewShow(args, @[view], @"%@ - %@",
                              FLEXBridgeViewText(view) ?: NSStringFromClass(view.class),
                              NSStringFromClass(view.class));
        return @{ @"previewing": FLEXBridgeAddress(view),
                  @"class": NSStringFromClass(view.class),
                  @"frameInWindow": FLEXBridgeRectDict([view convertRect:view.bounds toView:nil]) };
    }];

    FLEX_CMD("accessibility") {
        id root = args[@"address"] ? FLEXBridgeResolve(args[@"address"], error) : nil;
        if (*error) {
            return nil;
        }
        NSInteger budget = FLEXBridgeInt(args, @"max_nodes", 1500);
        NSInteger depth = FLEXBridgeInt(args, @"depth", 40);

        NSMutableArray *roots = [NSMutableArray new];
        for (id element in root ? @[root] : FLEXBridgeWindows(args)) {
            [roots addObject:FLEXBridgeAccessibilityNode(element, depth, &budget)];
        }

        // Searching the tree is what an agent actually wants most of the time
        // ("where is the element labelled Cart"), and a flat list of hits costs
        // a fraction of the tree.
        NSString *contains = FLEXBridgeString(args, @"contains");
        if (contains.length) {
            NSMutableArray *hits = [NSMutableArray new];
            NSMutableArray *queue = [roots mutableCopy];
            while (queue.count) {
                NSDictionary *node = queue.firstObject;
                [queue removeObjectAtIndex:0];
                for (NSDictionary *child in node[@"children"]) {
                    [queue addObject:child];
                }
                if (FLEXBridgeMatches(node[@"label"], contains) ||
                    FLEXBridgeMatches(node[@"value"], contains) ||
                    FLEXBridgeMatches(node[@"identifier"], contains) ||
                    FLEXBridgeMatches(node[@"class"], contains)) {
                    NSMutableDictionary *hit = [node mutableCopy];
                    [hit removeObjectForKey:@"children"];
                    [hits addObject:hit];
                }
            }
            return @{ @"contains": contains, @"matched": @(hits.count), @"elements": hits };
        }
        return @{ @"roots": roots };
    }];

    FLEX_CMD("tap") {
        UIView *view = nil;
        if (args[@"x"] && args[@"y"]) {
            CGPoint point = CGPointMake([args[@"x"] doubleValue], [args[@"y"] doubleValue]);
            for (UIWindow *window in FLEXBridgeWindows(args).reverseObjectEnumerator) {
                if (window.hidden) {
                    continue;
                }
                view = [window hitTest:[window convertPoint:point fromView:nil] withEvent:nil];
                if (view) {
                    break;
                }
            }
            if (!view) {
                *error = FLEXBridgeError(@"nothing at (%@, %@)", args[@"x"], args[@"y"]);
                return nil;
            }
        } else {
            id target = FLEXBridgeTarget(args, error);
            if (*error) {
                return nil;
            }
            if (![target isKindOfClass:UIView.class]) {
                *error = FLEXBridgeError(@"tap needs a UIView, or x and y");
                return nil;
            }
            view = target;
        }

        // Walk up until we find something with an action to fire: the hit view
        // is often a label inside the button you meant.
        NSMutableArray<NSString *> *candidates = [NSMutableArray new];
        NSMutableArray *blocks = [NSMutableArray new];
        NSMutableArray<NSString *> *other = [NSMutableArray new];
        NSMutableArray *otherBlocks = [NSMutableArray new];
        UIView *responder = view;
        // Anything at all used to end the walk, so one recognizer that cannot
        // answer a tap hid the handler one view up: a tab bar item whose only
        // recognizer was a tweak's long press reported that as the best
        // candidate for a plain tap, and the tab never switched. Only something
        // that answers a tap stops the search now.
        for (int i = 0; i < 6 && responder && !candidates.count; i++) {
            FLEXBridgeCollectActions(responder, candidates, blocks, other, otherBlocks);
            if (!candidates.count) {
                responder = responder.superview;
            }
        }
        BOOL answersTap = candidates.count > 0;
        [candidates addObjectsFromArray:other];
        [blocks addObjectsFromArray:otherBlocks];

        // One action by default. Firing every recognizer on a view sends a long
        // press and a double tap with the tap, which on a real account navigates
        // somewhere nobody asked for and triggers whatever else is listening.
        BOOL every = FLEXBridgeBool(args, @"all", NO);
        BOOL dryRun = FLEXBridgeBool(args, @"dry_run", NO);
        NSArray<NSString *> *fired = @[];
        // Firing a long press because nothing else was there is not tapping,
        // and it is how a settings panel opened instead of a tab switching.
        // all=true already means "including long presses", so it is the opt-in.
        if (!dryRun && blocks.count && (answersTap || every)) {
            NSArray *chosen = every ? blocks : @[blocks.firstObject];
            for (void (^fire)(void) in chosen) {
                fire();
            }
            fired = every ? [candidates copy] : @[candidates.firstObject];
        }

        NSString *note;
        if (!candidates.count) {
            note = @"no control actions or gesture targets found; this is not a "
                    "real touch, so use a WebDriverAgent-based tool for that";
        } else if (!answersTap) {
            note = @"nothing from this view up answers a tap: every candidate is a "
                    "long press, a multiple tap or another recognizer that a tap "
                    "would not trigger, so none was fired and this element cannot "
                    "be tapped through the bridge. Pass all=true to fire them "
                    "anyway, knowing they do something other than tapping";
        } else if (dryRun) {
            note = @"dry_run: nothing was fired. `candidates` is what a real call "
                    "would fire, best first";
        } else if (every) {
            note = @"all=true: fired every candidate, including long presses and "
                    "double taps";
        } else {
            note = @"fired the best candidate only. `candidates` lists the rest; "
                    "pass all=true to fire them too, or dry_run=true to fire none";
        }

        // What a handler will read, since this call gives it nothing. Firing a
        // target/action by hand carries no touch: the recognizer's state stays
        // Possible and its location is still the last real one. Reported so a
        // reply that looks right can be checked against where the app will
        // think the finger was.
        NSMutableArray *recognizers = [NSMutableArray new];
        for (UIGestureRecognizer *recognizer in responder.gestureRecognizers) {
            if (!recognizer.isEnabled) {
                continue;
            }
            CGPoint last = [recognizer locationInView:nil];
            [recognizers addObject:@{
                @"recognizer": NSStringFromClass(recognizer.class),
                @"attachedTo": FLEXBridgeAddress(recognizer.view) ?: NSNull.null,
                @"attachedToClass": recognizer.view
                    ? NSStringFromClass(recognizer.view.class) : NSNull.null,
                @"lastTouchInWindow": @{ @"x": @(last.x), @"y": @(last.y) },
                @"state": @(recognizer.state)
            }];
        }

        NSMutableDictionary *reply = [@{
            @"hitView": FLEXBridgeAddress(view),
            @"hitViewClass": NSStringFromClass(view.class),
            @"actionTarget": FLEXBridgeAddress(responder) ?: NSNull.null,
            @"actionTargetClass": NSStringFromClass(responder.class),
            @"fired": fired,
            @"candidates": candidates,
            @"recognizers": recognizers,
            @"note": note
        } mutableCopy];

        // The quiet wrong answer: a recognizer on a shared ancestor works out
        // what was tapped from the touch location, and the location it reads is
        // the last real touch. Read off a tab bar, where tapping Notifications
        // by address switched to Marketplace twice and the reply looked right
        // both times, because it echoes the address that was asked for.
        if (responder != view && responder.gestureRecognizers.count) {
            // Beside hitView rather than inside `recognizers`, so one read says
            // the recognizer is shared: that is what the reader needs first.
            reply[@"recognizerOwner"] = [NSString stringWithFormat:@"<%@: %@>",
                                         NSStringFromClass(responder.class),
                                         FLEXBridgeAddress(responder)];
        }
        if (fired.count && responder != view) {
            reply[@"warning"] = @"the action fired belongs to a recognizer on an "
                "ancestor, not on the view you named, and firing a target/action by "
                "hand carries no touch: a handler that works out what was tapped from "
                "the touch location reads the last real one instead, which `recognizers` "
                "reports as lastTouchInWindow. On anything that shares one recognizer "
                "between siblings, a tab bar above all, this acts on the wrong element "
                "while looking correct. Check lastTouchInWindow against the frame you "
                "meant, and prefer the app's own method through call_method";
        }
        return reply;
    }];

    FLEX_CMD("visibility") {
        id target = FLEXBridgeTarget(args, error);
        if (*error) {
            return nil;
        }
        if ([target isKindOfClass:UIViewController.class]) {
            target = [target view];
        }
        if (![target isKindOfClass:UIView.class]) {
            *error = FLEXBridgeError(@"visibility needs a UIView or a controller, got %@",
                                     NSStringFromClass([target class]));
            return nil;
        }
        UIView *view = target;
        UIView *blocker = nil;
        NSString *reason = FLEXBridgeHiddenBecause(view, &blocker);

        NSMutableArray *chain = [NSMutableArray new];
        for (UIView *node = view; node && chain.count < 60; node = node.superview) {
            [chain addObject:@{
                @"address": FLEXBridgeAddress(node),
                @"class": NSStringFromClass(node.class),
                @"hidden": @(node.hidden),
                @"alpha": @(node.alpha),
                @"size": @{ @"width": @(node.bounds.size.width),
                            @"height": @(node.bounds.size.height) },
                @"clipsToBounds": @(node.clipsToBounds),
                @"blocks": @(node == blocker)
            }];
        }

        // Nothing in the chain hides it, so ask whether something sits on top:
        // a hit test at its centre that lands outside its own subtree.
        id covered = NSNull.null;
        UIWindow *window = [view isKindOfClass:UIWindow.class] ? (UIWindow *)view : view.window;
        if (!reason && window) {
            CGPoint centre = [view convertPoint:CGPointMake(CGRectGetMidX(view.bounds),
                                                            CGRectGetMidY(view.bounds))
                                         toView:window];
            UIView *hit = [window hitTest:centre withEvent:nil];
            if (hit && hit != view && ![hit isDescendantOfView:view]) {
                covered = FLEXBridgeViewRef(hit) ?: NSNull.null;
                reason = [NSString stringWithFormat:@"covered by %@",
                          NSStringFromClass(hit.class)];
            }
        }

        UIViewController *controller = [FLEXUtility viewControllerForAncestralView:view];
        return @{
            @"address": FLEXBridgeAddress(view),
            @"class": NSStringFromClass(view.class),
            @"visible": @(reason == nil),
            @"reason": reason ?: NSNull.null,
            @"blocker": blocker ? (FLEXBridgeViewRef(blocker) ?: NSNull.null) : NSNull.null,
            @"coveredBy": covered,
            @"window": window ? (FLEXBridgeAddress(window) ?: NSNull.null) : NSNull.null,
            @"viewController": controller ? NSStringFromClass(controller.class) : NSNull.null,
            @"frameInWindow": FLEXBridgeRectDict([view convertRect:view.bounds toView:nil]),
            @"chain": chain
        };
    }];

    FLEX_CMD("watch") {
        static NSMutableDictionary<NSString *, FLEXBridgeWatcher *> *watchers = nil;
        static dispatch_once_t watchOnce;
        dispatch_once(&watchOnce, ^{ watchers = [NSMutableDictionary new]; });

        NSString *action = FLEXBridgeString(args, @"action") ?: @"start";

        if ([action isEqualToString:@"list"]) {
            NSMutableArray *open = [NSMutableArray new];
            for (NSString *key in watchers) {
                [open addObject:@{ @"watch": key,
                                   @"changes": @(watchers[key].changes.count) }];
            }
            return @{ @"watching": open };
        }

        NSString *name = FLEXBridgeString(args, @"name");
        if (!name.length) {
            *error = FLEXBridgeError(@"watch needs name, the property to watch");
            return nil;
        }
        id target = FLEXBridgeTarget(args, error);
        if (*error) {
            return nil;
        }
        NSString *key = [NSString stringWithFormat:@"%@/%@",
                         FLEXBridgeAddress(target) ?: @"?", name];

        if ([action isEqualToString:@"start"]) {
            if (watchers[key]) {
                return @{ @"watch": key, @"already": @YES,
                          @"changes": @(watchers[key].changes.count) };
            }
            FLEXBridgeWatcher *watcher = [FLEXBridgeWatcher new];
            watcher.subject = target;
            watcher.keyPath = name;
            watcher.changes = [NSMutableArray new];
            @try {
                [target addObserver:watcher
                         forKeyPath:name
                            options:NSKeyValueObservingOptionOld | NSKeyValueObservingOptionNew
                            context:NULL];
            } @catch (NSException *trouble) {
                *error = FLEXBridgeError(@"cannot watch '%@' on %@: %@", name,
                                         NSStringFromClass([target class]),
                                         trouble.reason ?: @"not observable");
                return nil;
            }
            watchers[key] = watcher;
            return @{
                @"watch": key,
                @"class": NSStringFromClass([target class]),
                @"note": @"watching. Call again with action=read for the changes and "
                          "who made them, and action=stop when done: the object is "
                          "held alive until you do. A write that bypasses the setter, "
                          "such as a direct ivar store or layout touching the backing "
                          "store, does not notify and will not appear"
            };
        }

        FLEXBridgeWatcher *watcher = watchers[key];
        if (!watcher) {
            *error = FLEXBridgeError(@"not watching '%@' on that object; "
                                      "action=start first", name);
            return nil;
        }

        if ([action isEqualToString:@"read"]) {
            NSInteger limit = FLEXBridgeInt(args, @"limit", 50);
            NSArray *recent = watcher.changes.count > (NSUInteger)limit
                ? [watcher.changes subarrayWithRange:
                   NSMakeRange(watcher.changes.count - limit, limit)]
                : [watcher.changes copy];
            return @{
                @"watch": key, @"total": @(watcher.changes.count),
                @"changes": recent,
                @"note": watcher.changes.count ? @""
                    : @"no change recorded yet. Reproduce what moves it, then read "
                       "again; a write that bypasses the setter never notifies"
            };
        }

        if ([action isEqualToString:@"stop"]) {
            @try {
                [watcher.subject removeObserver:watcher forKeyPath:watcher.keyPath];
            } @catch (NSException *trouble) {
                // Already gone is the outcome we wanted.
            }
            NSUInteger seen = watcher.changes.count;
            watcher.subject = nil;
            [watchers removeObjectForKey:key];
            return @{ @"watch": key, @"stopped": @YES, @"changes": @(seen) };
        }

        *error = FLEXBridgeError(@"action must be start, read, stop or list");
        return nil;
    }];

    FLEX_CMD("classes") {
        NSString *query = FLEXBridgeString(args, @"query");
        NSInteger limit = FLEXBridgeInt(args, @"limit", 200);

        id walked = FLEXBridgeGuardedClassWalk(args, error, ^id{
            unsigned int count = 0;
            Class *classes = objc_copyClassList(&count);
            NSMutableArray *names = [NSMutableArray new];
            NSInteger total = 0;
            for (unsigned int i = 0; i < count; i++) {
                // class_getName never touches the class body, so this stays safe
                // even for classes that would crash on +initialize.
                NSString *name = @(class_getName(classes[i]));
                if (query && [name rangeOfString:query
                        options:NSCaseInsensitiveSearch].location == NSNotFound) {
                    continue;
                }
                total++;
                [names addObject:name];
            }
            free(classes);

            // Sort before truncating, or `limit` hands back an arbitrary slice of
            // the matches rather than the obvious ones.
            [names sortUsingSelector:@selector(compare:)];
            NSArray *page = names.count > (NSUInteger)limit
                ? [names subarrayWithRange:NSMakeRange(0, limit)] : names;
            return @{ @"classes": page, @"matched": @(total), @"loaded": @(count) };
        });
        return *error ? nil : walked;
    }];

    FLEX_CMD("class_info") {
        NSString *name = FLEXBridgeString(args, @"name");
        Class cls = name ? NSClassFromString(name) : nil;
        if (!cls) {
            *error = FLEXBridgeError(@"no class named '%@'", name ?: @"(none)");
            return nil;
        }

        FLEXMirror *mirror = [FLEXMirror reflect:cls];
        NSMutableArray *methods = [NSMutableArray new];
        for (FLEXMethod *method in mirror.methods) {
            [methods addObject:@{ @"selector": method.selectorString ?: @"?",
                                  @"signature": method.signatureString ?: @"?",
                                  @"kind": @"instance" }];
        }
        for (FLEXMethod *method in mirror.classMethods) {
            [methods addObject:@{ @"selector": method.selectorString ?: @"?",
                                  @"signature": method.signatureString ?: @"?",
                                  @"kind": @"class" }];
        }

        NSMutableArray *properties = [NSMutableArray new];
        for (FLEXProperty *property in mirror.properties) {
            [properties addObject:@{ @"name": property.name,
                                     @"attributes": property.attributes.string ?: @"" }];
        }
        NSMutableArray *ivars = [NSMutableArray new];
        for (FLEXIvar *ivar in mirror.ivars) {
            [ivars addObject:@{ @"name": ivar.name, @"type": ivar.typeEncoding ?: @"?",
                                @"offset": @(ivar.offset) }];
        }
        NSMutableArray *protocols = [NSMutableArray new];
        for (FLEXProtocol *protocol in mirror.protocols) {
            [protocols addObject:protocol.name ?: @"?"];
        }

        Class superclass = class_getSuperclass(cls);
        NSInteger limit = FLEXBridgeInt(args, @"limit", 200);
        NSMutableArray *cut = [NSMutableArray new];
        NSMutableDictionary *report = [@{
            @"name": NSStringFromClass(cls),
            @"superclass": superclass ? NSStringFromClass(superclass) : NSNull.null,
            @"instanceSize": @(class_getInstanceSize(cls)),
            @"image": @(class_getImageName(cls) ?: "(none)"),
            @"counts": @{ @"methods": @(methods.count), @"properties": @(properties.count),
                          @"ivars": @(ivars.count), @"protocols": @(protocols.count) },
            @"methods": FLEXBridgeCap(methods, limit, @"methods", cut),
            @"properties": FLEXBridgeCap(properties, limit, @"properties", cut),
            @"ivars": FLEXBridgeCap(ivars, limit, @"ivars", cut),
            @"protocols": FLEXBridgeCap(protocols, limit, @"protocols", cut)
        } mutableCopy];
        if (cut.count) {
            report[@"truncated"] = cut;
            report[@"note"] = @"pass a higher limit for more of a section";
        }
        return report;
    }];

    FLEX_CMD("probe") {
        id target = FLEXBridgeTarget(args, error);
        if (*error) {
            return nil;
        }
        id raw = args[@"names"];
        if (![raw isKindOfClass:NSArray.class] || ![raw count]) {
            *error = FLEXBridgeError(@"probe needs names, an array of keys to try");
            return nil;
        }

        // A model that declares no properties and no methods leaves guessing as
        // the only way in, and guessing one key per call is six calls to learn
        // nothing. Try them together and say which answered.
        NSMutableArray *answered = [NSMutableArray new];
        NSMutableArray *refused = [NSMutableArray new];
        for (id item in (NSArray *)raw) {
            if (![item isKindOfClass:NSString.class]) {
                continue;
            }
            NSString *key = item;
            __block NSString *failure = nil;
            id value = FLEXBridgeSafeValue(^id{
                @try {
                    return [target valueForKey:key];
                } @catch (NSException *trouble) {
                    failure = trouble.reason ?: trouble.name ?: @"threw";
                    return nil;
                }
            });
            if (failure) {
                [refused addObject:@{ @"name": key, @"error": failure }];
            } else {
                [answered addObject:@{ @"name": key,
                                       @"value": FLEXBridgeSummarize(value, 2) ?: NSNull.null }];
            }
        }
        return @{
            @"address": FLEXBridgeAddress(target),
            @"class": NSStringFromClass([target class]),
            @"answered": answered,
            @"refused": refused,
            @"note": answered.count ? @""
                : @"none answered. inspect_class on the class name, or "
                   "element_details with members, may show what it does carry"
        };
    }];

    FLEX_CMD("instances") {
        NSString *name = FLEXBridgeString(args, @"class");
        if (!NSClassFromString(name ?: @"")) {
            *error = FLEXBridgeError(@"no class named '%@'", name ?: @"(none)");
            return nil;
        }
        NSInteger limit = FLEXBridgeInt(args, @"limit", 50);
        NSString *selector = FLEXBridgeString(args, @"call");

        // Locks the heap between callbacks; keep it off a hot path.
        NSArray<FLEXObjectRef *> *refs = FLEXBridgeGuardedClassWalk(args, error, ^id{
            return [FLEXHeapEnumerator instancesOfClassWithName:name retained:NO];
        });
        if (*error) {
            return nil;
        }
        NSMutableArray *out = [NSMutableArray new];
        for (FLEXObjectRef *ref in refs) {
            if ((NSInteger)out.count >= limit) {
                break;
            }
            if (!FLEXPointerIsValidObjcObject((__bridge void *)ref.object)) {
                continue;
            }
            NSMutableDictionary *entry = [@{
                @"address": FLEXBridgeAddress(ref.object),
                @"class": NSStringFromClass([ref.object class]),
                @"summary": ref.summary ?: @""
            } mutableCopy];
            if (selector.length) {
                NSError *refused = nil;
                id value = FLEXBridgeInvoke(ref.object, selector, args[@"call_args"], &refused);
                entry[selector] = refused ? NSNull.null
                    : (FLEXBridgeSummarize(value, 2) ?: NSNull.null);
                if (refused) {
                    entry[@"error"] = refused.localizedDescription ?: @"refused";
                }
            }
            [out addObject:entry];
        }
        return @{ @"class": name, @"total": @(refs.count),
                  @"called": selector ?: NSNull.null, @"instances": out };
    }];

    FLEX_CMD("references") {
        id target = FLEXBridgeTarget(args, error);
        if (*error) {
            return nil;
        }
        NSInteger limit = FLEXBridgeInt(args, @"limit", 50);

        NSArray<FLEXObjectRef *> *refs = FLEXBridgeGuardedClassWalk(args, error, ^id{
            return [FLEXHeapEnumerator objectsWithReferencesToObject:target retained:NO];
        });
        if (*error) {
            return nil;
        }
        NSMutableArray *out = [NSMutableArray new];
        for (FLEXObjectRef *ref in refs) {
            if ((NSInteger)out.count >= limit) {
                break;
            }
            [out addObject:@{ @"address": FLEXBridgeAddress(ref.object),
                              @"class": NSStringFromClass([ref.object class]),
                              @"reference": ref.reference ?: @"" }];
        }
        return @{ @"total": @(refs.count), @"referencedBy": out };
    }];

    FLEX_CMD("heap_summary") {
        NSInteger limit = FLEXBridgeInt(args, @"limit", 50);
        FLEXHeapSnapshot *snapshot = FLEXBridgeGuardedClassWalk(args, error, ^id{
            return [FLEXHeapEnumerator generateHeapSnapshot];
        });
        if (*error) {
            return nil;
        }
        NSArray *sorted = [snapshot.classNames sortedArrayUsingComparator:^NSComparisonResult(id a, id b) {
            return [snapshot.instanceCountsForClassNames[b]
                    compare:snapshot.instanceCountsForClassNames[a]];
        }];

        NSMutableArray *top = [NSMutableArray new];
        for (NSString *name in sorted) {
            if ((NSInteger)top.count >= limit) {
                break;
            }
            NSNumber *count = snapshot.instanceCountsForClassNames[name];
            NSNumber *size = snapshot.instanceSizesForClassNames[name];
            [top addObject:@{ @"class": name, @"instances": count ?: @0,
                              @"instanceSize": size ?: @0,
                              @"approxBytes": @(count.unsignedLongLongValue *
                                                size.unsignedLongLongValue) }];
        }
        return @{ @"classesOnHeap": @(snapshot.classNames.count), @"top": top };
    }];

    FLEX_CMD("defaults") {
        NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
        NSString *action = FLEXBridgeString(args, @"action") ?: @"all";
        NSString *key = FLEXBridgeString(args, @"key");

        if ([action isEqualToString:@"all"]) {
            NSString *domain = NSBundle.mainBundle.bundleIdentifier;
            NSDictionary *values = domain
                ? [defaults persistentDomainForName:domain]
                : defaults.dictionaryRepresentation;
            NSString *contains = FLEXBridgeString(args, @"contains");
            if (contains.length) {
                NSMutableDictionary *hits = [NSMutableDictionary new];
                for (NSString *name in values) {
                    id value = values[name];
                    if (FLEXBridgeMatches(name, contains) ||
                        FLEXBridgeMatches([value description], contains)) {
                        hits[name] = value;
                    }
                }
                return @{ @"domain": domain ?: @"(global)", @"contains": contains,
                          @"matched": @(hits.count), @"of": @(values.count),
                          @"values": FLEXBridgeSummarize(hits, 3) };
            }
            return @{ @"domain": domain ?: @"(global)", @"count": @(values.count),
                      @"values": FLEXBridgeSummarize(values, 3) };
        }
        if (!key) {
            *error = FLEXBridgeError(@"'key' is required for action '%@'", action);
            return nil;
        }
        if ([action isEqualToString:@"get"]) {
            return @{ @"key": key, @"value": FLEXBridgeSummarize([defaults objectForKey:key], 3) };
        }
        if ([action isEqualToString:@"set"]) {
            id value = FLEXBridgeUnbox(args[@"value"], error);
            if (*error) {
                return nil;
            }
            [defaults setObject:value forKey:key];
            return @{ @"key": key, @"set": @YES };
        }
        if ([action isEqualToString:@"remove"]) {
            [defaults removeObjectForKey:key];
            return @{ @"key": key, @"removed": @YES };
        }
        *error = FLEXBridgeError(@"action must be all, get, set or remove");
        return nil;
    }];

    FLEX_CMD("files") {
        NSFileManager *disk = NSFileManager.defaultManager;
        NSString *path = FLEXBridgeString(args, @"path") ?: NSHomeDirectory();

        BOOL isDirectory = NO;
        if (![disk fileExistsAtPath:path isDirectory:&isDirectory]) {
            *error = FLEXBridgeError(@"no such path: %@", path);
            return nil;
        }

        NSString *find = FLEXBridgeString(args, @"find");
        if (find.length) {
            // Walking the sandbox by hand, one directory listing per call, is
            // how an agent burns its context. One search instead.
            //
            // The group containers are searched with it unless a path was named:
            // they are outside the home directory, so a search that skips them
            // reports "not found" for a file that is being written.
            NSInteger limit = FLEXBridgeInt(args, @"limit", 100);
            NSMutableArray *roots = [NSMutableArray arrayWithObject:path];
            if (!FLEXBridgeString(args, @"path")) {
                [roots addObjectsFromArray:FLEXBridgeGroupContainers()];
            }
            // Both ways this search can fall short used to be invisible, and a
            // short search answers "not found" for a file that is there: the
            // scan cap stopped it silently, and enumeratorAtPath: skips a
            // directory it cannot open without a word. Even root is sandboxed on
            // a rootless jailbreak, so other apps' bundles are exactly the case
            // that gets skipped. Say both, or the reply is a guess wearing a
            // number.
            NSMutableArray *hits = [NSMutableArray new];
            NSMutableArray *unreadable = [NSMutableArray new];
            NSInteger scanned = 0;
            BOOL capped = NO;
            for (NSString *root in roots) {
                NSDirectoryEnumerator *walk = [disk
                    enumeratorAtURL:[NSURL fileURLWithPath:root]
                    includingPropertiesForKeys:@[NSURLIsDirectoryKey, NSURLFileSizeKey]
                    options:0
                    errorHandler:^BOOL(NSURL *url, NSError *reason) {
                        if (unreadable.count < 20) {
                            [unreadable addObject:url.path ?: @"?"];
                        }
                        return YES;
                    }];
                for (NSURL *url in walk) {
                    scanned++;
                    if (scanned > 20000) {
                        capped = YES;  // a sandbox can hold a cache of tens of thousands
                        break;
                    }
                    if (!FLEXBridgeMatches(url.lastPathComponent, find)) {
                        continue;
                    }
                    if ((NSInteger)hits.count >= limit) {
                        break;
                    }
                    NSNumber *isDirectory = nil, *size = nil;
                    [url getResourceValue:&isDirectory forKey:NSURLIsDirectoryKey error:nil];
                    [url getResourceValue:&size forKey:NSURLFileSizeKey error:nil];
                    [hits addObject:@{
                        @"name": url.lastPathComponent ?: @"",
                        @"path": url.path ?: @"",
                        @"isDirectory": isDirectory ?: @NO,
                        @"size": size ?: @0
                    }];
                }
                if ((NSInteger)hits.count >= limit || capped) {
                    break;
                }
            }

            BOOL short_ = capped || (NSInteger)hits.count >= limit || unreadable.count;
            NSMutableDictionary *found = [@{
                @"roots": roots, @"find": find, @"scanned": @(scanned),
                @"matched": @(hits.count), @"entries": hits
            } mutableCopy];
            if (unreadable.count) {
                found[@"unreadable"] = unreadable;
            }
            if (short_) {
                found[@"complete"] = @NO;
                found[@"note"] = capped
                    ? @"stopped after 20000 entries: narrow `path` before concluding anything"
                    : ((NSInteger)hits.count >= limit
                       ? @"stopped at `limit`: there may be more"
                       : @"some directories could not be read, so a file inside one of them "
                         "would not be found here: see `unreadable`");
            } else {
                found[@"complete"] = @YES;
            }
            return found;
        }

        // What the path is decides what happens to it. Asking for a listing was
        // the default, so a file pointed at by name came back as an empty
        // directory listing: not an error, just the wrong answer, and it reads
        // as an empty file.
        if (isDirectory) {
            NSArray *names = [disk contentsOfDirectoryAtPath:path error:nil];
            NSMutableArray *entries = [NSMutableArray new];
            for (NSString *name in names) {
                NSString *child = [path stringByAppendingPathComponent:name];
                NSDictionary *attributes = [disk attributesOfItemAtPath:child error:nil];
                [entries addObject:@{
                    @"name": name,
                    @"path": child,
                    @"isDirectory": @([attributes[NSFileType] isEqual:NSFileTypeDirectory]),
                    @"size": attributes[NSFileSize] ?: @0,
                    @"modified": [attributes[NSFileModificationDate] description] ?: @""
                }];
            }
            return @{ @"path": path, @"home": NSHomeDirectory(), @"entries": entries };
        }

        NSInteger maxBytes = FLEXBridgeInt(args, @"max_bytes", 256 * 1024);
        // Mapped, so reaching the end of a large file does not pull all of it in.
        NSData *data = [NSData dataWithContentsOfFile:path
                                             options:NSDataReadingMappedIfSafe
                                               error:nil];
        if (!data) {
            *error = FLEXBridgeError(@"could not read %@", path);
            return nil;
        }

        // A negative offset counts back from the end, which is the only way to
        // reach the tail of a log that is still being written: by the time a
        // caller could work an offset out from `size`, the size has moved. Only
        // the first bytes were reachable before, so a 195KB trace file meant the
        // oldest 14KB of it and nothing else.
        NSInteger offset = FLEXBridgeInt(args, @"offset", 0);
        NSUInteger start = offset < 0
            ? (NSUInteger)MAX((NSInteger)0, (NSInteger)data.length + offset)
            : MIN((NSUInteger)offset, data.length);
        NSUInteger length = MIN((NSUInteger)MAX((NSInteger)0, maxBytes), data.length - start);
        NSData *slice = [data subdataWithRange:NSMakeRange(start, length)];
        NSString *text = [[NSString alloc] initWithData:slice encoding:NSUTF8StringEncoding];
        NSMutableDictionary *result = [@{
            @"path": path, @"size": @(data.length), @"offset": @(start),
            @"returned": @(slice.length),
            @"truncated": @(start + slice.length < data.length)
        } mutableCopy];
        // Text when it decodes, base64 when it doesn't: plists and images
        // both show up here.
        if (text) {
            result[@"text"] = text;
        } else {
            result[@"base64"] = [slice base64EncodedStringWithOptions:0];
        }
        return result;
    }];

    FLEX_CMD("network_log") {
        FLEXManager *manager = FLEXManager.sharedManager;
        if (FLEXBridgeBool(args, @"enable", NO) && !manager.isNetworkDebuggingEnabled) {
            manager.networkDebuggingEnabled = YES;
        }
        if (!manager.isNetworkDebuggingEnabled) {
            return @{ @"enabled": @NO, @"transactions": @[],
                      @"note": @"network recording is off; call again with "
                                "{\"enable\": true}, then reproduce the traffic" };
        }

        NSInteger limit = FLEXBridgeInt(args, @"limit", 25);
        BOOL wantBodies = FLEXBridgeBool(args, @"bodies", NO);
        FLEXNetworkRecorder *recorder = FLEXNetworkRecorder.defaultRecorder;

        NSString *contains = FLEXBridgeString(args, @"contains");
        NSString *wantMethod = FLEXBridgeString(args, @"method");
        NSInteger wantStatus = FLEXBridgeInt(args, @"status", 0);

        NSMutableArray *out = [NSMutableArray new];
        NSInteger seen = 0;
        for (FLEXHTTPTransaction *transaction in recorder.HTTPTransactions) {
            NSHTTPURLResponse *response = (NSHTTPURLResponse *)transaction.response;
            NSInteger status = [response respondsToSelector:@selector(statusCode)]
                ? response.statusCode : 0;
            seen++;
            if (!FLEXBridgeMatches(transaction.request.URL.absoluteString, contains)) {
                continue;
            }
            if (wantMethod.length &&
                ![transaction.request.HTTPMethod.lowercaseString
                    isEqualToString:wantMethod.lowercaseString]) {
                continue;
            }
            if (wantStatus > 0 && status != wantStatus) {
                continue;
            }
            if ((NSInteger)out.count >= limit) {
                break;
            }
            NSMutableDictionary *entry = [@{
                @"requestID": transaction.requestID ?: @"",
                @"method": transaction.request.HTTPMethod ?: @"",
                @"url": transaction.request.URL.absoluteString ?: @"",
                @"status": [response respondsToSelector:@selector(statusCode)]
                    ? @(response.statusCode) : NSNull.null,
                @"durationMs": @(transaction.duration * 1000),
                @"receivedBytes": @(transaction.receivedDataLength),
                @"state": @(transaction.state),
                @"isError": @(transaction.displayAsError),
                @"startTime": [transaction.startTime description] ?: @""
            } mutableCopy];
            if (transaction.error) {
                entry[@"error"] = transaction.error.localizedDescription ?: @"";
            }
            if (wantBodies) {
                NSData *body = [recorder cachedResponseBodyForTransaction:transaction];
                if (body) {
                    entry[@"responseBody"] = FLEXBridgeSummarize(body, 1);
                }
            }
            [out addObject:entry];
        }
        return @{ @"enabled": @YES, @"recorded": @(seen),
                  @"matched": @(out.count), @"transactions": out };
    }];

    FLEX_CMD("syslog") {
        static FLEXOSLogController *logs = nil;
        static dispatch_once_t once;
        dispatch_once(&once, ^{
            logs = [FLEXOSLogController withUpdateHandler:^(NSArray *messages) {}];
            logs.persistent = YES;
            [logs startMonitoring];
        });

        NSInteger limit = FLEXBridgeInt(args, @"limit", 100);
        NSString *filter = FLEXBridgeString(args, @"contains");
        NSString *sender = FLEXBridgeString(args, @"sender");
        NSArray *messages = logs.messages ?: @[];

        NSMutableArray *out = [NSMutableArray new];
        NSCountedSet *senders = [NSCountedSet new];
        NSUInteger unreadable = 0;
        for (FLEXSystemLogMessage *message in messages.reverseObjectEnumerator) {
            [senders addObject:message.sender ?: @"(none)"];
            // os_log writes this itself when it cannot line a format string up
            // with its arguments, and in a process whose formats live in images
            // the reader has no metadata for that is every message. Counted
            // before the filter, because "nothing matched" sent a session
            // looking for a logging fault in its own code for several minutes.
            if ([message.messageText containsString:@"<compose failure"]) {
                unreadable++;
            }
            if ((NSInteger)out.count >= limit) {
                continue;  // keep counting senders, so the reply can say what is here
            }
            if (sender && !FLEXBridgeMatches(message.sender, sender)) {
                continue;
            }
            if (filter && !FLEXBridgeMatches(message.messageText, filter)) {
                continue;
            }
            [out addObject:@{ @"date": [message.date description] ?: @"",
                              @"sender": message.sender ?: NSNull.null,
                              @"text": message.messageText ?: @"" }];
        }

        NSMutableArray *present = [NSMutableArray new];
        for (NSString *name in senders) {
            [present addObject:@{ @"sender": name, @"messages": @([senders countForObject:name]) }];
        }

        NSString *note;
        if (!messages.count) {
            note = @"the stream just started; reproduce the problem and call again";
        } else if (unreadable == messages.count) {
            note = @"every buffered message failed to compose, so there is no text "
                    "here to match against or to read, and nothing a filter can do "
                    "will help. That placeholder is os_log's own, written when a "
                    "format string cannot be lined up with its arguments, which is "
                    "what happens for a process whose format strings live in images "
                    "the reader holds no metadata for. Read the app's own log file "
                    "with browse_files, or take the log from the Mac instead";
        } else if (!out.count) {
            note = @"nothing matched. `senders` lists what is actually in the "
                    "buffer. This reads one formatted os_log stream for this "
                    "process: os_log arguments the subsystem has not marked "
                    "public arrive as <private>, and subsystem and category are "
                    "not carried at all, so neither can be filtered on";
        } else {
            note = @"";
        }
        return @{
            @"buffered": @(messages.count), @"unreadable": @(unreadable),
            @"messages": out, @"senders": present, @"note": note
        };
    }];

    FLEX_CMD("explorer") {
        NSString *action = FLEXBridgeString(args, @"action") ?: @"toggle";
        FLEXManager *manager = FLEXManager.sharedManager;
        FLEXExplorerViewController *explorer = FLEXBridgeExplorer();

        if ([action isEqualToString:@"show"]) {
            [manager showExplorer];
        } else if ([action isEqualToString:@"hide"]) {
            [manager hideExplorer];
        } else if ([action isEqualToString:@"toggle"]) {
            [manager toggleExplorer];
        } else if ([action isEqualToString:@"tree"]) {
            // Cleared first, and for two reasons: the outlines underneath the
            // tree are only in the way, and FLEX builds the tree from the
            // window list as it stands right now: the overlay would be a row.
            [FLEXBridgePreview.shared clear];
            // Cleared is not yet gone: the window list UIKit hands FLEX still
            // has the overlay in it until this runloop turn ends, and the tree
            // is built from that list. Give it the turn, then build.
            FLEXBridgeSettle(0.05, ^BOOL{ return NO; });
            [manager showExplorer];
            if (explorer.presentedViewController.isBeingDismissed) {
                *error = FLEXBridgeError(@"the last screen is still closing: try again");
                return nil;
            }
            if (!explorer.presentedViewController) {
                [explorer toggleViewsTool];
            }
            // And the tree arrives a turn later too, while this reply is meant
            // to carry the rows it is showing.
            FLEXBridgeSettle(1.0, ^BOOL{ return FLEXBridgePresentedTool() != nil; });
        } else if ([action isEqualToString:@"info"]) {
            id target = FLEXBridgeResolve(args[@"address"] ?: @"keyWindow", error);
            if (*error) {
                return nil;
            }
            if (!FLEXBridgeShowInfoPage(target)) {
                *error = FLEXBridgeError(@"FLEX cannot explore %@",
                                         NSStringFromClass([target class]));
                return nil;
            }
        } else if ([action isEqualToString:@"close"]) {
            // UIKit throws rather than queueing a dismiss that lands mid
            // transition, and `tree` returns while its screen is still
            // animating in: so closing right after opening used to raise
            // NSInternalInconsistencyException instead of closing.
            FLEXBridgeSettle(1.0, ^BOOL{
                UIViewController *shown = explorer.presentedViewController;
                return !shown || !(shown.isBeingPresented || shown.isBeingDismissed);
            });
            UIViewController *shown = explorer.presentedViewController;
            if (shown && !shown.isBeingDismissed) {
                [explorer dismissViewControllerAnimated:YES completion:nil];
                // And settle again, or the reply is built while the screen is
                // still animating out and reports the thing it just closed as
                // the thing it is showing.
                FLEXBridgeSettle(1.0, ^BOOL{ return FLEXBridgePresentedTool() == nil; });
            }
        } else if ([action isEqualToString:@"filter"]) {
            NSString *text = FLEXBridgeString(args, @"text") ?: @"";
            UIViewController *tool = FLEXBridgePresentedTool();
            if (![tool isKindOfClass:FLEXTableViewController.class]) {
                *error = FLEXBridgeError(@"nothing with a filter bar is open: "
                                         @"run action=tree first");
                return nil;
            }
            FLEXTableViewController *table = (FLEXTableViewController *)tool;
            table.showsSearchBar = YES;
            table.searchController.searchBar.text = text;
            [(id<FLEXSearchResultsUpdating>)table updateSearchResults:text];
            [table.tableView layoutIfNeeded];
        } else {
            *error = FLEXBridgeError(@"action must be show, hide, toggle, "
                                     @"tree, info, close or filter");
            return nil;
        }

        NSMutableDictionary *result = [NSMutableDictionary dictionaryWithDictionary:@{
            @"action": action,
            @"hidden": @(manager.isHidden),
            @"treeOpen": @(FLEXBridgePresentedTool() != nil)
        }];
        UIViewController *tool = FLEXBridgePresentedTool();
        if (tool) {
            result[@"showing"] = NSStringFromClass(tool.class);
        }
        if ([tool isKindOfClass:FLEXTableViewController.class]) {
            FLEXTableViewController *table = (FLEXTableViewController *)tool;
            result[@"filterText"] = table.searchController.searchBar.text ?: @"";
            NSUInteger total = 0;
            result[@"rows"] = FLEXBridgeTableRows(table.tableView,
                                                  (NSUInteger)FLEXBridgeInt(args, @"limit", 40),
                                                  &total);
            result[@"rowCount"] = @(total);
        }
        return result;
    }];

    FLEX_CMD("select") {
        UIView *view = nil;
        CGPoint point = CGPointZero;
        BOOL havePoint = args[@"x"] && args[@"y"];
        if (havePoint) {
            point = CGPointMake([args[@"x"] doubleValue], [args[@"y"] doubleValue]);
        }
        if (args[@"address"]) {
            id target = FLEXBridgeResolve(args[@"address"], error);
            if (*error) {
                return nil;
            }
            if ([target isKindOfClass:UIViewController.class]) {
                target = [target view];
            }
            if (![target isKindOfClass:UIView.class]) {
                *error = FLEXBridgeError(@"select needs a UIView (or a controller), got %@",
                                         NSStringFromClass([target class]));
                return nil;
            }
            view = target;
        } else if (!havePoint) {
            *error = FLEXBridgeError(@"pass an address, or x and y");
            return nil;
        }

        NSMutableDictionary *result = [FLEXBridgeSelectView(view, point, havePoint) mutableCopy];

        // show=hierarchy opens the tree scrolled to this view; show=details opens
        // the object explorer on it. Both are what a human would tap next.
        FLEXExplorerViewController *explorer = FLEXBridgeExplorer();
        UIView *selected = explorer.selectedView;
        if (selected) {
            FLEXBridgePreviewShow(args, @[selected], @"%@",
                                  explorer.explorerToolbar.selectedViewDescription
                                      ?: NSStringFromClass(selected.class));
        }

        if (FLEXBridgeBool(args, @"details", YES) && selected) {
            result[@"details"] = FLEXBridgeDetails(selected, args);
        }
        return result;
    }];

    FLEX_CMD("deselect") {
        FLEXExplorerViewController *explorer = FLEXBridgeExplorer();
        explorer.selectedView = nil;
        explorer.viewsAtTapPoint = nil;
        [explorer removeAndClearOutlineViews];
        explorer.currentMode = 0;   // FLEXExplorerModeDefault
        [FLEXBridgePreview.shared clear];
        return @{ @"deselected": @YES, @"previewCleared": @YES };
    }];

    FLEX_CMD("details") {
        id target = FLEXBridgeTarget(args, error);
        if (*error) {
            return nil;
        }
        if ([target isKindOfClass:UIViewController.class] &&
            FLEXBridgeBool(args, @"use_view", NO)) {
            target = [target view];
        }
        NSDictionary *details = FLEXBridgeDetails(target, args);
        if (!FLEXBridgeBool(args, @"info_page", YES)) {
            return details;
        }
        FLEXObjectExplorerViewController *info = FLEXBridgeShowInfoPage(target);
        if (!info) {
            return details;
        }
        // What that page is listing, read off the page itself: each kind of
        // object gets a different set of rows, and this is the caller's copy.
        FLEXBridgeSettle(1.0, ^BOOL{ return FLEXBridgePresentedTool() == info; });
        [info.view layoutIfNeeded];
        NSUInteger total = 0;
        NSArray *rows = FLEXBridgeTableRows(info.tableView,
                                            (NSUInteger)FLEXBridgeInt(args, @"info_rows", 60),
                                            &total);
        NSMutableDictionary *withPage = [NSMutableDictionary dictionaryWithDictionary:details];
        withPage[@"infoPage"] = @{
            @"title": info.title ?: @"",
            @"showing": NSStringFromClass(info.class),
            @"rowCount": @(total),
            @"rows": rows
        };
        return withPage;
    }];

    FLEX_CMD("selection") {
        FLEXExplorerViewController *explorer = FLEXBridgeExplorer();
        UIView *selected = explorer.selectedView;
        NSMutableArray *stack = [NSMutableArray new];
        for (UIView *candidate in explorer.viewsAtTapPoint) {
            if (!FLEXBridgeIsDebuggerView(candidate)) {
                [stack addObject:FLEXBridgeViewRef(candidate)];
            }
        }
        return @{
            @"selected": FLEXBridgeViewRef(selected) ?: NSNull.null,
            @"toolbarDescription": explorer.explorerToolbar.selectedViewDescription ?: @"",
            @"mode": @(explorer.currentMode),
            @"explorerHidden": @(FLEXManager.sharedManager.isHidden),
            @"stackAtPoint": stack
        };
    }];

    #undef FLEX_CMD
}
