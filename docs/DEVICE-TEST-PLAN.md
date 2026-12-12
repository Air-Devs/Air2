# 真机测试单（有设备那天照这个做）

> **性质**：可执行操作单，不是计划。每一步都写了「怎么操作 / 通过判据 / 看哪行日志 / 失败归因到哪一层」。
>
> ★**设备在场时请翻 `docs/DEVICE-TEST-RUNBOOK.md`**★：那是把本文按现场时间顺序压成的
> S1–S9 步骤卡（含「先开自研链开关」这类现场才会踩的坑）。本文保留全部判据与归因，作查阅用。
> **对应判据**：`docs/PHASE3-POJAV-WIRING.md` §11 的 Gate 4。
> **写这份文档的原因**：设备回来那天，人一定记不住「先测哪个、什么算过」。现场推演必然走样。

---

## 0. 四句话先记住

1. **pojav 门面仍然不会真启动**（协调方属 Phase 2，日志里不会有 `[POJAV-BACKEND] launch` 行 ——
   ★这不是 bug，别白找★）。但**「双后端」的第一层现在就能测**：两条链真正的差别是
   **JVM 入口**（`JNI_CreateJavaVM` vs `pJLI_Launch`），而入口本来就是现成开关。
   ⇒ 设置 › 诊断 › 游戏后端 › **「JVM 入口」三态行**，切到「强制 JLI」就能测（T8）。
2. **真机第一测不是入口，是 self 回归（T1）。** 本分支动过 `a2_launch.m` 的入口函数、加了 jar 进包、
   改了「sfpew 进包」。这条要是断了，后面所有"起不来"都是假故障，会白烧一轮。
3. **第一次入口实验必须与 B1 同参**（26.2 + metallum + java-25）。换任何一个变量，
   差异就归因不到入口 —— 两个变量一起动，测出来的东西没有诊断价值。
4. **装完包先点「包内自检」**（T3）。重签与 IPA 传输都会静默改变包内容（dylib 签名不匹配、
   `.framework` 目录被丢），症状与"后端写错了"几乎一样，而答案只需要列一下包里有什么。

---

## 1. 测序总表

| # | 测什么 | 前置 | 通过判据（一句话） | 归因层 | 估时 |
|---|---|---|---|---|---|
| T0 | 打出"可测的包" | 无（离线） | 包内四套 JRE + sfpew + pojav 三件套 | 打包 | 0.5 天 |
| T1 | **self 回归 26.2**（B1） | T0 | `check_baseline_log.py` 9/9 PASS，argv=46 | 自研链 | 10 min |
| T2 | self 回归 1.12.2（LWJGL 3.3.3 + lwjglx） | T0（需 java-8） | 进主菜单 | 低版本链 | 15 min |
| T3 | **包内自检**（App 内点一下） | T0 | `[BUNDLE] ok=1 required=5/5` | 包内容 | 1 min |
| **T8** | ★**现代版本强制 JLI**（双后端第一层）★ | T1 | `[RT-P1] 入口=JLI` + 进主菜单 | native 入口 | 10 min |
| T6 | 1.13.2 / 1.14.4 / 1.16.5 | T0（含 java-8） | 进主菜单 + `[A2-SFPEW] 已加载` | 渲染器 | **⛔ 外判**（2026-12-12 真机未过 → 归 mainline 修 sfpew，本仓跟版搬入） |
| T4 | **pojav 首启 · P1（JVM 起来）** | ★Phase 2 协调方（未做）★ | `[POJAV-BACKEND] outcome=0` | 门面/native | Phase 2 后 30 min |
| T5 | pojav 首启 · P2（有画面） | T4 + S7 | 进主菜单 | surface | 未定 |
| T7 | 120s 心跳 + 稳定性套餐 | T8 或 T6 | 无崩溃、存活 120s | 运行期 | 0.5 天 |

> ★T4 和 T5 必须分开立项★。S7（`SurfaceViewController` 3826 行）没接，JVM 起得来也**必然没画面**。
> 合成一条的话，设备回来测一轮只会得到"黑屏"，然后误判成后端坏了。

---

## 2. T0：打出「可测的包」（离线，现在就能做）

### T0.1 sfpew 进包 ★1.13–1.16.5 的唯一前置★

