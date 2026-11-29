# 插件启动参数与 v3 页面规划（P3c）

> 状态：**已实现，默认开启**（2026-11-29，真机验证通过）。
> 已落地：P3c-1 合并器 / 快照 / 详情只读预览；P3c-2 启动链消费；P3c-3 高级 JVM 参数
> （独立 `launch.args.advanced`）+ agent / classpath critical 结构化 API；P3c-4 默认值
> 收敛到单一常量 `A2PluginLaunchArgsDefaultEnabled`（**ON**；用户可显式关闭）；v3.1
> `home.page` + 多页导航 + `host.openPage`；v3.2 只读绑定 + `host.toast` /
> `host.setSetting`（`settings.write`）；v3.3 包内 `image.asset` + 静态 `list`；
> v3.4 严格安装期校验 + v2→v3「不静默改写」迁移规则。
> 仍未做：动态页面 / 远程 source / `ui.overrides`。
> v3.4 静态补齐（2026-11-29）：`grid` / `progress.linear` / 真实静态 `switch.toggle`
> （`host.setSetting` + `air2.settings.get`，需 `settings.write`）已接；`text.field` /
> `select.menu` 因静态页没有可变 state 明确不接并拒装。P3c-3 agent/classpath 真机包见
> `Air2-plugin-p3c-agent-v1.2.0.air2plugin`（验证日志待真机回填）。

---

## 1. 启动参数

### 1.1 现状

- 写入：`A2PluginJSRuntime.m` 的 `applyLaunchPropertyNamed:` / `appendLaunchArgument:`
- 暂存：`pendingLaunchState`（结构 `{ schemaVersion, pluginId, properties, jvmArgs, gameArgs, env }`）
- 宿主：`A2PluginJSRuntimeHost.m` 的 `launchStateSink` 目前只打一行日志
- 启动：`A2LaunchSession.m` 没有读取任何插件启动状态
- 安全：已有 `launch.properties` / `launch.args` / `launch.gameArgs` / `launch.classpath` / `java.agent` 权限门，以及受保护参数检查

### 1.2 目标语义

1. **只在下次启动生效**：插件在 `onLoad` / `onBoot` 写值，启动快照在用户点「启动游戏」时一次性取走；运行中的 JVM 不受影响。
2. **只取已启用且仍有权限的插件**：禁用、卸载、权限被撤销的插件不参与合并。
3. **宿主优先**：host 的 classpath、主类、内存、账号、`--gameDir` 等永远不被覆盖。
4. **可解释**：最终日志能看出每个参数来自哪个插件，以及哪些被拒绝。
5. **失败关闭**：任何一条不合法只丢弃该条（或该插件），不阻断整个启动。

### 1.3 合并规则

- 顺序：按 `pluginId` 字典序稳定排序，保证同一组插件每次启动结果一致。
- 属性（properties）：
  - host 先写入；插件只追加 host 没有的键。
  - 两个插件写同一个键：先写入者生效，后者整条拒绝并记日志。
  - 键名限制：`[A-Za-z0-9._-]`，不允许 `=`、换行、NUL。
  - 值上限：单条 2 KB；插件级 16 KB；合并后 64 KB。
- JVM 参数（jvmArgs）：
  - `launch.args` 默认只允许 `-Dname=value` 形式；任意其它 flag 需要单独的 critical 权限 `launch.args.advanced`。
  - 永远拒绝：`-javaagent`、`-agentlib`、`-agentpath`、`-Xrunjdwp`（除非 `java.agent` critical）；`-cp` / `-classpath` / `--class-path`（除非 `launch.classpath` critical）；`-Xmx` / `-Xms` / `-Xss` / `-XX:`（内存由宿主统一算）；`-Djava.class.path`、`-Djava.home`、`-Djava.library.path`、`-Duser.dir`、`-Duser.home`、`-Djava.security.*`、`-Djavax.net.*`、`-Dsun.*`、`-Dapple.*`、`-Dcom.apple.*`。
  - 合并后追加到 `jvmOptions` 的**主类之前**。
- 游戏参数（gameArgs）：
  - 追加到 host 的 program args 之后。
  - 拒绝受保护参数：`--gameDir`、`--assetsDir`、`--version`、`--username`、`--uuid`、`--accessToken`、`--assetIndex`、`--userProperties`。
  - 单条 1 KB；最多 32 条；合并后 8 KB。
- 总量：合并后所有插件参数不超过 32 KB / 128 条；超过则拒绝整批并记日志。

### 1.4 代码落点

1. 新增 `Air2/Core/Plugin/A2PluginLaunchMerge.{h,m}`（纯函数，便于单测）：
   - 输入：`NSArray<NSDictionary *> *states`、host 已有 property 名/参数集合
   - 输出：`A2PluginMergedLaunch { properties, jvmArgs, gameArgs, rejected }`
   - 不读文件、不碰 UI、不建 VM。
2. `A2PluginJSRuntimeHost.m`：
   - `launchStateSink` 不再只打日志，改成写 `NSMutableDictionary<pluginId, state>` 快照。
   - 新增 `+ (A2PluginMergedLaunch *)mergedLaunchStateForEnabledPlugins`（或实例方法），内部排除禁用/权限撤销的插件。
