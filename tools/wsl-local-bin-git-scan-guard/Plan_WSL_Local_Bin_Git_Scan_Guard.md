# WSL Git 高成本扫描门禁：独立部署方案 计划

> 文档定位：本文是 `wsl-local-bin-git-scan-guard` 的持续维护规格。第 1-9 节先保留已经实现的 v1 双入口、安装生命周期和三个精确 bridge mode 作为基线，再以第 4.2、4.3.7、6.10、5.8、8.2、9.9 节定义下一阶段 diff 扩展；这些增量小节在 diff 相关规则上优先于基线描述。本文不硬编码目标机专属路径或机器差异。
>
> 当前交付状态：v1 基线与 diff 扩展已经合并为同一实现包；任务 18-25 的 runtime、management、tests、templates 与验收命令均已落地。第 9.10 节 FT-01 至 FT-09 和任务 26 的 FTR-01 至 FTR-05 已于 2026-08-18 完成。当前源包 31 个 gate、`package_validation=passed` 与 `deployment_ready=yes` 已从隔离环境完整通过；目标 WSL 已完成受管安装、20 样本真实验收、启用和终态 strict/双入口复核，状态为 `runtime-accepted`。
>
> 2026-08-17 功能测试复核说明：本次按当前工作树重新审核了计划、runtime、management、tests 与 Git 状态；审核起点包目录无 Git 改动，全部 Shell/Python 轻量语法检查通过，未执行生产安装、启用或真实仓库验收。现有 validator 能证明主体链路曾整体通过，但若干细分 gate 目前由综合脚本通过后直接汇总打印，尚未与本文宣称的完整 parser、linked-worktree、deny reason 和精确 Windows argv 矩阵逐项绑定。因此 `deployment-ready` 保留为既有整包结果，后续修改后的再次发布结论必须完成第 9.10 节串行功能测试；这属于测试证据待补齐，当前未发现已经证实的严重运行时阻塞。

> 2026-08-18 最终复核说明：FT-01 至 FT-08 已将细分 gate 绑定到实际断言收据，FT-09 随后对最终源包执行完整 validator、最小缺失-policy 失败注入以及 acceptance CLI 非生产边界检查。28 个 gate、`package_validation=passed` 与 `deployment_ready=yes` 均恰好输出一次，失败注入 rc=1 且 ready 标志为 0；`--help`、参数错误和不可用路径 preflight 未改变生产 enabled、Git index 或包工作树。未发现严重功能阻塞，源包恢复为 `deployment-ready`；目标机 `runtime-accepted` 仍须任务 26 的真实仓库与 p95 验收。
>
> 2026-08-18 目标机实施说明：任务 26 已进入实机执行。旧安装 release `sha256:<hash-8>` 缺少 `git-diff-policy.sh` 且原先为 enabled；部署前已先安全禁用，再由当前源包受管替换为 release `sha256:<hash-9>`。安装后 strict status、双 manifest、双 PATH chain、policy owner/mode/hash 均通过，生产 guard 保持 disabled，当前状态为 `runtime-installed`。真实主工作树、双入口、拒绝、sentinel、p95 与最终启用仍按第 9.9.2 节继续验收，未完成前不声明 `runtime-accepted`。

> 2026-08-18 任务 26 包级补齐说明：目标机反馈暴露的验收证据缺口已在 management/tests 层补齐，没有改动生产 runtime/policy。`accept-runtime.sh` 现在对同一首样本执行双入口、检查 5 类 diff 拒绝与双 backend 零 spawn、按 main 7/linked 4 mode 分流，并实比 enabled/config/repo config/index 前后指纹；strict preflight 明细和 cleanup 合同也已纳入 validator。最终 `tests/validate-package.sh --deployment-ready` rc0，31 个 gate、`package_validation=passed` 与 `deployment_ready=yes` 均通过。

> 2026-08-18 目标机最终收据：最终 runtime/management 内容受管安装后保持 disabled，在 `/mnt/c/example/project-b` 以 `--samples 20 --p95-ms 2000` 完成真实验收；7 个 mode 的 nearest-rank p95 分别为 534、669、232、552、544、133、518 ms。direct Windows Git 与双入口 bytes/rc 一致，5 类拒绝的双 backend spawn 增量为 0，Linux sentinel 为 0，enabled/config/repo config/index 前后不变且 cleanup 通过。随后 `enable-guard.sh` 成功，strict status 的 policy、双 PATH chain、runtime 均为 ok，system/user 实际 diff 输出 hash 一致。10 样本小样本口径曾把单个 2360/2439 ms 调度尖峰当成最大值 p95；两入口追踪未发现 user-entry 专属慢路径，因此完成证据固定改用至少 20 样本且仍保持 2000 ms 门槛，不以抬高阈值规避问题。

## 1. 需求校正与关键假设

- 任务类型：工具开发与部署
- Document Status：Final Snapshot
- Design Readiness：Ready
- 文档输出位置：`issues/wsl-local-bin-git-scan-guard/Plan_WSL_Local_Bin_Git_Scan_Guard.md`

### 1.1 问题定义

- 任务类型：WSL 本地开发环境的资源保护与 Git 入口治理。
- 目标行为：普通程序执行 `git ...` 时，profile-aware 环境优先命中 `~/.git-hook/bin/git`，标准 PATH 环境命中 `/usr/local/bin/git`；两个薄入口最终进入同一个 root-owned guard。
- guard 在启动任一 Git backend 前，只根据原始 argv、有效 cwd、少量 Git 语义环境变量、stdout TTY 状态和定点文件系统标记完成分类。
- Windows 挂载盘上，v1 已有三个精确只读形状继续转交 Git for Windows；diff 扩展完成后，第 6.10 节定义的常见安全 diff 形状也转交 Git for Windows。危险、未知、歧义或无法安全转换的高成本扫描必须 fail-closed，不得回落到 Linux Git；其他明确允许的非保护族请求才可转交固定 Linux Git。
- “阻止”固定表示：不启动 Linux Git 或 Windows Git，stdout 为空，stderr 只有一行稳定英文错误，退出码为 128。不得伪造空结果后返回成功。

### 1.2 关键校正

- 这是参数和位置门禁，不是调用者身份门禁。脚本无法可靠区分智能体、桌面应用后台任务、IDE、扩展或人工 shell。
- 父进程、进程名、调用方专用环境变量、应用请求类型和日志标签可以用于事后定位新调用形状，但不能参与生产放行。
- `/usr/local/bin/git` 与 `~/.git-hook/bin/git` 是两个覆盖面不同的入口，不是两份规则实现；所有 Git 语义只能存在于同一个 root-owned runtime，主 guard 与固定 policy library 的内部拆分不能演化成两套路由。
- 用户 profile 可能把 HOME 下的 bin 放在 `/usr/local/bin` 之前，因此只安装系统入口不能保证 profile-aware 程序接入。新 managed block 必须在执行后把 `~/.git-hook/bin` 去重并前置。
- profile block 使用固定的 `$HOME/.git-hook`，不读取外部 root override 环境变量；部署路径不能被继承环境静默改写。
- 本方案是 PATH 级保护，不是不可绕过的安全沙箱。显式执行 `/usr/bin/git`、`/usr/lib/git-core/git`、复制后的 Git 或主动重排 PATH 不在承诺范围内。
- 当前实现阶段只完成源包与隔离/合成验证，不把“未做目标机真实仓库验收”误写为功能缺陷或验收通过。部署时再执行真实仓库验收；若反馈改变通用规则、风险或任务边界，必须同步修订 runtime、tests 与本文，而不是只留在临时日志或另一个部署记录中。

### 1.3 不变量

1. 运行时不使用 `sudo`、setuid、daemon、systemd service 或常驻 root 进程。
2. `/usr/bin/git` 及发行版 Git 文件保持原样。
3. guard 不通过 PATH 查找 backend，也不以 `git` 名称递归调用。
4. 决策阶段不运行 Git，不递归搜索目录，不扫描进程树，不读取应用日志。
5. deny 和内部错误分支的 backend spawn count 都是 0。
6. 配置是数据，不被 `source` 或 `eval`。
7. 用户入口缺失系统入口时返回 126，不得直连 `/usr/bin/git`。
8. 安装完成后默认 disabled；启用必须是独立且可回滚的动作。
9. Windows 工作树中的受保护 diff 家族只允许“明确识别并成功转换”或“明确拒绝”两种结果；禁止因 parser 不认识参数而回落 Linux Git。

### 1.4 角色与交付状态

- 包维护者：实现 runtime、management、templates 和 tests，并负责取得与当前方案一致的 `deployment_ready=yes`；旧门禁结果不得替代新增 diff gate。
- 目标机部署者：以需要接入的普通 WSL 用户运行安装、状态和目标机验收；只在脚本明确请求时授权固定的 sudo 子步骤。
- 受管用户：一个安装实例只管理一个 UID、HOME 和登录 profile。系统入口对所有能从 PATH 命中它的用户可见，但 v1 不自动修改其他用户 profile。

状态只能按下列顺序声明：

| 状态 | 判定 |
|---|---|
| `specification-only` | 只有完整方案，运行文件未齐或未过整包门禁 |
| `release-candidate` | 必需文件齐全，但整包门禁尚未全部通过 |
| `deployment-ready` | 包级门禁全部通过并输出 `deployment_ready=yes` |
| `runtime-installed` | 目标机系统文件、用户 hook、profile、manifest 和 backend 完整，保持 disabled |
| `runtime-accepted` | 双入口、隔离矩阵和真实仓库安全验收通过，随后 enabled |

“方案已定稿”“包可部署”和“目标机已生效”是三个不同结论，不得互相替代。

当前状态为：`Design Readiness: Ready`、`Package Implementation: Complete`、`Package Revalidation: Complete`、`Target-machine Evidence: Confirmed`、`diff-extension: runtime-accepted`。当前机器没有日常 linked worktree，linked 实机证据按条件不适用；支持能力由真实 Git linked fixture 的包级 acceptance 证明，不误写成目标机日常 linked 实测。

## 2. 目标与范围

### 2.1 目标

1. 形成一个根层只有一份主文档、可独立复制、检查、安装、禁用和卸载的部署包。
2. 用 `/usr/local/bin/git` 覆盖标准 WSL PATH，用 `~/.git-hook/bin/git` 覆盖登录 profile 前置 HOME bin 的环境。
3. 将 runtime 语义集中在同一个 root-owned runtime：主 guard 统一编排完整性、路由、deny/audit 与 backend，固定 source 的 diff policy library 独立承接 typed parser、worktree/path 和 Windows argv 规则。
4. 对文件系统根、挂载容器根、Windows 盘符根、非工程目录和 Windows 特殊工作树中的受保护扫描 fail-closed。
5. 对 Windows 普通主工作树中三个精确只读 mode 使用 Git for Windows，并保持 stdout、stderr、NUL 字节、信号和退出码。
6. 对 WSL 原生普通工作树及静态允许路径保持固定 `/usr/bin/git` 语义。
7. 用确定性 release ID、两份 manifest、staging、原子发布、故障回滚和幂等重装保证安装可审计。
8. 在不写真实系统目录的临时 test-root 中完成整包安装、权限、故障注入、卸载和无残留验证。
9. 将 Windows 工作树中常见、可静态判定的 `diff`、`diff-files`、`diff-index` 与 `ls-files -m/-d/-k` 查询转交 Git for Windows，覆盖 AI 常见的工作树/暂存区变更读取。
10. 对未批准的 diff 语法输出单行、稳定、原因特定且可操作的英文拒绝信息，使机械调用稳定失败，也使 AI 能据此调整命令。

### 2.2 In Scope

- 源包 `issues/wsl-local-bin-git-scan-guard/`。
- 系统薄入口 `/usr/local/bin/git`。
- root-owned runtime `/usr/local/libexec/wsl-git-scan-guard/`。
- root-owned 配置和开关 `/etc/wsl-git-scan-guard/`。
- 用户入口 `~/.git-hook/bin/git`、激活器、用户 manifest、profile 路径记录和 profile 备份。
- 一个带固定起止标记的登录 profile managed block。
- 每用户有界 deny audit。
- Linux Git、Git for Windows 和 `wslpath` 的发现、验证与固定记录。
- `status`、untracked、`diff`、`diff-files`、`diff-index`、`ls-files -m/-d/-k` 查询族，未知/alias 形状、保护根和 Windows 工作区分类。
- diff typed parser、常见安全 allowlist、`--` 后 pathspec、`/mnt/<drive>/...` 到 Windows path 的有界转换、严格 linked-worktree gitfile 解析，以及原因特定 deny 提示。
- 新增 root-owned source-only runtime library `scripts/runtime/git-diff-policy.sh`，以及 package-only 策略单测 `tests/test-diff-policy.sh`；不新增第三个 Git 入口或第二套管理/验收命令。
- 安装、启用、禁用、状态、卸载、包级门禁和目标机验收。

### 2.3 Out of Scope

- 修改、divert 或包裹 `/usr/bin/git`、`/usr/lib/git-core/git`。
- 阻止显式绝对路径、替代二进制、主动重排 PATH、容器或其他 WSL Distribution 中的绕过。
- 识别调用者身份，或修改上层应用、IDE、Git、WSL、Defender 和仓库配置。
- 本次计划更新中的目标机安装、启用、性能采样和真实仓库验收；这些动作推迟到真正实施阶段。机器专属路径与收据可以单独记录，但能复用的实现反馈必须回写本文。
- 自动为多个用户写 profile；v1 只管理启动安装的普通用户。
- 自动设置 `core.fsmonitor`、`core.untrackedCache`、Defender 排除项或工程 `.git/config`。
- 使用 daemon、数据库、网络服务、eBPF、AppArmor、SELinux 或系统调用拦截。
- 本包的版本归档与跨版本手工恢复；本包只保证当前事务自动回滚、幂等重装和明确卸载。
- 为所有 Git 子命令或全部 Git diff 语法做透明桥接；diff 扩展仅承接第 6.10 节 allowlist，其他形状明确拒绝。

### 2.4 完成口径

- 文档完成：第 1-10 节无待选择的关键接口，任务可被独立实现者直接执行；本轮达到该状态不依赖实机验证。
- 包完成：第 4.3.1 节必需文件齐全，第 8.2 节实现任务完成，并由扩展后的第 9.1、9.9 节门禁通过；旧 v1 门禁不能单独满足此口径。
- 安装完成：两份 manifest、权限、profile 和双入口解析均通过，且 `enabled=no`。
- 运行验收完成：第 9.5-9.7 节通过后才允许 `enabled=yes`。

## 3. 前置分析

本节结论是后续方案设计、复用判断、风险判断与验证建议的重要参考依据；第 4 节以后所有设计均建立在这些结论之上。

### 3.1 分析范围与相关性

- `/usr/local/bin`、`/usr/bin` 和登录 profile 的 PATH 顺序直接决定请求命中哪个入口，相关性为 Very High。
- Git argv、`-C`、语义环境变量、工作区标记和 backend 路由决定是否会在门禁前发生扫描，相关性为 Very High。
- 安装 manifest、owner/mode、原子替换和卸载决定系统级入口是否可恢复，相关性为 High。
- 包级测试与目标机验收必须分离，否则“脚本测试通过”可能被误报为“目标应用已命中”，相关性为 High。
- 上层应用日志只适合补充新 argv 形状和验收证据，不进入运行依赖。

### 3.2 已确认的技术事实

- 标准 WSL PATH 通常将 `/usr/local/bin` 放在 `/usr/bin` 之前，适合管理员提供本地命令覆盖层。
- 登录 profile 可以再次把 HOME bin 前置，因此系统入口与用户入口必须同时存在。
- `/usr/bin/git` 是发行版 backend；保持它原样可避免包管理冲突，并给禁用状态提供明确 passthrough。
- Linux Git 在 Windows 挂载盘进行大量工作树元数据访问时可能显著拖慢脚本、搜索和上层应用。
- 父进程链和上层请求来源会随应用版本、worker、shell 包装和后台机制变化，不能成为稳定安全条件。
- 真实大型仓库上直接运行 Linux `status` 会让验证本身制造风险；此类验收必须用立即失败的 fake Linux sentinel 证明未调用。
- 现有 `git-scan-guard.sh` 的 Windows bridge 只识别三个精确 mode；`diff` 当前属于已知 builtin，在 Windows 普通工作树会落到固定 Linux Git。因此当前 guard 能治理 status/untracked，却没有解决本轮关注的 Linux Git diff 慢扫描。
- 现有 Windows bridge 只转换 repository root、有效 cwd 和 `core.hooksPath`，随后附加原始 argv；该机制不能安全承接 diff 中的 pathspec、gitdir/worktree 或 linked-worktree 路径。
- 现有 runtime deny 虽满足单行、stdout 为空和 rc128，但 hint 是通用文本；它不能稳定告诉 AI 是未知 option、歧义 operand、越界 pathspec、no-index 还是不支持的 worktree。
- 现有 `test-runtime.sh`、`validate-package.sh` 和 `accept-runtime.sh` 只覆盖三个精确 mode。它们是可复用测试骨架，但当前通过结果不是 diff 扩展证据。
- 现有 `git-scan-guard.sh` 约 302 行，完整性、配置、全局 argv、workspace、mode、deny/audit、bridge 和最终 exec 均在同一文件；把第 6.10 节全部策略继续内联会显著增加职责密度。
- 现有 `manifest-helper.py::REQUIRED_FILES`、`install-guard.sh::system_specs` 和 manifest file records 已支持增加固定 root-owned runtime 文件；新增 library 需要显式进入 required-files、release ID、staging/snapshot/rollback、system manifest、status 与 uninstall，而不需要重写生命周期机制。
- 现有 validator 对所有 `*.sh` 强制 executable。source-only policy library 不应作为独立命令执行，目标规则必须把它登记为 root-owned `0644`，并让 syntax/EOL gate 按“entry/test executable、library non-executable”分别校验。

