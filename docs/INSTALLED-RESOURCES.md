# 已安装资源管理

> 本文描述「已经装进版本目录里的资源怎么管」：入口在哪、每类资源能做什么、为什么这么设计。
> 需求与分阶段计划见 `Air2-已安装资源管理优化计划.md`（仓库外），架构决策见 `DECISIONS.md` ADR-026。

## 入口

版本设置页 →「版本内容」。五个目录行不再各自跳不同页面，而是按资源类型进入**同一个列表页**：

| 行 | 资源类型 | 当前状态 |
|---|---|---|
| 模组 | `A2ResourceKindMod` | 可列出 / 启停 / 删除 |
| 资源包 | `A2ResourceKindResourcePack` | 可列出 / 启停 / 排序 / 删除（游戏运行时只读） |
| 光影 | `A2ResourceKindShaderPack` | 未接入（行内仍显示路径提示） |
| 存档 | `A2ResourceKindWorld` | 可列出 / 复制备份 / 删除 / 看图标 |
| 截图 | `A2ResourceKindScreenshot` | 可列出 / 全屏查看 / 分享 / 删除 |

## 能力矩阵

能力位是 UI 的唯一判据（`A2ResourceCapabilities`）：

| 类型 | Toggle | Reorder | Delete | Duplicate | Preview | Rename |
|---|:--:|:--:|:--:|:--:|:--:|:--:|
| 模组 | ✅ `.disabled` 后缀 | — | ✅ | — | — | — |
| 资源包（游戏未运行） | ✅ `options.txt` | ✅ 已启用的 | ✅ | — | — | — |
| 资源包（游戏运行中） | — | — | ✅ | — | — | — |
| 存档 | — | — | ✅ | ✅ 有效存档 | ✅ 图标 | — |
| 截图 | — | — | ✅ | — | ✅ | — |

「—」不是没做完，多数是**没有这个概念**或**做了会骗人**：

- 存档没有「启用/禁用」：游戏只认目录，没有开关能让它不理某个存档；
- 存档没有「重命名」：世界名存在 `level.dat` 的 `Data.LevelName` 里，只改目录名会出现
  「启动器里叫新名、游戏里还是旧名」；正确做法要写回 NBT，风险远大于收益（见 ADR-026 第 6 条）；
- 资源包在游戏运行中不给开关：游戏会周期性回写 `options.txt`，此时改了等于没改。

## 关键实现

| 关注点 | 实现 |
|---|---|
| 数据源 | `A2ResourceStore` 按 kind 找 Provider，**不缓存**（操作后重扫，避免缓存悄悄吃掉变更） |
| 线程 | 扫描与写操作在后台队列，回主线程渲染（Provider 自身不加锁、不做队列） |
| 模组启停 | 同目录改名 `x.jar` ↔ `x.jar.disabled`（加载器约定） |
| 资源包启停/排序 | `options.txt` 的 `resourcePacks` 列表；`file/` 前缀 = 本地包；数组顺序 = 低→高优先级 |
| 内置锚点保护 | `vanilla` / `fabric` 等非 `file/` 条目的数量与位置原样保留 |
| 存档元数据 | `level.dat`（gzip NBT）→ `A2NBTReader` → 世界名 / 最后游玩 / 游戏模式 / 版本 / 极限 |
| 存档备份 | 整目录复制，自动递增命名（`Foo 副本`、`Foo 副本 2`…） |
| 截图预览 | 全屏 scrim 查看器 + 系统分享（导出） |
| 空态 | `A2EmptyState`（图标 + 标题 + 一句可执行的下一步） |

## 三条硬规则

1. **UI 里不写 `if (kind == …)`**：显示什么动作只看 `item.capabilities`；装配层是唯一知道 kind 的地方。
2. **能力位说真话**：能力位随外部状态变化（游戏在跑 ⇒ 资源包只读），而不是「先给入口、点了报错」。
3. **每类资源的启用语义各写各的**：不允许用一个假开关把差异糊过去。

## 已知限制

- 列表用 `UIStackView` 而非 `UICollectionView`：条目量级（数十到数百）够用，但没有虚拟化，
  上千个模组时会慢；需要时单独立项迁移。
- 不缓存目录扫描结果：每次进页面全量扫一次（模组要读 jar 内 `fabric.mod.json`），大目录首次进入有等待。
- 光影包未接入（iris 的启用状态在 `config/iris.properties`，与 `options.txt` 是另一套）。
- 没有在线能力：不认指纹、不查更新、不做依赖图。

## 后续（原计划 P5 / P6）

1. **指纹与更新检查**：对 jar 算 SHA-1/SHA-512，用 Modrinth `version_file` 反查项目与版本，
   标记「可更新」，再做批量更新的 plan → execute（参考 Axolotl 的 `plans.rs` 分阶段进度与
   `history.rs` 回滚）。
2. **依赖图与冲突检测**：读 `fabric.mod.json` / `mods.toml` 的 depends/breaks，装之前先算冲突。
3. **光影包接入**：读 `iris.properties` 的 `shaderPack`，只读列出 + 切换。
4. **列表虚拟化**：模组/截图数量上千时切到 `UICollectionView`（需先抽掉页面里对 `contentStack` 的假设）。
5. **导出/整合包**：把当前实例的资源导出成 `.mrpack` / `.zip`（`A2ModPackExporter` 已有基础）。

## 测试

```bash
python3 tests/Core/run_resource_tests.py     # 需 macOS + Xcode 命令行工具
```

用 clang 把**仓内真实实现**编成可执行文件，在临时目录造真文件跑行为断言：
模组改名/删除、资源包 `options.txt` 写回与锚点保序、`level.dat` 裸数据与 gzip 两路解析、
截图过滤与排序、复制递增命名。CI 的「单元测试」作业会跑它。
