# WSL Router 运行契约

本文对应[主部署指南](../Plan_Codex_App_WSL_Multi_Runtime_Router.md)的 `wsl-login` 模式。修改入口、路由或存储前，先明确会影响哪条契约，再对照相应的实现与回归用例。修改入口、预检、握手或输入处理后，按[正常验收](../Plan_Codex_App_WSL_Multi_Runtime_Router.md#5-验收正常用法)完整退出 Desktop、重开、验证新聊首发及历史中同一线程续聊。

## 1. 从 Windows 启动到 Router 握手

| 触发点 | 接收者与结果 | 需要保留的行为 |
| --- | --- | --- |
| Windows App 自身预检 | 随 App 打包的原生 Windows CLI | 用户级和系统级 `CODEX_CLI_PATH` 保持为空。将 Linux wrapper 设成 Windows 启动覆盖曾导致 Windows 无法启动该文件，失败点尚未进入 WSL Router。 |
| App 发起 WSL Bash 登录命令 | 登录文件中的管理区块加载 `codex-desktop-wsl-login.sh` | 钩子根据 `BASH_EXECUTION_STRING` 中的 Desktop PATH 初始化及最终 `exec` 形态识别这一启动。只接管签名匹配的 `exec codex … app-server`，设置本套安装的运行时根与 `CODEX_ROUTER_DESKTOP_ENTRY=wsl-login`，把参数交给 wrapper。其他 Bash 命令继续使用内建 `exec`。 |
| WSL `app-server --print-startup-config` | wrapper 进入 Router 的 `main`，`run_startup_config_mode` 选择 App 管理的真实 WSL CLI | 在加载映射和会话循环之前处理。通过 `os.execve` 保留参数、工作目录、stdin、stdout、stderr 和 CLI 的退出结果。查找或启动失败返回非零，由 stderr 和 Router 日志定位。 |
| 普通 WSL `app-server` 的初始握手 | Router 的 `forward_client_message`，首次 `initialize` 直达 `desktop-control` 的公版上游 | 宿主控制面的 CLI 来源固定走 `resolve_public_codex`。缓存 Desktop 的 `initialize` 请求和后续 `initialized` 通知，不因工作目录、全局来源或历史查询改选首次上游。 |
| 新建项目上游，或既有上游进程重启 | `Upstream.start` 调 `initialize_if_needed` | 用独立的内部请求 ID 重放已缓存的 `initialize`，等成功响应后发送已缓存的 `initialized`。缺失握手、超时或上游拒绝时报告错误，不能把未初始化的进程当成可用上游继续发项目请求。 |

保留旧 wrapper 的调用分流。显式调用 wrapper 运行普通 CLI 子命令时，由 `--cli-cwd` 按当前目录解析 CLI，再交给该 CLI 直接运行。它使用调用者的 stdio。登录钩子只在表中的 Desktop 启动路径接入。

对应 [登录管理器](../scripts/manage/desktop_router_login.py)、[Bash 登录钩子](../scripts/runtime/codex-desktop-wsl-login.sh)、[wrapper](../scripts/runtime/codex-desktop-wrapper.sh) 和 [Router](../scripts/runtime/codex-desktop-router.py)。现有[登录入口检查](../tests/check-wsl-login.py)与[启动配置测试](../tests/test_startup_config.py)覆盖接入、预检透传和撤销。[握手及控制面用例](../tests/test_router_helpers.py)包括 `test_control_replays_initialize_only_after_its_first_generation`、`test_each_upstream_generation_replays_initialize` 和 `test_auth_status_routes_to_control_after_global_history`。

### 协议输入归属

普通 Router 会话的 stdin 由 `read_message` 独占。PowerShell 用户目录查询、CLI 的 `--version` 探测、`wslpath`、Git 查询、项目钩子和 Profile 初始化一律将子进程 stdin 指向 `subprocess.DEVNULL`。每个上游 App Server 有自己的 stdin／stdout 管道，stderr 记到对应 Profile 的 `router/app-server.stderr.log`。Windows／WSL 预检与显式 CLI 的直接运行仍按各自命令透传 stdio。

`read_message` 同时接收 JSON Lines 和 Content-Length。仅在完整消费且边界已知的无效帧上抛出可跳过的 `InvalidFrame`。头部边界无法确定、正文截断等读失败应终止这次连接。不能假设已丢失的输入可通过跳帧恢复。

[Router 用例](../tests/test_router_helpers.py)中的 `test_windows_profile_probe_never_inherits_the_rpc_stream` 检查探测 stdin。[启动配置测试](../tests/test_startup_config.py)中的 `test_invalid_complete_input_does_not_interrupt_the_next_request` 验证一个完整坏帧之后仍能转发下一个请求。

### 当前路由分流的陷阱与绕行办法

新聊天一直加载时，先从本次 App 冷启动的日志找最先失败的一步。若 App 还没发送 `thread/start`，先查入口、预检和 control。Router 已收到新聊请求时，再查目录、策略和工程上游。

| 现场表现 | 容易踩到的坑 | 怎么绕开或恢复 |
| --- | --- | --- |
| App 未连上 WSL，或本次没有 `router start entry=wsl-login` | Windows 用覆盖变量直接启动 Linux wrapper，或者 App 更新后启动命令与 Bash 钩子的签名不符。 | 核对 Windows 用户级和系统级 `CODEX_CLI_PATH` 均为空。确认目标 WSL 的登录区块已接入实际启动命令。签名变动时，按真实 Desktop 命令更新匹配范围，保留普通 Bash 调用。临时恢复可先退出 App，撤销 Router 登录入口，用官方 WSL 入口打开。 |
| WSL 已接入，`startup config passthrough failed`，会话仍未开始 | 启动配置请求被送进项目选库，或 App 管理的 WSL CLI 缺失。能在 PATH 找到普通 `codex` 并不保证这条预检可用。 | 先用官方 WSL 入口完成连接，确认 App 管理的 WSL CLI 可执行。Router 的 `--print-startup-config` 分支直接交给它，保留原参数、工作目录和 stdio。 |
| Router 已启动，模型或认证卡住，尚未发出新聊请求 | 宿主握手依赖工程 CLI，或者辅助进程读了 Router 的 stdin。普通 App Server 存活也可能尚未完成握手。 | 查 `desktop-control` 的实际 CLI 来源、上游 stderr 和认证状态，有 `stdin skipped invalid frame` 或 `stdin read error` 时再核对探测进程的 stdin。首个 `initialize` 走公版 control，辅助探测和初始化子进程读空输入，上游使用独立管道。遇到已截断的协议连接，修正输入归属后完整重开 App。 |
| 只是某个工程首发失败，或新聊落到 control／另一个 Profile | 工程未登记、登记了 Git 子目录，或 Windows／WSL 路径看起来相近却指向不同目录。工程本地 CLI 或钩子无授权也会阻止上游启动。 | 用 `project-policy.sh show` 和 `git -C "$project_root" rev-parse --show-toplevel` 核对登记对象。换成 WSL 路径后，可用 `test PATH_A -ef PATH_B` 核对两种写法是否为同一目录。需要专库时登记实际根，按工程需求核对执行授权及 CLI 来源。目录兼容只用于选库，上游继续收到真实的原始 `cwd`。 |
| 历史能看到，点进去无法继续，或只有全局列表加载失败 | 续聊容易被按当前目录重新选库。全局列表聚合也可能因某一个来源超时而整页失败。 | 续聊用 `thread-map.json` 找原 Profile，再检查其存储、CLI 和 stderr。保留原线程映射。全局列表失败时先用可确定单一来源的项目范围查看原生历史，再按日志处理出错来源。 |

从官方入口临时恢复使用时，Router 专库仍留在本机。重新启用 Router 后，通过完整重开、新聊首轮收到回复、从历史进入同一线程并续聊来确认恢复。 [撤销入口与恢复](../Plan_Codex_App_WSL_Multi_Runtime_Router.md#63-单独撤销入口或还原配置) · [正常用法验收](../Plan_Codex_App_WSL_Multi_Runtime_Router.md#5-验收正常用法)

## 2. 普通请求如何选择运行库

`route_for_message` 在控制面握手之后按下述顺序处理普通请求。`thread/list` 有独立的只读选库规则，见[第 4 节](#4-历史查询与分页)。

1. **已有线程归属优先。** 请求带已映射的 `threadId` 时，使用 `thread-map.json` 中的原 Profile。即使当前工作目录不同、项目更改了策略或已取消登记，归属仍保持。已映射的项目 Profile 缺根映射或缺实际存储时报告错误，避免把请求送进其他库。
2. **没有已知归属时看工作目录。** 先读有值的 `cwd`，再读只有一个目录的 `cwds`。经过 Windows／WSL 路径转换和归一后，Git 工作区查 Git 根是否登记；没有可取得的 Git 根时，从当前目录向上取最近的已登记祖先。如果找到了 Git 根但根没有登记，走 control。
3. **只为已登记根分配。** `registeredProjectRoots` 是入口条件。只有匹配时 `allocate_profile_for_project_root` 才进入状态锁，读取最新映射并复用或分配专库。比对大小写别名时，`same_project_root` 结合真实路径与文件系统身份校验。大小写敏感文件系统中两个真实目录仍各自独立。无目录、目录不可归属或未登记时走 `desktop-control`。
4. **保留请求语义并记账。** 路径识别只决定选哪个上游。业务请求的 `cwd`、工作目录列表与其他参数按原消息转发。收到线程回包、通知或可归属的历史条目时，按消息来源记录 ID，不能凭当前窗口中的目录改写已有线程的位置。历史列表补记时保留已有映射。

[Router 用例](../tests/test_router_helpers.py)中的 `test_registered_subdirectory_starts_and_continues_in_project` 覆盖子目录新聊和同线程续聊，`test_registered_workspace_reuses_profile_for_windows_path_spellings` 覆盖路径等价复用和未登记回 control，另有跨进程分配和历史只读查找用例。

## 3. CLI 来源与项目策略

### 公版查找、WSL 预检与项目来源

公版在新启动时重新发现本地安装，托管版跟随 App 管理入口。安装后完整重开 Desktop，再核对控制面和工程实际版本。Router 不下载新版。存活上游继续服务，正常启动、重启和实际策略重选时重新解析。忙碌项目沿用原有延期逻辑。

1. `resolve_public_codex` 为 control（`public-control`）和工程回退（`public-fallback`）比较 `$HOME/.local/share/codex/desktop-cli/public/current/codex` 与 `$HOME/.codex/bin/wsl/npm-X.Y.Z/bin/codex`。手工包只接受目录版本与探测结果一致的正式版。按数字比较主、次、修订号，同核心时正式版优先，同版本选托管。构建标识不参与排序。较高核心的托管预览版也可以胜出。
2. `resolve_app_wsl_codex` 服务桥接版本探测、WSL 启动配置、托管策略预检和工程托管选择。current 存在但断链、越界或探测失败时明确报错。仅在 current 缺席时兼容旧布局，排除手工包和 PATH。普通终端仍按自身 PATH 选择。
3. 公版没有有效现代候选时，按 WSL 用户的 `.codex/bin/wsl`、Windows 用户的 `.codex/bin/wsl`、PATH 顺序回退。Windows 根由 USERPROFILE 或 PowerShell 定位。遗留根内按修改时间降序、路径升序探测；排除托管目录、npm 子树及其别名。遗留目录仅表示位置，部署前核对来源。探测要求可执行 Linux ELF 和成功的 `--version`。现代入口探测期间若路径或文件指纹变化，重试一次。
4. 回退手工安装时先将较新包移到扫描根外保留备份，复探选择。恢复 Router 程序不会恢复独立的 CLI 安装。

无工程上下文的 `model/list` 走 control，模型提供商、隐藏项、分页游标和错误原样转发。查询是否联网由上游决定。需要排查时在 Router 启动环境设置 `CODEX_ROUTER_MODEL_DIAGNOSTICS=1` 并重开，检查本机 Router 日志中的来源类别、总数、可见、隐藏、未知及后续页标志，或错误类别。未知项包括缺少布尔型 hidden 的条目。排查后撤销变量并重开。工程执行由相应上游负责，单独核对实际模型和首发结果。

| 项目有效模式 | 行为 |
| --- | --- |
| `legacy` | 项目没有 `./codex` 时查公版。已有该文件或链接时，检查是否允许执行并探测真实目标。未授权或文件不可用时明确报错。 |
| `project-local` | 要求已授权且探测通过的 `./codex`。缺失、未授权、链接异常或探测失败均报错。 |
| `app-wsl` | 使用探测通过的 App 管理 WSL CLI。该来源不可用时报告失败。 |
| `auto` | 首先查 App 管理 WSL CLI，失败后才检查已授权的工程 CLI。两个来源都不可用时报告原因。 |

### 选版案例与维护边界

全局采用 `project-policy`，工程采用 `legacy` 时，按以下顺序判断。这里的“旧布局”是公版安装位置，`legacy` 是工程策略，两者相互独立。

1. 工程根有可用且已授权的 `./codex`，即使工程版本较低也直接使用。工程自己的更新脚本替换它后，下一次启动重新探测同一路径。Router 不运行项目升级命令。
2. 工程根缺少该文件和链接时，工程使用与 control 相同的公版选择算法，角色记为 `public-fallback`。工程的 Profile、SQLite 和线程仍归该工程。若文件存在但损坏或未获授权，修正文件或许可后再启动。
3. 对同一工程启用全局 `app-wsl`，有效来源改为托管版。恢复 `project-policy` 后重新按已保存的工程模式选择。两次操作都保留原线程和数据目录。切换前应评估所有受影响的工程。

例如，托管版低于手工稳定包时，control 可以选手工包，显式 `app-wsl` 工程仍用托管版。此时应分别验证 WSL 启动预检、control 模型列表和工程首发、续聊。工程所需模型缺项时核对实际响应和重定向，避免根据终端版本或单份缓存推断其余上游的能力。

### 登记、执行许可和来源切换

[策略工具](../scripts/manage/project-policy.sh)的 `register-workspace` 管理能否分配专库，`set` 管理 CLI 模式、`allowLocalCodex`、`allowEnvHook` 和 `listEnabled`。没有项目策略时采用 `legacy`、禁止本地 CLI 和钩子、默认允许加入全局列表。Router 执行许可与 Codex 自身的项目 trust 是独立检查。登记、trust 或允许列历史均不会赋予执行项目程序的权限。

全局模式 `project-policy` 使用项目自己的配置。全局模式 `app-wsl` 统一项目的有效 CLI 来源，项目的执行许可和列表策略继续生效，control 仍使用公版。`listEnabled` 影响无目录筛选的全局历史，不清除 Profile 或线程归属。

按需使用 `switch-codex --project-root PATH --mode MODE` 或 `switch-global --mode MODE`。切换工具将所需模式与修订写入策略，Router 在请求边界通过 `ensure_policy_current` 判断何时应用。有活动工作的上游可保持为等待状态。看状态脚本和 `profile-map.json` 的来源、版本、目标修订、已应用修订和 `switchStatus`，即可区分已提交、已生效和失败。`--wait SECONDS` 用于已有运行流量时等待结果。App 已退出或目标库尚未启动时，按下次请求验证实际来源。

### 工程钩子

项目存在 `codex_env.sh` 或相应链接时，`apply_project_env` 要求 `allowEnvHook` 且目标是常规文件。用工程锁串行执行同一物理根的 `sh <hook> check`、`sh <hook> prepare --no-update` 和 `sh <hook> print-env`。钩子应可重复执行，且 `prepare --no-update` 只进行本地准备。项目程序的升级在 Router 外单独完成。

`print-env` 的非空行仅接受 shell 引号格式的 `export KEY=value`，Router 解析这些赋值。允许的键为 `http_proxy`、`https_proxy`、`all_proxy` 及对应大写键。额外输出、无效或未允许的赋值、超时及非零退出都会阻止此次上游启动。诊断写到目标 Profile 的 stderr 日志。参考[钩子模板](../templates/codex_env.sh.example)、[策略测试](../tests/test_project_policy.py)和 [Router 的来源与钩子测试](../tests/test_router_helpers.py)。

### Profile 存储与共享配置

[ensure-profile.sh](../scripts/runtime/ensure-profile.sh) 建立每个 Profile 的 `home/` 和 `sqlite/`，分别传给上游的 `CODEX_HOME` 与 `CODEX_SQLITE_HOME`。会话、SQLite 和生成的模型缓存留在相应 Profile。初始化默认的 `shared/config.toml` 并链接到各 Profile。已有私有配置文件会阻止该 Profile 启动。共享配置应没有顶层 `sqlite_home`，避免覆盖各 Profile 的 SQLite 路径。

存在 WSL 用户已有的 `$HOME/.codex/auth.json` 或 `$HOME/.codex/skills` 时，初始化脚本先在 `shared/` 下建立链接，再提供给各 Profile。已有普通文件或目录保留并输出提示。Windows App 登录不会建立这一路径下的 WSL 凭证。核对时查看链接与实际认证结果，凭证内容留在本机。

[共享配置迁移器](../scripts/manage/migrate-shared-config.sh)的 `--check` 检查共享配置和 Profile 链接。迁移优先使用选定 Profile 的私有配置，默认 `desktop-control`，其次使用已有共享配置，再其次是找到的首份私有配置。`--apply --source-profile PROFILE` 可指定候选。迁移会检查差异、合并可保留的项目设置并移除顶层 `sqlite_home`。配置冲突应先处理，随后按实际输出核对新布局。相关用例见[共享配置测试](../tests/test_shared_config.py)。

## 4. 历史查询与分页

- **按目录找既有来源。** `history_profiles_for_cwd` 用 Git 根或目录祖先查已有 `profile-map.json`，查不到时使用 control。读历史不会给登记根分配新专库。无目录筛选的全局列表读取 control 和允许加入全局列表的既有项目来源。
- **单源用原生分页。** 单目录且能确定单一来源时，将 `thread/list` 交给对应上游。原生游标续页按该来源处理。保留原生 `nextCursor`、`backwardsCursor`、`readStates`、其他响应字段及错误。WSL 登录模式只对确认等价的历史目录返回值做显示归一，保留子目录，数据库和执行 cwd 按原值处理。
- **多源按当前方式聚合。** 无明确单目录、多源首页或 `r1.` 续页走 `handle_thread_list`。主循环同步处理，各来源页面在总预算内并行填充。时间排序比较各来源当前条目的时间与稳定顺序。按 `section_position` 列出时，各来源保留原来的分组内顺序并按 Profile 合并。聚合游标绑定过滤与排序条件、归当前 Router 进程，结果中的 `backwardsCursor` 为空。上游兼容旧版 `recency_at` 枚举报错时，仅对该来源用 `updated_at` 重试，并补齐排序需要的时间值。
- **聚合失败向 App 返回错误。** 任一来源超时、返回其他错误、列表形态无效或游标重复，整次聚合失败。不能把部分数据当作完整成功或凭空推进游标。

[列表测试](../tests/test_section_position.py)的 `test_alias_first_page_and_native_continuation_keep_native_fields` 覆盖目录等价、单源直通及原生字段。该文件也覆盖分组排序和聚合分页。[Router 测试](../tests/test_router_helpers.py)覆盖只读查找、归属和续聊。

## 5. 安装状态与恢复

[安装器](../scripts/manage/install-runtime.sh)从已选包读取下表中的 12 项内容，通过暂存文件的内容和模式生成本次 `release_id`。预演列出各目标的内容差异，正式安装校验并替换所需文件，原子写出 `router-state/runtime-manifest.json`。目标路径均相对于运行时根。

| 包内源文件 | 安装目标 | 模式 | 用途 |
| --- | --- | --- | --- |
| `scripts/runtime/ensure-profile.sh` | `ensure-profile.sh` | `0700` | 初始化 Profile、SQLite 目录和共享链接 |
| `scripts/runtime/codex-desktop-wrapper.sh` | `codex-desktop-wrapper.sh` | `0700` | 分发 App Server 和显式 CLI 调用 |
| `scripts/runtime/codex-desktop-router.py` | `codex-desktop-router.py` | `0700` | RPC、路由、上游和映射 |
| `scripts/manage/enable-desktop-router.sh` | `enable-desktop-router.sh` | `0700` | 启用入口 |
| `scripts/manage/disable-desktop-router.sh` | `disable-desktop-router.sh` | `0700` | 撤销入口 |
| `scripts/manage/desktop-router-status.sh` | `desktop-router-status.sh` | `0700` | 检查安装、入口、状态与权限 |
| `scripts/manage/project-policy.sh` | `project-policy.sh` | `0700` | 管理工作区登记和策略 |
| `scripts/manage/migrate-shared-config.sh` | `migrate-shared-config.sh` | `0700` | 检查、迁移和还原共享配置 |
| `scripts/manage/restore-runtime.sh` | `restore-runtime.sh` | `0700` | 按本机安装恢复点预演和还原 |
| `templates/runtime-readme.txt` | `readme.txt` | `0600` | 已安装运行时说明 |
| `scripts/runtime/codex-desktop-wsl-login.sh` | `codex-desktop-wsl-login.sh` | `0700` | 识别并接入 Desktop 的 WSL 启动 |
| `scripts/manage/desktop_router_login.py` | `desktop_router_login.py` | `0700` | 管理 Bash 登录区块和入口状态 |

### 状态的写入者和排查用途

| 文件或字段 | 来源和核对方法 |
| --- | --- |
| `runtime-manifest.json` | 由安装器写入，权限 `0600`。`entryMode` 说明程序入口模式，`releaseId` 标识程序版本，`files` 记录每个目标的 SHA-256 与模式，`backupDir` 指向该次替换之前的本机程序恢复点。升级比对本次预演、正式清单和运行进程。 |
| `wsl-login-entry.json` | 由登录管理器写入。实际启用状态由状态与登录文件中的管理区块共同确认，安装清单仅能确认包的入口模式。 |
| `project-policy.json` | 由策略工具写入。Router 读取登记、执行许可、来源、列表及修订。变更用 `project-policy.sh`，并用 `show` 核对。 |
| `profile-map.json` 和 `thread-map.json` | 由 Router 在锁内更新，分别保存项目与 Profile 绑定、来源／切换信息和线程所属 Profile。故障排查用它们对照实际 Profile 和日志。 |
| `shared/config.toml` | 初始化脚本在缺失时建立，迁移器修正已有布局。各 Profile 链接到共享配置。 |
| `router.log` 和各上游 stderr | Router 记录启动、控制面和项目上游、CLI 来源和协议错误。用同一时间窗口与 App 操作关联。 |

[状态脚本](../scripts/manage/desktop-router-status.sh)报告 `manifest_status`、`entry_mode`、`entry_status`、`shared_config_status`、事务状态、运行进程和权限。在成功启动的机器上，严格权限检查仍可能报错。`--strict` 在有错误时退出 1，按 `error=` 定位，保留确有需要的可执行文件权限。清单校验失败时，先确认运行时根，再核对缺失、哈希或模式异常的目标。入口检查失败时另查 Bash 登录区块及 Windows 覆盖值。

`--probe-cli` 比较上次记录与本地候选，`unknown` 表示证据不足，`--strict` 继续检查部署错误。默认只显示记录，显式探测会执行候选的版本命令。查看 `control_cli_status`、`project_codex_status` 的渠道和 `selection_changed`，对照 `cli_probe_status` 中 public、managed 两项。true 表示路径、版本或渠道有差异，false 表示三项一致，n/a 表示工程专版。探测失败看 reason，检查当前 PATH 和安装。探测不运行工程钩子，策略变化另查工程预检。上次选择记录可能早于握手完成，需对照本次进程。

### 本机程序恢复

安装内容发生切换时，安装器会生成本机的 `backup-manifest.json`、原目标和原 manifest。首次安装时 `absentTargets` 记录之前缺失的目标，可能没有原 manifest。`restore-runtime.sh --backup-dir PATH --dry-run` 验证备份属于当前运行时根，在该根的 `backups/` 内，目标集合、模式和文件哈希完整，原 manifest 存在时校验其哈希。实际恢复按记录替换文件、移除原先不存在的目标，并恢复或移除安装清单。

在真机按[恢复步骤](../Plan_Codex_App_WSL_Multi_Runtime_Router.md#62-恢复本次切换前的程序)退出 Desktop、禁用入口再恢复。确认恢复出的程序模式和版本后才重新启用。程序恢复保留 Profile、SQLite、认证、聊天、策略及映射。`migrate-shared-config.sh --rollback` 独立恢复配置文件及链接。

[包验证入口](../tests/validate-package.sh)在临时目录覆盖预演、安装、清单校验、恢复与登录模式。部署时使用选定包的预演结果与本次安装清单核对。
