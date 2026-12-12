# 架构决策记录（ADR）

每条决策一经确立不得静默推翻。需要变更时追加新条目，并标注取代关系。

格式：`ADR-编号` / 状态 / 日期 / 背景 / 决策 / 理由

---

## ADR-001：技术栈选用 SwiftUI + 原生层 ObjC/C

- **状态**：已接受
- **日期**：2026-10-07
- **背景**：项目目标为 iOS 端启动器，同时要复用 pojav 系后端。参考对象 ZL2 是 Android/Kotlin/Compose 工程，技术栈无法直接移植。
- **决策**：UI 层用 SwiftUI（宿主容器必要的部分用 UIKit），原生桥接层用 Objective-C/C，业务核心用 Swift，Java 层只承载启动核心与 LWJGL 补丁。
- **理由**：
  - iOS 上 Kotlin/Compose 无可用运行时，Gradle 工程无法产出 IPA
  - SwiftUI 在 iOS 26 上原生支持液态玻璃，向下兼容，符合目标体验
  - ObjC 是唯一能同时对接 JNI 与 Metal/UIKit 的语言，桥接层用它最省事

---

## ADR-002：严格单向分层，Core 不依赖 UI

- **状态**：已接受
- **日期**：2026-10-07
- **背景**：启动器类项目容易把下载、账号、版本解析等逻辑写进 ViewController，后续无法测试也无法复用。
- **决策**：依赖方向固定为 `App → UI → Player → Core → Bridge`，Utils 为共用叶子。Core 层禁止 `import SwiftUI/UIKit`。
- **理由**：
  - Core 可脱离模拟器单测，反馈快
  - UI 改版不牵动业务逻辑
  - CI 可用 `scripts/lint_structure.sh` 机器化拦截违规，不靠人自觉

---

## ADR-003：用脚本强制规范，而非文档强制

- **状态**：已接受
- **日期**：2026-10-07
- **背景**：项目明确要求"禁止石山代码"。仅靠文档约定无法阻止劣化，必须有机器的强制关卡。
- **决策**：`scripts/lint_structure.sh` 作为 CI 的第一个 job，检查顶层目录白名单、文件规模上限、禁用命名、跨层依赖。任一项失败即阻塞构建。
- **理由**：
  - 机器的记忆比人可靠
  - 把"要不要拆文件"这种争论变成客观阈值
  - 新增目录必须更新 `docs/ARCHITECTURE.md`，架构变更留下痕迹

---

## ADR-004：后端以源码复制而非 submodule 引入

- **状态**：待定
- **日期**：2026-10-07
- **背景**：pojav 后端可来自 Amethyst-iOS-MyRemastered。两种引入方式各有代价。
- **决策**：待定，需在首个后端集成 PR 前确定。
- **备选**：
  - **submodule**：来源清晰，同步方便；但改动上游代码需要 fork 并维护补丁分支
  - **源码复制**：可直接改，编译链可控；但上游更新需手工合并，容易脱节
  - **折中**：submodule 引入 + `patches/` 目录存放本地补丁，构建时自动应用

---

## ADR-005：目录命名统一 UpperCamelCase 单数

- **状态**：已接受
- **日期**：2026-10-07
- **背景**：混合命名（`download` / `Downloads` / `downloads`）在大型项目中会造成认知负担。
- **决策**：目录一律 UpperCamelCase 且用单数：`Download/`、`Version/`、`Account/`。
- **理由**：与 Swift/ObjC 类型命名一致，导入路径与类型名视觉统一；单数避免"目录里到底装一个还是多个"的歧义。

## ADR-006：禁止系统输入弹窗，文本输入一律走自研 MD3 组件

- **状态**：已接受
- **日期**：2026-10-09
- **背景**：资源下载链路（如 CurseForge API Key 输入，`A2CurseForgeKeyPrompt.m`）
  使用 `UIAlertController` + `addTextFieldWithConfigurationHandler:` 收集文本。
  系统弹窗不跟随主题（亮暗 / 材料包均无法控制），横屏下样式割裂，
  也无法承载 MD3 语义色、圆角与弹簧动效，与「界面元素可被主题统一控制」的既定目标冲突。
- **决策**：**任何地方**需要用户输入文本时，禁止使用系统输入弹窗；一律使用自研的
  MD3 输入弹窗 / 内联输入视图（语义色 + 8/12/16/20/28 圆角 + 弹簧动效 + 空/错误校验态）。
  **存量弹窗按此一并替换**，不区分新老页面。
- **理由**：规范性（可主题化）、一致性（与其余 MD3 界面统一）、可控性（校验与触觉反馈）。
- **取代关系**：此前无对应 ADR，属新增约束；与既有「UI 默认 MD3」条目同源，不推翻任何旧条目。
- **落地**：见 `docs/UI-DESIGN.md` 第七节。

---

## ADR-007：JIT 采用「传统 0x69 + 自包含脚本 + 区域取证判据」

- **状态**：已接受
- **日期**：2026-10-07
- **背景**：iOS 26+（TXM/硬化运行时）上，JVM 的 code cache 需要一块「可写 + 可执行」内存。无 `dynamic-codesigning` / `allow-jit` entitlement 的机器上，JVM 自行 `mmap(RW)+mprotect(RX)` 建 code cache 会在首帧取指时 `KERN_PROTECTION_FAILURE`/SIGBUS。可行的机制是借外部调试器（StikDebug 等）服务传统 `brk #0x69`（BreakGetJITMapping）代映射。但上游 base 脚本 `UniversalJIT26.js` 对 `brk #0x69` 只回 legacy 哨兵 `0xE0000069`（"请改用 Universal 脚本"），真正建区实现被拆在 `UniversalJIT26Extension.js` 里，且下发时机晚于门禁探测 ⇒ 死锁（门禁等真区域 → 真区域要先覆盖 0x69 → 覆盖要先下发 → 下发在门禁之后）。
- **决策**：
  - **纳入自包含脚本** `Assets/Air2JIT69.js`（派生自 `UniversalJIT26.js`，接管 `brk #0x69` 真建区），随包交付，供调试器「指派脚本」选用；
  - JIT 可用性判据**不接受「能力声明」**（CS_DEBUGGED / entitlement / TrollStore 装机），只认**真的试一次**：拿到 `brk #0x69` 交付的区域并核验 `vm_region_64` 的 `mapped=1 + size>0 + max_protection 含 EXECUTE`；
  - `brk` 一律在**专用后台线程 + 有界预算**内发出（调试器在岗却不服务时会永不返回），失败即「优雅失败」，**绝不带病创建 JVM**；
  - 落层：JIT 环境与判据在 `Natives/Support/A2JITEnvironment`，JVM 创建/销毁在 `Natives/Context/a2_vmloader`，顺序编排在 `Player/A2LaunchChain`（先发脚本 → 再探测 → 再建 VM）。
- **理由**：
  - 自包含脚本消除 base+Extension 的时序死锁，脚本可被用户一次指派、路径最短；
  - 区域取证（`max_protection` 含 X）是**设备无关**的硬证据；而「真写入+真执行」自证在 iOS 26+ 上会因 RW→RX 撤销调试器对该页的可执行祝福而恒为 inconclusive ⇒ 只能当日志、不能当判据；
  - 有界探测把「主线程永久挂起」的旧缺陷变成有界失败，UI 不受影响；
  - 分层遵守 `App → UI → Player → Core → Bridge → Natives`，Natives 只收已解析参数、不感知版本/账号。
- **来源**：`docs/_RT_P0.md`、`_RT_P0_2.md`、`_JIT_ORDER.md`（工作树 `feat/runtime-native`）。

---

## ADR-008：新启动器采用【内置 JIT 工作流】（配对 → 开启），取代「要求外部 StikDebug 指派脚本」

- **状态**：已接受（骨架已落，真机实现待接入）
- **日期**：2026-10-07
- **背景**：
  - 现状（ADR-007）走**传统 `brk #0x69` + 自包含脚本**，但脚本需由**外部 StikDebug 手动指派**；用户必须「Assign Script → 杀 App 重开」，TrollStore 场景还要单独放宽判据 —— 操作链路长且易错。
  - PocketJ Launcher（`EricoEC/PocketJLauncher`，GPL-3.0，派生自 Amethyst-iOS）已实现**内置** JIT 工作流（源码核实）：host 侧导入本机配对文件 → 起 LocalDevVPN → 在设置页开启；iOS 26+ 走内置 Helper（`PocketJJITCoordinator`/`PocketJJITHelper` 经 ExtensionKit XPC 调 vendored `StikJIT` 的 `enableJIT`，附加/分离调试器；`StikJIT` 由 `StikDebug/StikJIT` 提供，**MPL-2.0**；其依赖 `jkcoxson/idevice` **MIT**）；iOS < 26 回退到外部 `stikdebug://enable-jit`。
  - 配对文件此前必须「插电脑 / 用外部工具生成」。`FrizzleM/SideInstaller`（**自定义许可，禁止再分发**）证明可在**设备内**生成配对文件：其 `rust-core` 用 `idevice` crate 的 `remote_pairing`（RPPairing host + pair-verify + TLS-PSK 隧道）复刻 StikPair，Swift 侧仅做 Bonjour 广告（需本地网络权限 + Developer Mode，不需 multicast entitlement）。
- **决策**：
  1. 新启动器采用【**内置 JIT 工作流**】作为**主路**：在启动器内完成「配对 → 开启 JIT」，不再要求用户手动指派脚本。
  2. 引入 `Player/A2JITCoordinator`（协议 `A2JITProvisioning` + 状态机 `A2JITState`）作为**编排层**（本次仅落接口/状态机，**不 vendor 任何第三方源码/二进制**）。
  3. 配对文件的取得**优先级**：① 设备内自动生成（参考 SideInstaller 思路，**自研实现**，适用 iOS 27+）→ ② 用户导入文件（照 PocketJ，适用 iOS 17.4+）→ ③ 外部工具（StikDebug / SideStore / iLoader…，兜底）。
  4. **ADR-007 的传统 `brk #0x69` + 外部脚本路径保留为回退**：旧设备（iOS 16 / 17 早期）与 TrollStore 场景走回退；两条路的取舍见 `D:\CTF\_AIR2_JIT_BUILTIN.md`。
- **理由**：
  - 内置工作流把「指派脚本 + 杀 App 重开」两步收敛为「设置页开启」，路径最短、可诊断（状态机可见）；
  - 编排层与实现分离：配对/开启/RPPairing 都会演进，接口稳定后实现可替换，符合 ADR-002 单向分层；
  - 合规上**分两步走**：先只留接口与依赖登记，待许可证逐项核实并拍板后再 vendor（StikJIT MPL-2.0 属**文件级弱 copyleft**，vendor 需保留其文件与许可声明；idevice/isideload 为 MIT；StikDebug 为 AGPL-3.0；SideInstaller **不可 vendor**）。
- **来源**：`EricoEC/PocketJLauncher` @ `53eac78d`（`JITIntegration/**`、`Vendor/StikJIT/**`、`Natives/JavaLauncher.m`）、`FrizzleM/SideInstaller` @ `7df7d54b`（`rust-core/src/pairing.rs`、`rust-core/Cargo.toml`）。

---

## ADR-009：JIT 供给【按系统分级】，并把取得路径拆成四路可插拔 Provider

- **状态**：已接受（分级策略 + 状态机 + 四路 Provider 骨架已落；纯逻辑件 + 单测已落
  【见 `D:\CTF\_AIR2_JIT_IMPL.md`】；真实机制待接入）
- **日期**：2026-10-07
- **背景**：
  - ADR-008 确立了「内置 JIT 工作流」为**主路**，但只给了一条**单一后端**协议
    （`A2JITProvisioning`）与「① 自动 → ② 导入 → ③ 外部」的**跨系统统一优先级**；
    源码核实后发现三档系统的**可行路径差别很大**：
    · 内置 helper（ExtensionKit `AppExtensionProcess`）**只在 iOS 26+** 存在
      （`PocketJJITCoordinator.swift:5` `@available(iOS 26.0)`）；
    · **设备内自动配对**（RPPairing）**只在 iOS 27** 可行（SideInstaller `README.md:81-85`：18–26.7 仍需配对文件 + PC）；
    · iOS 17.4–25 只能「导入配对文件 + 外部工具」；
    · iOS 16 及更早 / 越狱 / TrollStore 走**内核级 JIT**（不靠外部调试器）。
  - 用户拍板（2026-10-07）：「**iOS 26 的手动、iOS 27 的自动；17/18 还是走配对文件；16 及更早走内核级**」。
- **决策**：
  1. JIT 取得策略**按系统分级**（分级表见 `docs/JIT-PROVISIONING.md`，实现唯一落在
     `Air2/Player/A2JITStrategySelector.m`）：
     · iOS 26 = `BuiltInManual` 内置手动（导入配对 → 连 LocalDevVPN → **App 内**开启；**不开自动配对**）；
     · iOS 27+ = `Automatic` 设备内自动配对；
     · iOS 17/18（17.4–25）= `ImportedExternal` 导入配对文件 + 外部工具；
     · iOS 16- / 越狱 / TrollStore = `Kernel` 内核级 JIT（不靠外部调试器、不需配对文件）。
  2. 把 ADR-008 的**单一后端**细化成**四条可插拔取得路径**，统一在协议 `A2JITProvider` 下：
     `A2JITAutomaticPairingProvider` / `A2JITImportedPairingProvider` /
     `A2JITExternalToolProvider` / `A2JITKernelJITProvider`。
     策略决定**尝试顺序**，编排层在失败时**逐级回退**（顺序见 `JIT-PROVISIONING.md` §2.2）。
  3. 本机环境事实（版本、越狱/巨魔形态、配对文件、外部工具、签名能力）抽成**不可变值对象
     `A2JITFacts`**，由 App 装配处从 `Natives/Support` 取好后注入 ⇒ Player 侧全部是纯逻辑，
     保持 ADR-002 单向分层（Player 只编排、不跨界）。
  4. 状态机保持 ADR-008 的五态，但**失败态带原因枚举** `A2JITFailureReason`（失败提示条按原因分流，
     不得用一句万能文案）。
  5. 与启动链**只接一个钩子** `A2JITCoordinator.prepareJITThenRunLaunchChain:error:`：
     **先确保 JIT 已启用，未就绪则不运行启动链**；★不修改 `A2LaunchChain` 的任何公开行为★。
  6. 本单**不 vendor 任何第三方代码/二进制**；四路 Provider 的机制方法一律为**占位**
     （返回 NO + 可读原因），真实实现 Phase 2 经 Bridge 落到 `Natives/Support`。
  7. **ADR-008 的决策 3（跨系统统一优先级）由本 ADR 取代**，其余条目继续有效；
     `A2JITProvisioning` 协议由 `A2JITProvider` ×4 取代。
- **理由**：
  - 分档后每档的**前置条件 / 回退 / entitlement / 文案**都能各写各的，不会把「26 的可行路」误用到「17 不可行」上；
  - Provider 化让「机制演进」与「编排稳定」解耦：换实现不动状态机，符合 ADR-002；
  - 事实注入让策略可脱离真机单测（`A2JITFacts` 是纯数据）；
  - 合规上仍分两步：先只留协议与占位，待许可拍板后再 vendor（StikJIT **MPL-2.0**、`idevice`/`isideload` **MIT**、
    ★StikDebug **AGPL-3.0** 只可当外部 App★、★SideInstaller 自定义许可，禁抄禁再分发★）。
- **来源**：`docs/JIT-PROVISIONING.md`（本项目）、`D:\CTF\_AIR2_JIT_BUILTIN.md`（PocketJ / SideInstaller 源码核实）、
  `D:\CTF\_AIR2_JIT_PLAN.md`（本单交付计划）。


---

## ADR-010：二级界面改 Material Design 3、去玻璃；一级页面保留玻璃

- **状态**：已接受（实现已落；真机观感验收见 `D:\CTF\_AIR2_MD3_SECONDARY.md` 的逐页判定表）
- **日期**：2026-10-16
- **背景**：
  - 用户最新口径（原话）：「你这个 ui，就是点进去二级选择界面用 metrial design 3，不用玻璃」。
    即：一级页面（启动器主页）现有观感不动；**从一级点进去的二级选择界面改用 MD3、不要玻璃**。
  - 此前 `A2BaseViewController`（二级页面基类，类注释自述「所有二级页面继承它」）在**每个二级页面**
    都挂了一张 `A2BackgroundView`：壁纸 + 用户设定的模糊材质（`UIVisualEffectView`）。
    同时 `A2GlassCard` 在**有自定义壁纸时**把填充做成半透明（亮 0.76 / 暗 0.68）。
    两者叠加 = 二级页面上「毛玻璃卡片浮在糊掉的壁纸上」，正是用户点名的玻璃观感。
