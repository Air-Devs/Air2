# 插件系统 × 主页自定义：现状、计划与实现目标

> 版本：2026-11-01 · 分支 `feat/plugin-merge`（工作树 `Air2_pmerge2`）
> 读者：下周接着做的自己（含新加入的人）
> 口径：**只写代码里能指出行号的事实**；没验证的一律标「未验证」。

---

## 0. 一句话结论

- **插件系统的「地基」已经完整**：manifest 校验 → 贡献点校验 → 注册表 → 权限存储 → 安装/卸载接线 → 7 处 UI 插入点，全部落地且构建机编译通过。
- **主页自定义只完成了模型层（M1）**：布局文档 / 落盘 / 数据源三件已进主线，**UI 一层没接**（网格、卡片、编辑态都在 `home-wip` 分支，未移植）。
- **当前真正的阻塞点是「两套东西抢同一块地」**：插件想往主页贴东西，主页自定义想「用户说了算」。解法已定：**结构层（用户）/ 内容层（插件）分离**，中间用「卡片实例」对齐。

---

## 1. 现状：插件系统

### 1.1 已实现（代码在主线，可指出行号）

| 模块 | 文件 | 行数 | 作用 |
|---|---|---|---|
| 贡献点校验器 + 注册表 | `Air2/Core/Plugin/A2PluginContribution.h/.m` | 382 / 1640 | v2 manifest 的 `ui.slots` / `theme` / `version.decorate` / `settings` 四类贡献点校验、排序、去重、幂等卸载 |
| manifest 校验（P1） | `Air2/Core/Plugin/A2PluginManifest.m` | 1359 | 字段/类型/路径安全/体积限制；`entry` 为 js 必填、json 禁止 |
| 安装器 | `Air2/Core/Plugin/A2PluginInstaller.m` | 1116 | 解包 → 校验 → 算哈希 → 落盘 → 接入贡献点；`contributionSetForInstalledPluginId:` 取回 |
| 权限存储 | `Air2/Core/Plugin/A2PluginPermissionStore.m` | 820 | 授权记录 + 里程碑（P1…P5）；**「当前版本不可用」的判定来源** |
| 包解压/预检 | `A2PluginPackageExtractor.m` | — | 中央目录预检、根 manifest 检查、type/里程碑预检（本轮新增） |
| UI：列表/详情/权限/确认 | `Air2/UI/Plugin/*` | 9 个文件 | 插件管理页、详情页、权限授予页、关键能力二次确认、启动链确认 |
| UI：贡献点渲染 | `A2PluginContributionHost.h/.m` | — | 7 处插入点的统一出口（工具栏 / 卡片徽标 / 版本列表徽标 / 版本详情头 / 设置分区 / 主页分区 / 启动遮罩） |
| 单测 | `tests/Plugin/plugin_contribution_tests.m` | 767 | 11 组用例（校验/排序/去重/幂等卸载/错误码） |

### 1.2 本轮从真机反馈修掉的两处

1. **「任何权限都显示『当前版本不可用』」**
   根因：`A2PluginListViewController.m` 里 `_hostMilestone = A2PluginMilestoneP1`（枚举值 1），而所有权限的生效里程碑是 P2。
   修法：改成 `A2PluginMilestoneP2`（宿主当前阶段）。
2. **`bad-js-type` 报 `E_FIELD` 而不是 `E_TYPE_UNSUPPORTED`**
   根因：P1 字段校验先发现「type=js 但缺 entry」，于是报字段错。
   修法：`A2PluginPackageExtractor` 在解析 manifest **之前**做「类型 + 里程碑」预检，P2 宿主见 `js` 直接返回 `E_TYPE_UNSUPPORTED`。

### 1.3 验收状态（务必照此复测）

