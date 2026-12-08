# Pojav 快照：文件集与依赖基线

> 这是 Phase 3.2「先原样放入跑一次编译，把必须改才能编译的点列成清单」的**客观基线**。
> 数据不是估的：用 `git ls-tree` + `git show` 逐文件解析 `#import "…"` / `#include "…"`
> 得出，脚本见本文末。

快照：`fix/logging-pojav-renderer @ 1a6deae`（见 `README.md`）。

---

## 1. 两个分支的结构差异（先看清这件事，否则会按错误的心智模型搬）

| | `merge14-mainline`（基线） | `fix/logging-pojav-renderer`（Pojav 源） |
|---|---|---|
| 仓内文件总数 | 997 | 2618 |
| `Air2/Player/` | **33 个文件，扁平** | **128 个文件，分 7 个子目录** |
| `Air2/Player` 子目录 | 无 | `Context`(28) `Controls`(38) `GameUI`(10) `Input`(10) `Renderer`(30) `Support`(19) |
| 命名 | `A2*`（`A2LaunchSession` / `A2LaunchChain` / `A2RuntimeStrings`…） | `PL*` / `Pojav` 系（`JavaLauncher` / `SurfaceViewController` / `PLProfiles`…） |

**结论**：这不是「同一个 Player 层多几个文件」，而是**两套互不重叠的 Player 实现**。
merge14 的 33 个文件里没有一个与 Pojav 的 128 个同名。

所以：

- ❌ **不能整分支 checkout**（会覆盖掉自研链，3101 个文件差异里绝大多数与后端无关）；
- ❌ **不能按目录整块搬**（`Renderer/` 与 `Support/` 里混着自研与 Pojav 的代码）；
- ✅ **只能按「Pojav 后端闭环所需的最小文件集」搬**，逐个文件判断，判断记录进 `PATCHES.md`。

---

## 2. 核心文件集与体积（`Air2/Player/Context/` 28 个文件，≈ 14,500 行）

| 行数 | 文件 | 职责 |
|---:|---|---|
| 3826 | `SurfaceViewController.m` | surface + 输入 + 控件渲染的宿主（★最大单点★） |
| 3508 | `JavaLauncher.m` | Pojav 的启动算法（JLI_Launch + 账号/路径装配） |
| 2342 | `main_hook.m` | `main` 钩子（fishhook / mach 异常端口） |
| 2187 | `utils.m` | 路径、环境变量、字符串工具 |
| 1142 | `jni.h` | JNI 头（上游自带副本） |
| 653 | `utils.h` | 上述接口 |
| 623 | `PLPreferences.m` | 偏好读写（`PLPreferences` 单例） |
| 564 | `LauncherPreferences.m` | 启动器偏好 |
| 257 | `PLProfiles.m` | 账号档（`PLProfiles` 数据真相） |
| 202 | `PLTaskStages.h` | 启动阶段枚举 |
| 174 | `A2JITLauncher.m` | ★与自研 `A2JITEnabler` 重复★（见 §4） |
| 146 | `AmeLaunchProgress.m` | 启动进度 |
| 128 | `SurfaceViewController.h` | 上述接口 |
| 108 | `environ.h` | `A2SafeSetenv` 等（日志强化的关键修复） |
| 其余 14 个 | ≤ 90 行 | 小接口 / 分类 / 常量 |

---

## 3. 依赖缺口（＝「必须改才能编译」的第一批候选）

`Context/` 的 28 个文件里，对本地头的引用共命中 **22 个本簇与 merge14 都没有的头**。
每一个的来源都已定位（不存在「上游也缺」的情况，除 `fishhook.h`）：