- **决策**：
  1. **二级页面底板 = MD3 不透明 `surface`**：`A2BaseViewController` 不再挂 `A2BackgroundView`，
     直接 `self.view.backgroundColor = scheme.cSurface`。二级页面不放壁纸、也没有模糊层。
  2. **玻璃改成显式 opt-in**：`A2GlassCard` 新增**玻璃总开关** `glassEnabled`，
     ★默认 NO★ ⇒ 默认输出不透明的 MD3 表面（elevation 对应的 `surfaceContainer` 不透明填充
     + `outlineVariant` 描边 + 阴影）。原半透明填充与模糊只在 `glassEnabled == YES` 时生效。
  3. **一级页面是玻璃的唯一用武之地**：`A2LauncherViewController`（启动器主页）保留自己的
     `A2BackgroundView`，并在主卡/最近游玩卡上显式 `glassEnabled = YES` ⇒ 一级观感**逐像素不变**。
  4. **机器判据**：新增 `scripts/check_no_glass.py`，接入 `scripts/lint_structure.sh` 第 8 节与 CI 的 lint job：
     ① 白名单之外任何文件命中玻璃 API = 失败；② 阴性对照（一级文件命中必须 > 0，防假通过）；
     ③ ★二级清单（由 `@interface X : A2BaseViewController` 推导）命中必须 = 0★；
     ④ `A2GlassCard` 的默认值必须是 `_glassEnabled = NO`。
  5. **组件复用优先**：不新建「MD3 卡片」组件 —— `A2GlassCard` 本身就是 MD3 卡片容器
     （其头注释即写「用 surfaceContainer 的五档层级表达深度，而不是玻璃模糊」），
     玻璃只是它的一项可选能力。类名里的 “Glass” 属历史命名，本单**不改名**（改名会波及全部调用点）。
  6. **选择器也去系统玻璃**：二级界面里 9 处单选/菜单选择器原先是
     `UIAlertController` 的 **ActionSheet**（外观是系统半透明材质、不跟主题，
     且 iPad 上必须锚 popover 否则抛异常）⇒ 统一换成自研 `A2OptionSheet`
     （MD3 实心 surfaceContainerHigh 卡片 + 0.45 遮罩 + 选项行复用 A2SettingsSection/A2SettingsRow
     + 语义色 error 标注破坏性项 + 弹簧入场，居中自绘 ⇒ 不再需要 popover 锚点）。
     危险操作**确认**仍用 `UIAlertControllerStyleAlert`（air2-ui 组件规范允许），本单不动那 5 处。
     当前项标记由行上的 MD3 选中勾承担，不再往标题里塞「✓ 」前缀。
- **理由**：
  - MD3 的页面底板语义就是 `surface`；壁纸穿透 + 模糊本身就是「玻璃层」的载体，留着它就等于二级页面仍有玻璃。
  - 把玻璃收成**一个默认关闭的开关**，才能让「二级不许有玻璃」成为可被机器断言的强不变量：
    将来任何人给新二级页面加玻璃，`make lint` 直接红。
  - 一级/二级分层与「用户个性化只出现在一级」一致：个性化在主页，功能页求清晰与一致。
  - 不新建组件、不改名 ⇒ 不产生并行实现（石山），也不顺手重构。
- **影响 / 边界**：
  - 二级页面**不再显示用户壁纸**（这是本决策的可见后果，且是「不用玻璃」的必然推论：
    壁纸层就是玻璃的载体）。若后续要求「二级留壁纸但卡片不透明」，那是一条**新 ADR**，
    改动集中在 `A2BaseViewController` 一处（3 行）。
  - `A2InputDialog` / `A2ColorThemeDialog` 本来就是 MD3（`surfaceContainerHigh` + 0.45 遮罩），
    本单未改；它们由同一条断言覆盖（玻璃命中 = 0）。
- **来源**：本仓 `Air2/UI/Screens/A2BaseViewController.m`、`Air2/UI/Components/A2GlassCard.[hm]`、
  `Air2/UI/Screens/Home/A2LauncherViewController.m`、`scripts/check_no_glass.py`。

---

## ADR-011：原版下载走「国内镜像候选链 + 失败自动切源」，并发默认提到 6

- **状态**：★已退役（2026-10-17 上游同步）★ —— 用户口径「下载要留上游的」：
  上游 `origin/main` 的下载链（`A2GameInstaller` / `A2ContentSource` / `A2APIModDownloader` /
  `A2ModPackInstaller` / `A2RemoteVersions`）一律照上游实现，本 ADR 的「Mojang 域名 → bmclapi2
  候选展开」「安装并发默认 6」不再接线到任何下载器；`A2MirrorResolver` 改为上游自带的
  MCIM（Modrinth / CurseForge CDN）版本。详见 `D:\CTF\_AIR2_SYNC.md`。以下为实现当时的原始记录。
- **日期**：2026-10-17
- **背景**：
  - 用户真机反馈：原版游戏资源（版本清单 / 依赖库 / 资源）下载**慢**。
  - 对照证据（★只读老线 Air 1 的行为与参数约定★）：
    `runtime_native/Natives/AI/AiAssetTools.m:1168-1170` 版本清单默认走 BMCLAPI、失败切官方；
    `:1282-1286` 版本 JSON 的官方域名失败后替换成 `bmclapi2.bangbang93.com` 重试；
    `Natives/PLMirrorCenter.m:40-77` 给出完整前缀映射表（库 → `/maven`、资源 → `/assets`）；
    `Natives/DownloadTaskManager.m:13` 并发上限 = 3。
  - 本仓现状：`A2MirrorResolver` 的映射表**只覆盖资源站**（MCIM），Mojang 三个域名一个都没覆盖；
    `A2GameInstaller` 的下载候选只吃 manifest 原始 URL（`req.candidateURLs` 仅一条）；
    版本清单写死一个官方 URL；并发默认 3。
- **决策**：
  1. **映射表扩容**：`A2MirrorResolver` 的「官方前缀 → 镜像前缀」表补上 Mojang 原版分发
     （`piston-meta` / `piston-data` / `launchermeta` / `launcher.mojang.com` → BMCLAPI 根；
     `libraries.minecraft.net` → `/maven`；`resources.download.minecraft.net` → `/assets`，
     http / https 都认）。**前缀须后跟 `/` 才命中**，避免同前缀异主机被误改写。
  2. **候选链 + 自动切源**：候选顺序 = 镜像优先 → 官方兜底（`mirrorPriority` 默认由官方优先
     ★改为镜像优先★：镜像只在「官方先失败」后才用上，对提速没有意义）；
     失败切源复用下载引擎既有的候选遍历（退避重试耗尽 ⇒ 下一个候选），并新增 `failover` 判据行。
  3. **默认只在判定为大陆时启用**：判据 = 系统时区（`Asia/Shanghai` 等），
     与老线 `PLMirrorIsChinaMainland` 同口径；判错只影响快慢，不影响功能。
  4. **一键关闭**：设置页「使用国内镜像加速」开关（key `A2MirrorEnabled`，存 `Documents/config.json`）。
  5. **并发 3 → 6**：上限仍 8，`air2.install.concurrency` 覆盖仍有效。
  6. **判据行**：前缀 `[A2-MIRROR]`，默认可见、可 grep（开关 + 依据 + 每阶段实际源 + 失败切源）。
- **理由**：
  - 只镜像版本清单对总耗时几乎没有改善 —— 安装阶段的耗时大头是**资源（上万文件）与依赖库**，
    官方域名在国内的单连接吞吐才是瓶颈。
  - 做成候选链而不是硬替换，是为了「镜像坏了也不至于装不上」：官方源永远在链上，
    且用户可一键关掉。★镜像链不是把用户绑到第三方镜像上★。
  - 老线是「配置项 + 域名替换 + 失败重试」这套已验证的行为，本单只对齐行为与参数约定，实现自写。
- **风险与合规（必须写明）**：
  - BMCLAPI（作者 bangbang93）与 MCIM（`mod.mcimirror.top`）都是**第三方公益镜像**，
    与 Mojang / 本仓无隶属关系，**不提供 SLA**，也可能随时下线或限速；
    它们分发的文件未经本仓校验，成品的完整性仍由下载引擎的校验把关。
  - 因此：可一键关闭、官方源恒在候选链上、UI 文案里写明出处与风险。
- **影响 / 边界**：
  - 老线对 `resources.download.minecraft.net` 有「即使镜像优先也官方优先」的减压例外，
    本单★未沿用★ —— 资源正是最慢的一段，沿用等于不提速；减压改由档位承担。
  - 未做源级熔断：镜像整体不可用时，每个文件仍会各付一次退避重试（1s+2s+4s）。
  - ★未在真机实测网速 / 耗时改进★；本单的判据只覆盖 URL 改写、候选链顺序、开关、并发常量。
- **来源**：本仓 `Air2/Core/Addons/A2MirrorResolver.[hm]`、`Air2/Core/Version/A2GameInstaller.m`、
  `Air2/Core/Download/A2DownloadEngine.m`、`Air2/Core/Settings/A2Settings.[hm]`、
  `Air2/UI/Screens/Settings/A2AppearanceSettings.m`、`tests/Mirror/`、`tests/Core/test_install_concurrency.py`。

---

## ADR-012：JIT 就绪判据改为【放行优先】（entitlement / CS_DEBUGGED / verifiedRegion / exec-probe 任一即放行）

- **状态**：已接受（取代 ADR-007 决策第 2 条「只认真实测一次」的**排他性**部分）
- **日期**：2026-10-25
- **背景**：ADR-007 把「拿到 `brk #0x69` 交付的区域」当成**唯一**就绪判据。真机（StikDebug
  里开完 JIT 后启动不再往下走）证明这是**死锁**：iOS 26+ 的 JIT 区是**建 VM 时 libjvm
  自己发的那一发 `brk #0x69`** 才由调试器交付的 ⇒ 建 VM 之前本进程**永远**没有
  `verifiedRegion` ⇒ 判据永远否 ⇒ 永不放行。判据与它要保护的动作之间存在循环依赖。
- **决策**：就绪判据改为**放行优先**，下面四条**任一成立**即放行建 VM：
  1. 内核级 entitlement（`dynamic-codesigning` / `com.apple.private.cs.debugger`，TrollStore / 越狱）；
  2. `CS_DEBUGGED`（有位调试器 attach 着本进程 ⇒ 它会应答 `brk #0x69`，含 libjvm 那一发）；
  3. `verifiedRegion != NULL`（本进程此前真拿到过调试器交付的、`mapped=1 + size>0 + max` 含 X 的区）；
  4. 非镜像设备（< iOS 26）的匿名页执行式探针**真的跑过**（mmap → 写指令 → RX → 真 call）。
  **四条都不成立**才拒绝，并给可读原因（不闪退）。判据只落 `Natives/Support` 一处
  （`A2JITEnabler` 的 `a2jit_ready_now`；`A2JITEnvironment ensureVerifiedWithinBudget:`
  同一口径，供启动链 ② 使用）。
- **保留的约束**：
  - 「凭 CS_DEBUGGED 放行」**不等于**「区域已验证」：判据行必须写清依据
    （`[A2-JIT-ENABLER] 判据 ready=1(原因: debugger-attached)（ppid=…）`），不许把 ② 写成 ③；
  - `getppid()≠1`（被使能器重拉）**仍然不算就绪**，只用于防死循环（不再跳第二次）；
  - `SetDetachAfterFirstBr(1)` **只在确实拿到 `size >= expected`（默认 64MB）的区**之后才发；
  - 区域验收行 `[A2JIT] region=… size=… (X MB) expected=… enough=0|1` 保留，并在建 VM 前 /
    建 VM 返回后各打一次（`tag=before-vm` / `tag=after-vm`）；拿不到区**不崩溃**，
    由 libjvm 自己报错（它的 rc 才是结论）。
- **理由**：把「我们提前能不能取到区」从判据降为**证据之一** —— 真正决定建 VM 成败的是
  libjvm 那一发 `brk #0x69` 有没有人应答，而「有调试器 attach」正是这件事的现场证据；
  提前探一发拿不到区是**常态**（脚本可能只对 JVM 的请求建区），不构成阻断理由。
- **风险 / 边界**：调试器 attach 着而 JIT 实际不可用（例如脚本未指派）时，会走到建 VM 才失败 ——
  这是**有意接受**的取舍：失败点从「永远不启动」变成「libjvm 报可读错误」。
- **落地**：`Natives/Support/A2JITEnabler.[hm]`、`Natives/Support/A2JITEnvironment.[hm]`
  （新增 `a2_jit_is_debugged()`）、`Air2/Player/A2LaunchSession.m`（建 VM 前后区域快照）。

---

## ADR-013：JIT 闸门判据定为【握手完成】（哨兵 + Extension + brk 被服务），不再要求本进程先有 64MB 真区

- **状态**：已接受（修正 ADR-012 与本条之前的实现口径；ADR-007 的「区域取证」降为**日志**，不再是闸门判据）
- **日期**：2026-10-25
- **背景**：把闸门判据从「调试器应答了」收紧成「本进程先拿到 `size ≥ A2JITRegionMB(默认 64MB)` 且可写的真区」之后，
  真机日志（`lastlog.old-6`）出现固定失败链：`Extension 已下发 ⇒ 立刻重试 brk #0x69（期望 size≥67108864）`
  ⇒ `重试 2 次后仍未拿到真区：最后一发=失败（size 小于期望）⇒ JIT 未就绪 ⇒ 失败页`。
  **根因是判据错，不是 JIT 没开**：闸门自己发的那发 `brk #0x69` 用固定小页长度（老 Air 的
  `JIT26CreateRegionLegacySafe(getpagesize())`），而 64MB 的 code cache 是 libjvm 建 VM 时按
  `-XX:ReservedCodeCacheSize` **自己**发 `brk #0x69` 才向调试器要的 ⇒ 用「探测 brk 的返回值」去要求 64MB，
  逻辑上永远不成立。
- **决策**：镜像设备（iOS 26+）上的闸门判据 = **握手完成**，条件按此顺序：
  1. entitlement（`dynamic-codesigning`）—— 只进日志与原因文案，**不单独放行**；
  2. 调试器在岗（`ppid≠1` / `P_TRACED` / 任务级 BREAKPOINT·SOFTWARE 异常端口 任一）；
  3. 哨兵已识别（`0x690000E0` / `0xcccccccc690000e0` / 一页且不可写）⇒ 下发 `UniversalJIT26Extension.js` 且**下发成功**；
  4. 至少一发 `brk #0x69` 被调试器服务（返回值非 NULL）⇒ 放行建 VM。
  `region` 的 `size` / 期望值 / 保护位**只打日志**（「仅供参考，不参与判定」）；真正的建区与尺寸由
  libjvm 建 VM 时自己发 brk 完成，拿不到时由 libjvm 自己报错，闸门不替它验收、也不拦。
- **仍然保留**：`brk` 一律在 SIGTRAP 安全网内发出；`SetDetachAfterFirstBr` + 清 `EXC_MASK_BAD_ACCESS`
  只在握手完成后做；非镜像设备（< iOS 26）整块闸门跳过（与老 Air 逐字一致）。
- **不退回**「只看 `CS_DEBUGGED` 就放行」：那只会证明「有调试器 attach」，不证明脚本已指派、Extension 已生效。
- **落地**：`Natives/Support/A2LegacyJITGate.[hm]`（`a2gate_handshake` 取代 `a2gate_obtain_real_region`；
  `A2AMEJITVerifyWritableJITRegion` → `A2AMEJITVerifyJITHandshake`）、`Natives/Support/A2JITEnabler.m`（回前台复查判据行文案）。

---

## ADR-014：实验性启动链（MG / EAGL / KW）启动前须逐次通过 10 次免责确认，且不缓存「已同意」

- **状态**：★已撤销（2026-10-31，同日内撤销）★ —— 见文末「撤销记录」
- **日期**：2026-10-31
- **背景**：`libmobileglues.dylib`（MG）、`libeagl.dylib`（宿主假 EGL + MG）、`libnggl4es_kw.dylib`（KW）
  三条链路仍在调试期：真机上出现过宿主函数表为空（`eglGetDisplay is not available`）、
  `NO_INIT_CONSTRUCTOR` 未显式 `initialize_gl4es()` 导致的黑屏，以及首帧取指 / 宿主表面相关的闪退。
  失败现象与「用户自己改过渲染器 / 加了模组」高度混淆 ⇒ 用户要求把「这是实验性链路、后果自负」
  在启动前**明确告知到位**，而不是靠一句 toast。
- **决策**：
  1. 判据只有一个：`+[A2RendererCatalog isExperimentalLaunchChainIdentifier:]`（Core/Renderer）。
     metallum / 内置 gl4es **不弹**。
  2. 时机：`A2LaunchSession.startCurrentVersionWithCompletion:` 内、**所有「不建 VM 就阻断」的闸门之后、
     建 VM 之前**（放闸门前 = 用户白点 10 次才被拦；放建 VM 后 = 已经来不及）。
  3. 形式：标准 `UIAlertController`（alert 样式，**不用 ActionSheet** —— 见 `check_no_glass.py` 判据 E），
     逐次弹 10 次、点了才弹下一个（不阻塞、不 sleep）；每次都完整显示免责声明，第 10 次追加
     「继续即表示你已知晓并自行承担后果」。任一「取消」⇒ 本次启动终止（不建 VM），且**不**弹失败页。
  4. ★每次都重弹、不缓存★：同一会话内重复启动也要重新走完 10 次（用户明令），
     实现上**不写入任何「已同意」状态**（无 NSUserDefaults 键、无进程内标志）。
