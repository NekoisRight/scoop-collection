# manifest-maker

根据 **GitHub Release** 或 **winget** 自动生成符合本仓库（`collection` bucket）规则的 Scoop manifest，并可选地登录 GitHub 后自动提交、推送或发起 Pull Request；也支持查看、搜索、删除已有应用并提交。

- 提前选择来源：`github` 或 `winget`
- 支持批量：一次传入多个 GitHub 仓库或 winget 包 ID，全部生成并校验后合并为**一次提交**
- 自动查询最新版本、下载地址与 SHA256
- 自动探测安装包类型（Inno Setup / NSIS / MSI / 便携式等）并写入 abyss 风格的生命周期钩子
- 自动生成 `checkver` 与 `autoupdate`，与仓库现有的 GitHub Actions 自动更新流程兼容
- 生成后先做字段校验和 `checkver` 校验，再提交
- 查看 / 搜索 `bucket/` 中所有应用，支持一次选择多个废弃应用批量删除并合并为一次提交（自动清理空目录并更新应用列表）
- 有仓库写权限时直接提交并推送；没有写权限时自动 Fork 并创建 PR，方便他人协作贡献

## 目录结构

```
manifest-maker/
├── manifest-maker-gui.cmd Windows GUI 图形界面启动脚本（双击即用）
├── manifest-maker-gui.ps1 WPF 图形界面主程序
├── gui/
│   └── MainWindow.xaml    WPF 界面布局
└── lib/
    ├── Common.ps1         通用工具（输出、JSON 写入、版本比较、HTTP）
    ├── Hooks.ps1          abyss 生命周期钩子模板
    ├── GitHubSource.ps1   GitHub Release 源
    ├── WingetSource.ps1   winget-pkgs 源
    ├── GitHubAuth.ps1     GitHub 登录（基于 gh CLI）
    └── Submit.ps1         校验、git 提交、推送、Fork + PR
```

## 环境要求

| 依赖 | 用途 | 安装方式 |
| --- | --- | --- |
| PowerShell 7+ | 运行本工具 | `scoop install main/pwsh` |
| Scoop | 校验时调用 bucket 自带的 `checkver` | 已安装 Scoop 即可 |
| Git | 提交 / 推送 | `scoop install main/git` |
| GitHub CLI (`gh`) | GitHub 登录、Fork、创建 PR | `scoop install main/gh` |
| `powershell-yaml` 模块 | 解析 winget 的 YAML 文件（仅 `winget` 源需要） | `scoop install main/powershell-yaml` |

> 本工具需要放在 bucket 仓库目录内使用（通过相对路径定位 `bin/checkver.ps1` 与 `bucket/`）。

## 快速开始

在仓库根目录执行：

```powershell
# 图形界面（双击即可打开，支持生成/校验/应用管理/GitHub 登录与一键推送）
.\manifest-maker\manifest-maker-gui.cmd
```

交互式菜单：

```
1. 从 GitHub Release 生成 manifest（支持批量，多个用逗号分隔）
2. 从 winget 生成 manifest（支持批量，多个用逗号分隔）
3. 登录 / 刷新 GitHub 授权
4. 校验已有 manifest
5. 提交已有 manifest（推送或 PR，支持批量，多个路径用逗号分隔）
6. 查看 / 搜索 / 删除应用（支持批量选择）
0. 退出
```

## 命令行用法

```powershell
# 从 GitHub Release 生成（可一次传入多个仓库，用逗号或空格分隔）
pwsh -File .\manifest-maker\manifest-maker.ps1 github <owner/repo> [<owner/repo> ...] [选项]

# 从 winget 生成（可一次传入多个 PackageIdentifier）
pwsh -File .\manifest-maker\manifest-maker.ps1 winget <PackageIdentifier> [<PackageIdentifier> ...] [选项]

# 登录 GitHub 并配置 git 凭据
pwsh -File .\manifest-maker\manifest-maker.ps1 login

# 校验已有 manifest（字段检查 + checkver）
pwsh -File .\manifest-maker\manifest-maker.ps1 check <manifest文件>

# 提交已有 manifest（可一次传入多个文件）
pwsh -File .\manifest-maker\manifest-maker.ps1 submit <manifest文件> [<manifest文件> ...] [选项]

# 查看 / 搜索应用（关键词可匹配应用名、版本、来源、说明）
pwsh -File .\manifest-maker\manifest-maker.ps1 list [关键词]

# 删除应用并提交（支持应用名、通配符或列表中的编号；可一次传入多个，不带参数时进入搜索选择）
pwsh -File .\manifest-maker\manifest-maker.ps1 remove AppName [AppName2 ...] [选项]
pwsh -File .\manifest-maker\manifest-maker.ps1 remove App1,App2 -Yes
pwsh -File .\manifest-maker\manifest-maker.ps1 remove
```

