# 稳定性基线（BASELINE）

> 本文件回答一个问题：**「没坏」是什么意思。**
> 没有「改之前长什么样」，后面每一次「没回归」都只是主观判断。
> 双后端改造（ADR-026）的每一个 Gate 都要与这里的条目逐行比对。

---

## 一、本地可执行判据（每台开发机 / CI 都跑）

四条命令，全绿才允许开始改代码。**红着开工等于把既有缺陷记到自己账上。**

| # | 命令 | 判据 | 基线值（2026-12-05，`feat/dual-backend`） |
|---|---|---|---|
| L1 | `bash scripts/lint_structure.sh` | 退出码 0 | ✅ 0（修复前为 1，见下方清账） |
| L2 | `python3 scripts/check_imports.py` | 退出码 0 | ✅ 0（修复前为 1） |
| L3 | `make -C JavaApp verify` | 退出码 0，且 `net/kdt/pojavlaunch` 命中 = 0 | ✅ 0，命中 0 |
| L4 | `python3 tests/Input/run_input_mapping_tests.py` | 退出码 0 | N/A —— 该分支无此文件（输入统一在 Phase 6） |

### 开分支时的清账记录（2026-12-05）

`merge14-mainline` 上交过来时 L1/L2 是红的，且都不是本次改造引入的。为了让哨兵可信，
先单独修工具与依赖，再开工（三个独立提交，与业务逻辑无关）：

| 红项 | 真因 | 处置 |
|---|---|---|
| 「未登记的顶层目录: Air2JITHelper」 | 该目录（JIT appex 源码）早就在仓里，`ARCHITECTURE.md` 与脚本白名单都漏登记 | 登记文档 + 白名单 |
| 「A2PluginBootGuard.h 声明了 init 但未实现」 | 检查器误报：`- (instancetype)init NS_UNAVAILABLE;` 的语义就是故意不实现 | 检查器跳过 `NS_UNAVAILABLE` |
| 变量声明顺序 1 处误报（`A2HomeLayout.m:1196`） | 检查器 bug：类方法里声明的变量，方法起点只按 `- (` 找，落到文件前面某个实例方法上 | 取离声明最近的方法起点（`- (` / `+ (`） |
| block 循环引用 1 处误报（`A2RuntimeSettings.m:159`） | 检查器 bug：只认 `= ^{`，带参数的 `= ^(BOOL){` 被跳过并错抓后面某个 block | 两种写法都识别 |
| 「组件间缺失 import」32 处 | 25 处真需求（靠传递引入）+ 7 处注释里提到类型名 | 剥注释后补齐 25 处显式 `#import` |
| 「命中系统 ActionSheet 1 处」（`A2LauncherViewController.m:478`） | 违反 ADR-010 口径：二级选择界面必须用 `A2OptionSheet` | 改用 `A2OptionSheet` |

> 哨兵规则：**今后 L1/L2 变红 = 一定是本轮改动引入的**。不允许「先合了再修」，
> 也不允许把红项记录成「已知」后继续——那会让这个文件失去意义。

---

## 二、真机基线（每项 4 行，固定格式便于机器比对）

判据行直接贴真机日志；`env-hash` 取环境变量排序后的 sha1，用于确认两次对比是同一套环境。

```
[GATE] baseline=B1 version=26.2 backend=self jre=25 renderer=metallum
[GATE] world=entered first-frame=1 fps>=30 stable=120s
[GATE] crash=0 log-empty=0
[GATE] env-hash=<sha1 of sorted env>
```

### B1 — 26.2 + metallum + java-25（**主判据**，自研链路不得回归）

- 状态：🟡 **启动链与进世界已验；120 秒稳定性与帧率未采集**（2026-12-05 17:58，`feat/dual-backend @ 6e33ed8`）
- 用途：**唯一**能判定「自研后端没被改坏」的组合。任何 Phase 结束时 B1 必须与本次记录逐行一致。

```
[GATE] baseline=B1 version=26.2 backend=self jre=25 renderer=metallum
[GATE] world=entered first-frame=1 fps>=30 unmeasured stable=42s
[GATE] crash=0 log-empty=0
[GATE] env-hash=526aeaa1b7d1991ff2abb827ee508bb136ffa20d
```