- **理由**：这三条链路的失败模式目前无法与「改动导致」区分，只有在启动前把责任边界说清，
  才能让真机迭代的失败报告有意义；逐次确认（而非一次总同意）能挡住「习惯性连点」。
- **风险 / 边界**：10 次点击耗时可能超过主页的 90 秒看门狗（`A2LauncherViewController.launchGame`），
  那时会多一条「启动链 90 秒没有返回」的提示（启动仍继续，见下条）；不在本 ADR 内改动看门狗口径。
- **落地**：`Air2/Core/Renderer/A2RendererCatalog.[hm]`（判据 + `A2RendererMobileGluesDylibName`）、
  `Air2/Player/A2LaunchAlertPresenter.[hm]`（10 次确认与宿主查找）、`Air2/Player/A2LaunchSession.m`（确认门）、
  `tests/Runtime/runtime_selection_tests.m`（判据覆盖 MG/EAGL/KW，排除 metallum/gl4es）。

### 撤销记录（2026-10-31）

- **为什么撤**：用户澄清这段 10 次确认**不是给「选渲染器」用的**。真正会改坏启动链、
  需要用户逐次确认责任边界的是**第三方插件**（自己写的、会改启动参数 / 类路径 / 注入 agent 的那种）。
  把确认挂在渲染器上 ⇒ 附带伤害：常用渲染器（EAGL 已是默认）每次启动都要点 10 次，
  而真正该被追问的「插件改启动链」反而只弹一次页。
- **撤销内容**：
  1. `A2LaunchSession.m` 的确认门整段删除 —— 启动流程回到「点启动 ⇒ 完整性核对 ⇒ 后台链（①→②→③）⇒ 建 VM」；
  2. `A2LaunchAlertPresenter` 里那套 10 次确认实现（含 `[A2-EXPERIMENTAL] confirm` 日志）整体删除，
     文件只保留 `+topViewController`（启动失败页仍要用，且插件安装侧的确认窗同样需要宿主查找）；
  3. `+[A2RendererCatalog isExperimentalLaunchChainIdentifier:]` 保留为纯判据（候选表自检 / 将来复用），
     ★不再有任何启动侧调用点，也不影响启动流程★。
- **迁去哪**：插件 tree（`feat/plugin-p1`）的安装流程 —— 判据 `A2PluginLaunchChainRisk`
  （manifest 申请了 `launch.args` / `launch.gameArgs` / `launch.classpath` / `launch.env.code` /
  `java.agent` / `native.code` 任一项 ⇒ 会改启动链），弹窗 `A2PluginLaunchChainConfirm`
  （安装器写完校验、**写 registry 之前**逐次弹 10 次；任一次取消 ⇒ 安装终止、清暂存、不写 registry）。

---

<!-- ===== 以下 ADR-015～025 由 feat/plugin-p1 原样并入（2026-11-01 插件系统 P1 移植）=====
     为什么原样并入而不是重编号：主线的 ADR-001～014 与插件分支的 ADR-014 主题不同
     （主线 ADR-014 = 渲染器侧 10 次免责确认；插件分支 ADR-014 = 技术栈确认为 ObjC），
     所以只并入插件分支里**编号不冲突**的 ADR-015～025，编号一个字都不改
     —— 插件源码注释里引用的「ADR-024 / ADR-025 / PLUGIN-SECURITY §9」因此全部对得上。
     主线 ADR-014 保持原样，其「撤销记录」已说明 10 次免责确认迁到插件安装流程。 -->

## ADR-015：插件执行模型定为「单进程 JSCore + 能力注入」

- **状态**：已接受
- **日期**：2026-10-31
- **背景**：插件要能改 UI、改启动参数、写游戏目录文件。可选三条路：
  ① **独立进程**（XPC / 子进程）隔离最好，但 iOS 上启动器与游戏共用大量进行中状态
  （下载任务、实例选中、JIT 供给、渲染上下文），IPC 面会大到等于把宿主重写一遍；
  ② **同进程 JSCore** 无进程隔离，但有 JS 沙箱，且能直接读写宿主对象；
  ③ **自有字节码解释器** 可控性最高，但要自己实现语言、标准库、调试器 —— 不是 P0/P1 能承担的。
  另一条独立的轴是「越权怎么处理」：运行时拒绝（`throw permission denied`）还是加载期不注入。
- **决策**：
  1. 执行模型 = **单进程、JSCore 上下文**（P3 落地；P2 只有纯 JSON 声明，没有代码执行）。
  2. 越权处理 = **能力注入**：未授权的 API 在 `air2` 对象上**不存在**（`typeof === "undefined"`、
     `"x" in air2 === false`），注入发生在上下文创建时、之后**不再变化**。
  3. 硬禁（不是权限）：`eval` / `new Function` / `Function.constructor` / `WebAssembly` 不注入；
     无 `require` / `import` / `fetch` / DOM。
  4. 回调一律在主线程执行 + 时间预算（`onLoad` ≤ 50 ms，其余单次 ≤ 16 ms，超预算记诊断而非杀进程）。
- **后果**：
  - 好处：插件可以在 `onLoad` 第一行就判定「我有没有这个能力」，失败前移、可测；
    宿主实现里不需要到处塞权限检查（少一类遗漏）；错误信息不会泄露权限目录。
  - 代价：**运行期不能加权限** —— 用户改授权必须重载插件（卸载再加载），上下文内能力面恒定。
    这是有意的取舍：能力面变化会让插件的分支逻辑在运行中失效，比「重载一次」危险得多。
  - 残余风险（明确接受）：JSCore 自身的越界漏洞挡不住。缓解：禁 RCE 构造、原生面推迟到 P5 且设门槛
    （ADR-020）、日志脱敏（形似 token 的串一律 `<redacted>`）。**不声称**这是安全沙箱。
  - 落地约束：所有 API 对象必须由同一个「能力表」驱动生成，禁止在实现里写 `if (hasPermission)`
    式的运行时判断 —— 否则「不存在」这条契约会被局部悄悄破坏。

---

## ADR-016：权限模型 = 分级目录 + 信任等级 + 组合判定，签名覆盖「manifest + 文件哈希清单」

> **修订（2026-10-31）**：本条的**决策 5（T0/T1/T2 信任等级）、决策 6（T0 一次性授权）、
> 决策 8（Ed25519 签名）已由 ADR-021 取代**。权限目录、launch 硬边界、文件/版本按用途拆分、
> 组合判定继续有效；其中权限目录已在 `PLUGIN-SECURITY.md` 第二节扩展到 24 项。
> 下文保留原记录，供理解「为什么曾经这样做」。

- **状态**：已接受（**部分被 ADR-021 取代**）
- **日期**：2026-10-31
- **背景**：插件能改启动参数，就等于能改游戏行为（`-javaagent` 可注入任意 Java 代码）；
  能写 `mods/*.jar`，就等于能换掉任意 mod 的代码。另一方面，绝大多数插件只需要「改个徽标、
  加个镜像源」，如果所有插件都要走同一套 critical 授权，用户会习惯性点「同意」——
  授权疲劳会让这套模型失效。所以需要**分级**，而不是一个开关。
- **决策**：
  1. **权限目录三级**：低（展示）/ 中（有副作用、边界清晰）/ critical（影响进程、代码执行或数据可信度）。
     critical 项：`launch.args`、`launch.env.code`、`launch.classpath`、`launch.libraryPath`、
     `java.agent`、`files.game.write.content`、`version.patch`、`native.module`、`ui.web`。
  2. **launch 面硬边界**：`-Dminecraft.api.*.host` 直接禁止（不给权限也不许）；
     `--gameDir` / `--assetsDir` / `--version` / `--username` / `--uuid` / `--accessToken`
     插件不可写，宿主在插件参数**之后**统一追加；`-javaagent` 类另需 `java.agent`，
     `-Xbootclasspath*` / `--patch-module` / `-cp` 另需 `launch.classpath`，
     `-Djava.library.path` 另需 `launch.libraryPath`。
  3. **文件面按用途拆**：`files.game.write.config`（中）与 `files.game.write.content`（critical）
     分成两个 id —— 否则「只想改 `options.txt`」的插件被迫申请能换 mod jar 的权限。
  4. **版本面按影响拆**：`version.decorate`（低，只改展示）/ `version.patch`（critical，改内容）。
  5. **信任等级**：T0（无签名/签名无效/指纹不在白名单）只能拿低/中；
     **T1 = 签名有效 且 签名者指纹在白名单**；T2 = 官方密钥 + 官方仓库 + 指纹一致。
     签名「有效」与「被信任」是两件事：任何人都能自签一个密码学上有效的包。
  6. **T0 授权一次性绑定 `(pluginId, packageHash)`**：包哈希变了就重新授权，
     让「同一个 id 悄悄换了内容」必须被用户看见一次。
  7. **组合判定**：`launch.args` + `java.agent`（args 可自带 `-javaagent`，绕过 jar 白名单）、
     `launch.args` + `launch.classpath`、`launch.args` + `launch.env.code`、
     `native.module` + 任一参数面、`ui.web` + `native.module`、`version.patch` + `download.source`
     → **直接拒装**；单项 critical → **红色二次确认**（逐条列出将授予的具体后果）。
  8. **签名范围 = manifest 规范化字节 + 文件哈希清单**，**不签整个 zip**；Ed25519，公钥内置 keyring，
     不从网络取；`AIR2SIG.json` 结构损坏 → 降 T0（不报「包损坏」）。
- **后果**：
  - 好处：critical 权限**只可能**来自已知签名者（T0 下安装器直接不列出 critical 项）；
    组合判定堵住了「用 A 权限绕过 B 权限校验」这一整类问题；签名覆盖语义内容 ⇒ 换打包工具、
    重新压缩都不破坏签名，研究者能解开包看内容同时验签。
  - 代价：未签名插件功能上限很低（这是有意的）；白名单需要维护流程（P2 静态内置，P5 才允许追加/吊销）；
    组合表会让少数「确实需要全权」的插件装不上 —— 接受，因为那种插件等于宿主的一部分，应该走官方集成。
  - 约束：**权限 id 永不改名**（改名 = 让所有已授权插件静默失权）；`plugin.schema.json` 的
    permissions enum、`docs/PLUGIN-SECURITY.md` 第二节目录、注册表 `permissionsGranted` 三处必须同步改。
  - 遗留：`launch.env` 与 `launch.env.code` 写同名变量的冲突在安装期不可知 ⇒ 运行时以 `code` 为准
    并记诊断（不做拒装，否则会拒掉合法的「default + 覆盖」写法）。
- **取代关系**：决策 5 / 6 / 8 由 ADR-021 取代；决策 1～4、7 继续有效。
  新增的 7 项权限（`ui.contribute` / `ui.override` / `files.game.read` / `files.export` /
  `instance.guard` / `launch.gameArgs` / `download.fetch`）见 ADR-023。

---

## ADR-017：包格式 `.air2plugin`（zip / formatVersion 2/3）与原子安装

- **状态**：已接受
- **日期**：2026-10-31
- **背景**：安装插件的过程会被中断（磁盘满、用户杀进程、崩溃），而 iOS 上用户在文件 App 里
  也能看到 `Documents`。需要一个「任何时刻中断都不留半成品」的安装模型，以及一个
  「用户改不了」的存放位置。
- **决策**：
  1. 包 = **zip**，后缀 `.air2plugin`，`manifest.json` 必须在包根，UTF-8 文件名标志位置位；
     `formatVersion = 2` 为 P1/P2 基线，`3` 为 P3b 页面/覆盖 + P5 native 结构。
  2. 硬上限：包 64 MB / 解压 256 MB / 4096 文件 / 单文件 32 MB / 路径 255 字节 / 深度 8 / 压缩比 100:1；
     路径拒 `..`、绝对路径、反斜杠、符号链接与硬链接。
  3. **`manifest.files` 与「包内实际文件（除 manifest）」双向严格相等**：多一个即夹带、少一个即说谎。
     包根不允许 `AIR2SIG.json`；出现即拒装（`E_LEGACY_SIGNATURE`）。
  4. 安装七步：导入 → 结构校验 → schema + 语义 → 全量哈希 → 授权 → 同卷 `rename` 换目录 → 注册表原子替换。
     任一步失败删除 staging，注册表不动。
  5. **注册表是唯一事实来源**，目录不是；启动时清理 staging 与孤儿目录，注册表损坏则改名重建
     （不猜、不修）。
  6. **保留上一版**（每插件最多 1 份），清理发生在「下次成功启动到 `stable`」之后，
     这样「新版本一启动就崩」时用户还能回退。
  7. 目录固定在 `Library/Application Support/Air2/Plugins/`，**不用 `Documents`**，并排除 iCloud 备份。
- **后果**：
  - 好处：安装对系统其余部分是瞬时的（要么旧状态、要么新状态）；用户无法手改插件目录
    （否则哈希只剩「拒载或信任篡改」两个坏选项）；注册表可回放、可诊断（`seq` + `lastBootStage`）。
  - 代价：用户不能「把 zip 解压到目录里」当安装 —— 必须走导入（文件选择器/分享）；
    旧版本占磁盘（最多一份，可接受）。
  - 约束：`formatVersion` 只在**新增必填字段 / 改语义 / 新增 type 枚举值**时升版；
    新增可选字段不升版（否则每个小功能都要全体重打包）。宿主接受 `formatVersion ∈ [2, 自身最大值]`。

---

## ADR-018：UI Schema 用「slot + 语义组件 + 语义图标 + 主题 token」

> **修订（2026-10-31）**：slot / 语义组件 / 语义图标 / 层级推导继续有效；
> 「复杂自定义界面要等 P3 整页替换 / ui.web」这部分由 **ADR-022（v3 原生 JSON 页面模型）** 取代。
> `ui.web` 不再作为复杂页面的兜底，只保留为 P5 的独立能力。

- **状态**：已接受（**部分被 ADR-022 取代**）
- **日期**：2026-10-31
- **背景**：插件要能改界面，但若允许插件直接指定平台控件（`UIButton`）或图片路径，
  后果是：① UI 改版会打断所有插件；② 多端契约不可能成立（Android 没有 UIKit）；
  ③ 插件可以指定任意图片路径 ⇒ 与 `air2.paths` 的路径抽象冲突（ADR-015 / `PLUGIN-COMPAT.md` 第三节）。
- **决策**：
  1. 插件只描述**语义**：`slot`（放哪儿）+ `component`（放什么语义组件）+ `icon`（语义图标 ID）+ `theme.tokens`。
  2. `slot` / `component` / 常用 `icon` 都是 **schema 枚举**；写平台控件名或图片路径一律 schema 拒。
  3. 层级（L0/L1/L2）由**申请的能力**推导，不由作者填写 —— 避免「自称 L0、实际做 L2 的事」。
  4. 加载顺序 `(priority, layer, pluginId)` 三元组全升序，保证同注册表每次启动顺序一致。
  5. 未知图标 ID / 未知 token → 宿主降级 + 诊断，**不拒载**（宿主加图标不应让旧包失效）。
  6. L2 独占 slot（整页替换）同 slot 只允许一个插件，冲突在**安装期**拒装。
- **后果**：
  - 好处：宿主换 UI 实现不破坏插件；同一 manifest 在 Android/桌面可映射到各自设计语言；
    插件没有路径能力也就没有路径泄露面。
  - 代价：表现力受限 —— 复杂自定义界面走 ADR-022 的 v3 原生 JSON 页面模型；
    `ui.web`（P5）只用于确实需要网页内容的独立场景，不再是复杂页面的默认答案。
    宿主词表成为**兼容性资产**：加项容易，改项/删项必须走弃用流程（ADR-019）。
  - 约束：`plugin.schema.json` 的 slot/component 枚举是契约的一部分，任何增删都要同时改
    `PLUGIN-COMPAT.md` 2.2/2.3 与本条 ADR 的落地说明。

---

## ADR-019：版本兼容分三套号（包格式 / API / 注册表），平台与语言按显式回退链

- **状态**：已接受
- **日期**：2026-10-31
- **背景**：插件系统里同时存在「包结构在变」「API 在长」「注册表在迁移」三件不同的事，
  用一个版本号表达任意两件都会出错；多端与本地化也需要明确「缺了怎么办」，否则每个插件作者
  都会自己发明一套回退。
- **决策**：
  1. **三个独立版本号**：`formatVersion`（包结构，manifest 内）/ `air2.host.apiVersion`（API 主版本）/
     注册表自身的 `formatVersion`。三者在文档里必须互相索引。
  2. `manifest.air2.host` 是**声明**（我要什么宿主），运行时 `air2.host` 是**只读视图**（我面对什么宿主），
     字段集不同，同名不共义。
  3. 平台：`platforms` 不含当前平台 → **拒装**，不静默降级；`assets/<platform>/` 逐文件覆盖
     `assets/common/`，都不存在才用宿主默认。
  4. 语言：BCP-47 回退链 `精确 → 去 REGION → 去 Script → 语言主标签 → 宿主下一语言 → en → key 本身`；
     **不做**简体↔繁体自动转换。
  5. UI 能力用 `uiCapabilities` 协商（`color.glass` / `motion.spring` / `haptics` / `grid.columns` /
     `minTapTarget` …），与权限正交：能力管「画不画得出」，权限管「准不准做」。
  6. 宿主接受 `formatVersion ∈ [2, 自身支持的最大值]`；新必填字段才升版。
