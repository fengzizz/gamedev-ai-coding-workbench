# Codex Desktop WSL Router 部署指南

## 1. 文档定位与适用范围

本指南供部署人员和 AI Agent 在 Windows 打包版 Codex Desktop 使用 WSL2 时安装和核对 Router，对应现行 **WSL Bash 登录入口 `wsl-login`**。从部署者已经选定的部署包目录开始。日常部署以安装预演、状态检查和实际聊天为验收依据。

### 1.1 部署设计与原则

**常规部署采用全局 `project-policy` 和工程 `legacy`。工程根有已授权、可用的 `./codex` 就用它，缺失才使用公版。** 即使工程版较旧，Router 也尊重工程的版本选择。项目自己的更新脚本负责升级，Router 调用已授权的环境钩子时只执行 `check`、`prepare --no-update`、`print-env`。部署或修复公版时保留工程文件、更新脚本和已有执行许可。

部署时依次判断三件事。

1. **这次请求归哪个库？** 新聊按工作目录匹配登记根，同一物理目录的 Windows、WSL 和大小写别名复用同一 Profile。已有线程按 `threadId` 回原库。未登记的新工作区走 `desktop-control`。工程回退公版时仍用工程自己的 `CODEX_HOME`、SQLite 和会话目录，`config.toml` 链接到共享配置。换 CLI 无需迁移目录、删除映射或重新登记。
2. **谁选择可执行文件？** control 使用公版。工程先看全局覆盖，再看工程模式，按 §1.2 选择。登记只决定是否分库，执行 `./codex` 和 `codex_env.sh` 各需独立授权。发现未授权、无效或断链的本地文件时，默认模式会报错，避免悄悄换版本。
3. **从哪里判断模型可用？** 无工程上下文的 `model/list` 由 control 返回，首发和续聊由线程所属上游执行。不同上游的目录可以不同。模型缺项先按 §6.1 定位，工程可用性以实际选定模型的首发、续聊及重定向结果为准。

### 1.2 如何判断实际使用的 CLI

公版是 Router 从本机已安装候选中选出的 CLI。托管版由 App 的 WSL 安装入口提供，也是公版候选之一。工程版只来自工程根的 `./codex`。普通终端的 `codex --version` 反映当前 PATH。WSL 启动配置预检使用托管版，因此预检、终端和运行中的工程可以显示不同版本。

先读 §4.4 的 `show` 输出。全局 `globalCodexMode=app-wsl` 时，所有工程按 `app-wsl` 执行，control 仍用公版。全局为 `project-policy` 时，读取各工程的 `codexMode`。无工程条目时默认 `legacy`，本地执行和环境钩子默认关闭。

| 有效模式 | 工程根有已授权且可用的 CLI | 工程根缺少 CLI |
| --- | --- | --- |
| `legacy`（常规） | 使用工程版，无版本比较 | 使用公版，保留工程库 |
| `project-local`（要求固定工程版） | 使用工程版 | 报错 |
| `app-wsl`（显式托管） | 使用托管版 | 使用托管版 |
| `auto`（托管优先） | 托管不可用时才尝试工程版 | 托管不可用时报错 |

**升级时先保留既有策略。** 例如工程有自己的更新脚本且版本低于公版，常规模式仍选工程版。另一个工程没有本地 CLI 且显式配置了 `app-wsl`，它会选托管版，即使手工安装的公版更高。仅在有意改变工程来源时使用 §4.4 的切换命令。切换全局模式会影响其他工程。