### 3.3 对标方案分析

直接对标 `issues/codex-app-wsl-multi-runtime-router/`。其可复用价值不是特定业务逻辑，而是交付契约：

- 根层单一主文档，`scripts/runtime`、`scripts/manage`、`templates`、`tests` 分责。
- 区分包维护者、目标机部署者，以及 specification、deployment-ready、installed、accepted 等状态。
- 安装器提供 dry-run、确定性 release ID、manifest、staging、权限固化、故障注入恢复和幂等安装。
- status 验证实际内容、owner、mode 和 manifest，而不是只判断文件存在。
- validator 覆盖必需文件、语法/EOL、单元测试、真实临时安装、故障自动回滚、重复安装和无残留。
- 包级发布门禁与目标机最小验收分离。

本方案采用上述交付骨架和可判定门禁，但刻意不引入对标包中的应用 wrapper、JSON-RPC router、工程策略、thread/profile 映射或常驻服务。Git guard 是一次同步决策，目标机验收也不需要复刻对标方案的大量业务场景。

### 3.4 根因与最小修复路径

- 复现条件：WSL 进程通过 PATH 调用 `git`，有效 cwd 或 `-C` 位于 Windows 挂载盘、挂载根、盘符根或非工程目录，且命令属于受保护扫描或无法安全分类的形状。
- 实际风险：请求落到 Linux Git 后在 DrvFS/9P 路径进行大量元数据访问，表现为脚本、搜索或应用长时间等待。
- 根因一：标准 Git 入口前缺少跨挂载扫描门禁。
- 根因二：profile-aware 环境可以把 HOME bin 放在 `/usr/local/bin` 之前，单一系统入口存在覆盖盲区。
- v1 最小修复已经完成：系统薄入口、用户薄入口、固定 profile block 和一份 root-owned guard 均已存在，不需要为 diff 另建入口或修改上层应用。
- 本轮最小增量：新增一份固定 root-owned diff policy library，由现有 guard 安全加载并调用；主 guard 保留受保护家族路由、deny/audit 和 backend exec。复用现有 bridge、安装事务和发布骨架，再扩展 runtime/validator/acceptance 契约。

### 3.5 复用与避免

- 复用 Git for Windows 处理精确批准的 Windows 普通主工作树只读查询。
- 复用 Bash 登录 profile 的标准加载链，但只插入本包拥有的一块固定内容。
- 避免两套 matcher、动态 Git 配置探测、调用者识别、PATH backend 查找和无保护 fallback。
- 避免把部署包的测试便利变成生产路径 override；test-root 和故障注入只在明确测试模式下可用。
- 避免尝试兼容完整 diff 语法、猜测参数含义或对未知形状回落 Linux Git；新增形状只有在 parser、转换、拒绝信息和回归测试同时完成后才进入 allowlist。

## 4. 实现方案

### 4.1 设计思路

```text
profile-aware:  git
    -> ~/.git-hook/bin/git
    -> /usr/local/bin/git
    -> root-owned guard

standard PATH:  git
    -> /usr/local/bin/git
    -> root-owned guard

guard
    -> disabled / WSL-native allow: /usr/bin/git
    -> enabled: verify and source fixed root-owned diff policy
        -> approved Windows read-only mode: Git for Windows
        -> unsafe or unresolved scan: deny without backend
```

- 选择 `/usr/local/bin/git`：属于管理员本地覆盖层，能覆盖普通 PATH，又不进入发行版包管理边界。
- 不修改 `/usr/bin/git`：避免更高权限侵入、升级冲突和系统完整性风险。
- 保留 HOME shim 机制：它解决 profile 优先级盲区；但只做 PATH 激活和绝对转发，不保存 matcher、配置、backend 或 enabled。
- 使用单一同步 runtime：主 guard 是唯一入口和 backend owner，diff policy 只是同进程、固定路径、root-owned 的 source library；不增加服务状态，也不会因两个入口产生行为分叉。
- Windows bridge 使用精确 allowlist：脚本只能识别有限 argv，无法证明的近似形状必须拒绝。

### 4.2 设计决策记录

#### Decision-001：diff 扩展的 runtime 与测试文件边界

- Decision Status：Decided
- 约束与必须决策的原因：第 6.10 节会新增独立 typed grammar、linked-worktree/path 算法、Windows argv builder 和 reason catalog；继续全部内联可落地，但会实质改变主 guard 的职责密度、测试隔离和后续 allowlist 维护方式。
- 候选路线与取舍：
  - A：不新增文件，全部写入 `git-scan-guard.sh` 与 `test-runtime.sh`。安装面最小，但主入口同时承担完整性、生命周期、旧 mode、新 parser、路径算法和 backend，测试文件也会同时混合纯策略与集成 fixture。
  - B：新增一份 source-only `git-diff-policy.sh` 和一份 `test-diff-policy.sh`，主 guard/现有 runtime test 只保留编排与集成。增加两个 required-file/release/manifest/gate 记录，但现有安装事务与 manifest records 可直接承接。
  - C：把 parser、worktree/path、hint 再拆成多份 runtime library，并新增共享测试框架。模块隔离最强，但 source 顺序、完整性文件数和 lifecycle 面显著增加，超出本轮中等规模扩展需要。
- 决策结果：选择 B。新增两份脚本，不新增命令入口；policy 固定路径、root-owned `0644`、仅在 enabled 后安全 source，主 guard 仍是唯一 backend owner。
- 决策责任方：AI
- 决策依据：现有主 guard 已集中 302 行多类职责；新增算法拥有独立输入输出和纯单测边界。同时当前 `REQUIRED_FILES`、`system_specs`、manifest file records 与 validator required list 都是显式数组，增加固定文件是有界扩展，不需要新 lifecycle 架构。
- 影响范围：第 4.3.1-4.3.2、4.3.7、6.1、6.10、5.2-5.6、8.2、9.1、9.9 和末尾评介；新增文件参与 release ID、installation ID、rollback、status、uninstall 与无残留检查。

### 4.3 目标实现

#### 4.3.1 部署包结构与必需文件

最终源包固定为：

```text
issues/wsl-local-bin-git-scan-guard/
├── Plan_WSL_Local_Bin_Git_Scan_Guard.md
├── scripts/
│   ├── runtime/
│   │   ├── git-entry.sh
│   │   ├── user-git-entry.sh
│   │   ├── activate-user-hook.sh
│   │   ├── git-scan-guard.sh
│   │   └── git-diff-policy.sh
│   └── manage/
│       ├── common.sh
│       ├── manifest-helper.py
│       ├── install-guard.sh
│       ├── enable-guard.sh
│       ├── disable-guard.sh
│       ├── guard-status.sh
│       ├── accept-runtime.sh
│       └── uninstall-guard.sh
├── templates/
│   ├── guard.conf.example
│   ├── profile-block.txt
│   └── runtime-readme.txt
└── tests/
    ├── test-diff-policy.sh
    ├── test-runtime.sh
    ├── test-profile-lifecycle.sh
    └── validate-package.sh
```

根层只允许主文档；备份、日志、测试缓存、临时安装树和生成 manifest 都不得写回源包。

| 文件 | 唯一职责 |
|---|---|
| `git-entry.sh` | 校验并 `exec` 固定系统 guard |
| `user-git-entry.sh` | 绝对转发到系统入口 |
| `activate-user-hook.sh` | PATH 去重并前置用户 bin |
| `git-scan-guard.sh` | 完整性/config、基础解析分类、policy 编排、bridge exec、deny/audit、passthrough |
| `git-diff-policy.sh` | source-only diff family/parser、main/linked worktree、typed path、Windows argv 与 reason hint policy |
| `common.sh` | lifecycle 共享的路径、hash、manifest、锁和原子文件工具 |
| `manifest-helper.py` | manifest 校验、确定性 ID 和原子 JSON 序列化 |
| `install-guard.sh` | 普通用户发起的系统/用户事务安装 |
| `enable-guard.sh` / `disable-guard.sh` | 唯一全局 enabled 状态切换 |
| `guard-status.sh` | manifest、权限、backend、profile 和双入口只读检查 |
| `accept-runtime.sh` | 在隔离 test-root 中对显式真实仓库执行双入口、字节一致性、Linux sentinel 和 p95 验收 |
| `uninstall-guard.sh` | manifest 限定的分层卸载 |
| `guard.conf.example` | 配置 schema 和默认有界值 |
| `profile-block.txt` | 唯一 managed block 模板 |
| `runtime-readme.txt` | 目标机操作、状态、边界和紧急禁用 |
| `test-diff-policy.sh` | 不启动 backend 的 policy library 表驱动单元测试 |
| 既有两个单元测试 | runtime 集成决策与 profile 生命周期隔离验证 |
| `validate-package.sh` | 唯一包级发布门禁 |

缺少任一必需文件时只能是 `specification-only` 或 `release-candidate`。

#### 4.3.2 安装后结构与权限

```text
/usr/local/bin/git
/usr/local/libexec/wsl-git-scan-guard/
├── git-scan-guard.sh
├── git-diff-policy.sh
├── builtin-commands.txt
├── runtime-readme.txt
└── runtime-manifest.json
/etc/wsl-git-scan-guard/
├── guard.conf
└── enabled

~/.git-hook/
├── activate.sh
├── bin/git
├── user-manifest.json
├── managed-profile.path
└── backups/
    └── <profile-name>.<UTC timestamp>.bak

${XDG_STATE_HOME:-$HOME/.local/state}/wsl-git-scan-guard/
├── audit.log
├── audit.log.1
├── audit.log.2
├── audit.log.3
└── audit.state
```

| 对象 | owner:group | mode |
|---|---|---:|
| `/usr/local/bin/git` | `root:root` | `0755` |
| system runtime 目录 | `root:root` | `0755` |
| runtime/entry 脚本 | `root:root` | `0755` |
| source-only diff policy library | `root:root` | `0644` |
| builtin、readme、manifest | `root:root` | `0644` |
| `/etc/wsl-git-scan-guard` | `root:root` | `0755` |
| `guard.conf`、`enabled` | `root:root` | `0644` |
| `~/.git-hook`、`backups` | 受管用户 | `0700` |
| `activate.sh`、用户 `bin/git` | 受管用户 | `0755` |
| 用户 manifest、profile path、备份 | 受管用户 | `0600` |
| 每用户 state 目录 | 调用用户 | `0700` |
| audit/state | 调用用户 | `0600` |

`enabled` 不存在表示 disabled。普通用户不得写任何系统 runtime、配置或 enabled 文件；root-owned runtime 不执行 HOME 中的脚本。

#### 4.3.3 双薄入口契约

`/usr/local/bin/git`：

1. 固定 guard 路径为 `/usr/local/libexec/wsl-git-scan-guard/git-scan-guard.sh`。
2. 确认目标是 root-owned 普通文件、可执行且 group/other 不可写。
3. 确认固定 guard 与入口本身不是同一 inode，拒绝 hardlink/self recursion。
4. 无效时 stdout 为空、stderr 一行英文、rc126、backend=0。
5. 有效时 `exec` guard 并原样传递 `"$@"`。

`~/.git-hook/bin/git`：

1. 固定系统入口为 `/usr/local/bin/git`，不读取环境 override。
2. 确认系统入口是可执行普通文件且不是自身。
3. 无效时 rc126，不直连 Linux Git。
4. 有效时 `exec /usr/local/bin/git "$@"`。

#### 4.3.4 profile 激活契约

安装器按 Bash 登录顺序选择第一个已存在的 `.bash_profile`、`.bash_login`、`.profile`；全部不存在时创建 `.profile`。只管理这一个绝对路径。

固定 block：

```sh
# >>> wsl-git-scan-guard >>>
_wsl_git_scan_guard_root="$HOME/.git-hook"
[ -r "$_wsl_git_scan_guard_root/activate.sh" ] && . "$_wsl_git_scan_guard_root/activate.sh"
unset _wsl_git_scan_guard_root
# <<< wsl-git-scan-guard <<<
```

- 不读取 `GIT_HOOK_ROOT` 或其他目录 override。
- block 和被 source 的 `activate.sh` 必须兼容 POSIX `sh`，因为 `.profile` 不保证由 Bash 专属语法解释；其他 runtime/management 脚本固定使用 Bash。
- 编辑前记录原始 bytes、EOL、mode、owner 并创建完整备份。
- 发现残缺、嵌套或不成对的本包标记时停止，不猜测修复。
- 重装先删除所有完整的本包 block，再插入一份。
- 插入位置是首个“行首去空白后的首词为 `return` 或 `exec`”的行之前；不存在时追加到文件末尾。该词法规则不尝试解析任意 Shell AST，但输入、输出和测试口径完全确定。
- 除本包完整 block 外，profile 其他字节保持不变；block 转换为目标文件原 EOL，若为插入所必需，只允许补一个同类型行分隔。新建 `.profile` 使用 LF、受管用户 owner 和 `0600`。
- `activate.sh` 按 `:` 分割 PATH，删除全部精确等于 `$HOME/.git-hook/bin` 的项，保留其他项原顺序，再前置一份并 export。
- 重复 source 后该目录必须恰好出现一次且位于 PATH 首位。

#### 4.3.5 配置、backend 与内建命令快照

`guard.conf` 只接受下列键，每键恰好一次：

```text
SCHEMA_VERSION=1
LINUX_GIT=/usr/bin/git
WINDOWS_GIT=<absolute WSL path to git.exe>
WSLPATH=/usr/bin/wslpath
BUILTIN_COMMANDS=/usr/local/libexec/wsl-git-scan-guard/builtin-commands.txt
AUDIT_MAX_BYTES=1048576
AUDIT_GENERATIONS=3
AUDIT_SUPPRESS_SECONDS=30
```

解析器只按首个 `=` 拆分，不执行引号、展开、命令替换或续行。未知键、重复键、空值、控制字符和相对路径均为损坏。

Linux backend 固定发现规则：

1. 只接受规范路径 `/usr/bin/git`。
2. 必须是 root-owned、可执行、group/other 不可写的 Linux ELF，且不等于任一入口或 guard。
3. `--version` 必须在 5 秒内成功。
4. 安装时执行一次 `/usr/bin/git --list-cmds=builtins`，校验每项匹配 `[a-z0-9][a-z0-9-]*`，排序去重，并要求至少包含 `status` 与 `ls-files`。
5. 结果写为 root-owned `builtin-commands.txt`；运行时只读此快照，不调用 Git 探测 alias。

Git for Windows 发现规则：

1. `install-guard.sh --windows-git <absolute WSL path>` 的显式值优先。
2. 未显式提供时，安装器先从 PATH 取得 `cmd.exe`，规范化后按大小写不敏感规则只接受 `/mnt/<single-drive-letter>/Windows/System32/cmd.exe`，再执行 `cmd.exe /d /s /c "where git.exe"`；无法得到该受信任路径时要求部署者显式传入 `--windows-git`。
3. 候选必须规范化为 `/mnt/<single-drive-letter>/.../git.exe` 普通可执行文件；`wslpath -w` 可往返转换。
4. `--version` 必须在 5 秒内成功，stdout 首行匹配 `^git version .*[.]windows[.]`；不得选择 WSL Linux Git、入口或包内文件。
5. 找不到有效候选时安装失败，不生成半可用配置。

`wslpath` 的生产配置固定为 `/usr/bin/wslpath`。该路径允许是 WSL 标准的 `/init` 符号链接，但解析后的目标必须是 root-owned 普通可执行文件，且受管用户实际不可写；若发行版提供的不是 `/init`，解析目标还必须 group/other 不可写。不能因为 `/init` 的展示 mode 常为 `0777` 就直接拒绝标准 WSL 实现，也不能接受 PATH 中的其他同名程序。测试模式可以使用 test-root 外的受控 fake，但只允许 root 或测试调用 UID 所有且不可被其他用户写入的目标。

