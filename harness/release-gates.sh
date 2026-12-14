#!/bin/sh
# SPDX-License-Identifier: 0BSD
# Local release gates for one title: release-gates.sh <title> --app <App.app> [options]. See release_gates.py.
exec python3 -I "$(cd "$(dirname "$0")" && pwd)/release_gates.py" "$@"
