# 真机测试执行手册（现场版）

> **这份文档的定位**：`docs/DEVICE-TEST-PLAN.md` 讲「为什么这么测」，这份讲「手往哪放」。
> 现场只翻这份；卡住了、要判读失败原因，再回去查 PLAN 的对应小节。
> **觉得这份太细**：先看 `docs/DEVICE-TEST-SIMPLE.md`（白话版，7 步、每步四句话）。
>
> **待测包**：commit `e4d9a67` / CI run `48977821729` —— ★**已测（2026-12-12 晚）**★：
> S1–S7、S9 全过，S8 外判。这份手册之后只作**回归复跑**用（改启动链/内存参数时跑 S4+S5+S6）。
> 它同时含两处修复：ADR-035 的 classpath 顺序（26.2 不再崩在 `GLFW.getLibrary()`）、
> java-8 的 code cache 32m（1.12.2 不再 `Chunk::new` OOM）。
> **bundle id 末尾是 `.1`** ⇒ 桌面图标是 **Air2.1**，与原包并存、不覆盖；
> 代价是全新容器（实例与设置不继承，需重新导入/开关）。
> **不要再用 `0484582c` / `8d70ec4`**：前者缺顺序修复，后者缺 32m 修复。
>
> **总耗时**：设备上已有 26.2 与 1.12.2 实例时约 **2.5–3 小时**；
> 干净设备要加「下游戏 + 建实例」的 40–90 分钟，先做 §1.4。
>
> **一句话目标**：拿到 **S6（强制 JLI）** 的答案 —— ★**2026-12-12 已拿到：通过，进主菜单**★。
> 本轮剩下的只有 S8，而 S8 已**外判给 mainline**（渲染器缺口，不占本分支），所以这份手册
> 之后只用于「回归复跑」：改完启动链/内存参数时照 S4 + S5 + S6 跑一遍即可。

---

## 0. 速览（截图存手机，现场不用翻长文）

| 步 | 干什么 | 耗时 | 算过的标志 | 不过就停 |
|---|---|---|---|---|
| S1 | 装包 + 首启 + 建/进实例 | 10 min（干净设备 +40~90） | 能进 App，日志能导出 | 停 |
| S2 | **包内自检** | 1 min | `[BUNDLE] ok=1 required=5/5` | 停 |
| S3 | 后端开关链路 | 2 min | `probe provider=installed armed=1` | 记下来，继续 |
| S4 | **自研链开关 + 26.2 基线** | 12 min | 基线脚本 **9/9 PASS**、argv=46 | 停 |
| S5 | 1.12.2 回归 | 15 min | 进主菜单 + `[A2-GL2]` 有段 | 记下来，继续 |
| **S6** | ★**强制 JLI 起 26.2**★ | 12 min | `[RT-P1] 入口=JLI` + 进主菜单 | — 这条本身就是要的答案 |
| S7 | 切回「自动」+ 复跑基线 | 8 min | 同 S4 的 9/9 | 停（说明开关没切回来） |
| S8 | 1.13.2 / 1.14.4 / 1.16.5（sfpew） | 每版 20–30 min | `[A2-SFPEW] 已加载` + 进主菜单 | 记下来，继续 |
| S9 | 稳定性 3 项 | 20 min | 无崩溃、能重复 | 记下来 |

> **顺序不能换**。S4 是后面每一步的"对照组"：没有一份可信的 26.2 基线，
> S6 失败了你也说不清是入口的问题还是包的问题。

---

## 1. 出发前 20 分钟（在电脑上，不算现场时间）

### 1.1 包下载好

- [ ] 打开 run 页面 → 底部 Artifacts → 下 `Air2-IPA.zip`（未签名 `.ipa`）
- [ ] 记下下载时间：`__________`

> 别用本地手工打的包：`scripts/stage_runtime.sh` 默认只 stage java-25，另外三套 JRE 要 `A2_JRE_EXTRA`。
> CI 的包才是四套齐全的（`build.yml` 对每套都断言过 `lib/server/libjvm.dylib`）。

### 1.2 判据脚本先离线验证一遍（★别到了现场才发现脚本跑不起来★）

```bash
cd <你的仓库目录> && git log -1 --format=%h    # 必须是 e4d9a67（或它之后、只改文档的提交）
python3 scripts/check_baseline_log.py --self-test   # 期望全 [PASS]，最后一行 rc=0
python3 scripts/check_pojav_log.py    --self-test   # 同上
```

刚验过：两条都是全 PASS（baseline 4 项 + pojav 10 项）。**这一步不过就别出门**。

### 1.3 现场要用的东西

