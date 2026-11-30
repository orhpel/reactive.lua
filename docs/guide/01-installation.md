# Installation

Good news: there isn't much to install. `reactive.lua` is a plain Lua
package with zero external dependencies — no LuaRocks, no build step,
nothing to compile.

## Requirements

- **Lua 5.4.** That's it. (If you're on an OpenComputers build, check
  that it's running a 5.4-based Lua — most modern ones are.)

## Getting it

Copy the `reactive/` folder into your project, wherever your `require`
path already looks. A typical layout:

```
your-project/
  reactive/          <- this whole folder, straight from the repo
    init.lua
    dep.lua
    effect.lua
    ref.lua
    reactive.lua
    watch.lua
    scope.lua
  main.lua
```

Then, from anywhere `your-project` is on the Lua path:

```lua
local reactive = require("reactive")
```

That single `require` is all you ever need — `reactive/init.lua` is
the one public entry point, and it pulls in everything else for you.
You never need to `require("reactive.ref")` or poke at the other files
directly (unless you're doing something advanced — see
[`reactive.internal`](../reference/README.md#internal-access) in the
reference).

## Running on OpenComputers

If you're embedding this in an OpenComputers world: same deal, just
make sure the `reactive/` folder ends up somewhere your computer's
filesystem/`require` setup can see it. Nothing OpenComputers-specific
to configure beyond that — the library was written with OC's per-tick
instruction budget in mind, but that only affects how the *internals*
are written, not how you use it.

## Verifying it works

If you grabbed the repo (not just the `reactive/` folder), it ships with
a full test suite. The suite depends on
[chai.lua](https://github.com/orhpel/chai.lua), pinned as a **git
submodule** at `tests/vendor/chai`. Chai stores its sources under
`src/`; the setup scripts flatten `chai/src/*.lua` into
`tests/vendor/chai/`, so you add **one** entry to `LUA_PATH` —
`tests/vendor` — and every vendored package is reachable.

### First-time setup (git clone only)

```sh
make setup
# or, without make:
git submodule update --init --recursive
git -C tests/vendor/chai sparse-checkout init --cone
git -C tests/vendor/chai sparse-checkout set src
git -C tests/vendor/chai checkout
cp -f tests/vendor/chai/src/*.lua tests/vendor/chai/
```

### Run the tests

```sh
make test
# or, without make:
./tests/run-tests.sh
```

Both targets initialize the submodule, apply the `src`-only sparse
checkout, flatten `chai/src/*.lua` into `tests/vendor/chai/`, set
`LUA_PATH="tests/vendor/?.lua;tests/vendor/?/init.lua;;"`, and run
`lua5.4 tests/run_all.lua`.

Manually:

```sh
LUA_PATH="tests/vendor/?.lua;tests/vendor/?/init.lua;;" \
  lua5.4 tests/run_all.lua
```

### What if I downloaded a ZIP, not a git clone?

Submodule + sparse checkout require a git checkout. If you grabbed a
ZIP, either:

- clone the repo with `git` (recommended — submodules and sparse
  checkout just work), or
- download chai manually and copy its `src/*.lua` into
  `tests/vendor/chai/`.

`reactive.lua` itself — the thing you actually want to *use* — needs
none of this. Copying the `reactive/` folder remains the entire
installation procedure; the submodule is only needed to run the test
suite.

Onward to [`ref()` and `effect()`](02-ref-and-effect.md)!