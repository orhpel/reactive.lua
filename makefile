# makefile for reactive.lua
#
# Safety-first: this makefile NEVER deletes tracked files. The only
# destructive operation is `make clean`, which is explicit and
# path-checked.
#
# chai is a git submodule at tests/vendor/chai. Its sources live under
# src/; we sparsely check out src/ and copy the .lua files up so that
# a single LUA_PATH entry (tests/vendor) makes require("chai") work.

SHELL := /bin/bash
.SHELLFLAGS := -eu -o pipefail -c
MAKEFLAGS += --no-builtin-rules
.DELETE_ON_ERROR:
.DEFAULT_GOAL := help

REPO_ROOT := $(CURDIR)
CHAI_DIR  := $(REPO_ROOT)/tests/vendor/chai
LUA       ?= lua5.4

# git's ground truth: is sparse-checkout actually enabled?
# (config value, not file existence)
SPARSE_ACTIVE := $(shell git -C "$(REPO_ROOT)" config --get --bool core.sparseCheckout 2>/dev/null || echo false)

.PHONY: help doctor setup fix-sparse flatten test clean

help:
	@echo "reactive.lua — available targets:"
	@echo ""
	@echo "  doctor     Print diagnostics (no changes made)"
	@echo "  fix-sparse Remove stale/active parent sparse-checkout safely"
	@echo "  setup      Initialize chai submodule + sparse-checkout src/"
	@echo "  flatten    Copy chai/src/*.lua up into tests/vendor/chai/"
	@echo "  test       Run the test suite (implies setup + flatten)"
	@echo "  clean      Remove the flattened .lua copies (explicit only)"
	@echo "  help       Show this message"

doctor:
	@echo "repo root : $(REPO_ROOT)"
	@echo "chai dir  : $(CHAI_DIR)"
	@echo "lua       : $(LUA)"
	@echo ""
	@printf "tests/run_all.lua exists?       "; \
		test -f tests/run_all.lua && echo yes || echo NO
	@printf ".gitmodules exists?             "; \
		test -f .gitmodules && echo yes || echo NO
	@printf "tests/vendor/chai exists?       "; \
		test -d "$(CHAI_DIR)" && echo yes || echo NO
	@printf "tests/vendor/chai is submodule? "; \
		test -e "$(CHAI_DIR)/.git" && echo yes || echo NO
	@printf "chai/src exists?                "; \
		test -d "$(CHAI_DIR)/src" && echo yes || echo NO
	@printf "parent sparse-checkout (git)?   "; \
		git config --get --bool core.sparseCheckout 2>/dev/null || echo "(unset)"
	@printf "parent sparse-checkout file?    "; \
		test -f .git/info/sparse-checkout && echo present || echo absent

# Safely clean up stale or active parent sparse-checkout.
# - Removes the stale file if git considers sparse-checkout off.
# - If sparse-checkout is actually active, disables it.
# - Restores tracked files from HEAD (merge mode preserves local edits).
fix-sparse:
	@echo ">> [fix-sparse] Current state:"
	@printf "   core.sparseCheckout: "; \
		git config --get --bool core.sparseCheckout 2>/dev/null || echo "(unset)"
	@printf "   .git/info/sparse-checkout: "; \
		test -f .git/info/sparse-checkout && echo present || echo absent
	@echo ">> [fix-sparse] Disabling sparse-checkout via git (no-op if already off)..."
	git -C "$(REPO_ROOT)" sparse-checkout disable 2>/dev/null || true
	@echo ">> [fix-sparse] Removing stale file if still present..."
	rm -f "$(REPO_ROOT)/.git/info/sparse-checkout"
	git -C "$(REPO_ROOT)" config --unset core.sparseCheckout 2>/dev/null || true
	git -C "$(REPO_ROOT)" config --unset core.sparseCheckoutCone 2>/dev/null || true
	@echo ">> [fix-sparse] Restoring tracked files from HEAD (safe)..."
	git -C "$(REPO_ROOT)" read-tree -mu HEAD
	@echo ">> [fix-sparse] Done. Run 'make doctor' to verify."

setup:
	@echo ">> [setup] Checking preconditions..."
	test -f "tests/run_all.lua" || { \
		echo "ERROR: tests/run_all.lua not found — run from repo root."; exit 1; }
	@if [ "$(SPARSE_ACTIVE)" = "true" ]; then \
		echo "ERROR: parent repo has an ACTIVE sparse-checkout."; \
		echo "       Run 'make fix-sparse' first."; \
		exit 1; fi
	@if [ -f "$(REPO_ROOT)/.git/info/sparse-checkout" ]; then \
		echo ">> [setup] Removing stale .git/info/sparse-checkout"; \
		echo "          (git reports sparse-checkout is NOT active — file is leftover)"; \
		rm -f "$(REPO_ROOT)/.git/info/sparse-checkout"; fi
	test -f .gitmodules || { \
		echo "ERROR: no .gitmodules found."; \
		echo "       Run: git submodule add https://github.com/orhpel/chai.lua.git tests/vendor/chai"; \
		echo "       Then: git commit -m 'Add chai.lua as test submodule'"; \
		exit 1; }
	grep -q 'path = tests/vendor/chai' .gitmodules || { \
		echo "ERROR: .gitmodules does not list tests/vendor/chai."; exit 1; }
	@echo ">> [setup] Initializing chai submodule..."
	git submodule update --init --recursive
	test -e "$(CHAI_DIR)/.git" || { \
		echo "ERROR: $(CHAI_DIR) is not an initialized submodule."; exit 1; }
	@echo ">> [setup] Applying sparse-checkout (src/ only) to chai..."
	git -C "$(CHAI_DIR)" sparse-checkout init --cone
	git -C "$(CHAI_DIR)" sparse-checkout set src
	git -C "$(CHAI_DIR)" checkout

flatten: setup
	@echo ">> [flatten] Verifying chai/src/..."
	test -d "$(CHAI_DIR)/src" || { \
		echo "ERROR: $(CHAI_DIR)/src not found."; exit 1; }
	@echo ">> [flatten] Copying chai/src/*.lua up into $(CHAI_DIR)/..."
	cp -fv "$(CHAI_DIR)/src"/*.lua "$(CHAI_DIR)/"

test: flatten
	@echo ">> [test] Running test suite..."
	LUA_PATH="tests/vendor/?.lua;tests/vendor/?/init.lua;$${LUA_PATH:-};;" \
		$(LUA) tests/run_all.lua

clean:
	@echo ">> [clean] Refusing to run unless tests/vendor/chai exists."
	test -d "$(CHAI_DIR)" || { \
		echo "ERROR: $(CHAI_DIR) not found — nothing to clean."; exit 1; }
	test -e "$(CHAI_DIR)/.git" || { \
		echo "ERROR: $(CHAI_DIR) is not a submodule — refusing to touch it."; exit 1; }
	@echo ">> [clean] Removing flattened .lua copies (not chai/src/)..."
	find "$(CHAI_DIR)" -maxdepth 1 -type f -name '*.lua' -delete
	@echo ">> [clean] Done. chai/src/ is untouched."
