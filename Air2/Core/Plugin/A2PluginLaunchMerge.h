//
//  A2PluginLaunchMerge.h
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
//  P3c-1：插件启动参数的纯函数合并器。
//
//  ## 边界
//
//  · 不读文件、不碰注册表 / UI / JVM，只吃「已经过运行时校验的 pendingLaunchState」；
//  · 宿主优先：host 已有的属性名与 JVM `-D` 键永远不被插件覆盖；
//  · 插件按 pluginId 字典序稳定排序 ⇒ 同一组插件每次合并结果一致；
//  · 任何一条非法只丢该条（或该插件）并进 `rejections`，不抛异常、不阻断启动；
//  · 合并后总量超限按文档「拒绝整批」处理：清空已接受项，只留拒绝记录。
//
//  ## 与 P3c-2 的关系
//
//  本文件只负责「可不可以进、进了之后是什么字符串」。是否真的注入 argv 由
//  `A2LaunchSession` 读 `A2PluginLaunchArgsEnabled`（默认 OFF）决定；关闭时不碰
//  任何已有参数。`jvmArgumentsByInjecting:intoHost:enabled:` /
//  `programArgumentsByInjecting:intoHost:enabled:` 把这条「关闭 = 原样返回」写成
//  可单测的一处实现。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 启动参数注入总开关（NSUserDefaults）。
/// P3c-2 默认 **OFF**：关闭时 `A2LaunchSession` 生成的 argv 与改造前逐字一致。
extern NSString *const A2PluginLaunchArgsEnabledDefaultsKey;

/// P3c-4：总开关的**唯一默认值**。当前固定 OFF；P3c-3 真机验证 + 26.2 基线回归通过后，
/// 只改这一处即可切换默认值（不要在各调用点各写一份）。
FOUNDATION_EXPORT BOOL const A2PluginLaunchArgsDefaultEnabled;

/// 读总开关；未设置时使用 `A2PluginLaunchArgsDefaultEnabled`（当前 OFF）。
FOUNDATION_EXPORT BOOL A2PluginLaunchArgsFeatureEnabled(void);

typedef NS_ENUM(NSInteger, A2PluginLaunchArgumentKind) {
    A2PluginLaunchArgumentKindProperty = 1,
    A2PluginLaunchArgumentKindJVM,
    A2PluginLaunchArgumentKindAdvancedJVM,
    A2PluginLaunchArgumentKindAgent,
    A2PluginLaunchArgumentKindClassPath,
    A2PluginLaunchArgumentKindGame,
};

FOUNDATION_EXPORT NSString *A2PluginLaunchKindName(A2PluginLaunchArgumentKind kind);

/// 一条被接受的启动参数（含来源插件，供日志 / 详情只读预览）。
@interface A2PluginLaunchArgument : NSObject
@property (nonatomic, copy, readonly) NSString *pluginId;
@property (nonatomic, assign, readonly) A2PluginLaunchArgumentKind kind;
/// properties 的键；JVM `-D` 也填键；game 参数为空串。
@property (nonatomic, copy, readonly) NSString *key;
/// 原始值：properties 的属性值；JVM / game 的完整 token。
@property (nonatomic, copy, readonly) NSString *value;
/// 展示文本（properties 显示 `key=value`，其余显示完整 token）。
@property (nonatomic, copy, readonly) NSString *displayText;
@end

/// 一条被拒绝的启动参数。`code` 是稳定机器码（测试与日志用）。
@interface A2PluginLaunchRejection : NSObject
@property (nonatomic, copy, readonly) NSString *pluginId;
@property (nonatomic, assign, readonly) A2PluginLaunchArgumentKind kind;
@property (nonatomic, copy, readonly) NSString *code;
@property (nonatomic, copy, readonly) NSString *value;
@property (nonatomic, copy, readonly) NSString *reason;
@end

/// 合并结果（不可变）。
@interface A2PluginMergedLaunch : NSObject
@property (nonatomic, copy, readonly) NSArray<A2PluginLaunchArgument *> *propertyArguments;
@property (nonatomic, copy, readonly) NSArray<A2PluginLaunchArgument *> *jvmArguments;
@property (nonatomic, copy, readonly) NSArray<A2PluginLaunchArgument *> *advancedJVMArguments;
@property (nonatomic, copy, readonly) NSArray<A2PluginLaunchArgument *> *agentArguments;
/// 已解析的 classpath 绝对路径（只追加，不含宿主条目）。
@property (nonatomic, copy, readonly) NSArray<A2PluginLaunchArgument *> *classPathEntries;
@property (nonatomic, copy, readonly) NSArray<A2PluginLaunchArgument *> *gameArguments;
@property (nonatomic, copy, readonly) NSArray<A2PluginLaunchRejection *> *rejections;
/// properties 的 argv 形式：`-Dkey=value`（按接受顺序）。
@property (nonatomic, copy, readonly) NSArray<NSString *> *propertyOptionStrings;
/// JVM 参数的 argv 形式（按接受顺序）。
@property (nonatomic, copy, readonly) NSArray<NSString *> *jvmOptionStrings;
/// 高级 JVM / agent 的 argv 形式（主类之前）。
@property (nonatomic, copy, readonly) NSArray<NSString *> *advancedJVMOptionStrings;
@property (nonatomic, copy, readonly) NSArray<NSString *> *agentOptionStrings;
/// classpath 追加项（绝对路径，按接受顺序）。
@property (nonatomic, copy, readonly) NSArray<NSString *> *classPathOptionStrings;
/// game 参数的 argv / plan 形式（按接受顺序）。
@property (nonatomic, copy, readonly) NSArray<NSString *> *gameArgumentStrings;
/// 已接受参数的总字节数（UTF-8，不含分隔符）。
@property (nonatomic, assign, readonly) NSUInteger byteCount;

