//
//  A2ScreenshotResourceProvider.m
//  Air2
//
//  Copyright (C) 2026 Air-Devs and contributors.
//
//  SPDX-License-Identifier: GPL-3.0-or-later
//

#import "A2ScreenshotResourceProvider.h"
#import "A2ResourceError.h"

@interface A2ScreenshotResourceProvider ()
@property (nonatomic, copy) NSString *directory;

- (BOOL)isImageFileName:(NSString *)fileName;
@end

@implementation A2ScreenshotResourceProvider

@synthesize kind = _kind;
@synthesize capabilities = _capabilities;

// 与头文件 NS_UNAVAILABLE 对应（声明/实现一致性检查要求有实现）。
- (instancetype)init {
    return nil;
}

- (instancetype)initWithScreenshotsDirectory:(NSString *)directory {
    self = [super init];
    if (self) {
        _directory = [directory copy];
        _kind = A2ResourceKindScreenshot;
        _capabilities = A2ResourceCapabilityDelete
                      | A2ResourceCapabilityPreview
                      | A2ResourceCapabilityExport;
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

    NSError *listError = nil;
    NSArray<NSString *> *entries = [fm contentsOfDirectoryAtPath:self.directory error:&listError];
    if (entries == nil) {
        if (error) {
            *error = A2ResourceMakeError(A2ResourceErrorIO,
                                         listError.localizedDescription ?: @"读取 screenshots 目录失败");
        }
        return nil;
    }

    static NSByteCountFormatter *sizeFormatter;
    static NSDateFormatter *dateFormatter;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        sizeFormatter = [[NSByteCountFormatter alloc] init];
        sizeFormatter.countStyle = NSByteCountFormatterCountStyleFile;
        dateFormatter = [[NSDateFormatter alloc] init];
        dateFormatter.dateFormat = @"yyyy-MM-dd HH:mm";
    });

    NSMutableArray<A2ResourceItem *> *items = [NSMutableArray array];
    NSMutableDictionary<NSString *, NSDate *> *dates = [NSMutableDictionary dictionary];

    for (NSString *fileName in entries) {
        if (![self isImageFileName:fileName]) {
            continue;
        }
        NSString *fullPath = [self.directory stringByAppendingPathComponent:fileName];
        NSDictionary<NSFileAttributeKey, id> *attrs = [fm attributesOfItemAtPath:fullPath error:NULL];
        if (attrs == nil || ![attrs[NSFileType] isEqualToString:NSFileTypeRegular]) {
            continue;
        }

        NSDate *modified = attrs[NSFileModificationDate];
        unsigned long long bytes = [attrs[NSFileSize] unsignedLongLongValue];
        dates[fileName] = modified ?: [NSDate distantPast];

        [items addObject:[[A2ResourceItem alloc] initWithKind:A2ResourceKindScreenshot
                                                  identifier:fileName
                                                 displayName:[fileName stringByDeletingPathExtension]
                                                    subtitle:[sizeFormatter stringFromByteCount:(long long)bytes]
                                                      detail:modified ? [dateFormatter stringFromDate:modified] : nil
                                                    iconPath:fullPath      // 查看器直接用原图
                                                     enabled:YES
                                                       valid:YES
                                           externalProjectID:nil
                                           externalVersionID:nil
                                                capabilities:self.capabilities]];
    }

    // 新截图在最上面：按文件修改时间倒序，同时间按文件名倒序（时间戳命名天然有序）。
    return [items sortedArrayUsingComparator:^NSComparisonResult(A2ResourceItem *a, A2ResourceItem *b) {
        NSDate *da = dates[a.identifier];
        NSDate *db = dates[b.identifier];
        NSComparisonResult byTime = [db compare:da];
        if (byTime != NSOrderedSame) {
            return byTime;
        }
        return [b.identifier compare:a.identifier];
    }];
}

/// 只认图片：截图目录里偶尔会有 .DS_Store / Thumbs.db 之类，列出来只会碍事。
- (BOOL)isImageFileName:(NSString *)fileName {
    NSString *ext = [fileName.pathExtension lowercaseString];
    return [ext isEqualToString:@"png"] || [ext isEqualToString:@"jpg"] || [ext isEqualToString:@"jpeg"];
}

#pragma mark - 操作

- (BOOL)toggleItemWithIdentifier:(NSString *)identifier
                         enabled:(BOOL)enabled
                           error:(NSError **)error {
    if (error) {
        *error = A2ResourceMakeError(A2ResourceErrorUnsupported, @"截图没有启用/禁用");
    }
    return NO;
}

- (BOOL)deleteItemWithIdentifier:(NSString *)identifier error:(NSError **)error {
    NSString *path = [self.directory stringByAppendingPathComponent:identifier];
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm fileExistsAtPath:path]) {
        if (error) {
            *error = A2ResourceMakeError(A2ResourceErrorNotFound, @"截图已不存在，请刷新后重试");
        }
        return NO;
    }

    NSError *removeError = nil;
    if (![fm removeItemAtPath:path error:&removeError]) {
        if (error) {
            *error = A2ResourceMakeError(A2ResourceErrorIO,
                                         removeError.localizedDescription ?: @"删除截图失败");
        }
        return NO;
    }
    return YES;
}

@end
