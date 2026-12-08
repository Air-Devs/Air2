//
//  PojavProfileProjection.h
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

/// 某个键的值是从哪一层拿到的。排障时最想知道的就是这个 ——
/// 「渲染器不生效」有三种完全不同的原因（profile 没写 / 写空串 / 写了但被覆盖），
/// 日志里只打最终值永远分不清。
typedef NS_ENUM(NSInteger, PojavProfileValueSource) {
    /// 没有任何一层给出值（调用方拿到 nil，必须自己决定怎么办）。
    PojavProfileValueSourceNone = 0,
    /// profile 字典里的非空字符串（最高优先，与上游一致）。
    PojavProfileValueSourceProfile,
    /// profile 的 `javaVersion` 是字典（Mojang 规范 `{component, majorVersion}`），
    /// 取 `majorVersion`。上游 PLProfiles.m:72-77 就是这么做的。
    PojavProfileValueSourceJavaVersionDict,
    /// 调用方直接给的值（例：`gameDir` 由 `PojavRuntimeProjection` 算好后传进来）。
    PojavProfileValueSourceCaller,
    /// 本仓设置（`A2Settings`）。上游通过 `A2Settings.shared.renderer` 读。
    PojavProfileValueSourceSettings,
    /// 由 JRE 目录反推（本仓 `A2JavaRuntimeCatalog`）。
    /// ★这一层上游没有生效过★：见下「与上游的分歧」。
    PojavProfileValueSourceCatalog,
    /// 上游内置默认（`javaVersion="0"` / `lwjglVersion="auto"` / `gameDir="."`）。
    PojavProfileValueSourceBuiltinDefault,
};

/// Pojav 链的 **profile 投影**：把「账号 / 实例 / 本仓设置」摊成 Pojav 期望的
/// `launcher_profiles.json` 结构 + 那几个被 `resolveKeyForCurrentProfile:` 解析的键。
///
/// 一句话：这是上游 `PLProfiles`（257 行，被 100 处调用）的**内脏**，
/// 做成纯函数之后可以断言；将来 `PLProfiles.m` 只留一层薄壳转调本类。
///
/// ---------------------------------------------------------------------------
/// 为什么只做「内脏」而不搬 `PLProfiles.m`
/// ---------------------------------------------------------------------------
/// 上游 `PLProfiles.m` 自己 `#import "A2Settings.h"` / `A2VersionManager.h` /
/// `A2JREManager.h` / `utils.h` —— 它已经是**改过一半**的适配版，而
/// `A2JREManager.h` 本仓不存在（本仓是 `A2JavaRuntimeCatalog`），`utils.h`
/// 又属 B-3（`JavaLauncher`/`utils` 那条需要真机的链）。原样搬进来会立刻
/// 把 B-3 整条依赖拉进隔离区。
///
/// 反过来，`PLProfiles` 真正**有分支**的部分只有「值从哪一层来」这段
/// （`PLProfiles.m:67-131`），其余是字典读写与 JSON 保存。把这段先做成纯函数，
/// 接线时 `PLProfiles` 只剩三行：读本仓设置 → 调本类 → 拿结果。
///
/// ---------------------------------------------------------------------------
/// 上游到底读了哪几个键（这是本类属性表的唯一依据，不是"猜常用项"）
/// ---------------------------------------------------------------------------
/// | 键 | 上游读取点 | 用途 |
/// |---|---|---|
/// | `lastVersionId` | `JavaLauncher.m:2575` / `:1691` / `:1846` | 决定版本与 metallum 家族 |
/// | `renderer` | `JavaLauncher.m:632` / `:1522` | 渲染器，注入 `AMETHYST_RENDERER` |
/// | `javaArgs` | `JavaLauncher.m:875` | 追加 JVM 参数 |
/// | `javaVersion` | `JavaLauncher.m:1506` | 钳制 `minVersion`（>0 才生效） |
/// | `graphicsApi` | `JavaLauncher.m:1747` | 26.2+ 的 GL/Vulkan 切换 |
/// | `lwjglVersion` | `JavaLauncher.m:2578` | `333` / `341`（26.x 必须 341，SDL3） |
/// | `serverIp` | `PLProfiles.m:236` | 启动后自动进服（FCL 风格，空则不进） |
/// | `gameDir` | `PLProfiles.m:80-85` | profile 级游戏目录，缺省 `.` |
///
/// ---------------------------------------------------------------------------
/// 与上游的**有意分歧**（只有一处，但必须写清楚，否则接手者会以为是 bug）
/// ---------------------------------------------------------------------------
/// `javaVersion`：上游 `PLProfiles.m:80-88` 的 `valueDefaults` 里写死了
/// `@"javaVersion": @"0"`，且**先于**下面那段「从 A2JREManager 反推」执行 ——
/// 所以 `:105-118` 那段 JRE 反推是**死代码**，永远不会命中。
/// 后果不是崩溃：`JavaLauncher.m:1506` 拿到 0 就跳过钳制，
/// 表现为「profile 里没写 javaVersion 时，JRE 版本完全不参与决策」。
///
/// 本类的做法：profile 没写 ⇒ 用 `catalogJavaMajor`（本仓 JRE 目录的结论），
/// 同时**记一条 warning 说明上游会退成 0**。理由是「用错误的 Java 版本启动」
/// 比「和上游逐字一致」危险得多。接线时若要求逐字对齐，改 `resolvedJavaVersion`
/// 一处即可 —— 有测试钉住这个分歧，改的时候不会静默。
///
/// ---------------------------------------------------------------------------
/// 三条硬规矩（与 `PojavRuntimeProjection` 同一套，理由也一样）
/// ---------------------------------------------------------------------------
/// 1. **不读环境变量、不读 plist、不读 `A2Settings` 单例**。所有输入显式传入。
///    本类在隔离区里，隔离区不得反向依赖 `Core/` 与 `UI/`（R2）。
/// 2. **不写文件**。`launcherProfiles` 只是内存里的字典，写盘由调用方做一次。
///    这样测试之间不会互相污染（上游 `PLProfiles.save` 会写 `profilePath`）。
/// 3. **不猜**。缺输入进 `errors`（不能启动）或 `warnings`（能启动但要告知），
///    不用"看起来合理"的值盖住问题。
@interface PojavProfileProjection : NSObject