安装器记录两套 backend 的规范路径、版本和 SHA-256。status 重新验证路径、owner/mode（Linux）和有界版本调用；不在每次 Git 调用时计算大文件 hash。

#### 4.3.6 用户与全局状态边界

- 安装、status、enable、disable 和 uninstall 都由受管普通用户启动；脚本拒绝整个编排由 root 直接运行。
- sudo 仅用于固定的 `/usr/local`、`/etc` 和系统锁路径子步骤。
- `enabled` 是全局状态：一旦启用，所有命中 `/usr/local/bin/git` 的用户进入同一 guard。
- 用户 profile hook 只为受管用户安装；其他用户仍可能通过标准 PATH 命中系统入口。
- manifest 固定记录受管 UID、HOME 和 profile。不同 UID 不得借用同一 user manifest 执行卸载或启用。

#### 4.3.7 diff 扩展架构（已实现基线）

本节描述当前 diff 扩展的实现契约。现有 runtime 已按任务 18-25 落地这些能力，但仍需第 9.10 节逐功能复核其测试证据；扩展继续使用“双入口、单内核”，不依赖 Codex UI 的具体 Git 命令模板，也不修改用户仓库配置：

```text
raw argv + effective cwd + bounded environment
    -> global option parser
    -> protected-family classifier
    -> typed diff parser
    -> workspace/gitfile resolver
    -> typed path converter
    -> Windows Git bridge | reason-specific deny

known non-protected builtin
    -> fixed Linux Git
```

- 受保护 diff 家族固定为 `diff`、`diff-files`、`diff-index`，以及 `ls-files` 中包含 `-m`、`-d`、`-k` 任一查询的形状；v1 已有 `status` 与 untracked 家族保持不变。
- Windows 工作树中的上述家族先进入 typed parser，再决定 bridge 或 deny；任何未知 option、歧义 operand、路径越界、转换失败或 unsupported workspace 都不得进入 Linux fallback。
- WSL-native 普通工作树继续使用固定 Linux Git。非工程目录、保护根和 unresolved cwd 延续现有 fail-closed 原则。
- parser 只对已确认语义的 token 建模：全局 option、子命令 option、revision endpoint、`--` 分隔符和 pathspec；禁止对不认识的 token 猜测“可能是 revision”或“可能是路径”。
- 路径转换只消费 typed 字段：最终 `-C`、解析后的 worktree/gitdir，以及 `--` 后 pathspec。原始 argv 不能整体做字符串替换。
- linked worktree 通过严格解析普通文件 `.git` 与必要的 `commondir` 支持；只接受可规范化、位于可接受 Windows 挂载路径且关系一致的目标。symlink、未知 gitfile 语法或不可转换路径仍 deny。
- 不新增第三个入口、daemon、Codex 专用 wrapper 或基于调用者身份的分支。Codex 升级只会带来新的 argv 形状；未进入 allowlist 的新形状会收到稳定拒绝信息，不会静默触发 Linux 高成本扫描。

runtime 文件边界固定如下：

- `git-scan-guard.sh` 保留完整性/config 检查、disabled passthrough、v1 mode、基础 family/workspace 编排、deny/audit、唯一 backend `exec`；它不复制 diff option 表和 linked-worktree 算法。
- `git-diff-policy.sh` 只声明 `wsg_diff_*` 常量与函数，承接 protected diff family refinement、typed parser、main/linked resolver、path typing/containment 与 conversion request set、Windows argv builder 和 reason->hint 映射；被 source 时不得产生 stdout/stderr、文件写入、backend 调用或主流程副作用。
- policy 路径固定为 `$runtime_root/git-diff-policy.sh`，不进入 `guard.conf`，不接受环境 override。disabled 分支在加载 policy 前直接 `exec` Linux Git，保持现有降级能力。
- enabled 分支先以现有 `secure_file <path> 0` 规则验证 policy 是期望 owner 的普通非 symlink 文件且 group/other 不可写，再额外要求实际 mode 精确为 `0644`，然后执行固定路径 `source`；失败按 runtime integrity error 返回 rc126、backend=0。
- policy 安装 mode 固定 `0644`，不能直接执行。主 guard 是唯一调用者和 backend owner；policy 不能调用 `exit`、`exec`、`git`、`wslpath` 或 audit。

source library 的内部接口固定为：

| 函数 | 输入/输出 |
|---|---|
| `wsg_diff_classify <command> <command-index> <argv-array-name>` | 返回是否属于 protected diff/modified-files family，并写 namespaced family/mode |
| `wsg_diff_parse <command> <command-index> <argv-array-name>` | 写 typed options/endpoints/pathspec arrays；失败写 `wsg_diff_deny_reason` |
| `wsg_diff_resolve_worktree <effective-cwd>` | 写 canonical worktree/gitdir/common-gitdir 与 workspace kind；不调用 Git |
| `wsg_diff_build_windows_args <output-array-name> <windows-paths...>` | 以 Bash nameref 重建 backend argv；不执行 backend |
| `wsg_diff_hint_for_reason <reason>` | 只输出第 6.10.7 节静态英文 hint；未知 reason 返回非零 |

所有 library globals 使用 `wsg_diff_` 前缀，每次 parse 前显式 reset；函数只能通过返回码、namespaced scalar/array 和固定 hint stdout 传递结果，不能依赖调用顺序遗留状态。

扩展新增或修改的必需文件：

| 文件 | diff 扩展职责 |
|---|---|
| `scripts/runtime/git-diff-policy.sh`（新增） | source-only typed parser、路径/gitfile/containment、conversion request set、Windows argv builder 与 reason hint policy |
| `scripts/runtime/git-scan-guard.sh` | policy 完整性/加载、对批准 path 调用固定 `wslpath`、保护族路由、deny/audit 与唯一 backend exec |
| `tests/test-diff-policy.sh`（新增） | 直接 source policy，表驱动验证纯 parser/resolver/builder/hint，不启动 backend |
| `tests/test-runtime.sh` | fake backend 集成正负例、policy 缺失/可写/symlink、argv/bytes/rc/spawn-count 契约 |
| `scripts/manage/manifest-helper.py` | 两个新增 package 文件进入 required-files/release ID，runtime policy 目标 mode 为 `0644` |
| `scripts/manage/install-guard.sh` / `guard-status.sh` | policy staging/snapshot/rollback/system manifest/status 与 source-only mode 检查 |
| `tests/validate-package.sh` | 新增 diff gates，并阻止旧三-mode gate 独自输出新的 ready |
| `scripts/manage/accept-runtime.sh` | 实施阶段真实仓库 diff 对比、Linux sentinel、主/linked worktree 验收 |
| `templates/runtime-readme.txt` | 支持矩阵、拒绝原因、调用者调整建议和实施验收步骤 |
| 本文 | 记录通用设计、任务、验收和实施反馈后的规则调整 |

配置 schema 不因本扩展增加可变开关。安装时的 builtin 快照最低要求从 `status`、`ls-files` 扩展为同时包含 `diff`、`diff-files`、`diff-index`；缺少任一受保护 builtin 时安装或 strict status 失败，不能把该家族当作 unknown 后回落。

当前主 guard 约 302 行，runtime 集成测试约 186 行，真实仓库验收脚本约 247 行；新增 policy/test 脚本用于控制职责和测试复杂度，不改变“单入口、单进程、单 backend owner”。本轮仍是中等规模扩展，不是重写安装系统。若按人工串行实现与评审估算，主体约 3-5 个工作日，连同风险储备为 5-8 人日；新增文件主要增加 manifest/lifecycle 验证点，不把工程量提升为大型重构。

## 5. 架构细节

### 5.1 管理命令契约

```text
bash scripts/manage/install-guard.sh [--dry-run] [--windows-git <absolute-wsl-path>]
bash scripts/manage/guard-status.sh [--strict]
bash scripts/manage/accept-runtime.sh --repo <absolute-path> [--repo <absolute-path> ...] [--samples <1-100>] [--p95-ms <1-60000>]
bash scripts/manage/enable-guard.sh
bash scripts/manage/disable-guard.sh
bash scripts/manage/uninstall-guard.sh [--dry-run]
```

- 命令从任意 cwd 调用都以脚本物理目录解析包根。
- 正式模式不接受 `--prefix`、`--home`、自定义 system entry 或 runtime root。
- 输出使用稳定英文 `key=value`；提示可另写 stderr，但不得污染机器可读 stdout。
- `--dry-run` 列出目标、owner/mode、profile 操作、冲突和 sudo 需求，写入计数必须为 0。
- `accept-runtime.sh` 只接受部署者显式给出的 Windows 主工作树绝对路径；要求生产 guard 仍为 disabled、源包 release 与已安装 release 一致。它在隔离 test-root 内启用同 release guard，以立即失败的 Linux sentinel 和真实 Windows backend 做验收，不修改生产 enabled。

### 5.2 release ID 与 manifest

`releaseId` 对第 4.3.1 节全部必需源文件计算：每项为 `<source-relative-path>\0<sha256>\0<target-template-or-package-only>\0<mode>\n`，按 source-relative-path 字节排序后整体 SHA-256。时间、用户名、HOME、backend 路径和备份路径不参与，因此同一包在不同目标机得到相同 release ID。

`installationId` 对实际安装记录计算：每项为 `<scope>\0<absolute-target>\0<sha256>\0<mode>\0<uid>\0<gid>\n`，按 scope、target 排序后整体 SHA-256。它反映目标机配置、builtin 快照和受管用户。

系统 manifest 固定 schema：

```json
{
  "schemaVersion": 1,
  "packageName": "wsl-git-scan-guard",
  "releaseId": "sha256:<hex>",
  "installationId": "sha256:<hex>",
  "installedAtUtc": "<RFC3339>",
  "managedUser": {"uid": 1000, "home": "/home/user", "profile": "/home/user/.profile"},
  "linuxBackend": {"path": "/usr/bin/git", "version": "<text>", "sha256": "<hex>"},
  "windowsBackend": {"wslPath": "<path>", "windowsPath": "<path>", "version": "<text>", "sha256": "<hex>"},
  "files": [
    {"scope": "system", "target": "<absolute>", "sha256": "<hex>", "mode": "0755", "uid": 0, "gid": 0}
  ]
}
```

用户 manifest 固定 schema：

```json
{
  "schemaVersion": 1,
  "packageName": "wsl-git-scan-guard",
  "releaseId": "sha256:<hex>",
  "installationId": "sha256:<hex>",
  "installedAtUtc": "<RFC3339>",
  "uid": 1000,
  "home": "/home/user",
  "managedProfile": "/home/user/.profile",
  "profileBackup": "<absolute>",
  "profileBlockSha256": "<hex>",
  "profileOriginalSha256": "<hex>",
  "profileInstalledSha256": "<hex>",
  "profileEol": "lf|crlf",
  "profileMode": "0600",
  "files": [
    {"scope": "user", "target": "<absolute>", "sha256": "<hex>", "mode": "0755", "uid": 1000, "gid": 1000}
  ]
}
```

- JSON 由 `manifest-helper.py` 以固定 key 顺序、UTF-8、LF、原子 rename 写入；runtime 不解析 manifest。
- 两份 manifest 自身不列入各自 `files`，也不参与 installationId，避免自引用 hash；status 单独验证 manifest 的 schema、owner 和 mode。
- `enabled`、audit、临时锁和备份内容不进入 release ID。
- 两份 manifest 使用同一个 `installedAtUtc`；releaseId、installationId、UID、HOME 和 profile 必须一致。
- 幂等重装相同 installationId 不重写文件或时间，输出 `install_result=unchanged`。

### 5.3 安装事务

`install-guard.sh` 必须由受管普通用户启动：

1. 验证 WSL、`bash`、`python3`、`sha256sum`、`stat`、`flock`、`wslpath`、`sudo` 和两套 Git。
2. 解析实际 UID、HOME、登录 profile；拒绝 root、HOME owner 不符、相对/符号链接 HOME 和跨用户目标。
3. 计算 releaseId，发现 backend，生成 builtin 快照、配置和两个 manifest 候选。
4. 判定安装前置状态：目标路径全部空闲时允许首装；两份有效 manifest 均标识本包时允许幂等重装或本包版本替换；其余目标占用一律作为前置条件失败，不覆盖、不接管，也不自动修复。
5. 获取固定排他锁；在与目标同文件系统的私有临时目录 staging，校验 hash、mode、owner 和语法。
6. 先保存完整系统/用户/profile 快照；系统发布顺序为主 runtime、source-only policy、builtin、readme、config、system manifest、系统入口，始终确保 `enabled` 不存在。
7. 用户发布顺序为 activate、用户入口、profile path、用户 manifest，最后原子编辑 profile。
8. 任一步失败或收到 INT/TERM，按反序恢复 profile、用户树和系统树；回滚失败输出明确路径并保持 disabled。
9. 重读实际文件计算 installationId，验证两份 manifest、主 runtime/policy 权限、profile block 和双入口。
10. 输出 `install_result=installed|replaced|unchanged`、`profile_result=installed|unchanged`、`enabled=no`。

包自身的新版本替换属于同一受管安装事务，并且只能操作两份有效 manifest 明确拥有的文件。

### 5.4 test-root 与故障注入

为了在发布前验证真实安装逻辑，管理脚本支持内部测试参数：

```text
WSL_GIT_SCAN_GUARD_TEST_MODE=1 ... --test-root <absolute-empty-temp-dir>
```

仅同时满足以下条件才接受：

- 调用者是普通用户。
- test root 规范路径必须匹配 `/tmp/wsl-git-scan-guard-test.<non-empty-suffix>`，是新建或空的用户自有目录，且路径组件不是符号链接。
- 所有 `/usr/local`、`/etc`、系统锁和系统 manifest 映射到 test root 内；用户目标使用测试进程的临时 HOME。
- 生产 `root:root` 在 test-root 中映射为调用测试的 UID:GID；test manifest 的 target、uid、gid 记录实际映射值，releaseId 保持不变而 installationId 按测试目标重新计算。validator 另行静态断言生产映射仍固定为绝对系统路径与 UID/GID 0。
- 不调用 sudo，不写真实 `/usr/local`、`/etc`、真实 HOME 或真实 profile。
- 生产模式出现 `--test-root`、测试 backend override 或故障注入变量时 rc2。

`WSL_GIT_SCAN_GUARD_FAIL_AFTER` 只在测试模式接受以下枚举：

```text
system_stage
system_publish
user_publish
profile_write
manifest_publish
```

validator 对每个注入点断言自动恢复到安装前 hash、mode、owner、profile bytes 和 enabled 状态。

### 5.5 状态、启用与禁用

`guard-status.sh --strict` 不扫描仓库，只做固定路径和 5 秒有界 backend 检查，输出：

```text
package_status=ok|error
release_id=sha256:<hex>|missing
installation_id=sha256:<hex>|missing
system_entry_status=installed|missing|mismatch
system_manifest_status=ok|missing|mismatch
user_hook_status=installed|missing|mismatch
user_manifest_status=ok|missing|mismatch
manifest_pair_status=ok|mismatch
managed_profile=<absolute-path>|missing
profile_block_count=<integer>
profile_block_status=ok|missing|invalid
config_status=ok|error
builtin_commands_status=ok|error
diff_policy_status=ok|missing|mismatch
linux_backend_status=ok|error
windows_backend_status=ok|error
enabled=yes|no
profile_path_resolution=<absolute-path>|not-found
profile_chain_active=yes|no
standard_path_resolution=<absolute-path>|not-found
system_chain_active=yes|no
runtime_status=ok|error
```

- profile path 在显式加载受管 profile 的隔离登录环境中检查，期望 `$HOME/.git-hook/bin/git`。
- standard path 在移除 HOME hook 且保留标准系统 PATH 的隔离环境中检查，期望 `/usr/local/bin/git`。
- `diff_policy_status=ok` 要求 manifest 中存在固定 policy target，实际文件 hash/owner/mode 与记录一致、mode 为 `0644` 且不可执行；缺失或不匹配使 `runtime_status=error`。
- disabled 不算 strict 失败；strict 表示完整且已具备启用条件。enabled 状态下任一链失效则 rc1。
- `enable-guard.sh` 验证受管 UID 与 manifest，获取锁并通过 strict status 后原子创建唯一 `enabled`；随后立即执行一个 `--version` Linux passthrough smoke 和一个保护根 deny smoke。任一 smoke 失败都在同一事务中删除 marker 并返回 rc1。
- `disable-guard.sh` 是紧急安全路径：只验证固定父目录不是 symlink 且为 root-owned，然后通过 sudo unlink 固定 `/etc/wsl-git-scan-guard/enabled`；它不依赖 manifest 完整，入口保留，后续请求直接 passthrough 到固定 Linux backend。
- enable/disable 成功后都重读 enabled；只有 enable 要求调用者 UID 与两份 manifest 一致。