- 构建机（Ubuntu + CMake）**编译通过**（`BUILD_RC=0`，0 个 `error:`）。
- 单测：**只跑过 `--syntax-only` 类型检查**（Linux 无 ObjC 运行时）。**行为验证必须在 macOS 上跑**：
  `python3 tests/Plugin/run_plugin_tests.py`
- 真机用例（用 `Air2-P2-plugin-fixtures.zip`，共 8 个包）：

| 用例 | 期望 | 判据日志 |
|---|---|---|
| `good-badge` | 主页卡片右上角出现「测试徽标」 | `[A2-PLUGIN-UI] home.card.badge 渲染 1 条（跳过 0 条）` |
| `good-settings` | 设置页「插件」分类下多一张卡 | `[A2-PLUGIN] 贡献点校验通过：<id> <ver>` |
| `good-full` | 徽标 + 设置卡 + 版本行装饰一起出现 | 同上 + `[A2-PLUGIN] 贡献点已接入注册表` |
| `bad-*`（7 个） | 全部被拒，错误码分别为 `E_SLOT_UNKNOWN` / `E_COMPONENT_UNKNOWN` / `E_CONTRIB_DUPLICATE` / `E_FIELD` / `E_HOST_VERSION_MIN` / `E_FORMAT_VERSION` / `E_TYPE_UNSUPPORTED` | 安装失败提示里的错误码 |
| 卸载 `good-badge` | 徽标消失、无残影 | `[A2-PLUGIN] 贡献点已移出注册表：<id> 共 N 条` |
| `good-theme` / `good-full` 的颜色主题 | 设置 → 外观 → 颜色主题：左列出现「插件主题」分组（含主色点），选中并确认后整套界面换色；杀进程重开仍是它 | `[A2-PLUGIN-UI] 颜色主题 列出来自插件的主题 N 套（已启用插件 M 个）` + `[A2-PLUGIN-UI] 颜色主题 已切换为插件主题：<id>（N 色）` |

### 1.4 已知缺口（按优先级）

1. **`theme` 贡献点的 UI 入口** —— 已接（缺口②修好）：`设置 → 外观 → 颜色主题` 里多了「插件主题」分组，
   数据来自**每个已启用插件自己**的 `themeTokens`（`A2PluginContributionRegistry -themeTokensForPlugin:`），
   选中即生效并持久化（`A2ThemeManager -applyPluginThemeFromPlugin:name:tokens:`，会先关掉自动取色、清掉手动种子色）。
   没有插件提供色板时该分组整个不出现。
2. **单测只在 Linux 做过类型检查**，行为未验证。
3. **P2 阶段不支持 `type: js`**（没有 JSCore）——按设计拒装，不是 bug。

---

## 2. 现状：主页自定义

### 2.1 已进主线（M1，模型层）

| 文件 | 行数 | 作用 |
|---|---|---|
| `Air2/Core/Home/A2HomeLayout.h/.m` | — / 1138 | 五段式卡片布局文档：卡片实例列表（`kind` / `size` / `target` / 顺序 / 方案）、档位白名单、规范化兜底 |
| `Air2/Core/Home/A2HomeStore.h/.m` | — / 453 | 落盘（`home-layout.json`）、多方案、导入导出（先备份 `.bak`）、恢复默认只重置当前方案 |
| `Air2/Core/Home/A2HomeRuntime.h/.m` | — / 206 | 数据源：最近游玩、收藏等 |

卡片实例模型（`A2HomeLayout.h:241-246`）：

```objc
@property (nonatomic, assign) A2HomeCardKind kind;     // 内置卡种类
@property (nonatomic, assign) A2HomeCardSize size;      // 四档尺寸
@property (nonatomic, strong, nullable) A2HomeCardTarget *target;  // 绑定目标（版本/实例）
```

### 2.2 **没进主线**的部分

