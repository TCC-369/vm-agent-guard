# Launch kit

These drafts describe the project without claiming a hosted service, a benchmark, or a universal client integration. Replace only the bracketed local details after an approved offline demo.

## Linux.do / V2EX

**标题**：`vm-agent-guard：Windows 上的 headless Ubuntu VM agent 隔离与 Git relay`

**正文草稿**：

我做了一个本地优先的 Windows + VMware Workstation 工作流，把 agent 进程放进可丢弃的 Ubuntu VM slot。主机只负责 VM 生命周期、VMnet-only SSH、回环隧道和受限 Git relay，guest 负责 TUN/ UFW 网络策略和 agent 服务。项目没有在线服务，也不要求把凭据放进仓库。

这次整理了真实踩坑记录，包括空 SSH host key、`vmrun getGuestIPAddress -wait`、`sudo -S` stdin 冲突、sing-box 的 `tun0` UFW 规则、Mihomo JS override、T3 headless linger、PowerShell 5.1 IMAPI2/GBK 兼容性，以及 UTC cooldown 计算。

适配器保持小而明确，目前只有 T3 Code、VS Code Remote-SSH、Terminal 和一个标注为 `community-template` 的 Cursor SSH 模板。离线测试入口是 `tests/run-offline-tests.ps1`。欢迎针对文档和可复现实验提交 issue，报告中请删除 token、私钥、VM 镜像和个人路径。

## Reddit `r/ClaudeAI`

**Title**: `A local-first Windows VM boundary for coding agents`

**Draft**:

I documented a local Windows + VMware workflow for running coding-agent frontends against disposable Ubuntu VM slots. The host controls lifecycle and an SSH loopback tunnel. The guest owns the network killswitch and the agent service. A restricted Git gate is used for relay operations, and the T3 endpoint stays on guest loopback.

The useful part is the troubleshooting record rather than a product claim. It covers zero-byte SSH host keys, headless VMware IP discovery, `sudo -S` stdin collisions, TUN/UFW ordering, Mihomo override semantics, T3 lingering, PowerShell 5.1 stream decoding, TOML table scope, and UTC cooldown timestamps. There is no hosted backend or credential collection. The local test runner completes static checks and dry-runs without starting a VM.

## Reddit `r/selfhosted`

**Title**: `Self-hosted agent slots with a VMnet-only SSH boundary`

**Draft**:

This repository is a small local orchestration layer for disposable Ubuntu VM slots on Windows. It keeps the agent endpoint on guest loopback, uses SSH for the host boundary, and limits the Git relay to the configured bare repository and pack commands. Proxy mode can be `mihomo-pipe`, `socks5`, or `none`, with the last option preserving isolation without claiming Internet access.

It is intentionally not a cloud platform. The docs explain recovery steps and failure modes that are easy to miss in a headless setup. Contributions should include an offline reproduction and should never include credentials or downloaded VM artifacts.

## X

**Draft**:

I published a local-first Windows/VMware workflow for disposable Ubuntu coding-agent slots. The host boundary is VMnet-only SSH plus a loopback tunnel. The guest owns TUN/UFW policy and the service. The docs focus on real recovery details: host-key repair, headless IP discovery, stdin-safe sudo, Mihomo JS overrides, T3 linger, PowerShell 5.1 streams, TOML scope, and UTC cooldowns.

## Demo GIF shot-list

Capture locally with credentials, hostnames, IPs, and paths redacted.

1. Show the repository root and `config.example.json`, with placeholders visible and secrets absent.
2. Run `host/validate-config.ps1 -ConfigPath config.example.json -AllowPlaceholders` and show the `VALID` line.
3. Run `tests/run-offline-tests.ps1` and show the final `OFFLINE_TESTS=PASS` line.
4. Show `host/vm-guard.ps1 -Action status` against a disposable local fixture, without starting a live VM in the recording.
5. Display the adapter selector and the SSH alias block while hiding user names and local paths.
6. End on the troubleshooting and architecture docs, then state that no online service or credential scraping is involved.
