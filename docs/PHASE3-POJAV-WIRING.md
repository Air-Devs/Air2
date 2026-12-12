# Pojav 后端接线操作单（B-3 起）

> 这份文档回答一个问题：**设备回来之后，按什么顺序把 Pojav 后端真正接起来，每一步怎么判断"对"**。
> 它不是设计文档（设计见 `docs/DECISIONS.md` ADR-026/027/028 与
> `/workspace/Air2-双后端与统一输入系统-设计与实施计划.md`），是**操作单**。
>
> 当前状态：`python3 scripts/check_wiring_readiness.py` = **4 / 4**（2026-12-08）。
> 五步全部做完 —— 剩下的全是**必须真机**的（见 §11 Gate 4 的表）。
> 门面虽然接了线，但**默认关**（`setEnablementProvider:nil`），生产行为与接线前一致。

---

## 0. 先跑这两条

```bash
python3 scripts/check_wiring_readiness.py     # 现在到哪一步（读代码事实，不信文档）
bash scripts/lint_structure.sh                # 基线没坏
```

判据只看代码：`ops.forceEntry` 是否还是 `NULL`、隔离区有没有 `JavaLauncher.m`、
`air2-pojav-core.jar` 有没有被构建脚本引用、`A2PojavBackend` 是否已经接线。
改完一步就跑一次，不要把四项一起做完再验 —— 那样出错时不知道是哪一步。

---

## 1. 为什么必须按这个顺序

| 步骤 | 不按顺序做的后果 |
|---|---|
| S1 搬 B-3 文件集 → S2 定 `environ` 接法 | 先搬再定：30+ 处全局引用要边搬边改，改到第 20 处已经不知道基线长什么样 |
| S2 → S3 壳转调 | 先做壳：`PLPreferences` 会为了"先跑起来"在隔离区私开 plist/JSON 路径（O5 禁止的第二套真相） |
| S4 强制入口 → S5 门面接线 | 先接线：`A2JvmHost` 会以 `EntryUnsupported` 失败（这是**故意**的，见下） |
| S6 jar 进包 → S5 | 先接线：classpath 里没有 `air2-pojav-core.jar`，启动到主类就 `NoClassDefFoundError` |

---

## 2. S1：搬 B-3 文件集 —— **分三批，因为闭包不闭合**

来源 `origin/fix/logging-pojav-renderer`。下表是**解 `#import` 实测**得出的，
不是按目录猜的（第一版按目录猜，写成"一次搬 18 个文件"，实际搬不动 —— 见 B-3c）。

| 批次 | 文件 | 行数 | 依赖缺口 → 处理 |
|---|---|---:|---|
| ~~`Context/jni.h`~~ | ~~1142~~ | ❌ **不搬**：与 `Natives/jni.h` **逐字相同**（diff 验证零差异）。同名头两份是「今天能编、改天换编译顺序就炸」；门禁的 include 已含 `Natives` |
| **a** | `Context/environ.h` | 108 | ✅ **已搬**（`Contract/`）。只依赖 `jni.h`；**定义**散在 `utils.m` / `JavaLauncher.m`，见 S2 |
| **a** | `Context/AmeLaunchProgress.h/.m` | 83/146 | ✅ **已搬**（`Contract/`）。自包含，是隔离区语法门覆盖的第一个 B-3 文件 |
| **a** | `Context/utils.h/.m` | 653/2187 | ✅ **已搬**。闭包 = `environ.h` + `jni.h` + `LauncherPreferences.h`（都已在 `Contract/` / `Natives/`） |
| **a** | `Context/PLProfiles.h` | 52 | ✅ **已搬（只要头）** |
| **b** | `Context/PLProfiles.m` | 257 | `A2JREManager.h` 本仓没有 → 建议**不搬**，改写成 `PojavProfileProjection` 的壳（§4 的 S3），否则要接 `A2JavaRuntimeCatalog` 再造一层 |
| **a** | `Context/PLPreferences.h` | 63 | ✅ **已搬（只要头）**。★`- (id)setObject:forKey:` 是返回值非 void 的 setter，`lint_objc` 对隔离区做了窄豁免（只这一条）★ |
| **b** | `Context/PLPreferences.m` | 623 | `config.h`（已搬）+ `UIKit+hook.h`（`Natives/Support`，R2 允许）+ `A2JREManager` 无关 → 可搬 |
| **a** | `Context/LauncherPreferences.h` | 82 | ✅ **已搬（只要头）** |
| **b** | `Context/LauncherPreferences.m` | 564 | `A2JREManager.h` → 同 `PLProfiles.m` 的处理 |
| **a** | `Support/ios_uikit_bridge.h` | 46 | ✅ **已搬（只要头，2026-12-08）**：`JavaLauncher.m` 依赖它；`.m` 属 B-3c |
| **a** | `Support/PLLogOutputView.h` | 31 | ✅ **已搬（只要头，2026-12-08）** |
| **b** | `Renderer/ZinkConfig.h/.m` | 86/652 | ✅ **已搬（原样，零改动，ADR-030）**：无自有存储，输入全走 `getPrefObject`、输出只有 `setenv` ⇒ 随包不启用 |
| **b** | `Context/JavaLauncher.h/.m` | 83/3508 | ✅ **已搬（2026-12-08）**：只改 1 个 import + 4 行（内存档位 → `PojavMemoryProjection`）；其余依赖都是文件内 `static` 或 `NSClassFromString`（见下方「实测闭包」） |
| **c** | `Support/ios_uikit_bridge.m` | 345 | import `SurfaceViewController.h` **和** `A2RootViewController.h`（`Air2/App/` ⇒ ★R2 直接违规★）⇒ 必须改接，不能原样搬 |
| **c** | `Support/PLLogOutputView.m` | 269 | import `SurfaceViewController.h` + `PLCrashView.h` |