### 批量添加 / 删除

- **批量添加**：`github` / `winget` 后可以跟多个目标（逗号、中文逗号或空格分隔，也支持分多次参数传入）。工具会逐个生成并校验，全部成功（或部分成功）的 manifest 会**合并为一次提交**；失败的目标会在最后汇总列出，不影响其他成功项。
  - 批量模式下 `-AppName`、`-Publisher`、`-Homepage`、`-Asset` 等单项选项会被忽略（每个目标使用自动推断的默认值）；需要单独调整的包请先用单项命令生成，再用 `submit` 一起提交。
  - 批量模式不支持 `-Output`（各应用按 bucket 规则写入各自路径）。
  - 只要有失败项，命令最终会以非零状态码退出，但已成功的项仍会一起提交。
- **批量删除**：`remove` 支持一次指定多个应用名/通配符/编号，交互模式下也可以输入多个编号（如 `1,3,5`）一次选中；确认后合并为一次提交，并统一更新 `README.md` 与 `APPS.md`、清理空目录。
- **批量提交已有文件**：`submit` 后跟多个 manifest 路径（逗号或空格分隔）同样合并为一次提交。

`remove` 在交互模式下会先显示应用列表，可输入关键词搜索、输入编号选择（多个用逗号分隔），确认后删除 manifest 并提交；提交前会自动清理空的 Publisher / 首字母目录，并更新 `README.md` 与 `APPS.md` 的应用列表。

### 选项

| 选项 | 说明 |
| --- | --- |
| `-AppName <Publisher.Name>` | 应用名（同时作为文件名），默认按仓库/包信息推导 |
| `-Publisher <目录名>` | `bucket/<首字母>/<Publisher>/` 中的目录名，默认取应用名第一段 |
| `-Description <文本>` | `description` 字段 |
| `-Homepage <URL>` | `homepage` 字段（winget 包缺少主页时必填） |
| `-License <SPDX>` | `license.identifier`，默认从源信息推断并映射为 SPDX |
| `-Tag <tag>` | GitHub 指定 release 标签（默认最新） |
| `-Version <ver>` | winget 指定版本（默认最新） |
| `-Asset <选择>` | GitHub 资源选择：编号、文件名或通配符，逗号分隔；可写 `64bit=2,arm64=3` |
| `-Bin <路径>` | `bin` 字段（如 `app\foo.exe`） |
| `-Shortcuts <列表>` | 快捷方式：`路径=名称`，多个用逗号分隔，如 `app\App.exe=App` |
| `-ExtractDir <目录>` | `extract_dir` 字段 |
| `-ExtractTo <目录>` | `extract_to` 字段（默认 `app`） |
| `-Uninstaller <路径>` | NSIS 卸载程序相对路径，如 `app\Uninstall App.exe` |
| `-Ext <exe\|msi\|...>` | winget 安装程序扩展名选择 |
| `-InstallerType <类型>` | 覆盖自动探测的安装包类型（`inno`/`nsis`/`burn`/`portable`/`msi` 等） |
| `-NoHooks` | 不写入 abyss 生命周期钩子 |
| `-Yes` | 非交互模式，使用默认值/传入参数 |
| `-DryRun` | 只演示写入与提交动作，不真正写文件、不提交/推送 |
| `-NoSubmit` | 只生成并校验文件，不提交 |
| `-Mode auto\|direct\|pr` | 提交模式（默认 `auto`：有写权限直接推送，否则 Fork + PR） |
| `-Output <路径>` | 指定输出文件路径（默认按 bucket 规则放置） |
| `-ForceRefresh` | `login` 时强制重新登录 |

