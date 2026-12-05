//
//  PojavRuntimeProjection.h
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

/// 会话级开关。只放「上游确实读、且我们有明确语义」的那几个。
typedef NS_OPTIONS(NSUInteger, PojavRuntimeFlags) {
    PojavRuntimeFlagNone = 0,
    /// 关垂直同步 —— 上游读 `POJAV_DISABLE_VSYNC`（8 处）。
    PojavRuntimeFlagDisableVSync = 1 << 0,
};

/// Pojav 链的路径/环境投影：把本仓的路径真相摊成 Pojav 期望的那一组 `POJAV_*`。
///
/// ★三条硬规矩（不是风格，是能不能测的问题）★
///
/// 1. **不读环境变量、不读 plist**。所有输入都由调用方显式传进来。
///    上游是 `getenv("POJAV_HOME")` 散布 33 处、`getenv("AMETHYST_RENDERER")` 28 处，
///    每处各自 fallback —— 这种代码在真机上只能靠「打日志再读日志」验证，
///    而本类可以：给定输入 ⇒ 断言输出。环境读取收敛到**调用方一处**。
/// 2. **不写环境变量、不建目录**。`-environmentVariables` 只返回一个字典，
///    `setenv` 与 `mkdir` 由调用方在会话绑定那一刻做一次。
///    理由：`setenv` 是进程级全局副作用且不可回滚，一旦进了被测代码，
///    测试之间会互相污染，"上一次跑的 POJAV_HOME" 会变成一次幽灵失败。
/// 3. **不猜**。缺输入就记进 `errors`（不能启动）或 `warnings`（能启动但要告知），
///    不用"看起来合理"的默认值把问题盖住。上游踩过的坑就是这个：
///    第一版把 `POJAV_GAME_DIR` 设成 `<POJAV_HOME>/instances/<实例>`，
///    JVM 起来后满屏 `FileNotFoundException: instances/(null)/options.txt`，
///    而代码里没有任何一处报错 —— 因为它"有值"。
///
/// 与上游语义的对应关系（`utils.m` 的 `init_setupMultiDir()` + `ameVIInstanceRoot()`）：
///
/// | 上游 | 本类 | 备注 |
/// |---|---|---|
/// | `POJAV_HOME` = `<Documents>` | `pojavHome`（入参） | 本仓不假设 Documents，由调用方给 |
/// | `POJAV_GAME_DIR` = `<POJAV_HOME>/minecraft` | `gameDir`（入参） | **本仓多游戏目录**，无"默认 minecraft"这回事；传 nil 才按上游语义 fallback 并告警 |
/// | `INSTANCE_ROOT` = `<POJAV_HOME>/instances/<实例>` | `instanceRoot` | 实例名取最后一段（防穿越），与上游 `inst.lastPathComponent` 一致 |
/// | `MG_DIR_PATH` = `<INSTANCE_ROOT>/MG` | `instanceMGDir` | MobileGlues 配置按实例隔离 |
/// | `INTERNAL_JLI_PATH` | `jliPathCandidates` | ★不直接进环境★：见下 |
///
/// **为什么 `INTERNAL_JLI_PATH` 不作为属性直接给值**：它在真机上是「三个候选里第一个
/// 存在的那个」（`lib/libjli.dylib` / `lib/server/libjli.dylib` / `jre/lib/libjli.dylib`，
/// java 8 另走 `lib/jli/libjli.dylib`）。判断"存在"要 IO，而本类不做 IO。
/// 所以这里给**有序候选**，由调用方 `fileExistsAtPath:` 选中后自己塞进环境 ——
/// 「顺序」这件事仍然只有一处实现（本类），散的只是那一行 `fileExistsAtPath:`。
@interface PojavRuntimeProjection : NSObject