**结论**：

- **B-3a 可以现在就做**（不需要设备、不需要 `SurfaceViewController`）：搬完后
  `python3 scripts/check_pojav_quarantine.py` 必须在 macOS runner 上**真的**跑过语法门
  （本机 Linux 会打印"跳过"，那不是绿）；
- **B-3b 要先定适配方案**（`ZinkConfig` 原样搬 / `A2MemorySettings` → `PojavMemoryProjection`），
  否则 `JavaLauncher.m` 一进来就编不过 —— 而它 3508 行，不建议边搬边改。方案已定：**ADR-030**；
- **B-3c 与 S7 同批**；`ios_uikit_bridge.m` 的 `A2RootViewController` 引用必须改成
  协议注入（隔离区不得 import `App/`），否则 `verify_backend_boundary.py` R2 会红。

> **B-3b 实测闭包（2026-12-08，`git show …JavaLauncher.m | grep`）** —— 比上表更轻：
> 3508 行里对簇外的引用只有**一处**真依赖，其余都是文件内自足或字符串反射：
>
> | 符号 | 出现 | 形态 | 结论 |
> |---|---:|---|---|
> | `A2MemorySettings` | 7 | `#import` + 4 处调用（`:1871/1877/1878/1879`，同一函数内） | ★唯一真缺口★ ⇒ ADR-030 的 `PojavMemoryProjection` |
> | `ZinkConfig` | 7 | 已在隔离区（原样搬） | ✅ 闭包自洽 |
> | `SurfaceViewController` | 5 | 全部是 `NSClassFromString(@"SurfaceViewController")` + 注释（`:2011`） | ✅ **不需要 import** ⇒ 不触碰 R2 |
> | `ameInstallCrashCapture` | 4 | 文件内 `static` 定义（`:297`） | ✅ 能编；O3（崩溃捕获只留 `A2CrashGuard`）属接线期的事 |
> | `gJvmUsedInProcess` | 7 | 文件内 `static` 变量（`:928`，getter `:931`） | ✅ 能编；O1 的「谁是 JVM 唯一真相」要在 S5 之前改成问 `A2JvmHost` |
> | `A2GameLaunchCoordinator` / `A2JITLauncher` | 0 / 0 | 不出现 | SOURCES.md §4 的计数是**整份快照**的，不是这个文件的 |
>
> ⇒ 搬运动作只有：加 `#import "PojavMemoryProjection.h"`、删 `#import "A2MemorySettings.h"`、
> 改那 4 行。**探针来源是唯一需要设计的地方**（`A2LaunchRunner +currentMemoryProbe` 在 Bridge 层，
> 隔离区不该反向依赖它 ⇒ 由门面在 S5 时经参数注入，B-3b 只留一个明确的注入点）。

> ★不要搬 `Controls/`（38 个文件）★：ADR-028 已裁决控件只留主线一套。
> `Input/input_bridge_v3.m` 与 `GyroInput.m` 同样 import `SurfaceViewController.h`，
> 属于 S7 那一批。

## 3. S2：`environ` 的接法（ADR-027）

`environ.h` 里 30+ 项全局变量**整张表留在隔离区**，只有 JVM 句柄由 `A2JvmHost` 注入：

