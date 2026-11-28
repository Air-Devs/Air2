//
//  A2ShaderOption.h
//  Air2
//
//  Copyright (C) 2026 Air-Devs and contributors.
//
//  This program is free software: you can redistribute it and/or modify
//  it under the terms of the GNU General Public License as published by
//  the Free Software Foundation, either version 3 of the License, or
//  (at your option) any later version.
//
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  光影包选项 —— Iris/OptiFine 风格 `shaders.properties` + GLSL 声明的内存模型。
//
//  ★本文件不认识 UI，也不认识 zip★：只保存「一个用户可改的选项」以及它来自
//  哪个 zip 条目、第几行。保存副本时按这两个字段回写，避免猜文件。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, A2ShaderOptionKind) {
    A2ShaderOptionKindBoolean = 0,  ///< `#define NAME` / `const bool NAME = true`
    A2ShaderOptionKindEnum,         ///< `//[red green blue]`
    A2ShaderOptionKindIntegerSlider,///< 整数数值（可离散，也可连续）
    A2ShaderOptionKindFloatSlider,  ///< 浮点数值（可离散，也可连续）
};

/// 同一个选项名可能在多个源文件里重复声明（SEUS 的 world-1 与主世界各一份）。
/// 保存时必须把这些声明**全部**改写，否则只会改到其中一维。
@interface A2ShaderOptionLocation : NSObject
@property (nonatomic, copy) NSString *sourceEntry;
@property (nonatomic, assign) NSUInteger sourceLine;
@property (nonatomic, assign) BOOL isConstDeclaration;
@property (nonatomic, assign) BOOL declarationWasCommented;
@property (nonatomic, assign) BOOL hasExplicitValue;
@end

/// 一个可编辑选项。
///
/// 当前值与默认值都用**包内源码里的原始文本**保存：
///   · 回写时不需要重新格式化，数字 `192.0` 不会变成 `192`；
///   · 比较是否改动时按类型比较（浮点用容差），不会因为 `1` / `1.0` 误报。
@interface A2ShaderOption : NSObject

@property (nonatomic, copy) NSString *name;
/// 展示名：`option.NAME` 的语言文件值，缺省回退 NAME。
@property (nonatomic, copy) NSString *displayName;
/// 说明：`option.NAME.comment`，可为空。
@property (nonatomic, copy, nullable) NSString *detail;
/// 所属 screen（解析后由文档填充）。
@property (nonatomic, copy, nullable) NSString *screenID;

/// 声明所在 zip 条目（例如 shaders/lib/settings.glsl）与 0 基行号。
@property (nonatomic, copy) NSString *sourceEntry;
@property (nonatomic, assign) NSUInteger sourceLine;

/// 声明形式。保存时据此决定「注释/取消注释」还是「替换数值」。
@property (nonatomic, assign) BOOL isConstDeclaration;
@property (nonatomic, assign) BOOL declarationWasCommented;
@property (nonatomic, assign) BOOL booleanHasExplicitValue;

@property (nonatomic, assign) A2ShaderOptionKind kind;

/// 该选项全部声明位置。
@property (nonatomic, copy) NSArray<A2ShaderOptionLocation *> *locations;

#pragma mark - 布尔

@property (nonatomic, assign) BOOL booleanValue;
@property (nonatomic, assign) BOOL defaultBooleanValue;

#pragma mark - 数值 / 枚举

/// 当前原始文本 / 默认原始文本（enum、slider 共用）。
@property (nonatomic, copy) NSString *value;
@property (nonatomic, copy) NSString *defaultValue;

/// enum 可选值（原始文本）。slider 为离散值时也非空。
@property (nonatomic, copy, nullable) NSArray<NSString *> *choices;
/// `value.NAME.VALUE` 的展示文本；键为原始值。
@property (nonatomic, copy, nullable) NSDictionary<NSString *, NSString *> *choiceLabels;
/// 是否只能取 choices 里的值。离散 slider 为 YES。
@property (nonatomic, assign) BOOL discrete;
@property (nonatomic, assign) BOOL integer;
@property (nonatomic, assign) double minValue;
@property (nonatomic, assign) double maxValue;
@property (nonatomic, assign) double stepValue;

/// 语言文件 `value.NAME.VALUE` 的展示文本；缺省回退原始值。
- (NSString *)displayValue;

/// 当前数值（enum 返回 0；调用方应先看 kind）。
- (double)numericValue;
/// 按 slider 的语义写入数值（离散时吸附到最近的 choice）。
- (void)setNumericValue:(double)value;

/// 是否与解析时的默认值不同。
- (BOOL)isModified;
/// 恢复默认值。
- (void)resetToDefault;

@end

/// 一个 screen 分组（按 shaders.properties 的 screen 树深度优先展开）。
@interface A2ShaderOptionScreen : NSObject

@property (nonatomic, copy) NSString *screenID;
@property (nonatomic, copy) NSString *title;
@property (nonatomic, copy) NSArray<A2ShaderOption *> *options;

@end

/// `profile.*` 预设。assignments 保留原始文本，应用时逐项写回选项。
@interface A2ShaderProfile : NSObject

@property (nonatomic, copy) NSString *name;
@property (nonatomic, copy) NSString *displayName;
/// name -> 原始值；布尔用 `true` / `false`。
@property (nonatomic, copy) NSDictionary<NSString *, NSString *> *assignments;
/// 父预设名（`profile.X=profile.PARENT ...`），可为空。
@property (nonatomic, copy, nullable) NSString *parentProfileName;

@end

NS_ASSUME_NONNULL_END
