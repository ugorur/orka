#!/usr/bin/env bash
# Google Antigravity's official CLI. The Python bridge uses argv, not a shell.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
case "$(uname -s)" in MINGW*|MSYS*|CYGWIN*) py=python;; *) py=python3;; esac
"$py" -I "$here/agy.py" cli
