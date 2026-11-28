# Air2 插件更新源（最小可用，P3b）

> 状态：2026-11-28 落地。**不是插件市场**：没有浏览、搜索、远程页面或自动安装；
> 只是让用户给已装插件检查一个自己填写的 HTTPS 清单。
>
> 默认**不联网**。只有同时满足下面三条才会发请求：
> 1. 用户打开「允许联网检查插件更新」；
> 2. 用户填写了 HTTPS 更新源；
> 3. 用户点「检查更新」或确认某个更新。

## 1. 入口

设置 → 插件：

- 「允许联网检查插件更新」：默认关，写入 `NSUserDefaults`
  `A2PluginUpdateNetworkEnabled`。
- 「更新源」：只接受带路径的 HTTPS URL，写入 `A2PluginUpdateSourceURL`。
- 「检查更新」：拉清单 → 与已装版本比较 → 有更新时进「插件更新」列表。
- 更新列表逐条显示名称、当前版本 → 新版本、说明；点一行确认后安装。
- 更新安装走现有 `A2PluginInstaller`；会修改启动链的插件仍要过 10 次免责确认。
- 更新后回插件详情复查权限；新版本申请的新权限**不会自动授予**。

## 2. 清单格式（schemaVersion = 1）

```json
{
  "schemaVersion": 1,
  "plugins": [
    {
      "id": "top.example.hello",
      "version": "1.2.0",
      "downloadURL": "https://updates.example.com/packages/hello-1.2.0.air2plugin",
      "sha256": "64 位小写 hex",
      "size": 12345,
      "notes": "可选的更新说明，最多 4096 字符",
      "minHostVersion": "0.1.0"
    }
  ]
}
```

约束：

| 字段 | 规则 |
|---|---|
| `schemaVersion` | 必须是 `1` |
| `plugins` | 数组，最多 512 条；`id` 不能重复 |
| `id` | 合法插件 id（与 manifest 同一规则） |
| `version` | 合法 semver；只有高于已装版本才会出现在更新列表 |
| `downloadURL` | HTTPS，必须与清单 URL **同 host**；不能带账号密码 |
| `sha256` | 64 位小写 hex；下载后逐字节校验 |
| `size` | 1 B ～ 64 MB 的整数；实际字节数必须**完全相等** |
| `notes` | 可选，≤ 4096 字符 |
| `minHostVersion` | 可选；高于当前宿主时该条跳过 |

## 3. 安全边界

- **只允许 HTTPS**，禁止 `http://` / `file://` / 自定义 scheme。
- **同 host 下载**：清单不能把包指向第三方域名；重定向后的最终 URL 也必须仍是 HTTPS 同 host。
- **先校验后落盘**：包先读进内存，校验 `size` 与 SHA-256，通过后才写临时文件交给安装器。
- **失败不破坏已装版本**：下载 / 大小 / 哈希 / 安装器任何一步失败，注册表仍指向旧目录；
  安装器的暂存与原子目录切换负责收尾。
- **默认无网络**：联网开关缺省 `NO`；关闭时 `A2PluginUpdateService` 在发请求前直接返回
  `E_NETWORK_DISABLED`。
- **无远程页面源码**：更新源只是一份 JSON 清单 + 一个 `.air2plugin` 下载直链；
  不加载远端 HTML、不在 WebView 里执行任何内容。
- **不伪造签名**：插件系统 v3 已取消签名信任根（ADR-024）。当前校验是
  HTTPS 固定源 + 强制 SHA-256 + 安装器完整性 + 版本规则；没有密钥管理就不写“验签”。
- **不做后台轮询 / 自动更新**：每次检查都由用户点击触发。

## 4. 错误码

| 码 | 场景 |
|---|---|
| `E_NETWORK_DISABLED` | 联网开关关闭或安装时被关掉 |
| `E_UPDATE_SOURCE` | 更新源 / 下载 URL 不是合法 HTTPS 或不同源 |
| `E_UPDATE_FETCH` | 网络失败、HTTP 非 2xx、超时、响应超限 |
| `E_UPDATE_MANIFEST` | JSON / 字段 / id 重复 / 版本 / 大小字段不合法 |
| `E_UPDATE_SIZE` | 实际包字节数与清单不符 |
| `E_UPDATE_HASH` | SHA-256 不符 |
| `E_NO_UPDATE` | 已装版本不低于清单版本（重复更新是幂等的） |

## 5. 测试

`tests/Plugin/plugin_installer_tests.m` 的更新源用例覆盖：

- 清单 HTTPS / 同 host / 哈希 / 大小 / 重复 id 校验；
- 默认网络关闭时 0 次 fetch；
- 版本比较（同版本不产生更新）；
- 正常安装更新并升注册表；
- 重复更新返回 `E_NO_UPDATE` 且不改版本；
- 清单版本与包内 manifest 不一致时安装被拒；
- 哈希 / 大小 / 下载失败时旧版本仍在；
- 联网关闭时安装被拒。
