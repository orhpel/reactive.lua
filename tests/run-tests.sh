#!/usr/bin/env bash
# ========================================================
# Run the reactive.lua test suite.
#
# Initializes the chai submodule, applies sparse checkout to src/, then
# copies chai/src/*.lua up into tests/vendor/chai/ so that a single
# LUA_PATH entry (tests/vendor) makes require("chai") work.

set -euo pipefail

cd "$(dirname "$0")/.."

CHAI_DIR="tests/vendor/chai"
CHAI_SRC="$CHAI_DIR/src"
LUA="${LUA:-lua5.4}"

if [ ! -e "$CHAI_DIR/.git" ]; then
  if ! git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    echo "Error: not a git checkout. Clone with git, or place chai" >&2
    echo "manually into $CHAI_DIR/." >&2
    exit 1
  fi
  echo ">> Initializing chai submodule..."
   git submodule update --init --recursive
fi

echo ">> Restricting chai checkout to src/ ..."
git -C "$CHAI_DIR" sparse-checkout init --cone 2>/dev/null || true
git -C "$CHAI_DIR" sparse-checkout set src
git -C "$CHAI_DIR" checkout -q

echo ">> Flattening chai/src/ into $CHAI_DIR/ ..."
cp -f "$CHAI_SRC"/*.lua "$CHAI_DIR"/

export LUA_PATH="tests/vendor/?.lua;tests/vendor/?/init.lua;${LUA_PATH:-};;"

exec "$LUA" tests/run_all.lua "$@"