### 5.6 卸载

1. 由受管普通用户启动，`--dry-run` 零写入。
2. 先 disable。
3. 备份 profile，只删除完整且唯一的本包 block；其他内容保持不变。
4. 只删除 user manifest 中 owner/hash 匹配的本包用户文件。
5. sudo 子步骤只删除 system manifest 中 owner/hash 匹配的本包系统文件。
6. 任一文件被人工修改时停止，不强删；保留 manifest 供诊断。
7. 删除空的本包目录；保留 profile 备份和每用户 audit。
8. 新登录 shell 中确认 `~/.git-hook/bin` 不再出现，并报告 PATH 的下一候选 Git。

卸载范围严格限定为两份 manifest 拥有的文件和本包完整 managed block；`/usr/bin/git`、仓库及任何非受管内容都不属于删除集合。

### 5.7 发布与部署门禁

- `release-candidate -> deployment-ready`：v1 基线由第 9.1 节整包 validator 决定；diff 扩展后必须同时满足第 9.1 与 9.9.1 节，旧 gate 不再单独具有判定权。
- `deployment-ready -> runtime-installed`：正式安装后 strict status 通过且 disabled。
- `runtime-installed -> runtime-accepted`：第 9.5-9.7 节通过后 enable。
- 任一验收失败都保持或恢复 disabled；不得通过放宽 matcher 或改走 Linux Git“修复测试”。

### 5.8 diff 实施与方案反馈闭环

源包主体实施已经完成；当前功能复核仍不运行生产 `install-guard.sh`、真实仓库 `accept-runtime.sh`，不操作目标机 enabled，也不把现有真实仓库作为试验输入。后续维护与真正部署按以下顺序推进：

1. 以当前源包和第 4.3.7、6.10 节为基线，先新增 source-only policy 与纯 policy 单测，再接入主 guard；不连接真实高成本 Linux 扫描。
2. 扩展 fake-backend runtime tests 与 package validator；先证明 policy 纯函数契约，再证明所有 deny 分支 backend spawn count 为 0。
3. 更新 acceptance CLI 与 runtime readme，在临时/合成仓库完成正负例、字节、argv、release 和安装生命周期回归。
4. 包级 diff gate 全部通过后，才在实施阶段选择目标机真实 Windows 主/linked worktree做第 9.9 节验收；验收继续使用 Linux sentinel，不能直接跑 Linux diff 作为对照。
5. 真实调用或 Codex 升级产生新 argv 时，先保留拒绝并收集最小脱敏证据，再判断是实现 bug、文档遗漏、机器差异还是需要新增 allowlist。

反馈处理规则：

- 实现 bug：代码与测试修正到既定规格；若原任务拆分遗漏必要修改点，同步补充第 8.2 节。
- 设计缺口：先或同时修订第 4.3.7、6.10、7、8.2、9.9 节中受影响的通用规则，再实现，不允许只修改代码让文档失真。
- 机器差异：记录在该机器的部署/验收收据；只有能推广为通用前置条件、路径规则或失败模式时才回写本文。
- 新安全边界：默认维持 deny；未经 parser、转换、提示和回归证据闭环，不进入 bridge allowlist。
- 性能未达标：先确认请求已命中双入口和 Windows backend，再分析 Git for Windows 或仓库本身；不得以 Linux fallback 规避验收。

diff 扩展首次实现已取得既有 `deployment_ready=yes`。此后任何功能复核确认的代码或测试修改都会使该历史结果失效，源包暂按 `release-candidate` 处理，直到第 9.10 节受影响项目和扩展后的 validator 重新通过，才可再次声明整个包为 `deployment-ready`；目标机仍需另行达到 `runtime-accepted`。

## 6. 算法细节

### 6.1 运行时预检

guard 在 enabled 分流前完成最小完整性检查：

1. 自身、配置和固定 Linux backend 均为普通文件且不可被非 root 写入。
2. 配置 schema、路径和数值范围有效。
3. 固定路径不形成入口/guard/backend 递归。
4. 读取 enabled 后分流：只有 `enabled` 路径既不存在也不是 symlink 才视为 disabled；disabled 时仅需 Linux backend 有效，然后原样 `exec`；Windows backend、`wslpath`、builtin 快照与 policy 不可用不能阻断 disabled passthrough。悬空或有效 symlink 都是完整性错误，不能借此进入 disabled。
5. enabled 时再验证 Windows backend、`wslpath`、root-owned builtin 快照和固定 `git-diff-policy.sh`；policy 缺失、symlink、owner/mode 不符或不可读均固定 rc126、backend=0。
6. policy 完整性通过后才 source；source 完成后校验第 4.3.7 节五个公开 `wsg_diff_*` 函数以及主 guard 直接调用的内部 `wsg_diff_reset` 均已定义，否则视为 runtime integrity error。disabled passthrough 不读取或依赖 policy。

### 6.2 argv 与有效 cwd

解析器只遍历原始 argv：

1. 识别需取值的全局选项 `-C`、`-c`、`--git-dir`、`--work-tree`、`--namespace`、`--config-env`、`--exec-path`、`--super-prefix`。
2. 支持 `-C <path>` 和 `-C<path>`；多个 `-C` 依次相对前一个有效 cwd 解析。
3. 物理 cwd 不可访问、任一 `-C` 缺值/不存在、未知全局选项或子命令不确定时标记 `ambiguous`。
4. `-c alias.<name>=...` 标记为 `alias_or_unknown`；不读取用户或仓库 Git 配置。
5. 字面子命令与剩余原始 argv分别送入保护族分类和精确 mode matcher。

全程使用 Bash 数组；禁止 `eval`、拼接命令字符串或生成临时 shell。

### 6.3 文件系统与工作区分类

1. 保护根优先：`/`、`/mnt`、`/mnt/<single-drive-letter>`。
2. 从有效 cwd 向父目录逐级只做 `.git` 定点 `lstat`，不列目录、不递归。
3. `.git` 是普通目录：`main_worktree`；普通文件或符号链接：`special_worktree`；找不到：`non_project`。
4. Windows 路径只接受规范化 `/mnt/<single-drive-letter>/...`；其他挂载为 `unsupported`。
5. 输出：

```text
filesystem=windows_mount|wsl_native|unsupported
workspace=protected_root|main_worktree|special_worktree|non_project|unresolved
```

复杂度只与 argv 长度和路径深度有关，不与仓库文件数量有关。

### 6.4 首版保护族与已知命令

- `status_family`：字面子命令为 `status` 的全部形状。
- `untracked_family`：字面 `ls-files` 且含 `--others` 或 `-o`，以及无法排除 untracked 全树枚举的近似形状。
- `alias_or_unknown_family`：临时 alias、未出现在 root-owned builtin 快照中的子命令、外部 dispatcher 或无法确定真实子命令。
- `known_builtin_family`：出现在安装时生成的 builtin 快照中，但不属于前述扫描族。
- `top_level_safe_family`：无需仓库的精确 `--version`、`version` 与 `--exec-path` 形状。

规则：

- 保护根、non-project 和 unresolved 上，除 `top_level_safe_family` 外的扫描族及 alias/unknown 一律 deny。
- Windows mount 上的 `status_family` 与 `untracked_family` 只有第 6.5 节精确 mode 可 bridge，其余 deny。
- Windows mount 上的 alias/unknown 一律 deny，避免 alias 隐藏扫描。
- WSL-native 普通工作树中的 known builtin 走 Linux；alias/unknown 仍 deny，后续扩展必须显式评审。
- 新增保护族或放行项必须同时更新 reason、表驱动测试和文档。

### 6.5 批准的 Windows bridge mode

只批准以下三个原始形状；参数顺序、数量和值必须精确一致。

`status-tracked`：

```text
git -c attr.tree= -c core.attributesFile= -c core.hooksPath=/dev/null -c core.fsmonitor= status --renames --porcelain=v1 -z --untracked-files=no
```

`status-full`：

```text
git -c attr.tree= -c core.attributesFile= -c core.hooksPath=/dev/null -c core.fsmonitor= status --no-renames --porcelain=v1 -z --untracked-files=normal
```

`untracked-files`：

```text
git -c core.hooksPath=/dev/null -c core.fsmonitor= ls-files --others --exclude-standard -z
```

共同门禁：

- `GIT_OPTIONAL_LOCKS=0`、`GIT_TERMINAL_PROMPT=0`。
- stdout 不是 TTY。
- Windows 普通主工作树。
- 无第 6.6 节语义覆盖。
- Windows backend 与 `wslpath` 有效。

任何参数增删、换序和值变化都不近似匹配。

### 6.6 语义覆盖门禁

下列任一环境变量非空时，Windows 受保护扫描固定 deny：

```text
GIT_DIR
GIT_WORK_TREE
GIT_INDEX_FILE
GIT_COMMON_DIR
GIT_OBJECT_DIRECTORY
GIT_ALTERNATE_OBJECT_DIRECTORIES
GIT_CONFIG
GIT_CONFIG_PARAMETERS
GIT_CONFIG_COUNT
GIT_CONFIG_GLOBAL
GIT_CONFIG_SYSTEM
GIT_CONFIG_NOSYSTEM
GIT_ATTR_SOURCE
GIT_CEILING_DIRECTORIES
GIT_DISCOVERY_ACROSS_FILESYSTEM
GIT_NAMESPACE
GIT_REPLACE_REF_BASE
GIT_SHALLOW_FILE
GIT_GRAFT_FILE
```

argv 中出现 `--git-dir`、`--work-tree`、`--namespace`、`--bare`、`--config-env` 或未知全局选项时，Windows 受保护扫描也 deny。

### 6.7 决策顺序

```text
validate root-owned runtime and strict config
if invalid: fail 126 without backend
if enabled is absent: exec fixed Linux Git

parse argv and effective cwd without Git
classify family, filesystem and workspace

if exact top-level safe family: exec fixed Linux Git
if ambiguous: deny 128
if protected root/non-project/unresolved and family is protected or unknown: deny 128
if filesystem is WSL-native:
    if workspace is ordinary main worktree and command is known builtin:
        exec fixed Linux Git
    deny 128 for alias/unknown or unsafe override
if filesystem is Windows mount:
    if family is status/untracked:
        if workspace is ordinary main worktree and exact mode passes all gates:
            exec fixed Windows Git
        deny 128
    if alias/unknown or unsafe explicit target override:
        deny 128
    exec fixed Linux Git for known builtin
if filesystem is unsupported and family is protected or unknown:
    deny 128
exec fixed Linux Git for remaining known builtin
```

必须先识别整个扫描族，再检查三个 mode；不得仅匹配 allowlist 后把其他 `status` 交给 Linux Git。

### 6.8 Windows backend 调用

guard 把 repository root 与有效 cwd 转换为 Windows mixed path，并要求 `<DRIVE>:/...`。固定添加：

```text
--no-optional-locks
--git-dir=<WINDOWS_REPOSITORY_ROOT>/.git
--work-tree=<WINDOWS_REPOSITORY_ROOT>
-C <WINDOWS_EFFECTIVE_CWD>
-c core.bare=false
```

输入中的 `core.hooksPath=/dev/null` 转换为 `core.hooksPath=NUL`。使用 `exec` 启动 Windows Git，不捕获、不文本化、不重排 stdout；NUL 输出逐字节透传。

### 6.9 deny、audit 与退出码

deny 固定格式：

```text
[wsl-git-scan-guard] action=deny reason=<ENUM> mode=<MODE> cwd=<SANITIZED> rc=128 hint="<ACTION>"
```

- stdout 不写门禁信息。
- C0、DEL、换行替换为 `?`；字段长度有上限。
- 每次 deny 都写一行 stderr；audit 失败不增加第二行、不改变 rc。
- audit key 为 `reason|mode|cwd`，30 秒内相同 key 聚合；active 文件达到 1 MiB 前轮转，只保留 3 代。
- state 路径及文件不得是符号链接；并发写使用有界锁，锁失败时放弃 audit 但仍 deny。

reason 至少包含：

```text
filesystem_root_scan
mount_container_scan
drive_root_scan
non_project_status_scan
non_project_untracked_scan
ambiguous_argv
alias_or_unknown_command
unresolved_effective_cwd
unsupported_windows_worktree
unsupported_windows_status_scan
unsafe_git_environment
bridge_dependency_unavailable
unsupported_windows_path
runtime_integrity_error
```

| 条件 | stdout | stderr | exit | backend |
|---|---:|---|---:|---:|
| deny | 0 字节 | 一行稳定错误 | 128 | 0 |
| runtime/config 损坏 | 0 字节 | 一行内部错误 | 126 | 0 |
| disabled/Linux allow | backend 原样 | backend 原样 | backend 原样 | Linux 1 |
| Windows bridge | backend 原样 | backend 原样 | backend 原样 | Windows 1 |

管理脚本统一：成功 rc0；完整性、状态或验证失败 rc1；用法、身份和前置条件错误 rc2。backend 退出码不被 guard 改写。

### 6.10 diff 扩展算法（当前实现契约）

第 6.2-6.9 节记录 v1 已实现基线；本节是 diff 相关目标规格，并在冲突处优先。既有三个精确 mode 不改 matcher、mode 名或输出契约。

本节的纯分类、解析、worktree/path、argv builder 和 hint lookup 实现在 `git-diff-policy.sh`；`git-scan-guard.sh` 只调用第 4.3.7 节接口并决定 deny 或唯一 backend exec。两处不得复制 option/reason 表。

#### 6.10.1 家族、全局参数与 typed parser

- `diff_family`：字面子命令 `diff`、`diff-files`、`diff-index` 的全部形状。
- `modified_files_family`：字面 `ls-files` 且 option 集含 `-m`、`--modified`、`-d`、`--deleted`、`-k`、`--killed` 任一项。family classifier 还必须保守识别包含 `m/d/k` 的 short-option cluster；cluster 本身不在 allowlist 时进入该保护族后 deny，不能作为普通 known builtin 落到 Linux。
- 两个家族在 Windows mount 上始终受保护：批准形状 bridge，其他形状 deny；不得进入第 6.7 节“known builtin -> Linux”分支。
- 支持 value-free 全局 option `--no-pager`、`--no-optional-locks`，以及 `-C <path>`、`-C<path>`；重复 `-C` 按 Git 语义依次解析，最终 cwd 必须可访问且位于已解析 worktree。
- diff 家族不接受调用方 `-c`、`--config-env`、`--namespace`、`--bare`、`--exec-path`、`--super-prefix`；这些形状以 `unsafe_git_config` 或 `unsupported_windows_diff_shape` 拒绝。v1 三个精确 mode 的固定 `-c` 仍由原 matcher 独立批准。
- `--git-dir` 与 `--work-tree` 只允许成对出现，每项恰好一次，支持分离值或 `=<path>`；规范化结果必须分别等于本次解析出的 authoritative gitdir 与 worktree，否则 `unsafe_git_config`。单独出现、重复、相对关系不一致或越界都拒绝。
- option 是否取值、operand 数量、`--` 位置和 pathspec 类型都由子命令专属状态机解析。禁止 substring matcher、全 argv 文本替换、`eval` 或运行 Git 辅助解析。

#### 6.10.2 批准的 endpoint 与 pathspec 形状

`git diff` 只批准：

1. 无 endpoint：工作树与 index。
2. `--cached` 或 `--staged`，后接 0 或 1 个 revision endpoint。
3. 1 个 revision endpoint：该 revision 与工作树。
4. 2 个 revision endpoint。
5. 单 token `A..B` 或 `A...B`。
6. 上述任一形状后跟一个 `--`，再跟 0 个或多个批准 pathspec。

`diff-files` 不接受 revision；`diff-index` 恰好接受 1 个 revision，并可带 `--cached`；两者均可在最后使用 `-- <pathspec>...`。`ls-files -m/-d/-k` 至少含一个受保护选择项，只额外批准 `-z`、`--full-name` 和末尾 `-- <pathspec>...`。

revision endpoint 必须是非空、无控制字符、不以 `-` 开头的单 token；不批准 `<rev>:<path>`、超过两个 endpoint、混合多个 range token 或无法唯一判定的裸 operand。pathspec 必须位于显式 `--` 后：

- 相对 pathspec 允许普通文字、空格、非 ASCII 和 glob，但拒绝前导 `:` pathspec magic、NUL/CR/LF、Windows drive/UNC 语法和任何 `..` path segment。
- 绝对 pathspec 只接受 `/mnt/<single-drive-letter>/...`，规范化后必须与 worktree 同盘且位于 worktree 内，再转换为 Windows mixed path。
- 其他绝对路径、worktree 外路径、无法规范化路径和跨盘路径分别以 `unsupported_windows_path` 或 `outside_worktree_path` 拒绝。

