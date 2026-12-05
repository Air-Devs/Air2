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

- 状态：⏳ 待录（需真机，Phase 0 交付物）
- 用途：**唯一**能判定「自研后端没被改坏」的组合。任何 Phase 结束时 B1 必须与本次记录逐行一致。

```
[GATE] baseline=B1 version=26.2 backend=self jre=25 renderer=metallum
[GATE] world=<待填> first-frame=<待填> fps>=30 <待填>
[GATE] crash=<待填> log-empty=<待填>
[GATE] env-hash=<待填>
```

### B2 — 1.20.1 + mobileglues + java-21（待实测，**不作判据直到实测通过**）

- 状态：⏳ 待实测
- 规则：实测通过 ⇒ 升为判据；不通过 ⇒ 记为「已知不佳」，**不得**冒充回归判据。
  把本来就坏的当判据，等于把既有问题算到双后端头上，团队很快会开始忽略 Gate。

```
[GATE] baseline=B2 version=1.20.1 backend=self jre=21 renderer=mobileglues
[GATE] world=<待填> first-frame=<待填> fps>=30 <待填>
[GATE] crash=<待填> log-empty=<待填>
[GATE] env-hash=<待填>
```

### B3 — 1.16.5 / 1.12.2（Pojav 上线后才建立）

- 状态：⬜ 未建立（当前无可用路径：自研不支持 1.17 以下，JRE 档位也未验证）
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
| `[A2-LAUNCH] 自研链启动：entry=… argv=…` | 存在，且 argv 条数与上次记录一致 | 启动路径变了 |
| `[A2-LAUNCH] a2_launch_jvm_with_argv 返回 rc=` | 不出现（进程被游戏占住）或 `rc=0` | 非 0 ⇒ 建 VM/主类派发失败 |
| `[A2JVM] 建 VM 线程=大栈(8MB)` | 存在 | 线程策略被改 |
| `[RT-P1] classpath 通配展开` | 存在（lwjgl 版本目录） | 通配未展开 ⇒ 后续必 NoClassDefFoundError |

5. 填进 §二 的 B1 代码块（4 行，`<待填>` 全部替换）

### 4.4 录 B2（1.20.1）

同 B1，但：实例 **1.20.1** + 渲染器 **mobileglues** + JRE **java-21**。

> 规则提醒：B2 **实测通过才升为判据**。不通过就记成「已知不佳」，
> 不得用来判回归 —— 把本来就坏的当判据，等于把既有问题算到双后端头上。

### 4.5 录完做什么

把填好的 4 行提交到本文件（commit message 写 `docs(baseline): 录 B1`），
然后才允许动 Phase 2 里「改 `A2LaunchRunner` 调用点」这类会碰自研链的改动。

### 4.6 现在还不能验的（别白跑）

Phase 2 的 2.4–2.6（Pojav spike / 线程策略 / JVM-once 真机验证）**暂时验不了**：

- `A2JvmHost` 目前没有任何调用点（Phase 2 刻意只做新增，不动 `A2LaunchRunner`）；
- Pojav 源码还没搬够（Phase 3 才搬 `JavaLauncher`）。

所以这一趟真机**只做 4.3 与 4.4**。等 Phase 3 的 B-3 批次进来，再补 2.4–2.6。