- [ ] 笔记本（跑判据脚本，手机跑不了 python）+ 数据线或 AirDrop 通道
- [ ] 签名工具、StikDebug、pairing 文件（`运行环境 › JIT` 里导入过的那个）
- [ ] 设备电量 > 50%，**关掉低电量模式**（会限频，影响 S9 的存活判断）
- [ ] 建目录 `~/Desktop/A2-20261211/`，日志都往里扔

### 1.4 反悔点：设备上有实例吗？

| 情况 | 现场要先做的事 |
|---|---|
| 已有 26.2 实例（metallum + java-25）和 1.12.2 实例 | 直接 S1 |
| 干净设备 / 实例被删了 | 先建两个实例并各启动一次（要下游戏文件）。**这一条最不可控，先做** |

---

## 2. S1：装包与首启

**目的**：确认「包能装、能启、日志拿得出来」。这三件任何一件不成立，后面全是白测。

1. 签名安装（用你平时那套流程）。
2. 首次启动 App，允许必要权限，进主页。
3. 建/打开 26.2 实例：渲染器 **metallum**、Java 运行时 **java-25-openjdk**。
4. `设置页 → 「运行日志」分组 → 本次会话日志 → 导出`，把文件拉到电脑上。

**算过**：

- [ ] App 正常进主页，无闪退
- [ ] 导出的日志开头有 `================ Air2 Log ================` 和 `版本 : …` 三行

**不过怎么办**：

| 现象 | 归因 | 动作 |
|---|---|---|
| 安装失败 / 装完点不开（图标灰） | 签名与包无关 | 换签名配置重签，**别怀疑代码** |
| 启动即闪退，日志里 `Library not loaded` | 重签把 dylib 签名弄坏了 | 换签名工具（ldid 的 `-S` 参数），或改用不重签的方案 |
| 装上了但**没有「游戏后端」分组** | 装的是旧包 | ★判据：本分支的包一定有这个分组 + 「包内自检」行。没有 ⇒ 下错 artifact 了 |

---

## 3. S2：包内自检（1 分钟，装完包第一件事）

**目的**：重签和 IPA 传输都会**静默改变包内容**（dylib 签名不匹配、`.framework` 目录被丢），
症状和"后端写错了"几乎一样，而答案只要列一下包里有什么。

1. 设置页 → 滚到 **「游戏后端」** 分组。
2. 点 **「包内自检」**（只读，不启动任何东西）。
3. 导出日志，电脑上 grep：

```bash
grep '\[BUNDLE\]' <日志>
```

**算过**：

```
[BUNDLE] ok=1 required=5/5 optional=X/Y jli=[8:…,17:…,21:…,25:…] missing_required=[] missing_optional=[…]
```

- [ ] `ok=1` 且 `required=5/5`
- [ ] **`jli=` 这一段抄进 §7 的表里**（S6 要用）
- [ ] `missing_optional` 里**没有** `Frameworks/libSimpleFPEWrapper.dylib`（有 ⇒ S8 白跑，先补包）

> ★这条日志本身就是"装对了包"的证据★：基线（`merge14-mainline`）里没有 `A2RuntimeBundleCheck`，
> 打不出 `[BUNDLE]` 行。**能打出来 = 装的是本分支的包。**

**不过怎么办**：

| 结果 | 含义 | 动作 |
|---|---|---|
| `ok=0` + `missing_required=[…]` | 默认版本也起不来 | **停**。先把包补齐，别测后端 |
| `ok=1` + `missing_optional=[…sfpew…]` | 老版本渲染器没进包 | S1–S7 照做，跳过 S8 |
| 根本没有 `[BUNDLE]` 行 | 旧包 / 点错了行 | 回 S1 确认 artifact |

---

## 4. S3：后端开关链路（2 分钟）

**目的**：确认「设置项 → 门面 provider」这条线通了。**它不启动任何东西**，所以只能证明开关链路。

1. 同一分组里打开 **「Pojav 后端（实验）」**。
2. 点 **「打印后端状态」**。
3. 导出日志：

```bash
python3 scripts/check_pojav_log.py <日志> --mode probe
```

**算过**：`[POJAV-BACKEND] probe provider=installed armed=1`

- [ ] 有 `armed=1`
- [ ] 完事后把开关**关回去**（默认 NO，别把它开着带进 S4 之后）

> ★别误解★：开关打开**不会改变任何启动行为**，`armed=1` 只说明链路通。
> 门面构造 request、启动 JVM 属 Phase 2，**今天测不了**，日志里不会有 `[POJAV-BACKEND] launch`。

**不过怎么办**：`armed=0` ⇒ 查 provider 是否在 `A2AppDelegate didFinishLaunching` 装上了。
记一行，继续（这条不影响 S6）。

---

## 5. S4：自研链开关 + 26.2 基线（12 分钟，★后面的对照组★）

### 5.1 先开自研启动链（★新装默认是关的，漏这步整轮白测★）

