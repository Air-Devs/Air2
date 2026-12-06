//
//  A2ResourcePackResourceProvider.m
//  Air2
//
//  Copyright (C) 2026 Air-Devs and contributors.
//
//  SPDX-License-Identifier: GPL-3.0-or-later
//

#import "A2ResourcePackResourceProvider.h"
#import "A2ResourcePackSelection.h"
#import "A2ResourceScanner.h"
#import "A2ResourcePack.h"
#import "A2GameFiles.h"
#import "A2ResourceError.h"
#import "A2Log.h"

@interface A2ResourcePackResourceProvider ()
@property (nonatomic, copy) NSString *directory;
@property (nonatomic, copy, nullable) NSString *gameDirectory;
@property (nonatomic, assign) BOOL optionsWritable;

- (A2ResourceItem *)itemForPack:(A2ResourcePack *)pack enabled:(BOOL)enabled;
- (NSArray<A2ResourceItem *> *)sortedItems:(NSArray<A2ResourceItem *> *)items
                              byPriorityOf:(nullable A2ResourcePackSelection *)selection;
- (nullable NSString *)formattedSize:(long long)bytes;
- (nullable A2ResourcePackSelection *)loadSelection:(NSError **)error;
- (void)logOptionsIssue:(NSError *)error;
@end

@implementation A2ResourcePackResourceProvider

@synthesize kind = _kind;
@synthesize capabilities = _capabilities;

// 与头文件 NS_UNAVAILABLE 对应（声明/实现一致性检查要求有实现）。
- (instancetype)init {
    return nil;
}

- (instancetype)initWithResourcePacksDirectory:(NSString *)directory
                                 gameDirectory:(nullable NSString *)gameDirectory
                               optionsWritable:(BOOL)optionsWritable {
    self = [super init];
    if (self) {
        _directory = [directory copy];
        _gameDirectory = [gameDirectory copy];
        _optionsWritable = optionsWritable && gameDirectory.length > 0;
        _kind = A2ResourceKindResourcePack;

        // 能力随「能不能写 options.txt」变化：不可写就不长开关，UI 不会给出坏交互。
        _capabilities = A2ResourceCapabilityDelete | A2ResourceCapabilityPreview;
        if (_optionsWritable) {
            _capabilities |= A2ResourceCapabilityToggle | A2ResourceCapabilityReorder;
        }
    }
    return self;
}

#pragma mark - 枚举

- (nullable NSArray<A2ResourceItem *> *)loadItems:(NSError **)error {
    NSFileManager *fm = [NSFileManager defaultManager];
    BOOL isDirectory = NO;
    if (![fm fileExistsAtPath:self.directory isDirectory:&isDirectory] || !isDirectory) {
        return @[];
    }

    NSError *scanError = nil;
    A2ResourceScanner *scanner =
        [[A2ResourceScanner alloc] initWithResourcePacksDirectory:self.directory error:&scanError];
    if (scanner == nil) {
        if (error) {
            *error = scanError;
        }
        return nil;
    }

    NSArray<A2ResourcePack *> *packs = [scanner scanPacks:&scanError];
    if (packs == nil) {
        if (error) {
            *error = scanError;
        }
        return nil;
    }

    // 读不到 options.txt（权限 / 坏文件）不影响「列出有哪些包」：按全部禁用处理，
    // 列表照常可见，开关用不了而已 —— 这比整页报错更有用。
    NSError *optionsError = nil;
    A2ResourcePackSelection *selection = [self loadSelection:&optionsError];
    if (optionsError != nil) {
        [self logOptionsIssue:optionsError];
    }

    NSMutableArray<A2ResourceItem *> *items = [NSMutableArray arrayWithCapacity:packs.count];
    for (A2ResourcePack *pack in packs) {
        BOOL enabled = [selection isEnabledPackNamed:pack.fileName];
        [items addObject:[self itemForPack:pack enabled:enabled]];
    }
    return [self sortedItems:items byPriorityOf:selection];
}

- (A2ResourceItem *)itemForPack:(A2ResourcePack *)pack enabled:(BOOL)enabled {
    NSString *subtitle = pack.isValid
        ? [NSString stringWithFormat:@"pack_format %ld", (long)pack.packFormat]
        : @"无效的资源包";

    NSString *detail = nil;
    if (pack.isDirectory) {
        detail = @"文件夹";
    } else if (pack.fileSize > 0) {
        detail = [self formattedSize:pack.fileSize];
    }

    // 排序能力只对「已启用」的包有意义：没启用的包不参与优先级。
    A2ResourceCapabilities capabilities = self.capabilities;
    if (!enabled) {
        capabilities &= ~A2ResourceCapabilityReorder;
    }

    return [[A2ResourceItem alloc] initWithKind:A2ResourceKindResourcePack
                                      identifier:pack.fileName
                                     displayName:pack.displayName
                                        subtitle:subtitle
                                          detail:detail
                                        iconPath:nil
                                         enabled:enabled
                                           valid:pack.isValid
                               externalProjectID:nil
                               externalVersionID:nil
                                    capabilities:capabilities];
}

