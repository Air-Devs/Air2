# 真机测试单（有设备那天照这个做）

> **性质**：可执行操作单，不是计划。每一步都写了「怎么操作 / 通过判据 / 看哪行日志 / 失败归因到哪一层」。
> **对应判据**：`docs/PHASE3-POJAV-WIRING.md` §11 的 Gate 4。
> **写这份文档的原因**：设备回来那天，人一定记不住「先测哪个、什么算过」。现场推演必然走样。

---

## 0. 三句话先记住

1. **现在这个包装上设备，pojav 链一行都不会跑。** 不是配置问题，是代码事实：
   ```bash
   grep -rn "setEnablementProvider" Air2/ --include=*.m   # 只有 A2PojavBackend.m 自己
   grep -rn "A2PojavBackend alloc\|A2GameBackend>" Air2/ --include=*.m   # 0 命中
   ```
   ⇒ 门面永远返回 `Disabled`，且没有任何人实例化它。**所以 T0.2 不是"测"，是"补 20 行钩子"**。
2. **真机第一测不是 pojav，是 self 回归（T1）。** 本分支动过 `a2_launch.m` 的入口函数、加了 jar 进包。
   这条要是断了，后面所有"后端起不来"都是假故障，会白烧一轮。
3. **第一次 pojav 测试必须与 B1 同参**（26.2 + metallum + java-25）。换任何一个变量，
   差异就归因不到后端 —— 两个变量一起动，测出来的东西没有诊断价值。

---

## 1. 测序总表

| # | 测什么 | 前置 | 通过判据（一句话） | 归因层 | 估时 |
|---|---|---|---|---|---|
| T0 | 打出"可测的包" | 无（离线） | 包内四套 JRE + sfpew + pojav 三件套 | 打包 | 0.5 天 |
| T1 | **self 回归 26.2**（B1） | T0 | `check_baseline_log.py` 8/8 PASS，argv=46 | 自研链 | 10 min |
| T2 | self 回归 1.12.2（lwjglx） | T0（需 java-8） | 进主菜单 | 低版本链 | 15 min |
| T3 | 最小可见性钩子（代码） | 无 | `statusLine` 出 `wired=YES armed=1` | App 层 | 0.5 天 |
| T4 | **pojav 首启 · P1（JVM 起来）** | T3 | `[POJAV-BACKEND] outcome=0` | 门面/native | 30 min |
| T5 | pojav 首启 · P2（有画面） | T4 + S7 | 进主菜单 | surface | 未定 |
| T6 | 1.13.2 / 1.14.4 / 1.16.5 | T0 + T3 | 进主菜单 + `[A2-SFPEW] 已加载` | 渲染器 | 1 天 |
| T7 | 120s 心跳 + 稳定性套餐 | T4 | 无崩溃、存活 120s | 运行期 | 0.5 天 |

> ★T4 和 T5 必须分开立项★。S7（`SurfaceViewController` 3826 行）没接，JVM 起得来也**必然没画面**。
> 合成一条的话，设备回来测一轮只会得到"黑屏"，然后误判成后端坏了。

---

## 2. T0：打出「可测的包」（离线，现在就能做）

### T0.1 sfpew 进包 ★1.13–1.16.5 的唯一前置★

现状：`Libraries/Frameworks/sfpew/libSimpleFPEWrapper.dylib`（6.5 MB）随仓，但打包脚本两个通配
（`Renderers/*.dylib`、`Frameworks/lib*`）都不覆盖 `Frameworks/sfpew/` 这一层子目录。

- [ ] 打包脚本加一条 glob，**落点仍是 `Frameworks/`（平铺）**
      原因：`a2_sfpew_host_load(frameworksPath)` 传的就是 `<App>/Frameworks`（见 `a2_sfpew_host.h` 参数注释）。
- [ ] CI 加包内断言：`Payload/Air2.app/Frameworks/libSimpleFPEWrapper.dylib` 存在且 > 1 MB
- [ ] 跑 `python3 scripts/verify_pbxproj.py` 确认工程未破

> 纠正一条旧口径：`docs/COMPAT-MATRIX.md` §1 写「sfpew 本体代码零引用」，这是错的。
> 实测 `A2RendererCatalog` 已注册该候选、`A2DefaultRendererForVersion` 已有独立的 sfpew 档位、
> `a2_sfpew_host` 已有加载/compat 层、`A2LaunchRunner` 已下发 compat 开关。
> **接线早就做完了，缺的只有「进包」这一件。** 这条口径不改，真机上会误判成"整条没做"而跳过测试。

