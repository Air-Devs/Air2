//
//  A2GameDirCatalog.h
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
//  ★多游戏文件夹★（SPEC-gamedir-isolation §1）
//
//  根仍是 Documents/minecraft；它下面的**任意命名**子目录都可以是一个独立
//  游戏根（自己的 versions/ mods/ saves/ …）：
//
//    Documents/minecraft/
//    ├── 我的生存/        ← 有 .a2gamedir 标记 ⇒ 游戏文件夹
//    │   ├── versions/
//    │   └── .a2gamedir
//    ├── 整合包A/         ← 有 versions/ ⇒ 也算（兼容手工搬进来的目录）
//    ├── versions/        ← 根自己一直是「主游戏文件夹」
//    └── instances/
//
//  识别规则：目录内有 `.a2gamedir` 标记 **或** 有 `versions/` 子目录。
//  切换复用 A2GamePath.setGameHome:（唯一写入口，负责校验/书签/已添加列表）
//  + A2VersionManager.setGameHome:（重新扫描版本并广播通知），不新造第二套路由。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 一个游戏文件夹的只读快照（界面列表用）。
@interface A2GameDirInfo : NSObject

/// 目录名（最后一级），如 "我的生存" / "minecraft"。
@property (nonatomic, copy, readonly) NSString *name;
/// 绝对路径。
@property (nonatomic, copy, readonly) NSString *path;
/// 是否 Documents/minecraft 本体（主游戏文件夹）。
@property (nonatomic, assign, readonly, getter=isPrimary) BOOL primary;
/// 是否正被使用（等于 A2GamePath.defaultGameHome）。
@property (nonatomic, assign, readonly, getter=isActive) BOOL active;

- (instancetype)initWithName:(NSString *)name
                        path:(NSString *)path
                   isPrimary:(BOOL)isPrimary;

@end

@interface A2GameDirCatalog : NSObject

/// 根目录 Documents/minecraft（不随切换变化）。
+ (NSString *)rootDirectory;

/// 识别出的游戏文件夹：主目录在前，其余按名称自然序。
+ (NSArray<A2GameDirInfo *> *)installedGameDirectories;

/// 识别出的 + 用户通过「文件」App 添加过的外部游戏文件夹（合并去重）。
+ (NSArray<A2GameDirInfo *> *)allKnownGameDirectories;

/// 清理 A2Settings.gameHomes 里已经不存在的路径（旧 App 容器 UUID / 用户删掉的目录）。
/// 返回清理后的路径列表（已规范化 / 去重）。
+ (NSArray<NSString *> *)prunedGameHomes;

/// 路径是否是当前可用的游戏目录（存在、是目录、可写）。
+ (BOOL)isUsableGameDirectory:(NSString *)path;

/// 文件夹名校验：单段、非 . / ..、不以 . 开头、不含 / 与 \、不超 64 字符。
+ (BOOL)validateName:(NSString *)name error:(NSError **)error;

/// 在根目录下新建游戏文件夹：建目录 + versions/ + `.a2gamedir` 标记。
/// 同名存在直接失败（不覆盖用户目录）。成功后返回绝对路径。
+ (nullable NSString *)createGameDirectoryNamed:(NSString *)name error:(NSError **)error;

/// 切换当前游戏文件夹（校验目录 → 落盘 → 重新扫描版本 → 广播通知）。
+ (BOOL)switchToGameDirectory:(NSString *)path error:(NSError **)error;

@end

NS_ASSUME_NONNULL_END