/// 在保留已接受参数的同时追加拒绝记录（注册表资格过滤用）。
- (A2PluginMergedLaunch *)mergedLaunchByAddingRejections:(NSArray<A2PluginLaunchRejection *> *)rejections;

/// 只保留某个插件的接受项 / 拒绝项（详情页只读预览用）。
- (A2PluginMergedLaunch *)mergedLaunchFilteredForPluginId:(NSString *)pluginId;
@end

@interface A2PluginLaunchMerge : NSObject

/// 构造一条拒绝记录（合并器内部使用；`A2PluginLaunchStateStore` 的插件排除也复用它）。
+ (A2PluginLaunchRejection *)rejectionWithPluginId:(NSString *)pluginId
                                              kind:(A2PluginLaunchArgumentKind)kind
                                              code:(NSString *)code
                                             value:(NSString *)value
                                            reason:(NSString *)reason;

/// 纯合并。
/// @param states runtime 的 `pendingLaunchState`（只读快照）。
/// @param hostPropertyNames 宿主已占用的 `-D` 键（host 优先）。
/// @param hostJVMArguments 宿主已有 JVM 参数（用于补齐 hostPropertyNames / 重复键）。
/// @param hostGameArguments 宿主已有游戏参数（仅用于日志口径，不参与去重）。
+ (A2PluginMergedLaunch *)mergeStates:(NSArray<NSDictionary<NSString *, id> *> *)states
                    hostPropertyNames:(NSSet<NSString *> *)hostPropertyNames
                     hostJVMArguments:(NSArray<NSString *> *)hostJVMArguments
                    hostGameArguments:(NSArray<NSString *> *)hostGameArguments;

/// P3c-3：同上，并带上宿主 classpath 条目用于重复校验（只用于拒绝重复，不参与排序）。
+ (A2PluginMergedLaunch *)mergeStates:(NSArray<NSDictionary<NSString *, id> *> *)states
                    hostPropertyNames:(NSSet<NSString *> *)hostPropertyNames
                     hostJVMArguments:(NSArray<NSString *> *)hostJVMArguments
                    hostGameArguments:(NSArray<NSString *> *)hostGameArguments
                  hostClassPathEntries:(NSArray<NSString *> *)hostClassPathEntries;

/// 从宿主 JVM 参数里抽出 `-Dkey=value` 的 key（只认第一个 `=` 前的部分）。
+ (NSSet<NSString *> *)hostPropertyNamesFromJVMArguments:(NSArray<NSString *> *)arguments;

/// 属性名 / `-D` 键的共同校验：1～128、ASCII `[A-Za-z0-9._-]`。
+ (BOOL)isValidPropertyName:(NSString *)name;

/// 属于宿主保留命名空间、插件永远不能写的键（java.* / javax.net.* / sun.* / apple.* /
/// a2.* / metallum.* / org.lwjgl.* / jna.* 等）。
+ (BOOL)isReservedPropertyName:(NSString *)name;

/// 游戏参数里的受保护 flag（`--gameDir` 等，大小写不敏感，支持空格或 `=` 分隔）。
+ (BOOL)isProtectedGameArgument:(NSString *)argument;

/// P3c-2 注入点：properties 先、JVM 参数后，追加到宿主 JVM 参数末尾。
/// `enabled == NO` 或 `merged == nil` 时**原样返回 host**（同一个数组内容，零改动）。
+ (NSArray<NSString *> *)jvmArgumentsByInjecting:(nullable A2PluginMergedLaunch *)merged
                                        intoHost:(NSArray<NSString *> *)host
                                         enabled:(BOOL)enabled;

/// game 参数追加到宿主程序参数之后；关闭时原样返回 host。
+ (NSArray<NSString *> *)programArgumentsByInjecting:(nullable A2PluginMergedLaunch *)merged
                                            intoHost:(NSArray<NSString *> *)host
                                             enabled:(BOOL)enabled;

/// classpath 追加：关闭 / nil 时原样返回 host；打开时 host 在前、插件条目在后。
+ (NSArray<NSString *> *)classPathEntriesByInjecting:(nullable A2PluginMergedLaunch *)merged
                                            intoHost:(NSArray<NSString *> *)host
                                             enabled:(BOOL)enabled;

@end

NS_ASSUME_NONNULL_END