- `A2HomeGridView`（436 行，含拖拽）、`A2HomeCardView`（616 行）、加卡面板、编辑态工具条 —— 都在 `home-wip` 分支。
- 该分支**没有 CMakeLists**（旧构建体系），且比主线少 145 个提交 ⇒ **只能按文件移植，绝不能整支合并**。
- 主题亮暗切换时卡片不重着色；`position` 只有字段没有自由布局交互；多方案没有「切换方案」入口。

---

## 3. 实现目标（把两件事合成一条线）

### 3.1 职责划分（这是全案的根）

```
结构层（用户拥有）：布局文档 home-layout.json
  卡片实例列表：kind / size / target / 顺序 / 方案
  谁排第几、多大、在哪 —— 只有用户能改

内容层（插件拥有）：贡献点
  插件只声明「我能提供什么内容」，不碰布局
  宿主把「内容」填进「卡片实例」或「固定锚点」
```

### 3.2 slot 的两类锚点

```
固定锚点（与布局无关，永不被用户重排）
  home.toolbar.action   工具栏按钮（上限 4）
  home.section          卡片区下方的插件分区（上限 1）

卡片锚点（绑到具体卡片，跟着卡片走）
  card.badge            挂在指定 card（按 kind 或 cardId）
  card.content          插件提供的卡片正文（只对 kind=plugin 的卡有效）
```

### 3.3 冲突规则（写进规范，避免以后扯皮）

1. 插件优先级只决定「首次插入时的默认位置」，用户排过之后一律以布局为准。
2. 容量上限（工具栏 4、徽标 1、插件卡每插件默认 1 张）由宿主裁剪。
3. 插件禁用 ⇒ 卡转占位；插件卸载 ⇒ 占位保留 7 天或用户手动清（软失败，不自动删卡）。
4. 主页编辑态下插件内容只读（不能点、不能拖卡内元素）。

---

## 4. 计划（按步可验证，每步都能单独编译）

### 4.1 里程碑表

| 步骤 | 内容 | 状态 |
|---|---|---|
| Step 1 | 搬 Core/Home 三件 + 单测（不碰 UI） | ✅ 完成 |
| Step 2 (M2) | Host 增加「卡片来源解析」接口（内置卡 / 插件卡 / 不可用三态，纯模型） | ⏳ **下一步第一件事** |
| Step 3 | 一次改主页 VC：网格 + 插件插槽同时接（同文件只改一次） | 待做 |
| Step 4 | `home.toolbar.action` / `home.section` 先接（不在卡片内，风险最低） | 待做 |
| Step 5 | `card.badge` 加 target 绑定（兼容旧插件：未指定 = 挂首张卡） | 待做 |
| Step 6 | 插件卡（`kind=plugin`）可拖拽、可删 | 待做 |
| Step 7 | 主页 P1/P2：自由布局、每卡设置、多方案入口、iPhone 单列 | 待做 |
| Step 8（新增） | 插件页面能力：**只做内置 HTML 页面** + 网络总开关 | ✅ 完成（2026-11-28，见下） |

### Step 8 插件页面（2026-11-07 阿帅拍板，先入规划、以后再做）

口径固定为四条，后续实现不得偏离：

1. **只支持“内置 HTML 页面”**：插件包内 `html/` 目录，manifest 里的 `entry` 必须是
   包内相对路径且以 `.html` 结尾；**不做在线网页内嵌**（任何远程 URL 不得直接当页面源）。
2. **默认禁网**：页面只能读自己的 `air2plugin://<pluginId>/...` 资源；
   `http/https` 的导航与子资源一律拦截。需要联网的插件必须在 manifest 里显式申请。
3. **网络总开关**：在**该插件自己的设置界面**里放一行「允许联网」。
   用户同意前一律禁网；关闭后立即生效（导航与子资源都被拦），状态持久化、按插件独立记录。
4. **安全边界**：scheme 只读、路径穿越拦截、注入 CSP；页面外的原生导航由宿主负责
   （插件不得自行 push 页面）。

分层定位（最终形态）：

