# VM Agent Guard（AgyGuard）最新架构与功能全景文档（v0.2.1 / Relay v2.2）

> 本文档完整总结 `vm-agent-guard` 当前已落地的核心架构、功能清单、安全边界与运维命令。适用于**本地多 VM 隔离开发**与**非 VM 实体机/云机跨机协作**两种场景。

---

## 1. 架构定位：通道共享、数据独立、多 Agent 解耦

`vm-agent-guard` 采用**「隔离执行环境 + 纯 Git 裸仓接力总线 + 可插拔宿主机算力池」**三层设计：

```mermaid
flowchart LR
    subgraph Client["隔离端（VM / 实体机 / 云机）"]
        VM1["Slot 1 (VM 或实体机)\nrelay-pick / out / log / wait / in"]
        VM2["Slot N (按需隔离)\nsetup-vm-relay.sh 一键接入"]
    end

    subgraph Gate["共享通道层（零额外端口）"]
        SSH["SSH 受限门禁\ngit-only-gate.ps1/.py\nbare_root 正则 + 原始 OS 句柄直通"]
        Bare["独立项目裸仓\n<BareRoot>/<repo>.git\n• relay/slot-1..N (任务队列)\n• relay-lock/slot-1..N (原子抢锁)\n• relay-status/slot-1..N (孤儿心跳)"]
    end

    subgraph Host["宿主机算力与控制台"]
        GUI["AgyGuard 多 Agent 控制台\nagy-gui.ps1 (WPF)"]
        Pool["动态槽位 Worker 池\nsetup-host-relay.ps1\n• git worktree 共享对象库\n• post-receive 推送自动唤醒\n• 闲置 30m 自动退出释放内存"]
        Runner["可插拔执行器\nrunner.config.ps1\n(Codex / Claude / Gemini / 自定义 CLI)"]
        WSL["可选 WSL2 编译\nflock 串行锁 + ccache + ninja -j 4"]
    end

    VM1 -- "git push / fetch" --> SSH
    VM2 -- "git push / fetch" --> SSH
    SSH --> Bare
    Bare -- "post-receive 唤醒" --> Pool
    Pool --> Runner
    Runner --> WSL
    GUI -- "一键打通 / 接入 Agent / 节点测速 / 自动额度" --> VM1
```

### 核心设计原则
- **通道层共享（不做每项目重复隔离）**：一套 SSH 多仓正则门禁（`^[a-zA-Z0-9_-]+\.git$`）、一套通用 Worker 引擎、一套可插拔 `runner.config.ps1`、一套 VM 侧 `relay-*` 动态工具；新增项目裸仓零配置直接通。
- **数据层严格独立**：每个项目独立裸仓与独立 `git worktree` 槽位目录（`<RootDir>\<repo>\slot-1..N`），提交历史互不污染。
- **账号与风控隔离**：支持「单 VM 单账号 + 独立出口 IP + 冷却期」防风控；Google / Antigravity OAuth 账号永不经第三方网关中转。

---

## 2. 功能模块清单

### 2.1 多 Agent 桌面控制台（`host/agy-gui.ps1` + `host/build-icon.ps1`）
| 功能 | 实现文件 | 说明 |
| :--- | :--- | :--- |
| **多槽位生命周期 & 冷却保护** | `host/agy-gui.ps1`, `host/vm-guard.ps1`, `host/clone-vm.ps1` | 支持动态槽位（1..256）、无头启动、关机前静默记录额度、UTC 冷却计时；支持在 `config.json` 自定义全局 `vm_memory_mb` / `vm_cpu_count` 及单槽 `slots_override.<slot>.{memory_mb,cpu_count}`。 |
| **代理泛化 & 全节点并发测速** | `host/agy-gui.ps1` | `proxy_mode` 支持 `mihomo-pipe`、`socks5`（v2rayN/sing-box 等通用梯子）、`none`（直连）。`mihomo-pipe` 模式下自动探测 `MihomoParty\mihomo` / `Sparkle\mihomo` / `verge-mihomo` 等命名管道，并自动枚举 `Selector` 组按槽位匹配（兼容 `VM1-出口`、`VM1-Exit`、`Slot1` 及自定义名）。点击「测速」并发测试全部可选节点并在下拉框按绿/黄/红展示延迟后自动展开。 |
| **自动读取额度 & 防卡死看门狗** | `host/agy-gui.ps1`, `host/fetch-quota.ps1` | 打开控制台及切换到运行中槽位时自动后台读取额度（会话内去重），仅关机快照显示 `关机前` 徽标；底条采用 null-safe 完整分支与 45 秒超时看门狗，杜绝状态栏卡死。 |
| **主流 Agent 一键接入** | `host/agy-gui.ps1`, `host/connect-agent-gateway.ps1` | 下拉栏默认主流优先：`Codex / GPT`、`Claude Code`、`Gemini / AGY`、`自定义网关 / CLI (Magpie 等)`；点击「接入 Agent」按配置校验本地网关连通性、同步非敏感配置或打开 `runner.config.ps1`。 |
| **一键打通（VM & 非 VM 通用）** | `host/agy-gui.ps1`, `host/connect-vm-relay.ps1` | 控制台点击「一键打通」自动推送 `guest/relay-*`、`setup-vm-relay.sh`、`SKILL.md`、SSH 超时与中继密钥至目标 VM；命令行传入 `-TargetHost <IP/主机名>` 即可一键打通任意实体机或云服务器（无需 VMware）。 |
| **高清晰透明圆角图标** | `assets/agyguard-icon.png`, `host/build-icon.ps1`, `install.ps1` | 生成 6 帧透明圆角 `AgyGuard.ico`（16/32/48/64/128/256 px），编译嵌入 `AgyGuard.exe`、绑定桌面与任务栏图标，并以版本化文件名 + `SHChangeNotify` 立即刷新 Windows 图标缓存。 |