| 缺失头 | 引用次数 | 上游位置 | 行数 | 归属判断 |
|---|---:|---|---:|---|
| `ios_uikit_bridge.h` | 3 | `Player/Support/` | 46 | ✅ **已搬头**（2026-12-08，B-3b 前置；`.m` 属 B-3c）。Surface 的 UIKit 桥 |
| `PLLogOutputView.h` | 3 | `Player/Support/` | 31 | ✅ **已搬头**（同上；`.m` 属 B-3c）。日志视图 |
| `A2JREManager.h` | 2 | `Core/Java/` | 105 | ⚠️ 本仓已有 `A2JavaRuntimeCatalog` —— **不搬，改接自研**（`A2-ADAPT[datasource]`） |
| `A2MemorySettings.h` | 1 | `Core/Version/` | 68 | ⚠️ 本仓已有 `A2LaunchMemory` —— **不搬，改接自研** |
| `A2GameLaunchCoordinator.h` | 1 | `Core/Version/` | 165 | ⚠️ 本仓已有 `A2LaunchSession` —— **不搬，改接自研** |
| `A2ControlLayout.h` | 1 | `Player/Controls/` | 402 | 必搬（控件布局） |
| `A2ControlRenderer.h` | 1 | `Player/Controls/` | 157 | 必搬 |
| `A2ControlEditorViewController.h` | 1 | `Player/Controls/` | 41 | 必搬（VC 嵌入 → `A2-ADAPT[vc-embed]`） |
| `A2DefaultControls.h` | 1 | `Player/Controls/` | 61 | 必搬 |
| `A2TouchTransport.h` | 1 | `Player/Controls/` | 95 | 必搬（输入出口 → 后续并入 `A2InputMap`） |
| `ControllerInput.h` / `GyroInput.h` / `KeyboardInput.h` | 各 1 | `Player/Input/` | 33/31/30 | 必搬 |
| `glfw_keycodes.h` | 1 | `Player/Input/` | 353 | 必搬（键码表，纯数据） |
| `TrackedTextField.h` | 1 | `Player/Input/` | 36 | 必搬 |
| `A2LaunchSplashView.h` | 1 | `Player/GameUI/` | 131 | 必搬（启动遮罩） |
| `A2GameMenuOverlay.h` | 1 | `Player/GameUI/` | 173 | 必搬（游戏内菜单） |
| `A2ResolutionManager.h` | 1 | `Player/GameUI/` | 99 | 必搬 |
| `LanPortDetector.h` | 1 | `Player/Support/` | 53 | 必搬（联机） |
| `ZinkConfig.h` | 1 | `Player/Renderer/` | 86 | ✅ **已搬（原样，含 `.m` 652 行）**（ADR-030）：它没有自有存储，输入全走 `getPrefObject`，输出只有 `setenv` ⇒ 不产生第二套真相 |
| `mach_excServer.h` | 1 | `Libraries/external/mach/` | 335 | 必搬（`main_hook` 的 mach 异常端口） |
| `fishhook.h` | 1 | ★上游也没有★ | — | 第三方库，需单独引入（`main_hook` 的 `main` 钩子依赖） |

**依赖闭合后的估计**：`Context`(28) + `Controls`(38) + `GameUI`(10) + `Input`(10)
+ `Support` 的 Pojav 部分 + `Renderer` 的 Pojav 部分 ≈ **130–135 个文件**。

这印证了计划里「Phase 3 要 1 周」而不是「搬三个文件」——
**它是搬一整个 Player 子系统**。

---

## 4. 适配面：不是「改 3500 行」，是「做 7 个壳 + 2 处删改」

先纠正一个很容易走偏的心智模型。直觉上「Pojav 依赖本仓没有的模型」意味着要去改
`JavaLauncher` 的 3500 行；实际统计下来不是这样 —— 外部依赖的引用**集中在少数几个
符号上，总数不到 100 处**：

| 符号 | `JavaLauncher.m` | `SurfaceViewController.m` | `utils.m` |
|---|---:|---:|---:|
| `PLProfiles` | 16 | 8 | — |
| `PLPreferences` / `LauncherPreferences` | 1 / 1 | 2 / 1 | 1 / 2 |
| `A2MemorySettings` | 7 | — | — |
| `AmeLaunchProgress` | 8 | 7 | — |
| `A2GameLaunchCoordinator` | — | 7 | — |
| `A2ControlLayout` / `A2ResolutionManager` / `A2GameMenuOverlay` | — | 7 / 7 / 4 | — |
| `ameInstallCrashCapture` | 4 | — | — |
| `gJvmUsedInProcess` | 7 | — | — |

因此搬运策略是**「保留接口，替换内脏」**，而不是「改调用方」：