现状：`Libraries/Frameworks/sfpew/libSimpleFPEWrapper.dylib`（6.5 MB）随仓，但打包脚本两个通配
（`Renderers/*.dylib`、`Frameworks/lib*`）都不覆盖 `Frameworks/sfpew/` 这一层子目录。

- [x] 打包脚本加一条 glob，**落点仍是 `Frameworks/`（平铺）**
      —— ✅ 2026-12-08 完成。原因：`a2_sfpew_host_load(frameworksPath)` 传的就是
      `<App>/Frameworks`（见 `a2_sfpew_host.h` 参数注释），不接受子目录。
- [x] 构建期自证：脚本阶段缺文件或 < 1 MB 直接失败 —— ✅ 同一提交
- [x] CI 包内自证：`build.yml` 的「包内自证」步骤逐件断言（sfpew / 7 个渲染器 /
      三个 jar / JIT Extension / 四套 JRE）—— ✅ 同一提交

> 纠正一条旧口径：`docs/COMPAT-MATRIX.md` §1 写「sfpew 本体代码零引用」，这是错的。
> 实测 `A2RendererCatalog` 已注册该候选、`A2DefaultRendererForVersion` 已有独立的 sfpew 档位、
> `a2_sfpew_host` 已有加载/compat 层、`A2LaunchRunner` 已下发 compat 开关。
> **接线早就做完了，缺的只有「进包」这一件。** 这条口径不改，真机上会误判成"整条没做"而跳过测试。

### T0.2 pojav 三件套在包里

- [x] `Java/air2-launch.jar`、`Java/air2-pojav-core.jar`、`Java/air2-lwjgl-patch.jar` 三者都在
      —— ✅ 落点是 **`Java/`**（不是 `libs/`）；CI「包内自证」步骤已逐件断言。

### T0.3 四套 JRE ★先确认，别假设★

**CI 产物已经是四套齐全的**（`build.yml` 的「下载 JRE 运行时」循环拉 java8/17/21/25，
并对每套断言 `lib/server/libjvm.dylib`）。所以：**用 CI 的 IPA 就不用管这条**。

只有一种情况要自己补：本地手工打包（`scripts/stage_runtime.sh` 默认只 stage 25，
8/17/21 要 `A2_JRE_EXTRA`）。

| 要测的版本 | 需要 | 缺了会怎样 |
|---|---|---|
| 26.2 / 26.3 / 1.21.11 | java-25 | — |
| 1.13.2 / 1.14.4 / 1.16.5 | **java-8** | 在 JRE 闸门被挡，日志是"未内置"，不会崩 —— 很容易被误读成"后端不支持" |
| 1.17 / 1.20.1 | java-17 / java-21 | 同上 |

