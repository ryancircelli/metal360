#!/usr/bin/env python3
# SPDX-License-Identifier: 0BSD
"""runq live, repo queue client: a thin host for the one canonical client in runq-home/runq_live.py.

The scheduler remains installed in RUNQ_SPOOL; this host never imports daemon code. It supplies the
helpers runq would otherwise provide (on top of queue_client) and then executes the canonical file in
this namespace, so the live client has exactly one implementation and cannot drift.
"""
# pylint: disable=undefined-variable
import os, subprocess, sys

HERE = os.path.dirname(os.path.abspath(__file__))
CANONICAL = os.path.join(HERE, 'runq-home', 'runq_live.py')
sys.path.insert(0, HERE)
from queue_client import SPOOL, D, backend, rjson, wjson, find_done  # noqa: E402,F401
sys.path.insert(0, os.path.abspath(os.path.join(HERE, '..', '..', 'harness')))
from app_context import check_app  # noqa: E402


def cmd_wait(ids, timeout=None):
    """Same contract as runq's cmd_wait: 124 when the timeout passes with jobs still pending."""
    try:
        return subprocess.call([backend('runq'), 'wait', *ids], timeout=timeout)
    except subprocess.TimeoutExpired:
        return 124


def cmd_cancel(ids):
    return subprocess.call([backend('runq'), 'cancel', *ids])


def live_app_preflight(app):
    check_app(app, require_headless=True)


_STANDALONE = True
with open(CANONICAL) as _f:
    exec(compile(_f.read(), CANONICAL, 'exec'), globals())
