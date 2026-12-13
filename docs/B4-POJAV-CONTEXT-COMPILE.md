# B-4：让 Pojav 的 Context 层进编译（Phase 2 的真正前置）

> **状态（2026-12-13）**：B-4.1–4.6 已完成，CI 全绿（`34120b0` / run `49046216029`，
> 产物 `Air2-IPA` 214.8 MB）。`JavaLauncher.m` 已在 App 里，但**没有调用点**
> （B-4.7 未做）⇒ 对用户行为零影响。真机只需验「没弄坏」，见 RUNBOOK §10.1。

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

★2026-12-13 扩到 8 个★：链接期还要三个「实现」——`Contract/utils.m`（`localize` 等 22 处）、
`Contract/AmeLaunchProgress.m`（阶段上报）、`Renderer/ZinkConfig.m`（渲染器环境注入）。
判据是链接错误里的 undefined symbol，不是「看着相关」。

### 3.0 当前白名单（9 个，2026-12-13）

| 文件 | 为什么必须进 |
|---|---|
| `Context/JavaLauncher.m` | 跑 MC 的启动器本体 |
| `Contract/LauncherPreferences.m` | 新写壳（偏好 5 函数 + JRE 选择 + entitlements） |
| `Contract/PLProfiles.m` | 新写壳（读 `launcher_profiles.json`） |
| `Support/PLLogOutputView.m` | 新写桩（只 `handleExitCode:`） |
| `Support/ios_uikit_bridge.m` | 新写桩（3 个符号） |
| `Contract/utils.m` | `localize()` 等 22 处调用（2187 行，依赖只有系统头 + `jni.h` + 偏好壳） |
| `Contract/AmeLaunchProgress.m` | 启动阶段上报（`AmeLaunchProgressSetStage`） |
| `Renderer/ZinkConfig.m` | 渲染器环境 getter（JavaLauncher 调它） |
| `PojavMemoryProjection.m` | 内存档位（ADR-030 的投影，不是上游 `A2MemorySettings`） |

★头搜索路径也要放行隔离区根目录★：`PojavMemoryProjection.h` / `PojavProfileProjection.h`
不在任何子目录 —— 2026-12-13 的编译错 `'PojavMemoryProjection.h' file not found` 就是漏了这条。

---

## 3.1 已知的两处编译错（2026-12-13，已修）

| 错误 | 根因 | 修法 |
|---|---|---|
| `'A2Settings.h' file not found`（语法门） | 语法门与主 target 是两套 include 路径 | `check_pojav_quarantine.py` 补 `Core/Settings`、`Core/Version`、`Player/Jvm`、`Core/Backend` |
| `unknown type name 'SecTaskRef'`（语法门） | `SecTask.h` 是 Security.framework 的 **SPI**，公开 SDK 没有 | 手写原型（`Air1/Natives/utils.m:24-25` 口径，`void *` 参数）；后来发现 `utils.m` 已有实现 ⇒ 直接删壳版 |
| `'PojavProfileProjection.h' file not found`（编译） | `PLProfiles.m` 只读盘、从不调投影，import 多余且该头没进工程 | 删 import |
| `'PojavMemoryProjection.h' file not found`（编译） | 投影头在隔离区**根目录**，include 路径只加了四个子目录 | `POJAV_INCLUDE_DIRS` 补根目录 + 白名单加 `PojavMemoryProjection.m` |
| `undefined symbol: _init_bypassDyldLibValidation / _ame_dyldBypassRequested / _installZinkStrideFix / _debugLogEnabled` | 这四个只在**越狱版**存在（dyld 绕过、Zink stride、越狱日志开关） | 新建 `PojavLegacyCompat.m` 做桩（文件头列了「符号 × 为什么沙盒不能做」） |
| `duplicate symbol _DeviceHasTXM` | `utils.m` 与 `Natives/Support/A2JITEnvironment.m` 各一份；后者必须保持全局名（libjvm 用 `dlsym` 找） | 隔离区那份改名 `a2PojavDeviceHasTXM` + `static`（它更准，不能删） |
| `duplicate symbol _getEntitlementValue` | `utils.m` 已有老线实现，壳里又写了一份 | 删壳版 |

> **这轮 CI 迭代了 5 次**（72b1ff1 → 34120b0）。每一轮只修「日志里点名的那几个符号」，
> 不预判、不顺手 —— 因为链接错误的因果链是精确的，猜出来的修改只会把错误往后推。

---

## 4. 顺序（每步一个提交，每步都能单独回滚）

