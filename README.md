# collection

个人自用的 Scoop bucket，收集了一些日常使用的应用清单，清单由 GitHub Actions 定时检查并自动更新。

## 包含应用

| 应用 | 说明 |
| --- | --- |
| `abgox.PSCompletions` | 适用于 PowerShell 和其他 Shell 的强大的命令补全器，由 Rust 与 Lua 驱动 |
| `abgox.scoop-i18n` | Scoop 的国际化解决方案（语言包），提升不同语言的用户使用 Scoop 时的体验 |
| `Anthropic.ClaudeCode` | 在终端中直接释放 Claude 的强大功能 |
| `JanDeDobbeleer.OhMyPosh` | 适用于任何 shell 的提示主题引擎 |
| `Predidit.Kazumi` | 基于自定义规则的动漫番剧采集软件 |
| `zTools.zTools` | 一个高性能、可扩展的应用启动器和插件平台 |

## 添加仓库

```powershell
scoop bucket add collection https://github.com/NekoisRight/scoop-collection
```

## 使用

```powershell
# 安装应用
scoop install collection/<应用名>

# 更新 bucket 清单
scoop update

# 更新已安装的应用
scoop update *
```
