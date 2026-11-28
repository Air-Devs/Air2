//
//  A2ShaderOptionsViewController.h
//  Air2
//
//  Copyright (C) 2026 Air-Devs and contributors.
//
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  光影包设置 —— 启动器原生面板（不是游戏内 Iris GUI）。
//
//  数据流：
//    A2ShaderpackPath（NSUserDefaults）
//      -> A2ShaderPackOptionsDocument（读 zip 内 shaders.properties / GLSL）
//      -> 本页按 screen 分组显示
//      -> A2ShaderPackOptionsWriter 写 `<原名>-a2opts.zip`
//      -> A2ShaderpackPath 指向副本
//
//  ★原 zip 与 IPA 内文件都不改★。
//
//  ★本分支运行边界★：面板只解析、改值、写 `-a2opts.zip` 并记录
//  `A2ShaderpackPath`；尚未把该路径接进游戏启动参数，画面不保证按副本生效。
//

#import "A2BaseViewController.h"

NS_ASSUME_NONNULL_BEGIN

@interface A2ShaderOptionsViewController : A2BaseViewController

- (instancetype)initWithPackPath:(NSString *)packPath;

/// 保存成功后回调（新副本的绝对路径）。设置页用它刷新「光影包设置」行。
@property (nonatomic, copy, nullable) void (^onPackSaved)(NSString *savedPath);

@end

NS_ASSUME_NONNULL_END