1. 设置页 → **「启动链」** 分组 → **「自研启动链（实验）」** 打开。
2. 日志出现 `[RT-P1][SWITCH] 设置页切换：runtime 链=开`。

> ★这是新装设备最容易踩的坑★：开关默认关（`debug.rt_p1_runtime` 未设 = NO）。
> 关着跑，日志里**一条 `[A2-LAUNCH]` 都没有**，会被人当成"启动链断了"。
> 反向判据：如果日志里有 `[A2-CHAIN] 开关=关…零副作用返回`，就是忘了开。

### 5.2 跑基线

1. 打开 26.2 实例 → 启动 → 进主菜单 → **停 120 秒**（为了存活判据，别一进去就退）。
2. 导出日志，电脑上：

```bash
python3 scripts/check_baseline_log.py <日志> \
    --baseline B1 --argv-archive docs/baseline/B1-2026-12-05-argv.txt
```

**算过（9 项全 PASS）**：

| 锚点 | 期望 | 变了说明什么 |
|---|---|---|
| `[GATE] baseline=B1 version=26.2 backend=self jre=25 renderer=metallum` | 逐字 | 实例配置不对，这份日志不能当基线 |
| `[A2-LAUNCH] 自研链启动：… argv=46 条` | **46** | 入口包装层塞了参数 |
| `[A2JVM-DIAG] argv 共 45 条` | **45** | 同上（45 options + mainClass） |
| `[RT-P1] classpath 对齐(R4 == margv 展开)：5 条` | **5** | 通配没展开 ⇒ 后面必 NoClassDefFoundError |
| `[A2-FRONT] 顺序=patch→ownGlfw（lwjglDir=lwjgl-341）` | 逐字（12-12 起有；老包没有这行） | 顺序反了 ⇒ 26.2 在 `NativeLibrariesBootstrap` 抛 `NoSuchMethodError: GLFW.getLibrary()`（自研 GLFW 顶掉了补丁 jar） |
| 建 VM 线程 | 大栈 8MB | 线程策略被动了 |
| `a2_launch_jvm_with_argv` rc | `0` | 建 VM 失败 |
| 首帧 / 进世界 | 有 | — |
| 存活 | ≥ 120s | 只记"能进"不记"稳" |

- [ ] 脚本输出 9/9 PASS，且**把这一行抄下来**：`argv=____`、`classpath=____`

**不过怎么办**：

| 现象 | 归因 | 动作 |
|---|---|---|
| 有 `[A2-CHAIN] 开关=关` | 5.1 忘了开 | 开了重跑 |
| 一条 `[A2-LAUNCH]` 都没有 | UI → 启动链断在启动前 | 与后端无关，先查启动按钮那条路 |
| argv ≠ 46 | 参数组装被改 | `git diff origin/merge14-mainline -- Natives/Context/a2_launch.m` 逐行看 |
| 有 argv、rc≠0 | 建 VM 失败 | 看 `[A2JVM]` 之后的 `dlerror` 原文 |
| 崩在 `Loading library GLFW` + `NoSuchMethodError: GLFW.getLibrary()` | **front 顺序反了**（不是渲染器、不是入口） | 看 `[A2-FRONT]`：应为 `patch→ownGlfw`；写成 `ownGlfw→patch` 就是它（ADR-035） |
| rc=0 但无首帧 | 渲染器 / Metal 层 | **不是本轮改动**，记下来 |

> ★S4 不过就不要做 S6★。S6 的价值全在"与 S4 同参、只换入口"这个单变量上。

---

## 6. S5：1.12.2 回归（15 分钟）

**目的**：1.12.2 走 **LWJGL 3.3.3 + lwjglx 兼容层**（不是 LWJGL 2：`A2LaunchPickLWJGLDir` 里
`wantsLWJGL2 = NO` 是硬编码常量），与 26.2 的 LWJGL 3.4.1 不是同一档，只测 26.2 覆盖不到。

> 日志里会看到 `[A2-LWJGL] 档位命中：MC 1.12 ⇒ 期望 333，选 lwjgl-333`。
> 看到 333 是对的；★看到 `lwjgl-2` 才是异常★（那说明挑选逻辑被改了）。

1. 打开 1.12.2 实例：Java 运行时 **java-8-openjdk**，渲染器用默认档。
2. 启动 → 进主菜单 → 导出日志。

**算过**：

- [ ] 进主菜单
- [ ] 日志里有 `[A2-LWJGL] 档位命中：MC 1.12 ⇒ 期望 333，选 lwjgl-333`（命中 `lwjgl-2` 才是异常）
- [ ] 日志里有 `[A2-GL2]` 段（1.12 及以下默认启用自研 GL2 抢占）

**不过怎么办**：卡在"未内置 java-8" ⇒ 包缺 JRE（回 S2 看 `jli=[…]` 里 8 的值），不是回归问题。
其它失败记一行，继续——**S6 不依赖 S5**。