- **后果**：
  - 好处：破坏性变更的爆炸半径最小（升 API 主版本不影响包格式，反之亦然）；
    作者不必猜「宿主能不能画玻璃」，读 `uiCapabilities` 即可。
  - 代价：三套版本号增加理解成本 —— 缓解手段是 `PLUGIN-AUTHORING.md` 第三节的字段表
    与本节的三号对照表；不允许再引入第四套号。
  - 约束：`type: js` 的包在 **P1 / P2 宿主**上**拒装**（这两个阶段没有 JSCore，装上只会误导，
    错误码 `E_TYPE_UNSUPPORTED`）；`type: json` 的包在 P2 宿主上正常装。
    平台不匹配一律拒装，不做「尽力而为」。

---

## ADR-020：原生模块门槛 —— 设备能力、v3 包格式、C ABI

> **修订（2026-10-31）**：原决策 1「`native.module` 只能授予 T2（官方签名 + 白名单 + 指纹）」
> **已由 ADR-021 取消**。新门槛 = 设备能力（TrollStore / 越狱）+ 三次 5 秒确认 +
> 第四页「未审核原生代码」警告 + 组合硬拒装。其余决策（v3 格式、C ABI、组合门槛）继续有效。
> 下文保留原记录，供理解「为什么曾经把原生面绑在签名上」。

- **状态**：已接受（**决策 1 被 ADR-021 取代**）
- **日期**：2026-10-31
- **背景**：有些需求（自定义渲染路径、深度输入、性能探针）只有原生代码能满足，
  P5 要开这个面；但原生 dylib 与宿主同进程、同地址空间，一旦允许就等于把「插件审核」
  退化成「代码审计 + 祈祷」。同时 P0～P4 必须先把签名与信任等级建起来（ADR-016），
  否则原生面会是第一个被滥用的面。
- **决策**：
  1. **设备门槛（ADR-021 修订）**：`native.module` 只在 `air2.host.nativePluginsSupported == true`
     （TrollStore / 越狱设备）时列出；申请后走三次 5 秒确认 + 第四页「未审核原生代码」警告。
     普通 App Store 设备不列出该权限，安装期拒装申请了它的包。**不再要求 T2 / 官方签名**。
     原「只能授予 T2（官方发布密钥 + 官方仓库来源 + 指纹一致）」记录保留在 ADR-021 的背景中。
  2. **格式门槛**：`native/` 目录只在 `formatVersion ≥ 3` 的包里合法；v2 包出现 `native/` 一律拒装
     （失败方向是「旧宿主装不上」，不是「静默忽略 dylib」）。
  3. **接口门槛**：dylib 只能链接宿主导出的 `air2_plugin_abi_v1` 符号表；ABI 版本不匹配 → 拒绝装载，
     不做「尽力加载」。
  4. **组合门槛**：`native.module` 不得与 `launch.args` / `launch.classpath` / `launch.libraryPath` /
     `launch.env.code` 任一共存（拒装）；`ui.web` + `native.module` 也拒装。
  5. **同行开放的两个面**（P5）：`ui.web`（禁 `file://`、独立进程或强隔离、页面与插件 JS 不直连）、
     Java agent 自挂载（沿用 `java.agent` 权限 id，新增 `agentFiles` 清单，宿主校验哈希后写 `-javaagent=`）。
- **后果**：
  - 好处：原生面只在明确设备能力下开放，且「原生 + 任意启动参数」这条最危险的组合被结构性排除；
    用户知道自己面对的是未审核代码，而不是被一个「官方」徽标误导。
  - 代价：生态小（只有 TrollStore / 越狱设备能装，且用户要连续确认三次）；没有官方审核，
    原生代码的风险由用户承担。**不再需要官方密钥与白名单基础设施**（ADR-021）。
  - 约束：`air2_plugin_abi_v1` 一旦发布**不能改函数签名**，只能新增 `v2` 符号表并同时导出，直到 v1 退役；
    ABI 变更必须新开 ADR。

---

## ADR-021：取消官方签名与信任等级，改为逐项授权 + critical 三步 5 秒确认

- **状态**：已接受（**取代 ADR-016 决策 5 / 6 / 8、ADR-020 决策 1**）；决策 5（critical 授权按包哈希绑定）已被 **ADR-024** 取代
- **日期**：2026-10-31
- **背景**：
  - 原方案 T0/T1/T2 依赖官方密钥、白名单、审核流程与吊销链。个人开发者几乎不可能进 T1，
    复杂插件生态起不来；而 T0 只能拿低/中权限，等于把「能改启动参数」的插件全部锁在官方手里。
  - 自签名在密码学上「有效」，但在信任上「无意义」：任何攻击者都能自己生成一对密钥签一个包。
    白名单才是信任来源；没有白名单时，签名只提供「未被篡改」的错觉。
  - 用户明确要求（2026-10-31）：**取消官方签名**，安装时直接向用户申请权限；
    critical 权限连续三次提示框，每次需等待 5 秒才能继续。
  - 「官方 / 已验证」徽标会被仿冒，反而让用户以为签名等于安全。取消后不再有这个误导。
- **决策**：
  1. **删除** Ed25519 签名、`AIR2SIG.json`、keyring、公钥、白名单、吊销列表、
     `signerFingerprint`、`trustLevel`、T0/T1/T2 全部相关字段与流程。
  2. 安装时展示**不可跳过**的详情页：插件名、id、版本、作者（标注「自述」）、来源、
     `packageHash`（可展开/复制）、逐项权限说明、组合风险。
  3. **低/中权限默认开启**，用户可逐项关闭；跨版本按 `(pluginId, permissionId)` 沿用。
  4. **critical 权限默认关闭**；每个 critical 权限独立走三次提示框，每次 5 秒：
     第 1 次讲「能做什么 + 不能做什么」，第 2 次讲「至少两个具体危害场景」，
     第 3 次最终确认并列出本次将授予的全部 critical 项。
  5. critical 授权绑定 `(pluginId, packageHash, permissionId)`；`packageHash` 变化
     （升级 / 重装 / 改内容）→ 全部 critical 重新确认；低/中沿用。
  6. 同包重装幂等；同版本不同内容拒装；降级默认拒装，开发者模式例外；
     本地 `previousVersion` 回退不受降级规则影响。
  7. 组合风险硬拒装保留（见 `PLUGIN-SECURITY.md` 4.1），不再有「签名白名单」门槛。
  8. 原生面（P5）不再要求 T2；改为设备能力（TrollStore / 越狱）+ 三次确认 +
     第四页原生代码警告；非该设备不列出。
  9. 管理页**不显示**「官方 / 已验证 / 信任等级 / 签名者」任何徽标或字段；
     作者名永远标「自述」，来源显示「从文件导入 / 从 URL 导入 / 开发模式」。
  10. 包根出现 `AIR2SIG.json` → 拒装（`E_LEGACY_SIGNATURE`），并提示「签名机制已移除」。
- **理由**：
  - **诚实**：没有可信身份源就不要假装有。哈希只能证明「包没变」，不能证明「是谁做的」；
    把这句写在安装页，比给一个蓝色徽标更接近真实风险。
  - **可落地**：不需要官方密钥基础设施、审核团队、吊销链；个人开发者与官方走同一套流程。
  - **风险前移**：用户在每个 critical 权限上连续看三次具体后果，比「看到已验证徽标就放心」
    更能让人理解风险；三次 5 秒也降低了误触。
  - **可撤销**：绑定包哈希，更新必须重新确认；用户随时可在管理页撤销。
- **后果**：
  - 好处：插件生态门槛降低；不再维护密钥/白名单/吊销；没有「自签也有效」的错觉；
    权限模型更简单（只有风险级，没有信任级）。
  - 代价：用户要自己判断来源；无法防仿冒；三次确认可能造成授权疲劳；
    critical 权限的滥用只能靠组合硬拒装、安全模式与用户判断。
  - 残余风险：能改 `registry.json` 的攻击者可以绕过授权记录；哈希不能证明作者身份；
    JS 同进程的 JSCore 风险不变；用户可能不看文案直接点「授权」。
  - 约束：**不得再引入「官方签名 / 信任等级」作为权限门槛**。若将来要恢复，必须新开 ADR，
    解释密钥基础设施、审核流程、吊销链与「自签为什么不算信任」。
- **落地**：`PLUGIN-SECURITY.md` 第三节（逐项授权）、第四/五节（组合与哈希）；
  `PLUGIN-SYSTEM.md` 4.2 / 4.5 / 第六节（安装、升级、注册表）；
  `plugin.schema.json` 删除 `author.fingerprint`、权限枚举 24 项。

---

## ADR-022：复杂页面走 v3 原生 JSON 页面模型，不用 WebView 兜底

- **状态**：已接受（**部分取代 ADR-018** 关于「复杂界面等 `ui.web`」的表述）
- **日期**：2026-10-31
- **背景**：
  - 1～10 号插件里，下载器、版本管理、整合包导出、设置面板等需要比 slot 更强的页面表现力。
  - 原方案要么用 slot 拼（表现力不够），要么等 P5 的 `ui.web`（引入第二信任域、远端内容、
    与 MD3 / 液态玻璃割裂、无障碍不可控）。
  - 用户明确要求：复杂页面走原生 JSON 页面模型，不用 WebView 兜底。
- **决策**：
  1. `formatVersion 3` 引入 `ui.pages`；页面是 **JSON 组件树**，由宿主原生渲染。
  2. 两种模式：`static`（`root` 内联树或 `source` 包内 JSON，无 manifest 初始 state）与
     `dynamic`（JS `render(pageId, state)` 返回树）。`dynamic` 只能用于 `type: js`；
     `type: json` 的页面必须是 static。
  3. 容器：`column` / `row` / `card` / `section` / `scroll` / `list` / `grid`；
     叶子：`text.*` / `button.*` / `switch.toggle` / `list.row` / `badge.status` /
     `icon.glyph` / `divider` / `spacer` / `progress.linear` / `image.asset` /
     `text.field` / `select.menu`。
  4. 通用字段：`binding`（只读）/ `action` / `visibleWhen` / `enabledWhen` / `style`；
     动作走 `onAction(pageId, actionId, payload, state)`。
  5. 页面 chrome 由宿主绘制：返回、页面标题、插件名 + 「插件页面」横幅；
     插件不能隐藏 / 移动 / 改文案。
  6. 禁止 HTML、远程图片、密码框、任意颜色/字体/绝对定位；密钥走 `air2.ui.promptSecret`。
  7. 页面在**插件串行队列** `render`，UI 提交主线程；`render` ≤16 ms，`onAction` ≤2 s，
     交互钩子（实例解锁 / promptSecret）最长 60 s。
  8. 限制：500 节点、深度 12、state 64 KB、返回树 512 KB、list 单屏 200 项、
     单页动作 128 个。
  9. P3 拆成 **3a（JSCore / API）** 与 **3b（页面模型）**；3b 才落 `ui.pages` / `ui.overrides`。
- **理由**：
  - 跨端可映射：同一棵语义树在 iOS / Android / desktop 映射到各自设计系统。
  - 不引入第二信任域：页面不是网页，没有 HTML/JS 桥/远端内容。
  - 可校验、可限流：schema 枚举 + 节点数/深度/state 上限，安装期与运行时都能拦。
  - 表现力用组件词表换可控性；确实需要任意绘制时，应该做成宿主功能，而不是插件。
- **后果**：
  - 好处：复杂插件有正式落点；页面与宿主主题、无障碍、动效统一；
    插件拿不到控件与路径，安全边界不因页面而扩大。
  - 代价：组件词表成为兼容性资产，加项容易、改项/删项要走弃用流程；
    复杂布局仍需宿主提供新容器；P3b 工作量大（粗估 4～6k 行 ObjC）。
  - 约束：页面树只能在 v3 包出现；v2 宿主拒装 v3 包；
    `ui.web` 不再是复杂页面的默认答案，只在 P5 作为独立能力存在；
    纯 JSON 插件只能做静态页面，要动态页面必须写 JS。
- **落地**：`PLUGIN-PAGE.md`（完整契约）、`PLUGIN-API.md` 第七节（JS 入口）、
  `PLUGIN-COMPAT.md` 2.5（跨端约束）、`plugin.schema.json`（`ui.pages` / `node`）。

---

## ADR-023：P3/P4 扩展点与 1～10 号插件覆盖

- **状态**：已接受
- **日期**：2026-10-31
- **背景**：
  - 对 13 个候选插件做了可行性分析：简单级（徽标、主题、版本装饰、设置项）现有 slot 就能覆盖；
    复杂级（下载器、版本管理、整合包导出、实例守卫、启动参数、文件管理）需要页面模型之外的
    数据/动作扩展点。
  - 原 API 只有「写游戏文件」，没有「读游戏文件」「导出」「归档」「实例钩子」「游戏参数」
    「插件发起下载」；这些缺口会让 6 个复杂插件做不了。
  - #11 Air2 Server、#13 自动化暂放一放，接受后续做成内置功能，不强行塞进插件系统。
- **决策**：
  1. **新增 7 项权限**：`ui.contribute`（低）、`ui.override`（中）、`files.game.read`（中）、
     `files.export`（中）、`instance.guard`（中）、`launch.gameArgs`（critical）、
     `download.fetch`（中）。
  2. **新增 slot**：`home.section`、`launch.overlay`（v2）；`home.page`、`versions.list.page`（v3）。
  3. **新增 API**：`air2.files.list/read/export`、`air2.archive.list/extract/create`、
     `air2.download.fetchToFile`、`air2.crypto.digest`、`air2.instance.beforeOpen/beforeEdit`、
     `air2.launch.addGameArg`、`onLaunchResult`、`air2.ui.promptSecret`。
  4. **整合包导出**：`mrpack` + `zip` 两种格式；`archive.create` 生成临时归档，
     `files.export` 交给系统分享面板。插件不能指定任意落盘路径。
  5. **`launch.overlay` 明确为启动器自己的启动遮罩**（点启动后、游戏画面前），
     不是 Minecraft 游戏内加载界面；只能叠加只读信息，不能阻塞启动链。
  6. **`schematics/**` 加入 `files.game.write.content` 白名单**（蓝图文件）。
  7. **下载 / 版本只做过滤器 + 事件**：`download.source` / `version.filter` 只影响展示与候选，
     不替换下载引擎；`download.fetchToFile` 是插件发起的独立任务，不进引擎主链。
  8. **#11 Air2 Server、#13 自动化**：不做插件，后续按内置功能评估。
- **覆盖口径（1～10）**：

| 类别 | 需要的扩展点 | 里程碑 |
|---|---|---|
| 简单级（徽标 / 主题 / 版本装饰 / 设置项） | `ui.contribute` + slot + `version.decorate` | P2 |
| 版本列表 / 详情增强 | `versions.list.page` + v3 页面 + `version.filter` | P3b / P4 |
| 下载器 / 镜像管理 | `download.source` + `download.fetch` + v3 页面 | P4 |
| 整合包导入 / 导出 | `files.game.read` + `archive` + `files.export` + v3 页面 | P4 |
| 实例守卫 / 解锁 | `instance.guard` + `ui.confirm` / `promptSecret` | P4 |
| 启动参数 / 游戏参数 | `launch.args` / `launch.gameArgs` / `launch.properties` | P3a |
| 文件管理 / 蓝图 | `files.game.read` + `files.game.write.content` + `schematics/**` | P4 |

- **理由**：
  - 扩展点按「数据 / 动作 / 页面」三类补齐，而不是为每个插件写专用 API。
  - 读与写分权、导出与读分权，避免「能读就能外传」的默认路径。
  - 游戏参数与 JVM 参数分段，保留 `launch.args` 的审计边界。
  - #11 / #13 需要长期运行的后台服务与系统级自动化，超出「单进程 JSCore + 能力注入」模型；
    强行插件化会破坏安全边界，所以明确暂放。
- **后果**：
  - 好处：1～10 号插件有明确落点；P3/P4 的工作量可按 3a/3b/4 拆分；
    下载/版本仍然只做过滤器 + 事件，不碰引擎主链。
  - 代价：权限从 17 项增到 24 项，安装页更长；P4 范围变大（读/导出/归档/实例/下载任务）；
    页面模型与 `ui.override` 增加 P3b 工作量。
  - 约束：新增权限 id 永不改名；`plugin.schema.json`、`PLUGIN-SECURITY.md` 第二节、
    注册表 `permissionsGranted` / `criticalGrants` 三处必须同步。
- **落地**：`PLUGIN-API.md` 第四/五节、`PLUGIN-SECURITY.md` 第二节、
  `PLUGIN-COMPAT.md` 2.2/2.3、`plugin.schema.json` 权限与 slot 枚举。

---

## ADR-024：critical 授权改为权限集绑定 + 哈希白名单

