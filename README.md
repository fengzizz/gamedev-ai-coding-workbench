# Game Dev AI Coding Workbench

[简体中文](README.zh-CN.md)

This repository collects tools and workflows the author developed for personal use in AI-assisted game development.

## Toolkits

### Codex workflow optimizations

This workflow keeps game projects on Windows to preserve the existing development environment, uses the Codex Desktop interface to manage and switch sessions, and runs the Codex CLI in WSL to use the Linux command-line toolchain.

After Git in WSL queries a large Windows working tree, viewing a diff back on Windows can sometimes mean waiting for Git to rescan the tree. WSL Git Scan Guard handles these cross-environment queries. When a single Codex Desktop app manages several projects, Codex Desktop / WSL Runtime Router selects the CLI version each project needs and reduces the wait from repeated process launches.

#### WSL Git Scan Guard

WSL Git Scan Guard limits costly scans of Windows working trees by Linux Git in WSL. In a large game project, querying the working tree from WSL can be followed by a rescan when viewing a diff on Windows. Specifying `git.exe` in a prompt may miss Git queries that Codex runs in the background.

For calls that go through its entry points, the guard checks the working tree location and command arguments. It forwards eligible read-only queries to Git for Windows and blocks other costly scans covered by its rules.

[Guard deployment guide (Chinese)](tools/wsl-local-bin-git-scan-guard/Plan_WSL_Local_Bin_Git_Scan_Guard.md)

#### Codex Desktop / WSL Runtime Router

Runtime Router sends requests from one Codex Desktop app to each project's WSL Codex runtime. When projects need different Codex CLI versions, the router selects a runtime based on the project associated with the request and that project's configuration. It starts processes on demand and reuses running ones to avoid repeated launches.

Each project stores its sessions and runtime state separately. When an existing session is reopened, its requests still go to the project where it was created.

[Router deployment guide (Chinese)](tools/codex-app-wsl-multi-runtime-router/Plan_Codex_App_WSL_Multi_Runtime_Router.md)

#### Deployment

The two tools can be deployed independently. The guides draw on deployment experience and cover some prerequisites briefly, so check them against your local setup. Give the guide for your chosen tool to Codex or another AI coding assistant and ask it to check your WSL and Codex configuration first. Have it draft installation and verification steps, then review them before asking it to help with deployment. See the corresponding guide for commands and recovery steps.

## Project background

The tools grew out of the author's years of work developing Unreal Engine game clients. With limited experience in Python and Linux, the author used AI to deploy both tools. Before deployment, the author used Cat Plan to ask the AI to explain its understanding of the requirements, the reason for its proposed approach, and how it would verify the result. The author then reviewed the plan, requested revisions, and approved it for execution.

Cat Plan is a planning skill from [Associate Cat](https://github.com/fengzizz/associate-cat) for everyday small and medium-sized tasks. Collaboration can start with a specific request. The AI investigates the problem, proposes an approach, and drafts the plan. The user sets the requirements, reviews the approach and plan, and provides feedback to refine it.

## License

[MITNC](LICENSE)