| 层 | 形态 | 状态 |
|---|---|---|
| 1 | 声明式 JSON 页面（宿主用 MD3 组件渲染） | 默认层，后续做 |
| 2 | 内置 HTML（沙箱 + 默认禁网） | **Step 8 要做** |
| 3 | 外链（SFSafariViewController 打开） | 只作为“链接卡”，不进 App 内嵌 |
| 4 | JS 自定义视图（JSCore） | P3a 之后 |

已知代价：一个 WKWebView 约 50~100MB 内存；与 MD3 / 液态玻璃观感不一致，
因此只建议给「信息展示类」页面用（帮助、统计、图表），不要拿它做设置页。

#### Step 8 落地（2026-11-28）

- manifest 新增 `type: "html"`，`entry` 必须是包内 `html/**.html`（远程 URL、`..`、
  绝对路径、隐藏文件一律拒装）；`plugin.schema.json` 同步。
- 页面只通过 `air2plugin://<pluginId>/html/...` 读取本插件目录，scheme handler 只读、
  拦截路径穿越与跨插件 host，并在每个响应注入 CSP（禁网时 `connect-src 'none'`）。
- 默认禁网：顶层 http/https 由 `WKNavigationDelegate` 拦，子资源由
  `WKContentRuleList` 拦；联网要求 manifest 申请 `network.http` / `ui.web`，且用户在
  插件详情打开「允许联网」（registry `networkAllowed`，默认 NO、按插件独立、立即生效）。
- 入口：插件详情页只在 `type=html` 且有合法 entry 时显示「打开插件页面」，
  没有页面不画死入口。
- 新增文件：`A2PluginPageResource.{h,m}`（只读路径解析）、
  `A2PluginNetworkPolicy.{h,m}`（联网开关）、`A2PluginPageViewController.{h,m}`
  （WKWebView 宿主 + 横幅 + scheme handler）；单测 `tests/Plugin/plugin_page_tests.m`。
- 本次不做：JSCore / `type: js` 运行时、native、远程页面源、JSON 页面模型（v3 `ui.pages`）。

### 4.2 插件侧后续

| 阶段 | 内容 |
|---|---|
| P2 收尾 | 补 `theme` 贡献点的 UI 入口（本轮缺口②） |
| P3a | JSCore 运行时 ⇒ 允许 `type: js` |
| P3b | v3 页面模型 + 覆盖（`formatVersion 3`） |
| P5 | 内置插件：默认关、只能禁用不能删、支持 `.air2plugin` 内置；native 能力 |

---

## 5. 下一步具体动作（下周开工照这个做）

1. **M2：`A2HomeCardSource.{h,m}`**
   输入：`A2HomeCard`（kind/size/target）+ 已安装插件的贡献点集合。
   输出：三态之一 —— 内置卡（映射到现有卡片视图）/ 插件卡（pluginId + contributionId 能对上）/ 不可用（占位描述）。
   约束：纯逻辑，不建视图、不碰 UIViewController；**必须写一个单测当第一个调用方**（`tests/Home/`，照 `home_layout_tests` 的写法）。
2. **主题入口（缺口②）**
   在「设置 → 外观 → 颜色主题」里列出已启用插件提供的 `resolvedThemeTokens`；选中即生效并持久化，复用 `A2ThemeManager` 的现有路径，不另造一套。
3. 两步都在构建机上真编译（`cmake --build build/cmake -j8`）＋ `python scripts/lint_objc.py` 过了再交。

### 验收判据（必须贴原始输出）

```
 BUILD_RC=0 ；grep -c 'error:' == 0
 lint_objc.py：只允许既有 1 条 A2HomeLayout 误报
 新增符号必须能指出「谁调它 · 哪一行」（石山自检）
```

---

## 6. 硬约束（别踩）

