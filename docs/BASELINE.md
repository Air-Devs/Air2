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