- **状态**：已接受（**取代 ADR-021 决策 5**；ADR-016 决策 6 的「签名+哈希覆盖」不受影响）
- **日期**：2026-10-31
- **背景**：
  - v2 把 critical 授权绑定为 `(pluginId, packageHash, permissionId)`：包内容一变就全部重新确认。
    实际后果是**每次更新都要把 3～10 个 critical 的三次确认重走一遍**（最多 30 个弹窗）。
  - 插件迭代的常态是「改 bug / 换图标 / 改文案」——这类更新不动任何能力，
    却要用户连点 30 次「我已知晓」。用户的行为是**闭眼连点**，三次确认退化为仪式，
    比不重确认更危险：它训练用户忽略高危文案。
  - 哈希本来就不该承担「信任」职责（ADR-021 已明确「哈希是完整性工具，不是信任工具」）。
    把一个完整性值当成授权失效条件，是把两件事混在一起。
  - 真正的风险信号是「这个插件**多要了一样能力**」，而不是「它的字节变了」。
- **决策**：
  1. **主键固定为 `(pluginId, permissionId)`**：critical 授权不再绑定 `packageHash`。
  2. registry 新增 **`approvedHashes`**：`sha256` 数组，新值前插、**最多保留最近 5 个**，
     记录「用户在哪些内容上点过同意」。它**不授予任何权限**，只用于更新页展示、管理页取证
     与崩溃报告关联；丢失或被篡改不影响授权有效性。
  3. registry 新增 **`permissionSet`**：上一版 manifest 的规范化权限集
     （`id:risk` 按 id 排序、`\n` 连接）。升级时用它判断「权限集是否变了」，
     不依赖旧版本目录是否还在。
  4. **包哈希变化但权限集未变 ⇒ 不重确认**：更新页显示「内容已更新，权限未变」，
     并把新哈希追加进 `approvedHashes`。组合风险判定**不缓存**，仍按新 manifest 重算。
  5. **只有两种情形重走三次确认**：① **权限集新增 / 变更 critical**（新增 critical、中→critical），
     ② **`major` 跨版本**（`majorVersion` 与当前 `major` 不等，全部 critical 重确认）。
  6. **权限集缩小 ⇒ 自动撤销多余项**，不弹窗、不要求确认；只写一条诊断日志。
     风险下调（critical → 中）同理：移入 `permissionsGranted`，默认开启、可关。
  7. 新增 **`source`** 取证字段：`kind` ∈ {`local-import`, `url`, `share-sheet`, `dev-dir`}，
     `sourceDetail` 记录域名或文件名（可空），`installedAt` 记录本次安装时间。
     管理页**只陈述事实**（「从网址安装（example.com）」），**不做好坏判断、不挂任何徽标**——
     没有可信身份源就不要伪造评价体系。
  8. 新增「**等价后果翻译**」对照表（`PLUGIN-SECURITY.md` 第九节）：24 项权限各有一句人话后果，
     安装页 / 确认页 / 管理页**必须**显示这句话而不是权限 id；每条 ≤ 30 汉字，只描述行为、
     不写评价词。
  9. 安装页权限按**后果**归为 5 组（改游戏文件 / 联网 / 读你的数据 / 启动参数 / 改界面），
     默认折叠、组标题写后果、critical 仍逐项确认，不提供整组授权。
  10. `type: json` 的表达力上限写进作者指南（`PLUGIN-AUTHORING.md` 第五节）：
     只做静态展示、声明式 `host.*` 动作、静态过滤；计算 / 循环 / 异步 / 状态机一律需要 `js`。
- **理由**：
  - **重确认必须对应真实风险变化**。权限集是「能力」的精确表达，字节不是。
    锚在权限集上，每次重确认都能告诉用户「它多要了什么」，文案才有说服力。
  - **减少授权疲劳**是安全措施，不是体验优化：30 个弹窗换来的是用户不再读文案。
  - **`approvedHashes` 保留取证能力**：仍然知道用户同意过哪些内容版本，
    但不再用它做门禁，避免「改个图标 = 全部失效」。
  - **缩小权限自动撤销**：缩小权限是降风险行为，不应该惩罚用户（弹窗、重审）。
  - **来源只写事实**：取消签名后没有任何可信来源标签，任何「可信/已验证」措辞都是新的谎言。
- **后果**：
  - 好处：常规更新零打扰；重确认次数降到「真的加能力」时；更新页有一句诚实的
    「内容已更新，权限未变」；取证信息（来源 + 同意过的哈希）完整。
  - 代价 / 残余风险：
    - 插件可以在**不新增权限**的前提下换掉实现（例如同样用 `files.game.write.content`
      写入一个不同的 jar）。**这不是新漏洞**：授权的是能力，不是某份代码；一个已授权的
      `write.content` 本来就能写任意内容。要收紧只能回到「每次更新都全量重审」，
      而那已被证明会被用户闭眼跳过。
    - `approvedHashes` 只有 5 个：更早的同意记录会被丢弃，取证时只能看到最近 5 版。
    - `major` 判定依赖作者是否老实抬版本号。作者可以不抬 —— 所以 `major` 是**补充**
      门槛，真正的门槛是权限集。
    - 「同版本不同内容」仍然拒装（`E_SAME_VERSION_DIFFERENT_CONTENT`），这条是唯一
      在安装期强制用户注意内容变化的硬规则。
  - 约束：**不得**再把 `packageHash` 重新引入 critical 授权的有效性判定；
    `criticalGrants` 里不允许出现 `packageHash` 字段；`approvedHashes` 上限固定 5 个。
- **落地**：`PLUGIN-SECURITY.md` 3.1 / 3.2 / 3.2.1 / 3.3 / 3.4 / 3.5 / 6.3 / 6.4 / 8.1 / 第九节；
  `PLUGIN-SYSTEM.md` 4.5 / 第六节（registry 字段、写入规则、迁移）/ 第七节（P1/P2 验收）；
  `PLUGIN-AUTHORING.md` 3.3 / 第五节 / 9.2 / 9.3；`P0-V3-CHANGELOG.md`。

---

## ADR-025：安装「会修改启动链的插件」须逐次通过 10 次免责确认（不缓存同意）

- 状态：已接受
- 日期：2026-10-31

  - 背景：第三方插件可以申请 `launch.args` / `launch.gameArgs` / `launch.classpath` /
    `launch.env.code` / `java.agent` / `native.code`，这些能力允许它在**游戏主类之前**
    追加参数、改类路径、注入 javaagent 或原生代码。启动链被这样改动后，游戏起的失败
    （启动不了 / 黑屏 / 闪退 / 存档损坏）无法与「启动器的问题」区分，真机迭代时的
    失败报告会因此失真。用户要求：**装之前**把责任边界逐次说到位（10 次），
    而不是靠一句 toast 或一次总同意。
  - 决策：
    1. **判据只有一个**：`A2PluginLaunchChainRisk`（Core/Plugin）的判据集合 ——
       `launch.args`、`launch.gameArgs`、`launch.classpath`、`launch.env.code`、
       `java.agent`、`native.code`；manifest 申请了其中**任意一项**即视为「会修改启动链」。
       ★不按风险级推导★：`files.game.write.content` / `version.patch` / `native.module` 同为
       critical 但不改「游戏怎么被启动」，它们走各自的三次确认（ADR-021 / ADR-024）。
    2. **时机**：`A2PluginInstaller` 完成校验与版本规则、**换目录和写 registry 之前**调用
       闸门（`A2PluginLaunchChainGate`）。放校验之前 = 用户白点 10 次才被格式/降级规则拦下；
       放写盘之后 = 已经来不及。
    3. **形式**：`A2PluginLaunchChainConfirm` 逐个弹 10 次 `UIAlertController`（alert 样式，
       不用 ActionSheet），点了才弹下一个；标题 `修改启动链的插件（n/10）`，正文每次完整
       重述「插件 <名称> 申请了会修改启动链的权限：<人话名单>」+ 固定免责句，第 10 次
       追加「继续即表示你已知晓并自行承担后果」；按钮 `取消` / `继续（n/10）`，
       第 10 次为 `我已知晓，安装`。
    4. **取消语义**：任一次取消 ⇒ 安装终止（清暂存、不写 registry、以 `E_USER_CANCELLED`
       返回）。★没有闸门也拒装★（`E_LAUNCH_CHAIN_UNCONFIRMED`）：少传一个 block 就跳过
       确认的话，这道门等于不存在。
    5. ★不缓存同意★：没有 NSUserDefaults 键、没有进程内标志，每次安装都从头走完 10 次。
  - 理由：逐次确认（而非一次总同意）能挡住「习惯性连点」；把确认挂在**安装**而不是**启动**
    上，是因为「启动链被改了」这个事实在安装时就已确定，而启动时既不知道是哪个插件改的、
    也不该让用户为上一次安装反复付费（主树 ADR-014 的渲染器侧确认已因此撤销）。
  - 与 critical 三次确认的关系：两者目的不同、都保留 —— 10 次是「我知道这个包会动启动链，
    我自担后果」，三次确认是「我授予它某一项 critical 能力」（授权页内，逐项、5 秒倒计时）。
    10 次**不**授予任何权限，安装后的低/中默认值与 critical 默认关的规则不变。
  - 并发 / 线程：闸门是同步 BOOL 返回的（10 次弹窗本来就要等），因此**安装必须在非主线程
    执行**；同步版确认窗在主线程被调用时直接按取消处理（拒绝主线程自锁）。
  - 落地：`Air2/Core/Plugin/A2PluginLaunchChainRisk.[hm]`（判据集合 + 人话名单）、
    `Air2/Core/Plugin/A2PluginInstaller.[hm]`（闸门与取消清理）、
    `Air2/Core/Plugin/A2PluginManifest.[hm]`（`E_LAUNCH_CHAIN_UNCONFIRMED` / `E_USER_CANCELLED`）、
    `Air2/UI/Plugin/A2PluginLaunchChainConfirm.[hm]`（10 次弹窗与同步桥）、
    `Air2/UI/Plugin/A2PluginListViewController.m`（导入走后台安装 + 收尾）、
    `tests/Plugin/plugin_installer_tests.m`（判据集合 / 三态闸门 / 磁盘无残留）。

---

## ADR-026：双后端（自研 + Pojav）与统一输入系统的所有权边界

- **状态**：已接受（Phase 0 冻结；详细设计与分阶段计划见
  `/docs` 外的实施计划文档《Air2 双后端与统一输入系统 — 设计与实施计划》v5）
- **日期**：2026-12-05
- **背景**：
  1. **产品事实，不是技术偏好**：自研后端只覆盖 1.17+。1.16.5 及以前的 LWJGL2 链路
     自研侧没有实现（`a2_launch` 走的是 LWJGL3 + kopper/metallum 那条路）。
     要让「玩旧版本」成立，Pojav 后端不是可选项，是唯一路径。Pojav 同时也能跑高版本，
     因此它还是「多一种选择」——但这属于加分项，不是引入它的理由。
  2. **真正的冲突不是「接口缺失」，而是进程级资源所有权重叠**。四个所有权当下各有两套：
     | 资源 | 自研 | Pojav |
     |---|---|---|
     | JVM 生命周期 | `gJvmUsedInProcess`（`a2_launch.m`） | `a2_launch_jvm_created`（`JavaLauncher.m`） |
     | surface | `A2GameHostView` + `a2_gl_bridge` | `SurfaceViewController` + `egl_bridge` |
     | 输入出口 | `a2_input_post_*` | `CallbackBridge_nativeSend*` |
     | 数据真相 | `A2Account` / `A2Version` / `PLProfiles` 之外的仓内模型 | `POJAV_HOME` / `PLProfiles` / `Tools.java` 账号档 |
     两份所有权同时活着，症状是「第二个建 VM 的人拿到 SIGTRAP」「surface 被两处
     `makeCurrent` 抢」「一次点击被投递两遍」。这类 bug 无法靠加锁解决，只能靠
     「一个资源只有一个所有者」。
  3. Pojav 代码成熟度低于自研（`JavaLauncher.m` 3508 行、`SurfaceViewController` 3826 行）。
     本轮目标定为「搬进来能稳定跑」，代码质量债留到后续单独重构；因此**允许为适配修改
     必要文件，但核心逻辑不动**（见决策 3）。
- **决策**：
  1. **目录与层（本 ADR 同时完成登记）**：
     - `Air2/Player/Backends/`：`A2GameBackend` 协议 + `A2SelfBackend` + `A2PojavBackend`，
       以及子目录 `Pojav/`（物理隔离区，见决策 3）；
     - `Air2/Player/Jvm/`：`A2JvmHost`（进程级 JVM 唯一所有者）+ `A2BackendRequestBuilder`；
     - `Air2/Core/Backend/`：`A2BackendCapabilities` / `A2BackendRequest` /
       `A2BackendFacts` / `A2BackendMatrix` / `A2BackendPolicy` / `A2BackendSession`，
       **Foundation-only，不 import UIKit**，因此能在 macOS 上用 clang 直接单测。
     依赖方向沿用 ADR-002：`App → UI → Player → Core → Bridge`，`Core/Backend` 只被
     `Player` 依赖，绝不反向。
  2. **五条所有权不变式**（每条都必须有机器校验，否则等于没有）：
     - **O1 进程级 JVM**：JVM 由 `A2JvmHost` 独占——唯一 created 标记、唯一 launch 入口、
       唯一线程策略决定者。lint：`a2_launch_jvm_with_argv` 只允许出现在 `Player/Jvm/`。
     - **O2 会话级后端**：同一时刻只有一个 `A2BackendSession` 处于 `Running`；
       surface 与输入 sink 绑定到该会话，会话结束即解绑。
     - **O3 全局唯一设施**：JIT 闸门 / 崩溃处理器 / 日志 sink / 路径解析 / 渲染器目录
       由主线唯一提供，后端**只读**，不得二次安装或二次请求（Pojav 侧
       `ameInstallCrashCapture`、`A2JITLauncher` 的调用点去掉，源码保留）。
     - **O4 输入**：单一 `A2InputMap`，同时只有 1 个 active sink；事件带 route 标签，
       非当前后端的事件直接丢弃。
     - **O5 代码与构建**：Pojav 源码物理隔离在 `Player/Backends/Pojav/`，只经
       `A2PojavBackend` facade 暴露；Java 侧独立 jar。
     只保三条时保 **O1 / O4 / O5**——它们分别对应「必崩」「必出诡异输入 bug」
     「必退化成两套应用」。
  3. **Pojav 源码引入方式**：源码复制 + commit pin，不用 submodule。
     - pin：`fix/logging-pojav-renderer @ 1a6deae`（该分支是本仓 Pojav 链上最完整的一份：
       集齐 Acounts 修复、`Tools.java` account 字段、`UIKit.java` 去掉硬编码包名、
       `MinecraftAccount` uniqueID 兜底等 7 项关键修复；比 `feat/plugin-p1` 多的 3 处
       差异都是必要修复）。
     - 保留上游 GPL 头与版权声明，`Pojav/README.md` 记上游 repo/commit/改动摘要。
     - **两级判据**：✅ 可改 —— 接线（调用点）、装配（依赖注入）、数据来源（换成本仓
       模型）、日志出口、路径、VC 嵌入方式、平台 API、构建文件；
       ⛔ 不可改 —— 启动算法、渲染转发语义、输入事件语义、数据结构语义。
       判据只有一句：**「不改就跑不起来 / 就越界」才改，「改了更好看/更短/更现代」不改。**
     - 每处改动打 `A2-ADAPT[reason]:` 标记（reason 取自 10 项枚举），并在
       `Pojav/PATCHES.md` 台账登记；lint 做**双向校验**：代码里多少处标记，
       台账就必须有多少条，反之亦然。
  4. **Java 侧必须拆独立 jar**：Pojav 的 Java 类与自研 `air2-launch.jar` 分开打包，
     `make -C JavaApp verify` 继续断言 `net/kdt/pojavlaunch` 命中 = 0。
     理由：两套 `launch` 入口类同名（`net.kdt.pojavlaunch.JMinecraft` 与自研主类），
     同 jar 会出现「谁在 classpath 前面谁赢」的隐式行为，且 CI 无法判定。
  5. **输入统一到一张映射表**：`A2InputMap`（Foundation-only）是唯一映射入口，
     两个出口（self / pojav）由 session 激活其一；`feat/input-map` 分支上已有的实现
     只取 `13436f6` / `1a1f4c5` 两个提交并改名 `A2InputRouter` → `A2InputMap`
     （避免与 `Natives/Input` 里的 C 侧 router 混淆）。
  6. **JRE 由版本推导，不由用户默认值决定**。现状 `A2LaunchSession` 默认取 `java-25`，
     1.17/1.20 会拿着 25 去启动（正是 `A2BackendMatrix` 要修掉的坑）。
     矩阵是**代码里的 const 表**，不是配置项——配置化会让「代码不支持但配置说支持」变成可能。