/// 唯一构造入口。全部入参可空 —— 空不是崩溃，是进 `errors` / `warnings`。
///
/// @param instanceName     实例名，同时作为 profile 名（`selectedProfile` 的键）。
///                         nil/空 ⇒ `default` 并记 warning。
/// @param versionID        `lastVersionId`。★nil/空 ⇒ error★：没有版本就没有启动目标，
///                         这里不退回 `latest-release`（那是上游默认 profile 的别名，
///                         在本仓永远不该被猜出来）。
/// @param gameDir          实例游戏目录。nil ⇒ 退回 `.` 并记 warning（与上游一致，
///                         但 `.` 在 iOS 上指 app 目录，只读）。
/// @param accountName      账号显示名（可选，仅用于排障行与 profile 的 `name`）。
/// @param profileValues    profile 字典的原始值（可含 `javaVersion` 字典、
///                         `renderer`、`javaArgs`、`graphicsApi`、`lwjglVersion`、
///                         `serverIp` 等）。非字符串值只有 `javaVersion` 字典会被解释，
///                         其余按「无法进 JSON」丢弃并记 warning。
/// @param settingsRenderer 本仓设置里的渲染器 ID。nil ⇒ 该层不参与。
/// @param settingsJavaArgs 本仓设置里的额外 JVM 参数。nil/空 ⇒ 该层不参与。
/// @param settingsGraphicsApi 本仓设置里的图形 API。nil/空 ⇒ 该层不参与。
/// @param catalogJavaMajor 本仓 JRE 目录为**该版本**选出的 Java 大版本。<=0 ⇒ 未知。
/// @param serverIP         启动后自动加入的服务器地址。nil/空 ⇒ 不进服。
+ (instancetype)projectionWithInstanceName:(nullable NSString *)instanceName
                                 versionID:(nullable NSString *)versionID
                                   gameDir:(nullable NSString *)gameDir
                               accountName:(nullable NSString *)accountName
                             profileValues:(nullable NSDictionary<NSString *, id> *)profileValues
                          settingsRenderer:(nullable NSString *)settingsRenderer
                          settingsJavaArgs:(nullable NSString *)settingsJavaArgs
                        settingsGraphicsApi:(nullable NSString *)settingsGraphicsApi
                          catalogJavaMajor:(NSInteger)catalogJavaMajor
                                  serverIP:(nullable NSString *)serverIP;

- (instancetype)init NS_UNAVAILABLE;
+ (instancetype)new NS_UNAVAILABLE;

// ---- 归一化后的入参 ----

