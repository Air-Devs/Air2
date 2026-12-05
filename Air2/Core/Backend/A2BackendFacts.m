//
//  A2BackendFacts.m
//  Air2
//
//  Copyright (C) 2026 Air-Devs and contributors.
//
//  SPDX-License-Identifier: GPL-3.0-or-later
//

#import "A2BackendFacts.h"

@implementation A2BackendFacts

- (NSString *)description {
    return [NSString stringWithFormat:@"<A2BackendFacts %@ java=%ld installed=%@ lwjgl=%ld override=%@>",
            self.versionID ?: @"(nil)",
            (long)self.javaMajor,
            self.javaInstalled ? @"Y" : @"N",
            (long)self.lwjglMajor,
            self.userOverrideBackendID ?: @"(nil)"];
}

@end
