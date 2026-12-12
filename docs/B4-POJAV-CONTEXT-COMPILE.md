# B-4：让 Pojav 的 Context 层进编译（Phase 2 的真正前置）

> **一句话**：`check_wiring_readiness.py` 的 4/4 只说明「门面能接线」，
> 不说明「Pojav 能启动」。真正跑 MC 的 `JavaLauncher.m`（3529 行）还在隔离区，
> `project.pbxproj` 里 `JavaLauncher` 命中 **0 次** —— 它一个字节都没编进 App。
> 所以「点启动走 pojav」缺的不是开关，是**这份启动器还没进编译**。

---

## 0. 为什么不能绕开

| 想法 | 为什么不行 |
|---|---|
| 用 A2Entry 当主类，只把入口换成 JLI | 那就是 S6 已经做过的事（2026-12-12 通过），没有 pojav 的任何东西参与，等于白做 |
| 让门面自己拼 argv | `A2PojavArgvBuilder` 只做「拼接 + 校验」，`classpath` / `jvmArguments` / `programArguments` 得有人填；上游这套逻辑就在 `JavaLauncher.m` 里 |
| 把 JavaLauncher 移出隔离区再编 | 违反 lint R1（Pojav 标识符只许出现在隔离区），`verify_backend_boundary.py` 会红 |

⇒ 唯一路径：**文件留在隔离区，但允许它进编译**（白名单，见 §3）。

---

## 1. 实测缺口（2026-12-12）

`JavaLauncher.m` 的 10 个 import，6 个已有实现，4 个只有头：

| 头 | 实现 | 状态 |
|---|---|---|
| `Contract/utils.h` | `utils.m` | ✅ |
| `Renderer/ZinkConfig.h` | `ZinkConfig.m` | ✅ |
| `Contract/AmeLaunchProgress.h` | `AmeLaunchProgress.m` | ✅ |
| `Context/JavaLauncher.h` | `JavaLauncher.m` | ✅（本文件） |
| `Contract/environ.h` | 纯头（只有 `extern char **environ`） | ✅ |
| `Core/Logging/A2Logger.h` | 主 target 既有 | ✅ |
| `Contract/LauncherPreferences.h` | **无** | ❌ 需壳 |
| `Contract/PLProfiles.h` | **无** | ❌ 需壳 |
| `Support/PLLogOutputView.h` | **无** | ❌ 需壳（可先桩） |
| `Support/ios_uikit_bridge.h` | **无** | ❌ 需壳（只补被调面） |

---

## 2. 两个壳的调用面（实测计数，不是估）

### 2.1 `LauncherPreferences` —— `JavaLauncher` 只用 5 个函数

| 函数 | 调用次数 | 转调到哪里 |
|---|---|---|
| `getPrefObject(key)` | 17 | `[A2Settings shared] objectValueForKey:` |
| `getPrefBool(key)` | 13 | 同上 + `boolValue`（要处理 NSString 的 `"true"`） |
| `setPrefObject(key, v)` | 2 | `[A2Settings shared] updateObjectValue:forKey:error:` |
| `getSelectedJavaHome(tag, minVer)` | 3 | `A2JavaRuntimeCatalog`：按 `minVersion` 找满足的 runtime 目录 |
| `getEntitlementValue(key)` | 4 | 新写：`SecTaskCopyValueForEntitlement`（`Security.framework`） |

> 头里另外 20 多个函数（`accentColor` / `getSafeArea` / `ame141_currentLaunchAllocMem`…）
> `JavaLauncher` 一次都没调 ⇒ **不要顺手实现**，未调用的 C 函数不会造成链接缺失。

### 2.2 `PLProfiles` —— 6 个成员

| 成员 | 转调 |
|---|---|
| `+current` / `+updateCurrent` | 单例壳（内部持一份 `PojavProfileProjection` 的结果） |
| `-selectedProfile` / `-selectedProfileName` | `PojavProfileProjection` |
| `+resolveKeyForCurrentProfile:` | `PojavProfileProjection`（★含「值从哪一层来」的判据，别在这里另写一套合并规则） |
| `-serverIpForCurrentProfile` / `-save` | 投影 / 写盘 |

