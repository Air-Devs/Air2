//
//  A2GameDirCatalog.m
//  Air2
//
//  Copyright (C) 2026 Air-Devs and contributors.
//
//  This program is free software: you can redistribute it and/or modify
//  it under the terms of the GNU General Public License as published by
//  the Free Software Foundation, either version 3 of the License, or
//  (at your option) any later version.
//
//  This program is distributed in the hope that it will be useful,
//  but WITHOUT ANY WARRANTY; without even the implied warranty of
//  MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE. See the
//  GNU General Public License for more details.
//
//  You should have received a copy of the GNU General Public License
//  along with this program. If not, see <https://www.gnu.org/licenses/gpl-3.0.txt>.
//
//  SPDX-License-Identifier: GPL-3.0-or-later
//

#import "A2GameDirCatalog.h"
#import "A2VersionIsolation.h"
#import "A2VersionManager.h"
#import "A2Settings.h"
#import "A2Log.h"

/// 标记文件名 —— 「这个目录是个独立游戏文件夹」的唯一凭证。
static NSString *const kGameDirMarkerName = @".a2gamedir";
/// 标记内容（纯文本，用户点开「文件」App 也能看懂；不参与任何判定）。
static NSString *const kGameDirMarkerContent = @"Air2 game folder\n";

@implementation A2GameDirInfo

- (instancetype)initWithName:(NSString *)name
                        path:(NSString *)path
                   isPrimary:(BOOL)isPrimary {
    self = [super init];
    if (!self) return nil;
    NSString *canonical = [path stringByResolvingSymlinksInPath];
    _path = [canonical copy];
    _name = canonical.lastPathComponent.length ? canonical.lastPathComponent : [name copy];
    _primary = isPrimary;
    _active = [[[A2GamePath defaultGameHome] stringByResolvingSymlinksInPath]
               isEqualToString:canonical];
    return self;
}

- (NSString *)description {
    return [NSString stringWithFormat:@"<A2GameDirInfo %@ primary=%@ active=%@>",
            self.name, self.primary ? @"Y" : @"N", self.active ? @"Y" : @"N"];
}

@end

@implementation A2GameDirCatalog

+ (NSString *)rootDirectory {
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory,
                                                        NSUserDomainMask, YES).firstObject;
    return [[docs stringByAppendingPathComponent:@"minecraft"] stringByResolvingSymlinksInPath];
}

+ (NSArray<A2GameDirInfo *> *)installedGameDirectories {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *root = [self rootDirectory];

    NSMutableArray<A2GameDirInfo *> *out = [NSMutableArray array];

    // ① 主目录：即使还不存在也列出来（用户第一次进设置页要能选到它）。
    [out addObject:[[A2GameDirInfo alloc] initWithName:root.lastPathComponent
                                                  path:root
                                             isPrimary:YES]];

    // ② 根下面的子目录：有标记或有 versions/ 才算。
    NSArray<NSString *> *entries = [fm contentsOfDirectoryAtPath:root error:nil] ?: @[];
    NSMutableArray<A2GameDirInfo *> *children = [NSMutableArray array];
    for (NSString *entry in entries) {
        if ([entry hasPrefix:@"."]) continue;
        NSString *path = [root stringByAppendingPathComponent:entry];
        BOOL isDir = NO;
        if (![fm fileExistsAtPath:path isDirectory:&isDir] || !isDir) continue;

        BOOL marker = [fm fileExistsAtPath:[path stringByAppendingPathComponent:kGameDirMarkerName]];
        BOOL versions = [fm fileExistsAtPath:[path stringByAppendingPathComponent:@"versions"]];
        if (!marker && !versions) continue;   // 既没标记也没 versions ⇒ 不是游戏文件夹

        [children addObject:[[A2GameDirInfo alloc] initWithName:entry
                                                           path:path
                                                      isPrimary:NO]];
    }
    [children sortUsingComparator:^NSComparisonResult(A2GameDirInfo *a, A2GameDirInfo *b) {
        return [a.name localizedStandardCompare:b.name];
    }];
    [out addObjectsFromArray:children];
    return out.copy;
}

+ (BOOL)isUsableGameDirectory:(NSString *)path {
    if (path.length == 0) return NO;
    BOOL isDir = NO;
    if (![NSFileManager.defaultManager fileExistsAtPath:path isDirectory:&isDir] || !isDir) return NO;
    return [NSFileManager.defaultManager isWritableFileAtPath:path];
}

+ (NSArray<NSString *> *)prunedGameHomes {
    NSMutableArray<NSString *> *kept = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    for (NSString *raw in A2Settings.shared.gameHomes) {
        if (raw.length == 0) continue;
        NSString *path = [raw stringByResolvingSymlinksInPath];
        if (![self isUsableGameDirectory:path]) continue;
        if ([seen containsObject:path]) continue;
        [seen addObject:path];
        [kept addObject:path];
    }

    NSArray<NSString *> *old = A2Settings.shared.gameHomes;
    if (![old isEqualToArray:kept]) {
        A2Settings.shared.gameHomes = kept;
        [A2Log log:@"[A2-GAMEDIR] 清理失效目录：%lu -> %lu",
              (unsigned long)old.count, (unsigned long)kept.count];
    }
    return kept;
}

