//
//  A2ResourceError.h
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
//  已安装资源管理的错误域 —— 全模块共用的唯一错误定义与文案出口。
//
//  为什么集中：旧代码各处写 `err.localizedDescription ?: @"失败"`，
//  同一类失败在不同页面文案不一致，且 NSError 的自定义域缺省会显示成
//  "The operation couldn't be completed. (… error N.)" 这种用户看不懂的串。
//  这里统一：自造错误一律带 NSLocalizedDescriptionKey，出口只走 A2ResourceErrorString。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 资源管理错误域。
FOUNDATION_EXPORT NSString *const A2ResourceErrorDomain;

typedef NS_ENUM(NSInteger, A2ResourceErrorCode) {
    A2ResourceErrorUnsupported = 1, ///< 该类资源不支持此操作（能力矩阵未开启）
    A2ResourceErrorNotFound,        ///< 目标条目已不存在（可能被外部改动）
    A2ResourceErrorReadOnly,        ///< 当前状态不允许写（如游戏运行中）
    A2ResourceErrorInvalidName,     ///< 名称非法
    A2ResourceErrorIO,              ///< 读写失败（userInfo 带底层 error）
    A2ResourceErrorInvalidContent,   ///< 文件在但内容解析不了（如 level.dat 损坏）
};

/// 面向用户的错误文案。
/// 优先取 NSLocalizedDescriptionKey（自造错误都带）；缺省时按 code 给中文兜底。
/// error 为 nil 时返回通用失败文案（便于 `err ?: …` 的调用点统一）。
FOUNDATION_EXPORT NSString *A2ResourceErrorString(NSError * _Nullable error);

/// 便捷构造（统一带中文描述，避免调用点各写一遍 userInfo）。
FOUNDATION_EXPORT NSError *A2ResourceMakeError(A2ResourceErrorCode code, NSString *description);

NS_ASSUME_NONNULL_END
