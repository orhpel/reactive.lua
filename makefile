# Makefile for reactive.lua
#
# chai.lua is tracked as a git submodule at tests/vendor/chai and
# sparsely checked out to src/. After checkout, its src/ contents are
# copied up into tests/vendor/chai/ so that `require("chai")` resolves
# from tests/vendor directly. Add tests/vendor to LUA_PATH once, and
# every vendored package is reachable.

LUA              ?= lua5.4
CHAI_DIR         := tests/vendor/chai
CHAI_SRC         := $(CHAI_DIR)/src
LUA_PATH_EXTRA   := tests/vendor/?.lua;tests/vendor/?/init.lua

.PHONY: all test setup flatten clean help

all: test

setup:
	@echo ">> Ensuring chai submodule is initialized..."
	@git submodule update --init --recursive
	@echo ">> Restricting chai checkout to src/ ..."
	@git -C $(CHAI_DIR) sparse-checkout init --cone 2>/dev/null || true
	@git -C $(CHAI_DIR) sparse-checkout set src
	@git -C $(CHAI_DIR) checkout -q

flatten: setup
	@echo ">> Flattening chai/src/ into $(CHAI_DIR)/ ..."
	@cp -f $(CHAI_SRC)/*.lua $(CHAI_DIR)/

test: flatten
	@echo ">> Running tests with $(LUA)..."
	@LUA_PATH="$(LUA_PATH_EXTRA);$${LUA_PATH:-};;" $(LUA) tests/run_all.lua

clean:
	@echo ">> Removing flattened chai files..."
	@find $(CHAI_DIR) -maxdepth 1 -name '*.lua' -delete

help:
	@echo "reactive.lua — available targets:"
	@echo ""
	@echo "  setup    Init chai submodule + sparse-checkout src/"
	@echo "  flatten  Copy chai/src/*.lua up into tests/vendor/chai/"
	@echo "  test     Run tests (implies flatten)"
	@echo "  clean    Remove flattened .lua files from tests/vendor/chai/"
	@echo "  help     Show this message"
