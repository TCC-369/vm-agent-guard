# Architecture

`vm-agent-guard` separates host orchestration, guest policy, and the agent frontend. The host owns VMware lifecycle, SSH tunnels, local adapter launch, and the restricted Git relay. The guest owns the agent process, TUN routing, and default-deny outbound policy.

## Boot and bootstrap flow

```mermaid
sequenceDiagram
    autonumber
    participant H as Windows host
    participant V as VMware Workstation
    participant G as Ubuntu guest
    participant S as SSH
    H->>V: clone or start slot VMX
    H->>V: vmrun getGuestIPAddress -wait
    V-->>H: VMnet address or DHCP lease fallback
    H->>S: probe SSH banner and authenticate
    S->>G: upload bootstrap scripts over stdin
    G->>G: repair host keys if zero-byte
    G->>G: install packages, UFW, relay key, and service units
    G->>G: configure killswitch and optional T3 service
    H->>S: open the selected local tunnel
```

The bootstrap path is intentionally explicit. A template is cloned while powered off, one host-side setup registers the restricted relay key, and each slot is then initialized through the VMnet-only SSH boundary.

## Killswitch packet path

```mermaid
flowchart LR
    App[Guest process] --> DNS[Guest resolver]
    DNS --> TUN[tun0]
    TUN --> SB[sing-box TUN inbound]
    SB --> SOCKS[Configured SOCKS5 or Mihomo path]
    SOCKS --> UFW[UFW default-deny policy]
    UFW --> Host[VMnet host interface]
    Host --> Internet[Configured upstream]
    UFW -. denied before TUN readiness .-> Drop[DROP]
```

The TUN interface is part of the firewall contract. `ufw allow in on tun0` and `ufw allow out on tun0` permit the sing-box path to complete. `--proxy=none` keeps the default-deny isolation mode and does not claim Internet reachability.

## SSH relay boundary

```mermaid
flowchart LR
    Client[Host SSH client] -->|VMnet-only TCP/22| GuestSSH[Guest sshd]
    GuestSSH -->|interactive shell or bootstrap stdin| GuestShell[Guest user]
    GuestSSH -->|forced command| Gate[Git-only gate]
    Gate -->|git-upload-pack / git-receive-pack only| Bare[Configured bare relay]
    GuestSSH -. no public listener .-> Public[Untrusted interface]
```

The Git gate accepts only the configured bare repository and Git pack verbs. The host tunnel exposes T3 on a local port while the service remains on guest loopback, so the agent endpoint is not published on the VMnet interface.

## Adapter launch flow

```mermaid
sequenceDiagram
    participant O as Operator
    participant A as Adapter JSON
    participant H as Host launcher
    participant T as Local tunnel
    participant G as Guest endpoint
    O->>H: choose frontend_mode
    H->>A: load reviewed adapter template
    A-->>H: substitute slot, alias, ports, workdir, and executable
    H->>T: start SSH local forward when required
    H->>G: launch T3 loopback or Remote-SSH client
    G-->>O: editor or terminal session
```

Core adapters are deliberately small. A community template must use the documented substitutions and state its verification status without embedding credentials or network download logic.

## Three-tier authentication waterfall

```mermaid
flowchart TD
    Start[Bootstrap authentication] --> Key{Pre-seeded SSH key works?}
    Key -->|yes| Ready[Use SSH key]
    Key -->|no| Sudo{sudo -n true and sudo -n -l work?}
    Sudo -->|yes| Ready2[Use non-interactive sudo]
    Sudo -->|no| Env{AGY_TMP_PW present?}
    Env -->|yes| Password[Use temporary password]
    Env -->|no| Dpapi{DPAPI vm-cred.dpapi available to current SID?}
    Dpapi -->|yes| Password
    Dpapi -->|no| Prompt[Masked operator prompt]
    Password --> Ready3[Run one scoped repair or bootstrap command]
    Prompt --> Ready3
```

The password path is a recovery tier. It does not put the password into a script or Git. The optional persistent `NOPASSWD:ALL` rule is opt-in and must be removed or reviewed as part of template hardening.