| Pojav 侧 | 搬不搬 | 处理方式 | reason |
|---|---|---|---|
| `PLProfiles` | 🟡 **只搬头**（ADR-029） | 接口保留；实现改成 `PojavProfileProjection` 的壳。**不搬 `.m`**（它要 `A2JREManager`，而投影不需要认识 JRE 目录） | `datasource` |
| `PLPreferences` / `LauncherPreferences` | 🟡 **只搬头**（ADR-029） | 接口保留；实现改成 `A2Settings.objectValueForKey:` / `updateObjectValue:forKey:error:` 的壳。不搬 `.m`（省 1187 行，且避免为 `A2JREManager` 造只服务过渡的适配器） | `datasource` |
| `A2MemorySettings` | ❌ **不搬**（ADR-030） | ★名字陷阱★：本仓同名类是 `UI/Screens/Settings` 的**设置页构建器**（`+buildWithHost:`），与上游的内存档位模型同名不同物。改为隔离区新增 `PojavMemoryProjection`（纯函数）承接，**禁止** `#import "A2SettingsSections.h"` | `datasource` |
| `AmeLaunchProgress` | ✅ 搬 | 内部转调 C 层 `a2_progress_*`（本仓的等价设施） | `wiring` |
| `A2GameLaunchCoordinator` | ✅ 搬 | 内部转调 `A2LaunchSession` | `wiring` |
| `A2ControlLayout` / `A2ResolutionManager` / `A2GameMenuOverlay` | ✅ 搬 | Pojav 自己的 UI 层，无重合，直接搬 | — |
| `ameInstallCrashCapture`（4 处） | ❌ 删调用 | 崩溃捕获由 `A2CrashGuard` 唯一提供（O3） | `injection` |
| `gJvmUsedInProcess`（7 处） | ❌ 删标记 | 改调 `A2JvmHost.jvmAlreadyCreated`（O1，Phase 2 已备好） | `wiring` |
| `A2JITLauncher` | ❌ 删调用 | JIT 闸门由 `A2JITEnabler` 唯一提供（O3），源码保留 | `injection` |

> **为什么「保留接口换内脏」比「改调用方」好**：改调用方意味着动 3500 行里的 100 处，
> 每一处都要重新理解上下文；换内脏只动 6 个文件的内部实现，调用方一行不变 ——
> 而「调用方不变」正是「核心逻辑不动」这条约束的具体形态。
>
> 代价是这些壳会长期存在（它们看起来像多余的一层）。这是**有意的**：`PLProfiles`
> 这类名字在 Pojav 的 100 处调用里出现，删掉它就要改 100 处；留着它、让它是 40 行
> 适配器，是更小的债。等将来真要重写 Pojav 后端时，这些壳正好是切分点。

### 4.1 适配器的承接面：哪些能直接接，哪些要先补（2026-12-05 核对）

写了壳不等于壳里有东西。逐个数过本仓的承接 API 之后，缺口只有 3 处 ——
而且**都不在双后端范围内**，属于「Phase 3 开工时顺手补」的量级：

| 上游接口 | 本仓承接 | 状态 |
|---|---|---|
| `A2JvmHost` 的 `gJvmUsedInProcess` | `A2JvmHost.jvmAlreadyCreated` | ✅ 齐（Phase 2 已备） |
| `A2MemorySettings`（mode/ratio/manualMB/effectiveHeapMB/`jvmHeapArgument`） | `A2Settings.memoryMode` + `ramAllocationMB` + `A2LaunchMemory`（ceiling/xmx/gc） | ✅ 可拼，不用补 API |
| `AmeLaunchProgress`（8 个函数，含 fraction/key） | `a2_progress_enter/fail`（只有阶段，没有比例） | 🟡 适配器内自持 fraction，只在阶段切换时调到 C 层 |
| `PLProfiles`（`+current` / `selectedProfile` / `save`） | `A2AccountManager` + `A2Settings.currentAccountID` | ✅ **内脏已做**：`PojavProfileProjection`（纯函数，见 §4.2）。剩壳：`PLProfiles.m` 里只剩「读设置 → 调本类 → 取结果」三行 |
| `PLPreferences` / `LauncherPreferences`（`getObject:` / `setObject:value:`） | `A2Settings` 只有 bool/double/string | ✅ **已补（2026-12-08）**：`A2Settings.objectValueForKey:` + `updateObjectValue:forKey:error:`，先验后写；判据在 `A2SettingsValue`（纯函数，`tests/Backend/settings_value_tests.m`）。★不叫 `setObjectValue:`★：`set` 开头必须返回 void（lint 第 7 段），而这里要回「写没写进去」 |
| `A2GameLaunchCoordinator`（`shared` / `launching` / `currentTask` / `steps` / `launchVersion:`） | `A2LaunchSession`（只有 `startCurrentVersionWithCompletion:`） | 🟡 先只接 `launching` 与 `launchVersion:` 两处（Surface 里 7 处引用只用到这两类语义），`steps` 留空数组 |
| `ameInstallCrashCapture` | `A2CrashGuard` | ❌ 删调用（O3） |