- [ ] `ls Payload/Air2.app/java_runtimes/` 看到 4 个目录（CI 产物应当已是）
- [ ] 若只有 1 个 ⇒ 你用的是本地手工包，回去看 `scripts/stage_runtime.sh` 的 `A2_JRE_EXTRA`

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
# 期望：9 项全 PASS
```

| 锚点 | 期望值 | 变了说明什么 |
|---|---|---|
| `[GATE] baseline=B1 version=26.2 backend=self jre=25 renderer=metallum` | 逐字 | 实例配置不对，这份日志不能当 B1 |
| `[A2-LAUNCH] 自研链启动：… argv=46 条` | **46** | 入口函数改动带进了参数 —— 查 S4 的包装层 |
| `[A2JVM-DIAG] argv 共 45 条` | **45** | 同上（45 options + mainClass） |
| `[RT-P1] classpath 对齐(R4 == margv 展开)：5 条` | **5** | 通配没展开 ⇒ 后续必 `NoClassDefFoundError` |
| `[A2-FRONT] 顺序=patch→ownGlfw（lwjglDir=lwjgl-341）` | 逐字 | 顺序反了 ⇒ 26.2 在 `NativeLibrariesBootstrap` 抛 `NoSuchMethodError: GLFW.getLibrary()`（ADR-035） |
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

## 4. T2：self 回归 1.12.2（LWJGL 3.3.3 + lwjglx）

**为什么**：Gate 4 第 3 条明确要求「1.12.2 的 self 回归不受影响」。它走的是
**LWJGL 3.3.3 + lwjglx 兼容层**（`A2LaunchSession.m` 的 `wantedVer = 333` 分支；1.7.10/1.8.9 同档），
与 26.2 的 LWJGL 3.4.1 不是同一档 —— 只测 26.2 覆盖不到。

> ★口径纠正★：这**不是** LWJGL 2。`A2LaunchPickLWJGLDir` 里 `wantsLWJGL2 = NO` 是硬编码常量
> （2026-12-06 回滚结论：lwjgl-2 fat jar 的 `GL11.glLoadIdentity` 会进 ANGLE
> `GLES1State::loadMatrix` 直接 SIGBUS，lwjgl-2 不再用于游戏）。
> 「lwjglx」指的是**跑在 LWJGL3 之上的 LWJGL2 API 实现**（`lwjgl-lwjglx.jar`，
> 含 `org.lwjgl.opengl.Display` / `input.*` / `util.glu.*`）—— 1.12.2 的游戏代码调 LWJGL2 API，
> 靠它转到 3.3.3 的 native。所以「走 lwjglx」与「走 3.3.3」是同一件事的两面。


- [ ] 1.12.2 + gl4es 家族（或默认档）+ **java-8** → 进主菜单
- [ ] 日志有 `[A2-GL2]` 段（1.12 及以下默认启用自研 GL2 抢占）

**失败归因**：卡在"未内置 java-8" ⇒ T0.3 没做全，不是回归问题。

---

## 5. T3：包内自检（1 分钟，★装完包第一件事★）

构建期 `Stage Runtime Bundle` 已经断言过一遍，但那只到「`.app` 组装完成」。
装到设备上还隔着两道会**静默改变包内容**的关口：**重签**（dylib 签名不匹配 ⇒
安装成功、`dlopen` 才失败）与 **IPA 传输**（个别工具会丢 `.framework` 这种**目录**）。
这两类的真机症状与「后端写错了」几乎一样，而答案只需要「列一下包里有什么」。

- [ ] 设置 › 诊断 › 游戏后端 › **「包内自检」** → 点一下（只读，不启动任何东西）
- [ ] 日志里出现 `[BUNDLE] ok=1 required=5/5 optional=…/… jli=[…] missing_required=[] missing_optional=[…]`

**`jli=[8:…,17:…,21:…,25:…]` 这一段是给 T8 用的**：它报每个 JRE 的 `libjli.dylib` 探测结果
（`none` / `lib` / `jli` / `jre-lib` / `jre-jli`）。★`none` 的那一档去试「强制 JLI」一定是 `-15`★
（JLI 不可用、不回退），不必到设备上启动一次才发现。
它同时把两种 `-15` 分开了：**没有库**（换一档再试）vs **有库却报 -15**（我们的路径探测有 bug）。

| 结果 | 含义 | 下一步 |
|---|---|---|
| `ok=1` | 必需项齐全 | 继续 T1 |
| `ok=0` + `missing_required=[…]` | ★默认版本也起不来★，先补包 | 停下来，别测后端 |
| `ok=1` + `missing_optional=[Frameworks/libSimpleFPEWrapper.dylib]` | 老版本渲染器没进包 | 只影响 T6（1.13–1.16.5），T1/T2 照做 |

> ★为什么必需只标 5 项★：渲染器只把 metallum 标必需，四套 JRE 只把 java-25 标必需。
> 「全标必需」的自检会天天红，红了就没人看，等于没有。

> ★`ok=1` 的正确读法★：**该在的都在**，不是「都能加载」。自检只查存在性 / 0 字节 /
> 目录形态，**不查签名、不 `dlopen`**（真去加载渲染器会有副作用，与"只读"冲突）。
> 签名坏了只会在线启动时暴露 —— 那时日志里有 `dlopen` 的原始报错，别回来怀疑自检。
> 这也正是 T3 只值 1 分钟的原因：它排除的是「包根本不对」，不是「包一定能跑」。

### 5.1 顺带确认后端开关链路（✅ 已落地 2026-12-08，ADR-032）

- ✅ **注入点**：`A2PojavBackendDiagnostics +installEnablementProvider`，
  在 `A2AppDelegate didFinishLaunching` 调一次；provider 每次现取开关（不缓存）
- ✅ **开关**：`backend.pojav.enabled`（`NSUserDefaults`，★默认 NO★）；
  设置 › 诊断 › 游戏后端 ›「Pojav 后端（实验）」
- ✅ **自证**：同一分组的「打印后端状态」→ 日志出现
  `[POJAV-BACKEND] probe provider=installed armed=1 | [POJAV-BACKEND] wired=YES …`
- ✅ **判读**：`python3 scripts/check_pojav_log.py <log> --mode probe`

★它**不做的事**（很重要，别误解）★：**不构造 request、不启动 JVM**。
`A2BackendRequest` 的产出（plan 产出 / 内存预算 / JRE 解析）属于协调方（Phase 2），
在这里复制就是「第二份真相」。诊断页 footer 也写明了这一点：
打开开关**不会改变任何启动行为**，`armed=1` 只说明开关链路通了。

---

## 6. T4：pojav 首启 · P1（只判"JVM 起来"）

> ★当前阻塞★：这一条**现在测不了**。T3 只做到「开关 + 探测」，真正调
> `launchWithRequest:` 的协调方属 Phase 2（`A2LaunchRunner` 切到 `A2JvmHost`），还没做。
> 在它落地之前，日志里不会有 `[POJAV-BACKEND] launch` 行 —— 这不是 bug，不要白找。
> 下面这张归因表在 Phase 2 之后**原样可用**，先留着。

**参数必须与 B1 完全一致**：26.2 + metallum + java-25。唯一变量是后端。

- [ ] 打开 `backend.pojav.enabled` → 从诊断入口启动 26.2

**通过判据（P1，不需要画面）**：

| 锚点 | 期望 | 说明 |
|---|---|---|
| `[POJAV-BACKEND] wired=YES armed=1` | 有 | 门面被真正打开 |
| `[POJAV-BACKEND] launch argc=N env=M entry=jli payload=1 paths=3/3 outcome=0` | `payload=1` 且 `paths=3/3` 且 `outcome=0` | `payload=1` = javaHome 已带进 native（ADR-033）；`payload=0`/无字段 ⇒ 空载荷，JLI 必然 `-14` |
| `[POJAV-MEM]` 判据行 | 有，且 `effectiveHeapMB` 不超设备 | 预算投影生效 |
| `[POJAV-PROFILE] src(javaVersion)=` | 有 | 取值优先级走的是我们的投影，不是上游死代码 |
| 无 `EXC_BAD_ACCESS` / `Fatal error` | — | — |

**失败归因表（这张表就是 T4 的全部价值）**：

| 现象 | 归因 | 下一步 |
|---|---|---|
| `wired=YES armed=0` | provider 未生效 / 设置项读的是旧值 | 查设置项 key 与读取时机 |
| `outcome=-15` | 强制 JLI 但该版本不支持（fail closed，不回退） | 看 capabilities 的 `javaMajors` 是否含 25 |
| `outcome=-16` | entryPolicy 非法 | 桥接层枚举没有逐值对齐（有 `_Static_assert` 钉着，理论上不会） |
| `outcome=-14` | **JLI 入口入参非法**：`input.javaHome` 为空 | 载荷没带上（ADR-033）。先看这行有没有 `payload=0`，再去查 `A2PojavBackend` ⑥ 段 —— **别去查渲染器** |
| `payload` 缺失 / `=0` | 门面没把 javaHome 装进 `A2LaunchInput` | 同上。这条专门用来把「-14」在日志里提前一步暴露出来 |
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

> ★这一段**现在就能测**，不用等 Phase 2★ —— sfpew 是 **self 链**的渲染器档位
> （`A2DefaultRendererForVersion` 在 `A2LaunchSession` 里选它），与 pojav 后端无关。
> 所以「1.13–1.16.5 能不能进主菜单」这道题，设备回来的第一轮就有答案。

- [ ] 选 **SFPEW**。两条路都可，★全局那条更省事★：
      · **全局**：设置 › 运行环境 › 渲染器 → `SFPEW (fixed pipeline)`
        —— 选一次，1.13 / 1.14 / 1.16 都生效；之后去启动 26.2 会被**自动忽略**
        （`A2LaunchSession` 有越界拦截：选 SFPEW 但 MC > 1.16 ⇒ 当没选过，日志
        `[A2-SFPEW] ⛔ 档位不适用`），不会污染现代版本的链路；
      · 实例级：实例设置 › 启动配置 › 渲染器 → SFPEW（优先级更高，但要点进每个实例）。
      ★默认推导**不会**自动选它★：1.13–1.16 的默认档是 `libmobileglues.dylib`
      （`A2DefaultRendererForVersion`）。不手动选就测不到 sfpew ——
      而 mobileglues 在这段本来就不对口，测出来的失败会被误记到「渲染器不行」上。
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

## 10. T8：现代版本强制 JLI（★「双后端」第一层验证★）

> **✅ 2026-12-12 已通过（两轮）：** 包 `0484582` 上 JLI 建 VM / 派发主类 / 初始化 GL 全部成功
> （随后崩在 ADR-035 的 `GLFW.getLibrary()`）；包 `e4d9a67` 修掉顺序后**直接进主菜单**，基线 9/9。
> 结论见 ADR-036。下面的判据保留作**回归复跑**用。

> **为什么这一条现在就能测，而 T4 不能**：两条链真正的差别只有一层 —— **native 入口**
> （`JNI_CreateJavaVM` vs `pJLI_Launch`）。计划 / classpath / argv / JIT 闰门全都一样。
> 而入口本来就是现成开关（`A2ForceJNIPath`，native 的 `Auto` 分支直接读它），
> 只是此前真机上改不动（要 `defaults write` 或改代码重签）。ADR-034 把它做成了设置页三态行。

**目的**：回答一个**单变量**问题 —— 「同一个 26.2、同一套参数，只把 JVM 入口从 JNI 换成 JLI，
还能不能起来」。这个问题与「pojav 那套 Java 侧能不能用」无关，后者才是 Phase 2。

**前置**：T1 已过（基线参数就在手边）。★不要换版本、不要换渲染器、不要换 JRE★。

- [ ] 设置 › 诊断 › 游戏后端 › **「JVM 入口」** → 点到「强制 JLI（pJLI_Launch）」
      日志立即出现 `[RT-ENTRY][SWITCH] 设置页切换 JVM 入口 → 强制 JLI（A2ForceJNIPath=NO）`
- [ ] 正常启动 26.2（与 T1 同参）

**通过判据**：

| 锚点 | 期望 | 说明 |
|---|---|---|
| `[RT-ENTRY][SWITCH] … A2ForceJNIPath=NO` | 有 | 设置真的落盘了（`NO` = 强制 JLI，不是"没设") |
| `[RT-P1] 入口=JLI（java8=0；…）` | 有 | ★关键行★：native 认到的是 JLI，`java8=0` 说明这是"现代版本走 JLI" |
| `[A2JVM] J1 dlopen libjli ok path=…/lib/libjli.dylib` | 有 | JLI 分支的"定位"判据。★不是 `R2 libjvm=`★：`R2` 只在 JNI 分支打 |
| `[A2JVM] J2 JLI_Launch 已调用 argv=N classpathLen=…` | 有，且 `classpathLen` 与 T1 一致 | ★参数必须逐条一致★（换的只是入口，不是参数） |
| `[A2JVM] J4 二段式：第二次调用 JLI_Launch` | 有 | macOS 特有：第一次调用只回调宿主 `main`，第二次才建 VM |
| `[A2-JAVA] A2Entry 启动` → `[A2-JAVA] 启动计划就绪` | 有 | VM 建成且主类已派发 |
| 进主菜单 | 是 | — |

> ★`check_baseline_log.py` 也能用，但它不区分入口★：它判 tap / argv 条数 / 建 VM 线程 /
> rc / 首帧 / 进世界，**不读 `[RT-P1] 入口=`**。所以 T8 的正确判法是
> 「baseline 9/9 PASS」**加** 「单独 grep 到 `[RT-P1] 入口=JLI`」——
> 只看前者会把"其实还在走 JNI"读成通过。

**失败归因（这张表就是 T8 的全部价值）**：

| 现象 | 结论 | 下一步 |
|---|---|---|
| `[RT-ENTRY] 按次指定 JLI，但 JLI 不可用 rc=-…` + `-15` | 该 JRE 的 `libjli.dylib` 打不开或无 `JLI_Launch` | 换 java-21 / java-17 再试一次，判断是"这个 JRE 没有 libjli"还是"我们找错路径" |
| `-14` | `javaHome` 为空（不该出现：self 链一定给） | 看同一次日志的 `[A2-JRE] chosen=` 是否有值、`[A2-PLAN] 启动计划写盘` 有没有写成功 |
| 建 VM 卡住不返回（60 秒以上仍无 `[A2-LAUNCH] ③ 建 VM 返回 rc=` 行） | JLI 内部卡住（★不是崩★，与 java-8 上 JNI 的老症状同款） | 长按退出 App，取 `lastlog.txt`。★这是有价值的负结果★：说明入口不是兼容性瓶颈，入口那条路走不通，记下来 |
| 起来了但黑屏 | 与 T4/T5 一样，属渲染器/surface，**不是入口问题** | 切回「自动」再跑一次 T1，确认基线没坏 |
| `[RT-ENTRY][SWITCH]` 行都没有 | 设置页没生效 | 检查是否点了但没落盘（`A2ForceJNIPath` 是否存在） |

**测完必须做的事**：

- [ ] 切回「自动（java-8→JLI / 现代→JNI）」，再跑一次 T1
      ★理由★：强制 JLI 是全局偏好，会影响**所有版本**。忘了切回来，下一次测 1.12.2
      时看到的现象就不属于 1.12.2 本身了。

**结论怎么记**：

| 结果 | 说明什么 |
|---|---|
| 26.2 走 JLI 成功 | 「Pojav 链能不能建 VM」**已经有答案**：能。剩下的只是 Java 侧取舍（S3/S7） |
| 26.2 走 JLI 失败 | 入口不是 Pojav 的价值所在；价值转移到 Java 侧（`JavaLauncher`），Phase 2 的优先级要重估 |

### 10.1 ★实测结论（2026-12-12，包 `0484582`，26.2 + java-25 + metallum）★

**结论：JLI 在 java-25 上能建 VM，能派发主类，能初始化 GL。入口不是瓶颈。**

逐段证据（同一份日志，`lastlog` 2026-12-12 19:54）：

```
[RT-ENTRY][SWITCH] 设置页切换 JVM 入口 → 强制 JLI（pJLI_Launch）（A2ForceJNIPath=NO）
[RT-P1] 入口=JLI（java8=0；老 Air 同款；JNI 在 java-8 上会卡死 VM 初始化）
[A2JVM] J1 dlopen libjli ok path=…/java_runtimes/java-25-openjdk/lib/libjli.dylib
[A2JVM] J2 JLI_Launch 已调用 argv=51 classpathLen=570 main=dev.airdevs.air2.launch.A2Entry
[A2JVM] J4 二段式：第二次调用 JLI_Launch（argc=51→50，已去掉 -XstartOnFirstThread）
[A2-JAVA] A2Entry 启动；启动计划=…/26.2/air2-launch-plan.json
[A2-JAVA] 启动计划就绪: A2LaunchPlan{mainClass=net.minecraft.client.main.Main, arguments=20, classpath=84, …}
LIBGL: Initialising gl4es / v1.1.5 / Using GLES 2.0 backend
---- Minecraft Crash Report ----
Description: Loading library GLFW
java.lang.NoSuchMethodError: 'org.lwjgl.system.SharedLibrary org.lwjgl.glfw.GLFW.getLibrary()'
    at com.mojang.blaze3d.platform.NativeLibrariesBootstrap.loadGlfw(...:284)
    at net.minecraft.client.main.Main.main(Main.java:142)
