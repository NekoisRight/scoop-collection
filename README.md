# collection

个人自用的 Scoop bucket，收集了一些日常使用的应用清单，清单由 GitHub Actions 定时检查并自动更新。

## 包含应用

> 下方应用列表由 [`script/update-readme.ps1`](script/update-readme.ps1) 根据 `bucket/` 下的清单自动生成，新增应用后无需手动修改本列表（GitHub Actions 会自动更新；本地可运行 `pwsh -NoProfile -File .\script\update-readme.ps1`）。

<!-- apps:start -->
| 应用 | 说明 |
| --- | --- |
| `abgox.PSCompletions` | 适用于 PowerShell 和其他 Shell 的强大的命令补全器，由 Rust 与 Lua 驱动 \| Powerful Shell Completions for PowerShell and other shells, powered by Rust and Lua |
| `abgox.scoop-i18n` | Scoop 的国际化解决方案(语言包)，提升不同语言的用户使用 Scoop 时的体验 \| An internationalization tool (language pack) for Scoop helps users of different languages use Scoop more easily |
| `Anthropic.ClaudeCode` | 在终端中直接释放 Claude 的强大功能 \| Unleash Claude's raw power directly in your terminal |
| `Dyang886.GameCheatsManager` | Easily download and manage single-player game cheats for your convenience |
| `JanDeDobbeleer.OhMyPosh` | 适用于任何 shell 的提示主题引擎 \| A prompt theme engine for any shell |
| `Predidit.Kazumi` | 基于自定义规则的动漫番剧采集软件 \| A custom rule based anime collection APP |
| `zTools.zTools` | 一个高性能、可扩展的应用启动器和插件平台 \| A High-Performance, Extensible Application Launcher and Plugin Platform |
<!-- apps:end -->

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

## 添加 / 更新应用（manifest-maker）

本仓库附带一个清单生成工具 [`manifest-maker`](manifest-maker/README.md)，可以根据 GitHub Release 或 winget 自动生成符合本仓库规则的 Scoop manifest，并支持校验、提交、推送和发起 Pull Request。

```powershell
# 交互式菜单（选择 GitHub 或 winget 来源）
.\manifest-maker\manifest-maker.cmd

# 或直接指定来源
.\manifest-maker\manifest-maker.cmd github <owner/repo>
.\manifest-maker\manifest-maker.cmd winget <PackageIdentifier>

# 登录 GitHub（首次使用或需要刷新授权时）
.\manifest-maker\manifest-maker.cmd login
```

- 详细用法、选项与生成规则见 [manifest-maker/README.md](manifest-maker/README.md)
- 需要 PowerShell 7、Scoop、Git、GitHub CLI（`gh`）；winget 来源还需要 `powershell-yaml` 模块
- 维护者可直接推送；其他贡献者使用 `-Mode pr` 会自动 Fork 并创建 Pull Request，欢迎一起补充和维护应用清单

## 贡献

1. Fork 本仓库并克隆到本地
2. 使用 `manifest-maker` 生成并校验 manifest（或手动编写）
3. 提交 Pull Request 到 `main` 分支，说明应用名称、版本与来源
4. 合并后，仓库的 GitHub Actions 会定时检查并自动更新清单版本与应用列表
