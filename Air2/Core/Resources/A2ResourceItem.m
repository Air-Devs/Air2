//
//  A2ResourceItem.m
//  Air2
//
//  Copyright (C) 2026 Air-Devs and contributors.
//
//  SPDX-License-Identifier: GPL-3.0-or-later
//

#import "A2ResourceItem.h"

@implementation A2ResourceItem

- (instancetype)init {
    // 与头文件 NS_UNAVAILABLE 对应：字段缺失的模型是非法状态。
    return nil;
}

- (instancetype)initWithKind:(A2ResourceKind)kind
                  identifier:(NSString *)identifier
                 displayName:(NSString *)displayName
                    subtitle:(nullable NSString *)subtitle
                      detail:(nullable NSString *)detail
                    iconPath:(nullable NSString *)iconPath
                     enabled:(BOOL)enabled
                       valid:(BOOL)valid
           externalProjectID:(nullable NSString *)externalProjectID
           externalVersionID:(nullable NSString *)externalVersionID
                capabilities:(A2ResourceCapabilities)capabilities {
    self = [super init];
    if (self) {
        _kind = kind;
        _identifier = [identifier copy];
        _displayName = [displayName copy];
        _subtitle = [subtitle copy];
        _detail = [detail copy];
        _iconPath = [iconPath copy];
        _enabled = enabled;
        _valid = valid;
        _externalProjectID = [externalProjectID copy];
        _externalVersionID = [externalVersionID copy];
        _capabilities = capabilities;
    }
    return self;
}

- (NSString *)description {
    return [NSString stringWithFormat:@"<A2ResourceItem %@ id=%@ enabled=%d valid=%d>",
            A2ResourceKindDisplayName(self.kind), self.identifier, self.isEnabled, self.isValid];
}

@end
