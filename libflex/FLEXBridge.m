// SPDX-License-Identifier: BSD-3-Clause
//
//  FLEXBridge.m
//  libflex
//
//  A plain BSD listening socket, deliberately. Network.framework's nw_listener
//  only ever came up on en0 inside a sandboxed app without the local-network
//  entitlement, NECP prohibits the rest, loopback included, and loopback is
//  exactly the interface usbmuxd (so: iproxy, so: USB) arrives on. A socket
//  bound to in6addr_any has no such policy layer and answers on every
//  interface.
//

#import "FLEXBridge.h"
#import <sys/socket.h>
#import <netinet/in.h>
#import <netinet/tcp.h>
#import <arpa/inet.h>
#import <unistd.h>
#import <errno.h>

/// Request lines are small; a screenshot reply is one long line.
static const NSUInteger FLEXBridgeMaxLine = 4 * 1024 * 1024;

NSError *FLEXBridgeError(NSString *format, ...) {
    va_list args;
    va_start(args, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    return [NSError errorWithDomain:@"FLEXBridge" code:1 userInfo:@{
        NSLocalizedDescriptionKey: message
    }];
}

#pragma mark - One client

@interface FLEXBridgeConnection : NSObject
@property (nonatomic) int fd;
/// Loopback peers are on-device, which includes everything usbmuxd forwards.
@property (nonatomic) BOOL trusted;
@property (nonatomic) dispatch_queue_t queue;
@property (nonatomic) dispatch_source_t reader;
@property (nonatomic) NSMutableData *buffer;
@end

@implementation FLEXBridgeConnection
@end

#pragma mark - Bridge

@interface FLEXBridge ()
@property (nonatomic) int listenFD;
@property (nonatomic) dispatch_queue_t queue;
@property (nonatomic) dispatch_source_t acceptSource;
@property (nonatomic) NSMutableSet<FLEXBridgeConnection *> *connections;
@property (nonatomic) NSMutableDictionary<NSString *, FLEXBridgeHandler> *handlers;
@property (nonatomic) uint16_t port;
@property (nonatomic, copy, nullable) NSString *token;
@end

@implementation FLEXBridge

+ (instancetype)sharedBridge {
    static FLEXBridge *shared = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ shared = [self new]; });
    return shared;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _listenFD = -1;
        _queue = dispatch_queue_create("com.pantsthief.flexing.bridge", DISPATCH_QUEUE_SERIAL);
        _handlers = [NSMutableDictionary new];
        _connections = [NSMutableSet new];
        _token = [self persistedToken];
    }
    return self;
}

#pragma mark - Commands

- (void)registerCommand:(NSString *)name handler:(FLEXBridgeHandler)handler {
    @synchronized (self.handlers) {
        self.handlers[name] = handler;
    }
}

- (FLEXBridgeHandler)handlerForCommand:(NSString *)name {
    @synchronized (self.handlers) {
        return self.handlers[name];
    }
}

- (NSArray<NSString *> *)commandNames {
    @synchronized (self.handlers) {
        return [self.handlers.allKeys sortedArrayUsingSelector:@selector(compare:)];
    }
}

#pragma mark - Token

/// Per-app, so each app you enable Wi-Fi on remembers its own token, and
/// clearing the app's cache revokes it.
- (NSString *)tokenPath {
    NSString *caches = NSSearchPathForDirectoriesInDomains(
        NSCachesDirectory, NSUserDomainMask, YES
    ).firstObject;
    return [caches stringByAppendingPathComponent:@"flexbridge.token"];
}