> ★2026-12-12 真机新增一条★：如果 1.12.2 **闪退**且日志里出现
> `insufficient memory` / `malloc failed to allocate 67108912 bytes for Chunk::new`
> —— 那是 **java-8 的 JIT 要 64MB 连续内存、进程给不出**，不是崩溃、更不是双后端。
> 先看 `[A2-JIT] java-8 代码缓存：Reserved=…`：64m ⇒ 换带 32m 修复的包；
> 仍是 32/16m ⇒ 把该实例内存改成手动 1536。详见 `HANDOVER.md` §13.9。

---

## 7. S6：强制 JLI 起 26.2（★今天真正要的答案，12 分钟★）

> **✅ 2026-12-12 两轮实测：闭环（进主菜单）。**
> 第一轮（包 `0484582`）：JLI 建 VM、派发主类、gl4es 初始化全部成功，最后崩在
> `GLFW.getLibrary()` —— 那是 ADR-035 的 classpath 顺序 bug，**与入口无关**。
> 第二轮（包 `e4d9a67`，含 ADR-035 修复）：同参数重跑，**直接进主菜单**，基线 9/9。
> ⇒ 「Pojav 链能不能建 VM」答案是**能**。本节保留作回归复跑用。

**目的**：回答一个**单变量**问题——「同一个 26.2、同一套参数，只把 JVM 入口从
`JNI_CreateJavaVM` 换成 `pJLI_Launch`，还能不能起来」。

> 为什么现在就能测、T4 不能：两条链的计划 / classpath / argv / JIT 闰门**完全一样**，
> 差别只有 native 入口那一层。入口本来就是现成开关，只是以前改它要 `defaults write` 或改代码重签。

### 7.0 前置检查（用 S2 抄下来的那张表，别到设备上试错）

| JRE | `jli=` 里的值 | 能不能试强制 JLI |
|---|---|---|
| java-25 | `lib` / `jli` | ✅ 直接做 |
| java-25 | `jre-lib` / `jre-jli` | ✅ 可以做（旧布局），失败时优先怀疑路径探测 |
| java-25 | `none` | ❌ 试了必然 `-15`，改用 java-21 试一次 |

已抄：`8:______ 17:______ 21:______ 25:______`

### 7.1 切开关

1. 设置页 → **「游戏后端」** 分组 → **「JVM 入口」** 行。
2. **点一次**。循环顺序是 `自动 → 强制 JLI → 强制 JNI → 自动`，所以从「自动」点一次就到 **强制 JLI**。
3. 行右侧值应显示 `强制 JLI（pJLI_Launch）`，日志立即出现：

```
[RT-ENTRY][SWITCH] 设置页切换 JVM 入口 → 强制 JLI（pJLI_Launch）（A2ForceJNIPath=NO）
```

- [ ] 看到这行，且结尾是 `A2ForceJNIPath=NO`（★`NO` 才是强制 JLI；`未设(自动)` 说明没切上★）

### 7.2 启动（★除了入口，什么都别改★）

同样的 26.2 实例、同样 metallum、同样 java-25。启动 → 等 → 进主菜单或失败。

### 7.3 算过

| 锚点 | 期望 | 说明 |
|---|---|---|
| `[RT-ENTRY][SWITCH] … A2ForceJNIPath=NO` | 有 | 开关真落盘了 |
| `[RT-P1] 入口=JLI（java8=0；…）` | ★有★ | **关键行**：native 认到 JLI，`java8=0` = 现代版本走 JLI |
| `[A2-LAUNCH] 自研链启动：… argv=N 条` | N **与 S4 相同** | 换的只是入口，参数不该动 |
| `[A2JVM] J1 dlopen libjli ok path=…` | 有 | ★不是 `R2 libjvm=`★：`R2` 是 JNI 分支的行，走 JLI 时根本没有 |
| `[A2JVM] J2 JLI_Launch 已调用 argv=N classpathLen=…` | 有 | `classpathLen` 应与 S4 相同 |
| `[A2JVM] J4 二段式：第二次调用 JLI_Launch` | 有 | macOS 特有：第一次只回调宿主 `main`，第二次才建 VM |
| `[A2-JAVA] A2Entry 启动` + `启动计划就绪` | 有 | VM 建成、主类已派发 |
| 进主菜单 | 是 | — |

同时跑一遍基线脚本做交叉验证（**但它不判入口**）：

```bash
python3 scripts/check_baseline_log.py <日志> \
    --baseline B1 --argv-archive docs/baseline/B1-2026-12-05-argv.txt
grep '\[RT-P1\] 入口=' <日志>     # ★这一条才是入口判据，别只看 9/9★
```