1. **禁石山**：新增类/文件/符号必须能指出调用点；禁顺手重构/改名；禁抄别人代码；文件量大先做最小必需集。
2. **公共仓库**：不直推 `main`；一切走分支（当前 `feat/plugin-merge`），提交前 `git status` 只 add 自己的路径。
3. **别动 IPA 内已有文件**（破坏签名会崩）；只允许新增/同内容替换/删减。
4. **`a2_log_f` 不支持 `%@`**，要 `%s` + `UTF8String`；`NSLog` 才是 `%@`。
5. **注释里不要点名不在本层 import 的类**（`check_imports.py` 会把注释里的类名当成缺 import 报错）。

---

## 7. 文件地图

```
插件
  Air2/Core/Plugin/A2PluginManifest.{h,m}           P1：manifest 字段校验
  Air2/Core/Plugin/A2PluginContribution.{h,m}       P2：贡献点校验 + 注册表
  Air2/Core/Plugin/A2PluginPackageExtractor.{h,m}   解包/预检（含 type 预检）
  Air2/Core/Plugin/A2PluginInstaller.{h,m}          安装/卸载/接入
  Air2/Core/Plugin/A2PluginPermissionStore.{h,m}    权限 + 里程碑
  Air2/UI/Plugin/*                                  管理页/详情/权限/确认/贡献点宿主
  tests/Plugin/plugin_contribution_tests.m          11 组单测

主页
  Air2/Core/Home/A2HomeLayout.{h,m}                布局文档（卡片实例）
  Air2/Core/Home/A2HomeStore.{h,m}                 落盘/多方案/导入导出
  Air2/Core/Home/A2HomeRuntime.{h,m}               最近游玩/收藏数据源
  （home-wip 分支）GridView / CardView / 加卡面板    尚未移植
```

---

## 8. 参考文档

**本树内**（`Air2_pmerge2`）：

- `docs/PLUGIN-SYSTEM.md` —— 贡献点、层级、slot 词表
- `docs/PLUGIN-AUTHORING.md` —— 插件作者指南（写给外部作者看的口径）

**不在本树，需从 `home-wip` 分支取**：

- `docs/HOME-DESIGN.md` —— 布局模型、§4.5 软失败、§4.6 分阶 P0/P1/P2
- `docs/HOME-WIP-STATUS.md` —— home-wip 分支的代码盘点
  取法：`git show home-wip:docs/HOME-DESIGN.md > /tmp/HOME-DESIGN.md`


---

## 决策（2026-11-21，用户拍板）

**插件系统不支持直接修改主页，只能"添加卡片项"；是否上主页由用户手动决定。**

落地口径：

1. 插件侧只暴露「贡献卡片」：`home.contributeCard(cardId, title, icon, action)` —— 仅登记为"可添加项"，不写主页配置。
2. 主页侧在「设置 → 主页 → 可添加的插件卡片」里列出未启用的贡献项；用户点"添加"后由 A2HomeStore 正式写入（带校验、可撤销、可移除）。
3. **文件权限白名单必须排除主页配置路径**（`Documents/home/` 及等价配置），否则插件可以直接改文件绕过第 1 条，"限制"形同虚设。
4. 冲突规则：插件卡片与用户自定义卡片同属一个布局模型；插件侧永远不能指定位置/档位，只能提供内容。

这条替代原文「§0 阻塞点 ③：两套东西抢同一块地」。

### 落地（2026-11-21）