- 允许：`runtimeJavaVMPtr` / `runtimeJNIEnvPtr` 由 host 在启动成功后写入一次；
- 禁止：Pojav 侧任何地方自己 `AttachCurrentThread` 再写这两个全局（会产生第二份
  "当前 JVM 是谁"的真相，而 `JNIEnv` 是线程私有的，拿错线程是偶发崩溃）；
- 判据：`grep -rn "AttachCurrentThread" Air2/Player/Backends/Pojav/` 只应命中
  host 注入那一处。

**验证锚点**：启动后日志里 `[ENVIRON] jvm=0x… env=0x… thread=<主线程 id>` 只有一行。

---

## 4. S3：两个壳转调（不写第二套真相）

决策见 **ADR-029**：`PLProfiles.m` / `PLPreferences.m` / `LauncherPreferences.m` **不搬**
（它们要 `A2JREManager.h`，本仓没有；而壳不需要认识 JRE 目录）。搬的只有三个头。

| 壳 | 转调到 | 现状 |
|---|---|---|
| `PLProfiles` | `PojavProfileProjection`（已落地，9 组 89 条断言） | 壳内只剩：读本仓设置 → 调投影 → 取 `launcherProfiles` / `resolved*` |
| `PLPreferences` | `A2Settings.objectValueForKey:` / `updateObjectValue:forKey:error:`（已落地） | 壳内只剩转发；**不允许**自己开 plist/JSON 文件 |

**判据**：`grep -rn "writeToFile\|NSUserDefaults" Air2/Player/Backends/Pojav/` 命中数不得增加。
`PLPreferences` 一旦自己写盘，"改了设置下次又变回去"就会以另一种形式回来。

---

## 5. S4：强制入口（`ops.forceEntry`）—— ✅ 已完成（2026-12-08）

> 结论先写：R1 已 ✓（当时是 **2 / 4**，现在整条链已 4 / 4）。
> `A2JvmHostNative.install` 里现在是 `ops.forceEntry = a2_host_force_entry_bridge;`，
> 它转调 `a2_launch_jvm_with_argv_entry(...)`（native 新增的按次入口）。

原先 `ops.forceEntry = NULL` 时，任何 `entryPolicy != Auto` 的请求都会被 host 明确拒绝
（`A2JvmHostErrorEntryUnsupported`）—— 那是**故意的 fail closed**：宁可起不来，也不要
静默从 JLI 退化成 JNI。

### 5.0 落地后的真值表（★读这张表，不要读代码猜★）

| `entryPolicy` | 偏好键 `A2ForceJNIPath` | JRE | 实际入口 | 依据 |
|---|---|---|---|---|
| `Auto`(0) | 未置 | java-8 | **JLI** | `!java8` = NO |
| `Auto`(0) | 未置 | 17/21/25 | **JNI** | `!java8` = YES |
| `Auto`(0) | `=YES` / `=NO` | 任意 | 从偏好键 | 诊断覆盖 |
| `JLI`(1) | **被忽略** | 任意 | **JLI**；JLI 不可用 ⇒ **失败 `-15`** | 按次覆盖 + 不回退 |
| `JNI`(2) | **被忽略** | 任意 | **JNI** | 按次覆盖 |
| 其它整数 | — | — | **失败 `-16`**，不建 VM | 不兜成 Auto |

三条「不许」——每一条都对应一个**不报错**的失败模式：

1. **不许把未知策略兜成 Auto**（`-16`）：参数传错却照跑，崩在很久之后；
2. **不许在要求 JLI 时回退 JNI**（`-15`）：Pojav 要的是 JLI 的建 VM 语义，
   换 JNI 照样能建、能跑一阵，然后崩在很远的地方；
3. **不许让偏好键参与强制路径**：否则「上一次 Pojav 启动设的全局偏好」会决定
   「这一次 self 的入口」—— 进程级残留，正是按次入口要消灭的东西。

**验证锚点**：日志里 `[RT-ENTRY] 按次指定入口=jli ⇒ 覆盖偏好键 A2ForceJNIPath（java8=0）`；
`Auto` 路径仍打原来的 `[RT-P1] 入口=JLI（java8=…）`，一个字没变。

**结构性保证（脚本，不是注释）**：

- `A2JvmHostNative.m` 里三条 `_Static_assert` 钉住 `A2JvmEntryPolicy{0,1,2}` ↔
  `A2LaunchEntry{0,1,2}` 逐值对齐（桥接层只做 `(int)` 透传，**不做映射表**：映射表能
  "修好"单边调值，让错配永远不暴露）；