- [ ] 9/9 PASS **且** grep 到 `[RT-P1] 入口=JLI`
- [ ] 结论登记（勾一个）：
  - [x] **成功** ⇒「Pojav 链能不能建 VM」有答案了：**能**（2026-12-12 实测：JLI 建 VM、派发主类、gl4es 初始化均成功）。
        剩下的只是 Java 侧取舍（S3/S7）
  - [ ] **失败** ⇒ 入口不是 Pojav 的价值所在；价值转 Java 侧（`JavaLauncher`），Phase 2 优先级要重估

### 7.4 不过怎么办（这张表就是 S6 的全部价值，别自己猜）

| 现象 | 结论 | 下一步 |
|---|---|---|
| `[RT-ENTRY] 按次指定 JLI，但 JLI 不可用 rc=-…` 且 `-15` | 该 JRE 的 `libjli.dylib` 打不开或缺 `JLI_Launch`（fail closed，不回退） | 换 java-21 再试一次：还 `-15` ⇒ 这个 JRE 没 libjli；只有 25 `-15` ⇒ 我们找错路径（是 bug，要修） |
| `-14` | `input.javaHome` 为空（self 链不该出现） | 看 `[A2-JRE] chosen=` 有没有值、`[A2-PLAN] 启动计划写盘` 有没有成功 |
| `-16` | entryPolicy 非法 | 桥接枚举没逐值对齐（有 `_Static_assert` 钉着，理论上不会），记原文 |
| 60 秒以上还没有 `[A2-LAUNCH] ③ 建 VM 返回 rc=` | JLI 内部卡住（★不是崩★，与 java-8 上 JNI 的老症状同款） | 长按退出，取 `lastlog.txt`。**这是有价值的负结果** |
| 起来了但黑屏 | 渲染器 / surface，**不是入口问题** | 切回「自动」跑 S7 确认基线没坏 |
| 连 `[RT-ENTRY][SWITCH]` 都没有 | 设置页没生效 | 回 7.1，确认行上值文本变了 |

---

## 8. S7：切回「自动」并复跑基线（8 分钟，★必做★）

**为什么必做**：`A2ForceJNIPath` 是**全局**偏好，会影响所有版本。忘了切回来，
下一次测 1.12.2 看到的现象就不属于 1.12.2 本身了——而"忘了切"这种错误，
会在几天后表现为一个查不出来的幽灵 bug。

1. 「JVM 入口」行再点两次（强制 JLI → 强制 JNI → 自动），确认值显示 `自动（java-8→JLI / 现代→JNI）`。
2. 日志应出现 `A2ForceJNIPath=未设(自动)`（★注意：是"未设"，不是 `NO`★）。
3. 再启动一次 26.2，跑 §5.2 的同一条命令。

**算过**：又是 9/9 PASS。

- [ ] 值文本 = 自动
- [ ] 日志 `A2ForceJNIPath=未设(自动)`
- [ ] 基线 9/9

**不过怎么办**：切了但仍 `A2ForceJNIPath=NO`/`YES` ⇒ 三态行没 `removeObjectForKey`，
这是设置页 bug（单测里有钉，但真机值另说），先手动记下来。

---

## 9. S8：1.13.2 / 1.14.4 / 1.16.5（sfpew，Gate 4 第 2 条）

> **⛔ 2026-12-12 已结案：外判给 mainline，本节不用再测。**
> 真机第一次让 sfpew 上设备 —— **未进主菜单**。同日决定：渲染器这块由 mainline 开发者修，
> 本仓只做「跟版搬过来」。这不是本分支的缺陷（`COMPAT-MATRIX.md` §2.1、`HANDOVER.md` §13.4）。
> 下面步骤保留，等 mainline 的修复搬进本仓后按原样复跑。

**先做 1.13.2**：过了再花时间做 1.14.4、1.16.5；1.13.2 就挂，先归因再决定要不要继续。

> ★这一段测的是 **self 链的渲染器档位**，与 pojav 后端无关★，所以今天就能给答案。

### 每版的操作（顺序别乱）

1. 打开该版本实例。
2. **手动选 SFPEW**：`设置页 → 「运行环境」分组 → 渲染器 → SFPEW (fixed pipeline)`
   —— 全局选一次，1.13/1.14/1.16 都生效；实例级设置优先级更高但要点进每个实例。
3. Java 运行时选 **java-8-openjdk**。
4. 启动 → 进主菜单 → 导出日志。

> ★默认推导**不会**自动选 SFPEW★：1.13–1.16 的默认档是 `libmobileglues.dylib`。
> 不手动选就测不到 sfpew，而 mobileglues 在这段本来就不对口，失败会被误记到"渲染器不行"上。

### 算过

