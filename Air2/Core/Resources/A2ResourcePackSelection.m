//
//  A2ResourcePackSelection.m
//  Air2
//
//  Copyright (C) 2026 Air-Devs and contributors.
//
//  SPDX-License-Identifier: GPL-3.0-or-later
//

#import "A2ResourcePackSelection.h"
#import "A2OptionsFile.h"
#import "A2ResourceError.h"

NSString *const A2ResourcePackEntryPrefix = @"file/";

/// options.txt 里这一项的键名（游戏约定）。
static NSString *const A2ResourcePacksOptionsKey = @"resourcePacks";

/// 列表为空却要写入时的基线条目：没有 `vanilla` 游戏会把内置资源排除在外。
static NSString *const A2ResourcePacksBaselineEntry = @"vanilla";

@interface A2ResourcePackSelection ()
@property (nonatomic, strong) A2OptionsFile *options;
@property (nonatomic, strong) NSMutableArray<NSString *> *mutableEntries;

- (instancetype)initWithOptions:(A2OptionsFile *)options;
@end

@implementation A2ResourcePackSelection

+ (nullable instancetype)selectionAtOptionsPath:(NSString *)path error:(NSError **)error {
    if (path.length == 0) {
        if (error) {
            *error = A2ResourceMakeError(A2ResourceErrorInvalidName, @"options.txt 路径为空");
        }
        return nil;
    }
    A2OptionsFile *options = [A2OptionsFile optionsAtPath:path error:error];
    if (options == nil) {
        return nil;
    }
    A2ResourcePackSelection *selection = [[A2ResourcePackSelection alloc] initWithOptions:options];
    return selection;
}

// 与头文件 NS_UNAVAILABLE 对应（声明/实现一致性检查要求有实现）。
- (instancetype)init {
    return nil;
}

- (instancetype)initWithOptions:(A2OptionsFile *)options {
    self = [super init];
    if (!self) {
        return nil;
    }
    _options = options;
    _mutableEntries = [[options stringListForKey:A2ResourcePacksOptionsKey] mutableCopy] ?: [NSMutableArray array];
    return self;
}

- (NSArray<NSString *> *)entries {
    return [self.mutableEntries copy];
}

#pragma mark - 查询

- (BOOL)isEnabledPackNamed:(NSString *)fileName {
    if (fileName.length == 0) {
        return NO;
    }
    return [self.mutableEntries containsObject:[A2ResourcePackEntryPrefix stringByAppendingString:fileName]];
}

- (NSArray<NSString *> *)enabledPackNamesByPriority {
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    // 选项列表是低→高优先级，界面要高→低：反向遍历。
    for (NSString *entry in [self.mutableEntries reverseObjectEnumerator]) {
        if ([entry hasPrefix:A2ResourcePackEntryPrefix]) {
            [names addObject:[entry substringFromIndex:A2ResourcePackEntryPrefix.length]];
        }
    }
    return names;
}

#pragma mark - 修改

- (BOOL)applyPackNamed:(NSString *)fileName enabled:(BOOL)enabled {
    if (fileName.length == 0) {
        return NO;
    }
    NSString *entry = [A2ResourcePackEntryPrefix stringByAppendingString:fileName];
    BOOL currentlyEnabled = [self.mutableEntries containsObject:entry];
    if (currentlyEnabled == enabled) {
        return NO;
    }

    if (enabled) {
        // 空列表要补 vanilla 基线：否则游戏读到的是一份「没有内置包」的配置。
        if (self.mutableEntries.count == 0) {
            [self.mutableEntries addObject:A2ResourcePacksBaselineEntry];
        }
        [self.mutableEntries addObject:entry];   // 追加到末尾 = 最高优先级
    } else {
        [self.mutableEntries removeObject:entry];
    }
    return YES;
}

- (BOOL)movePackNamed:(NSString *)fileName toDisplayIndex:(NSInteger)index {
    if (fileName.length == 0 || index < 0) {
        return NO;
    }

    // ① 界面顺序（高→低）下取当前已启用列表 —— 排序只在这份子列表里发生。
    NSMutableArray<NSString *> *display = [[self enabledPackNamesByPriority] mutableCopy];
    NSUInteger from = [display indexOfObject:fileName];
    if (from == NSNotFound) {
        return NO;                                   // 未启用的包没有优先级
    }
    if ((NSUInteger)index >= display.count) {
        index = (NSInteger)display.count - 1;
    }
    if ((NSUInteger)index == from) {
        return NO;
    }

    // ② 在界面顺序里搬运，再把结果按「低→高」写回原来的 file 槽位。
    [display removeObjectAtIndex:from];
    [display insertObject:fileName atIndex:(NSUInteger)index];

    NSMutableArray<NSString *> *reversed = [[[display reverseObjectEnumerator] allObjects] mutableCopy];
    NSMutableArray<NSNumber *> *slots = [NSMutableArray array];   // file 条目在原始列表里的下标
    for (NSUInteger i = 0; i < self.mutableEntries.count; i++) {
        if ([self.mutableEntries[i] hasPrefix:A2ResourcePackEntryPrefix]) {
            [slots addObject:@(i)];
        }
    }
    if (slots.count != reversed.count) {
        // 理论上不会发生（两次读取之间列表被外部改写）；保持原状比写坏配置安全。
        return NO;
    }
    for (NSUInteger i = 0; i < slots.count; i++) {
        NSUInteger slot = slots[i].unsignedIntegerValue;
        self.mutableEntries[slot] = [A2ResourcePackEntryPrefix stringByAppendingString:reversed[i]];
    }
    return YES;
}

#pragma mark - 写回

- (BOOL)save:(NSError **)error {
    [self.options setStringList:self.mutableEntries forKey:A2ResourcePacksOptionsKey];
    return [self.options write:error];
}

@end