### T0.2 pojav 三件套在包里

- [ ] `Air2/Java/air2-launch.jar`、`air2-pojav-core.jar`、`air2-lwjgl-patch.jar` 三者都在
      （`Build Java Launch Core` 阶段已带 `verify-pojav` 前置，产物 66 KB）

### T0.3 四套 JRE ★别只 stage 25★

`scripts/stage_runtime.sh` 默认只 stage `java-25-openjdk`，8/17/21 要 `A2_JRE_EXTRA` 手工补。

| 要测的版本 | 需要 | 缺了会怎样 |
|---|---|---|
| 26.2 / 26.3 / 1.21.11 | java-25 | — |
| 1.13.2 / 1.14.4 / 1.16.5 | **java-8** | 在 JRE 闸门被挡，日志是"未内置"，不会崩 —— 很容易被误读成"后端不支持" |
| 1.17 / 1.20.1 | java-17 / java-21 | 同上 |

- [ ] `ls Payload/Air2.app/java_runtimes/` 看到 4 个目录

### T0.4 装包与采证通道

- [ ] 未签名 IPA 自行签名安装；StikDebug 开 JIT
- [ ] 确认能导出日志：**设置 → 关于 → 日志 → 导出**（`A2LogViewController.m:47`）

---

## 3. T1：self 回归 26.2（10 分钟，**先做这条**）

**为什么先做**：本分支改了 `Air2/Bridge/A2JvmHostNative.m`（新增 `ops.forceEntry`）、
`Natives/Context/a2_launch.m`（拆成 impl + 两个一行包装）、`gen_xcodeproj.py`（多一个编译阶段）。
这三处都在 self 链上。它们要是把 B1 弄歪了，**整套测试的前提就没了**。

**操作**：冷启动 → 选 26.2 实例（metallum + java-25）→ 启动 → 进主菜单 → 导出日志

**通过判据**（一条命令，不用人肉 grep）：

```bash
python3 scripts/check_baseline_log.py <导出的日志> \
    --baseline B1 --argv-archive docs/baseline/B1-2026-12-05-argv.txt
# 期望：8 项全 PASS
```

| 锚点 | 期望值 | 变了说明什么 |
|---|---|---|
| `[GATE] baseline=B1 version=26.2 backend=self jre=25 renderer=metallum` | 逐字 | 实例配置不对，这份日志不能当 B1 |
| `[A2-LAUNCH] 自研链启动：… argv=46 条` | **46** | 入口函数改动带进了参数 —— 查 S4 的包装层 |
| `[A2JVM-DIAG] argv 共 45 条` | **45** | 同上（45 options + mainClass） |
| `[RT-P1] classpath 对齐(R4 == margv 展开)：5 条` | **5** | 通配没展开 ⇒ 后续必 `NoClassDefFoundError` |
| 建 VM 线程 | 大栈 8MB | 线程策略被动了 |
| `a2_launch_jvm_with_argv` rc | `0` | 建 VM 失败 |
| 首帧 / 进世界 | 有 | — |
| 存活 | ≥ 120s | 只记"能进"，不记"稳" |

**失败归因**：

- **没有 `[A2-LAUNCH]` 行** ⇒ UI → 启动链断在启动前，与后端无关
- **argv ≠ 46** ⇒ S4 的包装层塞了参数，`git diff merge14-mainline -- Natives/Context/a2_launch.m` 逐行看
- **有 argv、rc≠0** ⇒ 建 VM 失败，看 `[A2JVM]` 紧随其后的 `dlerror` 原文
- **rc=0 但无首帧** ⇒ 渲染器/Metal 层，不是本轮改动

---

## 4. T2：self 回归 1.12.2（lwjglx）

**为什么**：Gate 4 第 3 条明确要求「1.12.2 的 self 回归不受影响」。它是唯一走 lwjglx 的档位，
与 26.2 的 JNI 路径不是同一条 —— 只测 26.2 覆盖不到。

- [ ] 1.12.2 + gl4es 家族（或默认档）+ **java-8** → 进主菜单
- [ ] 日志有 `[A2-GL2]` 段（1.12 及以下默认启用自研 GL2 抢占）

**失败归因**：卡在"未内置 java-8" ⇒ T0.3 没做全，不是回归问题。

---