| 锚点 | 期望 | 缺了说明 |
|---|---|---|
| `[A2-SFPEW] ★隔离档位启用★ MC 1.13 ⇒ 走 SFPEW` | 有 | 没选上，或版本越界了 |
| `[A2-SFPEW] …已加载 path=…/Frameworks/libSimpleFPEWrapper.dylib 符号 gl=N egl=3` | 有 | 包内缺 dylib（回 S2） |
| `包内缺 Frameworks/libSimpleFPEWrapper.dylib` | **不应出现** | 同上 |
| `dlerror` 原文 | **不应出现** | @rpath 依赖缺（sfpew 依赖 ANGLE 的 `libEGL.framework`） |
| `SFPEW_EGL` | 指向包内 ANGLE | 指到 `libEGL.so` ⇒ 上游默认值没被覆盖 |
| 进主菜单 | 是 | — |

- [ ] 1.13.2：`______`（过 / 不过 + 卡在哪一行）
- [ ] 1.14.4：`______`
- [ ] 1.16.5：`______`

**这一段的失败不要记到双后端账上**：根因是渲染器覆盖，见 `docs/COMPAT-MATRIX.md` §2.1。

> 顺带验一条：选完 SFPEW 后去启动 26.2，日志应出现
> `[A2-SFPEW] ⛔ 档位不适用：MC 26.2 超出 ≤1.16 范围 ⇒ 忽略该选择`，
> **且 26.2 照常进主菜单**。这就是"历史选择不污染现代版本"的实证，30 秒的事，值得做。

---

## 10. S9：稳定性（20 分钟，时间不够只做 9.1 和 9.4）

单次进游戏只证明"能跑"，不证明"稳"。

- [ ] **9.1 存活 120s**：同 S4 的 `--min-alive 120`（已在 9 项判据里）
- [ ] **9.2 冷启动 ×5**：同实例连续启 5 次，看第 2 次起有没有状态残留
- [ ] **9.3 后台 → 前台 ×3**：切出去 30 秒再回来
- [ ] **9.4 连续点两次启动**：第二次**必须**提示"请重启 App"，**不能**原地重建 VM（单进程只能建一次 VM，O1）
- [ ] **9.5 低内存**（可选）：开 10 个 App 再回来，看 `[POJAV-MEM]` 是否被 `clampedByCeiling` 压到、有没有 OOM

**不过怎么办**：崩了就存 `lastlog.txt`，别截图了事——崩溃栈只在日志里。

---

## 10.1 S10：B-4 之后的回归（7 分钟，★只验"没弄坏"★）

> **背景**：B-4 把 `JavaLauncher.m`（3529 行）+ 8 个支撑文件**编进了 App**。
> 它们**没有任何调用点**（协调方 B-4.7 还没做），所以这一轮不看 pojav，只看两件事：
> 「包还完整」和「自研链没被新代码影响」。

- [ ] **S10.1 包内自检**：`[BUNDLE] ok=1 required=5/5`（新增文件不改 required 集合；
      但包体应比上一版大约 1–2 MB —— JavaLauncher + utils 的代码段）
- [ ] **S10.2 26.2 基线**：同 S4，`check_baseline_log.py` **9/9 PASS**、`argv` 与 B1 一致
- [ ] **S10.3 1.12.2**：进主菜单，`[A2-JIT] java-8 代码缓存：Reserved=32m`
- [ ] **S10.4 pojav 开关只开不启动**：设置 › 诊断 › 游戏后端 → 看探测行
      `probe provider=installed armed=1`；**看完关回去**（`armed=0`）

**明确不测**（测了也说明不了问题）：

| 别做 | 为什么 |
|---|---|
| 打开 pojav 开关后点启动 | 协调方未接 ⇒ 还是走自研链，日志里不会有 `[POJAV-BACKEND] launch` |
| 找 `[POJAV-EXIT]` / `[POJAV-DIALOG]` | 那两个只在 JavaLauncher 真被调用时出现，现在不会 |

**不过怎么办**：S10.2 不过 ⇒ 先 `git revert` B-4 的白名单那一行（`EXTRA_INCLUDED_SOURCE_FILES`），
重出包对比；这是**唯一**可能被 B-4 影响的点（多编了代码，理论上零调用点）。

---

## 10.2 S11：pojav 首启（T4，★B-4.7 之后唯一需要真机的项★）

> 前置：包含 `a85d012`（launchTarget 传字典）及之后，且 **CI 全绿**。
> `e6fc34e` 及更早的包会在 Java 侧报 `NoSuchFileException: 26.2`（argv 被拼成 `-jar 26.2`），
> 那不是本轮要测的东西。
> **预计黑屏** —— surface 的 Metallum fallback 没在真机验证过（`B4-POJAV-CONTEXT-COMPILE.md` §4.3）。
> 这一轮的判据**不是「有画面」**，是「Java 侧能走到 `launchMinecraft`」。

### 操作