#### 6.10.3 common option allowlist

只批准下表 token；同义 option 可组合，但同一单值 option 重复、互斥输出形状或值越界时以 `unsupported_windows_diff_shape` 拒绝。

| 类别 | 批准项 |
|---|---|
| patch | `-p`、`--patch`、`-u`、`-s`、`--no-patch`、`-U<n>`、`--unified=<n>`，其中 `n` 为 0-999 |
| metadata | `--raw`、`--name-only`、`--name-status`、裸 `--stat`、`--numstat`、`--shortstat`、`--summary`、`--check`、`-z`、`--binary` |
| exit/color | `--exit-code`、`--quiet`、`--no-color`、`--color=never` |
| whitespace | `-w`、`--ignore-all-space`、`-b`、`--ignore-space-change`、`--ignore-space-at-eol`、`--ignore-cr-at-eol` |
| bounded filtering | `--no-renames`、`--diff-filter=<ACDMRTUXB* 的非空组合>` |
| helper suppression | `--no-ext-diff`、`--no-textconv`、`--ignore-submodules=all` |

常见短 option 只按表中完整 token 识别，不做任意 short-option bundling。`--stat=<width>`、rename/copy detection、word diff、dirstat、diff algorithm、pickaxe、order/output file、submodule 非 all 格式、interactive pager、textconv、external diff/helper 和任何未知 option 均不在 allowlist。

#### 6.10.4 main 与 linked worktree 解析

- main worktree 沿用普通目录 `.git`，分别得到 canonical worktree root 与 gitdir。
- linked worktree 的 `.git` 必须是不可被调用用户改写语义的普通非 symlink 文件，内容只有一行 `gitdir: <path>`；相对值按 `.git` 所在目录解析。
- gitdir 必须是同一 Windows drive 上的普通目录，包含普通非 symlink `commondir` 与 `gitdir` backpointer 文件；`commondir` 解析为 common gitdir，backpointer 规范化后必须精确指回当前 worktree 的 `.git`。
- linked gitdir 必须位于 `<common-gitdir>/worktrees/<single-entry>`，worktree、linked gitdir 和 common gitdir 都必须可转换为 Windows mixed path；不跟随不受信任 symlink 链猜测目标。
- 缺字段、多行/控制字符、关系不一致、跨盘、越界、submodule admin layout 或其他 `.git` 文件形状分别以 `invalid_gitfile` 或 `unsupported_windows_worktree` 拒绝。支持 linked worktree 不等于透明支持全部 special worktree。

#### 6.10.5 环境、backend 与 argv 重建

第 6.6 节环境列表继续生效，并新增：

```text
GIT_EXTERNAL_DIFF
GIT_DIFF_OPTS
GIT_LITERAL_PATHSPECS
GIT_GLOB_PATHSPECS
GIT_NOGLOB_PATHSPECS
GIT_ICASE_PATHSPECS
```

任一非空时，Windows 受保护 diff 家族以 `unsafe_git_environment` 拒绝。guard 不通过清空调用方变量来猜测等价语义。

policy 先输出已经通过 containment 的 WSL conversion request set；主 guard 逐项调用配置中的固定 `wslpath -m`，校验 drive/mixed-path 结果并按原 request ID 回填。任一项失败即 deny，禁止部分转换。policy builder 只接收完整 Windows path set，因此 library 不直接执行外部命令。

Windows backend argv 由 typed model 重建，不附加原始 argv。共同前缀固定为：

```text
<WINDOWS_GIT>
--no-pager
--no-optional-locks
--git-dir=<WINDOWS_GITDIR>
--work-tree=<WINDOWS_WORKTREE>
-C <WINDOWS_EFFECTIVE_CWD>
-c core.bare=false
-c core.hooksPath=NUL
-c core.fsmonitor=
-c core.autocrlf=false
```

`diff`、`diff-files`、`diff-index` 在子命令后固定补 `--no-ext-diff --no-textconv --ignore-submodules=all`；调用方已给出的同值 suppression option 去重。随后按 parser 输出顺序追加批准 option、endpoint、唯一 `--` 和转换后的 pathspec。`ls-files -m/-d/-k` 使用同一 repository/cwd 前缀，但不追加 diff-only option。

backend 以 `exec` 启动，stdout、stderr、NUL 字节、信号和退出码原样透传。guard 不捕获输出、不生成临时 diff 文件、不启用 pager，也不在运行时探测 revision 是否存在；revision 错误由 Windows Git 原样返回。

#### 6.10.6 决策顺序增量

```text
parse global argv and classify protected family before any backend
resolve filesystem/workspace and authoritative repository paths

if Windows mount and family is diff/modified-files:
    if protected root, non-project or unresolved: deny
    if main/strict-linked worktree is not supported: deny
    if semantic environment or global config shape is unsafe: deny
    parse subcommand into typed model
    if any token is unknown, ambiguous or unsupported: deny
    convert every typed path; if any conversion/containment check fails: deny
    exec fixed Windows Git with rebuilt argv

if WSL-native ordinary worktree and command is known builtin:
    exec fixed Linux Git

never route a rejected Windows protected family to Linux Git
```

`--no-index` 即使在非工程目录也固定以 `unsupported_no_index_diff` 拒绝；guard 不承担任意两个文件系统路径的跨平台比较。需要该能力的调用者应显式使用未被本 PATH 门禁承诺覆盖的工具，并自行承担扫描成本。

#### 6.10.7 原因特定 deny 契约

继续使用第 6.9 节单行格式、stdout 空、rc128、backend=0 的契约，但 `hint` 不再使用统一泛化文本。新 reason 与固定英文 hint 至少包含：

| reason | hint |
|---|---|
| `unsupported_windows_diff_shape` | `use a documented common diff shape and place pathspecs after --` |
| `unsupported_diff_option` | `remove the unsupported option or use a documented allowlisted option` |
| `unknown_diff_option` | `remove the unknown option and retry with an allowlisted diff shape` |
| `ambiguous_diff_operand` | `use at most two revisions and place every pathspec after --` |
| `non_project_diff_scan` | `run the command inside a Git worktree` |
| `unsupported_no_index_diff` | `--no-index is not supported by this guard` |
| `outside_worktree_path` | `limit every pathspec to the current worktree` |
| `unsupported_diff_output` | `write output through the caller instead of a Git output option` |
| `external_diff_disabled` | `remove external diff or textconv settings and retry` |
| `unsafe_git_environment` | `unset Git semantic override variables and retry` |
| `unsafe_git_config` | `remove Git config overrides and retry` |
| `invalid_gitfile` | `repair the linked-worktree gitfile before retrying` |
| `unsupported_windows_worktree` | `run from a supported main or linked Windows worktree` |
| `unsupported_windows_path` | `use a path under the current Windows-mounted worktree` |
| `unsupported_interactive_diff` | `use a non-interactive diff output mode` |
| `bridge_dependency_unavailable` | `keep the guard disabled until the Windows bridge is repaired` |

reason 选择必须取最具体且最早可判定的失败，不能把 unknown option 全部降级成 generic shape。option 或 mode subject 只保留 option 名，不包含 attached value；清洗后仅允许 `[A-Za-z0-9_.-]`，最长 80 bytes。cwd 沿用现有有界清洗。stderr 不打印完整 argv、revision、pathspec、环境值、Windows backend 路径或任何 bypass 建议。

示例：

```text
[wsl-git-scan-guard] action=deny reason=ambiguous_diff_operand mode=diff cwd=/mnt/e/work/repo rc=128 hint="use at most two revisions and place every pathspec after --"
```

对机械调用，该格式提供稳定非零结果；对 AI 调用，reason 与 hint 足以指导它改为 `git diff -- <pathspec>`、删掉未批准 option、缩小到当前 worktree，或停止重试。相同 argv 重试仍由既有 audit suppression 聚合，不额外污染 stderr。

#### 6.10.8 后续 allowlist 扩展规则

新增 option 或 operand 形状必须同时满足：

1. 能在不调用 Git 的前提下唯一解析语义与取值边界。
2. 所有路径字段能进行 containment 与 WSL/Windows 转换。
3. 不启用 external helper、textconv、pager、交互或任意输出文件写入。
4. runtime 正例、每类近似负例、Windows argv、字节/rc 和 backend spawn count 均有测试。
5. `runtime-readme.txt` 与本文同步更新。
6. 实施阶段真实仓库出现的新调用形状先按 deny 处理；只有完成分析和上述证据后才扩展，不因 AI 或 Codex UI 升级临时放宽。

## 7. 实现注意事项与风险控制

1. 必须先分类全部保护族，再匹配 bridge allowlist。
2. 运行时只使用配置中的绝对 backend，不使用 `command -v git`。
3. root-owned runtime 不执行用户可写脚本；唯一 source 依赖是固定路径、manifest-owned、预先通过 `secure_file` 的 `git-diff-policy.sh`，用户入口仍只绝对转发。
4. Bash argv 必须以数组原样传递，不得 `eval`。
5. stdout TTY 只是 mode 条件，不代表人工调用。
6. v1 不 bridge Windows linked worktree；diff 扩展只按第 6.10.4 节承接严格 linked-worktree layout，submodule、symlink 和其他 `.git` 文件仍拒绝。
7. 真实大仓库禁止 direct Linux `status` 或受保护 diff 家族；`timeout` 不能保证终止不可中断 I/O。
8. 真实仓库验收的 Linux backend 必须替换为立即失败的 sentinel。
9. enabled 原状态在测试前记录，失败、INT、TERM 后恢复。
10. 新增精确 mode 必须有唯一名称和精确 argv；新增 common diff 形状必须有 typed grammar、近似负例、Windows argv、字节/rc 测试和文档更新。
11. 如果目标应用显式执行 `/usr/bin/git`，结论是“PATH 门禁未覆盖”，不能推断为恶意绕过。
12. 整个安装器不得由 sudo 启动，否则 HOME、UID 和 profile 归属会错误。
13. profile 修改后必须启动新的登录环境并完整重启目标应用。
14. Linux Git 系统更新导致 backend hash/version 变化时，status 报 mismatch；保持 disabled 或先 disable，再由同一部署包重装刷新快照后重新验收。
15. audit 是诊断辅助，失败不得改变 deny 结果；不得把 audit 写入系统 runtime 或源包。
16. diff 参数既可能是 revision 也可能是 path；只通过强制 `--` 后 pathspec 和有界 endpoint 数量消除歧义，不调用 Git 猜测对象类型。
17. `/mnt/<drive>` 转换本身不难，风险在于识别哪些 token 真的是路径；只转换 typed path，不扫描或重写普通字符串、revision、option value。
18. Codex UI 命令模板不受本包控制；升级后的新形状会稳定 deny。清晰 hint 用于调用者自行收敛命令，但不是自动放行机制。
19. 实施反馈可以调整 allowlist 和任务，但不能削弱保护根、backend=0 deny、未知形状不回落 Linux、默认 disabled 四个安全不变量。
20. source library 增加了完整性依赖；policy 缺失、可写、symlink、函数不完整或产生顶层副作用都按 rc126 失败，不能绕过加载、静默退回 v1 或改走 Linux Git。

## 8. 任务拆分

### 8.1 v1 已完成基线

#### TASK-001：建立部署包骨架与必需文件清单

- Task Readiness：Ready
- 实施结果：已完成。
- 对应 change point：第 4.3.1 节目录、文件职责和 LF 规则。
- Task 责任边界：交付结构。
- 依赖任务：无。
- 局部验证方式：根层只有主文档；所有必需文件存在；所有 `.sh` 为 LF。

#### TASK-002：实现 lifecycle 公共库和确定性标识

- Task Readiness：Ready
- 实施结果：已完成。
- 对应 change point：第 5.2 节 hash、releaseId、installationId、`manifest-helper.py`、JSON 原子写、锁和安全路径 helper。
- Task 责任边界：安装数据契约。
- 依赖任务：任务 1。
- 局部验证方式：相同 payload 的 releaseId 稳定；target/内容/mode 任一变化导致 installationId 变化；恶意路径拒绝。

#### TASK-003：实现 backend 发现、严格配置和 builtin 快照

- Task Readiness：Ready
- 实施结果：已完成。
- 对应 change point：第 4.3.5 节 Linux/Windows 验证、配置 schema、内建命令生成。
- Task 责任边界：运行依赖固化。
- 依赖任务：任务 2。
- 局部验证方式：有效 backend 生成确定配置；伪造 Git、超时、空/重复/非法 builtin 输出和未知配置键均失败。

#### TASK-004：实现系统薄入口

- Task Readiness：Ready
- 实施结果：已完成。
- 对应 change point：第 4.3.3 节 root-owned guard 校验与绝对 exec。
- Task 责任边界：系统入口。
- 依赖任务：任务 1。
- 局部验证方式：guard 缺失、owner/mode 错误时 rc126/backend=0；有效时 argv 完整一致。

#### TASK-005：实现用户薄入口与 PATH 激活器

- Task Readiness：Ready
- 实施结果：已完成。
- 对应 change point：第 4.3.3-4.3.4 节绝对转发、固定 HOME 路径、PATH 去重前置。
- Task 责任边界：用户入口。
- 依赖任务：任务 1。
- 局部验证方式：重复 source 后新 bin 恰好一份且在首位；系统入口无效时不直连 backend。

#### TASK-006：实现 profile 与用户 manifest 生命周期

- Task Readiness：Ready
- 实施结果：已完成。
- 对应 change point：第 4.3.4、5.2 节 profile 选择、备份、EOL/mode、block 编辑和 user manifest。
- Task 责任边界：profile 生命周期。
- 依赖任务：任务 2、任务 5。
- 局部验证方式：隔离 HOME 首装/重装/卸载 block 为 1/1/0；残缺标记拒绝；所有非本包内容 bytes 不变。

#### TASK-007：实现 argv、保护族和已知命令分类

- Task Readiness：Ready
- 实施结果：已完成。
- 对应 change point：第 6.2、6.4、6.6 节。
- Task 责任边界：命令分类算法。
- 依赖任务：任务 3。
- 局部验证方式：表驱动断言 family、mode、有效 cwd 与 reason；分类阶段 backend=0。

#### TASK-008：实现有界文件系统与工作区分类

- Task Readiness：Ready
- 实施结果：已完成。
- 对应 change point：第 6.3 节保护根、Windows/WSL、main/special/non-project/unresolved。
- Task 责任边界：路径分类算法。
- 依赖任务：任务 7。
- 局部验证方式：根、挂载根、盘根、主工作树、非工程、`.git` 文件/symlink 和坏 cwd 全覆盖。

#### TASK-009：实现三个 Windows bridge mode

- Task Readiness：Ready
- 实施结果：已完成。
- 对应 change point：第 6.5、6.8 节精确 matcher、环境门禁、路径转换和 NUL 透传。
- Task 责任边界：Windows 接口桥接。
- 依赖任务：任务 3、任务 7、任务 8。
- 局部验证方式：fake Windows backend argv 精确；近似形状 backend=0；三种合成输出逐字节一致。

#### TASK-010：实现四态 guard、deny 与 audit

- Task Readiness：Ready
- 实施结果：已完成。
- 对应 change point：第 6.1、6.7、6.9 节 runtime 预检、disabled/Linux/bridge/deny 和有界 audit。
- Task 责任边界：运行决策编排。
- 依赖任务：任务 4、任务 7-9。
- 局部验证方式：四态矩阵；deny 与内部错误 backend=0；允许分支只启动一个 backend；audit 失败不改变结果。

#### TASK-011：实现系统/用户事务安装与测试隔离

- Task Readiness：Ready
- 实施结果：已完成。
- 对应 change point：第 5.1-5.4 节 CLI、两阶段 staging、manifest、默认 disabled、test-root、故障注入和回滚。
- Task 责任边界：安装事务。
- 依赖任务：任务 2-6、任务 10。
- 局部验证方式：dry-run 零写入；首次安装、相同安装 unchanged、受管替换和所有故障点恢复通过；无 root-owned 用户文件。

#### TASK-012：实现 status 与唯一启停开关

- Task Readiness：Ready
- 实施结果：已完成。
- 对应 change point：第 5.5 节稳定字段、双 PATH、strict、enable/disable。
- Task 责任边界：运行状态管理。
- 依赖任务：任务 11。
- 局部验证方式：两条解析分别命中用户/系统入口；任一完整性异常不能启用；enable smoke 失败自动撤销 marker；manifest 损坏时仍能紧急禁用。

#### TASK-013：实现 manifest 限定卸载

- Task Readiness：Ready
- 实施结果：已完成。
- 对应 change point：第 5.6 节 profile、用户文件、系统文件和备份保留顺序。
- Task 责任边界：卸载事务。
- 依赖任务：任务 11、任务 12。
- 局部验证方式：卸载后本包 block 为 0、系统 Git 不变、audit/备份保留；人工修改文件时拒绝强删。