## 生成规则（与仓库现有清单保持一致）

- 文件位置：`bucket/<应用名首字母小写>/<Publisher>/<AppName>.json`
- 格式：JSON 4 空格缩进、LF 换行、UTF-8 无 BOM
- 必填字段：`version`、`description`、`homepage`、`license`（对象形式 `{ "identifier": "..." }`）
- GitHub 源：
  - `checkver`：`{ "github": { "channel": "latest" } }`
  - `autoupdate`：按架构生成带 `$version` / `v$version` 的下载地址模板
  - 从 Release 资源的 `digest` 读取 SHA256；没有时下载计算
  - 自动识别 Windows 资源并区分 `64bit` / `32bit` / `arm64`
- winget 源：
  - `checkver`：`{ "winget": { "id": "<PackageIdentifier>", "ext": "<exe|msi|...>" } }`
  - `autoupdate`：`url` 使用 `$matchX64` / `$matchX86` / `$matchArm64`，`hash` 使用 `_.json` 与 `jsonpath`（如 `$.x64_user.InstallerSha256`，`machine`/`user` 与 winget 安装范围对应）
  - 优先使用中文 + 英文的 `description`（`"中文 | English"`）
- 安装包类型与钩子：
  - `inno`：`innosetup: true`，钩子调用 `A-Install-Inno` / `A-Uninstall-Inno`
  - `burn`：钩子调用 `A-Install-Burn` / `A-Uninstall-Burn`
  - `nsis`：钩子调用 `A-Install-App [-Uninstaller '...']` / `A-Uninstall-App`
  - 压缩包/便携式/MSI/脚本：默认 `extract_to: "app"`；单个便携 exe 自动写入 `bin`
- abyss 生命周期钩子（除非 `-NoHooks`）：
  - `pre_install`：`if (!$bucket) { $bucket = 'collection' }`、`. $bucketsdir\$bucket\util\_.ps1`、`A-Start-Install` + 安装类型 helper
  - `post_install`：同上 + `A-Complete-Install`
  - `pre_uninstall`：`A-Start-Uninstall`、`A-Stop-Process`、`A-Remove-Link` + 卸载类型 helper
  - `post_uninstall`：同上 + `A-Complete-Uninstall`
- 自动生成后建议人工检查并按需补充 `persist`、`link`、`cleanup`、`shortcuts` 等应用特有字段。

## GitHub 登录

`login` 子命令通过 GitHub CLI 完成登录，并申请 `workflow` scope（用于以后需要修改 `.github/workflows` 时使用）：

```powershell
.\manifest-maker\manifest-maker.cmd login
```

- 未登录时会调用 `gh auth login --hostname github.com --git-protocol https --web --scopes workflow`
- 已登录但缺少 `workflow` scope 时会调用 `gh auth refresh ... --scopes workflow`
- 随后执行 `gh auth setup-git --hostname github.com` 配置 git 凭据助手
- 令牌不会被打印或写入仓库文件；也可通过环境变量 `GH_TOKEN` / `GITHUB_TOKEN` 提供

## 提交与协作

默认 `-Mode auto`：

- 当前 GitHub 账号对仓库有写权限（`push` / `maintain` / `admin`）→ 在本地提交并直接推送到当前分支
- 没有写权限 → 自动 Fork 仓库、创建 `manifest-maker/<app>-<version>-<时间>` 分支、推送到自己的 Fork 并通过 `gh pr create` 创建 Pull Request

也可以显式指定：

```powershell
# 强制走 Fork + PR
.\manifest-maker\manifest-maker.cmd github owner/repo -Mode pr

# 只演示提交动作，不写文件、不提交
.\manifest-maker\manifest-maker.cmd github owner/repo -DryRun -Yes

# 只生成文件，不提交
.\manifest-maker\manifest-maker.cmd winget Publisher.App -NoSubmit
```

提交信息格式：

- 单个新增：`<AppName>: add version <version>`
- 单个更新：`<AppName>: update to version <version>`
- 单个删除：`<AppName>: remove`
- 批量提交（多个 manifest 合并为一次提交）：
  - 全部新增：`Add N manifests`
  - 全部更新：`Update N manifests`
  - 全部删除：`Remove N manifests`
  - 混合操作：`Update manifests (add N, update N, remove N)`
  - 提交正文会逐行列出本次涉及的 `App` / `Version` / `Source` 或 `Removed` 项

