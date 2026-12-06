//
//  A2ModResourceProvider.m
//  Air2
//
//  Copyright (C) 2026 Air-Devs and contributors.
//
//  SPDX-License-Identifier: GPL-3.0-or-later
//

#import "A2ModResourceProvider.h"
#import "A2ModScanner.h"
#import "A2LocalMod.h"
#import "A2GameFiles.h"
#import "A2ResourceError.h"

@interface A2ModResourceProvider ()
@property (nonatomic, copy) NSString *directory;
@end

@implementation A2ModResourceProvider

- (instancetype)init {
    // 与头文件 NS_UNAVAILABLE 对应：必须指定 mods 目录。
    return nil;
}

@synthesize kind = _kind;
@synthesize capabilities = _capabilities;

- (instancetype)initWithModsDirectory:(NSString *)directory {
    self = [super init];
    if (self) {
        _directory = [directory copy];
        _kind = A2ResourceKindMod;
        _capabilities = A2ResourceCapabilityToggle
                      | A2ResourceCapabilityDelete
                      | A2ResourceCapabilityPreview;
    }
    return self;
}

#pragma mark - 枚举

- (nullable NSArray<A2ResourceItem *> *)loadItems:(NSError **)error {
    NSFileManager *fm = [NSFileManager defaultManager];
    BOOL isDirectory = NO;
    if (![fm fileExistsAtPath:self.directory isDirectory:&isDirectory] || !isDirectory) {
        // 目录缺失按空列表处理：首次启动、隔离目录刚建都可能没有 mods/。
        return @[];
    }

    NSError *scanError = nil;
    A2ModScanner *scanner = [[A2ModScanner alloc] initWithModsDirectory:self.directory error:&scanError];
    if (scanner == nil) {
        if (error) {
            *error = scanError;
        }
        return nil;
    }

    NSArray<A2LocalMod *> *mods = [scanner scanMods:&scanError];
    if (mods == nil) {
        if (error) {
            *error = scanError;
        }
        return nil;
    }

    NSMutableArray<A2ResourceItem *> *items = [NSMutableArray arrayWithCapacity:mods.count];
    for (A2LocalMod *mod in mods) {
        [items addObject:[self itemForMod:mod]];
    }
    return items;
}

- (A2ResourceItem *)itemForMod:(A2LocalMod *)mod {
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    if (mod.isNotMod) {
        [parts addObject:@"无法识别的文件"];
    } else {
        if (mod.version.length > 0) {
            [parts addObject:[NSString stringWithFormat:@"v%@", mod.version]];
        }
        if (mod.authors.count > 0) {
            [parts addObject:[mod.authors componentsJoinedByString:@", "]];
        }
        if (mod.loaderKind != A2ModLoaderKindUnknown) {
            [parts addObject:A2ModLoaderKindDisplayName(mod.loaderKind)];
        }
    }

    NSString *subtitle = [parts componentsJoinedByString:@" · "];
    NSString *detail = [self formattedSize:mod.fileSize];

    return [[A2ResourceItem alloc] initWithKind:A2ResourceKindMod
                                      identifier:mod.fileName
                                     displayName:mod.displayName
                                        subtitle:(subtitle.length > 0 ? subtitle : nil)
                                          detail:detail
                                        iconPath:nil
                                         enabled:mod.isEnabled
                                           valid:!mod.isNotMod
                               externalProjectID:nil
                               externalVersionID:nil
                                    capabilities:self.capabilities];
}

- (nullable NSString *)formattedSize:(long long)bytes {
    if (bytes <= 0) {
        return nil;
    }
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
    NSError *scanError = nil;
    A2ModScanner *scanner = [[A2ModScanner alloc] initWithModsDirectory:self.directory error:&scanError];
    if (scanner == nil) {
        if (error) {
            *error = scanError;
        }
        return NO;
    }

    NSArray<A2LocalMod *> *mods = [scanner scanMods:&scanError];
    if (mods == nil) {
        if (error) {
            *error = scanError;
        }
        return NO;
    }

    A2LocalMod *target = nil;
    for (A2LocalMod *mod in mods) {
        if ([mod.fileName isEqualToString:identifier]) {
            target = mod;
            break;
        }
    }
    if (target == nil) {
        if (error) {
            *error = A2ResourceMakeError(A2ResourceErrorNotFound, @"模组已不存在，请刷新后重试");
        }
        return NO;
    }
    return [scanner applyMod:target enabled:enabled error:error];
}

- (BOOL)deleteItemWithIdentifier:(NSString *)identifier error:(NSError **)error {
    NSString *fullPath = [self.directory stringByAppendingPathComponent:identifier];
    if (![[NSFileManager defaultManager] fileExistsAtPath:fullPath]) {
        if (error) {
            *error = A2ResourceMakeError(A2ResourceErrorNotFound, @"模组已不存在，请刷新后重试");
        }
        return NO;
    }

    NSError *openError = nil;
    A2GameFiles *files = [[A2GameFiles alloc] initWithRootPath:self.directory error:&openError];
    if (files == nil) {
        if (error) {
            *error = openError ?: A2ResourceMakeError(A2ResourceErrorIO, @"无法打开 mods 目录");
        }
        return NO;
    }
    return [files deleteEntryAt:identifier error:error];
}

@end