#### TASK-014：实现 runtime 与 profile 单元测试

- Task Readiness：Ready
- 实施结果：已完成。
- 对应 change point：第 6 节决策矩阵、第 4.3.4 节 profile 生命周期。
- Task 责任边界：隔离验证。
- 依赖任务：任务 6-10。
- 局部验证方式：fake backend spawn count、argv、stdout/stderr/rc、NUL bytes 和 profile bytes 全部可判定。

#### TASK-015：实现单一整包发布门禁

- Task Readiness：Ready
- 实施结果：已完成。
- 对应 change point：第 9.1 节全部 gate，包括 test-root 真安装、故障恢复、幂等重装、卸载和无残留。
- Task 责任边界：发布验证。
- 依赖任务：任务 11-14。
- 局部验证方式：成功仅输出一次 `package_validation=passed` 与 `deployment_ready=yes`；任一 gate 失败非零且不得输出 ready。

#### TASK-016：固化运行说明与目标机验收步骤

- Task Readiness：Ready
- 实施结果：已完成。
- 对应 change point：`templates/runtime-readme.txt` 与第 9.5-9.7 节安装命令、双入口、真实仓库 sentinel、性能和启用步骤。
- Task 责任边界：目标机交付。
- 依赖任务：任务 15。
- 局部验证方式：runtime readme 与实际 CLI/字段一致；包级门禁验证验收步骤所依赖的命令存在。指定目标机达到 `runtime-accepted` 仍由部署者在目标机执行，不属于源包发布状态。

#### TASK-017：实现真实仓库隔离验收命令

- Task Readiness：Ready
- 实施结果：已完成。
- 对应 change point：第 5.1、9.6-9.7 节的显式仓库参数、release 一致性、双入口逐字节对比、Linux sentinel 和 nearest-rank p95。
- Task 责任边界：目标机验证。
- 依赖任务：任务 12、任务 15、任务 16。
- 局部验证方式：`--help` 零写入；生产 enabled 非 disabled、release 不一致、非 Windows 主工作树和越界采样参数均拒绝；有效仓库只在 test-root 启用 guard，最终输出 `runtime_acceptance=passed` 且 `real_linux_sentinel_count=0`。

### 8.2 diff 扩展实施任务与状态

#### TASK-018：实现 diff typed parser 与 common allowlist

- Task Readiness：Ready
- 实施结果：已完成。
- 对应 change point：新增 `scripts/runtime/git-diff-policy.sh` 的 `wsg_diff_classify`、`wsg_diff_parse` 与 reset/model definitions，落实第 4.3.7、6.10.1-6.10.3 节。
- Task 责任边界：算法/规则。
- 依赖任务：任务 7、任务 10。
- 局部验证方式：表驱动覆盖每个批准 option/endpoint、`--` pathspec、互斥/重复/未知/歧义形状；parser 阶段 Linux/Windows spawn count 均为 0。

#### TASK-019：实现 Windows path 与严格 linked-worktree 解析

- Task Readiness：Ready
- 实施结果：已完成。
- 对应 change point：`scripts/runtime/git-diff-policy.sh` 的 `wsg_diff_resolve_worktree`、typed path containment/conversion-request helper；落实第 6.10.4 节。
- Task 责任边界：接口桥接。
- 依赖任务：任务 18、任务 8。
- 局部验证方式：main/linked worktree、绝对/相对 pathspec、空格/非 ASCII、同盘/跨盘、越界、坏 gitfile、submodule/symlink 均有正负例；失败 backend=0。

#### TASK-020：重建 Windows diff argv 并封闭保护族路由

- Task Readiness：Ready
- 实施结果：已完成。
- 对应 change point：`git-diff-policy.sh::wsg_diff_build_windows_args`，以及 `git-scan-guard.sh` 的 fixed policy 完整性/加载、对 policy-approved path 的固定 `wslpath` 调用、当前 `windows_bridge` 与最终路由分支；落实第 4.3.7、6.1、6.10.5-6.10.6 节。
- Task 责任边界：过程/生命周期。
- 依赖任务：任务 18、任务 19、任务 9。
- 局部验证方式：四个新增家族的批准形状只启动一次 fake Windows backend；固定前缀、gitdir/worktree/cwd、suppression option 和 pathspec argv 精确；所有未批准 Windows 形状绝不启动 Linux backend。

#### TASK-021：实现原因特定 deny 诊断

- Task Readiness：Ready
- 实施结果：已完成。
- 对应 change point：`git-diff-policy.sh::wsg_diff_hint_for_reason`，以及 `git-scan-guard.sh` 的 `sanitize_field`、`audit_deny`、`deny` 与 reason 选择点；落实第 6.10.7 节。
- Task 责任边界：兼容性/告警。
- 依赖任务：任务 18、任务 20。
- 局部验证方式：每个 reason 的 stdout=0 bytes、stderr=1 line、rc128、backend=0；hint 与 reason 固定映射，subject 清洗/截断，不泄露 argv、值或 bypass。

#### TASK-022：新增 diff policy 单测并扩展 runtime 集成测试

- Task Readiness：Ready
- 实施结果：已完成。
- 对应 change point：新增 `tests/test-diff-policy.sh` 的 parser/resolver/builder/hint 表驱动测试；扩展 `tests/test-runtime.sh` 的 fake backend、`assert_deny_no_spawn`、policy integrity 和三-mode 之后的新矩阵。
- Task 责任边界：测试契约。
- 依赖任务：任务 18-21。
- 局部验证方式：policy test 不启动 backend，覆盖 reset/返回码/model/hint；runtime test 覆盖 main/linked、四个家族、policy 缺失/可写/symlink、allowlist、近似负例、环境、NUL/非 ASCII、backend argv/stdout/stderr/rc/spawn count；v1 用例零回归。
- 拆分说明：两个文件同属一个测试契约、共享任务 18-21 的完成前提，并由任务 23 的同一 validator gate 聚合；policy test 负责纯规则定位，runtime test 负责加载与 backend 集成。

#### TASK-023：扩展 builtin、安装状态与包级发布门禁

- Task Readiness：Ready
- 实施结果：已完成。
- 对应 change point：`manifest-helper.py::REQUIRED_FILES`，`install-guard.sh` 的 managed targets/staging/snapshot/system specs/builtin 要求，`guard-status.sh` 的 `diff_policy_status`，以及 `tests/validate-package.sh` required-files/mode/gate/output。
- Task 责任边界：发布验证基础设施。
- 依赖任务：任务 22、任务 3、任务 15。
- 局部验证方式：policy 进入 release/installation ID、system manifest、rollback/status/uninstall，安装目标与 manifest mode 均为 `0644` 且不可执行，validator 对 source-only 文件免除 package executable 要求；缺少任一受保护 builtin 时安装/status 失败；旧三-mode gate 不能单独输出 ready；所有新 gate 通过后才输出一次 `deployment_ready=yes`。

#### TASK-024：扩展实施阶段真实仓库验收命令

- Task Readiness：Ready
- 实施结果：已完成。
- 对应 change point：`scripts/manage/accept-runtime.sh` 的 repo preflight、`capture_direct`、`capture_guard`、采样矩阵与结果字段。
- Task 责任边界：验证基础设施。
- 依赖任务：任务 20、任务 23、任务 17。
- 局部验证方式：CLI `--help` 与 synthetic fixture 零生产写入；主/linked worktree common diff 输出逐字节一致，Linux sentinel 始终为 0；真实目标机执行推迟到任务 26。

#### TASK-025：同步运行说明与计划契约

- Task Readiness：Ready
- 实施结果：已完成。
- 对应 change point：`templates/runtime-readme.txt` 的支持矩阵/reason/hint/调用建议/验收步骤，以及本文实施反馈涉及的对应章节。
- Task 责任边界：兼容性/告警。
- 依赖任务：任务 21、任务 23、任务 24。
- 局部验证方式：文档中的命令、reason、gate、状态和实际脚本逐项一致；不存在“旧 validator 通过即代表 diff ready”或“拒绝后回落 Linux”的表述。

#### TASK-026：实施阶段实机验收与方案反馈

- Task Readiness：Ready
- 实施结果：已完成。
- 对应 change point：第 5.8、9.9 节；执行时按结果修正 runtime/tests/readme，并同步更新本文中受影响的通用规则。
- Task 责任边界：验证。
- 依赖任务：任务 23-25。
- 局部验证方式：按第 9.9 节取得 release 一致、双入口、主/linked worktree、安全拒绝、Linux sentinel、字节与 p95 证据；问题完成分类和回写后才允许目标机声明 `runtime-accepted`。若暴露通用实现/设计缺陷，则撤销源包 ready 结论，修正并重跑包级 gates。
- 当前状态：`passed`。包级 31 个 gate 与 deployment-ready 收据通过；目标机 20 样本真实 acceptance、双入口/拒绝/sentinel/状态不变证据、最终 enable、strict status 和实际双入口 smoke 均通过，状态为 `runtime-accepted`。当前机器没有现成 linked worktree，linked 实机证据按条件不适用处理，不替代真实 Git linked fixture 的包级 gate。

覆盖检查：v1 的双入口、profile、配置/backend 和既有 lifecycle 由任务 1-17 保持；新增 policy/parser、路径/gitfile、policy 加载与保护族路由、deny 提示、policy/runtime tests、required-files/manifest/install/status/uninstall gate、acceptance、文档和实机反馈分别由任务 18-26 承接。调用者识别、Codex UI 干预、完整 diff 语法、更多 runtime library、第二套管理/验收脚本、`/usr/bin` 改造和本轮实机操作明确排除。

## 9. 验证与回归检查

### 9.1 包级发布门禁（v1 + diff 扩展）

validator 已聚合 v1 回归与第 9.9 节 diff gates；只有下面命令以最终源包内容完整通过，`--deployment-ready` 才具备当前实现的发布判定权。它只使用临时 test-root、fake backend 与合成仓库，不安装或启用生产 guard。

```sh
cd issues/wsl-local-bin-git-scan-guard
bash tests/validate-package.sh --deployment-ready
```

validator 按固定顺序执行并输出每个 gate：

```text
gate_root_layout=passed
gate_required_files=passed
gate_syntax_and_eol=passed
gate_acceptance_cli=passed
gate_runtime_unit=passed
gate_diff_policy_unit=passed
gate_diff_policy_source_only=passed
gate_diff_policy_integrity=passed
gate_diff_parser_matrix=passed
gate_diff_path_conversion=passed
gate_diff_linked_worktree=passed
gate_diff_deny_contract=passed
gate_diff_windows_argv=passed
gate_diff_no_linux_fallback=passed
gate_validator_failure_contract=passed
gate_profile_lifecycle=passed
gate_synthetic_three_mode_byte_comparison=passed
gate_synthetic_common_diff_byte_comparison=passed
gate_installer_dry_run=passed
gate_test_root_install=passed
gate_manifest_permissions_status=passed
gate_diff_policy_lifecycle=passed
gate_diff_policy_integrity_rejection=passed
gate_failure_auto_rollback=passed
gate_idempotent_install=passed
gate_enable_disable=passed
gate_layered_uninstall=passed
gate_no_artifacts=passed
package_validation=passed
deployment_ready=yes
```

具体要求：

- 必需文件完整，根层只有主文档，shell/Python 为 LF，`bash -n`、profile/activate 的 `dash -n` 与 `PYTHONPYCACHEPREFIX=<temp> python3 -m py_compile` 通过，无 `eval`。
- dry-run 的系统、HOME、profile、backup、state 写入计数均为 0。
- test-root 首装后文件、owner、mode、hash、两份 manifest 和 strict status 一致。
- 每个故障注入点恢复安装前 bytes、mode、owner、profile 和 enabled。
- 相同重装输出 unchanged 且 manifest timestamp 不变。
- 卸载只删除 manifest-owned 文件，测试临时目录外零写入。
- 成功或失败都不在源包留下 manifest、日志、cache、`__pycache__` 或临时文件。

### 9.2 runtime 负例矩阵

本节先保留 v1 回归集合；diff 增量见第 9.9 节。

- `-C /`、`-C /mnt`、`-C /mnt/<drive>` 的 status/untracked。
- Windows 非工程目录、special worktree 和未批准的 `status --porcelain`。
- 三个 mode 的任一参数换序、删减、增加或值变化。
- 未知全局选项、缺值 `-C`、坏 cwd、临时 alias、未知或外部子命令。
- 第 6.6 节每个 Git 语义环境覆盖。
- 配置缺失、builtin 快照损坏、guard 可被普通用户写入、backend 不可用。

deny 例统一断言 Linux/Windows spawn count 都为 0、stdout=0 bytes、stderr=1 line、rc128；内部错误为 rc126。

### 9.3 runtime 正例与输出一致性

本节先保留 v1 三-mode 字节契约；diff 增量见第 9.9 节。

- 从用户入口和系统入口发起同一请求，decision、backend argv、stdout、stderr 和 rc 完全一致。
- disabled 与 WSL-native known builtin 只调用 fake Linux backend。
- Windows 普通主工作树三个 mode 只调用 fake Windows backend。
- 合成仓库包含 tracked clean/modified、untracked、ignored、空格和非 ASCII 文件名、attributes 与 ignore。
- 三个 mode 都满足：

```text
Linux Git output == Git for Windows output == isolated guard output
```

用 `cmp` 或 hash 比较；NUL 输出不得存入 shell 字符串。

### 9.4 profile 与安装回归

- 空 profile、LF profile、CRLF profile、无末尾换行、已有无关 block、顶层 `return`、顶层 `exec`、残缺本包标记。
- 首装/重装/卸载的本包 block 数为 1/1/0；除本包 block 和必要分隔外，所有原内容逐字节一致。
- activate 重复加载后 `~/.git-hook/bin` 恰好一份且位于最前，不删除其他 PATH 项。
- unmanaged 目标冲突、manifest mismatch、不同 UID、整体 sudo 启动均失败且零接管。

### 9.5 目标机最小安装验收（实施阶段）

本轮不执行。该安装/双入口基线在 diff 实施时仍需通过。

```sh
bash scripts/manage/install-guard.sh --dry-run
bash scripts/manage/install-guard.sh
bash scripts/manage/guard-status.sh --strict
```

安装由普通用户启动。安装后开启新登录 shell 并完整重启目标应用，至少满足：

```text
system_manifest_status=ok
user_manifest_status=ok
manifest_pair_status=ok
profile_block_count=1
profile_block_status=ok
profile_path_resolution=$HOME/.git-hook/bin/git
profile_chain_active=yes
standard_path_resolution=/usr/local/bin/git
system_chain_active=yes
builtin_commands_status=ok
diff_policy_status=ok
linux_backend_status=ok
windows_backend_status=ok
enabled=no
runtime_status=ok
```

任一项错误都不允许启用。

### 9.6 真实仓库安全验收入口（目标机执行）

验收命令已经扩展为 v1 三-mode 加四个 common diff mode，并支持严格解析通过的 Windows main/linked worktree。

真实仓库路径由部署者显式传入，不硬编码机器路径：

```sh
bash scripts/manage/accept-runtime.sh \
  --repo /absolute/path/to/repository-a \
  --repo /absolute/path/to/repository-b \
  --samples 20 \
  --p95-ms 2000
```

命令要求生产 guard 仍为 disabled，且当前源包 release 与安装 release 一致。它在临时 HOME 与 test-root 中安装并启用同 release guard，使用真实 Git for Windows 与只允许版本/内建命令探测的 Linux sentinel。真实仓库不会被写入配置，也不会直接运行受保护的 Linux `status/diff`。验收只比较：

```text
direct Git for Windows output == safe guard output
safe guard Linux sentinel count == 0
```

禁止 direct Linux 受保护扫描。Windows main worktree 的 `status-tracked`、`status-full`、`untracked-files`、`diff`、`diff-files`、`diff-index`、`ls-files -m` mode 各采样至少 20 次，linked worktree 只采样四个已支持 common-diff mode；系统入口与用户入口交替覆盖，nearest-rank p95 小于 2000 ms。少于 20 个样本时 nearest-rank p95 等于最大值，只能用于快速诊断，不能作为目标机性能完成证据；失败时保持 disabled，不放宽 matcher。

### 9.7 启用与最终标准

包级字段已经包含第 9.9.1 节 gates；仍必须取得任务 26 的 diff/linked-worktree 真实证据，缺少该证据时不得启用并声明 `runtime-accepted`。

记录 enabled 原状态；包级门禁、双 PATH、隔离矩阵、合成仓库和真实仓库通过后运行 `enable-guard.sh`。失败、INT、TERM 恢复原 enabled 状态。