PR 模式的分支名：单个生成/更新为 `manifest-maker/<app>-<version>-<时间>`，单个删除为 `manifest-maker/<app>-remove-<时间>`，批量提交为 `manifest-maker/batch-<数量>-<时间>`。

提交前会：

1. 校验 JSON 与必填字段
2. 调用仓库自带 `bin/checkver.ps1` 做只读校验（winget 校验产生的 `_.json` 已被 `.gitignore` 忽略）
3. 同步远端分支（如落后则 `git pull --ff-only`）
4. 只暂存本次操作的 manifest 文件（不会带入其他未提交改动）；同时自动运行 `script/update-readme.ps1` 更新 `README.md` 中的应用统计与 `APPS.md` 完整列表，如有变化会一并提交

### 其他人如何参与贡献

1. Fork 本仓库并克隆到本地（或直接克隆后使用 PR 模式自动 Fork）
2. 安装上述依赖，运行 `manifest-maker.cmd` 生成并校验 manifest
3. 使用 `-Mode pr` 提交（或手动在 Fork 的分支上向本仓库 `main` 分支发起 Pull Request）
4. 维护者审核后合并，GitHub Actions 会继续自动检查更新

## 示例

```powershell
# GitHub：生成便携 zip 应用（如 Predidit/Kazumi）
.\manifest-maker\manifest-maker.cmd github Predidit/Kazumi -AppName Predidit.Kazumi -Yes

# GitHub：生成 NSIS 安装程序应用，带快捷方式与卸载程序
.\manifest-maker\manifest-maker.cmd github ZToolsCenter/ZTools -AppName ZTools.zTools `
  -Uninstaller 'app\Uninstall ZTools.exe' -Shortcuts 'app\ZTools.exe=ZTools'

# GitHub：选择多个资源并重命名
.\manifest-maker\manifest-maker.cmd github JanDeDobbeleer/oh-my-posh `
  -Asset 'posh-windows-amd64.exe#/oh-my-posh.exe'

# winget：生成机器范围安装的清单（如 Anthropic.ClaudeCode）
.\manifest-maker\manifest-maker.cmd winget Anthropic.ClaudeCode -Homepage https://www.anthropic.com/claude-code

# winget：生成用户范围安装的清单（如 zTools.zTools）
.\manifest-maker\manifest-maker.cmd winget zTools.zTools -AppName zTools.zTools -Homepage https://github.com/ZToolsCenter/ZTools

# 查看 / 搜索应用
.\manifest-maker\manifest-maker.cmd list
.\manifest-maker\manifest-maker.cmd list shell

# 删除应用（先 -DryRun 预览，确认无误后去掉 -DryRun 或加 -Yes）
.\manifest-maker\manifest-maker.cmd remove zTools.zTools -DryRun -Yes
.\manifest-maker\manifest-maker.cmd remove zTools.zTools -Yes

# 批量添加（多个仓库合并为一次提交）
.\manifest-maker\manifest-maker.cmd github Predidit/Kazumi,JanDeDobbeleer/oh-my-posh -Yes

# 批量从 winget 添加
.\manifest-maker\manifest-maker.cmd winget zTools.zTools,Anthropic.ClaudeCode -Yes

# 批量删除（合并为一次提交）
.\manifest-maker\manifest-maker.cmd remove zTools.zTools Predidit.Kazumi -DryRun -Yes
.\manifest-maker\manifest-maker.cmd remove zTools.zTools,Predidit.Kazumi -Yes
```

## 注意事项

- 生成结果基于源信息自动推断，合并前请确认 `description`、`homepage`、`license`、`shortcuts`、`persist`/`link`/`cleanup` 等字段符合实际。
- MSIX/AppX 包无法由 Scoop 直接解压安装，工具会给出警告，需要手动补充 `msix` 或改用其他资源。
- NSIS/Burn 安装程序建议通过 `-Uninstaller` 指定卸载程序路径，否则卸载钩子可能不完整。
- winget 源的 `checkver` 依赖 `ext` 选择对应安装程序，请与 `autoupdate` 的 `jsonpath` 保持匹配。