| 事 | 位置 | 说明 |
|---|---|---|
| 贡献点 `home.card` | `A2PluginContribution.m`（`A2CKnownSlots` / 条目 `id` 必填）、`docs/plugin.schema.json`、`docs/PLUGIN-COMPAT.md` 2.2 | 只登记「可添加项」，不写主页配置 |
| 卡片带插件来源 | `A2HomeLayout.h/.m`（`A2HomeCard.pluginId` / `.contributionId`，JSON 键 `plugin{id,contribution}`） | 同一布局模型；卸载插件后卡片仍在、软失败 |
| 三个写入口 | `A2HomeStore.h/.m`：`availablePluginCardsWithCatalog:` / `addPluginCard:error:` / `removePluginCard:error:`，成功后发 `A2HomeStoreDidChangeDocumentNotification` | 写盘走既有 `saveDocument:`（只读拦截 + normalize 往返校验 + 原子替换 + `.bak` 轮转） |
| 设置页 | `A2HomePluginCardsViewController`，入口在 设置 › 插件 ›「可添加的插件卡片」 | 本页是卡片来源层（`A2HomeCardSource`）的第一个真实调用方 |
| 主页即时可见 | `A2LauncherViewController` 订阅上面那条通知 → 重读文档重画 | 只碰网格模式；经典模式一个视图都不动 |
| 权限黑名单 | `A2PluginPermissionStore.m` 的 `files.*` 四条硬边界（`Documents/home-layout.json` 及 `.bak/.corrupt/.readonly`） | 运行时文件 API 属 P3a/P4，尚未实现；落地时路径判定必须引用同一张表 |
| 单测 | `tests/Core/home_plugin_card_tests.m` + `run_home_plugin_card_tests.py`（3 组 26 断言） | 贡献不自动改主页 / 添加后重新读盘可见 / 移除后回到可添加列表 |


---

## 2026-11-28 启动器发布收口（按当前工作树复核）

> 这一节只记「现在代码里已经有什么」和「出包前还缺什么」。
> 旧章节里「主页 UI 未进主线 / Step 2 下一步」的说法已经落后，以本节为准。

### 已具备

- [x] 插件 P0/P1/P2 地基：manifest、贡献点注册表、安装/卸载、权限存储、7 处 UI 插入点。
- [x] P2 贡献点：`theme`、`home.toolbar.action`、`home.card.badge`、`home.section`、`settings.section`、`version.decorate`。
- [x] 主页 M1 模型 + `A2HomeCardSource` 三态解析。
- [x] 主页网格 UI：`A2HomeGridView` / `A2HomeCardView` / 加卡面板 / 编辑拖拽 / 删除。
- [x] 网格默认开启：`A2HomeStore.m` 已是 `default:YES`（头文件与注释已同步为 YES）。
- [x] 主页「更多」菜单：布局网格/自由、布局方案（切换/新建/重命名/删除）、导出 JSON、导入 JSON、恢复默认当前方案。
- [x] 卡片菜单：尺寸、更换目标、最近游玩条数、编辑自定义卡（标题/图标/跳转）、编辑问候文案、移除。
- [x] 多方案入口 + 自由布局入口 + 每卡设置入口已接（`A2LauncherViewController`）。
- [x] `home.card` 贡献 + 用户手动添加链路：`A2HomeStore` 三个写入口、设置页、主页通知重画、权限黑名单。
- [x] 静态检查：`check_imports.py` 仅剩 `A2PluginBootGuard` 旧声明不一致；`lint_objc.py` 仅剩 `A2HomeLayout.m:1144` 已知误报 + `A2RuntimeSettings.m:159` 旧循环引用。
- [x] 主页 UI 编译验证：把当前 `Core/Home` + `A2LauncherViewController.m` 覆盖到 Mac 构建树，`BUILD_RC=0`、`error: 0`、该文件 0 warning（仅为编译验证，不是真机验证）。

### 出包前待办

- [ ] 把 launcher 改动从当前 `docs/readme-rewrite` 脏工作树里拆出来，单独分支/提交（当前混有 26.3/JIT/shader 等改动）。
- [ ] 补一个带 `home.card` 的 fixture 插件；真机走通「设置→插件→可添加的插件卡片→添加→主页出现→重启仍在→移除」。
- [ ] 决定 P2 插件卡点击行为：当前加进主页后是普通自定义卡，点击提示「需要 P3 运行时」；若接受则保留，不接受则把 `A2HomeCardSource` 接进主页卡片渲染（停用/卸载显示占位）。
- [ ] macOS 构建 + `tests/Core`（home_layout / home_store / home_card_source / home_plugin_card）+ `tests/Plugin`。
- [ ] 出 IPA。