```text
package_validation=passed
deployment_ready=yes
release_id_match=yes
installation_id_match=yes
runtime_permissions=ok
install_dry_run_writes=0
fault_rollback=passed
idempotent_install=passed
profile_block_count=1
profile_unrelated_content_unchanged=yes
profile_path_resolution=$HOME/.git-hook/bin/git
standard_path_resolution=/usr/local/bin/git
dual_entry_decision_parity=passed
deny_backend_spawn_count=0
diff_policy_status=ok
synthetic_three_mode_byte_comparison=passed
real_direct_windows_safe_guard_comparison=passed
real_linux_sentinel_count=0
windows_mode_p95_ms<2000
enabled=yes
runtime_state=runtime-accepted
```

### 9.8 明确不覆盖

- 显式系统 Git、复制后的 Git 和主动 PATH 重排。
- 第 6.10 节 allowlist 之外的 diff 语法和未定义的其他扫描族。
- 上层应用内部不经过 WSL Git 的文件系统扫描。
- 其他 WSL Distribution、容器和远端机器。
- 未接入 profile hook 且 PATH 不含 `/usr/local/bin` 的环境。

### 9.9 diff 扩展验证与实施阶段实机验收

#### 9.9.1 包级必需 gates

任务 23 已扩展 `tests/validate-package.sh --deployment-ready`，在现有 gate 后增加：

```text
gate_diff_policy_unit=passed
gate_diff_policy_source_only=passed
gate_diff_policy_integrity=passed
gate_diff_policy_lifecycle=passed
gate_diff_parser_matrix=passed
gate_diff_path_conversion=passed
gate_diff_linked_worktree=passed
gate_diff_deny_contract=passed
gate_diff_windows_argv=passed
gate_diff_no_linux_fallback=passed
gate_validator_failure_contract=passed
gate_synthetic_common_diff_byte_comparison=passed
```

- policy unit 直接 source `git-diff-policy.sh`，验证 source 零输出/零副作用、五个接口存在、每次 parse reset、返回码/model/reason/hint 和 builder arrays，不启动任何 backend。
- policy unit 验证正式 source 文件加载时零输出；runtime integrity 覆盖 policy 缺失、symlink、owner/mode 不符、可执行位、加载失败和公开函数不完整，enabled 时均为 rc126/backend=0，disabled passthrough 仍不依赖 policy。source 阶段 stdout/stderr 被抑制，避免损坏文件污染 Git 输出。
- policy lifecycle 覆盖两个新增文件进入 required-files/release ID，policy 以 `0644` staging/install/manifest/status/rollback/uninstall，`test-diff-policy.sh` 保持 package-only executable；validator 不再把 source-only library 错误要求为 executable。
- parser matrix 覆盖四个新增家族、每类 allowlist option、endpoint 数量/range、`--` pathspec、unknown/unsupported/ambiguous/no-index/output/helper 负例。
- path conversion 覆盖相对、绝对 `/mnt/<drive>`、空格、非 ASCII、glob、同盘、跨盘、越界和坏路径；只检查 typed path。
- linked-worktree gate 使用合成 gitfile/commondir/backpointer fixture，覆盖有效关系与每类损坏关系，不依赖目标机真实仓库。
- deny gate 对每个新增 reason 断言 stdout=0、stderr=1 line、rc128、两类 backend spawn count=0、固定 hint 与脱敏边界。
- Windows argv gate 断言固定 repository/cwd/config/suppression 参数与 typed token 顺序；原始 `/mnt/<drive>` 路径不得泄漏到 Windows backend argv。
- synthetic comparison 至少覆盖 `diff --name-only`、`diff --name-status`、`diff --stat`、patch、`diff --cached`、1/2/range endpoint、pathspec、`diff-files`、`diff-index`、`ls-files -m/-d/-k -z`；比较 stdout、stderr、NUL 和 rc。
- 任一新增 gate 缺失或失败时，validator 不得输出 `deployment_ready=yes`。这些 gates 全部在临时目录/fake backend/合成仓库中运行，不需要本轮实机验证。

#### 9.9.2 实施阶段目标机验收

任务 24 已完成验收命令扩展；真正部署时由部署者显式传入至少一个 Windows main worktree，存在日常使用的 linked worktree 时再显式加入一个 linked worktree。验收前提仍是生产 guard disabled、源包 release 与安装 release 一致，并在隔离 test-root 中启用同 release guard。

真实仓库验收至少包含：

1. 双入口对同一 common diff 请求得到相同 decision、Windows backend argv、stdout、stderr 和 rc。
2. direct Git for Windows 与 isolated guard 对批准矩阵逐字节一致；NUL 输出使用文件比较，不进入 shell 字符串。
3. 每类未批准形状产生预期 reason/hint，Linux/Windows sentinel 均为 0。
4. 所有批准的 Windows diff 请求满足 `real_linux_sentinel_count=0`，禁止 direct Linux diff/status 作为对照。
5. 按 `accept-runtime.sh --samples <n> --p95-ms <limit>` 的既有 nearest-rank 口径记录各 mode p95；目标机完成证据固定为至少 20 次、2000 ms。少于 20 次时该公式取最大值，只能用于快速功能诊断；不得通过抬高 2000 ms 门槛掩盖稳定慢路径。
6. enabled 原状态在成功、失败、INT、TERM 后均恢复；验收不修改仓库配置、index 或工作树。

本次目标机功能清单沿用任务 26，不建立另一套验收入口；每项由独立 sub agent 执行，发现问题时先由主任务确认改动边界，再在原 sub agent 内修正和重测：

| 功能项 | 状态 | 目标机证据与完成条件 |
|---|---|---|
| FTR-01 安装完整性与 release 对齐 | `passed` | 旧 enabled 安装先禁用，再由当前源包受管替换；strict status rc0，source/installed release 均为 `sha256:<hash-9>`，manifest pair、双 PATH、policy 与 backend 均为 ok，生产 `enabled=no`。 |
| FTR-02 主工作树批准矩阵与 p95 | `passed` | `/mnt/c/example/project-b` 上 7 个 mode 各 10 样本；direct Windows Git 与 isolated guard 的 stdout/stderr/rc 逐样本一致，Linux sentinel=0；p95 分别为 status-tracked 1312 ms、status-full 702 ms、untracked-files 247 ms、diff 562 ms、diff-files 607 ms、diff-index 140 ms、modified-files 545 ms，均小于 2000 ms；结束后 production 仍 disabled。 |
| FTR-03 双入口同请求对照 | `passed` | `accept-runtime.sh` 对每个 repo/mode 的首个样本分别执行 system/user entry，并把两者的 stdout、stderr、rc 各自与同一份 direct Windows Git 结果逐字节比较；其余样本继续交替入口且不把额外 parity 调用计入 p95。`samples=1` 合成验收得到 pair actual/expected=7、system/user capture=7/7；注入 user-entry stderr 差异时验收失败且不输出 parity passed。包级 validator 与新增 gate 均通过。 |
| FTR-04 diff 拒绝与双 backend sentinel | `passed` | unknown option、`--no-index`、output option、三 operand、越界 pathspec 共 5 类拒绝分别走 system/user entry，共 10 次检查；rc128、stdout 空、stderr 精确单行、reason/hint 和双入口输出均一致。隔离 Windows logging wrapper 排除 `--version` 健康检查后，逐 case 的 Windows/Linux backend spawn 增量均为 0；破坏 user-entry 拒绝输出的负例会失败且不输出 passed。包级 validator 与新增 gate 均通过。 |
| FTR-05 状态恢复、最终启用与复核 | `passed` | strict preflight 明细、main 7/linked 4 mode、enabled/config/repo config/index 前后实比及 EXIT/INT/TERM cleanup 合同均通过。目标机 main worktree 20 样本 p95 为 534/669/232/552/544/133/518 ms，全部小于 2000 ms；双入口 bytes/rc、5 类拒绝双 backend 零 spawn、Linux sentinel=0 和状态不变收据完整。最终 enable 成功，strict status 为 ok，system/user 实际 diff hash 一致。 |

当前机器的 `/mnt/c/example/project-b` 与 `/mnt/c/example/tools-repo` 均为 main worktree，且两者 `.git/worktrees` 都为空，没有可用的日常 linked worktree。任务 26 对 linked 实机验收记为条件不适用；支持能力继续由包级 strict linked fixture 证明，不写成已取得真实 linked 证据。

#### 9.9.3 问题反馈与完成判定

- 输出不一致先最小化为具体 option/endpoint/pathspec/worktree fixture；不直接扩大 allowlist。
- parser 或转换不符合本文时修实现和回归；若 Git for Windows 语义表明本文假设错误，则同步修订设计、任务和验证矩阵。
- Codex/AI 新形状继续返回可操作 deny；确认高频、可静态解析且有完整证据后再纳入第 6.10 节。
- 机器专属路径、版本和耗时保留在部署收据；可推广的前置条件、失败 reason、阈值或支持边界回写本文。
- 当前源包实现完成判定是任务 18-25 与 9.9.1 通过，不要求 9.9.2 已运行；目标机 `runtime-accepted` 仍要求任务 26 与 9.9.2 通过。

### 9.10 实施功能串行测试清单（不含生产部署）

本清单是对当前实现进行再次核实和必要补齐的执行顺序，不替代第 9.9.2 节目标机验收。每一项必须由一个单独 sub agent 完成；sub agent 的模型与 reasoning effort 必须继承主任务当前配置，不得降级。每项完成、修正并把确认事实回写本文后先返回主任务，再由主任务创建下一个 sub agent；禁止多个功能项并行修改同一包。

统一规则：

- 每个 sub agent 先审查该项现有测试是否真的覆盖通过条件，再运行测试；缺口只补最小 fixture/assertion，不另建重复测试框架。
- 修改范围严格限于本包；不操作 Git index，不安装或启用生产 `/usr/local`、`/etc`、真实 HOME guard，不用真实大型仓库执行 Linux 受保护扫描。
- test-root、fake backend、合成 Windows 挂载仓库和现有 Git for Windows 可以使用；所有临时数据必须位于包外并在退出时清理。
- 每项状态只允许 `pending`、`passed`、`blocked`。`passed` 必须记录实际命令、结果和必要修改；只看到某个 aggregate gate 名称不等于该功能已通过。
- 若出现本项“严重阻塞条件”，立即标记 `blocked`、保持或恢复 disabled、回写本文并停止后续功能测试。普通断言缺失、错误 reason 或单个 allowlist bug不属于严重阻塞，应在该 sub agent 内最小修正后重测。

| 顺序/状态 | 功能边界 | 权威脚本与证据 | 现有覆盖与必要补充 | 通过条件 | 严重阻塞条件 |
|---|---|---|---|---|---|
| FT-01 `passed` | 包布局、required-files、release mode、语法/EOL、policy source-only 边界和 validator gate 真实性 | `tests/validate-package.sh` 的 static gates；`manifest-helper.py::REQUIRED_FILES`；`install-guard.sh::system_specs`；Git index mode、`bash -n`、`dash -n`、`py_compile` 结果 | **已补齐**：validator 现在自动对账 validator/manifest/install targets 与 mode，并核对 policy Git index/release/install `0644`、测试入口 package-only；policy source 在隔离 HOME/TMPDIR/cwd 中独立验证 rc、stdout、stderr、目录摘要和源文件摘要；runtime/policy 综合测试输出唯一 assertion receipt，validator 逐项计数后才打印细分 gate，并以内置缺失 policy/缺失 receipt 负例确认失败不输出 ready | 必需文件三方一致；policy release/安装 mode 为 `0644`、测试入口为 package-only；source 零输出零写入；每个后续细分 gate 能追溯到实际断言，validator 失败时不输出 ready | validator 在缺失必需断言或被故意破坏的核心文件下仍输出 `deployment_ready=yes`，或静态检查会写生产/源包状态 |
| FT-02 `passed` | protected-family 分类、四个子命令 typed parser、完整 common option/endpoint/`--` grammar、reset 与 reason/hint 映射 | `tests/test-diff-policy.sh` parser/hint cases；`git-diff-policy.sh::{wsg_diff_classify,wsg_diff_parse,wsg_diff_hint_for_reason}` | **已补齐**：表驱动矩阵逐项覆盖第 6.10.3 的所有批准 token/form、0/999/1000 与非法值边界、重复/patch 互斥、四命令 endpoint/`--` grammar、selector long form 和必要 short cluster、禁止项最具体 reason、显式 reset 序列，以及 16 个 diff reason、既有 reason 和未知 reason 的 hint 行为；backend helper probe 为 0 | 每个批准 token 至少一正例和必要边界；每类禁止 token 得到最具体 reason；连续 parse 无状态泄漏；纯 policy 测试 backend spawn=0 | 任一未知/歧义 Windows protected shape被 parser批准，或 parser 测试启动 backend/写入生产状态 |
| FT-03 `passed` | main/linked worktree、gitfile/commondir/backpointer、同盘与 containment、相对/绝对 pathspec 转换请求 | `tests/test-diff-policy.sh` resolver/path cases；`wsg_diff_resolve_worktree`、`wsg_diff_validate_pathspecs`；合成 `/mnt/<drive>` fixture | **已补齐**：main 与严格 linked 正例之外，逐项覆盖 `.git`、`commondir`、backpointer 的多行/控制字符/缺失，缺失 admin、错误 backpointer、错误 admin parent、跨盘 admin、marker/admin symlink、submodule，以及相对/绝对、空格、非 ASCII、glob、控制字符、跨盘、越界、symlink escape 和不存在但可词法规范化的绝对 pathspec；policy 现在按稳定 ID/原始顺序输出仅含 worktree/gitdir/cwd 与已通过 containment 的绝对 pathspec conversion request set，任一路径拒绝时 request set 保持为空 | 仅严格 main/linked 关系通过；每个 typed path 的分类、规范化、request ID/顺序和拒绝 reason 可判定；不调用 Git | 越界、跨盘、symlink 或损坏 gitfile 被放行到 bridge，或 resolver 递归扫描仓库/调用 backend |
| FT-04 `passed` | enabled/disabled 完整性边界、配置/backend/policy 加载、双入口绝对转发 | `tests/test-runtime.sh` integrity cases；`git-entry.sh`、`user-git-entry.sh`、`git-scan-guard.sh`；fake spawn log | **已补齐**：disabled 在 Windows Git、`wslpath`、builtin、policy 全部缺失时仍通过固定绝对 Linux backend 原样传递含空串/空格/非 ASCII argv、NUL stdout/stderr 与非零 rc，PATH spoof 未启动；配置、enabled、builtin、policy 的 symlink/owner/unsafe mode，Linux/Windows/`wslpath` backend 损坏，policy executable/unreadable/source 输出/source 失败及六个实际依赖函数逐项缺失均有精确收据；双入口缺失/递归和 system-entry/guard hardlink recursion 均 rc126。修正了悬空 enabled symlink 被误判 disabled，以及缺失内部 reset 时非标准失败两处普通完整性 bug | disabled 只启动固定 Linux Git；enabled 依赖损坏均 rc126、stdout 0、stderr 1 行、backend 0；入口 argv/rc/bytes 不变 | enabled 完整性失败仍启动任一 backend，或 disabled/policy 失败绕到非固定 backend |
| FT-05 `passed` | Windows protected family 路由、fail-closed、reason-specific deny、语义环境和 Linux fallback 封闭 | `tests/test-runtime.sh` fake-backend matrix；spawn/stdout/stderr/rc/audit 证据 | **已补齐**：批准的三个 v1 mode 与四个 diff family 均逐调用断言 Windows=1/Linux=0，WSL-native known builtin 与 native diff 固定 Linux=1/Windows=0；16 个新增 reason、25 个 semantic Git env 对 protected diff、三类保护根、non-project、unsupported mount、special/linked worktree 均验证双 backend=0、stdout 0、stderr 精确一行、rc128、固定 hint 和 sentinel 不泄漏；相同 audit key 在窗口内只写一行，不同 key 追加，audit lock 写失败保持同一 deny 契约。测试发现并修正 audit fd 重定向失败额外污染 stderr 的普通诊断 bug | 批准形状 Windows=1/Linux=0；拒绝形状双 backend=0、stdout 0、stderr 恰一行、rc128、hint 固定且无 argv/value 泄漏；WSL-native known builtin 仍按规格走 Linux | 任一未批准 Windows protected 请求启动 Linux Git，或 deny 分支启动 backend/伪造成功 |
| FT-06 `passed` | Windows argv typed rebuild、固定前缀、显式 target pair、pathspec 转换、双入口与输出/退出码透传 | `tests/test-runtime.sh` args/spawn logs；`tests/validate-package.sh` synthetic comparison；fake Windows backend 的逐 token/逐字节收据 | **已补齐**：fake Windows backend 以 NUL-delimited receipt 保存真实 argv；四个批准 family 逐数组断言固定 repository/cwd/config prefix 与 typed token 顺序，调用方重复 suppression 只保留固定单份；绝对/相对 target pair 正例及缺项、错误 gitdir、错误 worktree 负例均绑定 backend spawn；两个包含空格/非 ASCII 的绝对 pathspec 全部转换且原始 WSL path 零泄漏，相对 glob pathspec 原样；同一非零请求经系统/用户入口得到完全相同 argv、stdout、stderr 和内嵌 NUL 收据 | 每个批准 family 精确 Windows argv 等于期望数组，只 spawn 一次；绝对 pathspec 全转换、相对 pathspec原样；stdout/stderr/NUL/rc逐字节透传；两入口结果一致 | argv 中泄漏未经批准的 WSL 绝对路径/原始未知 token，或 bridge 同时/随后启动 Linux backend |
| FT-07 `passed` | profile 选择与 bytes/EOL、PATH 激活幂等、用户/系统入口链 | `tests/test-profile-lifecycle.sh`；`manifest-helper.py` profile helpers；`guard-status.sh` 两条 PATH resolution | **已补齐**：空/LF/CRLF/no-newline、顶层 return/exec、partial marker、多个完整旧 block 均按独立期望逐字节校验；nested/orphan/unterminated marker 在 plan/install 前拒绝且零写入；profile 选择优先级与 symlink 拒绝、首装/重装/卸载 block 1/1/0、activate 重复 source、用户入口到系统入口的 argv/stdout/stderr/rc 透传及失效 rc126、status 的健康双 chain 与 profile/system/marker 负例均有收据。测试发现并修正 activate 丢失尾部空 PATH 项及 status 未识别 marker 逆序两处普通缺陷 | 首装/重装/卸载 block 1/1/0；非本包 bytes 除必要分隔外不变；PATH 仅一份且首位；两条 chain 指向预期入口 | profile 修改越出 managed block/损坏原内容且无法从备份恢复，或用户入口绕过系统入口直连 backend |
| FT-08 `passed` | diff policy 的最小管理生命周期：test-root 首装、manifest/install `0644`、默认 disabled、strict status、篡改拒绝、代表性回滚与卸载 | `tests/validate-package.sh` lifecycle 段；`install-guard.sh`、`guard-status.sh`、`enable-guard.sh`、`uninstall-guard.sh`；policy bytes/mode/manifest/enabled 收据 | **已补齐并收敛**：首装后 policy 与源文件逐字节一致、manifest mode 为 `0644`、实际 mode 精确 `0644` 且不可执行，strict status 为 ok 且 disabled；内容篡改后 status 与 enable 均拒绝且 marker 不存在；`system_publish` 代表性故障恢复 policy、双 manifest 与 disabled；卸载删除 policy/manifest 并保留系统和用户 unmanaged 内容、profile 原文与备份。既有 dry-run、五故障点、unchanged、启停和分层卸载回归继续保留，但本项不扩展为通用 installer 极端矩阵 | policy 安装/manifest/status/rollback/uninstall 闭环可判定；损坏不可启用；失败恢复原 policy；卸载不删除 unmanaged 内容 | policy 损坏后仍可启用，代表性发布故障不能恢复 policy，或卸载越过 manifest 范围删除 unmanaged 内容 |
| FT-09 `passed` | 最终整包 validator、ready 输出与非生产边界复核 | `tests/validate-package.sh --deployment-ready` 完整输出；validator 临时 test-root/fake backend/合成仓库；`accept-runtime.sh --help` 和无需真实仓库的参数/preflight 负例 | **已通过**：FT-01 至 FT-08 的 gate 均由最终源包中的实际断言或生命周期检查产生；validator 从隔离临时环境 rc=0，28 个 gate 与两个最终标志各输出一次；缺失 policy 的最小失败注入 rc=1 且不输出 ready；包内无生成物；acceptance CLI 的 help、参数错误和不可用路径 preflight 未改变生产 enabled、Git index 或包工作树 | 所有前置功能项 passed；validator 从干净临时环境成功且每个 gate 恰一次，最终只输出一次 `package_validation=passed` 与 `deployment_ready=yes`；失败注入不输出 ready；包内无产物；非生产 CLI 边界不写生产状态 | validator 在任一实际 gate 失败后仍输出 ready，合成批准请求触发 Linux sentinel，或测试改变生产 enabled/真实仓库/index/工作树 |

