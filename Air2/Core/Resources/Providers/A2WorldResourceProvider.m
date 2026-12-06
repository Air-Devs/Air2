//
//  A2WorldResourceProvider.m
//  Air2
//
//  Copyright (C) 2026 Air-Devs and contributors.
//
//  SPDX-License-Identifier: GPL-3.0-or-later
//

#import "A2WorldResourceProvider.h"
#import "A2World.h"
#import "A2WorldScanner.h"
#import "A2ResourceError.h"

@interface A2WorldResourceProvider ()
@property (nonatomic, copy) NSString *directory;

- (A2ResourceItem *)itemForWorld:(A2World *)world;
- (NSString *)subtitleForWorld:(A2World *)world;
- (nullable NSString *)detailForWorld:(A2World *)world;
- (NSString *)copyDestinationNameFor:(NSString *)directoryName;
@end

/// 相对时间：世界列表里「最后游玩」用，比完整时间戳更适合扫读。
static NSString *A2WorldRelativeTime(NSDate *date) {
    NSTimeInterval delta = -[date timeIntervalSinceNow];
    if (delta < 60) {
        return @"刚刚";
    }
    if (delta < 3600) {
        return [NSString stringWithFormat:@"%ld 分钟前", (long)(delta / 60)];
    }
    if (delta < 86400) {
        return [NSString stringWithFormat:@"%ld 小时前", (long)(delta / 3600)];
    }
    if (delta < 86400 * 30) {
        return [NSString stringWithFormat:@"%ld 天前", (long)(delta / 86400)];
    }
    NSDateFormatter *formatter = [[NSDateFormatter alloc] init];
    formatter.dateFormat = @"yyyy-MM-dd";
    return [formatter stringFromDate:date];
}

@implementation A2WorldResourceProvider

@synthesize kind = _kind;
@synthesize capabilities = _capabilities;

// 与头文件 NS_UNAVAILABLE 对应（声明/实现一致性检查要求有实现）。
- (instancetype)init {
    return nil;
}

- (instancetype)initWithSavesDirectory:(NSString *)directory {
    self = [super init];
    if (self) {
        _directory = [directory copy];
        _kind = A2ResourceKindWorld;
        _capabilities = A2ResourceCapabilityDelete
                      | A2ResourceCapabilityDuplicate
                      | A2ResourceCapabilityPreview;
    }
    return self;
}

#pragma mark - 枚举

- (nullable NSArray<A2ResourceItem *> *)loadItems:(NSError **)error {
    A2WorldScanner *scanner = [[A2WorldScanner alloc] initWithSavesDirectory:self.directory];
    NSArray<A2World *> *worlds = [scanner scanWorlds:error];
    if (worlds == nil) {
        return nil;
    }

    NSMutableArray<A2ResourceItem *> *items = [NSMutableArray arrayWithCapacity:worlds.count];
    for (A2World *world in worlds) {
        [items addObject:[self itemForWorld:world]];
    }
    return items;
}

- (A2ResourceItem *)itemForWorld:(A2World *)world {
    // 坏存档不给复制（复制一份坏存档没有意义），但仍可删除 —— 那是用户清理残骸的出口。
    A2ResourceCapabilities capabilities = A2ResourceCapabilityDelete | A2ResourceCapabilityPreview;
    if (world.isValid) {
        capabilities |= A2ResourceCapabilityDuplicate;
    }

    return [[A2ResourceItem alloc] initWithKind:A2ResourceKindWorld
                                     identifier:world.directoryName
                                    displayName:world.levelName
                                       subtitle:[self subtitleForWorld:world]
                                         detail:[self detailForWorld:world]
                                       iconPath:world.iconPath
                                        enabled:YES      // 世界没有启用态，恒为 YES
                                          valid:world.isValid
                              externalProjectID:nil
                              externalVersionID:nil
                                   capabilities:capabilities];
}

- (NSString *)subtitleForWorld:(A2World *)world {
    if (!world.isValid) {
        return world.invalidReason.length ? world.invalidReason : @"无法读取 level.dat";
    }
    NSString *mode = A2WorldGameModeDisplayName(world.gameMode) ?: @"未知模式";
    return world.isHardcore ? [mode stringByAppendingString:@" · 极限"] : mode;
}

- (nullable NSString *)detailForWorld:(A2World *)world {
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    if (world.versionName.length > 0) {
        [parts addObject:world.versionName];
    }
    if (world.lastPlayed != nil) {
        [parts addObject:A2WorldRelativeTime(world.lastPlayed)];
    }
    if (parts.count == 0) {
        return nil;
    }
    return [parts componentsJoinedByString:@" · "];
}

#pragma mark - 操作

- (BOOL)toggleItemWithIdentifier:(NSString *)identifier
                         enabled:(BOOL)enabled
                           error:(NSError **)error {
    if (error) {
        *error = A2ResourceMakeError(A2ResourceErrorUnsupported, @"存档没有启用/禁用");
    }
    return NO;
}

- (BOOL)deleteItemWithIdentifier:(NSString *)identifier error:(NSError **)error {
    NSString *path = [self.directory stringByAppendingPathComponent:identifier];
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm fileExistsAtPath:path]) {
        if (error) {
            *error = A2ResourceMakeError(A2ResourceErrorNotFound, @"存档已不存在，请刷新后重试");
        }
        return NO;
    }

    NSError *removeError = nil;
    if (![fm removeItemAtPath:path error:&removeError]) {
        if (error) {
            *error = A2ResourceMakeError(A2ResourceErrorIO,
                                         removeError.localizedDescription ?: @"删除存档失败");
        }
        return NO;
    }
    return YES;
}

- (nullable NSString *)duplicateItemWithIdentifier:(NSString *)identifier
                                             error:(NSError **)error {
    NSString *source = [self.directory stringByAppendingPathComponent:identifier];
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm fileExistsAtPath:source]) {
        if (error) {
            *error = A2ResourceMakeError(A2ResourceErrorNotFound, @"存档已不存在，请刷新后重试");
        }
        return nil;
    }

    NSString *destinationName = [self copyDestinationNameFor:identifier];
    NSString *destination = [self.directory stringByAppendingPathComponent:destinationName];

    NSError *copyError = nil;
    if (![fm copyItemAtPath:source toPath:destination error:&copyError]) {
        if (error) {
            *error = A2ResourceMakeError(A2ResourceErrorIO,
                                         copyError.localizedDescription ?: @"复制存档失败");
        }
        return nil;
    }
    return destinationName;
}

/// 「Foo 副本」「Foo 副本 2」… 取第一个不存在的名字。
- (NSString *)copyDestinationNameFor:(NSString *)directoryName {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *base = [directoryName stringByAppendingString:@" 副本"];
    NSString *candidate = base;
    NSUInteger suffix = 2;
    while ([fm fileExistsAtPath:[self.directory stringByAppendingPathComponent:candidate]]) {
        candidate = [NSString stringWithFormat:@"%@ %lu", base, (unsigned long)suffix];
        suffix++;
    }
    return candidate;
}

@end