**结论**：真正的缺口只有一个 `getObject:/setObject:value:`。它必须在 B-3 之前定方案，
否则 `PLPreferences.m` 一搬进来就会为了「先跑起来」而在隔离区里私自开一条 plist/JSON 路径 ——
那正是 O5 要防的「第二套偏好真相」。

**已在 2026-12-08 补上**（`A2Settings.objectValueForKey:` / `updateObjectValue:forKey:error:`）：

- 判据抽成纯函数 `A2SettingsValue.isJSONSafe:`，可单测（`settings_value_tests`，27 条断言）；
- **先验后写**：不安全的值根本不进 `_store`。原因不是洁癖 —— `saveStoreLocked` 是
  `dataWithJSONObject:` 失败就 `if (data)` 跳过写盘，所以**一个坏值会让整次保存静默丢失**，
  不只是那个键；
- 报错带**路径**（`v.profiles.0.icon`），因为「值不合法」没用，「哪一层不合法」才有用；
- 不叫 `setObjectValue:`：`set` 开头按约定返回 void，`lint_structure.sh` 第 7 段会拦，
  而这里必须回「有没有写进去」。

### 4.2 `PLProfiles` 的「内脏」已经先做完了（2026-12-08）

`PLProfiles.m` 只有 257 行，但被 100 处调用，且它**自己已经 import 了本仓的
`A2Settings.h` / `A2VersionManager.h`**（那个分支改过一半），只差 `A2JREManager.h`
（本仓叫 `A2JavaRuntimeCatalog`）和 `utils.h`（B-3）。所以原样搬要等 B-3。

真正**有分支**的只有「一个键的值从哪一层来」这段（`PLProfiles.m:67-131`）。
把它抽成纯函数之后，接线时 `PLProfiles.m` 只剩三行。

`PojavProfileProjection` 覆盖的键，全部来自**实际读取点**而不是"常用项"推测：

| 键 | 上游读取点 | 本类属性 |
|---|---|---|
| `lastVersionId` | `JavaLauncher.m:2575` / `:1691` / `:1846` | `launcherProfiles` |
| `renderer` | `:632` / `:1522` | `resolvedRenderer` |
| `javaArgs` | `:875` | `resolvedJavaArgs` |
| `javaVersion` | `:1506` | `resolvedJavaVersion` |
| `graphicsApi` | `:1747` | `resolvedGraphicsApi` |
| `lwjglVersion` | `:2578` | `lwjglVersion` |
| `serverIp` | `PLProfiles.m:236` | `launcherProfiles` |

顺带记下三件读代码读出来的事（都写进了单测）：

1. **`javaVersion` 的 JRE 反推是死代码。** `PLProfiles.m:80-88` 的 `valueDefaults`
   里写死 `@"javaVersion": @"0"`，且先于 `:105-118` 那段 JRE 反推执行 ——
   于是 profile 没写 javaVersion 时，JRE 版本**完全不参与决策**（`JavaLauncher.m:1506`
   拿到 0 就跳过钳制）。本类按意图实现（用目录结论）并**记 warning**，
   有测试钉住这个分歧。
2. **`lwjglVersion` 的 26.x 判定靠主版本号**（`ResolveLwjglVersion`@`:1083`），
   别名（`latest-release`）提不出主版本 ⇒ 落 333。本类把这条做成显式 warning。
3. **`gameDir` 默认 `"."`**（`PLProfiles.m:83`）在 iOS 上是只读 app 目录，存档会
   **静默**写失败。本类保留该默认但把 warning 写得很刺眼。

> 这三条都不会崩，只会「安静地不对」。它们是 Phase 4 里最值得先钉住的一类问题 ——
> 钉在纯函数上，一次 `run_backend_tests.py` 就能验，不需要设备。

---

## 5. 搬运批次（按「能否单独验证」排，不按依赖顺序排）

