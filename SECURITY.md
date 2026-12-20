# Security policy

## Scope

Report vulnerabilities in the host scripts, guest network boundary, Git gate, configuration handling, or adapter templates. Do not include credentials, private keys, VM images, personal paths, or live service data in an issue or report.

This project does not scrape credentials. Google or Antigravity OAuth tokens must never be placed in third-party gateway configuration, adapter files, logs, fixtures, or issue reports.

## Responsible disclosure

Please report a suspected vulnerability privately to the repository maintainers before public disclosure. Include the affected version or commit, a minimal offline reproduction, impact, and a proposed mitigation when available. Allow maintainers reasonable time to investigate and publish a fix.

Do not probe live services, other users' VMs, or infrastructure you do not own. Test with disposable local fixtures and redacted output only.
