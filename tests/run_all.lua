--[[
  tests/run_all.lua
  Version: 4 -- see VERSIONS.md (repo root) before editing this file.

  See NOTES.md and TESTING.md (repo root) first if you haven't already.
  Central entry point: runs every *_spec.lua in this directory through
  chai's runner + reporter and prints one combined report.

  Modeled directly on chai_repo's own tests/run_all.lua (same overall
  shape: package.path setup, flag parsing, one combined TestSuite) --
  full credit there, this is a light adaptation for this project's
  layout (chai is vendored under tests/vendor/chai/ here, since this
  project is meant to be usable standalone -- see NOTES.md).

  Usage (from the repo root):
    lua5.4 tests/run_all.lua
    lua5.4 tests/run_all.lua --verbose   -- also prints per-test PASS lines
    lua5.4 tests/run_all.lua --summary   -- just the totals table
]]

-- Make the project's own `reactive.*` modules, this directory's spec
-- files, and the vendored chai/log/reporter all requireable no matter
-- what directory this is invoked from.
local scriptDir = (arg and arg[0] or ""):match("(.*/)") or "./"
package.path = scriptDir .. "?.lua;"
  .. scriptDir .. "vendor/chai/?.lua;"
  .. scriptDir .. "vendor/chai/?/init.lua;"
  .. scriptDir .. "../?.lua;"
  .. scriptDir .. "../?/init.lua;"
  .. package.path

local ts = require("chai.runner")
local Reporter = require("reporter")

-- Parse simple flags, same set chai_repo's own runner supports.
local verbosity = Reporter.VERBOSITY.NORMAL
for _, a in ipairs(arg or {}) do
  if a == "--verbose" or a == "-v" then
    verbosity = Reporter.VERBOSITY.VERBOSE
  elseif a == "--summary" or a == "-s" then
    verbosity = Reporter.VERBOSITY.SUMMARY
  end
end
Reporter.configure({ verbosity = verbosity })

-- Every spec file in this directory, in a fixed, deliberate order:
-- dep+effect first (the lowest-level pieces), then ref (builds on
-- dep+effect), then reactive (builds on dep+effect, also touches ref
-- for the interop tests) -- failures are easiest to interpret in this
-- dependency order, same reasoning chai_repo's own SPECS list uses.
local SPECS = {
  "dep_effect_spec",
  "ref_spec",
  "reactive_spec",
  "watch_spec",
  "scope_spec",
  "stdlib_interop_spec",
}

-- describe/it/expect are installed as globals by ts.TestSuite() for the
-- duration of the callback below (see chai_repo's chai/runner.lua) --
-- no extra global wiring needed here beyond what TestSuite itself does.
local root = ts.TestSuite("reactive.lua test suite", function()
  for _, specName in ipairs(SPECS) do
    ts.describe(specName, function()
      require(specName)()
    end)
  end
end)

Reporter:report(root)

if root.failCount > 0 then
  os.exit(1)
end
