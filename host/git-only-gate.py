"""Binary-safe forced-command gate for the Windows OpenSSH relay key."""
import json
import os
import re
import subprocess
import sys
from pathlib import Path

root = Path(__file__).resolve().parents[1]
config_path = Path(os.environ.get("AGYGUARD_CONFIG", root / "config.json"))
if not config_path.exists():
    print("DENIED: missing config.json", file=sys.stderr)
    raise SystemExit(1)
config = json.loads(config_path.read_text(encoding="utf-8"))
relay = config.get("relay") or {}
git_exe = str(config.get("git_exe") or "git.exe")
command = os.environ.get("SSH_ORIGINAL_COMMAND", "")

def normalize(value: str) -> str:
    return re.sub(r"/+", "/", value.replace("\\", "/")).rstrip("/")

bare_root = config.get("bare_root") or relay.get("bare_root")
legacy_repo = config.get("bare_repo") or relay.get("bare_repo")
verb = None
repo = None
if bare_root:
    root_text = normalize(str(bare_root))
    pattern = rf"^git-(upload-pack|receive-pack)\s+['\"]?/?{re.escape(root_text)}/([A-Za-z0-9_-]+)\.git['\"]?$"
    match = re.fullmatch(pattern, command)
    if match:
        verb = match.group(1)
        repo = Path(str(bare_root)) / f"{match.group(2)}.git"
else:
    repo_text = normalize(str(legacy_repo or ""))
    pattern = rf"^git-(upload-pack|receive-pack)\s+['\"]?/?{re.escape(repo_text)}['\"]?$"
    match = re.fullmatch(pattern, command)
    if match:
        verb = match.group(1)
        repo = Path(str(legacy_repo))

if not verb or repo is None or not (repo / "HEAD").is_file():
    print("DENIED: command or repository path is not allowed", file=sys.stderr)
    raise SystemExit(1)

env = os.environ.copy()
env["GIT_LFS_SKIP_SMUDGE"] = "1"
try:
    proc = subprocess.Popen(
        [git_exe, verb, str(repo)],
        stdin=sys.stdin.buffer, stdout=sys.stdout.buffer, stderr=sys.stderr.buffer,
        env=env,
    )
except OSError as exc:
    print(f"DENIED: cannot start git: {exc}", file=sys.stderr)
    raise SystemExit(1)
raise SystemExit(proc.wait())
