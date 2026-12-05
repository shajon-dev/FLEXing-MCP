//
//  libFLEX.m
//  libflex
//  
//  Created by Tanner Bennett on 2019-08-16
//  Copyright © 2019 Tanner Bennett. All rights reserved.
//

#import "libFLEX.h"
#import "FLEXWindow.h"
#import "FLEXManager.h"
#import "FLEXBridge.h"

id FLXGetManager() {
	return [FLEXManager sharedManager];
}

SEL FLXRevealSEL() {
	return @selector(showExplorer);
}

Class FLXWindowClass() {
	return [FLEXWindow class];
}

// The MCP bridge listens as soon as FLEX is loaded, so an agent can attach
// without anyone touching the device first. Loopback-only until `set_token`.
%ctor {
	if (!getenv("FLEX_BRIDGE_DISABLE")) {
		[FLEXBridge.sharedBridge start];
	}
}
