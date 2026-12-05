# 适配台账

> 代码里每出现一处 `A2-ADAPT[reason]:`，本表就必须多一条；反之亦然。
> 由 `scripts/verify_backend_boundary.py` 的 R6 做**双向**校验（少一边就红）。
>
> 双向而不是单向的理由：只查「代码有没有标记」挡不住「台账记了、代码其实没改」。
> 单向台账半年后就是假的 —— 而它存在的全部意义，是让下一个人（或半年后的自己）
> 能判断「这行改动是必要的适配，还是当时图省事」。

## 当前状态

- 已搬入 Objective-C 文件：**9 个源文件**（`PLTaskStage` / `glfw_keycodes` /
  `ScreenUtils` / `LanPortDetector` / `McLanPortDetector`），全部零改动
- 已搬入 Java 文件：**30 个**（`net/kdt/**` 25 + `android/util/**` 5），
  改动 **1 处**（见下「Java 侧适配」）
- 适配标记（ObjC，R6 校验）：**0**
- 适配标记（Java，R6 暂不覆盖）：**1**

## 记录

| # | 文件 | 标记 | 不改会怎样 |
|---|---|---|---|
| — | — | — | —（隔离区内尚无 ObjC 适配条目） |

## Java 侧适配（★R6 暂不覆盖，人工维护★）

> 为什么单列：R6 只扫 `Air2/Player/Backends/Pojav/` 下的 `.m`，而 Java 侧在
> `JavaApp/src/pojav/`，不在扫描范围。这是**已知缺口**，不是「已经覆盖了」。
> 补法写在下面的待办里，但在补上之前，这一节靠人工保持准确。

| # | 文件 | 标记 | 不改会怎样 |
|---|---|---|---|
| J1 | `net/kdt/pojavlaunch/PojavLauncher.java` | `A2-ADAPT[platform-api]` | 上游直接写 `com.apple.eawt.Application.getApplication()`（macOS JDK 的类，想让 JRE8 走 Linux 分支）。iOS 内置 OpenJDK **没有这个包** ⇒ 不是运行期抛异常，是 `javac: package com.apple.eawt does not exist`，**整个 pojav jar 编不出来**。改成 `Class.forName(...).getMethod("getApplication").invoke(null)`，语义不变（失败仍被同一层 `catch (Throwable)` 吞掉） |

**待办**：把 `check_pojav_quarantine.py` 的扫描范围扩到 `JavaApp/src/pojav/`，
并让 R6 同时数 Java 侧标记 —— 两处都改了才算「覆盖」，只改一处会变成
「代码有标记、台账不数」，比现在更糟（会让人以为已经自动校验了）。

## reason 枚举（10 项，取自 ADR-026 决策 3）

| reason | 含义 | 典型例子 |
|---|---|---|
| `wiring` | 接线：调用点指向本仓组件 | `gJvmUsedInProcess` → `A2JvmHost` |
| `injection` | 装配：依赖由外部注入而非自建 | 崩溃捕获交回 `A2CrashGuard` |
| `datasource` | 数据来源换成本仓模型 | `A2JREManager` → `A2JavaRuntimeCatalog` |
| `logging` | 日志出口统一到 `A2Log` | `NSLog` → `A2Log` |
| `path` | 路径改由 `Core/Path` 解析 | 硬编码沙盒路径 |
| `vc-embed` | VC 嵌入方式改为本仓容器 | `presentViewController` → 容器嵌入 |
| `platform-api` | 平台 API 差异（iOS 版本/可用性） | `UIWindowScene` 取值 |
| `build` | 构建：文件归属、编译宏、链接项 | 加进独立 target |
| `header` | 头文件引用调整（含改名引入） | 换 include 路径 |
| `naming` | 仅重命名（避免与自研同名冲突） | `A2InputRouter` → `A2InputMap` |

## 不属于适配的改动（不要打标记）

- 修上游真实的 bug（那不是适配，是修 bug —— 单独提 commit 并在 commit message 里写清）
- 代码风格（格式化、重命名局部变量、调整注释排版）
- 「顺手优化」（本轮的明确目标是搬进来能跑，不是优化；优化留到后续单独重构）