@property (nonatomic, copy, readonly) NSString *selectedProfileName;
@property (nonatomic, copy, readonly, nullable) NSString *versionID;
@property (nonatomic, copy, readonly, nullable) NSString *gameDir;
@property (nonatomic, copy, readonly, nullable) NSString *accountName;
@property (nonatomic, copy, readonly, nullable) NSString *serverIP;
@property (nonatomic, assign, readonly) NSInteger catalogJavaMajor;

// ---- 派生结果 ----

/// `launcher_profiles.json` 的完整外形：`{ "selectedProfile": <name>, "profiles": { <name>: {...} } }`。
/// 保证 `+[NSJSONSerialization isValidJSONObject:]` 为真（这是 `PLProfiles.save` 的前提）。
@property (nonatomic, copy, readonly) NSDictionary<NSString *, id> *launcherProfiles;

/// 当前 profile 的字典（`launcherProfiles[@"profiles"][selectedProfileName]`）。
@property (nonatomic, copy, readonly) NSDictionary<NSString *, id> *selectedProfile;

/// 最终 LWJGL 版本：`"333"` 或 `"341"`。
/// 规则与上游 `ResolveLwjglVersion`（`JavaLauncher.m:1083`）逐字一致：
/// profile 显式写 `333`/`341` ⇒ 原样；否则 MC 主版本 >= 26 ⇒ `341`，其余 ⇒ `333`。
@property (nonatomic, copy, readonly) NSString *lwjglVersion;

/// 从 `versionID` 提取的 MC 主版本（`1.x` ⇒ 1，`26.x` ⇒ 26，无法识别 ⇒ 0）。
@property (nonatomic, assign, readonly) NSInteger mcMajor;

@property (nonatomic, copy, readonly, nullable) NSString *resolvedRenderer;
@property (nonatomic, copy, readonly, nullable) NSString *resolvedJavaArgs;
@property (nonatomic, copy, readonly, nullable) NSString *resolvedGraphicsApi;

/// 最终 Java 大版本的**字符串**形态（上游 `javaVersion` 键就是字符串，`.intValue` 取用）。
/// profile 未写时这里是 `catalogJavaMajor` 的十进制串；连它也未知才退成 `"0"`。
@property (nonatomic, copy, readonly) NSString *resolvedJavaVersion;

@property (nonatomic, copy, readonly, nullable) NSString *resolvedGameDir;

/// 每个键实际命中的层。键为 `renderer` / `javaArgs` / `graphicsApi` /
/// `javaVersion` / `lwjglVersion` / `gameDir`，值为 `PojavProfileValueSource` 的 NSNumber。
@property (nonatomic, copy, readonly) NSDictionary<NSString *, NSNumber *> *valueSources;

/// 不能启动的原因（空 ⇒ 可以启动）。
@property (nonatomic, copy, readonly) NSArray<NSString *> *errors;

/// 能启动但必须让人知道的事（尤其「与上游分歧」那一条）。
@property (nonatomic, copy, readonly) NSArray<NSString *> *warnings;

/// `errors.count == 0`。
@property (nonatomic, assign, readonly, getter=isUsable) BOOL usable;

/// 一行判据，形如
/// `[POJAV-PROFILE] name=… version=… mc=26 lwjgl=341 java=25 src(javaVersion)=catalog usable=1 warn=1`。
- (NSString *)criterionLine;

/// 从任意形态的版本 ID 提取 MC 主版本。
///
/// 与上游 `ame98_mcMajorFromVersionId`（`JavaLauncher.m:979`）**逐字一致**，
/// 包括它的两个坑：
///  · 先匹配 `(?:^|[-_])1\.\d` ⇒ `1.x` 一律返回 1（`1.12.2` / `1.7.10-forge` 都是 1）；
///  · 再匹配 `(?:^|[-_])(\d{2})(?=[.w])` ⇒ 识别 `26.2` / `26w14a` / `26.2-forge`；
///  · `latest-release` 这类别名返回 0（于是 LWJGL 落 333）—— 上游注释里也承认
///    「直接拿别名判主版本会失败」，所以调用方应传真实版本 ID。
+ (NSInteger)mcMajorFromVersionID:(nullable NSString *)versionID;

/// `ResolveLwjglVersion` 的纯函数版本（`JavaLauncher.m:1083`）。
/// 只有 `"333"` / `"341"` 会被当作显式值，其余（含 `nil` / `"auto"` / 野值）都按版本推导。
+ (NSString *)lwjglVersionForProfileValue:(nullable NSString *)profileValue
                              mcVersionID:(nullable NSString *)mcVersionID;

@end

NS_ASSUME_NONNULL_END