| 批次 | 内容 | 验证方式 |
|---|---|---|
| B-1 | `Support/` + `Input/` 的纯头文件与数据表（`glfw_keycodes.h`、`mach_excServer.h`、`ios_uikit_bridge.h`…） | 无依赖，`clang -fsyntax-only` 即可 |
| B-2 | `Input/`（`input_bridge_v3` 1870 + `GyroInput` 95） | 同上；**不含 `Controls/`** |
| ~~B-2~~ | ~~`Controls/` 38 文件约 8000 行~~ | ❌ **不搬**（ADR-028：控件只有主线一套） |
| B-3 | `JavaLauncher.m` + `utils.m` + `environ.*` | ★需真机★（Gate 2 的 1.12.2 跑到 main） |
| B-4 | `SurfaceViewController.*` + `GameUI/` | ★需真机★（首帧） |

**B-1 / B-2 可以在没有真机的情况下推进**（语法检查 + 单测），
`B-3` 之后必须有设备。这与 Gate 2 的顺序一致：先 B-1/B-2，再上真机验 B-3。

### 实际进度（2026-12-05）

| 文件 | 行数 | 批次 | 状态 |
|---|---:|---|---|
| `Context/PLTaskStage.h/.m` | 83 / 90 | B-1 | ✅ 已搬 |
| `Input/glfw_keycodes.h` | 353 | B-1 | ✅ 已搬 |
| `Support/ScreenUtils.h/.m` | 94 / 209 | B-1 | ✅ 已搬 |
| `Support/LanPortDetector.h/.m` | 53 / 69 | B-1 | ✅ 已搬 |
| `Support/McLanPortDetector.h/.m` | 94 / 305 | B-1 | ✅ 已搬（与上一条互补：这条从日志文本解析端口并轮询，那条只有手动端口） |
| `Context/environ.h` | 108 | B-3a | ✅ 已搬（`Contract/`）。ADR-027：整张全局表留隔离区，只有 JVM 句柄由 host 注入 |
| `Context/AmeLaunchProgress.h/.m` | 83 / 146 | B-3a | ✅ 已搬（`Contract/`）。自包含（只 import 自己的头），是隔离区第一个**真语法门**覆盖的文件 |
| `Context/utils.h/.m` | 653 / 2187 | B-3a | ✅ 已搬（`Contract/`）。路径/环境/字符串工具；闭包只需 `environ.h` + `jni.h` + `LauncherPreferences.h` |
| `Context/config.h` | 33 | B-3a | ✅ 已搬（`Contract/`）。纯宏定义 |
| `Context/LauncherPreferences.h` | 82 | B-3a | ✅ 已搬（**只要头**）。`.m` 依赖 `A2JREManager` / `UIKit+hook` → B-3b |
| `Context/PLPreferences.h` | 63 | B-3a | ✅ 已搬（**只要头**）。`.m` 同 B-3b；★头里的 `- (id)setObject:forKey:` 是返回值非 void 的 setter，`lint_objc` 已对隔离区做窄豁免（只这一条）★ |
| `Context/PLProfiles.h` | 52 | B-3a | ✅ 已搬（**只要头**）。`.m` 要 `A2JREManager` → B-3b 或改写成 `PojavProfileProjection` 的壳（见 §4.2） |
| `Support/ios_uikit_bridge.h` | 46 | B-3b | ✅ 已搬（**只要头**，2026-12-08）。`JavaLauncher.m` 的最后一个纯声明缺口；`.m` 要 `App/` → B-3c |
| `Support/PLLogOutputView.h` | 31 | B-3b | ✅ 已搬（**只要头**）。同上 |
| `Renderer/ZinkConfig.h/.m` | 86 / 652 | B-3b | ✅ 已搬（**原样，零改动**，ADR-030）。闭包 = `LauncherPreferences.h` + `PLProfiles.h` + `utils.h`（都在 `Contract/`）+ `UIKit`/`utsname` ⇒ 语法门可独立验证；**随包不启用**（只有渲染器选 zink 才调用） |
| `Context/JavaLauncher.h/.m` | 83 / 3526 | B-3b | ✅ 已搬（2026-12-08）。**只改 1 个 import + 4 行**：内存档位由 `PojavMemoryProjection` 承接（ADR-030）。★实测闭包★：`SurfaceViewController` 全走 `NSClassFromString`（不需 import、不触 R2）、`ameInstallCrashCapture` / `gJvmUsedInProcess` / `A2SetenvString` 都是文件内 `static`、`ThirdPartyAuthenticator` 在 `#if 0` 里 ⇒ 就绪度 R2 变 ✓ |
| ~~`Context/jni.h`~~ | ~~1142~~ | — | ❌ **不搬**：与仓内 `Natives/jni.h` **逐字相同**（已 diff 验证，1142 行零差异）。两份同名头并存 = 「今天能编、改天换个编译顺序就炸」；`check_pojav_quarantine.py` 的 include 已含 `Natives` |
| 其余约 82 个 | — | B-3b / B-3c | ⏳ 见 `docs/PHASE3-POJAV-WIRING.md` 的三批拆法 |
| ~~`Controls/` 38 个~~ | ~~约 8000~~ | — | ❌ **不搬**（ADR-028） |

