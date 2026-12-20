# Game Dev AI Coding Workbench

[English](README.md)

本仓库收录作者在使用 AI 辅助游戏开发时积累的自用工具和工作方案。

## 工具包

### Codex 工作流优化

这套工作流将游戏工程留在 Windows 上以沿用原有开发环境，通过 Codex Desktop 的图形界面管理和切换会话，并在 WSL 中运行 Codex CLI 以使用 Linux 命令行工具链。

用 WSL 中的 Git 查询大型 Windows 工作树后，回到 Windows 查看差异时有时要等 Git 重扫，WSL Git Scan Guard 用于处理这类跨环境查询。同一个 Codex Desktop 管理多个工程时，Codex Desktop / WSL Runtime Router 为各工程选择所需的 CLI 版本，并减少重复启动带来的等待。

#### WSL Git Scan Guard

WSL Git Scan Guard 用于限制 WSL 中的 Linux Git 对 Windows 工作树进行的高成本扫描。在大型游戏工程中，WSL 中的 Git 查询之后，回到 Windows 查看差异时有时会遇到工作树重扫。在提示里指定 `git.exe`，很难覆盖 Codex 后台发起的 Git 查询。

对经过 Guard 入口的调用，Guard 根据工作树位置和命令参数决定如何处理。符合规则的只读查询交给 Git for Windows，其余受保护的高成本扫描会被拦下。

[Guard 部署指南](tools/wsl-local-bin-git-scan-guard/Plan_WSL_Local_Bin_Git_Scan_Guard.md)

#### Codex Desktop / WSL Runtime Router

Runtime Router 将同一个 Codex App 的请求交给相应工程的 WSL Codex 运行时。多个工程需要不同的 Codex CLI 版本时，Router 根据请求所属工程及其配置选择运行时，按需启动进程，并复用仍在运行的进程以减少重复启动。

各工程分别保存会话和运行状态。重新打开已有会话时，相关请求仍会交给该会话原来所属的工程。

[Router 部署指南](tools/codex-app-wsl-multi-runtime-router/Plan_Codex_App_WSL_Multi_Runtime_Router.md)

#### 部署

两套工具可以独立部署。各自的部署指南根据实际部署经验整理，部分环境前提写得较简略，需要结合本机情况判断。可以把所选工具的指南交给 Codex 或其他 AI 编程助手，先核对本机的 WSL 和 Codex 配置，再拟定安装和验证步骤，确认后由助手协助部署。具体命令和恢复方法见对应指南。

## 项目缘起

这两套工具源于作者长期从事虚幻引擎游戏客户端开发时遇到的实际需求。作者不熟悉 Python 和 Linux，两套工具的部署由 AI 执行。部署前，作者用 Cat Plan 让 AI 写清它对需求的理解、选用方案的依据和验证方法，再逐项审阅、提出修订并确认执行。

Cat Plan 是 [Associate Cat](https://github.com/fengzizz/associate-cat) 的规划技能，适合处理日常零散的中小需求。协作可以从一个具体需求开始。AI 分析问题、提出思路并整理方案，用户提出要求、审阅思路和计划，再通过反馈修正方案。

## 许可证

[MITNC](LICENSE)