- **§15 四条裁决的落定**：
  | # | 决策 | 结论 | 偏离/说明 |
  |---|---|---|---|
  | 1 | Pojav 引入方式 | 源码复制 + pin + GPL 头 | 同决策 3 |
  | 2 | 触控层归属 | Pojav 会话用自己搬入的控件，主线会话用 `A2GameControlsView`；两者都走同一 `A2InputMap` | 代价是两套观感不同，等后续优化统一 |
  | 3 | 高版本 Pojav | 用户可选、标「实验」、不阻塞发布；26.3 SDL 黑屏验证通过前不进默认推荐 | 兑现「多一种选择」，不拿未验证路径当默认 |
  | 4 | JRE 打包 | ★偏离计划默认值★：**保持四档全内置**（`d556d64` 已使 CI 拉齐 j8/j17/j21/j25，缺任一档失败），不改为「只带 25 + 首启下载」 | 理由见下「偏离说明」 |
  - **偏离说明（裁决 4）**：计划默认值以「包体积」为优化目标，但本轮的第一约束是
    **稳定**。首启下载把「能不能启动」耦合到网络与镜像可用性上，而旧版本本来就是
    本次要交付的主功能；四档内置让「1.12.2 能不能跑」只取决于代码，不取决于下载通道。
    代价是产物变大（每档 ~80MB）。若将来确需瘦身，做「首启下载 + 断点 + 校验 + 镜像回退」
    作为独立特性（Phase 4 之后），且必须保留四档内置作为兜底开关，不得直接替换。
- **后果**：
  - 正：旧版本获得唯一可行路径；自研链路零回归（`A2LaunchSession` 不重写，只把「建 VM」
    一步改调 `A2JvmHost`）；每一阶段都有回退点，默认关闭，可一键退回纯自研。
  - 负：两套控件观感不同；Pojav 代码债（3900 行级文件）延后偿还；产物含四档 JRE。
  - 明确不做（YAGNI）：映射编辑器、插件参数对接 Pojav、跨端（Android/HarmonyOS）复用、
    Pojav 代码风格统一。
- **机器校验落点**：`scripts/lint_structure.sh` 第 10 段「后端边界」
  （5.1 pojav 字样只在隔离区 / 5.2 隔离区不得 import 上层 / 5.3 JVM 唯一入口 /
  5.4 输入唯一出口 / 5.5 环境变量唯一出口 / 5.6 后端 ID 字面量单一来源 /
  5.7 主线禁 `if (backend == pojav)` / 5.8 `A2-ADAPT` reason 枚举合法 /
  5.9 `PATCHES.md` 台账双向校验）。
  注：计划文档里写作「第 5 段」，是因为该文档按「新增段的语义编号」计数；
  脚本里 1–9 段已被占用，故实现为**第 10 段**。

---

## ADR-027：Pojav 全局设施表（`environ.h`）的接法

- **状态**：已接受（2026-12-05，Phase 3 前置；B-3 开工前必须定，否则第一天就卡）
- **日期**：2026-12-05
- **背景**：
  Pojav 的 `Air2/Player/Context/environ.h`（108 行）不是普通头文件，而是一张**全局变量
  声明表**：`events[8000]` + `eventCounter`（输入队列）、`windowWidth/Height`
  `guiScale` `cursorX/Y`（窗口状态）、`GLFW_invoke_*` 十个回调指针、以及
  `runtimeJavaVMPtr` / `runtimeJNIEnvPtr`（当前 JVM 句柄）。
  ADR-026 的 O4 只写了「全局设施各自唯一所有者」，没有回答「Pojav 这套表归谁」。
  不定这件事，B-3 搬 `JavaLauncher.m` 时会面对两个选择：照抄一张新表（等于第二份
  JVM 真相），或者边搬边改（3500 行里 30 多处引用，改到哪算哪）。
- **决策**：
  1. **整张表留在隔离区，不进共享层**。它不是「基础设施」，是 Pojav 会话的私有状态；
     放到 `Air2/Player/` 或 `Core/` 只会让自研链也被迫看见 `events[8000]`。
  2. **只有 JVM 句柄需要归一**。`runtimeJavaVMPtr` / `runtimeJNIEnvPtr` 是「当前 JVM
     是谁」的第二份答案，与 O1 直接冲突。做法是：`A2JvmHost` 在启动成功后把
     `JavaVM*` / `JNIEnv*` 通过 facade 注入点交给后端
     （`-[A2PojavBackend adoptJavaVM:env:]`），由后端写入自己的表 ——
     写入只发生在**会话绑定**那一刻，host 始终是唯一真值来源。
  3. **禁止 Pojav 自己 `AttachCurrentThread` 后写全局指针**。它要用 env，
     向 host 要；host 负责 attach 并记账。理由：两处 attach 会产生两个 `JNIEnv*`，
     而 `JNIEnv` 是**线程私有**的 —— 拿错线程的 env 调 JNI 是「偶尔崩、偶尔正常」
     那一类最难查的问题。
  4. **输入队列（`events` / `eventCounter`）本轮保留原样**，由 Phase 6 的
     `A2InputMap` 统一时再并入。在此之前靠 O2 保证「同一时刻只有一个会话在跑」，
     会话结束时清空队列 —— 不做跨会话复用，也不提前抽象。
- **后果**：
  - 正：B-3 可以原样搬 `JavaLauncher` / `utils`，不必为了「全局表放哪」重写 30 处引用；
    JVM 指针仍只有一个写入源；
  - 负：隔离区内长期存在一张 30+ 项的全局表，读代码时要记得「它的生命周期 = 会话」；
  - 明确不做：把 `environ` 改造成 `@interface`、给每个变量配 getter/setter、
    用依赖注入替换全局 —— 这些都要改 3500 行调用方，收益只是「好看」。
- **落地时机**：`adoptJavaVM:env:` 在 B-3 搬入 `JavaLauncher` 时一并加，
  与 `gJvmUsedInProcess → A2JvmHost.jvmAlreadyCreated` 的改动同一个提交，
  避免出现「标记归 host、指针归 Pojav」的中间态。


---

## ADR-028：控件与手柄只留一套（推翻 §15-2 的「两套视觉层」）

- **状态**：已接受（2026-12-05，Phase 3 前置；用户裁决「不许做俩版本」）
- **日期**：2026-12-05
- **背景**：
  设计文档 §15-2 的默认值是「Pojav 会话用自己搬入的 `A2ControlLayout`，
  主线会话用 `A2GameControlsView`，两者共用同一张 `A2InputMap`」。
  这条默认值有两个隐含代价，写的时候没算进去：

  1. **控件配置要维护两份**。用户在 A 后端改一次布局，切到 B 后端不生效；
     布局文件、键位表、编辑器各一套。「共用一个出口」只保证事件不双投，
     不保证配置一致。
  2. **Pojav `Controls/` 是 20 个文件、约 8000 行**，其中编辑器 819、
     渲染器 845、布局模型 1226、摇杆 417、虚拟手柄 351、格式转换 1234。
     搬进来等于把「第二套控件系统」正式纳入维护范围。

  核查实际家底后发现：**主线早就有一套完整的控件系统，而且能力覆盖**：

  | 能力 | 主线现状 |
  |---|---|
  | 控件渲染与命中 | `Natives/Input/A2GameControlsView.m`(1957) |
  | 编辑模式（增删/拖动/缩放） | `a2_setEditing:` / `a2_addCustomControlWithTitle:` / `a2_removeSelectedControl` |
  | 布局持久化 | `a2_saveLayoutNow` / `a2_reloadSavedLayout` |
  | 导入导出 | `a2_exportControls` / `a2_importControls:` |
  | 格式解析（A2 / FCL / ZL2） | `A2ControlLayoutIO.m`(178)，含 `detectFormat:` |
  | 编辑器 UI | `Air2/UI/Screens/Settings/A2ControlsEditorViewController.m`(819) |
  | 合成输入出口 | `A2InputRouter.m`(70)，带未注册退化路径 |

  也就是说 §15-2 假设的「主线没有可复用控件、只能各用各的」不成立。
- **决策**：
  1. **控件只有一套，就是主线这套**。`A2GameControlsView` + `A2ControlLayoutIO`
     + `A2ControlsEditorViewController` 为唯一实现，两个后端都挂它。
     Pojav `Air2/Player/Controls/` 下 20 个文件 **不搬、不入隔离区、不进编译**。
  2. **控件模型固定为 8 个字段**：`{id, x, y, w, h, a, key, label}`
     （比例坐标 0..1 + 键码 + 文字）。这是唯一真相，不存在第二份布局格式。
     > **这是当前收敛点，不是永久上限。** 将来做「多屏幕尺寸 + 多启动器布局」深度优化时，
     > 模型要扩成带参考边的精确尺寸（`wPct`/`wRef`/`wPt`）、多键（`keys`）、
     > 图层与样式引用 —— `feat/control-system-runtime` 的 `A2ControlLayoutIO`(480)
     > 已经按这个方向写好了，输出字典里就有这些字段，只是当前控件还不消费。
     > 届时**扩字段而不是加第二份格式**：8 字段是「最小可跑集」，扩展要向后兼容
     > （旧布局能读、新布局旧控件降级可跑），不是推翻重来。
  3. **Pojav 旧配置降级导入，且必须显式告知**。已实测：主线 FCL 解析只取
     `baseInfo.{xPosition,yPosition,percentageWidth,percentageHeight}`
     + `event.pressEvent.outputKeycodes[0]` + 四向键码 + `text`；
     Pojav 原解析器读 100+ 个字段（颜色、圆角、描边、透明度、
     多事件 autoClick/longPress/doubleClick、followOption、lockThreshold、
     摇杆样式、背景填充等），**这些样式一律不迁移**。
     ⇒ 导入 FCL/ZL2 后按钮位置/大小/键码/文字正确，**外观回到主题默认**。
     这是有意的降级：样式字段没有承载处，硬加就是给 8 字段模型开 100 个口子。
     导入结果页必须写一句「样式未迁移，已套用当前主题」，**不许静默**。
  4. **物理手柄补在共享层**，这是唯一真缺口（主线 0 处 `GCController`）。
     新增 `Natives/Input/A2GamepadInput.{h,m}`：
     - 输入源：`GCController`（MFi / Xbox / DualShock）
     - 输出：`a2_input_post_key` / `a2_input_post_mouse`（`A2InputRouter` 已有）
     - 配置：读主线布局与设置，**不读 `POJAV_HOME/controlmap`**
     - 生命周期：跟随会话，`A2BackendSession` 结束时注销回调
  5. **隔离区范围收窄**：`Air2/Player/Backends/Pojav/` 只放真碰 JVM/GL/Java 的
     代码。任何 UI、控件、输入映射都不进 —— 它们属于共享层。
- **后果**：
  - 正：控件配置只有一份，切后端布局不变；Pojav 侧少搬 8000 行；
    隔离区的 R2 规则不必开「纯数据头」口子（原 B-2 的阻塞消失）；
  - 负：Pojav 老用户导入自己调过的布局会掉样式（保留位置与键码），
    需要一次性的「样式未迁移」提示；押注主线控件长期演进，
    Pojav 控件的一些模式（`followOption`、`autoClick`）在主线模型里没有对应物，
    短期不补；
  - 明确不做：把 Pojav 的 100 字段搬进 8 字段模型、写字段映射翻译表、
    双模型互转 —— 这些都会让「一套」变成「一套半」。
- **落地顺序**：
  1. 本 ADR + 修订设计文档 §15-2（已做）；
  2. `A2GamepadInput` 纯逻辑（摇杆方向/死区/映射查找）先写行为断言再实现；
  3. 真机验：同一份布局文件，分别用 self 与 pojav 会话加载，截图比对按钮位置一致。

---

## ADR-029：Pojav 的「档案 / 偏好」层用壳，不搬上游 `.m`（推翻 SOURCES.md §4 的「✅ 搬」）

- **状态**：已接受（2026-12-08，B-3a 搬运时实测得出）
- **日期**：2026-12-08
- **背景**：
  `SOURCES.md` §4 的适配表原写「`PLProfiles` / `PLPreferences` / `LauncherPreferences`
  保留接口、替换内脏」，隐含前提是「把这些 `.m` 搬进来再改内脏」。
  B-3a 逐文件解 import 之后，这个前提不成立：

  | 文件 | 行数 | 搬进来立刻撞上的东西 |
  |---|---:|---|
  | `PLProfiles.m` | 257 | `#import "A2JREManager.h"` —— **本仓没有这个头**（本仓是 `A2JavaRuntimeCatalog`） |
  | `LauncherPreferences.m` | 564 | 同上 + `config.h` + `UIKit+hook.h` |
  | `PLPreferences.m` | 623 | 同上（`config.h` / `UIKit+hook.h`） |

  也就是说，原样搬进来要**先为 `A2JREManager` 造一层适配**，而那一层只服务于
  「上游 `.m` 的内部实现」—— 一个我们马上要替换掉的东西。

- **决定**：
  1. **不搬这三个 `.m`**。只搬它们的**头**（`PLProfiles.h` / `PLPreferences.h` /
     `LauncherPreferences.h`，已在 B-3a 落地），因为 `JavaLauncher.m` / `utils.m`
     只需要**接口**；
  2. 实现改成**壳**：`PLProfiles` 壳转调 `PojavProfileProjection`（已落地，9 组 89 条断言），
     `PLPreferences` 壳转调 `A2Settings.objectValueForKey:` / `updateObjectValue:forKey:error:`
     （已落地，27 条断言）；
  3. 于是 `A2JREManager` 的适配**根本不需要做** —— `javaMajor` 由调用方作为
     `catalogJavaMajor` 传给投影，投影不认识 JRE 目录，也不需要认识。

- **理由**：
  - 「保留接口、替换内脏」的本意是**调用方一行不改**，而不是「上游 `.m` 一定要在场」。
    头在、签名在，调用方就已经不用改了；`.m` 是谁写的不影响这一点。
  - 上游 `.m` 里真正有价值的是**取值优先级**（profile → 设置 → 默认），而它已经被
    抽成纯函数并逐条断言过。剩下的字典读写与 JSON 保存，本仓有更好的实现
    （`A2Settings` 会做 JSON 类型校验，上游是静默丢值）。
  - 少搬 1444 行，且少一层只为过渡存在的适配器。

- **代价 / 风险**：
  - 上游 `.m` 里有一些**没有被接口暴露**的行为（例如 `PLProfiles.save` 的
    `jsonSanitizedObject:` 会把 `NSDate` 转成 ISO8601 字符串）。壳里不需要它们 ——
    因为投影保证输出是 JSON 合法值，不需要"事后清洗"。
  - 若将来真机发现某个行为只在那个 `.m` 内部（靠日志才能看出），
    处理方式是**补进投影并加断言**，不是把 `.m` 搬回来。

- **落地顺序**：
  1. 本 ADR + 修订 `SOURCES.md` §4 与 `docs/PHASE3-POJAV-WIRING.md` 的 S3（已做）；
  2. B-3b 只剩 `JavaLauncher.m` 一件大事（`ZinkConfig` → Phase 5，`A2MemorySettings`
     → `A2LaunchMemory`）；
  3. B-3c（`ios_uikit_bridge.m` / `PLLogOutputView.m`）与 S7 同批。

---

## ADR-030：B-3b 的适配边界 —— `JavaLauncher.m` 三处缺件分别「原样搬 / 改接 / 只搬声明」

- **状态**：已接受（2026-12-08，B-3b 开工前逐 `#import` 实测得出）
- **日期**：2026-12-08
- **背景**：
  `docs/PHASE3-POJAV-WIRING.md` §2 把 `JavaLauncher.h/.m`（83 / **3508** 行）列为 B-3b，
  并写「`ZinkConfig.h`（Phase 5 才定）、`A2MemorySettings.h` → 改接 `A2LaunchMemory`」。
  那句话是**方向**，不是方案 —— 3508 行边搬边改是这次最容易翻车的一步，所以先把
  「到底缺什么、每一处怎么处理」钉死再动手。

  实测 `JavaLauncher.m` 的 `#import`（`git show origin/fix/logging-pojav-renderer:Air2/Player/Context/JavaLauncher.m`）
  共 11 条，本仓不缺的是 8 条（`utils.h` / `PLProfiles.h` / `LauncherPreferences.h` /
  `AmeLaunchProgress.h` / `A2Logger.h` 已有；`config.h` / `environ.h` / `PLPreferences.h` 在 `Contract/`），
  真正缺的只有 3 条：

  | 缺件 | 上游位置/规模 | 本仓现状 | 结论 |
  |---|---|---|---|
  | `ZinkConfig.h` | `Air2/Player/Renderer/ZinkConfig.{h,m}`，652 行 | 无 | **原样搬**（见决定 1） |
  | `A2MemorySettings.h` | `Air2/UI/Screens/Settings/…` | ★**同名但完全不同的类**★：本仓 `A2MemorySettings` 是**设置页构建器**（`+ (A2SettingsSection *)buildWithHost:`，声明在 `Air2/UI/Screens/Settings/A2SettingsSections.h:62`），上游那个有 `shared.effectiveHeapMB` / `deviceMemoryMB` / `processLimitMB` / `mode` 四个成员 | **改接**，且**禁止**靠 `#import "A2SettingsSections.h"` 蒙混（见决定 2） |
  | `ios_uikit_bridge.h` / `PLLogOutputView.h` | `Air2/Player/Support/…`，46 / 31 行 | 无（B-3a 只搬了 `.m` 的同批兄弟，这两个头还没搬） | **只搬声明**（.m 属 B-3c，见决定 3） |