/// 界面顺序：已启用的按优先级高→低排在前面（与游戏内「选中列表」一致），
/// 未启用的按名字排在后面。用户在列表里看到的顺序 = 真实的生效顺序。
- (NSArray<A2ResourceItem *> *)sortedItems:(NSArray<A2ResourceItem *> *)items
                              byPriorityOf:(nullable A2ResourcePackSelection *)selection {
    NSArray<NSString *> *priority = [selection enabledPackNamesByPriority] ?: @[];
    NSMutableDictionary<NSString *, NSNumber *> *rank = [NSMutableDictionary dictionary];
    for (NSUInteger i = 0; i < priority.count; i++) {
        rank[priority[i]] = @(i);
    }

    return [items sortedArrayUsingComparator:^NSComparisonResult(A2ResourceItem *a, A2ResourceItem *b) {
        NSNumber *ra = rank[a.identifier];
        NSNumber *rb = rank[b.identifier];
        if (ra != nil && rb != nil) {
            return [ra compare:rb];
        }
        if (ra != nil) {
            return NSOrderedAscending;      // 已启用的永远在前
        }
        if (rb != nil) {
            return NSOrderedDescending;
        }
        return [a.displayName localizedStandardCompare:b.displayName];
    }];
}

- (nullable NSString *)formattedSize:(long long)bytes {
    static NSByteCountFormatter *formatter;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        formatter = [[NSByteCountFormatter alloc] init];
        formatter.countStyle = NSByteCountFormatterCountStyleFile;
    });
    return [formatter stringFromByteCount:bytes];
}

#pragma mark - 操作

- (BOOL)toggleItemWithIdentifier:(NSString *)identifier
                         enabled:(BOOL)enabled
                           error:(NSError **)error {
    if (!self.optionsWritable) {
        if (error) {
            *error = A2ResourceMakeError(A2ResourceErrorReadOnly,
                                         self.gameDirectory.length == 0
                                             ? @"找不到 options.txt，无法切换资源包"
                                             : @"游戏正在运行，退出游戏后再改资源包");
        }
        return NO;
    }

    A2ResourcePackSelection *selection = [self loadSelection:error];
    if (selection == nil) {
        return NO;
    }
    if (![selection applyPackNamed:identifier enabled:enabled]) {
        return YES;      // 已经是目标状态：幂等成功，不必写盘
    }
    return [selection save:error];
}

- (BOOL)moveItemWithIdentifier:(NSString *)identifier
                       toIndex:(NSInteger)index
                         error:(NSError **)error {
    if (!self.optionsWritable) {
        if (error) {
            *error = A2ResourceMakeError(A2ResourceErrorReadOnly, @"游戏正在运行，退出游戏后再调整顺序");
        }
        return NO;
    }

    A2ResourcePackSelection *selection = [self loadSelection:error];
    if (selection == nil) {
        return NO;
    }
    if (![selection movePackNamed:identifier toDisplayIndex:index]) {
        return YES;      // 位置没变 / 该包未启用：不是错误，只是无需写盘
    }
    return [selection save:error];
}

- (BOOL)deleteItemWithIdentifier:(NSString *)identifier error:(NSError **)error {
    NSString *fullPath = [self.directory stringByAppendingPathComponent:identifier];
    if (![[NSFileManager defaultManager] fileExistsAtPath:fullPath]) {
        if (error) {
            *error = A2ResourceMakeError(A2ResourceErrorNotFound, @"资源包已不存在，请刷新后重试");
        }
        return NO;
    }

    NSError *openError = nil;
    A2GameFiles *files = [[A2GameFiles alloc] initWithRootPath:self.directory error:&openError];
    if (files == nil) {
        if (error) {
            *error = openError ?: A2ResourceMakeError(A2ResourceErrorIO, @"无法打开 resourcepacks 目录");
        }
        return NO;
    }
    return [files deleteEntryAt:identifier error:error];
}

#pragma mark - options.txt

/// options.txt 在游戏目录下。读失败返回 nil（调用方按「全部禁用」继续列）。
- (nullable A2ResourcePackSelection *)loadSelection:(NSError **)error {
    if (self.gameDirectory.length == 0) {
        if (error) {
            *error = A2ResourceMakeError(A2ResourceErrorNotFound, @"该版本没有游戏目录");
        }
        return nil;
    }
    NSString *optionsPath = [self.gameDirectory stringByAppendingPathComponent:@"options.txt"];
    return [A2ResourcePackSelection selectionAtOptionsPath:optionsPath error:error];
}

- (void)logOptionsIssue:(NSError *)error {
    // 这里刻意只记日志：资源包列表本身可用，不值得为「读不到选项」打断用户。
    [A2Log log:@"[A2-RES] 读取 options.txt 失败（资源包按未启用处理）：%@", error.localizedDescription];
}

@end
