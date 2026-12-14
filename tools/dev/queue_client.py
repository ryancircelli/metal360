# SPDX-License-Identifier: 0BSD
"""Client access to the machine's queue; no scheduling or daemon lifecycle policy."""
import json
import os
from pathlib import Path

SPOOL = os.path.abspath(os.path.expanduser(os.environ.get('RUNQ_SPOOL', '~/Games/Xbox360/bo2-build/runq')))
D = {k: os.path.join(SPOOL, k) for k in ('queue', 'running', 'remote', 'done')}


def backend(tool):
    path = os.path.expanduser(os.environ.get('METAL360_' + tool.upper(), os.path.join(SPOOL, 'bin', tool)))
    if not os.path.isfile(path):
        raise SystemExit(f'{tool}: no installed queue at {path}; set RUNQ_SPOOL or METAL360_{tool.upper()}')
    return path


def rjson(path, default=None):
    try:
        with open(path) as f:
            return json.load(f)
    except (OSError, ValueError):
        return default


def wjson(path, obj):
    Path(path).parent.mkdir(parents=True, exist_ok=True)
    tmp = f'{path}.{os.getpid()}.tmp'
    with open(tmp, 'w') as f:
        json.dump(obj, f, indent=1)
    os.replace(tmp, path)


def find_done(jid):
    return os.path.join(D['done'], jid + '.json')