> `stable=42s`：日志在游戏存活 42 秒时结束（`[A2-HB] 存活 42s`），未达到 120 秒判据。
> 这条**不能**记成通过——启动成功与「稳定 120 秒」是两件事，混在一起会让下一次
> 真正的回归失去参照。补录只需重跑 4.3 第 2 步，其余字段不变。

**实测证据（2026-12-05，iPad14,6 / iOS 16.1.1）**

| 环节 | 证据行 | 结果 |
|---|---|---|
| 点启动 | `[A2-LAUNCH] tap：启动链开关=开 版本=26.2` | 17:58:56.142 |
| 兼容闸门 | `[A2-COMPAT] ✅ libmetallum.dylib × 26.2 × java-25 通过闸门（glClass=1 needJRE=25 wantsModernGL=1）` | 通过 |
| 建 VM | `[A2JVM] 建 VM 线程=大栈(8MB)` + `R5 JNI_CreateJavaVM 返回 rc=0` | rc=0，耗时约 1.9s |
| argv | `[A2-LAUNCH] 自研链启动：entry=… argv=46 条` / `[A2JVM-DIAG] argv 共 45 条` | 46 = 45 options + mainClass |
| classpath 形态 | `[RT-P1] 参数就绪：… classpath=5 条 form=A programArgs=2` | form A（`-Djava.class.path=`，由 native `a2_argbuilder` 从 `-cp` 折叠） |
| 首帧 | `[06:59:02] [Render thread/INFO]: Setting user: twoyears666` → `Using graphics backend Metal` | 有 |
| 进世界 | `Preparing spawn area: 16%` → `Loaded 2 advancements` → 相机位置 `(41.31, 88.79, 3.85)` | 已进入 |
| 存活 | `[A2-HB] 存活 42s（main 线程=1）` | 42s（未达 120s） |

**本次日志里的已知噪点（不是回归，下次不要当新 bug 查）**

| 现象 | 性质 | 处置 |
|---|---|---|
| `There is an incompatible JNA native library … Expected: 7.0.4 Found: 6.1.6` | 既存：包内 `libjnidispatch.jnilib` 是 6.1.6；MC 只在内置 `SystemReport` 里读硬件信息，`ignoreErrors` 已吞掉 | 不拦路；等 Phase 6 统一升级，别在双后端里顺手改 |
| `[MetallumAgent] ensureSpvcLibraryConfigured failed: ClassNotFoundException: MetalNativeBridge` | 既存：premain 阶段 metallum 自身类还没进游戏类加载器；随后 `FIX461 root fallback` 接管 | 不拦路 |
| `[shaderc-sandbox] sandbox exhausted 2 attempts -- falling back to in-process compile` | 既存：子进程编译超时后走进程内兜底 | 不拦路 |
| `[A2-SHADER-BRIDGE] proj 仍不可用（已跑 120 帧）` | **正常**：26.x 的 proj 在 `CameraRenderState.projectionMatrix`，要等 `renderLevel` 才产出；06:59:32 已 `proj 来源就位` | 不要改判据 |
| `[A2-StallWatchdog] 第 N 次线程栈（15s×N）` | **不是卡死判定**：`A2Entry.startStallWatchdog()` 无条件每 15s 打一次、共 10 次 | 看到栈≠崩溃，只看 `main`/`Render thread` 是否停在锁上 |

**与上次（待补）对比时的固定锚点**

```
[A2-LAUNCH] 自研链启动：entry=dev.airdevs.air2.launch.A2Entry plan=air2-launch-plan.json argv=46 条
[RT-P1] R3 JavaVMInitArgs: nOptions=45 ignoreUnrecognized=1
[A2JVM] 建 VM 线程=大栈(8MB)
[A2-LAUNCH] a2_launch_jvm_with_argv 返回 rc=0
```

**45 条 options 已原样存档**：`docs/baseline/B1-2026-12-05-argv.txt`（一行一条，去掉日志前缀，
未做任何改写）。用途只有一个——Phase 2 把 `A2LaunchRunner` 的建 VM 调用切到
`A2JvmHost` 之后，逐条 diff 这份清单，证明「换入口没换命令行」。