### 未做（不阻塞 P2 出包，但要在发布说明里写清）

- [x] 插件 `type:js` / JSCore（P3a 运行时核心：每插件独立 JSContext、能力注入、onLoad/onBoot、预算与异常隔离；v3 页面仍属 P3b）。
- [x] **P3b 真中断 + 受控写 API（2026-11-28）**：
  - `A2PluginJSRuntime` 为 `entry.js` 与每个回调安装 JSCore 执行时限
    （`JSContextGroupSetExecutionTimeLimit`，dlsym 解析；缺失则拒绝运行 JS）。
    建上下文时先用 1 ms 空脚本稳定看门狗节奏；`while(true){}` 约 2 秒被 VM 中断，
    返回 `E_TIMEOUT`；上下文清理终止异常后可继续 `render`。`entry.js` 顶层同样 2 秒。
  - 新增 `air2.launch.setProperty / addArg / addGameArg`，按
    `launch.properties / launch.args / launch.gameArgs` 逐项注入；属性前缀白名单、
    受保护参数、换行 / NUL、2 KB 单条、64 条单类、16 KB 总量均在桥内校验。
    写入进入 `pendingLaunchState` 并通过 `launchStateSink` 通知宿主；启动链消费接线
    （`A2LaunchSession`）不在本分支改动范围。
  - `air2.ui.toast` 改为真实宿主导出：≤ 512 字节，主线程投递到当前最上层控制器。
  - **`settings.section` 从「只画禁用开关」补成可用**：开关值写入
    `Plugins/plugin-settings.json`（宿主所有，不进插件目录），按 `(pluginId, id)` 隔离、
    单插件 64 键、整表 64 KB、原子写、损坏不覆写；`switch.toggle` 可点且持久化；
    插件通过 `air2.settings.get(key)` 只读读取。禁用插件时分区随贡献点消失，重新启用恢复。
  - **插件更新源（最小可用）**：设置 › 插件新增「允许联网检查插件更新」（默认关）、
    HTTPS 更新源、检查更新、可用更新列表。清单只提供 id / 版本 / 同 host 下载直链 /
    SHA-256 / 字节数；下载后先校验再交现有安装器，失败保留旧版本。详见
    `docs/PLUGIN-UPDATE.md`。不做远程页面、不做签名（ADR-024 已取消签名信任根）。
  - **v3 页面最小版**：`formatVersion 3` 可安装；`ui.pages` 支持 static + 内联 `root`
    的原生子集，插件详情页逐页打开，宿主用 UIKit 渲染；`dynamic` / `source` /
    `ui.overrides` 明确拒装。没有远程页面、HTML 或网络，详见 `docs/PLUGIN-PAGE.md`
    的「P3b 最小版边界」。
  - 单测 `plugin_runtime_tests`：139 PASS / 0 FAIL；`plugin_settings_tests`：
    35 PASS / 0 FAIL（含死循环、entry 死循环、超时后恢复、Manager 隔离、权限拒绝、
    上限、禁止项、toast、设置读取）；更新源 + v3 安装用例并入
    `plugin_installer_tests`（170 PASS / 0 FAIL，覆盖清单校验 / 默认断网 / 哈希 /
    大小 / 清单包不一致 / 回滚 / 幂等 / v3 里程碑）；贡献点测试 172 PASS / 2 FAIL。
    全量 `tests/Plugin`：804 PASS / 2 FAIL，2 条为 `plugin_contribution_tests`
    预存在的 token 排序 / 归属失败。
- [x] 插件内置 HTML 页面 + 网络总开关（Step 8，2026-11-28 落地；真机页面交互仍待验收）。
- [ ] iPhone 单列策略（当前窄屏按列宽公式算 2 列，不是强制 1 列）。