## 5. T3：最小可见性钩子（代码，无设备也能写）

没有这一步，T4/T6 全部测不到东西。三处，总共 20–40 行，**不碰 self 链**：

- [ ] **注入点**：App 启动处调 `[A2PojavBackend setEnablementProvider:^BOOL{ return 设置项 backend.pojav.enabled; }]`
      —— 设置项**默认 NO**（ADR-031 的纪律：默认关，生产行为逐字不变）
- [ ] **实例化点**：一个诊断入口（设置 → 关于 → 诊断 里加一行"尝试 Pojav 后端"），
      只在 Debug 构建可见，构造 `A2PojavBackend` 并调 `launchWithRequest:`
- [ ] **自证**：`statusLine` 必须打出 `[POJAV-BACKEND] wired=YES armed=1`；`armed=0` 说明 provider 没生效或返回 NO

**为什么不做成"自动选后端"**：那属于 Phase 2（`A2LaunchRunner` 调用点切换），一旦有 bug 影响**所有版本**，
与本轮"稳"的目标相反。诊断入口是"手动、可回滚、零生产影响"的最小形态。

---

## 6. T4：pojav 首启 · P1（只判"JVM 起来"）

**参数必须与 B1 完全一致**：26.2 + metallum + java-25。唯一变量是后端。

- [ ] 打开 `backend.pojav.enabled` → 从诊断入口启动 26.2

**通过判据（P1，不需要画面）**：

| 锚点 | 期望 | 说明 |
|---|---|---|
| `[POJAV-BACKEND] wired=YES armed=1` | 有 | 门面被真正打开 |
| `[POJAV-BACKEND] launch argc=N env=M entry=jli outcome=0` | `outcome=0` | 0 = OK |
| `[POJAV-MEM]` 判据行 | 有，且 `effectiveHeapMB` 不超设备 | 预算投影生效 |
| `[POJAV-PROFILE] src(javaVersion)=` | 有 | 取值优先级走的是我们的投影，不是上游死代码 |
| 无 `EXC_BAD_ACCESS` / `Fatal error` | — | — |

**失败归因表（这张表就是 T4 的全部价值）**：

| 现象 | 归因 | 下一步 |
|---|---|---|
| `wired=YES armed=0` | provider 未生效 / 设置项读的是旧值 | 查设置项 key 与读取时机 |
| `outcome=-15` | 强制 JLI 但该版本不支持（fail closed，不回退） | 看 capabilities 的 `javaMajors` 是否含 25 |
| `outcome=-16` | entryPolicy 非法 | 桥接层枚举没有逐值对齐（有 `_Static_assert` 钉着，理论上不会） |
| `outcome=AlreadyCreated` | 本进程已建过 VM —— **不是 bug** | 必须显示"请重启"，**不能原地重试**（单测已钉） |
| 有 `argc` 但立刻崩 | argv/classpath 组装 | 把 `notes=[…]` 原文保存，与 B1 的 45 条逐项比 |
| 一切正常但**没画面** | **预期**，S7 未接 | 走 T5，不要当后端故障 |

---

## 7. T5：pojav 首启 · P2（有画面）

前置是 S7：`SurfaceViewController`（3826 行）按 ADR-028 接入，控件层只许出现主线 `A2GameControlsView`。

- [ ] 首帧显示
- [ ] 控件层 view 类名 = `A2GameControlsView`（不是 Pojav 版 `A2ControlLayout`）
- [ ] 触摸/键盘事件有响应

这条**没有设备就无法判对错**，代码写得再多也只是未验证面积。

---

## 8. T6：1.13.2 / 1.14.4 / 1.16.5（Gate 4 第 2 条）

**双重闸门**：后端就绪（✅）+ 渲染器（T0.1 sfpew 进包）。

- [ ] 实例里**显式选 SFPEW**（默认推导不会自动选它：`A2DefaultRendererForVersion` 只在
      "实例显式选了 SFPEW 且 ≤1.16" 时才给这个档位）
- [ ] JRE 选 java-8
- [ ] 启动

**通过判据**：

| 锚点 | 期望 | 缺了说明 |
|---|---|---|
| `[A2-SFPEW] …已加载 path=…/Frameworks/libSimpleFPEWrapper.dylib 符号 gl=N egl=3` | 有 | — |
| `包内缺 Frameworks/libSimpleFPEWrapper.dylib` | **不应出现** | T0.1 没做 |
| `dlerror` 原文 | **不应出现** | @rpath 依赖缺（sfpew 依赖 ANGLE 的 `libEGL.framework`） |
| `SFPEW_EGL` | 指向包内 ANGLE | 指到 `libEGL.so` ⇒ 上游默认值没被覆盖 |
| 进主菜单 | 是 | — |