```

要点：

1. **建 VM 成功**（`J1`/`J2`/`J4` 全有，`A2Entry` 已跑）；崩的是 Java 层的 GLFW ——
   与 JNI 那次**逐字相同**，是 ADR-035 的 classpath 顺序 bug，入口无关。
2. **`-XstartOnFirstThread` 在第二次调用时被去掉**（`a2_jli_launch.m:318`）。这不是缺陷，
   是 self 链的适配：主线程在 UIKit runloop 里，带它建 VM 会一直等主线程让出。
   ⇒ **self 的 JLI 通道 ≠ pojav 需要的 JLI 通道**（后者要求 VM 在主线程建）。
   这条比「JLI vs JNI」更准确地解释了「两条链入口不能互换」。
3. **默认不改**：JLI 虽然能跑，但 JNI 路径的真机记录更多，且没有收益
   （26.2 用 JNI 除了 ADR-035 那个 bug 之外一路走到 `Main.main(142)`）。
   结论写进 ADR-036，`A2ForceJNIPath` 缺省仍是 `java-8→JLI / 现代→JNI`。

> 剩下要做的只有一件：**换掉 `0484582`，用带 ADR-035 修复的包重跑 S4**。
> 那次只要进主菜单，26.2 就闭环了 —— 和入口选 JLI 还是 JNI 无关。

---

## 11. 采证规范（否则测了等于没测）

每次测完固定留四样，命名 `T{序号}-{版本}-{后端}-{渲染器}.txt`：

1. 导出的日志（设置 → 关于 → 日志 → 导出）
2. 截图（主菜单或失败页）
3. 首行四元组：`version / backend / jre / renderer`
4. 若失败：`[POJAV-BACKEND] … notes=[…]` 那一行的**原文**

> 为什么这么严：B1 的判据本身就是这四行头（`[GATE] baseline=B1 version=… backend=… jre=… renderer=…`）。
> 少一样，这份日志就不能当基准，下次还得重测。

---

## 12. 没有设备时还能推什么（按性价比排序）

| # | 动作 | 离线判据 | 动 self 链？ | 状态 |
|---|---|---|---|---|
| **D1** | **sfpew 进包**（T0.1） | 构建期自证 + CI 包内自证 + `verify_pbxproj.py` | 否 | ✅ 2026-12-08 |
| **D2** | 最小可见性钩子（T3，ADR-032） | 7 条单测断言（provider 三态 + 探测行格式） | 否 | ✅ 2026-12-08 |
| **D3** | pojav 日志判读器 | `check_pojav_log.py --self-test` 6 条进 lint 第 11 段 | 否 | ✅ 2026-12-08 |
| **D4** | 诊断包 CI | `build.yml`「包内自证」逐件断言（sfpew/渲染器/三 jar/JIT Ext/四套 JRE） | 否 | ✅ 2026-12-08 |
| **D5** | S3：两个壳转调（`PLPreferences`/`PLProfiles`） | `grep -c "writeToFile\|NSUserDefaults"` 不增加 | 轻微（偏好读法） | ⬜ 未做 |
| **D6** | 单测扩容（argv 边界 / 内存极端值） | 断言数增加、FAIL=0 | 否 | ⬜ 未做 |
| **D7** | **入口三态开关 + 包内自检**（ADR-034） | 设置页可切；`[BUNDLE]` 行 19 项 | 否（开关默认=自动） | ✅ 2026-12-09 |

**D1–D4 + D7 已做完。** 剩下的 D5 有轻微 self 链风险（偏好读法），D6 收益递减。
真正的下一道墙仍是 **Phase 2 协调方**；但 D7 让「入口能不能换」这个问题
**不再需要等 Phase 2** —— 那是设备回来当天就能拿到答案的一条。

### 停止线（现在**不要**做）

| 不做 | 原因 |
|---|---|
| Phase 2：切 `A2LaunchRunner` 调用点 | 动 self 链，bug 影响**所有版本**，与本轮"稳"相反 |
| S7：`SurfaceViewController` 接入 | 3826 行，无设备无法判对错 ⇒ 纯未验证面积 |
| 输入映射（`A2InputMap` sink） | 依赖 S7 的控件层，顺序在后 |

---

## 13. 一页速查

```
有设备：T0 打包 → T3 包内自检(1min) → T1 26.2 回归(10min) → T2 1.12.2
        → T8 强制 JLI 起 26.2（★双后端第一层，10min，测完切回「自动」★）
        → T6 1.13/1.14/1.16（走 self 链的 sfpew 档位，不需要 pojav）
        → T4/T5 等 Phase 2 协调方 → T7 稳定性
没设备：D1–D4 ✅ / D7 入口开关+包内自检 ✅ → 到墙（下一道墙=Phase 2）
判据：check_baseline_log.py（self）/ [BUNDLE] ok=1（包内容）/ [RT-P1] 入口=JLI（T8）
      / check_pojav_log.py --mode probe|launch（pojav，Phase 2 后）/ [A2-SFPEW] 已加载（1.13-1.16）
```

