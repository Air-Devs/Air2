//
//  A2DownloadTask.h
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
//
//  下载任务记录 —— 任务中心对外的只读视图。
//
//  状态机只由 A2DownloadTaskCenter 推进：只读属性在上方主接口，可变接口单独放在
//  文件末尾的类扩展里（标注「内部」）。UI 只要 import 本头就能读进度，但不应写状态，
//  否则会绕过中心的状态机，破坏「唯一入队/暂停/重试」约束。
//  状态枚举复用 A2DownloadEngine.h 的 A2DownloadState，不再另立一套（历史隐患）。
//

#import <Foundation/Foundation.h>
@class A2TaskLogOutput;
#import "A2DownloadEngine.h"

NS_ASSUME_NONNULL_BEGIN

/// resourceClass 的「未标注」取值。
/// A2ContentClass 定义在 Core/Addons/A2ContentSource.h —— Core/Download 不 import 它
/// （Addons 的实现层已经 import 本层的 A2DownloadEngine.h，头文件再反向引用会形成环）。
/// 与 A2Settings 传递「平台 / 隔离档位」的做法一致：枚举以 NSInteger 过界，调用方转换。
extern const NSInteger A2DownloadResourceClassUnknown;

/// 任务类型：普通资源下载 / 版本安装（游戏、整合包）。
/// 安装任务复用同一套任务中心/任务页/悬浮抽屉，只是进度来源与可暂停性不同。
typedef NS_ENUM(NSInteger, A2DownloadTaskKind) {
    A2DownloadTaskKindDownload = 0,
    A2DownloadTaskKindInstall,
};

@interface A2DownloadTask : NSObject

@property (nonatomic, copy, readonly) NSString *taskID;
@property (nonatomic, copy, readonly) NSString *title;
@property (nonatomic, copy, readonly, nullable) NSString *subtitle;
@property (nonatomic, assign, readonly) A2DownloadState state;
/// 任务类型（默认下载）。
@property (nonatomic, assign, readonly) A2DownloadTaskKind kind;
/// 安装任务的阶段说明（如「下载依赖库 45%」）；普通下载为 nil。
@property (nonatomic, copy, readonly, nullable) NSString *detailText;

/// 资源图标 URL（搜索页/详情页同一张图）；无图时为 nil，任务行显示首字母占位。
@property (nonatomic, copy, readonly, nullable) NSString *iconURL;
/// 资源类型：A2ContentClass 的数值（见上）。未知为 A2DownloadResourceClassUnknown。
@property (nonatomic, assign, readonly) NSInteger resourceClass;
/// 资源版本（版本号或文件显示名），任务行第二行展示；未知为 nil。
@property (nonatomic, copy, readonly, nullable) NSString *resourceVersion;

/// 总字节数；未知为 0。
@property (nonatomic, assign, readonly) int64_t totalBytes;
/// 已下载字节数（引擎增量累加，回退换源时可能变小）。
@property (nonatomic, assign, readonly) int64_t downloadedBytes;
/// 进度 0.0~1.0；totalBytes 未知时为 0。
@property (nonatomic, assign, readonly) double progress;
/// 实时速度（bytes/s）。
@property (nonatomic, assign, readonly) double speed;
@property (nonatomic, copy, readonly, nullable) NSString *errorMessage;
@property (nonatomic, strong, readonly) NSDate *createdAt;

/// 速度展示文本，形如 "1.2 MB/s"；速度为 0 时返回 nil。
- (nullable NSString *)speedText;

/// 是否处于活跃态（Running / Paused）—— 用于任务分组与排序。
- (BOOL)isActive;

@end

#pragma mark - 内部可变接口

/// 仅供 A2DownloadTaskCenter 推进状态机使用；UI 层请勿写这些属性。
///
/// 与只读主接口同放一个头文件，而不是另开内部头：本地校验脚本按「类名 → 头文件」
/// 建唯一映射（见 scripts/check_imports.py 的组件依赖检查），同一类若被两个头文件
/// 声明，归属会随遍历顺序变化，导致 lint 结果不确定。故本类只允许一个头声明。
@interface A2DownloadTask ()

@property (nonatomic, copy) NSString *taskID;
@property (nonatomic, copy) NSString *title;
@property (nonatomic, copy, nullable) NSString *subtitle;
@property (nonatomic, assign) A2DownloadState state;
@property (nonatomic, assign) A2DownloadTaskKind kind;
@property (nonatomic, assign) double installProgress;
@property (nonatomic, copy, nullable) NSString *detailText;
@property (nonatomic, copy, nullable) NSString *iconURL;
@property (nonatomic, assign) NSInteger resourceClass;
@property (nonatomic, copy, nullable) NSString *resourceVersion;
@property (nonatomic, assign) int64_t totalBytes;
@property (nonatomic, assign) int64_t downloadedBytes;
@property (nonatomic, assign) double speed;
@property (nonatomic, copy, nullable) NSString *errorMessage;
@property (nonatomic, strong) NSDate *createdAt;

/// 引擎句柄，结束/取消后置空释放。
@property (nonatomic, strong, nullable) A2DownloadOperation *operation;
/// 原始请求，失败/取消后重试时复用。
@property (nonatomic, strong, nullable) A2DownloadRequest *request;
/// 成功回写已下载清单所需的元信息。
@property (nonatomic, copy, nullable) NSString *projectID;
@property (nonatomic, copy, nullable) NSString *versionID;
@property (nonatomic, copy, nullable) NSString *subdir;
/// 完成回调；中心取出后立即置空，避免中心与调用方互相持有。
@property (nonatomic, copy, nullable) void (^completion)(BOOL success, NSError * _Nullable error);

+ (instancetype)taskWithTitle:(NSString *)title
                     subtitle:(nullable NSString *)subtitle
                    createdAt:(NSDate *)createdAt;

/// 写入资源元信息（图标 / 类型 / 版本）。由 A2DownloadTaskCenter 在入队时调用一次，
/// 之后不再变化；UI 只读，用于「下载任务」页的资源信息展示。
- (void)applyResourceMetadataIconURL:(nullable NSString *)iconURL
                       resourceClass:(NSInteger)resourceClass
                     resourceVersion:(nullable NSString *)resourceVersion;

/// 累加进度增量（引擎上报的负 delta 直接累加即回退），并更新总大小。
- (void)applyProgressDelta:(int64_t)deltaBytes totalBytes:(int64_t)totalBytes;

/// 安装任务推进总进度（0~1）与阶段说明。
- (void)applyInstallProgress:(double)progress message:(nullable NSString *)message;

@end

NS_ASSUME_NONNULL_END