- (nullable NSString *)persistedToken {
    NSString *token = [NSString stringWithContentsOfFile:self.tokenPath
                                                encoding:NSUTF8StringEncoding error:nil];
    token = [token stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    return token.length ? token : nil;
}

- (void)setRemoteToken:(nullable NSString *)token {
    self.token = token.length ? token : nil;
    if (self.token) {
        [self.token writeToFile:self.tokenPath atomically:YES
                       encoding:NSUTF8StringEncoding error:nil];
    } else {
        [NSFileManager.defaultManager removeItemAtPath:self.tokenPath error:nil];
    }
}

#pragma mark - Listening

- (void)start {
    if (self.listenFD >= 0) {
        return;
    }
    FLEXBridgeRegisterCommands(self);

    for (int offset = 0; offset < FLEXBridgePortCount; offset++) {
        uint16_t port = (uint16_t)(FLEXBridgePortFirst + offset);
        int fd = [self bindPort:port];
        if (fd >= 0) {
            self.listenFD = fd;
            self.port = port;
            [self startAccepting];
            NSLog(@"[FLEXBridge] listening on %u for %@ (remote access %@)",
                  port, NSBundle.mainBundle.bundleIdentifier,
                  self.token ? @"enabled" : @"loopback-only");
            return;
        }
    }
    NSLog(@"[FLEXBridge] no free port in %d-%d, giving up",
          FLEXBridgePortFirst, FLEXBridgePortFirst + FLEXBridgePortCount - 1);
}

/// Returns a listening fd, or -1 when the port is taken (another app's bridge).
- (int)bindPort:(uint16_t)port {
    int fd = socket(AF_INET6, SOCK_STREAM, IPPROTO_TCP);
    if (fd < 0) {
        return -1;
    }

    // Dual stack: one socket answers both ::1 and 127.0.0.1, and usbmuxd
    // forwards to the v4 loopback.
    int off = 0;
    setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &off, sizeof(off));
    int on = 1;
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, sizeof(on));
    // Deliberately NOT SO_REUSEADDR: a port already held by another app's
    // bridge must fail here so we move to the next one.

    struct sockaddr_in6 address = {0};
    address.sin6_len = sizeof(address);
    address.sin6_family = AF_INET6;
    address.sin6_addr = in6addr_any;
    address.sin6_port = htons(port);

    if (bind(fd, (const struct sockaddr *)&address, sizeof(address)) != 0 ||
        listen(fd, 4) != 0) {
        close(fd);
        return -1;
    }
    return fd;
}

- (void)startAccepting {
    int fd = self.listenFD;
    __weak __typeof(self) weakSelf = self;

    dispatch_source_t source = dispatch_source_create(
        DISPATCH_SOURCE_TYPE_READ, (uintptr_t)fd, 0, self.queue
    );
    dispatch_source_set_event_handler(source, ^{
        struct sockaddr_storage peer = {0};
        socklen_t length = sizeof(peer);
        int client = accept(fd, (struct sockaddr *)&peer, &length);
        if (client < 0) {
            return;
        }
        [weakSelf acceptFD:client peer:&peer];
    });
    dispatch_source_set_cancel_handler(source, ^{ close(fd); });
    dispatch_resume(source);
    self.acceptSource = source;
}

static BOOL FLEXBridgePeerIsLoopback(const struct sockaddr_storage *peer) {
    if (peer->ss_family == AF_INET) {
        const struct sockaddr_in *v4 = (const struct sockaddr_in *)peer;
        return (ntohl(v4->sin_addr.s_addr) >> 24) == 127;
    }
    if (peer->ss_family == AF_INET6) {
        const struct sockaddr_in6 *v6 = (const struct sockaddr_in6 *)peer;
        if (IN6_IS_ADDR_LOOPBACK(&v6->sin6_addr)) {
            return YES;
        }
        // A v4 loopback peer arrives on the dual-stack socket as ::ffff:127.0.0.1.
        return IN6_IS_ADDR_V4MAPPED(&v6->sin6_addr) && v6->sin6_addr.s6_addr[12] == 127;
    }
    return NO;
}

- (void)acceptFD:(int)fd peer:(const struct sockaddr_storage *)peer {
    int on = 1;
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, sizeof(on));
    setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &on, sizeof(on));

    FLEXBridgeConnection *connection = [FLEXBridgeConnection new];
    connection.fd = fd;
    connection.trusted = FLEXBridgePeerIsLoopback(peer);
    connection.buffer = [NSMutableData new];
    connection.queue = dispatch_queue_create("com.pantsthief.flexing.bridge.client",
                                             DISPATCH_QUEUE_SERIAL);
    [self.connections addObject:connection];

    __weak __typeof(self) weakSelf = self;
    dispatch_source_t reader = dispatch_source_create(
        DISPATCH_SOURCE_TYPE_READ, (uintptr_t)fd, 0, connection.queue
    );
    dispatch_source_set_event_handler(reader, ^{
        uint8_t chunk[16384];
        ssize_t got = recv(fd, chunk, sizeof(chunk), 0);
        if (got > 0) {
            [connection.buffer appendBytes:chunk length:(NSUInteger)got];
            if (connection.buffer.length > FLEXBridgeMaxLine) {
                [weakSelf closeConnection:connection];   // runaway client
                return;
            }
            [weakSelf drain:connection];
            return;
        }
        if (got == 0 || (errno != EAGAIN && errno != EINTR)) {
            [weakSelf closeConnection:connection];
        }
    });
    dispatch_source_set_cancel_handler(reader, ^{ close(fd); });
    connection.reader = reader;
    dispatch_resume(reader);
}

- (void)closeConnection:(FLEXBridgeConnection *)connection {
    if (connection.reader) {
        dispatch_source_cancel(connection.reader);
        connection.reader = nil;
    }
    dispatch_async(self.queue, ^{ [self.connections removeObject:connection]; });
}