- `verify_backend_boundary.py` 的 R3 从「单个函数名」改成「**入口族**」
  （`…_entry` 也必须被看见，否则 `\b` 被下划线断不开 ⇒ 多一条建 VM 的路却报绿），
  并新增 `check_r3_entry_family`：`a2_launch.m` 的 `static …_impl` 必须**恰好 1 份**、
  公开入口**恰好 2 个**、`.h` 声明与 `.m` 定义一致。已做 4 条阴性对照（多一份 impl /
  多一个公开入口 / 头多一个声明 / 真实文件），全部按预期翻转。

### 5.1 实施方案（2026-12-08 定 → 同日按此落地；保留作为判读依据）

`a2_launch.m` 的入口分流现在是**全局偏好 + Java 版本**两件事决定的（`A2ForceJNIPath` × `java8`），
所以「按次指定」不能靠再读一个偏好键 —— 那会变成进程级残留（上一次的 Pojav 启动影响下一次 self 启动）。

做法（★默认路径逐字不变★）：

1. 把现有实现改名成 `static int a2_launch_jvm_with_argv_impl(..., int entryPolicy)`；
2. 公开的 `a2_launch_jvm_with_argv(...)` 变成一行包装，`entryPolicy` 传 `A2LaunchEntryAuto`
   ⇒ **self 链的调用点一个字都不用改**（`A2LaunchRunner.m:546` 保持原样，硬约束 1 不破）；
3. 新增 `a2_launch_jvm_with_argv_entry(..., int entryPolicy)` 只给 `A2JvmHostNative.forceEntry` 用；
4. 分流处只加一个 `switch`：`JNI` ⇒ `a2ForceJNI=YES`，`JLI` ⇒ `a2ForceJNI=NO`，
   `Auto` ⇒ 原逻辑（偏好 + java8）；日志里加 `entry=auto|jli|jni` 一项。

**为什么这是被迫改 `a2_launch.m`**：硬约束 2 说「不动注入逻辑与入口分流」，那是冻结期的口径。
但 R1 的语义就是「按次指定入口」，不碰分流就永远是 NULL ⇒ 永远 `EntryUnsupported`。
因此这一条按「**默认行为不变 + 新增一条显式分支**」执行，并把判据从「没改这个文件」
改成「改了之后 self 链行为不变」：`docs/BASELINE.md` 的 B1 45 条 argv 逐字一致 + jvm_host 单测全绿。

---

## 6. S5：门面接线（`A2PojavBackend`）—— ✅ 已完成（2026-12-08，★默认关★）

就绪度 **4 / 4**。`launchWithRequest:onEvent:` 现在真的走
`request → argv → 环境 → A2JvmHost`，但**受一个默认关闭的闸门控制**：

```objc
[A2PojavBackend setEnablementProvider:^BOOL{ /* 读设置项 */ }];   // 不设 = 关
```

关着的时候只返回 `A2PojavBackendErrorDisabled`，**一个字节的 native 都不碰** ——
生产行为与接线前逐字相同。为什么默认关：这条路上的代码（argv / 环境 / JLI）
没有一次真机启动验证过；而"能启动"与"能跑完一局"之间隔着一整个 surface（S7）。

### 6.1 职责分工（★别把这几件事塞回门面★）

| 步骤 | 谁做 | 为什么 |
|---|---|---|
| 1. 环境字典（`POJAV_HOME` / `POJAV_GAME_DIR` / `MG_DIR_PATH`…） | **协调方**（`PojavRuntimeProjection`） | 它要看版本、实例、JRE 位置；后端只执行 |
| 2. `launcher_profiles.json` 写盘**一次** | **协调方**（`PojavProfileProjection`） | 写盘是会话准备，不是每次启动都该重做 |
| 3. `setenv` 一次 | **门面** | 必须紧挨着建 VM：JVM 继承进程环境，晚一步就设不进去 |
| 4. `request → argv` | **门面**（`A2PojavArgvBuilder`） | 纯函数，39 条断言，不需要设备 |
| 5. 交给 `A2JvmHost`（**透传** `request.entryPolicy`，正常路径由 `A2BackendPolicy` 给成 JLI） | **门面** | O1：不许自己调 `pJLI_Launch`。★门面**不强制** JLI★：手工构造的 request 传 Auto 会静默退化成 JNI —— 那是调用方的错，不在这里补 |
| 5b. **载荷**：`A2LaunchInput` 只填 `javaHome`（其余留空） | **门面** | JLI 靠 `input.javaHome` 定位 libjli；`-Duser.dir` 等四条已由 `JavaLauncher` 自己 push 进 `jvmArguments` ⇒ 本层不重复注入（ADR-033） |
| 6. 事件上报 `DidLaunch` / `DidFail` | **门面** | 失败原因必须能显示给用户 |