**这一段失败不要记到双后端账上**：根因是渲染器覆盖，见 `docs/COMPAT-MATRIX.md` §2.1。

---

## 9. T7：心跳与稳定性套餐（"稳"这一条的实证）

单次进游戏只证明"能跑"，不证明"稳"。按顺序做，每项都导出日志：

- [ ] 存活 120s（B2 判据，`--min-alive 120`）
- [ ] 冷启动 ×5（同实例连续 5 次）：观察第 2 次起是否出现状态残留
- [ ] 后台 → 前台 ×3：切出 30s 再回
- [ ] 杀进程 → 重进：实例目录不残留锁文件
- [ ] 低内存：开 10 个 App 再回来，看 `[POJAV-MEM]` 是否被 `clampedByCeiling` 压到、是否 OOM
- [ ] **连续点两次启动**：第二次必须出"请重启 App"，**不能**原地重建 VM

---

## 10. 采证规范（否则测了等于没测）

每次测完固定留四样，命名 `T{序号}-{版本}-{后端}-{渲染器}.txt`：

1. 导出的日志（设置 → 关于 → 日志 → 导出）
2. 截图（主菜单或失败页）
3. 首行四元组：`version / backend / jre / renderer`
4. 若失败：`[POJAV-BACKEND] … notes=[…]` 那一行的**原文**

> 为什么这么严：B1 的判据本身就是这四行头（`[GATE] baseline=B1 version=… backend=… jre=… renderer=…`）。
> 少一样，这份日志就不能当基准，下次还得重测。

---

## 11. 没有设备时还能推什么（按性价比排序）

| # | 动作 | 离线判据 | 动 self 链？ | 价值 |
|---|---|---|---|---|
| **D1** | **sfpew 进包**（T0.1） | CI 包内清单断言 + `verify_pbxproj.py` | 否 | ★最高★ 唯一能**实质**解除 Gate 4 第 2 条一道闸门的动作，且一行 glob |
| **D2** | 最小可见性钩子（T3） | 单测：provider=nil/NO/YES 三态 `statusLine` | 否 | 设备回来后**立刻能测**，省掉一轮往返 |
| **D3** | pojav 日志判读器 | 用 T4 的锚点表写成脚本（仿 `check_baseline_log.py`） | 否 | 真机一轮就能判对错，不用回来人肉看 3000 行 |
| **D4** | 诊断包 CI（四套 JRE + sfpew） | workflow_dispatch 出包 + 包内断言 | 否 | 设备回来当天直接装，不等打包 |
| **D5** | S3：两个壳转调（`PLPreferences`/`PLProfiles`） | `grep -c "writeToFile\|NSUserDefaults"` 不增加 | 轻微（偏好读法） | 中：解 ADR-029，但真机前不动更稳 |
| **D6** | 单测扩容（argv 边界 / 内存极端值） | 断言数增加、FAIL=0 | 否 | 低但免费 |

**做完 D1–D4 就到墙了。** 之后继续写只会增加未验证代码面积，不会提高"一遍过"的概率 ——
因为剩下的对错只能由真机回答。

### 停止线（现在**不要**做）

| 不做 | 原因 |
|---|---|
| Phase 2：切 `A2LaunchRunner` 调用点 | 动 self 链，bug 影响**所有版本**，与本轮"稳"相反 |
| S7：`SurfaceViewController` 接入 | 3826 行，无设备无法判对错 ⇒ 纯未验证面积 |
| 输入映射（`A2InputMap` sink） | 依赖 S7 的控件层，顺序在后 |

---

## 12. 一页速查

```
有设备：T0 打包 → T1 26.2 回归(10min) → T2 1.12.2 → T3 钩子 → T4 26.2 pojav 同参 → T6 1.13/1.14/1.16 → T7 稳定性
没设备：D1 sfpew 进包 → D2 钩子 → D3 日志判读器 → D4 诊断包 CI → 到墙
判据：check_baseline_log.py（self）/ [POJAV-BACKEND] outcome=0（pojav P1）/ [A2-SFPEW] 已加载（1.13-1.16）
```