```bash
# 切换后重新抓一份，和存档逐条比
diff <(grep -E '^\[RT\] \[A2JVM-DIAG\]   \[' lastlog.txt | sed -E 's/^.*\[[0-9]+\] //') \
     docs/baseline/B1-2026-12-05-argv.txt
```

**classpath 顺序是 B1 的一部分（2026-12-12 补记）**

存档第 45 条（`-Djava.class.path=`）的顺序是
`air2-launch.jar → air2-lwjgl-patch.jar → air2-ownglfw.jar → lwjgl-341/*`。
这个顺序**不是**无关细节：两个 jar 都提供 `org.lwjgl.glfw.GLFW`，26.2 的
`NativeLibrariesBootstrap.loadGlfw` 在类链接期调 `GLFW.getLibrary()`，
而只有补丁 jar 有这个方法 ⇒ 自研 GLFW 在前时 26.2 抛
`NoSuchMethodError`（真机 2026-12-12，`0484582`）。

- 12-06 为 1.12.2 的 lwjglx 档把顺序全局翻成「自研在前」，26.2 未复测
  ⇒ **12-06 ~ 12-12 期间 B1 实际是破的**，本文件却一直写着「已验」。
- 现在按档分流（ADR-035），B1（`lwjgl-341`）回到「补丁在前」。
- 以后每次录 B1，除了 argv 条数，**再看一眼 `[A2-FRONT]` 行**：
  `[A2-FRONT] 顺序=patch→ownGlfw（lwjglDir=lwjgl-341）`。
  这行缺失或写成 `ownGlfw→patch` ⇒ 不是 B1 的形状，别把结果记成「B1 未回归」。

### B2 — 1.20.1 + mobileglues + java-21（待实测，**不作判据直到实测通过**）

- 状态：⏳ 待实测（2026-12-05 收到一份 `lastlog1.20.1.txt`，但**只到主页上屏即结束**，
  没有 `[A2-LAUNCH] tap` 行 ⇒ 未点启动，不能算一次录制）
- 规则：实测通过 ⇒ 升为判据；不通过 ⇒ 记为「已知不佳」，**不得**冒充回归判据。
  把本来就坏的当判据，等于把既有问题算到双后端头上，团队很快会开始忽略 Gate。

```
[GATE] baseline=B2 version=1.20.1 backend=self jre=21 renderer=mobileglues
[GATE] world=<待填> first-frame=<待填> fps>=30 <待填>
[GATE] crash=<待填> log-empty=<待填>
[GATE] env-hash=<待填>
```

### B3 — 1.16.5 / 1.12.2（Pojav 上线后才建立）

- 状态：⬜ 未建立（1.12.2 已有自研 lwjglx 路径、1.16.5 仍需 Pojav；两段均未录基线）
- 建立时机：Phase 4 旧版本启动闭合通过后，作为 Pojav 链路的回归判据。

---

## 三、与 `docs/COMPAT-MATRIX.md` 的关系

`COMPAT-MATRIX.md` 记「静态判断能不能跑」，本文件记「真机跑过没有」。
两者冲突时**以本文件为准**——静态判断只是候选，真机跑通才算数。

---

## 四、怎么录（操作单）

> 这一节是为了让「上真机」那一趟尽量一次做完。基线没录之前，任何「没回归」
> 都只是感觉；而真实情况是——没写清步骤，人到了设备前会临时决定，然后漏项。

### 4.1 拿包

CI 的 `build` job 产出未签名 IPA，artifact 名 **`Air2-IPA`**：

```
https://github.com/Air-Devs/Air2/actions/workflows/build.yml  →  某次 run  →  Artifacts
```

用 AltStore / Sideloadly / TrollStore 自签安装（CI 侧 `CODE_SIGNING_ALLOWED=NO`，产物未签名）。

### 4.2 取日志

三条路，任选：