1. 设置 › 诊断 › 游戏后端 → 打开开关（探测行 `armed=1`）
2. 用一个 **1.12.2** 实例（java-8），或 26.2（java-25）
   —— 开关 armed 会把决策**强制**成 pojav（矩阵默认是 self，不强制就永远不分流）
   ★别用 1.13–1.16.5 测这一项★：那一段本来就只允许 pojav，但渲染器缺口（S8）会先失败，
   分不清是入口的问题还是渲染器的问题
3. 启动 → 等（出画面 / 黑屏 / 回启动器都行）→ 导出日志
4. **测完把开关关回去**（`armed=0`）

### 算过（按顺序查，缺哪行就停在哪行）

| 锚点 | 期望 | 缺了说明 |
|---|---|---|
| `[A2-BACKEND] decision=pojav` | 有 | 闸门 1/2 没过（开关没开 or 决策不是 pojav） |
| `[A2-BACKEND] ★分流到 Pojav★` | 有 | 同上 |
| `[POJAV-PREP] version=… env=N profiles=1 usable=1` | 有 | binder 构造失败 |
| `[POJAV-PREP] env POJAV_HOME: (未设) → …/Documents` | 有 | `setenv` 没执行（改动只在变化时打印）。★路径是 `Documents` 本身，不是 `Documents/pojav`★（账号在 `<POJAV_HOME>/account/`） |
| `[POJAV-LAUNCH] 交给 launchJVM … target=dict` | 有 | 写盘失败（看上一行的 error） |
| `[VER-ISOLATE-PCL] gameDir=…/minecraft …` | 有 | `POJAV_GAME_DIR` 没传到（会退化成 `-jar` 或找不到版本） |
| `[A2JVM] 外部建 VM 已记账` | 有 | 没走到建 VM（JIT / JLI / JRE 问题） |
| MC 日志（`Setting user` / `[POJAV-EXIT]`） | 有 | 起来了但退出，或压根没起来 |

### 不过怎么办

| 现象 | 归因 | 下一步 |
|---|---|---|
| 完全没有 `[A2-BACKEND]` 行 | 分流点没到（版本/JRE 解析前就失败） | 先修那条链，与 pojav 无关 |
| `decision=(nil)` | facts 非法：`javaInstalled=0` 或版本未命中矩阵 | 看同一行的 `javaMajor` / `lwjgl` |
| `usable=0` | 环境 / profile 前置失败 | 看 `[POJAV-PREP] error:` 那几行 |
| `launchJVM 返回 rc=-1…-5` | JIT / JLI / JRE（**不是 pojav 的问题**） | 对照 `JavaLauncher.h` 的错误码 |
| 走到 `交给 launchJVM` 后无更多日志 | JVM 建到一半卡住 | 取 lastlog，记「有价值的负结果」 |
| Java 侧 `NoSuchFileException: <版本号>` | **装的是旧包**（`a85d012` 之前的 argv 是 `-jar <版本>`） | 换 CI 产物重装；别改代码 |
| Java 侧 `ClassNotFoundException: …MetalNativeBridge` | metallum agent 在 premain 阶段用系统加载器找它，而版本类集还没 define（**警告，非致命**，见 Agent 说明） | 忽略；真正配置在 `MetalBackend` 初始化时补 |
| Java 侧 `NoClassDefFoundError: com/google/gson/GsonBuilder` | 装的是 `5bd1b90` 之前的包（`libs/` 里没有 gson） | 换新包 |
| Java 侧 `non-Metal renderer … render patches disabled` | profile 里没有 `renderer`（`5bd1b90` 之前的包） | 换新包；26.2 必须看到 `AMETHYST_METAL=1` |
| **有画面** | ★意外收获★ | 说明 Metallum fallback 通了，T5 提前闭环 |

---

## 11. 止损线（什么时候停手，别硬撑）

| 触发 | 立即停 | 为什么 |
|---|---|---|
| S2 `ok=0` 有缺必需项 | 全部停 | 后面每条失败都可能是包的问题，测了也归因不了 |
| S4 拿不到 9/9 | 停 S6/S8 | 没有对照组，S6 成功失败都说不清 |
| 同一现象连续两次"重启就好" | 停，先把日志存齐 | 说明是不稳定复现，现场继续试只会丢证据 |
| 设备发烫 / 掉到 20% 电 | 停 | 限频会让 S9 的存活判据失真 |

---

## 12. 现场记录表（打印或抄在纸上，比事后回忆可靠）

