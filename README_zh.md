# vm-agent-guard v0.1.0

在 Windows 上的无界面 Linux 虚拟机中运行自主 AI 编程代理，保护主机文件系统。项目支持 T3 Code、Claude Code、Codex 和 Antigravity 风格工作流，主机与虚拟机之间使用明确的 SSH 边界。

![PowerShell](https://img.shields.io/badge/host-PowerShell-blue) ![Ubuntu](https://img.shields.io/badge/guest-Ubuntu%2024.04-orange) ![MIT](https://img.shields.io/badge/license-MIT-green)

<!-- TODO：在获得批准的本地运行后补充经过清理的面板截图。 -->

演示 GIF 预留为 `docs/demo.gif`。当前仓库不声称已经运行真实虚拟机或完成在线镜像下载。

## 架构

```mermaid
flowchart LR
  H[Windows 主机\nCLI 或 WPF 面板] -->|SSH 标准输入与隧道| V[无界面 Ubuntu 虚拟机]
  H -->|可选命名管道| M[Mihomo JavaScript 覆盖]
  V --> K[sing-box TUN 与 UFW 断路器]
  V --> T[回环地址上的 T3 服务:3773]
  H --> G[受限裸 Git 网关]
  G --> R[裸仓库中继]
```

主机负责编排和展示，虚拟机负责代理进程与网络策略。代理端点默认只在虚拟机回环地址可见，再由 SSH 隧道提供给主机。

## 自动化边界

| 区域 | 已提供 | 仍需操作者决定 |
| --- | --- | --- |
| 主机 | 一次 UAC 设置 OpenSSH、防火墙、裸仓库和单个受限 relay key | VMware 安装仍需操作者决定 |
| 虚拟机 | 软件包、可选代理、UFW 策略、T3 服务、Git 辅助函数 | 在模板或克隆槽位内执行 |
| 镜像 | cloud-init 示例与原生 IMAPI2 seed 构建器 | 在线 OVA 下载在本版本未实测 |
| 代理 | JavaScript 覆盖模板 | 本地填写自己的占位节点 |

## 快速开始

1. 复制 `config.example.json` 为 `config.json`，填写模板和 VMware 路径。
2. 运行 `./install.ps1`，再以管理员运行一次 `host/setup-host-admin.ps1`。这一次 UAC 会注册 OpenSSH、防火墙、裸仓库和 `id_ed25519_relay`。
3. 完成 Slot 1 后，Slot 2..N 的克隆不再需要管理员步骤，也不需要虚拟机密码，因为单个受限 relay key 已经注册。
4. 手动准备 Ubuntu 24.04 模板，或参考 cloud-init 示例。把 `guest/` 放入模板后运行 `00-install-template-tools.sh`。
5. 执行 `host/clone-vm.ps1 -Slot 1`，再执行 `host/bootstrap-vm.ps1 -Slot 1`，脚本会通过 SSH 标准输入上传 guest 脚本。
6. 使用 `host/vm-guard.ps1 -Action status`、`start`、`stop` 或 `tunnel`。

## 三种前端

- **T3 Code** 使用 `tunnel` 建立的回环隧道，默认端点为 `127.0.0.1:3773`。
- **VS Code Remote-SSH** 连接虚拟机用户，仍受 VMnet-only SSH 边界约束。
- **Terminal** 用 CLI 查看状态，再使用普通 SSH 进入虚拟机。

## 旗舰 WPF 面板

`host/agy-gui.ps1` 是 Antigravity 风格的旗舰 WPF 面板。它保留完整的三段 XAML、五槽实时状态条、活动出口节点和冲突标签、Gemini 与 Claude/GPT 双额度池、SSH 隧道控制以及可选的 DPAPI 密码缓存。预览图路径是文档占位符，维护者可在真实运行后补充截图。

## 真实 dogfood 修复

- 无界面 VMware 启动使用 `vmrun getGuestIPAddress -wait`。如果没有返回地址，bootstrap 会用 VMX 的 `ethernet0.generatedAddress` 匹配 `C:\ProgramData\VMware\vmnetdhcp.leases`。
- 克隆模板中的 `/etc/ssh/ssh_host_*` 为零字节时，脚本通过 `vmrun runScriptInGuest` 修复。脚本先把 base64 内容写入 `/tmp/_g.sh`，再调用 `sudo -S`，避免 `echo b64 | base64 -d | sudo -S bash` 把脚本行误当密码。
- 认证依次尝试预置 SSH 密钥、非交互 sudo、环境变量密码、DPAPI `vm-cred.dpapi` 和隐藏输入提示。`-FullNoPasswd` 必须显式指定，默认 cloud-init sudo 规则在首次启动末尾自删除。

## 原生 Cloud Image 工作流

`host/build-template-cloudinit.ps1` 使用 Windows `IMAPI2FS.MsftFileSystemImage` COM API 生成 `CIDATA` `seed.iso`。它写入纯 LF 的 `user-data` 和 `meta-data`，可选加入精简 XFCE 与 Chromium，校验 OVA SHA-256，并支持 `-Attach`、`-WaitSeal` 与 `-Detach` 清理 VMX 光驱行。在线 OVA 下载和 `-WaitSeal` 的完整 cloud-init 启动在本版本未实测。

可选的 Codex 或本地网关桥接应作为独立的主机集成。Antigravity 与 Google OAuth 凭据应留在各自客户端边界内，不要混入第三方网关配置。

## 无接触 Cloud Image 流程

`host/build-template-cloudinit.ps1 -DiskSizeGB 40 -Attach -WaitSeal -VmxPath <template.vmx>` 会在找到 `vmware-vdiskmanager.exe` 时扩展 VMDK，使用原生 IMAPI2 生成 `CIDATA` seed，执行无界面启动，等待最多 `-SealTimeoutSec 600` 直到 cloud-init 关机，并自动删除 `ide1:0.*` seed 光驱行。Attach 和 Detach 会先去重现有 seed 光驱配置。没有 `-VmxPath` 时会明确跳过扩容。Cloud Image 使用 `growpart`，设置 `multi-user.target`，用 `rm -f` 删除 SSH host key 而不是截断，清理 cloud-init 日志后关机。需要代理时可传入 `-HttpProxy`。

首次主机设置只需要一次管理员操作。之后的槽位克隆通过已注册的受限 relay key 设计为零管理员步骤、零密码。

## 安全模型

- socks5 模式启用 TUN 与 UFW 断路器，`--proxy=none` 提供不依赖代理的纯隔离模式。
- T3 服务绑定回环地址，并设置 `XDG_RUNTIME_DIR`、`DBUS_SESSION_BUS_ADDRESS`、`AGY_ACP_FORCE_FILE_STORAGE=1` 与 `DO_NOT_TRACK=1`。
- Git 网关只接受配置的裸仓库和两个 Git pack 动词。
- Mihomo 覆盖文件使用 JavaScript。YAML `rules:` 可能覆盖用户规则，因此项目不提供 YAML 覆盖文件。

## 文档

- [English README](README.md)
- [虚拟机模板指南](docs/vm-template-guide.md)
- [已有仓库接入指南](docs/onboarding-existing-repo.md)
- [架构说明](docs/architecture.md)
- [故障排查百科](docs/troubleshooting.md)
- [适配器契约](adapters/README.md)
- [贡献指南](CONTRIBUTING.md)
- [安全策略](SECURITY.md)
- [变更日志](CHANGELOG.md)
- [Cloud-init 示例](cloud-init/)

## 许可证

MIT，见 [LICENSE](LICENSE)。

配置支持 `frontend_mode`：`t3code`、`vscode-ssh`、`terminal`，支持 `proxy_mode`：`mihomo-pipe`、`socks5`、`none`。`quota_provider` 可设为 `agy-usage` 或 `none`。默认 Git gate 是 `host/git-only-gate.ps1`，`host/git-only-gate.py` 是可选 Python 替代实现。

Relay v2.2 ˵����[docs/relay-v2.2.md](docs/relay-v2.2.md)