### 2.2 多仓受限 SSH 门禁（`host/git-only-gate.ps1` / `.py`）
- **多仓目录级正则**：配置 `bare_root` 后仅放行 `^git-(upload-pack|receive-pack)\s+['"]?/?<bare_root>/([a-zA-Z0-9_-]+)\.git['"]?$`，严格拦截 `../` 路径穿越、子目录越权、交互式 Shell、多余参数与不存在的裸仓，同时向后兼容旧单仓 `bare_repo`。
- **原始 OS 句柄直通（防 EOF 死锁）**：PowerShell 版通过 `ProcessStartInfo` 设置 `RedirectStandardInput/Output/Error = $false` 直接继承 OpenSSH 管道句柄，既 100% 二进制 packfile 安全，又彻底消除真实 OpenSSH 下的 `ls-remote` / `fetch` EOF 卡死。
- **一次性提权免折腾**：`host/install-git-gate.ps1 -SelfElevate` 与 `host/setup-host-admin.ps1 -SelfElevate` 支持自动弹一次 UAC 完成系统级配置，之后新增项目、扩缩槽位与日常运维全部普通权限零管理员操作。

### 2.3 动态槽位宿主机接力引擎（`host/setup-host-relay.ps1` + `bin/*.ps1`）
单文件幂等 4 阶段部署（`setup-host-relay.ps1 -Repo <name> -Slots <N> -RootDir <dir> -BareRoot <bare>`）：
1. **Stage A（环境体检）**：校验目标盘剩余空间 `>= 5 GB`、裸仓存在性、本地网关 TCP 存活、动态定位原生 CLI 可执行文件、WSL2 `ccache` 检查。
2. **Stage B（共享对象库 `git worktree`）**：`slot-1` 初始化主工作区（强制 `GIT_LFS_SKIP_SMUDGE=1` 防爆盘），`slot-2..N` 通过 `git worktree add --detach` 挂载共享同一 `.git` 对象库，写入 `pool.json` 并幂等登记 `safe.directory`。
3. **Stage C（运行时与钩子生成）**：
   - **可插拔执行器 `bin/runner.config.ps1`**：仅首次生成，后续重跑绝不覆盖用户自定义，解耦具体 Agent/网关。
   - **通用去品牌协议**：优先识别 `.relay/TASK.md` 与 `.relay/RESULT.md`（自动兼容旧 `CODEX_TASK.md` / `CODEX_RESULT.md`）；**由 Worker 自动清理任务文件**，避免 Agent 调删除命令触发策略拦截反复重试浪费 Token。
   - **同任务续聊（`Mode: resume`）**：任务书首行声明 `Mode: resume` 时读取 `.relay/LAST_SESSION_ID` 复用会话上下文，压低冷启动 Token 消耗；结果书硬限 500 字以内固定 4 段结构。
   - **无父提交孤儿心跳**：`refs/heads/relay-status/slot-<N>` 每次使用无 `-p` 的 `git commit-tree` 覆盖指针，不污染工作区且永不膨胀裸仓对象库。
   - **WSL2 全局编译锁**：编译命令统一包裹 `flock /tmp/relay-wsl-build.lock ninja -C ~/<repo>-build-<slot> -j 4`，多槽并行思考、重型编译自动排队防 OOM。
   - **Token 账本与资源自控**：自动追加结构化记录至 `logs/metrics.jsonl`（`tokens_used`、`duration_sec`、`mode`、`files_changed`、`status`）；`worker-<N>.log` 超 2 MB 自动截断留末尾 2000 行；闲置 30 分钟自动退出释放内存，下次 `git push` 由 `post-receive` 钩子自动无窗口唤醒。
