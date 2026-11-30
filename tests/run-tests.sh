#!/usr/bin/env bash
# tests/run-tests.sh — safety-first test runner.
#
# Never deletes tracked files. Aborts on the first unexpected state.
# Uses git's notion of sparse-checkout state (config), not file existence.

set -euo pipefail
cd "$(dirname "$0")/.."

CHAI_DIR="tests/vendor/chai"
LUA="${LUA:-lua5.4}"

die() { echo "ERROR: $*" >&2; exit 1; }

# --- Preconditions ---------------------------------------------------------
[ -f tests/run_all.lua ] || die "tests/run_all.lua not found — run from repo root."
git rev-parse --is-inside-work-tree >/dev/null 2>&1 \
    || die "not a git checkout — cannot initialize submodule."

sparse_active=$(git config --get --bool core.sparseCheckout 2>/dev/null || echo false)
if [ "$sparse_active" = "true" ]; then
    die "parent repo has an ACTIVE sparse-checkout. Run 'make fix-sparse' first."
fi

# Stale file? Remove it — git says sparse-checkout is off.
if [ -f .git/info/sparse-checkout ]; then
    echo ">> Removing stale .git/info/sparse-checkout (sparse-checkout is off)"
    rm -f .git/info/sparse-checkout
fi

[ -f .gitmodules ] || die "no .gitmodules. Run:
  git submodule add https://github.com/orhpel/chai.lua.git tests/vendor/chai
  git commit -m 'Add chai.lua as test submodule'"
grep -q 'path = tests/vendor/chai' .gitmodules \
    || die ".gitmodules does not list tests/vendor/chai."

# --- Submodule init --------------------------------------------------------
echo ">> Initializing chai submodule (if needed)..."
git submodule update --init --recursive
[ -e "$CHAI_DIR/.git" ] \
    || die "$CHAI_DIR is not an initialized submodule."

# --- Sparse checkout -------------------------------------------------------
echo ">> Applying sparse-checkout (src/ only) to chai..."
git -C "$CHAI_DIR" sparse-checkout init --cone
git -C "$CHAI_DIR" sparse-checkout set src
git -C "$CHAI_DIR" checkout

[ -d "$CHAI_DIR/src" ] || die "$CHAI_DIR/src not found after sparse checkout."
[ -n "$(find "$CHAI_DIR/src" -maxdepth 1 -name '*.lua' -print -quit)" ] \
    || die "no .lua files in $CHAI_DIR/src."

# --- Flatten ---------------------------------------------------------------
echo ">> Flattening chai/src/*.lua into $CHAI_DIR/..."
cp -fv "$CHAI_DIR/src"/*.lua "$CHAI_DIR/"

# --- Run -------------------------------------------------------------------
echo ">> Running tests with $LUA..."
export LUA_PATH="tests/vendor/?.lua;tests/vendor/?/init.lua;${LUA_PATH:-};;"
exec "$LUA" tests/run_all.lua "$@"