| 步 | 做什么 | 状态（2026-12-13） | 判据 |
|---|---|---|---|
| B-4.1 | 写 `LauncherPreferences.m`（5 个函数） | ✅ | 语法门过（修了 SecTask SPI 原型） |
| B-4.2 | 写 `PLProfiles.m`（读盘壳） | ✅ | 语法门过（删掉多余的投影 import） |
| B-4.3 | 写两个桩（`PLLogOutputView` / `ios_uikit_bridge`） | ✅ | 只补被调面，3 个符号 |
| B-4.4 | `gen_xcodeproj.py` 白名单 + 重生成工程 | ✅ | `pbxproj` 里 `JavaLauncher` 命中 6；`verify_pbxproj.py` 绿 |
| B-4.5 | 推 CI，修编译/链接错 | ✅ **2026-12-13 绿**（`34120b0` / run `49046216029`） | 5 轮迭代，错误与修法见 §3.1 |
| B-4.6 | 记账：`[A2JvmHost markExternalJvmCreated]`（**不换启动通道**） | ✅ | 单测第 12 组（外部记账 + 二次启动被拦） |
| B-4.7 | 协调方 + 接线 | ✅ **离线完成**：binder（15 条单测）+ coordinator + `A2LaunchSession` 分流（armed 且决策=pojav 才走） | 只能真机验（见 RUNBOOK §10.2 S11） |
| B-4.8 | 真机 T4：日志 `[POJAV-BACKEND] launch … outcome=0` | ⬜ | **预计黑屏**（surface 未接，见 S7） |

### 4.1 接线做了什么，为什么这样切

**接线点**：`A2LaunchSession.startCurrentVersionWithCompletion:` 里 `[A2-JRE] chosen` 之后 ——
这是全流程第一次同时拿到「版本 + gameDir + javaHome」（决策要这三样）。

**三道闸门，缺一不可**：

| # | 闸门 | 关掉时的行为 |
|---|---|---|
| 1 | `A2PojavBackendDiagnostics.isEnabled`（默认关） | 连 `[A2-BACKEND]` 判据行都不出现 —— 日志与接线前逐字相同 |
| 2 | `A2BackendPolicy` 决策 = pojav | 打一行「开关=开但本次决策≠pojav ⇒ 继续走自研链」，原样往下 |
| 3 | `A2PojavSessionBinder` 预检（环境 + profile 可写） | 拒绝启动并给出具体原因，不吞成「黑屏」 |

**为什么先判开关、再算决策**：决策是纯函数但会打判据行；关着的时候多一行
「用户没开也会看到」的分流记录，会让人以为开关没生效。

**为什么不放在 UI 层**：UI 只有版本停靠点，没有 gameDir / javaHome，
在那里分流等于把两套路径解析各写一遍。

**R4 合规**：`A2BackendIDPojav` 只许策略层/适配层出现，所以本层不比较字符串，
改问 `[A2BackendPolicy decisionIsPojav:]` 一个是非题。

### 4.2 为什么协调方调 `launchJVM` 而不是门面（临时取舍，已记进头文件）

门面 `A2PojavBackend` 要的是「已经拼好的 classpath / jvmArguments」，而那套拼装
（60+ 条 `-D`、caciocavallo 的 bootclasspath、LWJGL 目录通配）就长在 `JavaLauncher.m` 里：

- 复制进门面 ⇒ 第二套真相，O5 明令禁止；
- 把 `JavaLauncher` 拆成「只拼 argv」+「只建 VM」⇒ 重构 3500 行，且没有判据。

⇒ T4 阶段原样调用被真机验证过的 `launchJVM`，门面统一留给 Phase 2 收尾。
这条只在 `A2BackendPolicy` 选中 pojav 且开关 armed 时才走。

### 4.3 surface 的最小接入面（2026-12-13 实测，结论：不用搬 3733 行）

把上游 `SurfaceViewController.m`（Air1 3733 行 / Air2 历史同版）的依赖逐个对过之后：

**JavaLauncher 对 surface 的硬需求只有一处**（`JavaLauncher.m:2041-2045`）：

```objc
id surfaceView = [(Class)NSClassFromString(@"SurfaceViewController") surface];
PUSH_MARGV_FORMAT(@"-Dmetallum.ios.view.pointer=%p", surfaceView);
```

找不到就 `Warning: +[SurfaceViewController surface] returned nil`，Metallum 自己兜底。
⇒ 只需要一个**类名是 `SurfaceViewController`、有 `+surface` 返回 UIView** 的东西。

**不需要搬的东西**（原文件 26 个 import 里）：