4. **Stage D（拉起与自检）**：调用 `start-pool-hidden.ps1` 并轮询校验所有槽位状态分支报告 `IDLE`。

### 2.4 客户端 / VM 侧动态中继工具（`guest/`）
- **`guest/setup-vm-relay.sh`**：无 root 一键安装脚本（已接入 `guest/bootstrap-slot.sh`），安装 `relay-{pick,out,log,wait,in}` 到 `~/.local/bin/`、配置 SSH `ConnectTimeout` / `ServerAliveInterval` 防挂死并生成 `SKILL.md`。
- **`relay-pick`**：动态 `git ls-remote` 发现所有 `slot-1..N`（按数字排序，无固定 1..3 上限），支持 `--claim` / `--release` 通过 `--force-with-lease` 对 `refs/heads/relay-lock/slot-<N>` 原子抢锁（带 TTL 防死锁），杜绝多机同时派单撞槽。
- **`relay-out`**：默认 `--slot auto`（自动原子抢空闲槽），提交并推送任务分支。
- **`relay-log`**：`relay-log [N|all] [行数]` 纯 Git 读取状态分支，兼容 `status.txt`/`status.txt\r`，高亮 `ERROR`。
- **`relay-wait`**：每 5 秒检查回推 commit，每 30 秒打印去重紧凑心跳；遇到 `ERROR` 立即中断告警，连续 3 分钟 `RUNNING` 无变化触发卡死告警；同步结果后自动释放 `relay-lock/slot-<N>`。
- **`relay-in`**：拉取指定槽位回推结果并展示 `.relay/RESULT.md` 与 `git diff --stat`。

---

## 3. 安全红线与测试门禁

- **离线双门禁**：
  - `tests/run-offline-tests.ps1`：全部 `.ps1` AST 与 UTF-8 BOM 检查、`.sh`/`relay-*` `bash -n` 与纯 LF 无 BOM 检查、Python 编译、JSON Schema 校验、WPF XAML `3/3 OK`、SSH 配置幂等、PII/敏感信息扫描 `hits=0`。
  - `tests/test-git-gate.ps1`：单仓 `bare_repo` + 多仓 `bare_root` 放行/拦截用例 + 二进制 packfile 端到端 SHA-256 校验（PowerShell 与 Python 双实现全覆盖）。
- **禁入项**：`_tmp/`、`_collab/`、`.relay/`、`runtime/`、`*.dpapi`、`config.json`、私钥与真实代理节点截图均被 `.gitignore` 与 PII 门禁拦截。

---

## 4. 快速开始速查

```powershell
# 1. 宿主机安装/刷新控制台、图标与脚本（保留已有 config.json 与密钥）
powershell -NoProfile -ExecutionPolicy Bypass -File .\install.ps1 -InstallDir "C:\ProgramData\AgyGuard"

# 2. 一次性安装/升级共享多仓 SSH 门禁（自动弹一次 UAC）
powershell -NoProfile -ExecutionPolicy Bypass -File .\host\install-git-gate.ps1 -BareRoot "<VM_ROOT>\bare" -SelfElevate

# 3. 为任意项目一键部署动态槽位 Worker 池（普通权限、幂等可重跑）
powershell -NoProfile -ExecutionPolicy Bypass -File .\host\setup-host-relay.ps1 -Repo my-project -Slots 3 -RootDir "D:\RelayWorkers" -BareRoot "<VM_ROOT>\bare"

# 4. 非 VM 实体机/云机一键打通（无需 VMware）
powershell -NoProfile -ExecutionPolicy Bypass -File .\host\connect-vm-relay.ps1 -TargetHost <REMOTE_IP> -TargetUser dev
```

```bash
# 5. VM / 实体机侧日常一键闭环（自动抢槽 -> 推送 -> 等待 -> 拉回结果）
relay-log all
relay-run

# 若 Agent 跑偏或死循环，远程一键急停并释放槽位：
relay-cancel
```