**为什么一度停在 9 个文件**：B-1 里的 `ios_uikit_bridge` / `PLLogOutputView` / `TrackedTextField` /
`A2LaunchSplashView` 都只是**头**（syntax 门只查 .m，只搬头等于没有验证）；而它们的 .m
全部依赖 `SurfaceViewController` + `utils` + `LauncherPreferences`，正是下一段要解的链。

**2026-12-08 更新**：前两个头已随 B-3b 搬入（它们是 `JavaLauncher.m` 的最后两个纯声明缺口，
不搬就编不过）；`TrackedTextField` / `A2LaunchSplashView` 仍不动，因为它们只被 `SurfaceViewController` 用，属 B-3c。

**B-2 原来卡的那个「结构性障碍」已经被 ADR-028 消解**（2026-12-05 实测 + 裁决）：

`Controls/` 38 个文件对簇外只有 4 个头，其中 `A2ThemeManager`(10 处) / `A2Metrics`(2) /
`A2Toast`(2) 都在 `Air2/UI/` 下，而 R2 明令隔离区不得 import UI 层（按 basename 判，
即使隔离区里有同名副本也算违规）。当时摆了两条路：把外观常量下沉到 `Core/`，或给 R2
开「纯数据头」豁免表。

**两条都不用走**——因为控件根本不进隔离区。ADR-028 的实际依据是：主线本来就有完整的
一套控件系统（`A2GameControlsView` 1957 + `A2ControlLayoutIO` + 编辑器 819），
§15-2 假设的「主线没有可复用控件」不成立。既然只有一套控件，就不存在「后端反向依赖
UI 生命周期」的问题，R2 不用开口子。

于是 B-2 收缩为 `Input/` 下的两个真·后端私有件：

| 文件 | 行数 | 为什么还搬 |
|---|---:|---|
| `Input/input_bridge_v3.m` | 1870 | Pojav 的输入桥，直投 `CallbackBridge_nativeSend*`；属后端私有出口 |
| `Input/GyroInput.m` | 95 | ★主线没有陀螺仪★（`Natives/Input/` 下 0 处 `CMMotionManager`） |

`Input/` 下另外三个**不搬**：`ControllerInput.m`(269) 已由主线的 `A2GamepadBinding` +
`A2GamepadMath` 取代（且原实现有未初始化 `keycode` 的 bug）；`KeyboardInput.m`(195) 的
HID→GLFW 表在 `a2_glfw_input.m` 里已有；`TrackedTextField.m`(273) 是 UI 输入框。

在动 `input_bridge_v3` 之前先定 `environ` 的接法（**ADR-027**，2026-12-05 已接受）。
`environ.h` 不是普通头，是 30+ 项全局变量（含 `runtimeJavaVMPtr`），
按 ADR-027 整张表留在隔离区、只有 JVM 句柄从 `A2JvmHost` 注入 ——
这条定了，B-3 才能原样搬 `JavaLauncher` / `utils`，否则会边搬边改 30 处引用。

---

## 6. 复现本文数据

```bash
# 两分支文件集差异
git ls-tree -r --name-only origin/fix/logging-pojav-renderer > /tmp/log.txt
git ls-tree -r --name-only origin/merge14-mainline          > /tmp/m14.txt
comm -23 <(sort /tmp/log.txt) <(sort /tmp/m14.txt) | wc -l

# 依赖缺口（解 import 后与两边头文件集比对）
#   见本轮分析脚本；判据：basename 既不在 Context 自己的头里，也不在 merge14 的任何 .h 里
```

★注意★ 这份基线会随快照更新而失效。若将来换 pin，必须重跑并把新表格
覆盖到本文，不要「在旧表上打补丁」—— 那种文档三个月后就没人敢信了。
