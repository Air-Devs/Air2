//
//  A2ResourceKind.h
//  Air2
//
//  Copyright (C) 2026 Air-Devs and contributors.
//
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  已安装资源的类型 —— 统一列表页的「列」维度，能力矩阵的「行」维度。
//
//  为什么不复用 A2VersionFolder：那个枚举描述的是「可隔离的目录」
//  （隔离矩阵用），语义是路径；这里是「一类可管理的资源」，语义是领域对象。
//  两者当前恰好一一对应，但未来可能分叉（例如数据包并入世界、截图不进隔离矩阵），
//  故不共用枚举；目录名由 A2ResourceKindDirectoryName 单独给出，保持本模块自包含。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, A2ResourceKind) {
    A2ResourceKindMod = 0,
    A2ResourceKindResourcePack,
    A2ResourceKindShaderPack,
    A2ResourceKindWorld,
    A2ResourceKindScreenshot,
    A2ResourceKindCount,
};

/// 单行显示名（列表标题、筛选芯片、空态文案共用）。
FOUNDATION_EXPORT NSString *A2ResourceKindDisplayName(A2ResourceKind kind);

/// 版本游戏目录下的标准目录名（"mods" / "resourcepacks" / …）。
/// 未知类型返回空串（调用方应视为「无目录」并拒绝构造 Provider）。
FOUNDATION_EXPORT NSString *A2ResourceKindDirectoryName(A2ResourceKind kind);

NS_ASSUME_NONNULL_END
