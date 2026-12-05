# 适配台账

> 代码里每出现一处 `A2-ADAPT[reason]:`，本表就必须多一条；反之亦然。
> 由 `scripts/verify_backend_boundary.py` 的 R6 做**双向**校验（少一边就红）。
>
> 双向而不是单向的理由：只查「代码有没有标记」挡不住「台账记了、代码其实没改」。
> 单向台账半年后就是假的 —— 而它存在的全部意义，是让下一个人（或半年后的自己）
> 能判断「这行改动是必要的适配，还是当时图省事」。

## 当前状态

- 已搬入文件：**0**（Phase 3.1：仅目录骨架，尚无上游源码）
- 适配标记：**0**

## 记录

| # | 文件 | 标记 | 不改会怎样 |
|---|---|---|---|
| — | — | — | —（尚无条目） |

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