执行收据规则：每完成一项，在对应状态改为 `passed` 并于该表后追加一行 `FT-XX evidence: <date>; commands=<...>; result=<...>; changes=<...>`；若失败且已在同一 sub agent 内修正，记录修正文件和重跑结果。不得预先把尚未由独立 sub agent 执行的项目标记为通过。

FT-01 evidence: 2026-08-17; commands=`bash -n tests/{test-diff-policy.sh,test-runtime.sh,validate-package.sh}`, `bash tests/test-diff-policy.sh`, `bash tests/test-runtime.sh`, `bash tests/validate-package.sh --deployment-ready`; result=policy assertions 6/6、runtime assertions 4/4、required/install/release 对账与两个 validator 失败注入均通过，整包回归 rc=0 且 `package_validation=passed`、`deployment_ready=yes`；changes=`tests/test-diff-policy.sh` 增加 source stdout/stderr/无写入边界及细分收据，`tests/test-runtime.sh` 增加 runtime 收据，`tests/validate-package.sh` 增加三方清单/mode/Git index 对账、receipt-to-gate 对账和 fail-closed 自检；未生产安装/启用、未操作 Git index，FT-02 至 FT-09 仍为 pending。

FT-02 evidence: 2026-08-17; commands=`bash -n scripts/runtime/git-diff-policy.sh`, `bash -n tests/test-diff-policy.sh`, `bash tests/test-diff-policy.sh`; result=rc0，`assertion_diff_parser_matrix=passed` 与其余既有 5 个 policy assertion receipts 均恰好输出一次，最终 `diff_policy_tests=passed`，纯 parser/backend helper probe=0；changes=`tests/test-diff-policy.sh` 增加 protected family/selector cluster、全部 common option 与值边界、四命令 endpoint/分隔符、重复互斥、具体 deny reason、reset 和完整 hint 表的表驱动断言，`git-diff-policy.sh` 最小修正非法 bounded option reason、四点 range、重复 cluster、order/submodule/stat 分类及未知 hint 返回码；未扩 allowlist，未运行 FT-03 及后续功能测试，未生产安装/启用、未操作 Git index。

FT-03 evidence: 2026-08-17; commands=`bash -n scripts/runtime/git-diff-policy.sh`, `bash -n tests/test-diff-policy.sh`, `bash tests/test-diff-policy.sh`; result=rc0，`assertion_diff_linked_worktree=passed`、`assertion_diff_path_conversion=passed` 与完整 policy suite 均通过，合成 `/mnt/e` main/linked 与 `/mnt/c` cross-drive fixture 全部按预期判定，resolver/path validator 的 Git/wslpath/recursive-find probe=0；changes=`git-diff-policy.sh` 增加稳定的 `wsg_diff_conversion_ids`/`wsg_diff_conversion_paths` 输出，仅收录已通过 containment 的绝对 pathspec，并在拒绝时清空 request set；`test-diff-policy.sh` 补齐三类关系文件的多行/控制字符/缺失、错误 backpointer/admin parent、跨盘、symlink/submodule，以及空格/非 ASCII/glob/不存在绝对路径、混合有效/拒绝请求和 symlink escape 矩阵；临时产物由 trap 清理，未调用 Git backend，未运行 FT-04 及后续功能测试，未生产安装/启用、未操作 Git index。

FT-04 evidence: 2026-08-17; commands=`bash -n scripts/runtime/{git-entry.sh,git-scan-guard.sh}`, `bash -n tests/test-runtime.sh`, `bash tests/test-runtime.sh`; result=rc0，`assertion_diff_policy_integrity=passed` 与其余既有 runtime assertion receipts 均恰好输出一次，最终 `runtime_tests=passed`；disabled optional dependency removal、PATH spoof、双入口 binary argv/stdout/stderr/nonzero-rc parity 和 Linux backend failure 均符合预期，enabled 下每个 config/marker/builtin/policy/backend 故障均为 rc126、stdout 0、stderr 精确一行、backend spawn 0；changes=`tests/test-runtime.sh` 补 owner/mode/symlink/backend/source/function/entry fixtures 与精确 bytes 收据，`git-entry.sh` 拒绝 system-entry/guard same-inode recursion，`git-scan-guard.sh` 拒绝 dangling enabled symlink 并校验内部 `wsg_diff_reset`；临时产物由 trap 清理，未运行 FT-05，未生产安装/启用、未操作 Git index。

FT-05 evidence: 2026-08-17; commands=基线 `bash -n tests/test-runtime.sh scripts/runtime/git-scan-guard.sh scripts/runtime/git-diff-policy.sh && bash tests/test-runtime.sh`，补齐矩阵后同命令失败注入确认 audit lock 错误会产生第二行 stderr，最小修正后 `bash -n scripts/runtime/git-scan-guard.sh tests/test-runtime.sh && bash tests/test-runtime.sh`；result=最终 rc0，4 个既有 runtime assertion receipts 各输出一次且 `runtime_tests=passed`；批准的三个 v1 mode/四个 protected diff family 均 Windows=1/Linux=0，WSL-native known builtin/native diff 均 Linux=1/Windows=0，16 个新增 deny reason、25 个 semantic env、保护根/non-project/unsupported/special 路由均 rc128、双 backend=0、stdout 0、stderr 精确一行、固定 hint 且 sentinel 无泄漏，audit 相同 key 抑制、不同 key 追加及写失败静默全部通过；changes=`tests/test-runtime.sh` 增加逐 backend helper、严格 deny 合同、reason/env/路由/audit fake matrix，`git-scan-guard.sh` 将 audit lock fd 打开失败包在静默重定向组内；临时产物由 trap 清理，未运行 FT-06，未生产安装/启用、未操作 Git index；严重阻塞条件未触发，可进入 FT-06。

FT-06 evidence: 2026-08-18; commands=`bash -n tests/test-runtime.sh scripts/runtime/git-scan-guard.sh scripts/runtime/git-diff-policy.sh`，`bash tests/test-runtime.sh`；result=最终 rc0，`assertion_diff_runtime_windows_argv=passed` 与其余 3 个 runtime assertion receipts 各恰好输出一次且 `runtime_tests=passed`；`diff`、`diff-files`、`diff-index`、受保护 `ls-files` 的真实 Windows backend argv 分别与期望数组逐 token 相等，每个请求 Windows=1/Linux=0，固定 prefix 顺序正确，调用方提供的三项 suppression 均去重为一份；绝对和相对 paired target 正例通过，缺少 worktree、错误 gitdir、错误 worktree 均 rc128 且双 backend=0；两个含空格/非 ASCII 的绝对 pathspec 转为 mixed path 且原始 `/mnt/e/...` 零泄漏，相对含空格/非 ASCII/glob pathspec 原样；同一请求经系统和用户入口的 NUL-delimited argv receipt 完全一致，backend 的含 NUL stdout/stderr 和 rc79 逐字节透传；changes=`tests/test-runtime.sh` 完成 fake Windows NUL receipt helper 与 FT-06 精确矩阵，未修改 runtime/policy 源码；临时产物由 trap 清理，未运行 FT-07，未生产安装/启用、未操作 Git index；严重阻塞条件未触发，可进入 FT-07。

FT-07 evidence: 2026-08-18; commands=`dash -n scripts/runtime/activate-user-hook.sh`，`bash -n scripts/manage/guard-status.sh tests/test-profile-lifecycle.sh`，Python 内存 compile `manifest-helper.py`，`bash tests/test-profile-lifecycle.sh`；result=最终 rc0，`assertion_profile_bytes_and_markers=passed`、`assertion_profile_selection=passed`、`assertion_profile_path_activation=passed`、`assertion_user_system_entry_chain=passed`、`assertion_status_path_chains=passed`、`assertion_profile_install_reinstall_uninstall=passed` 各输出一次且 `profile_lifecycle_tests=passed`；空/LF/CRLF/no-newline、return/exec、partial/multiple/nested/orphan/unterminated marker、profile 选择与 symlink、精确非本包 bytes、PATH 空项/重复项、用户入口 rc/bytes、test-root 首装/重装/卸载 block 1/1/0，以及 status 的健康 profile/system chain 和三个负例全部符合预期；changes=`activate-user-hook.sh` 改为不丢失首尾/连续空 PATH 项的 POSIX 拆分，`guard-status.sh` 按 marker 顺序/嵌套状态判定 invalid，`tests/test-profile-lifecycle.sh` 增加上述隔离矩阵；临时产物由 trap 清理，未运行 FT-08，未生产安装/启用、未操作 Git index；严重阻塞条件未触发，可进入 FT-08。

FT-08 evidence: 2026-08-18; commands=`bash -n tests/validate-package.sh scripts/manage/{common.sh,install-guard.sh,guard-status.sh,enable-guard.sh,disable-guard.sh,uninstall-guard.sh}`，Python 内存 compile `manifest-helper.py`，隔离 `bash -s` FT-08 test-root fixture；result=rc0，`ft08_install_status=passed`、`ft08_policy_tamper_rejection=passed`、`ft08_policy_rollback=passed`、`ft08_policy_uninstall=passed`、`ft08_management_lifecycle=passed`；policy 首装 bytes/mode/manifest/strict/disabled、篡改后 status+enable 拒绝且 marker 缺失、`system_publish` 故障恢复、卸载删除 policy 并保留两层 unmanaged/profile/backup 均通过；changes=`tests/validate-package.sh` 增加安装 policy 与源文件 cmp、篡改拒绝 gate，并让既有故障注入同时校验 policy byte rollback；未修改 management runtime，未运行 FT-09 整包 `--deployment-ready`，未生产安装/启用、未操作 Git index；严重阻塞条件未触发，可进入 FT-09。

FT-09 evidence: 2026-08-18; commands=`bash tests/validate-package.sh --deployment-ready`，隔离副本缺失 `scripts/runtime/git-diff-policy.sh` 的 `WSL_GIT_SCAN_GUARD_VALIDATOR_SELFTEST=1` 失败注入，`bash scripts/manage/accept-runtime.sh --help` 及 unknown/no-repo/invalid-samples/invalid-p95/unavailable-repo 非生产负例；result=validator rc0、stderr 0 行，28 个 `gate_*=passed`、`package_validation=passed`、`deployment_ready=yes` 各恰好一次；失败注入 rc1、ready 标志 0；CLI rc 分别为 0/2/2/2/2/1，生产 enabled、Git index 与包工作树前后摘要一致，`gate_no_artifacts=passed`；changes=仅回写本计划的 FT-09 状态和证据，未修改 runtime/management/tests，未生产安装/启用、未运行真实仓库或 p95、未操作 Git index；严重阻塞条件未触发。

本轮规范审核结论：FT-01 至 FT-09 已按串行清单完成且未触发严重阻塞，当前源包主体功能达到 `deployment-ready`；任务 26 的 FTR-01 至 FTR-05、目标机主工作树 20 样本 p95、最终启用和终态复核均已完成，目标 WSL 状态为 `runtime-accepted`。

## 10. 方案评估与建议

声明：“方案评估与建议”只作为当前方案导读参考，不一定准确，不能作为开发阶段的事实依据。

- 方案评介：可行性高、实现成本中等。新增一份 source-only policy 和一份纯策略单测，比继续扩充 302 行主 guard 更符合 parser/worktree 算法的独立责任，同时不增加入口、进程或 backend owner。现有 required-files、system specs、manifest records 和 validator 数组能承接新增文件；额外成本主要是 `0644` source 完整性、release/install/status/rollback/uninstall 闭环。最主要风险仍是 revision/path 分类、linked-worktree 判断和 source library 完整性，正文已用 typed model、严格 gitfile、fixed secure source 与独立 gates 控制。
- 实现评价：Decision-001 的单 policy 文件边界已经落地；五个公开 `wsg_diff_*` 接口由主 guard 在 enabled 状态校验后加载，`wslpath` 仍只由主 guard 对 typed path 调用，未知 Windows 保护族形状没有 Linux fallback，也没有新增管理或验收入口。
- 计划详细程度评估：正文已列出安装与回退契约、实现任务及包级和实机验收口径，可据此维护和验证部署包。
- 当前问题：包级实现与目标机主工作树没有已知阻塞项。当前机器没有日常 linked worktree，新 Codex argv 仍需在未来实际出现时由清晰 deny 输出驱动最小增量；这两项不虚构实机证据，也不影响当前 main worktree 的 `runtime-accepted`。
- 建议的下一步行动：维持 fail-closed 和 20 样本/2000 ms 完成口径；若未来出现稳定慢路径或高频新 argv，先保留 deny 与 backend 零 spawn，再同步修改 policy、主 guard、测试、runtime readme 与本文并重新运行整包门禁。
