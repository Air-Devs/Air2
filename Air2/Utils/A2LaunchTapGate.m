//
//  A2LaunchTapGate.m
//  Air2
//
//  Copyright (C) 2026 Air-Devs and contributors.
//  SPDX-License-Identifier: GPL-3.0-or-later
//

#import "A2LaunchTapGate.h"

@implementation A2LaunchTapGate

- (BOOL)beginGuard {
    if (self.guardInFlight || self.launchInFlight) return NO;
    _guardInFlight = YES;
    return YES;
}

- (void)finishGuard {
    _guardInFlight = NO;
}

- (BOOL)beginLaunch {
    if (self.guardInFlight || self.launchInFlight) return NO;
    _launchInFlight = YES;
    return YES;
}

- (void)finishLaunch {
    _launchInFlight = NO;
}

@end