| 依赖 | 处理 |
|---|---|
| `egl_bridge` | 不需要 —— EGL 由本仓 `a2_gl_bridge` 提供（`JavaLauncher.m:1635` 已写明） |
| `customcontrols/*`（4 个）、`TouchControllerBridge` | 不搬（ADR-028：控件只留 `A2GameControlsView`） |
| `ControllerInput` / `GyroInput` / `KeyboardInput` | 属 S7 输入那批，与「能不能起」无关 |
| `BaseAuthenticator` / `MinecraftResourceUtils` / `MultiplayerManager` / `GameMenuOverlayView` / `BackgroundManager` | 业务层，Air2 已用 `A2*` 重写 |
| `GameSurfaceView` | 只有 31 行（空 UIView 子类），搬 |

**最小方案**（下一轮，约 100 行）：

1. 隔离区写 `SurfaceViewController`：只有一个 `+surface`，内部调注入的 provider：
   ```c
   typedef UIView *(*A2PojavSurfaceProvider)(void);
   void A2PojavSurfaceSetProvider(A2PojavSurfaceProvider provider);
   ```
2. App 层装配时注入「返回游戏宿主视图」的实现（`a2_gl_bridge` 绑的那个 view）。
3. `A2LaunchSession` 的 pojav 分流点：先建视图（复用现有段）→ 调 coordinator。

⇒ **surface 的缺口不是 3733 行，是「一个视图 + 一个注入点 + 一处分流」**。

★2026-12-13 后续更正★：进一步查 `Natives/Input/a2_glfw_window.m` 后发现**连这个壳也不用写** ——
本仓用 `System.setProperty("metallum.ios.view.pointer")` 在建窗后发布视图地址，
完全绕过 `+[SurfaceViewController surface]`。详见 §4.4。

### 4.4 「理论上能出画面」的四环核对（2026-12-13）

把 pojav 链从「JVM 起来」到「画面出现」拆成四环，逐环找证据：

| # | 环 | 本仓怎么满足 | 证据 |
|---|---|---|---|
| 1 | MC 的 `glfwCreateWindow` 走自研 GLFW | classpath 里有 `air2-ownglfw.jar`（白名单/A2LaunchRunner 都保证） | `a2_glfw_window_create` 被调用 → 日志 `[A2-GLFW] 建窗 1/6…5/6` |
| 2 | 建窗产出带 CAMetalLayer 的宿主视图 | `A2GameHostView` 的 `+layerClass` 就是 CAMetalLayer；建窗时挂到 keyWindow 并整屏呈现 | `[A2-HOST] 宿主视图就绪` / `[A2-GLFW] 建窗 4c/6` |
| 3 | Metallum 能拿到那个视图的地址 | `a2_publish_ios_view_pointer` 用 JNI `System.setProperty("metallum.ios.view.pointer", "0x…")` 发布；**不依赖 `+[SurfaceViewController surface]`** | ★`[A2-METAL] 已发布 UIView 地址 0x…（scale=…）给 metallum`★（26.2 真机日志里已有） |
| 4 | 渲染器把 GL 画到这个视图 | 渲染器 dylib 由 LWJGL 按 `-Dorg.lwjgl.opengl.libname` 加载，从上面的系统属性取 surface | **闭源 dylib 内部，本仓无法静态证明** |

**关键结论（省掉 3733 行的部分）**：

- 环 3 已经**完全绕过** `SurfaceViewController` —— 本仓用 `System.setProperty` 后置发布，
  所以 `JavaLauncher` 找不到那个类时打一行 Warning 就够，**不需要写 surface 壳**。
- 发布时机在建窗之后、Metallum 创建 backend 之前（26.2 日志顺序可证）⇒ 时序成立。
- 环 4 是唯一没有静态证据的一环：`libmobileglues.dylib` / `libmetallum.dylib` 是闭源产物，
  「它读哪个属性、什么时候读」只能由真机结果回答。

⇒ **「理论上能出画面」成立到环 3**；环 4 只能真机验。若黑屏，第一件事看
`[A2-METAL] 已发布` 有没有：有 ⇒ 断在环 4（渲染器）；没有 ⇒ 断在环 1/2（建窗没走到）。

### 4.5 早期判断（保留）

B-4.6 落地时发现一件改变结论的事：`JavaLauncher` **必须保留自己的 `pJLI_Launch`** ——
上游靠 `-XstartOnFirstThread` 在主线程建 VM，而 native 的二段式通道
（`a2_jli_launch.m:318`）会把这个标志过滤掉。那是 self 链的形状，对 Pojav 是反的
（ADR-036 已记）。所以 B-4.6 只借 host 的「进程内只建一次」记账，不换启动通道。