- **决定**：

  1. **`ZinkConfig` 原样搬，不写替身。** 理由：它 652 行**没有自己的存储** —— 全部输入来自
     `getPrefObject(@"zink.…")`（`ZinkConfig.m:372/409/413/416/419/450/471/486/529/537`），
     全部输出是 `setenv` + 一段 `activeConfigSummary` 串。而 `getPrefObject` 是
     `PLPreferences` 的接口，其实现按 ADR-029 已经决定由壳转调 `A2Settings`
     ⇒ **「第二套真相」的入口本来就被壳堵住了**，ZinkConfig 搬进来不新增入口。
     ★不要为了「zink 还没做」先写一个假 ZinkConfig★：那会立刻造出第二套 zink 配置语义。
     搬进来后它是**随包不启用**：只有渲染器选中 zink 时才被调用（`JavaLauncher.m:1588-1591`）。

  2. **`A2MemorySettings` 必须改名改接，且这是一处「名字陷阱」。**
     上游 `JavaLauncher.m` 要的是**内存档位模型**（可读的 `effectiveHeapMB` 等），
     本仓 `A2MemorySettings` 是**设置页的一段 UI**，两者同名不同物。
     若照字面 `#import "A2MemorySettings.h"`，本仓没有这个头 ⇒ 编译失败（这是**好事**，
     会当场暴露）；真正的危险是有人「顺手」把它改成 `#import "A2SettingsSections.h"`
     —— 那一步同时踩两条线：`UI/` 被隔离区 import（`verify_backend_boundary.py` R2 红），
     且形状对不上（没有 `effectiveHeapMB`）。
     ⇒ 做法：在隔离区新增 `PojavMemoryProjection`（纯函数），入参 = `A2MemoryProbe`
     （`Air2/Utils/A2LaunchMemory.h`）+ `A2Settings` 的内存档位键，出参 = `heapMB` 与
     一行可打日志的判据；`JavaLauncher.m` 的 4 处调用点（`:1868-1879`）改为调它。
     **`.h` 同名类不共存**：隔离区不新增叫 `A2MemorySettings.h` 的文件。

  3. **`ios_uikit_bridge.h` / `PLLogOutputView.h` 只搬头（声明），`.m` 仍留 B-3c。**
     头里只有协议/函数声明，无 `SurfaceViewController` 依赖；两个 `.m` 才是 import
     `App/` 的那两个文件。**不要**因为「反正都要搬」把头对应的 `.m` 一起搬进来。

- **理由**：
  - B-3b 的目标是「3508 行搬进来后能编、能读」，不是「把 Pojav 全搬完」。三处缺件里只有
    `A2MemorySettings` 真的需要新代码，另两处是「搬」与「不搬」的判断。
  - 判据全部可离线验证：`check_pojav_quarantine.py` 的 iOS 语法门（macOS runner）+
    `verify_backend_boundary.py` 的 R2 + 新增单测。不需要设备。

- **代价 / 风险**：
  - `ZinkConfig.m` 会随包（约 30 KB 源码，非资源），但 zink 运行时（`libglxshim` /
    `libEGL_mesa`）**现在不在包内**（只有 `libMoltenVK.dylib`）⇒ 这段代码在真机上
    短期内跑不到。这是**已知且接受**的：它进包是为了让 `JavaLauncher.m` 闭包自洽，
    不是为了现在启用 zink。
  - `PojavMemoryProjection` 与上游 `A2MemorySettings` 的取值会有差异（上游有「自动/手动」
    两档 + 设备物理内存上限）。差异点必须在投影里**逐条写注释 + 断言**，否则真机上
    「内存比上游小」这类问题要靠猜。

- **落地顺序**：
  1. 搬两个 UI 头 + `ZinkConfig.{h,m}`（不改一行代码）；
  2. 写 `PojavMemoryProjection` + 单测（纯函数，先有测试再改调用点）；
  3. 搬 `JavaLauncher.{h,m}`，只改 `A2MemorySettings` 那 4 处；
  4. 跑 `check_pojav_quarantine.py`（macOS 上必须真跑，不能是「跳过」）+
     `verify_backend_boundary.py`。

---

## ADR-031：Pojav 门面「已接线但默认关」—— 开关是 provider，不是设置项直读

- **状态**：已接受（2026-12-08，S5 落地当天）
- **日期**：2026-12-08
- **背景**：
  B-3 的四项前置（R1 按次入口 / R2 启动器搬入 / R3 jar 进包 / R4 门面接线）已全部完成，
  `check_wiring_readiness.py` = 4 / 4。但 **4/4 只证明「代码路径存在」，不证明「跑得起来」**：
  这条路上一次真机启动都没有过，而它后面还压着整个 surface（S7，`SurfaceViewController`
  3826 行未接）。如果这时让 `launchWithRequest:` 直接真启动，后果是：用户在 1.13–1.16.5
  上点启动 ⇒ 走 Pojav 链 ⇒ JVM 起来了、主类跑了、**没有 surface** ⇒ 黑屏或崩在 Java 侧，
  而失败现象与「后端没接线」完全一样，排查成本极高。

- **决定**：

  1. **门面接线完成，但默认关。** `A2PojavBackend.launchWithRequest:` 的完整路径
     （argv → 环境 → `A2JvmHost` → JLI）已经写好并单测覆盖，但受闸门控制：
     未注入 provider 或 provider 返回 `NO` 时，**只**返回 `A2PojavBackendErrorDisabled`，
     一个字节的 native 都不碰 ⇒ 生产行为与接线前**逐字相同**。

  2. **开关是注入的 provider，不是门面直读设置项。**
     `+setEnablementProvider:(BOOL (^)(void))`，语义与 `A2JvmHost setNativeOps:` 同款：
     装配在外层（App 层读 `A2Settings`），判断在内层。三个理由：
     - 门面不依赖设置系统 ⇒ 单测能在一个进程里跑「关 → 开 → 关」三态；
     - 设置项改了**立刻生效**（每次调用现取，不缓存）；
     - 「谁能打开 Pojav」这件事留在 App 层，将来做灰度/A-B 不用改后端。

  3. **`setenv` 归门面，且只在建 VM 之前做一次。** 这是全仓唯一一处"故意写进程全局状态"
     的地方，理由必须写下来：Pojav 的 Java 侧靠 `System.getenv("POJAV_HOME")` 定位游戏
     目录与 JRE，而 JVM 继承**进程**环境 —— 晚一步就设不进去。它**不跨启动泄漏**，
     因为 O1 保证一个进程只建一次 VM，之后不会再有"另一次启动"被它影响。
     每一处改动（旧值 → 新值）都进判据行 `[POJAV-BACKEND] launch … env=[…]`。

  4. **五条错误码必须分开，不许合并成"启动失败"。** 它们对应 UI 的四种不同处置：
     `Disabled`（去设置开）/ `WrongBackend`（开发期错误，打日志）/
     `InvalidRequest`（显示具体字段名）/ `AlreadyCreated`（**引导重启**，不是报错）/
     `LaunchFailed`（走 relaunch）。合并之后 UI 只能显示"未知错误"。

- **理由**：
  - 「已接线」与「已启用」是两件事，混在一起就无法表达"代码好了但还不能放用户用"这个真实状态；
  - 默认关让**回滚变成一行**（`setEnablementProvider:nil`），不需要改代码、不需要发版；
  - 4/4 是 Gate 4 的第一条，不是最后一条 —— 剩下四条全部要设备。

- **代价 / 风险**：
  - 「默认关」会被误读成"还没做"。⇒ 用 `statusLine` 的 `wired=YES armed=0` 两个字段区分，
    并在 `docs/PHASE3-POJAV-WIRING.md` §6.2 写明五条状态与 UI 处置的对应表。
  - 开关打开后仍可能失败：argv/环境这一层已被 41 条断言覆盖，但 **JLI 真建 VM +
    主类跑起来**这一段没有离线判据。⇒ 打开开关的前提是 Gate 4 第 2/3 条先过。

- **落地顺序**：
  1. ✅ 门面接线 + 默认关 + 9 组单测（`pojav_backend_tests`，41 条断言）；
  2. ✅ App 层注入 provider（读排障开关 `backend.pojav.enabled`，默认 NO）
     —— 已落为 `A2PojavBackendDiagnostics`，见 **ADR-032**；
  3. ⬜ 设备回来后：先只对 1.16.5 打开开关跑一次，日志确认
     `[POJAV-BACKEND] launch … outcome=0`，再放开 1.13.2 / 1.14.4。

---

## ADR-032：Pojav 开关的装配点与边界 —— 诊断层只做「注入 + 只读探测」，不做启动

- **状态**：已接受（2026-12-08，D2 落地当天）
- **日期**：2026-12-08
- **背景**：
  ADR-031 把开关定义成**注入的 provider**，但它的「落地顺序第 2 条（App 层注入）」一直空着。
  实测后果有两条，都足以让设备回来的第一轮测试白跑：

  ```bash
  grep -rn "setEnablementProvider" Air2/ --include=*.m   # 只有门面自己 ⇒ 没人注入
  grep -rn "A2PojavBackend alloc\|A2GameBackend>" Air2/  # 0 命中 ⇒ 没人实例化
  ```

  ⇒ 门面永远返回 `Disabled`，且整套 `A2PojavBackend` 一次都不会被调用。
  更要紧的是**排障可读性**：真机上「后端起不来」有三种形态，在日志里几乎一模一样 ——
  压根没走到这条路径 / 走到了但开关没开 / 开关通了但没人去 launch。分不开就只能猜。

- **决定**：

  1. **新增 `Air2/Player/Backends/A2PojavBackendDiagnostics`**（门面外层，主 target，
     不是隔离区）。职责只有两件：`+installEnablementProvider`（把开关接成 provider）
     与 `+diagnosticLine`（实例化门面 + 打只读状态）。
  2. **开关存 `NSUserDefaults`（键 `backend.pojav.enabled`），不进 `A2Settings`。**
     理由：A2Settings 是**用户可见**的设置（config.json + 设置页 + 迁移面），
     而这是排障开关 —— 与「自研启动链（`debug.rt_p1_runtime`）」「Duo 形态模拟」同族。
     ★读写点只有 `isEnabled`/`setEnabled:` 两个方法★，设置页只调用、不拼 key，
     所以不构成第二份真相。
  3. **探测行格式固定为** `[POJAV-BACKEND] probe provider=… armed=… | <门面 statusLine 原文>`。
     后半段**逐字拼接**，格式只在 `A2PojavBackend.m` 写一份 —— 两处各写一份就是两份真相。
     该格式是 `scripts/check_pojav_log.py` 的唯一判据来源。
  4. **装配点固定在 `A2AppDelegate` 的 `didFinishLaunching`**，早于任何 launch。
     放在这里而不是首次使用时：否则会出现「设置里开了、这次却还是 Disabled」的偶发问题。
  5. **★这一层不做启动★**：`launchWithRequest:` 需要一个 `A2BackendRequest`，
     而 request 的产出（plan 产出 / 内存预算 / JRE 解析）属于协调方（Phase 2）。
     在这里复制那套准备逻辑就是 ADR-026 第一条禁止的「第二份真相」。

- **理由**：
  - 「代码路径存在」（4/4）与「开关链路能通」是两件事：后者能**离线**证明，前者不能；
  - 探测行是唯一能把「压根没走到」与「走到了但没开」分开的证据（有 probe 行
    ⇒ 类已加载、门面能实例化）；
  - 不做启动 ⇒ 这一步对 self 链与生产行为**零影响**（provider 返回 NO 时
    一个字节的 native 都不碰），回滚是一行 `setEnablementProvider:nil`。

- **落地顺序**：
  1. ✅ 诊断层 + provider 注入 + 7 条单测断言（`pojav_backend_tests` 的 `TestDiagnosticsProbe`）；
  2. ✅ `A2AppDelegate` 注入 + 诊断页「游戏后端」分组的开关与探测行；
  3. ✅ `scripts/check_pojav_log.py`（判据脚本，6 条自测，已进 lint 第 11 段）；
  4. ⬜ **真启动**：Phase 2 协调方（`A2LaunchRunner` 切到 `A2JvmHost`）——
     到那一步 `--mode launch` 才有东西可判。

---

## ADR-033：Pojav 的 native 载荷 —— 必须带 `javaHome`，其余故意不带

- **状态**：已接受（2026-12-08，代码审查当天修）
- **日期**：2026-12-08
- **背景**：
  S5b 接线（ADR-031）把门面写成 `[A2JvmHost launchWithArgv:… nativeInput:NULL]`，
  桥接层注释给的理由是「Pojav 不需要路径注入 —— 它自己的 `-Dpojav.*` 已够」。
  这句话本身没错，但它把**两件事**混成了一件事：

  | | 是什么 | Pojav 需不需要 |
  |---|---|---|
  | `-Duser.dir` / `-Duser.home` / `-Djava.io.tmpdir` / `-Djava.library.path` | **路径注入** | 不需要 —— `JavaLauncher.m:2005-2019` 自己 push 进了 `margv`，也就是在 `request.jvmArguments` 里 |
  | `input.javaHome` | **JLI 的入参** | ★必须★ —— `a2_jli_candidate_paths` 只从它拼 `<home>/lib[/jli]/libjli.dylib`，无环境变量兜底 |

  所以空载荷的真实后果是：`a2_vm_launch_with_jli` 判 `javaHome.length == 0` ⇒
  `A2JLIRCBadArgs` ⇒ `a2_launch.m` 返回 **-14**（「JLI 入口入参非法」）。
  **Pojav 一次真启动都跑不起来，而 41 条断言全绿。**

- **为什么测试没抓到**（比 bug 本身更值得记）：
  ```objc
  static int FakeForceEntry(int argc, const char *const argv[], const void *nativeInput, int policy) {
      gForceCalls++; gForceLastPolicy = policy; CaptureArgv(argc, argv);
      return gNativeRC;          // ← nativeInput 连存都没存
  }
  ```
  断言覆盖了 `entryPolicy==1`、argv 逐项、env 生效，唯独没验「载荷里有没有 javaHome」。
  判据脚本同样只判 `launch`/`entry`/`outcome`，没有能暴露空载荷的字段。
  ⇒ **测试证明了错的东西**：它证明的是"门面调了 forceEntry 且参数对"，而不是"这次启动能成"。

- **决定**：
  1. 门面构造 `A2LaunchInput`，**只填 `javaHome`**，其余七项保持 `nil`；
     `nativeInput` 传它的地址（栈上，只在调用期间存活，与 `A2JvmHost` 的约定一致）。
  2. 门面**自己再判一次** `javaHome` 非空并 fail closed：argv builder 虽已拒过，
     但那条判据将来若被放宽，漏下去的症状是 native 的 -14 —— 离现场太远。
  3. 其余字段**故意留空**，理由写进代码注释：`-D` 那四条已在 `request.jvmArguments` 里，
     再填一遍就是「同一语义两条来源」（R3 虽按 key 去重，"两处都能决定"本身就是 O5 要防的）。
  4. 判据行加 `payload=1` 字段（★可 grep★），`check_pojav_log.py --mode launch`
     新增一条 `payload` 判据；老日志（无该字段）判红并指向本条 ADR。
  5. `check_wiring_readiness.py` 的 R4 从**负向**（"没有 NotWired 字样"）改为**正向**：
     必须同时看到"调 `A2PojavArgvBuilder`"与"调 `A2JvmHost launchWith…`"两条证据，
     并补三个阴性对照（只组 argv / 只建 VM / 实现体被清空）。

- **理由**：
  - 这是本轮唯一一条「代码写完了但一跑必挂」的缺陷，且**完全可离线发现、离线修复**；
  - 修法不碰 self 链、不碰 native、不新增调用点，只是把 request 里已有的字段搬进结构体；
  - 「测试没抓到」的根因（假实现吞掉参数）值得单独立规矩：**假实现必须记录全部入参**，
    否则测的只是"调用发生了"，不是"调用对了"。

- **落地**：
  1. ✅ `A2PojavBackend.m` ⑥ 段（载荷构造 + fail closed + `payload=1` 判据）；
  2. ✅ `A2JvmHostNative.m` 的 `forceEntry` 注释（区分「路径注入」与「JLI 入参」）；
  3. ✅ `pojav_backend_tests.m`：`FakeForceEntry` 存载荷 + 4 条断言（非空 / javaHome 逐字 / 其余为空）；
  4. ✅ `check_pojav_log.py`：`payload` 判据 + 2 条自测（`payload=0` / 无字段）；
  5. ✅ `check_wiring_readiness.py`：R4 改正向 + 3 条阴性对照；
  6. ✅ `A2PojavArgvBuilder` 的 `request == nil` 改用专用码 `A2PojavArgvErrorNoRequest`
     （原借用 `NoJavaHome`，日志会把「没传 request」读成「javaHome 为空」）。

- **补记（2026-12-09，真机前一天）**：
  上文第 3 条「其余字段**故意留空**」的口径**只在一种形态下成立**：
  `mainClass = PojavLauncher`（走搬进来的 `JavaLauncher`，它自己 push 那四条 `-D`）。
  而协调方当前唯一跑得起来的形态是 **`mainClass = A2Entry` + `--plan <json>`**
  （复用包内 `air2-launch.jar`；`JavaLauncher` 那 3526 行依赖 Pojav 的
  preference/instance 体系，S3/S7 未接）—— 那种形态下 `JavaLauncher` 一行都不执行，
  `-Duser.dir` / `-Duser.home` / `-Djava.io.tmpdir` **一条都不会下发**。
  ⇒ 改为填 `gameDir` / `userHome` / `tmpDir` 三项（来源与 `A2LaunchSession.m:803-805`
  同口径），仍**不填** `frameworksPath` / `librariesPath` / `lwjglDir` / `frontJar`
  （那四项是 R4 重算 classpath 的输入，而权威 classpath 已在 margv 的 `-cp` 里，
  给第二份输入就等着「集合不一致 ⇒ BLOCK」）。判据行相应补 `paths=n/3`。