### 6.2 五条状态与 UI 处置（一一对应，别合并）

| 错误码 | 含义 | UI 该做什么 |
|---|---|---|
| `Disabled` | 已接线、开关没开 | 去设置里打开（或说明"该版本暂不可用"） |
| `WrongBackend` | 协调方装错了后端 | 开发期错误，打日志 |
| `InvalidRequest` | request 组不出命令行 | 显示 `localizedDescription`（带具体字段名） |
| `AlreadyCreated` | 本进程已建过 VM | **引导重启 App**（不是报错） |
| `LaunchFailed` | native 返回非 0 | 走 `A2LauncherRelaunch` |

### 6.3 判据

**离线（已全绿）**：`tests/Backend/pojav_backend_tests.m` 9 组 45 条断言 ——
关态不碰 native（`forceEntry`/`launch` 计数都为 0）、provider=NO 同款、非法 request 不进
native、★`entryPolicy` 必须是 `JLI(1)`★、argv 里只有一处 `-cp`、`POJAV_HOME` 在调用前
已生效、native 非 0 ⇒ `LaunchFailed`、二次启动 ⇒ `AlreadyCreated`、
★**载荷必须带 `javaHome`，且只带它**★（ADR-033：空载荷 ⇒ JLI 必然 -14）。

**真机（待设备）**：1.13.2 与 1.16.5 各启动一次，日志里
`[POJAV-BACKEND] launch argc=… env=… entry=jli payload=1 outcome=0` 一行 + 游戏进主菜单。
★`payload=1` 是硬判据★：`payload=0` 或缺该字段 ⇒ 载荷没带上，先看 ADR-033，别去查渲染器。

---

## 7. S6：jar 进包 —— ✅ 已完成（2026-12-08）

`air2-pojav-core.jar` 已进 `gen_xcodeproj.py` 的脚本阶段（`Build Java Launch Core`），
就绪度 R3 ✓（**3 / 4**）。

做法（三条判据都保留，不是"拷贝即完事"）：

1. 脚本阶段里先 `make -s verify-pojav`（25 个 `net/kdt/**` 顶层类 + 主类 `PojavLauncher` 在
   + 包内 0 处 `dev/airdevs`），**放在拷贝之前** —— jar 编不出来就不该继续走到"拷一个旧文件"；
2. `cp -f build/air2-pojav-core.jar "$DEST/"` + `test -f` 逐条校验（与三个既有 jar 同款）；
3. 目标目录 `<Air2.app>/Java/`（与 `air2-launch.jar` 同目录）。

**运行期 classpath 是三件套，不是两件**：`air2-launch.jar : air2-pojav-core.jar :
air2-lwjgl-patch.jar`。第三件是实测补的 —— Pojav 的 Java 侧 `import`
`org.lwjgl.glfw.CallbackBridge`，而 iOS 上能用的实现在补丁 jar 里；加了少了它，
症状是 `NoClassDefFoundError` 出现在 JVM 深处。

**体积**：jar 本体 66 KB（不是计划书估的 5–10 MB）⇒ 早进包没有成本问题。

---

## 8. S7：surface 与输入（Phase 5）

> ★先读 `docs/B4-POJAV-CONTEXT-COMPILE.md`★：`JavaLauncher.m` 现在还**没进编译**
> （`pbxproj` 命中 0 次），surface 要接也接不上。B-4 是本节的前置，8 步、离线可验 7 步。

`SurfaceViewController` 是 Pojav 的 surface + 输入 + 控件渲染宿主（3826 行，最大单点）。
接入时必须满足 ADR-028：**控件只用主线的 `A2GameControlsView`**，Pojav 的 `Controls/` 不搬。

**判据**：首帧显示后，控件层出现的 view 类名必须是 `A2GameControlsView`（不是 `A2ControlLayout` 的 Pojav 版）。

---

## 9. 每一步都要能回滚

