// ============================================================================
//  Natives/Input/A2InputMapping.h
//  Air2 —— 统一输入映射后端 [INPUT-UNIFY] · 绑定表
// ----------------------------------------------------------------------------
//  一条绑定 = 「某个源的某个按键」→「某个目标」。
//    源键：触屏按钮 id / 键盘键码 / 手柄按键 / 手柄轴方向
//    目标：键盘键 / 鼠标键 / 鼠标四向
//
//  持久化：NSUserDefaults（键 A2InputMappings / A2InputGamepadPassthrough）。
//  ★手柄直通★：开启后手柄事件不进映射表，直接下发原始键（给自带手柄支持的 mod）。
// ----------------------------------------------------------------------------
#ifndef A2_INPUT_MAPPING_H
#define A2_INPUT_MAPPING_H

#import <Foundation/Foundation.h>
#import "A2InputDefs.h"

NS_ASSUME_NONNULL_BEGIN

/// 一条映射（值类型语义，字典往返）
@interface A2InputMapping : NSObject

@property (nonatomic, assign, readonly) A2InputSource source;      ///< 源种类
@property (nonatomic, assign, readonly) int sourceCode;            ///< 源按键（键盘=GLFW键；手柄=A2GamepadButton；触屏=控件id哈希）
@property (nonatomic, copy, readonly, nullable) NSString *sourceIdentifier; ///< 触屏控件 id（其它为 nil）
@property (nonatomic, assign, readonly) A2InputTargetKind targetKind;
@property (nonatomic, assign, readonly) int targetCode;

+ (instancetype)mappingFromSource:(A2InputSource)source
                      sourceCode:(int)code
                      identifier:(nullable NSString *)identifier
                      targetKind:(A2InputTargetKind)targetKind
                      targetCode:(int)targetCode;

- (NSDictionary<NSString *, id> *)dictionaryRepresentation;
+ (nullable instancetype)mappingFromDictionary:(NSDictionary<NSString *, id> *)dict;

/// 这条映射是否命中该源按键（触屏按 id，键盘/手柄按 code）
- (BOOL)matchesSource:(A2InputSource)source code:(int)code identifier:(nullable NSString *)identifier;

@end

/// 绑定表（单例，主线程访问）
@interface A2InputMappingTable : NSObject

/// 全局表
+ (instancetype)shared;

/// 当前所有映射（只读副本）
@property (nonatomic, copy, readonly) NSArray<A2InputMapping *> *mappings;

/// 手柄直通（开 ⇒ 手柄事件不进映射表，直接下发原始键）
@property (nonatomic, assign) BOOL gamepadPassthrough;

/// 查映射：返回 nil 表示无映射（键盘/触屏无映射时走直通；手柄无映射时丢弃）
- (nullable A2InputMapping *)mappingForSource:(A2InputSource)source
                                          code:(int)code
                                    identifier:(nullable NSString *)identifier;

/// 增/改一条（同源同键覆盖）
- (void)setMapping:(A2InputMapping *)mapping;
/// 删一条
- (void)removeMappingForSource:(A2InputSource)source code:(int)code identifier:(nullable NSString *)identifier;
/// 清空全部
- (void)removeAllMappings;

/// 持久化（每次改动立即写 NSUserDefaults）
- (void)save;

@end

NS_ASSUME_NONNULL_END
#endif /* A2_INPUT_MAPPING_H */