日常操作从 §2 准备环境，按 §4 安装、§5 验收。异常按 §6 的现象定位。候选目录、排序和探测失败处理见[运行契约 §3](reference/runtime-contract.md#3-cli-来源与项目策略)。安装后可从运行时根的 `readme.txt` 快速查阅规则和命令。

## 2. 准备目标环境

### 2.1 Windows 和 WSL 启动环境

在 **Windows PowerShell** 检查打包应用、目标发行版和 CLI 覆盖值。应用信息应显示版本，目标发行版的 `VERSION` 应为 `2`，最后两项应均为 `False`。在 Desktop 中以目标发行版作为 Agent 环境，确认应用已登录。两项覆盖值有任一为真时，先处理原有启动覆盖并重开应用进程，使 Windows 原生预检能使用打包 CLI。

```powershell
Get-AppxPackage -Name OpenAI.Codex | Select-Object Name, Version
wsl.exe --list --verbose
[bool][Environment]::GetEnvironmentVariable('CODEX_CLI_PATH', 'User')
[bool][Environment]::GetEnvironmentVariable('CODEX_CLI_PATH', 'Machine')
```

在**目标发行版的 WSL Bash** 以实际运行 Desktop 的 WSL 用户操作。将示例路径换成本机绝对路径。Git 项目使用仓库根作为 `project_root`。新装可用默认的 Linux 运行时根，升级应把 `CODEX_RUNTIME_ROOT` 设为已有安装清单所在运行时根。保持后续管理命令使用这个已导出的变量，管理脚本依赖它定位数据。

```bash
package_root='/path/to/selected-package'
project_root='/path/to/workspace'
export CODEX_RUNTIME_ROOT="${CODEX_RUNTIME_ROOT:-$HOME/.codex-runtime}"
router_runtime_root="$CODEX_RUNTIME_ROOT"

test -d "$package_root" && test -d "$project_root"
command -v bash sh python3 git wslpath powershell.exe
python3 -c 'import tomllib'
bash -lc 'shopt -q login_shell'
powershell.exe -NoProfile -NonInteractive -Command '[Environment]::GetFolderPath("UserProfile")' </dev/null
```

路径与命令检查应成功，最后一条应返回本机 Windows 用户目录。Python 需要 3.11 或以上。运行时根应位于目标 WSL 用户可以读写的 Linux 文件系统。Bash 登录文件按 `.bash_profile`、`.bash_login`、`.profile` 的顺序选择，均没有时使用 `.profile`。入口管理器要求该文件是常规文件。检查登录文件能正常执行到管理区块，已有自定义逻辑提前退出时先处理该入口。

### 2.2 CLI、认证和工程执行许可

公版在新启动时重新发现本地安装，托管版跟随 App 管理入口。安装后完整重开 Desktop，再核对控制面和工程实际版本。公版在托管 current 与已安装的 npm 稳定包之间按版本选择，缺少有效现代候选时再查遗留目录和 PATH。WSL 启动预检与 `app-wsl` 要求可用的托管入口，current 缺席时兼容遗留布局。切换前验证托管启动预检、公版模型列表，并按 §1.2 验证实际承担工程请求的 CLI 能首发和续聊。必需来源验证失败时保留原部署，先修复对应安装。见[运行契约的 CLI 来源](reference/runtime-contract.md#3-cli-来源与项目策略)。

可手工检查已信任的候选。第一条应显示 ELF 魔数 `7f 45 4c 46`，第二条应成功退出并给出版本。工程确需自带 CLI 时，审查并明确授权后，对 `"$project_root/codex"` 执行同样检查。工程钩子获授权前，检查其 `check`、`prepare --no-update` 和 `print-env` 是否符合[钩子契约](reference/runtime-contract.md#工程钩子)。

```bash
public_codex='/path/to/trusted-linux-codex'
test -x "$public_codex" && od -An -tx1 -N4 -- "$public_codex"
"$public_codex" --version </dev/null
```

Windows App 登录与 WSL 上游认证分别检查。使用 WSL 用户的已有凭证时，在 WSL 检查 `$HOME/.codex/auth.json` 是否已由受信 CLI 建立，或者目标环境是否已有适用的认证方式。需要查看登录状态时可用 `"$public_codex" login status`。Profile 首次启动会尝试链接现有认证，已有普通文件保留原状。在[启用后](#45-核对共享配置并启用入口)确认实际 Profile 的链接和认证可用性。

## 3. 启动链与目录结构

### 3.1 启动和路由顺序

```text
Windows App → Windows 原生预检 → WSL Bash 登录钩子 → wrapper
  WSL app-server --print-startup-config → App 管理的真实 WSL CLI → 原样回传
  WSL 普通 app-server → Router
    initialize、无项目上下文的宿主请求 → desktop-control → 公版 CLI
    已知 threadId → 线程原归属的 Profile
    新聊有工作目录 → 匹配登记根 → 工程 Profile，保留原 cwd
                  → 无匹配 → desktop-control，保留原 cwd
```

1. **Windows 与 WSL 各自完成预检。** Windows App 先运行原生 CLI，进入 WSL 后，登录钩子只接管符合 Desktop 启动签名的 `exec codex … app-server`。wrapper 接到 WSL 的 `--print-startup-config` 时交由真实 App WSL CLI 输出。这个分支在 Router 加载会话映射前完成。
2. **普通 RPC 启动先接好 control。** 第一轮 `initialize` 直接送到 control 的公版 CLI。Router 缓存握手，在新建项目上游或重启既有上游时重放。这样项目选择、版本切换与历史查询都不会改变 Desktop 首次握手的目的地。
3. **启动探测与 RPC 输入隔离。** PowerShell 等辅助进程一旦继承 stdin，就可能读走 Desktop 的请求，造成坏帧或认证超时。Router 给辅助探测空输入、给上游独立管道。预检透传保留原 stdio。只跳过已完整读完且边界明确的坏帧。
4. **先续原线程，再按目录选新线程的库。** 已知 `threadId` 优先回原库。没有已知归属时才根据请求目录、Git 根或登记祖先查找工作区。大小写等价用于识别，同一请求的执行 cwd 原样传给上游。查询历史只查已有库，不为目录分配专库。单源走原生分页，跨源走聚合。

遇到启动、新聊或续聊异常时，按现场表现找到出错的分支和对应的恢复办法。 [当前路由分流的陷阱与绕行办法](reference/runtime-contract.md#当前路由分流的陷阱与绕行办法)

### 3.2 部署包与本机运行时

```text
<package-root>/
├── Plan_Codex_App_WSL_Multi_Runtime_Router.md
├── reference/runtime-contract.md
├── scripts/
│   ├── manage/
│   │   ├── install-runtime.sh                          预演与安装
│   │   ├── enable-desktop-router.sh / disable-desktop-router.sh
│   │   ├── desktop_router_login.py                     登录文件的管理模块
│   │   ├── desktop-router-status.sh / project-policy.sh
│   │   ├── migrate-shared-config.sh / restore-runtime.sh
│   │   └── desktop-router-windows.ps1 / desktop_router_bridge.py
│   ├── runtime/
│   │   ├── codex-desktop-wrapper.sh / codex-desktop-router.py
│   │   ├── codex-desktop-wsl-login.sh / ensure-profile.sh
│   │   └── codex-desktop-wsl-bridge
│   └── windows/                                        桥接源码与构建脚本
├── templates/                                          工程钩子、策略样例、运行时说明
└── tests/                                              包验证、入口验证与单元测试
```

本目录包含部署指南、运行契约、脚本、模板和测试。内部调查、现场配置和原始日志在部署包外保存。桥接源码随包验证入口保留，当前部署使用 `--wsl-login`。安装器预演生成实际目标列表，[运行契约](reference/runtime-contract.md#5-安装状态与恢复)列出这 12 个目标。

```text
<runtime-root>/
├── <安装清单中的 12 个文件>
├── router-state/
│   ├── runtime-manifest.json                           安装文件、哈希、模式、版本
│   ├── wsl-login-entry.json                            Bash 登录区块状态
│   ├── project-policy.json                             已登记根、来源、执行与历史策略
│   ├── profile-map.json / thread-map.json               工程与线程的归属
│   └── router.log                                      Router 日志
├── shared/                                             config.toml 与已有认证、Skills 的链接
├── desktop-control/
│   ├── home/                                           CODEX_HOME 与会话
│   ├── sqlite/                                         CODEX_SQLITE_HOME
│   └── router/app-server.stderr.log
├── desktop-project-<profile>/                          与 control 同样的目录布局
└── backups/                                            本机安装或配置迁移生成的恢复点
```

部署示例使用通用占位符。实际目录、账户路径、线程 ID、含这些值的清单和原始日志留在本机。对外分享时只提取脱敏的检查结果。

## 4. 部署步骤

以下命令均在目标 WSL Bash 执行，Windows App 操作另行标明。

### 4.1 检查已选部署包

```bash
cd "$package_root"
test -r scripts/manage/install-runtime.sh &&
  test -r scripts/manage/desktop_router_login.py &&
  test -r scripts/runtime/codex-desktop-wsl-login.sh &&
  test -r templates/runtime-readme.txt
```

其余安装目标由 §4.3 预演逐项检查，缺文件或阶段校验失败时，先取得这份包对应的完整文件。安装器将目标权限设为清单中的权限。维护包或排查兼容问题时，可用现有包验证入口。策略测试直接执行源包的 `project-policy.sh`，在需要时给该文件补用户执行位。

```bash
test -x scripts/manage/project-policy.sh || chmod u+x scripts/manage/project-policy.sh
bash tests/validate-package.sh --deployment-ready --wsl-login
```

包验证在临时目录执行。成功时退出码为 0，并打印 `package_validation=passed`、`deployment_ready=yes`。

### 4.2 确认新装或升级的起点

- **新装。** 使用空的运行时根或尚不存在的目标目录。确认选中的 WSL 用户没有启用指向其他运行时根的 Router 登录区块。新装先预演、安装，再登记工作区和启用入口。
- **升级。** 复用原运行时根。先读取原安装清单、状态、共享配置和工作区策略，确认当前的入口、版本及故障状态。原入口是其他模式或状态报告未完成的事务时，先根据实际入口完成恢复，之后再执行本指南。已有策略留给 §4.4 按需处理。

```bash
"$router_runtime_root/desktop-router-status.sh" --strict
"$router_runtime_root/migrate-shared-config.sh" --check
"$router_runtime_root/project-policy.sh" show --project-root "$project_root"
```

升级先核对 `transaction_status=clean`、`manifest_status=ok` 与原清单的 `entryMode`、`releaseId` 和 `backupDir`。共享配置检查失败时读具体 `error=`，按 §4.5 判断是否迁移。按[故障定位](#61-按链路定位失败)检查入口、清单或权限错误。状态脚本的检查结果可以脱敏记录供本次核对。

### 4.3 退出 Desktop、预演和安装

在 **Windows** 完全退出 Codex Desktop，再回到**已选部署包根目录**。对同一包路径和运行时根预演及安装。

```bash
sh scripts/manage/install-runtime.sh --runtime-root "$router_runtime_root" --wsl-login --dry-run
```

预演应打印目标 `runtime_root`、`release_id`、12 条 `dry_run_target=… status=…` 和 `install_result=dry-run`。`replace` 表示需要落盘，`unchanged` 表示该文件内容匹配。预演 ID 标识所选包，升级时可与原安装 ID 不同。复现同一安装时再对照原 ID。核对目标和预期一致后执行安装。

```bash
sh scripts/manage/install-runtime.sh --runtime-root "$router_runtime_root" --wsl-login
```

确认 `install_result=installed` 或 `install_result=unchanged`，并核对正式输出和落盘清单的 `release_id` 与预演相同。安装发生替换时，记下本次输出的 `backup_dir`，它记录被替换前的程序和清单。首次安装也会记录安装前缺失的目标；未变时输出 `backup_dir=none`。失败时保留报错，核对安装器的恢复结果和原清单后再重试。

### 4.4 核对登记与工程策略

```bash
policy_tool="$router_runtime_root/project-policy.sh"
"$policy_tool" show --project-root "$project_root"
```

`registeredProjectRoots` 已包含目标根时保留登记，未包含并且该工程需要专库时执行下面的登记命令，预期 `workspace_registered=true`。仅登记即可采用现有默认策略。已有 `projects` 与 `globalCodexMode` 按实际需求保留。

```bash
"$policy_tool" register-workspace --project-root "$project_root"
```

只有实际需要设置策略时才执行 `set`。示例中的历史显示许可是可选值，既有项目按 `show` 输出保留原值，钩子确有需要且已审查时才使用 `--env-hook allow`。

工程没有 `./codex`，且需要设置为公版回退和禁用工程钩子时，可以设置 `legacy`。

```bash
"$policy_tool" set --project-root "$project_root" \
  --local-codex deny --env-hook deny --global-list enable --codex-mode legacy
```

工程有已审查、已授权的 `./codex`，希望用工程版且允许文件缺失时回退公版，使用以下常规配置。示例假定没有环境钩子且允许全局历史。已有钩子或不同历史设置的工程先按 `show` 结果调整对应参数。

```bash
"$policy_tool" set --project-root "$project_root" \
  --local-codex allow --env-hook deny --global-list enable --codex-mode legacy
```

若工程要求固定工程版，缺失时必须停止，才使用 `project-local`。

```bash
"$policy_tool" set --project-root "$project_root" \
  --local-codex allow --env-hook deny --global-list enable --codex-mode project-local
```

`set` 同时写入许可、来源模式和历史策略，执行后用 `show` 核对。如果只需切换既有 CLI 来源，可按[运行契约](reference/runtime-contract.md#3-cli-来源与项目策略)使用 `switch-codex` 或 `switch-global`，核对应用结果后再进行后续工作。

若已有授权和历史设置正确，只需把单个工程从显式托管切回项目优先，先确认全局为 `project-policy`，再执行以下命令。若全局覆盖仍生效，工程设置只会保留为将来恢复时的选择。

```bash
"$policy_tool" switch-codex --project-root "$project_root" --mode legacy
"$policy_tool" show --project-root "$project_root"
```

模式切换会预检候选，可能执行已授权的环境钩子。忙碌工程可暂时显示 `pending`，等请求完成后核对 `switch_status` 和生效版本。单独改变执行许可、替换工程文件或安装新版后完整重开 Desktop，确保新进程使用新环境。

### 4.5 核对共享配置并启用入口

升级时，如 §4.2 的 `--check` 已通过，保留现有共享配置。如果输出指出私有 Profile 配置或共享配置布局需要迁移，先在 Desktop 已退出时审阅现有配置和差异，再用以下命令迁移。默认候选来源为 `desktop-control`，对已有来源差异按[运行契约](reference/runtime-contract.md#profile-存储与共享配置)选择。

```bash
"$router_runtime_root/migrate-shared-config.sh" --apply
"$router_runtime_root/migrate-shared-config.sh" --check
```

迁移成功后应见 `migration_result=migrated` 或 `migration_result=unchanged`，再确认 `shared_config_status=ok`。如果产生迁移备份，记下对应 `backup_dir`，供配置还原使用。

当 Desktop 完全退出，且安装目标与配置检查结果符合预期时启用入口。已经启用且指向同一运行时根的升级可保留当前入口。启用命令应返回 `entry_status=enabled`。

```bash
"$router_runtime_root/enable-desktop-router.sh"
```

从 Windows 正常打开 App 并连接目标 WSL。首次 Profile 初始化发生在 Router 为 control 或项目启动上游时。新装在此时检查配置，如果还没有任何 Profile 或共享配置，先核对 App 是否已经连到该 Router。

```bash
"$router_runtime_root/migrate-shared-config.sh" --check
readlink -f "$router_runtime_root/desktop-control/home/config.toml"
```

共享配置应为 `shared_config_status=ok`，路径解析到运行时的 `shared/config.toml`。使用已有 `$HOME/.codex/auth.json` 的环境，可用 `readlink -f` 与 `test -r` 在本机核对 `shared/auth.json` 和 `desktop-control/home/auth.json`，项目首发后对其 Profile 做同样检查。选用其他认证方式或已有私有认证时，以目标上游的实际认证状态和第 5 节的工作结果为准。不要输出凭证文件内容。

## 5. 验收正常用法

1. 从 App 完全退出后按正常方式重开，连接目标 WSL。在 WSL 执行 `"$router_runtime_root/desktop-router-status.sh" --strict --probe-cli`，核对 `transaction_status=clean`、`manifest_status=ok`、`entry_mode=wsl-login`、`entry_status=enabled`、`shared_config_status=ok`，以及本次进程。对照 `router-state/router.log` 的 `router start entry=wsl-login` 和上游启动记录，确认来自本次启动。对照 `control_cli_status`、`cli_probe_status` 和 `/proc/<PID>/exe`。若 `selection_changed=true`，核对安装变化与启动环境后完整重开。
2. 在同一 App 窗口打开已登记项目的**新聊天**，确认模型可用，发送一条消息并收到首轮回复。核对 `profile-map.json` 中的项目归属、`codexSource`、`codexPath`、`codexVersion`、`codexChannel`，以及 `thread-map.json` 的新线程归属。
3. 从项目历史重开该聊天并发送第二条消息。第二条消息收到回复且回到同一 `threadId` 和同一 Profile 时通过。仅模型就绪、已能读历史或 Router 进程存在时，首发尚未验证。
4. 需要抽查目录规则时，核对同一物理目录的两种写法共用原 Profile，并抽查未登记目录走 control 且 `profile-map.json` 不新增项目专库。App 已统一目录写法时，用现有 Router 用例检查别名与分配规则。

**读状态时先区分上次选择和下次候选。** `control_cli_status` 和 `project_codex_status` 来自映射记录，`cli_probe_status` 的 public 和 managed 来自本次本地探测。公版回退的角色为 `public-fallback`，工程版为 `project-local`，托管版为 `app-wsl`。工程专版显示 `selection_changed=n/a`，旧记录缺字段或探测失败可能显示 `unknown`。状态工具只列出有策略条目的工程，仅登记的工程另查启动日志和映射。相同版本也要核对真实路径。若工程仅更换 CLI，核对原 Profile、`home/`、`sqlite/` 和原线程归属均一致。

分别报告清单、入口、严格权限检查和聊天结果。严格模式在有 `error=` 时返回 1，只有 `warning=` 时可以返回 0。按实际输出处理权限问题。不要对整个运行时递归修改模式，Profile 中的可执行插件需要正确的用户执行位。

## 6. 排查与恢复

### 6.1 按链路定位失败

先读状态，再按同一次启动的时间查看 `router-state/router.log`，随后定位对应 Profile 的 `router/app-server.stderr.log`。目录与历史问题再查 `profile-map.json` 和 `thread-map.json`。避免手改映射来排查问题。

**模型列表缺项时**，固定身份、提供商、版本和初始化参数，分别检查直连上游与 Router 的 `model/list` 全部分页及隐藏标志。直连缺项查上游版本、登录与服务端目录。仅路由缺项查请求归属、游标和错误。路由已返回而界面缺项时查选择器是否重新请求、读完分页及更新缓存。可以选择却无法首发时核对工程 CLI、实际模型与重定向。各 Profile 保留独立缓存。诊断开关与版本规则见[运行契约](reference/runtime-contract.md#3-cli-来源与项目策略)。

入口、控制面、工程新聊和历史续聊的具体判断与绕行见[路由排查表](reference/runtime-contract.md#当前路由分流的陷阱与绕行办法)。

| 观察 | 核对与处置 |
| --- | --- |
| Windows 预检失败或没有连接 WSL | 核对 Windows App、发行版和两级 `CODEX_CLI_PATH`。先恢复原生 CLI 的启动路径。 |
| `manifest_status` 缺失或不匹配 | 核对实际运行时根、12 个目标的哈希与模式。以本次预演、正式清单和已启动进程为依据，确认正确后重装所选包或执行程序恢复。 |
| `transaction_status=recovery_required` | 核对报错与现有入口／安装事务，先完成对应的恢复。 |
| `entry_status` 未启用或检查失败，本次日志没有 `entry=wsl-login` | 核对登录文件的管理区块与 `wsl-login-entry.json`、App 发出的 Bash 启动命令和真实 Router 进程。 |
| Router 已启动，模型未就绪、认证超时或首发无回复 | 看 control 的版本与握手、Router 同一时间段的坏帧或转发错误、对应上游 stderr 和认证。尤其检查辅助探测有没有读走 RPC 输入，或项目策略是否拒绝本地 CLI／钩子。 |
| 工程走错 Profile 或使用了意外的 CLI | 用 `show` 核对登记根及策略，核对物理目录、`global_codex_status`、`project_codex_status` 和 Profile 的实际来源及修订。已有线程先按 ID 查归属。 |
| 历史可读但续聊失败 | 核对 App 使用的 `threadId`、`thread-map.json` 的归属、对应 Profile 的 `home/`、`sqlite/` 和 stderr。 |
| 严格检查报告权限错误 | 逐条核对路径、所有者和用途，区分程序、私有状态和需要执行的插件。修复对应项后重跑严格检查。 |

### 6.2 恢复本次切换前的程序

在 Windows 完全退出 Desktop。将 `backup_dir` 设为该次正式安装输出的本机路径。核对它属于当前运行时根，在 `backup-manifest.json` 中查看 `absentTargets` 和先前的安装清单。回滚新升级时，先前清单应是要恢复的那套程序。运行预演确认校验成功。

```bash
backup_dir='/path/to/runtime/backups/selected-install'
"$router_runtime_root/restore-runtime.sh" --backup-dir "$backup_dir" --dry-run
```

核对 `runtime_root`、`backup_dir`、`restore_targets` 与 `restore_result=dry-run`。若确认需要恢复，先禁用 WSL 登录入口，确认返回 `entry_status=disabled`，随后再运行恢复，会返回 `restore_result=restored`。

```bash
"$router_runtime_root/disable-desktop-router.sh" &&
  "$router_runtime_root/restore-runtime.sh" --backup-dir "$backup_dir"
```

恢复后若有前一套可用的 `wsl-login` 程序，核对恢复清单的版本与哈希，再重新启用并按第 5 节复验。首次安装没有前一套程序时，保持登录入口禁用并从 Windows 正常打开 App，使用官方入口。若安装返回 `backup_dir=none`，本次没有程序切换。此时如需切回官方入口，按下节操作。程序恢复保留 Profile、聊天、SQLite、项目策略、认证和归属映射。

### 6.3 单独撤销入口或还原配置

- **撤销入口。** 在 Desktop 完全退出后执行 `"$router_runtime_root/disable-desktop-router.sh"`，确认 `entry_status=disabled`，再正常打开 Windows App 验证官方入口。现有运行时与数据留在本机。
- **还原共享配置。** 在 Desktop 完全退出后，把 `config_backup_dir` 设为本次配置迁移生成的路径。执行 `"$router_runtime_root/migrate-shared-config.sh" --rollback "$config_backup_dir"`，预期 `migration_result=rolled-back`。再用 `--check` 核对布局。若恢复了原私有配置，检查可能再次指出迁移前的问题，需先处理才能用 Router 启动。
