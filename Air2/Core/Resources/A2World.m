//
//  A2World.m
//  Air2
//
//  Copyright (C) 2026 Air-Devs and contributors.
//
//  SPDX-License-Identifier: GPL-3.0-or-later
//

#import "A2World.h"

NSString * _Nullable A2WorldGameModeDisplayName(A2WorldGameMode mode) {
    switch (mode) {
        case A2WorldGameModeSurvival:  return @"生存";
        case A2WorldGameModeCreative:  return @"创造";
        case A2WorldGameModeAdventure: return @"冒险";
        case A2WorldGameModeSpectator: return @"旁观";
        case A2WorldGameModeUnknown:   return nil;
    }
    return nil;
}

@implementation A2World

// 与头文件 NS_UNAVAILABLE 对应（声明/实现一致性检查要求有实现）。
- (instancetype)init {
    return nil;
}

- (instancetype)initWithDirectoryName:(NSString *)directoryName
                            levelName:(nullable NSString *)levelName
                           lastPlayed:(nullable NSDate *)lastPlayed
                             gameMode:(A2WorldGameMode)gameMode
                          versionName:(nullable NSString *)versionName
                             hardcore:(BOOL)hardcore
                             iconPath:(nullable NSString *)iconPath
                                valid:(BOOL)valid
                        invalidReason:(nullable NSString *)invalidReason {
    self = [super init];
    if (!self) {
        return nil;
    }
    _directoryName = [directoryName copy];
    _levelName = [(levelName.length ? levelName : directoryName) copy];
    _lastPlayed = lastPlayed;
    _gameMode = gameMode;
    _versionName = [versionName copy];
    _hardcore = hardcore;
    _iconPath = [iconPath copy];
    _valid = valid;
    _invalidReason = [invalidReason copy];
    return self;
}

- (NSString *)description {
    return [NSString stringWithFormat:@"<A2World %@ (%@) valid=%d>",
            self.directoryName, self.levelName, self.isValid];
}

@end
