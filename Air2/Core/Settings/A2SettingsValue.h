//
//  A2SettingsValue.h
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

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 「这个值能不能写进 `config.json`」的**唯一判据**。
///
/// 为什么需要它：`A2Settings.saveStoreLocked` 是
/// `dataWithJSONObject:_store` → 失败时 data 为 nil → `if (data)` 直接跳过写盘。
/// 也就是说，**只要有一个值进不了 JSON，整次保存都会静默丢失**（不只是那一个键）。
/// 用户看到的现象是「改了设置，重启又变回去」，日志里什么都没有。
///
/// 上游 Pojav 的 `PLPreferences` 走的是「万能 get/set 对象」，它内部会塞
/// `NSDate` / `NSData`（书签、时间戳）。一旦那层壳直接接到 `A2Settings`，
/// 上面那条静默丢失就会变成常态 —— 所以判据要在入口处，而不是在写盘时。
///
/// 允许的类型（与 `NSJSONSerialization` 的有效集合一致）：
///   `NSString` / `NSNumber`（且不是 NaN/±Inf）/ `NSNull` /
///   `NSArray`（元素递归许可）/ `NSDictionary`（键必须是 `NSString`，值递归许可）。
@interface A2SettingsValue : NSObject

/// 能不能安全写入。`nil` 视为安全（语义是「删除这个键」）。
+ (BOOL)isJSONSafe:(nullable id)value;

/// 第一个不安全值的路径，形如 `profiles.0.icon`（数组下标用数字段）。
/// 安全（或 nil）返回 nil。
///
/// 为什么返回路径而不是 BOOL：写日志时「值不合法」没有用，
/// 「哪个键的哪一层不合法」才有用 —— 尤其是从 Pojav 偏好字典整块转过来的值。
+ (nullable NSString *)firstUnsafePathInValue:(nullable id)value;

@end

NS_ASSUME_NONNULL_END