| 步 | 结果（过/不过） | 关键日志行原文 | 备注 |
|---|---|---|---|
| S1 装机首启 | ✅ 过 | `版本 :` | 包 `e4d9a67`，桌面图标 **Air2.1** |
| S2 包内自检 | ✅ 过 | `[BUNDLE] ok=1 required=5/5` | JRE 四档齐 |
| S3 后端开关 | ✅ 过 | `probe … armed=1` | 自研启动链开关已开 |
| S4 基线 26.2 | ✅ 过 | 9/9 PASS | `argv` 与 B1 一致 |
| S5 1.12.2 | ✅ 过 | `[A2-GL2]` 有 / `Reserved=32m` | 32m 修复生效，进主菜单 |
| **S6 强制 JLI** | ✅ **过** | `[RT-P1] 入口=JLI` | ★结论：Pojav 链**能**建 VM（已进主菜单） |
| S7 切回自动 | ✅ 过 | `A2ForceJNIPath=未设(自动)` | 基线复跑同 9/9 |
| S8 1.13.2 | ⛔ 外判 | `[A2-SFPEW]` 未进主菜单 | **归 mainline 修 sfpew**，本仓跟版搬入 |
| S8 1.14.4 | — 未测 | — | 同上，不占本分支排期 |
| S8 1.16.5 | — 未测 | — | 同上 |
| S9 稳定性 | ✅ 过 | 无崩溃 | 9.1 存活 / 9.4 连点提示 |
| S10 B-4 回归（12-13） | ✅ 基本过 | `[BUNDLE]` 齐全 / `armed=1` | 见下：26.2 缺「进世界」 |

> **S10 结果（2026-12-13，包 `6b3d251`，iPhone10,3 / 3GB）**：
> 包完整 ✅、pojav 开关链路 ✅、1.12.2 进主菜单且画面正常 ✅（`Reserved=32m`、`chosen=libmobileglues`）；
> 26.2 启动成功但**没进世界**（7/9，缺 `world` 与 120s）—— 补跑一次进世界即可闭环。
> 顺带修了判据：跨设备复跑时 `-Xmx` / 窗口尺寸 / 刷新率不再误判成 argv 回归。
>
> **本轮结论（2026-12-12）**：S1–S7、S9 全过；唯一未过项 S8 是**渲染器外部缺口**，
> 已外判给 mainline（`COMPAT-MATRIX.md` §2.1、`PHASE3-POJAV-WIRING.md` Gate 4 第 2 条）。
> 本分支剩下的动作只有两件：把独立修复（32m + front 顺序）合出去、决定双后端是否继续。

**每次测完固定留四样**，命名 `S{序号}-{版本}-{后端}-{渲染器}.txt`：

1. 导出的日志　2. 截图　3. 首行四元组 `version / backend / jre / renderer`　4. 失败时 `notes=[…]` 那行原文

---

## 13. 收工：把结果变成结论

回电脑上，一个目录里跑一遍全部判据（日志文件名按上表改名后）：

```bash
cd ~/Desktop/A2-20261211

# 1) 基线（S4 / S6 / S7 各一份）
for f in S4-*.txt S6-*.txt S7-*.txt; do
  echo "== $f"; python3 ~/Air2/scripts/check_baseline_log.py "$f" \
      --baseline B1 --argv-archive ~/Air2/docs/baseline/B1-2026-12-05-argv.txt | tail -3
done

# 2) 入口（S6 单独看一眼，脚本不判这个）
grep -h '\[RT-P1\] 入口=' S*.txt

# 3) 包内容 + 后端开关
grep -h '\[BUNDLE\]' S2-*.txt
python3 ~/Air2/scripts/check_pojav_log.py S3-*.txt --mode probe

# 4) sfpew
grep -h '\[A2-SFPEW\]' S8-*.txt
```

**然后只回答三个问题**（其余都是细节）：

1. 26.2 只换入口（JNI→JLI）能不能起？→ 决定 Phase 2 的优先级
2. 1.13–1.16.5 用 sfpew 能不能进主菜单？→ 决定老版本覆盖范围的说法
3. 基线有没有被本分支弄坏？→ 决定这个分支能不能合

---

## 14. 今天明确测不了的（别浪费时间找）

| 别找 | 为什么 |
|---|---|
| `[POJAV-BACKEND] launch` 行 | 协调方属 Phase 2（`A2LaunchRunner` 切到 `A2JvmHost`），还没做 |
| pojav 首启有画面 | 依赖 S7（`SurfaceViewController` 3826 行）接入，没接 ⇒ JVM 起得来也**必然黑屏** |
| 输入映射 / 手柄 | 依赖 S7 的控件层，顺序在后 |

> 这三条都不是 bug。今天在它们身上花的时间，都是把 S6 的时间挤掉。

---

## 附：判断口诀

```
S2 看 ok=1        → 包对不对
S4 看 9/9 + 46    → 基线还在不在
S6 看 入口=JLI    → 双后端第一层（★脚本不判这个，必须手 grep★）
S7 看 未设(自动)  → 开关切回来了没有
S8 看 已加载 path → sfpew 真的进来了没有
```