+ (NSArray<A2GameDirInfo *> *)allKnownGameDirectories {
    NSMutableArray<A2GameDirInfo *> *out = [[self installedGameDirectories] mutableCopy];
    NSMutableSet<NSString *> *known = [NSMutableSet setWithCapacity:out.count];
    for (A2GameDirInfo *info in out) [known addObject:info.path];

    NSString *root = [self rootDirectory];
    NSFileManager *fm = NSFileManager.defaultManager;
    for (NSString *path in [self prunedGameHomes]) {
        if (path.length == 0 || [known containsObject:path]) continue;
        A2GameDirInfo *info = [[A2GameDirInfo alloc] initWithName:path.lastPathComponent ?: path
                                                             path:path
                                                        isPrimary:[path isEqualToString:root]];
        [out addObject:info];
        [known addObject:path];
    }
    return out.copy;
}

+ (BOOL)validateName:(NSString *)name error:(NSError **)error {
    NSString *trimmed = [name stringByTrimmingCharactersInSet:
                         NSCharacterSet.whitespaceAndNewlineCharacterSet];
    // 不用 block 写 error：block 捕获 autoreleasing 出参会生成「可能 use-after-free」的告警，
    // 这里就是几条直线判断，直接顺序赋原因最清楚。
    NSString *reason = nil;
    if (trimmed.length == 0) {
        reason = @"名字不能为空";
    } else if (trimmed.length > 64) {
        reason = @"名字太长（最多 64 个字符）";
    } else if ([trimmed isEqualToString:@"."] || [trimmed isEqualToString:@".."]) {
        reason = @"这个名字不能用";
    } else if ([trimmed hasPrefix:@"."]) {
        reason = @"名字不能以 . 开头（会和标记文件混淆）";
    } else if ([trimmed containsString:@"/"] || [trimmed containsString:@"\\"]) {
        reason = @"名字里不能带 / 或 \\";
    }
    if (reason == nil) return YES;

    if (error) {
        *error = [NSError errorWithDomain:@"A2GameDir" code:2
                                 userInfo:@{NSLocalizedDescriptionKey: reason}];
    }
    return NO;
}

+ (NSString *)createGameDirectoryNamed:(NSString *)name error:(NSError **)error {
    if (![self validateName:name error:error]) return nil;

    NSString *trimmed = [name stringByTrimmingCharactersInSet:
                         NSCharacterSet.whitespaceAndNewlineCharacterSet];
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *root = [self rootDirectory];
    NSString *path = [root stringByAppendingPathComponent:trimmed];

    if ([fm fileExistsAtPath:path]) {
        if (error) {
            *error = [NSError errorWithDomain:@"A2GameDir" code:1
                                     userInfo:@{NSLocalizedDescriptionKey: @"同名文件夹已存在"}];
        }
        [A2Log log:@"[A2-GAMEDIR] 新建拒绝：%@ 已存在", path];
        return nil;
    }

    NSError *ioErr = nil;
    if (![fm createDirectoryAtPath:path withIntermediateDirectories:YES attributes:nil error:&ioErr]) {
        if (error) *error = ioErr;
        [A2Log log:@"[A2-GAMEDIR] 新建失败 %@：%@", path, ioErr.localizedDescription ?: @"未知错误"];
        return nil;
    }
    // versions/ 与标记都建好：这样既符合识别规则，也方便用户放整合包进去。
    [fm createDirectoryAtPath:[path stringByAppendingPathComponent:@"versions"]
  withIntermediateDirectories:YES attributes:nil error:nil];
    NSData *marker = [kGameDirMarkerContent dataUsingEncoding:NSUTF8StringEncoding];
    if (![marker writeToFile:[path stringByAppendingPathComponent:kGameDirMarkerName]
                  options:NSDataWritingAtomic error:&ioErr]) {
        // 标记写不进去 ⇒ 这个目录不会被识别成游戏文件夹，必须如实报错。
        if (error) *error = ioErr;
        [A2Log log:@"[A2-GAMEDIR] 标记写入失败 %@：%@", path, ioErr.localizedDescription ?: @"未知错误"];
        return nil;
    }
    [A2Log log:@"[A2-GAMEDIR] 新建游戏文件夹 %@（含 versions/ 与 .a2gamedir）", path];
    return path;
}

+ (BOOL)switchToGameDirectory:(NSString *)path error:(NSError **)error {
    path = [path stringByResolvingSymlinksInPath];
    if (path.length == 0) {
        if (error) {
            *error = [NSError errorWithDomain:@"A2GameDir" code:3
                                     userInfo:@{NSLocalizedDescriptionKey: @"目录路径为空"}];
        }
        return NO;
    }
    // 外部目录（沙盒外）切回来时用它自己的书签恢复访问权；沙盒内目录没有书签，传 nil。
    NSData *bookmark = [A2Settings.shared bookmarkForGameHome:path];
    if (![A2GamePath setGameHome:path bookmark:bookmark error:error]) return NO;

    // 重新扫描版本并广播通知：版本列表 / 实例 / 存档 / 光影包读的都是这份数据。
    A2VersionManager *manager = A2VersionManager.shared;
    [manager setGameHome:A2GamePath.defaultGameHome];

    [A2Log log:@"[A2-GAMEDIR] 切换游戏文件夹 → %@（识别到 %lu 个版本）",
            A2GamePath.defaultGameHome, (unsigned long)manager.versions.count];
    return YES;
}

@end