3. `A2LaunchSession.m`：
   - 在 `jvmOptions` 组好后、交给 Bridge 之前取一次快照。
   - properties → `-Dkey=value` 追加到 `jvmOptions`。
   - jvmArgs → 追加到 `jvmOptions` 末尾（主类之前）。
   - gameArgs → 追加到 `programArgs` 末尾（host 参数之后）。
   - 打一行 `[A2-PLUGIN-JS] 启动参数已注入：properties=N jvm=N game=N rejected=N`，并逐条打来源 pluginId（debug 日志）。
4. 回退：偏好 `A2PluginLaunchArgsEnabled` 默认 **ON**（P3c-4 真机验证通过）；用户可在设置里显式关闭，关闭时行为与改造前完全一致。

### 1.5 权限与 UI

- `launch.properties`：medium；只影响 `-D` 属性。
- `launch.args`：high；默认只允许 `-D`。
- `launch.gameArgs`：medium。
- `launch.args.advanced` / `launch.classpath` / `java.agent`：critical；安装/升级时单独二次确认，详情页明确写「等于允许插件执行任意代码」。
- 插件详情新增「启动参数」只读预览：属性、JVM 参数、游戏参数、来源插件、被拒绝项。
- 用户可一键清空该插件暂存参数；卸载/禁用自动清除。

### 1.6 测试

- 合并：排序稳定、host 优先、重复键先到先得、禁用插件排除、权限撤销排除。
- 安全：受保护参数、classpath、agent、内存参数、超长/换行/NUL、非 ASCII 键、超限。
- 消费：`A2LaunchSession` 生成的 argv 顺序正确；关闭开关时 argv 与改造前逐字一致。
- 回归：现有 `plugin_runtime_tests` / `plugin_installer_tests` / `plugin_contribution_tests` 全绿（允许既有的 2 个 token 失败）。

### 1.7 分阶段

- P3c-1：合并器 + 快照 + 只读预览 + 单测（不注入）。
- P3c-2：注入 `-D` 属性 + game args（已完成；总开关默认 ON，可关闭）。
- P3c-3：JVM args 高级权限 + agent/classpath critical 流程（已完成，真机验证 `-ea`）。
- P3c-4：真机验证后默认开启（已完成；`A2PluginLaunchArgsDefaultEnabled = YES`）。

---

## 2. v3 页面

### 2.1 现状

- `formatVersion 3`、`ui.pages`、`mode: "static"`、内联 `root`。
- 原生渲染：`A2PluginNativePageViewController`。
- 组件：`column/row/card/section/scroll`、`text.*`、`button.*`、`badge.status`、`icon.glyph`、`divider`、`spacer`。
- 入口：插件详情「插件页面（v3）」。
- 动作：按钮只允许 `host.close`。
- 安全：页面 ≤32、节点 ≤500、深度 ≤12、容器子节点 ≤64、row ≤16；安装期校验；拒绝 dynamic/远程 source/overrides。

### 2.2 目标

1. **首页入口**：`home.page` 插入点，插件页面可从主页卡片/工具栏打开。
2. **多页导航**：`host.openPage(pageId)`、返回栈；页面 id 在插件内唯一。
3. **数据绑定（只读）**：页面可显示 `air2.settings.get(key)` 的值、插件版本、当前版本名；不在页面里执行 JS。
4. **受控动作**：`host.close`、`host.openPage`、`host.toast`、`host.setSetting`（写设置仍需 `settings.write` 权限）。
5. **内置资源**：图片/图标只从插件包内 `air2plugin://` 读取，不支持远程 URL。
6. **不做**：远程页面、WebView、动态执行 JS 生成的组件树、`ui.overrides`。

### 2.3 分阶段

- v3.1：`home.page` 入口 + 多页导航 + `host.openPage`。
- v3.2：只读数据绑定 + `host.toast` / `host.setSetting`。
- v3.3：包内图片/图标 + `list` 静态项。
- v3.4：安装期校验与迁移（v2 → v3），文档/测试补齐。

### 2.4 安全边界

- 仍然只允许**包内静态 JSON 组件树**；不接受远程 source。
- 所有文本/尺寸/节点数继续走安装期上限。
- 页面动作只允许白名单；不允许任意 selector、任意 URL、文件路径、WebView。
- `home.page` 必须走 `ui.contribute` + 页面权限；禁用插件后入口立即消失。

### 2.5 测试

- 安装期：页面数量、节点、深度、重复 id、非法组件、远程 source 拒装。
- 渲染：首页入口、导航、返回、空页面、禁用插件移除。
- 绑定：settings 读取、缺失键、权限撤销。
- 动作：白名单、越权拒绝、toast/setSetting 上限。

---

## 3. 非目标 / 暂缓

- 安全区：暂不做，等控件层统一接入 `safeAreaInsets` + 四角/边缘编辑器。
- v3 dynamic / 远程页面：不做，保持“只允许内置页面”。
- 插件市场/签名信任根：暂无计划，当前边界是 HTTPS 固定源 + SHA-256 + 安装器完整性。