| 方式 | 操作 | 说明 |
|---|---|---|
| App 内 | 设置 → 关于 → 日志 | 最快，可直接搜关键字 |
| 文件 App | 「我的 iPhone → Air2 → lastlog.txt」 | `UIFileSharingEnabled` 已开；适合整份导出 |
| 控制台 | macOS「控制台」app 选设备 | 崩溃时的栈只能在这里看 |

判据行都在 `Documents/lastlog.txt`（`A2Log` 行与 native/NSLog 行都写这一份）。

### 4.3 录 B1（主判据）

1. 装包 → 建/选一个 **26.2** 实例 → 渲染器选 **metallum** → JRE 确认是 **java-25**
2. 点启动，进入世界，站着别动 **至少 120 秒**
3. 观察：首帧出现、帧率稳定（≥30）、无闪退
4. 取日志，按下表 grep：

| 判据行 | 期望 | 不满足说明什么 |
|---|---|---|
| `[A2-LAUNCH] 自研链启动：entry=… argv=…` | 存在，且 argv 条数与上次记录一致（B1 = **46**） | 启动路径变了 |
| `[A2-LAUNCH] a2_launch_jvm_with_argv 返回 rc=` | 不出现（进程被游戏占住）或 `rc=0` | 非 0 ⇒ 建 VM/主类派发失败 |
| `[A2JVM] 建 VM 线程=大栈(8MB)` | 存在 | 线程策略被改 |
| `[RT-P1] classpath 对齐(R4 == margv 展开)：N 条` | 存在，B1 = **5 条** | 通配未展开 / argv 与 R4 输入不是同一份 ⇒ 后续必 NoClassDefFoundError |
| `[RT-P1] 参数就绪：… classpath=5 条 form=A` | `form=A`（`-Djava.class.path`） | 变成 `form=B` ⇒ native 侧折叠逻辑被改 |

> 上一版第 4 行写的是「`[RT-P1] classpath 通配展开`」，**这句在真机日志里从未出现**，
> 照着它 grep 只会得到"缺失"再被误判成回归。已按 2026-12-05 的实测日志更正。

5. 填进 §二 的 B1 代码块（4 行，`<待填>` 全部替换）

### 4.4 录 B2（1.20.1）

同 B1，但：实例 **1.20.1** + 渲染器 **mobileglues** + JRE **java-21**。

> 规则提醒：B2 **实测通过才升为判据**。不通过就记成「已知不佳」，
> 不得用来判回归 —— 把本来就坏的当判据，等于把既有问题算到双后端头上。

### 4.5 用脚本判（推荐，别靠眼睛）

```bash
python3 scripts/check_baseline_log.py lastlog.txt --baseline B1 \
    --argv-archive docs/baseline/B1-2026-12-05-argv.txt
```

判据与 4.3 的表格**同源**（改表格就要改脚本，否则等于有两套判据）。退出码 0 才算录成。
脚本只给两种结论，别混着理解：

| 结论 | 含义 | 该做什么 |
|---|---|---|
| 这次录制**不成立**（缺前提） | 没点启动 / 没进世界 —— 日志根本不是一次录制 | 重跑，不要分析 |
| 录制成立，**未达判据** | 跑起来了，但存活不够或崩溃了 | 补时长或修问题，**不得**记成通过 |

`--self-test` 是它的自测（lint 第 11 段会跑）：全绿 / 存活不足 / 没点启动 / 没进世界
四个样本都要判对，否则说明判据脚本自己坏了。

### 4.6 录完做什么

把填好的 4 行提交到本文件（commit message 写 `docs(baseline): 录 B1`），
然后才允许动 Phase 2 里「改 `A2LaunchRunner` 调用点」这类会碰自研链的改动。

### 4.7 现在还不能验的（别白跑）

Phase 2 的 2.4–2.6（Pojav spike / 线程策略 / JVM-once 真机验证）**暂时验不了**：

- `A2JvmHost` 目前没有任何调用点（Phase 2 刻意只做新增，不动 `A2LaunchRunner`）；
- Pojav 源码还没搬够（Phase 3 才搬 `JavaLauncher`）。

所以这一趟真机**只做 4.3 与 4.4**。等 Phase 3 的 B-3 批次进来，再补 2.4–2.6。
