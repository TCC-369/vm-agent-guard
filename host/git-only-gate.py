import json
import os
import subprocess
import sys
from pathlib import Path

root = Path(__file__).resolve().parents[1]
config_path = Path(os.environ.get('AGYGUARD_CONFIG', root / 'config.json'))
if not config_path.exists():
    print('DENIED: missing config.json', file=sys.stderr)
    raise SystemExit(1)
config = json.loads(config_path.read_text(encoding='utf-8'))
command = os.environ.get('SSH_ORIGINAL_COMMAND', '')
allowed = ('git-upload-pack', 'git-receive-pack')
parts = command.strip().split(maxsplit=1)
if len(parts) != 2 or parts[0] not in allowed:
    print('DENIED: restricted Git command required', file=sys.stderr)
    raise SystemExit(1)
requested = parts[1].strip().strip("'").strip('"').replace('\\', '/')
repo = str(config['bare_repo']).replace('\\', '/').rstrip('/')
if requested.rstrip('/') != repo:
    print('DENIED: repository mismatch', file=sys.stderr)
    raise SystemExit(1)
verb = 'upload-pack' if parts[0] == 'git-upload-pack' else 'receive-pack'
raise SystemExit(subprocess.call([str(config.get('git_exe', 'git.exe')), verb, str(config['bare_repo'])]))