---

## ADR-034：「双后端」在设备到场那天最可测的一层是 **JVM 入口**，不是门面

- **状态**：已接受（2026-12-09，真机前一天）
- **日期**：2026-12-09
- **背景**：
  本轮把「双后端」按重量级路线推进到现在，就绪度 4/4：门面能实例化、能拼 argv、
  能注入开关、能带 native 载荷。但**没有一处会真的启动**（协调方属 Phase 2）。
  设备明天就到，于是必须回答一个很实际的问题：**第一轮插上设备，能测出什么？**

  把两条链逐项对齐之后发现，它们的差别其实只有一层：

  | 层 | self 链 | Pojav 链 | 现在能测吗 |
  |---|---|---|---|
  | 启动计划（版本 JSON → mainClass/arguments） | 同一份 | 同一份 | — |
  | classpath（三件套 + libraries） | 同一份 | 同一份 | — |
  | JIT 闰门（`openLegacyGateBeforeVMBuild`） | 有 | 有 | — |
  | **native 入口** | `JNI_CreateJavaVM` 或 `pJLI_Launch` | `pJLI_Launch` | ★能★ |
  | Java 侧（`A2Entry` vs `JavaLauncher`） | `A2Entry` | 待 S3/S7 | 不能 |

  上面四层里前三层本来就是一回事，第四层**已经是现成开关**，第五层才是真正的移植工程。
  ⇒ 「双后端」的第一层验证根本不需要协调方，只需要把入口从 JNI 切到 JLI。

  `a2_launch.m` 的 `A2LaunchEntryAuto` 口径是「java-8 ⇒ JLI、现代 ⇒ JNI」，
  偏好键 `A2ForceJNIPath`（nil / `@NO` / `@YES` 三态）早就能覆盖它。
  **但它此前只存在于代码和文档里**：真机上要改它得靠 `defaults write` 或改代码重签 ——
  而设备在场时，"改一次要重签一次包"是不可接受的成本。

- **决定**：
  1. 设置 › 诊断 › 游戏后端 新增 **「JVM 入口」三态行**（自动 / 强制 JLI / 强制 JNI），
     点一次循环一档，值文本立即更新。
  2. **不新增偏好键**：直接读写 `A2ForceJNIPath`。native 侧读的就是它，
     再开一个就是「哪个优先都说不清」的两份真相。
  3. **关掉（回到自动）必须 `removeObjectForKey`，不能写 `@NO`** ——
     `@NO` 的语义是"强制 JLI"，写成两态开关必然把「自动」吞掉。
  4. 同一分组新增 **「包内自检」行**（`A2RuntimeBundleCheck`，只读）：逐项检查
     渲染器 / 三件套 / 四套 JRE / JIT 脚本是否真的在包里，打一行 `[BUNDLE] …`。
     理由见下一条。
  5. 分组 footer 明写两行的差别：**「JVM 入口」真的会改变下一次启动，
     「Pojav 后端」不会**（协调方未接）。同一分组里一行真、一行假，只写一句必然误导。

- **为什么同时要「包内自检」**：
  构建期 `Stage Runtime Bundle` 已经断言过一遍，但那止于「`.app` 组装完成」。
  装到设备上还隔着两道会**静默改变包内容**的关口：重签（dylib 签名不匹配 ⇒
  `dlopen` 才失败）与 IPA 传输（个别工具会丢 `.framework` 这类**目录**）。
  这两类的真机症状与「后端写错了」几乎一样，而答案只需要「列一下包里有什么」。
  ⇒ 把清单做成 App 内一页，比让人 SSH 进沙盒翻目录现实得多。

- **理由**：
  - 入口替换是**单变量实验**：argv / classpath / 计划 / 闰门全不变，
    成败能被一个变量解释 —— 这正是真机第一轮最需要的东西；
  - 零架构改动：不碰 `A2LaunchSession` 的决策、不碰门面、不碰 native 逻辑；
  - 失败后果可控：改回「自动」即可，不需要重装；
  - 它把「1.13–1.16.5 起不来」与「现代版本走 JLI 会怎样」这两件事**分开**了 ——
    前者是渲染器（sfpew 已进包，T6 直接测），后者才是入口。

- **明确不是的东西**：
  这一条**不是 Phase 2**。Phase 2 是「协调方产出 `A2BackendRequest` 并交给门面」，
  目标是让 `JavaLauncher` 那套 Java 侧真正接管；本 ADR 只是把 native 入口
  从「代码里能改」变成「设备上能改」。两者唯一的交集是：如果强制 JLI 在现代版本上
  跑通了，「Pojav 链能不能建 VM」这个问题就**已经有答案**，剩下的只是 Java 侧的取舍。

- **落地**：
  1. ✅ `A2DiagnosticsSettings`：三态行 + 包内自检行 + footer 区分；
  2. ✅ `A2RuntimeBundleCheck`：清单自检（19 项，分必需/按需）+ `[BUNDLE]` 判据行；
  3. ✅ `DEVICE-TEST-PLAN` 新增 T8（现代版本强制 JLI）；
  4. ⬜ 真机验证：26.2 强制 JLI ⇒ 看 `[RT-ENTRY] 按次/偏好` 行 + 是否进主菜单。

---

## ADR-035：front 项里「自研 GLFW」与「补丁 jar」的先后，必须按 lwjglx 档分流

- **状态**：已接受（2026-12-12，真机当天）
- **日期**：2026-12-12
- **背景**：
  真机装 0484582 跑 S4（26.2 + metallum + java-25，B1 同参）时，建 VM 成功、
  `A2Entry.main` 已派发，然后在 **Java 层**崩：

  ```
  Description: Loading library GLFW
  java.lang.NoSuchMethodError: 'org.lwjgl.system.SharedLibrary org.lwjgl.glfw.GLFW.getLibrary()'
      at com.mojang.blaze3d.platform.NativeLibrariesBootstrap.loadGlfw(...:284)
  ```

  本次 classpath（日志原样）：
  `air2-launch.jar : air2-ownglfw.jar : air2-lwjgl-patch.jar : lwjgl-341/*`
  B1 存档（`docs/baseline/B1-2026-12-05-argv.txt:45`）：
  `air2-launch.jar : air2-lwjgl-patch.jar : air2-ownglfw.jar : lwjgl-341/*`

  两个 jar 都提供 `org.lwjgl.glfw.GLFW`，谁在前谁生效。差别就这一处。

- **根因（两层，都要写清）**：
  1. **能力差**：补丁 jar（复用线）**有** `GLFW.getLibrary()`（`GLFW.java:627`），
     自研 GLFW（净室线）**没有** —— 它按「lwjglx 实际调用的成员」校准，而
     `getLibrary()` 只有 MC 26.x 的 `NativeLibrariesBootstrap` 用。
  2. **顺序是谁改的**：`72a02de`（2026-12-06，1.12.2 KW/gl4es 起）把
     `addObject:patchJarPath` 从「自研 GLFW 之前」移到「之后」，理由写在提交里：
     1.12.2 走 `lwjgl-333 + lwjglx` 后，补丁 jar 的 GLFW 先命中会在 `glfwInit`
     抛 `ExceptionInInitializerError`（2026-12-05 lastlog-64）。
     改完 1.12.2 通过，**26.2 没有复测** —— 而 B1 的 26.2 正是靠「补丁在前」跑通的。

- **决定**：
  顺序不做全局常量，改为按 LWJGL 档分流，判据落在契约层
  （`A2LaunchFrontPrefersOwnGlfw(lwjglDir)`，`Air2/Utils/A2LaunchContract.m`）：

  | `lwjglDir` | 对应版本 | 顺序 |
  |---|---|---|
  | `lwjgl-333` | ≤1.12.2（lwjglx） | `ownGlfw → patch` |
  | `lwjgl-331` / `341` / `343` | 1.13+（含 26.2/26.3） | `patch → ownGlfw`（= B1 顺序） |

  每次启动打一行判据：`[A2-FRONT] 顺序=patch→ownGlfw（lwjglDir=lwjgl-341）`。
  理由：顺序错了不会在构建期报错，只会在真机上以 `NoSuchMethodError` /
  `ExceptionInInitializerError` 出现，而那两种错误在日志里**都不指向 classpath**。

- **为什么不全局回到「补丁在前」**：
  1.12.2 会退回 lastlog-64 的失败（`glfwInit` 处 `ExceptionInInitializerError`）。
  两条证据各自只覆盖一档，合并成一个全局常量必然打哑另一档。

- **为什么不是「给自研 GLFW 补一个 `getLibrary()`」**：
  补丁 jar 的 `getLibrary()` 返回 `MacOSXLibraryDL(..., RTLD_DEFAULT)`，语义是
  「从进程全局符号找 `pojav*`」——补一个同名方法容易，但要保证 26.x 后续每一个
  新 API 都能在净室最小集里真寻址，就得把补丁 jar 整个实现一遍。
  而补丁 jar 本来就是 26.2 的完整实现，且已被 B1 真机验证 ⇒ 让它在 26.2 生效，
  比让自研最小集去追 26.x 的 API 面更稳。

- **代价与边界**：
  - 1.13–1.20 也回到「补丁在前」= 12-06 之前的老行为（那时 1.20.1~26.3 都这么跑）；
  - 自研 GLFW 仍参与所有版本（只是位置不同），`lwjgl-333` 档的覆盖不变；
  - 若将来 1.12.2 换档（不再走 333），`A2LaunchFrontPrefersOwnGlfw` 是唯一改动点。

- **落地**：
  1. ✅ `A2LaunchFrontPrefersOwnGlfw`（契约层纯函数，头文件写两条真机证据）；
  2. ✅ `A2LaunchRunner` 按它拼 front + `[A2-FRONT]` 判据行；
  3. ✅ `tests/Backend/front_order_tests.m`（10 条：333 三形态 / 331·341·343·lwjgl-2 / nil·空·`/`）；
  4. ✅ `BASELINE.md` 把「classpath 顺序」写进 B1 的固定锚点；
  5. ✅ `DEVICE-TEST-RUNBOOK` / `DEVICE-TEST-PLAN` 的 S4 判据加 `[A2-FRONT]` 行。

- **回归窗口（如实记）**：
  2026-12-06 → 2026-12-12，B1 组合在 mainline 与本分支上**实际是破的**，
  因为没人复跑 B1（`check_baseline_log.py` 能抓到 —— 它在这次日志上报了
  `argv 与存档逐条对比：2 条不同`，其中第 [44] 条就是 classpath）。
  这不是「双后端改坏了自研链」，而是「自研链自己的回归闸门没被执行」。

- **★2026-12-12 补记：mainline 上这个 bug 是「潜伏」的，不会自己暴露。★**
  查 `origin/merge14-mainline`（`cace9bd`）：`A2LaunchRunner.m` 仍是
  `ownGlfwApplies = YES` 恒真，注释还把「entryJar → ownGlfwJar → patchJar」写成"正确顺序"。
  它现在能起 26.2，**只因为包里没有 `air2-ownglfw.jar`** —— `fileExistsAtPath:` 为假，
  整段被跳过。一旦有人为了 1.12.2 把这个 jar 打进包（本分支正是这么做的），
  26.2 立刻复现 `NoSuchMethodError: GLFW.getLibrary()`。
  ⇒ 别把「mainline 现在能起」当成「顺序没问题」。往主线合、或从主线搬代码时，
  这一条必须一起带过去，否则是把雷留在原地。

---

## ADR-036：现代 JRE 上 JLI 可行（真机证实），但**默认入口不变**

- **状态**：已接受（2026-12-12，真机当天）
- **日期**：2026-12-12
- **背景**：
  ADR-034 把「JVM 入口」做成设置页三态行（自动 / 强制 JLI / 强制 JNI），
  目的就是回答一个单变量问题：**同一个 26.2、同一套参数，只换 native 入口，
  还能不能起来**。2026-12-12 在真机（iPad14,6 / iOS 16.1.1）用包 `0484582` 做了：
  26.2 + `libmetallum.dylib` + `java-25-openjdk`，除了入口之外全部与 S4 同参。

- **实测结果：能起来到 Java 层，入口不是瓶颈。**

  ```
  [RT-ENTRY][SWITCH] 设置页切换 JVM 入口 → 强制 JLI（pJLI_Launch）（A2ForceJNIPath=NO）
  [RT-P1] 入口=JLI（java8=0；老 Air 同款；JNI 在 java-8 上会卡死 VM 初始化）
  [A2JVM] J1 dlopen libjli ok path=…/java_runtimes/java-25-openjdk/lib/libjli.dylib
  [A2JVM] J2 JLI_Launch 已调用 argv=51 classpathLen=570 main=dev.airdevs.air2.launch.A2Entry
  [A2JVM] J4 二段式：第二次调用 JLI_Launch（argc=51→50，已去掉 -XstartOnFirstThread）
  [A2-JAVA] A2Entry 启动；启动计划=…/26.2/air2-launch-plan.json
  [A2-JAVA] 启动计划就绪: A2LaunchPlan{mainClass=net.minecraft.client.main.Main, …}
  LIBGL: Initialising gl4es / v1.1.5 / Using GLES 2.0 backend
  ```

  随后崩在 **Java 层**：

  ```
  Description: Loading library GLFW
  java.lang.NoSuchMethodError: 'org.lwjgl.system.SharedLibrary org.lwjgl.glfw.GLFW.getLibrary()'
      at com.mojang.blaze3d.platform.NativeLibrariesBootstrap.loadGlfw(...:284)
      at net.minecraft.client.main.Main.main(Main.java:142)
  ```

  这一行与同一版本走 JNI 时**逐字相同** ⇒ 是 ADR-035 的 classpath 顺序 bug，
  与入口无关。换言之：**JLI 建 VM / 派发主类 / 初始化 GL 全部成功**。

- **★2026-12-12 晚复测（包 `e4d9a67`）：闭环。★**
  上面那次崩在 `GLFW.getLibrary()` 是 ADR-035 的顺序 bug，不在入口。
  换成含 ADR-035 修复的包后，同样「强制 JLI + 26.2 + java-25 + metallum」
  **直接进主菜单**，`[RT-P1] 入口=JLI` / `J1` / `J2` / `J4` 四行齐全，基线 9/9。
  ⇒ 「Pojav 链能不能建 VM」已有答案：**能**。
  默认入口仍然不改 —— 下面三条理由没有一条因这次通过而失效。

- **顺带证实的一条结构事实（对 Phase 2 重要）**：
  self 链的 JLI 通道在第二次 `JLI_Launch` 时会**过滤掉 `-XstartOnFirstThread`**
  （`a2_jli_launch.m:318`，因为主线程此刻在 UIKit runloop 里，带它建 VM 会一直等主线程让出）。
  而 pojav 的 `threadPolicy = Main` 要的恰恰是「在主线程建 VM」。
  ⇒ **self 的 JLI 通道 ≠ pojav 需要的 JLI 通道**。这比「JLI vs JNI」更准确地解释了
  「两条链入口不能互换」——差别不在 `JLI_Launch` 这个符号，而在**VM 建在哪条线程**。

- **决定：默认入口不变**（`A2ForceJNIPath` 未设 ⇒ `java-8→JLI / 现代→JNI`）。

  理由三条：
  1. **没有收益**：26.2 走 JNI 已能一路走到 `Main.main(142)`（只被 ADR-035 挡住），
     换 JLI 不多解决任何一个已知问题；
  2. **记录更少**：JNI 路径有 B1 的进世界记录；JLI 在现代 JRE 上今天才第一次跑通，
     且多一层二段式回调（多一个失败面）；
  3. **别拿稳定性换对称性**：把已经跑通的组合换掉，只为让两条链「看起来一致」，
     是把已知换成未知。

- **这条结论的用法**：
  - 它把「自研只能用 JNI」证伪（至少 java-25 + self 链）。准确口径是
    **按 JRE 分流**：java-8 必须 JLI（JNI 会卡死 VM 初始化），现代默认 JNI、JLI 亦可行。
  - 它给 Phase 2 的坐标：pojav 需要的不是「JLI 能不能用」，而是「VM 能不能在主线程建」。
    如果将来要让 pojav 复用 self 的 native 层，改动点是线程策略与 `-XstartOnFirstThread`，
    不是把 `a2_jli_launch_raw` 直接搬过去。

- **落地**：
  1. ✅ `DEVICE-TEST-PLAN.md` §10.1（实测证据链 + 三条要点）；
  2. ✅ `DEVICE-TEST-RUNBOOK.md` S6（标题标注已测、判据表去掉不存在的 `R2` 行、加 `J1/J2/J4`）；
  3. ✅ 现场手册 HTML 的 S6 卡片同步；
  4. ✅ 判据表纠错：`[RT-P1] R2 libjvm=` **只在 JNI 分支打**，走 JLI 时没有这行 ——
     原表把它当 JLI 判据，现场会误判为「缺失」。
