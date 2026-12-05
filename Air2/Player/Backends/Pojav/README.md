# Pojav 后端（隔离区）

本目录是 **Pojav 后端的物理隔离区**（ADR-026 / O5）。这里的代码来自上游快照，
不是本仓重写的。规矩只有一条，但它是硬的：

> **只允许经 `A2PojavBackend` facade 暴露。** 隔离区外的代码不得 import 这里的头，
> 也不得出现这里的符号。

这条由 `scripts/verify_backend_boundary.py`（`lint_structure.sh` 第 10 段）机器校验：
R1 隔离区符号、R2 隔离区上行依赖、R5 适配留痕、R6 台账双向。

---

## 上游

| 项 | 值 |
|---|---|
| 上游仓库 | `Air-Devs/Air2`（Pojav 后端线） |
| 快照分支 | `fix/logging-pojav-renderer` |
| 快照 commit | `1a6deae`（`docs(renderer): 渲染器开发者指南`） |
| 许可证 | GPL-3.0-or-later（与上游一致） |

**为什么是这个分支**：本仓的 Pojav 链上有多个分支（`feat/plugin-p1`、`fix/input-map` 等），
`fix/logging-pojav-renderer` 是其中**修复最全**的一份 —— 集齐 7 项关键修复
（`A2SafeSetenv` 16 处 vs p1 的 14 处；`Tools.java` 的 account 字段；`UIKit.java`
去掉硬编码包名；`MinecraftAccount` uniqueID 兜底等）。与 `feat/plugin-p1` 的
25 个 Java 类只差 3 个文件，而 3 个都是必要修复。

**为什么不用 submodule**：submodule 会把「上游随时可动」变成一种可能，
而这里的代码需要长期打本仓的补丁（`A2-ADAPT`）。源码复制 + commit pin 让
「基线是哪一天」有唯一答案，也让 `git bisect` 不会被 submodule 的历史割裂。

---

## 目录映射

搬入后在隔离区内保持**上游相对结构**，这样将来 diff 上游新版时，路径能一一对上：

| 隔离区内 | 上游路径 |
|---|---|
| `Context/` | `Air2/Player/Context/` |
| `Controls/` | `Air2/Player/Controls/` |
| `GameUI/` | `Air2/Player/GameUI/` |
| `Input/` | `Air2/Player/Input/` |
| `Renderer/` | `Air2/Player/Renderer/`（只取 Pojav 专有部分） |
| `Support/` | `Air2/Player/Support/`（只取 Pojav 专有部分） |

「只取 Pojav 专有部分」的判据见 `SOURCES.md`：同一路径下若本仓已有自研实现
（例如 `A2RendererCatalog`），**不搬**，改用接线适配（`A2-ADAPT[wiring]`）。

---

## 改动的规矩（ADR-026 决策 3）

**两级判据**，只有一句：

> **「不改就跑不起来 / 就越界」才改；「改了更好看 / 更短 / 更现代」不改。**

| ✅ 可改 | ⛔ 不可改 |
|---|---|
| 接线（调用点） | 启动算法 |
| 装配（依赖注入） | 渲染转发语义 |
| 数据来源（换成本仓模型） | 输入事件语义 |
| 日志出口 | 数据结构语义 |
| 路径 | |
| VC 嵌入方式 | |
| 平台 API | |
| 构建文件 | |
| 头文件引用 | |

### 搬运策略：保留接口，替换内脏

Pojav 对本仓没有的模型（`PLProfiles` / `PLPreferences` / `A2MemorySettings` /
`A2GameLaunchCoordinator` / `AmeLaunchProgress`）的引用**集中在少数符号上，
总数不到 100 处**（统计见 `SOURCES.md` §4）。

所以处理方式是**保留它们的接口、把内部实现接到本仓**，而不是把调用方改成自研 API：

- `PLProfiles.m` 内部改读本仓账号/实例模型 —— `JavaLauncher.m` 那 16 处调用一行不动；
- `AmeLaunchProgress.m` 内部转调 C 层 `a2_progress_*` —— 上报点一行不动；
- 只对**全局唯一设施**动调用方（`ameInstallCrashCapture` / `gJvmUsedInProcess` /
  `A2JITLauncher`），因为那些是「两份所有权」本身，留着就是留 bug。

代价是这些壳会长期存在。这是有意的：40 行的适配器，比改 100 处调用点小得多；
而且将来真要重写 Pojav 后端时，这些壳正好是切分点。

---

每处改动必须：

1. 在代码里打 `A2-ADAPT[reason]:` 标记，`reason` 取自 10 项枚举
   （`wiring` / `injection` / `datasource` / `logging` / `path` / `vc-embed` /
   `platform-api` / `build` / `header` / `naming`）；
2. 在 `PATCHES.md` 登记一行，写清「不改会怎样」。

lint 做**双向校验**：代码里 N 处标记 ⇔ `PATCHES.md` 里 N 条。少一边就红。
双向的理由很实际 —— 单向（只查代码有没有标记）挡不住「台账里记了、代码里其实没改」，
那种台账半年后就是假的。

---

## 明确不做（YAGNI）

- ❌ 不重写 Pojav 的启动算法（`JavaLauncher` 3508 行）—— 那是 Phase 3 之后的事，
  本轮目标是「搬进来能稳定跑」。
- ❌ 不统一两套控件的观感（代价已记在 ADR-026 的「后果」里）。
- ❌ 不把 Pojav 的 Java 类并进 `air2-launch.jar` —— 两套 `launch` 入口类同名，
  同 jar 会出现「谁在 classpath 前面谁赢」的隐式行为，且 CI 无法判定。
