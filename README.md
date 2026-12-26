# collection

个人自用的 Scoop bucket，收集了一些日常使用的应用清单，清单由 GitHub Actions 定时检查并自动更新。

## 包含应用

> 下方应用统计与 [APPS.md](APPS.md) 中的完整列表由 [`script/update-readme.ps1`](script/update-readme.ps1) 根据 `bucket/` 下的清单自动生成，新增或删除应用后无需手动修改（GitHub Actions 会自动更新；本地可运行 `pwsh -NoProfile -File .\script\update-readme.ps1`）。

<!-- apps:start -->
共 **11** 个应用，完整列表与说明见 [APPS.md](APPS.md)。

<details>
<summary>应用名称列表</summary>

`abgox.PSCompletions` · `abgox.scoop-i18n` · `Anthropic.ClaudeCode` · `Dyang886.GameCheatsManager` · `FloranceYeh.FilideFluctusCursor` · `Gelenmedya.Rustyfiles` · `JanDeDobbeleer.OhMyPosh` · `Koimsurai.Arke` · `Predidit.Kazumi` · `RayLea.Argus` · `zTools.zTools`

</details>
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

本仓库附带一个图形界面清单维护工具 [`manifest-maker`](manifest-maker/README.md)，可以根据 GitHub Release 或 winget 自动生成符合本仓库规则的 Scoop manifest，并支持校验、应用管理、GitHub 登录、一键推送和自动发起 Pull Request。

```powershell
# 双击或运行即可启动 GUI（支持一键登录 GitHub 与可视化提交）
.\manifest-maker\manifest-maker-gui.cmd
```

- 详细功能与使用说明见 [manifest-maker/README.md](manifest-maker/README.md)
- 需要 PowerShell 7、Scoop、Git、GitHub CLI（`gh`）；winget 来源还需要 `powershell-yaml` 模块
- 默认 `auto` 模式会自动判断权限：维护者可直接推送，其他贡献者会自动 Fork 并创建 Pull Request（也可在界面中切换 `direct` / `pr`），欢迎一起补充和维护应用清单

## 贡献

1. 克隆本仓库到本地
2. 双击运行 [`manifest-maker/manifest-maker-gui.cmd`](manifest-maker/manifest-maker-gui.cmd) 登录 GitHub，生成并校验 manifest
3. 点击「一键生成并推送」提交 Pull Request（无写权限时工具会自动 Fork 并创建 PR；也可手动提交 PR 到 `main` 分支）
4. 合并后，仓库的 GitHub Actions 会定时检查并自动更新清单版本与应用列表