---

## 3. 机制：白名单，不是移目录

`gen_xcodeproj.py` 的 `EXCLUDED_SOURCE_DIRS` 是**目录级**排除（判据是位置，不是文件名）。
所以要在 `scripts/gen_xcodeproj.py` 加一份 `EXTRA_INCLUDED_SOURCE_FILES` 白名单，
扫描时先看白名单再判目录 —— 文件位置不变，lint R1 仍然成立。

白名单首批只有 5 个：

```
Air2/Player/Backends/Pojav/Context/JavaLauncher.m
Air2/Player/Backends/Pojav/Contract/LauncherPreferences.m   （新写）
Air2/Player/Backends/Pojav/Contract/PLProfiles.m            （新写）
Air2/Player/Backends/Pojav/Support/PLLogOutputView.m        （新写，先桩）
Air2/Player/Backends/Pojav/Support/ios_uikit_bridge.m       （新写，只补被调面）
```

---

## 4. 顺序（每步一个提交，每步都能单独回滚）

| 步 | 做什么 | 判据 |
|---|---|---|
| B-4.1 | 写 `LauncherPreferences.m`（5 个函数） | `check_pojav_quarantine.py` 语法过 |
| B-4.2 | 写 `PLProfiles.m`（6 个成员，转调投影） | 同上 + 投影单测仍绿 |
| B-4.3 | 写两个桩（`PLLogOutputView` / `ios_uikit_bridge`） | 同上 |
| B-4.4 | `gen_xcodeproj.py` 白名单 + 重生成工程 | `pbxproj` 里 `JavaLauncher` 命中 ≥1；`verify_pbxproj.py` 绿 |
| B-4.5 | 推 CI，修编译错（预期 1–3 轮：缺头路径、缺类、UIKit 不可用） | CI 编译 job 绿 |
| B-4.6 | **最后一跳**：`pJLI_Launch(margc, margv, …)` → `A2JvmHost`（O1：不许自己调 JLI） | `check_wiring_readiness.py` 的「Phase 2 已切」变 ✓ |
| B-4.7 | 协调方：`A2LaunchSession` 按 `A2BackendPolicy` 分流 → `A2PojavBackend launchWithRequest:` | 单测 + 真机 T4 |
| B-4.8 | 真机 T4：日志 `[POJAV-BACKEND] launch … outcome=0` | **预计黑屏**（surface 未接，见 S7） |

> B-4.8 之前的所有步骤都是**离线可验证**的，不需要设备。

---

## 5. 风险与边界

1. **`JavaLauncher.m` 里大量 `#if` / 平台分支**：它原本是越狱环境写的，`getEntitlementValue`
   在沙盒里可能恒为 NO ⇒ 相关分支会走「缺 entitlement」的路径。**先让它编过、跑起来，
   再逐个看分支**，不要一开始就按沙盒重写。
2. **`showDialog` / `UIKit_returnToSplitView`**：`ios_uikit_bridge` 的实现依赖宿主 UI。
   B-4.3 的桩要保证「没有 UI 上下文时不崩」，而不是弹窗。
3. **不要动 `A2LaunchRunner`**：自研链的判据是 B1 的 45 条 argv 逐字一致（`BASELINE.md`）。
   B-4 全程只新增文件 + 白名单，不改 self 链一行。
4. **回滚**：删白名单那一行 + 删 4 个壳即可，隔离区文件本就不进包。

---

## 6. 与 Gate 4 的关系

| Gate 4 判据 | B-4 之后的状态 |
|---|---|
| 2. 1.13.2 / 1.14.4 / 1.16.5 进主菜单 | ⛔ 外判 mainline（渲染器缺口，与 B-4 无关） |
| 3. 1.12.2 / 26.2 的 self 回归 | ✅ 已过；B-4 不许碰这条链 |
| 6. 26.2 强制 JLI | ✅ 已过（ADR-036） |

⇒ **B-4 做完也不会让 Gate 4 第 2 条变绿** —— 那一条的阻断在 sfpew。B-4 的价值是
「pojav 后端从『架构存在』变成『真的能启动』」，与 S8 是两笔账。
