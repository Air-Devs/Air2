//
//  A2WorldScanner.m
//  Air2
//
//  Copyright (C) 2026 Air-Devs and contributors.
//
//  SPDX-License-Identifier: GPL-3.0-or-later
//

#import "A2WorldScanner.h"
#import "A2World.h"
#import "A2NBTReader.h"
#import "A2ResourceError.h"

@interface A2WorldScanner ()
@property (nonatomic, copy) NSString *directory;

- (A2World *)worldAtPath:(NSString *)path directoryName:(NSString *)name;
- (NSArray<A2World *> *)sortedWorlds:(NSArray<A2World *> *)worlds;
@end

@implementation A2WorldScanner

- (instancetype)init {
    // 与头文件 NS_UNAVAILABLE 对应：必须指定 saves 目录。
    return nil;
}

- (instancetype)initWithSavesDirectory:(NSString *)directory {
    self = [super init];
    if (self) {
        _directory = [directory copy];
    }
    return self;
}

- (nullable NSArray<A2World *> *)scanWorlds:(NSError **)error {
    NSFileManager *fm = [NSFileManager defaultManager];
    BOOL isDirectory = NO;
    if (![fm fileExistsAtPath:self.directory isDirectory:&isDirectory] || !isDirectory) {
        return @[];
    }

    NSError *listError = nil;
    NSArray<NSString *> *entries =
        [fm contentsOfDirectoryAtPath:self.directory error:&listError];
    if (entries == nil) {
        if (error) {
            *error = A2ResourceMakeError(A2ResourceErrorIO,
                                         listError.localizedDescription ?: @"读取 saves 目录失败");
        }
        return nil;
    }

    NSMutableArray<A2World *> *worlds = [NSMutableArray arrayWithCapacity:entries.count];
    for (NSString *name in entries) {
        NSString *path = [self.directory stringByAppendingPathComponent:name];
        BOOL entryIsDirectory = NO;
        if (![fm fileExistsAtPath:path isDirectory:&entryIsDirectory] || !entryIsDirectory) {
            continue;
        }
        [worlds addObject:[self worldAtPath:path directoryName:name]];
    }
    return [self sortedWorlds:worlds];
}

- (A2World *)worldAtPath:(NSString *)path directoryName:(NSString *)name {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *levelDat = [path stringByAppendingPathComponent:@"level.dat"];
    NSString *iconPath = [path stringByAppendingPathComponent:@"icon.png"];
    NSString *icon = [fm fileExistsAtPath:iconPath] ? iconPath : nil;

    if (![fm fileExistsAtPath:levelDat]) {
        return [[A2World alloc] initWithDirectoryName:name
                                           levelName:nil
                                          lastPlayed:nil
                                            gameMode:A2WorldGameModeUnknown
                                         versionName:nil
                                            hardcore:NO
                                            iconPath:icon
                                               valid:NO
                                       invalidReason:@"缺少 level.dat"];
    }

    NSError *parseError = nil;
    NSDictionary<NSString *, id> *root = [A2NBTReader compoundAtPath:levelDat error:&parseError];
    NSDictionary<NSString *, id> *data = [root[@"Data"] isKindOfClass:[NSDictionary class]]
        ? (NSDictionary<NSString *, id> *)root[@"Data"] : nil;
    if (data == nil) {
        return [[A2World alloc] initWithDirectoryName:name
                                           levelName:nil
                                          lastPlayed:nil
                                            gameMode:A2WorldGameModeUnknown
                                         versionName:nil
                                            hardcore:NO
                                            iconPath:icon
                                               valid:NO
                                       invalidReason:A2ResourceErrorString(parseError)];
    }

    NSString *levelName = [data[@"LevelName"] isKindOfClass:[NSString class]]
        ? (NSString *)data[@"LevelName"] : nil;

    NSDate *lastPlayed = nil;
    if ([data[@"LastPlayed"] isKindOfClass:[NSNumber class]]) {
        double milliseconds = [(NSNumber *)data[@"LastPlayed"] doubleValue];
        if (milliseconds > 0) {
            // level.dat 存的是毫秒；0 表示从未写过（老存档），按「未知」处理。
            lastPlayed = [NSDate dateWithTimeIntervalSince1970:milliseconds / 1000.0];
        }
    }

    A2WorldGameMode gameMode = A2WorldGameModeUnknown;
    if ([data[@"GameType"] isKindOfClass:[NSNumber class]]) {
        NSInteger raw = [(NSNumber *)data[@"GameType"] integerValue];
        if (raw >= A2WorldGameModeSurvival && raw <= A2WorldGameModeSpectator) {
            gameMode = (A2WorldGameMode)raw;
        }
    }

    NSString *versionName = nil;
    NSDictionary *version = [data[@"Version"] isKindOfClass:[NSDictionary class]]
        ? (NSDictionary *)data[@"Version"] : nil;
    if ([version[@"Name"] isKindOfClass:[NSString class]]) {
        versionName = (NSString *)version[@"Name"];
    }

    BOOL hardcore = [data[@"hardcore"] isKindOfClass:[NSNumber class]]
        && [(NSNumber *)data[@"hardcore"] boolValue];

    return [[A2World alloc] initWithDirectoryName:name
                                       levelName:levelName
                                      lastPlayed:lastPlayed
                                        gameMode:gameMode
                                     versionName:versionName
                                        hardcore:hardcore
                                        iconPath:icon
                                           valid:YES
                                   invalidReason:nil];
}

/// 最近玩的在最上面；没有时间戳的按名字排在后面（列表位置稳定，不来回跳）。
- (NSArray<A2World *> *)sortedWorlds:(NSArray<A2World *> *)worlds {
    return [worlds sortedArrayUsingComparator:^NSComparisonResult(A2World *a, A2World *b) {
        if (a.lastPlayed != nil && b.lastPlayed != nil) {
            NSComparisonResult byTime = [b.lastPlayed compare:a.lastPlayed];
            if (byTime != NSOrderedSame) {
                return byTime;
            }
            return [a.levelName localizedStandardCompare:b.levelName];
        }
        if (a.lastPlayed != nil) {
            return NSOrderedAscending;
        }
        if (b.lastPlayed != nil) {
            return NSOrderedDescending;
        }
        return [a.levelName localizedStandardCompare:b.levelName];
    }];
}

@end