| 步骤 | 回滚方式 |
|---|---|
| S1/S2 | 目录整体删除即可（隔离区不进主 target，`gen_xcodeproj.py` 已排除） |
| S3 | 壳改回"直接读旧文件"→ **不允许**；正确做法是关掉开关（`setEnablementProvider:nil`） |
| S4 | `ops.forceEntry = NULL` 一行回退，门面随即回到 fail closed |
| S5 | `setEnablementProvider:nil` **即刻关掉**（无需改代码、无需发版）—— 这正是"默认关"的另一个用途 |
| S6 | 从生成器删脚本阶段，重生成工程 |

**共同前提**：自研链（`A2LaunchRunner` → `a2_launch_jvm_with_argv`）在以上任何一步都**不许改**。
它的判据是 B1 的 45 条 argv 逐字一致 —— 见 `docs/BASELINE.md`。

---

## 10. 已知未知（不要在真机上第一次遇到才想）

1. **Pojav 侧没有 accessToken。** 上游 `Air2/Player/` 里 `accessToken` 出现 **0 次**，
   `--username` / `-Dauth_*` 也没有 —— 账号只经 `PLProfiles.selectedProfile` 传。
   也就是说这个快照是**离线启动**形态。若真机要求正版验证，那是另一个话题，别在这条链上打补丁。
2. **`javaVersion` 在上游是死代码**（`valueDefaults` 先命中 `"0"`），本仓的投影按意图实现
   并记 warning。真机上若两个后端行为不一致，先看 `[POJAV-PROFILE] src(javaVersion)=`。
3. **26.x 必须 LWJGL 341（SDL3）**，判定靠主版本号；`latest-release` 这类别名会落 333，
   日志里会有 warning。走别名启动 26.x 会缺 SDL3 绑定。
4. **`gameDir` 默认 `"."` 在 iOS 上是只读 app 目录**，存档静默写失败。
   投影给 `caller` 层就不会走到这个默认；若日志出现 `default`，先去查实例目录。
5. **`A2JvmHost` 只会建一次 VM**（`AlreadyCreated`）。Pojav 启动失败后**不能**原地重试，
   必须走"请重启"路径 —— 这条已经在单测里钉住。

---

## 11. 完成判据（Gate 4）

1. ✅ `check_wiring_readiness.py` = **4 / 4**（2026-12-08）；
2. 1.13.2 / 1.14.4 / 1.16.5 各进主菜单（截图 + 日志锚点）；
3. 1.12.2（self，lwjglx）与 26.2（self，JNI）**回归不受影响**（B1 的 45 条 argv 仍逐字一致）；
4. `docs/BASELINE.md` 的 B2 从"未录制"改为有 120s 心跳；
5. ✅ `docs/DECISIONS.md` 增 **ADR-031**：门面已接线、默认关；
   ★其余四条（2/3/4）都必须真机★，见下表。

| 判据 | 状态 | 需要什么 |
|---|---|---|
| 1. 就绪度 4/4 | ✅ | 无（CI 可证） |
| 2. 1.13.2 / 1.14.4 / 1.16.5 进主菜单 | ⛔ **外判** | **2026-12-12 真机未过**；mainline 开发者正在修 sfpew，本仓只做跟版搬入，**不占本分支排期** |
| 3. 1.12.2 / 26.2 的 self 回归 | ✅ | 2026-12-12 真机（包 `e4d9a67`）：1.12.2 进主菜单、26.2 基线 9/9 |
| 4. B2 120s 心跳 | ⬜ | 设备（B2 = **1.20.1**，本轮未覆盖） |
| 5. ADR 记账 | ✅ | 无 |
| **6. 26.2 强制 JLI 仍进主菜单**（ADR-034） | ✅ | 2026-12-12 真机（包 `e4d9a67`），见 ADR-036 复测段 |

★第 2 条 2026-12-12 结案：**外判**★。它原先是「双重闸门（后端 + 渲染器）」，后端与接线都已就绪，
2026-12-12 真机第一次让 sfpew 上设备 —— **未进主菜单**。同日决定：渲染器这块归 mainline 修，
本仓跟着搬，不在本分支继续投人力。**这条失败不是本分支的缺陷**，别记到双后端账上。

★第 6 条是 2026-12-09 加的，理由见 ADR-034★：两条链真正的差别只有 **native 入口**一层
（计划 / classpath / argv / 闰门全一样），而入口是现成开关（`A2ForceJNIPath`）。
把 26.2 从 JNI 切到 JLI 是**单变量实验**，不需要 Phase 2 协调方 ——
它当场回答「Pojav 链能不能建 VM」，比 T4 更早可执行。
★测完必须切回「自动」★：那是全局偏好，忘了切回来，下一次测 1.12.2 的现象就不属于 1.12.2 本身。
