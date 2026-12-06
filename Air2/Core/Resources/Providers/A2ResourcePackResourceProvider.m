//
//  A2ResourcePackResourceProvider.m
//  Air2
//
//  Copyright (C) 2026 Air-Devs and contributors.
//
//  SPDX-License-Identifier: GPL-3.0-or-later
//

#import "A2ResourcePackResourceProvider.h"
#import "A2ResourceScanner.h"
#import "A2ResourcePack.h"
#import "A2GameFiles.h"
#import "A2ResourceError.h"

@interface A2ResourcePackResourceProvider ()
@property (nonatomic, copy) NSString *directory;
@end

@implementation A2ResourcePackResourceProvider

- (instancetype)init {
    // 与头文件 NS_UNAVAILABLE 对应：必须指定 resourcepacks 目录。
    return nil;
}

@synthesize kind = _kind;
@synthesize capabilities = _capabilities;

- (instancetype)initWithResourcePacksDirectory:(NSString *)directory {
    self = [super init];
    if (self) {
        _directory = [directory copy];
        _kind = A2ResourceKindResourcePack;
        _capabilities = A2ResourceCapabilityDelete | A2ResourceCapabilityPreview;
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

    NSMutableArray<A2ResourceItem *> *items = [NSMutableArray arrayWithCapacity:packs.count];
    for (A2ResourcePack *pack in packs) {
        [items addObject:[self itemForPack:pack]];
    }
    return items;
}

- (A2ResourceItem *)itemForPack:(A2ResourcePack *)pack {
    NSString *subtitle = pack.isValid
        ? [NSString stringWithFormat:@"pack_format %ld", (long)pack.packFormat]
        : @"无效的资源包";

    NSString *detail = nil;
    if (pack.isDirectory) {
        detail = @"文件夹";
    } else if (pack.fileSize > 0) {
        detail = [self formattedSize:pack.fileSize];
    }

    return [[A2ResourceItem alloc] initWithKind:A2ResourceKindResourcePack
                                      identifier:pack.fileName
                                     displayName:pack.displayName
                                        subtitle:subtitle
                                          detail:detail
                                        iconPath:nil
                                         enabled:YES   // 资源包没有后缀式启用态；P3 接 options.txt 后才有真实值
                                           valid:pack.isValid
                               externalProjectID:nil
                               externalVersionID:nil
                                    capabilities:self.capabilities];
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
    if (error) {
        *error = A2ResourceMakeError(A2ResourceErrorUnsupported, @"资源包暂不支持在启动器内切换启用状态");
    }
    return NO;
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

@end