/// 唯一构造入口。全部入参可空 —— 空不是崩溃，是进 `errors`/`warnings`。
///
/// @param gameDir      本次会话的游戏根（`.minecraft` 等效目录）。
///                     nil ⇒ 退回 `<pojavHome>/minecraft` 并记 warning。
/// @param pojavHome    应用私有数据根。nil 或非绝对路径 ⇒ error。
/// @param javaHome     JRE 根（`javaHome/bin/java` 的上一级）。nil ⇒ error。
/// @param javaMajor    8 / 17 / 21 / 25，决定 JLI 候选顺序。<=0 ⇒ warning（按 11+ 排）。
/// @param rendererID   渲染器 ID（`mobileglues` / `metallum` / …）。nil ⇒ 不注入
///                     `AMETHYST_RENDERER` 并记 warning（上游会走它自己的默认）。
/// @param instanceName 版本隔离实例名。nil/空 ⇒ `default` 并记 warning。
/// @param flags        会话开关。
+ (instancetype)projectionWithGameDir:(nullable NSString *)gameDir
                            pojavHome:(nullable NSString *)pojavHome
                             javaHome:(nullable NSString *)javaHome
                            javaMajor:(NSInteger)javaMajor
                           rendererID:(nullable NSString *)rendererID
                         instanceName:(nullable NSString *)instanceName
                                flags:(PojavRuntimeFlags)flags;

- (instancetype)init NS_UNAVAILABLE;
+ (instancetype)new NS_UNAVAILABLE;

// ---- 归一化后的入参（已做 fallback，可直接信） ----

@property (nonatomic, copy, readonly, nullable) NSString *pojavHome;
@property (nonatomic, copy, readonly, nullable) NSString *gameDir;
@property (nonatomic, copy, readonly, nullable) NSString *javaHome;
@property (nonatomic, assign, readonly) NSInteger javaMajor;
@property (nonatomic, copy, readonly, nullable) NSString *rendererID;
@property (nonatomic, copy, readonly, nullable) NSString *instanceName;
@property (nonatomic, assign, readonly) PojavRuntimeFlags flags;

// ---- 派生路径（入参不足时为 nil，不是空串） ----

/// `<pojavHome>/instances/<instanceName>`。
@property (nonatomic, copy, readonly, nullable) NSString *instanceRoot;
/// `<instanceRoot>/logs`。
@property (nonatomic, copy, readonly, nullable) NSString *instanceLogsDir;
/// `<instanceRoot>/MG` —— MobileGlues 的实例级配置目录。
@property (nonatomic, copy, readonly, nullable) NSString *instanceMGDir;
/// `<pojavHome>/latestlog.txt` —— 上游日志隔离兼容层用的路径。
@property (nonatomic, copy, readonly, nullable) NSString *latestLogPath;

/// JLI 候选（有序，首选在前）。java 8 走 `lib/jli/`，11+ 走 `lib/`。
/// `javaHome` 为空时返回空数组。
@property (nonatomic, copy, readonly) NSArray<NSString *> *jliPathCandidates;

/// 要注入的环境变量（★只算，不注入★）。
///
/// 含：`POJAV_HOME` / `POJAV_GAME_DIR` / `MG_DIR_PATH` / `AMETHYST_RENDERER`
/// （后两个在对应入参有效时才出现）/ `POJAV_DISABLE_VSYNC`（flag 打开时才出现）。
///
/// 不含 `INTERNAL_JLI_PATH`：见类注释。
@property (nonatomic, copy, readonly) NSDictionary<NSString *, NSString *> *environmentVariables;

/// 不能启动的原因（空 = 可以启动）。每项是人读的一句话，形如
/// `pojavHome 缺失：无法确定 POJAV_HOME，JVM 的 -Duser.home 会拿到 (null)`。
@property (nonatomic, copy, readonly) NSArray<NSString *> *errors;

/// 能启动但需要让人知道的事（例如"gameDir 缺失，已退回 <pojavHome>/minecraft"）。
@property (nonatomic, copy, readonly) NSArray<NSString *> *warnings;

/// `errors.count == 0`。
@property (nonatomic, assign, readonly, getter=isUsable) BOOL usable;

/// 一行判据，写日志用。形如
/// `[POJAV-PROJ] home=… game=… inst=… renderer=… usable=1 warn=0`。
/// 真机排障时先看这一行，比 grep 33 处 getenv 快得多。
- (NSString *)criterionLine;

@end

NS_ASSUME_NONNULL_END