⇒ B-4.7 不是「改一行调用」，而是要**在 `A2LaunchSession` 之外另起一条启动编排**
（JavaLauncher 走完自己的 6 步准备 → 建 VM → 等首帧），并且这条编排的结果
**没有 surface 可验**（必然黑屏）。它属于「必须真机 + 必须 S7 同批」的工作，
不宜在离线阶段盲写。

**判断（2026-12-13 修订）**：原来写「B-4.1–4.6 是离线终点」—— 事后看并不对：
4.7 的**部件**仍然可离线验证（`A2PojavSessionBinder` 有 15 条单测，环境字典与写盘都能断言），
不可验证的只是「接线」和「有画面」。所以终点不是「4.6」，而是「部件做完、接线留给真机」。

> B-4.8 之前的所有步骤都是**离线可验证**的，不需要设备。

---

### 4.6 真机时间线（2026-12-13，逐关记录）

| 时刻 | 包 | 走到哪 | 断在哪 | 根因 / 修法 |
|---|---|---|---|---|
| 12:08 | `4bad52b` 之前 | 分流 → 协调方 → `launchJVM` 返回 1 | CP-GUARD：`该包没有正确打包（libs/ 未注入）` | 布局名不一致：上游要 `<App>/libs/launcher.jar`，产物在 `Java/air2-pojav-core.jar` ⇒ 打包时复制一份（`4bad52b`） |
| 14:13 | `4bad52b` | `launchJVM` 进到 JIT 闸门 | `[POJAV-DIALOG] legacy script has been removed` ⇒ `rc=1` | brk #0x69 的语义在两条链上不同（自研链下发脚本后返回的是**建好的地址**，不是哨兵）⇒ `A2_JIT_PREARMED` 标记（`853b29e`） |
| 15:29 | `853b29e` | libjli 已加载、`apple_main` 已跑 | `NSInternalInconsistencyException: There can only be one UIApplication instance` | libjli 会 `dlsym(main)` 回调宿主 main，而本仓 main 是 `UIApplicationMain` ⇒ 改走 native 二段式（`e6fc34e`）。★`-XstartOnFirstThread` 不是原因★（`800a971` 去掉后照样崩） |
| 18:51 | `e6fc34e` | JVM 建起、`net.kdt.pojavlaunch.PojavLauncher.main` 在跑 | `NoSuchFileException: 26.2`（`UIKit.callback_..._launchJarFile`） | `launchTarget` 传的是 NSString ⇒ `JavaLauncher` 落进 `execute_jar` 分支 ⇒ argv 变 `-jar 26.2`。★判定看**类型**，与目录内容无关★ ⇒ 传 `@{@"id": …}`（`a85d012`） |

| 21:21 | `761ecd9` | **Java 侧 `launchMinecraft` 真执行了**（`programArgs=3`、`target=dict`、`VER-ISOLATE-PCL gameDir=…/minecraft`） | `NoClassDefFoundError: com/google/gson/GsonBuilder`（`Tools.<clinit>:59`） | `JavaLauncher` 的 classpath 只认 `<App>/libs/*.jar`，而 gson 一直在 `JavaApp/libs/others/`（只用于编译）⇒ 打包补 `libs/` + 包内自证（`5bd1b90`） |
| 21:21 同轮 | `761ecd9` | 同上 | `[JavaLauncher] RENDERER is set to (null)` ⇒ `[MetallumAgent] non-Metal renderer … render patches disabled` | `PojavProfileProjection` 只把旧 profile 的 `_profileValues` 写盘，设置层的 renderer 只参与解析 ⇒ 补写 `renderer` + binder 写盘后 `PLProfiles updateCurrent`（`5bd1b90`） |
| 待验 | `e469884` | — | — | 预判并提前修：`POJAV_HOME` 改指 `Documents`（账号目录）+ `MinecraftAccount` 的 `AmethystAccountJNI` 加载兜底（`e469884`） |

**这一串说明「入口」这条线已经通了**：JLI 加载、二段式、建 VM、Java main 全部成立。
后面每一步都在 Java 侧（版本解析 → 参数拼装 → MC 启动），与后端/入口无关。

★两次 CI 红都被误判成「代码错」，实际是**语法门 include 路径缺项**★
（`a2_launch.h` 在 `Natives/Context`，主 target 早就含它，语法门没含），
而且脚本只打 stderr 头 12 行，clang 把警告排在最前 ⇒ 真正的 error 看不见。
已在 `f40a1f8` 修：补路径 + 诊断改为「有 error 只打 error」。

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