- (void)drain:(FLEXBridgeConnection *)connection {
    NSData *newline = [NSData dataWithBytes:"\n" length:1];
    while (YES) {
        NSRange found = [connection.buffer rangeOfData:newline options:0
                                                 range:NSMakeRange(0, connection.buffer.length)];
        if (found.location == NSNotFound) {
            return;
        }
        NSData *line = [connection.buffer subdataWithRange:NSMakeRange(0, found.location)];
        [connection.buffer replaceBytesInRange:NSMakeRange(0, NSMaxRange(found))
                                     withBytes:NULL length:0];
        [self handleLine:line connection:connection];
    }
}

#pragma mark - Dispatch

- (void)handleLine:(NSData *)line connection:(FLEXBridgeConnection *)connection {
    NSDictionary *request = nil;
    if (line.length) {
        id parsed = [NSJSONSerialization JSONObjectWithData:line options:0 error:nil];
        request = [parsed isKindOfClass:NSDictionary.class] ? parsed : nil;
    }
    if (!request) {
        if (line.length) {
            [self reply:@{@"ok": @NO, @"error": @"malformed JSON request"} to:connection];
        }
        return;
    }

    id requestID = request[@"id"] ?: NSNull.null;
    NSString *command = [request[@"cmd"] isKindOfClass:NSString.class] ? request[@"cmd"] : nil;
    NSDictionary *args = [request[@"args"] isKindOfClass:NSDictionary.class] ? request[@"args"] : @{};

    if (!connection.trusted) {
        NSString *offered = [request[@"token"] isKindOfClass:NSString.class] ? request[@"token"] : nil;
        if (!self.token || !offered || ![self constantTimeEquals:offered other:self.token]) {
            [self reply:@{
                @"id": requestID, @"ok": @NO,
                @"error": @"remote access needs a token; run set_token over USB first"
            } to:connection];
            return;
        }
    }

    FLEXBridgeHandler handler = command ? [self handlerForCommand:command] : nil;
    if (!handler) {
        [self reply:@{
            @"id": requestID, @"ok": @NO,
            @"error": [NSString stringWithFormat:@"unknown command %@", command ?: @"(none)"]
        } to:connection];
        return;
    }

    // Everything FLEX touches is main-thread-only: UIKit, and the heap lock.
    dispatch_async(dispatch_get_main_queue(), ^{
        NSError *error = nil;
        id result = nil;
        FLEXBridgeNoteCommand(command);
        @try {
            result = handler(args, &error);
        } @catch (NSException *exception) {
            error = FLEXBridgeError(@"%@: %@", exception.name, exception.reason);
        }

        NSDictionary *response = error || !result
            ? @{ @"id": requestID, @"ok": @NO,
                 @"error": error.localizedDescription ?: @"command returned nothing" }
            : @{ @"id": requestID, @"ok": @YES, @"result": result };
        [self reply:response to:connection];
    });
}

- (BOOL)constantTimeEquals:(NSString *)a other:(NSString *)b {
    NSData *lhs = [a dataUsingEncoding:NSUTF8StringEncoding];
    NSData *rhs = [b dataUsingEncoding:NSUTF8StringEncoding];
    if (lhs.length != rhs.length) {
        return NO;
    }
    const uint8_t *l = lhs.bytes, *r = rhs.bytes;
    uint8_t diff = 0;
    for (NSUInteger i = 0; i < lhs.length; i++) {
        diff |= l[i] ^ r[i];
    }
    return diff == 0;
}

- (void)reply:(NSDictionary *)response to:(FLEXBridgeConnection *)connection {
    NSError *error = nil;
    NSData *json = [NSJSONSerialization dataWithJSONObject:response options:0 error:&error];
    if (!json) {
        // The handler's result wasn't JSON-safe; say so rather than drop the reply.
        json = [NSJSONSerialization dataWithJSONObject:@{
            @"id": response[@"id"] ?: NSNull.null, @"ok": @NO,
            @"error": [NSString stringWithFormat:@"result not serializable: %@",
                       error.localizedDescription]
        } options:0 error:nil];
    }

    NSMutableData *out = [json mutableCopy];
    [out appendBytes:"\n" length:1];

    // Off the main queue, and one writer per connection.
    dispatch_async(connection.queue, ^{
        const uint8_t *bytes = out.bytes;
        NSUInteger left = out.length;
        while (left > 0) {
            ssize_t wrote = send(connection.fd, bytes, left, 0);
            if (wrote > 0) {
                bytes += wrote;
                left -= (NSUInteger)wrote;
            } else if (wrote < 0 && (errno == EAGAIN || errno == EINTR)) {
                continue;
            } else {
                [self closeConnection:connection];
                return;
            }
        }
    });
}

@end
