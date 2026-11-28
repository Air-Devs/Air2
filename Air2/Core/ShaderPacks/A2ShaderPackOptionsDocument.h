//
//  A2ShaderPackOptionsDocument.h
//  Air2
//
//  Copyright (C) 2026 Air-Devs and contributors.
//
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  光影包设置解析结果 —— 启动器原生「精简版 Iris option parser」。
//
//  输入：一个 shaderpack zip（OptiFine / Iris 通用）。
//  输出：screens -> options 的分组、profile 预设、以及每个选项来自哪一行。
//
//  ★只读原 zip，绝不改写原包★：保存由 A2ShaderPackOptionsWriter 写到副本。
//

#import <Foundation/Foundation.h>
#import "A2ShaderOption.h"

NS_ASSUME_NONNULL_BEGIN

extern NSString *const A2ShaderPackOptionsErrorDomain;

typedef NS_ENUM(NSInteger, A2ShaderPackOptionsError) {
    A2ShaderPackOptionsErrorUnreadable = 1,
    A2ShaderPackOptionsErrorNotAShaderPack,
    A2ShaderPackOptionsErrorTooLarge,
    A2ShaderPackOptionsErrorNoOptions,
    A2ShaderPackOptionsErrorWriteFailed,
};

@interface A2ShaderPackOptionsDocument : NSObject

/// 解析 zip。失败给出可读原因（UI 直接展示），不抛异常。
+ (nullable instancetype)documentWithPackPath:(NSString *)path
                                        error:(NSError **)error;

@property (nonatomic, copy, readonly) NSString *packPath;
/// zip 文件名（不含目录）。
@property (nonatomic, copy, readonly) NSString *packName;
/// `shaders/shaders.properties` 的实际条目名；没有时为 nil。
@property (nonatomic, copy, readonly, nullable) NSString *propertiesEntry;

@property (nonatomic, copy, readonly) NSArray<A2ShaderOption *> *options;
@property (nonatomic, copy, readonly) NSArray<A2ShaderOptionScreen *> *screens;
@property (nonatomic, copy, readonly) NSArray<A2ShaderProfile *> *profiles;

/// shaders.properties 里解析到的 `program.*.enabled` 条数（只统计，不展示）。
@property (nonatomic, assign, readonly) NSUInteger programRuleCount;
/// screen/sliders 引用了、但 GLSL 里找不到声明的选项数（按约定隐藏）。
@property (nonatomic, assign, readonly) NSUInteger hiddenOptionCount;
/// 解析时的非致命问题（例如某个语言文件不是 UTF-8）。UI 可在页脚提示。
@property (nonatomic, copy, readonly) NSArray<NSString *> *warnings;

/// 大小写敏感查选项名；找不到返回 nil。
- (nullable A2ShaderOption *)optionNamed:(NSString *)name;

@property (nonatomic, assign, readonly) NSUInteger modifiedCount;
- (NSArray<A2ShaderOption *> *)modifiedOptions;
- (void)resetAllToDefaults;

/// 应用 profile（含父 profile）。返回实际改到的选项数。
- (NSUInteger)applyProfile:(A2ShaderProfile *)profile;

@end

NS_ASSUME_NONNULL_END
