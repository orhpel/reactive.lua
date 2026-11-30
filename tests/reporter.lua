--[[
  reporter/reporter.lua

  New Reporter for chai_testsuite.lua's SuiteNode data (root.results /
  root.durations / root.traces / root.stats -- see chai_testsuite.lua's
  header comment for the exact shape). Complete rebuild, per
  reporter-spec.md -- no code or structure carried over from the old
  placeholder Reporter, which depended on proprietary globals
  (log.RED/log.buffer/etc.) and had to hand-roll ANSI-aware word-wrap
  (findLastColor/wrapText) to survive line breaks without losing color.

  CENTRAL DESIGN IDEA (reporter-spec.md section 2): this Reporter is
  itself just a CONSUMER of log.lua -- it builds its own logger instance
  and produces all output via ordinary log.info()/log.table()/log.color.*
  calls. That means colors-on/off, file output, and correct word-wrap of
  long failure messages all come for free from log.lua's own machinery
  (segments keep text/style separate from the start, so there's nothing
  equivalent to findLastColor's problem to solve here at all).

  EXTENSIBILITY (reporter-spec.md section 7): built as an inheritable
  "class" from the start (Reporter.__index = Reporter, same pattern as
  log.lua's own Logger). A different reporter (e.g. an HTML one, planned
  as a later addition, not part of this file) is built via
  `setmetatable({}, { __index = Reporter })` and overrides only the
  methods that need to differ -- most likely `writeTestLine` and
  `writeGroupTitle` for a from-scratch output format, while reusing
  `report`'s overall traversal logic.

  Usage:
    local Reporter = require("reporter.reporter")
    local ts = require("chai_testsuite")
    Reporter.configure({ verbosity = "verbose" })
    local root = ts.TestSuite("my tests", function() ... end)
    Reporter:report(root) -- colon call: `report` is a method (uses `self`),
                          -- so a subclass overriding it still works polymorphically
]]

local log = require("log")

local Reporter = {}
Reporter.__index = Reporter

Reporter.VERBOSITY = { SUMMARY = "summary", NORMAL = "normal", VERBOSE = "verbose" }

-- Reporter's own logger instance (reporter-spec.md section 2): exposed
-- directly rather than behind a proxy method, so the user can reach the
-- full log.lua config surface (colors, file output, ...) with zero new
-- API to learn:
--   Reporter.logger:configure({ file = { enabled = true, path = "..." } })
Reporter.logger = log.new("Reporter")

Reporter._config = {
  verbosity = Reporter.VERBOSITY.NORMAL,
}

-- Simple, shallow, single-level merge -- deliberately NOT log.lua's full
-- recursive deepMerge (there's no nested config structure here worth that
-- complexity yet; if that changes, revisit).
function Reporter.configure(overrides)
  assert(type(overrides) == "table", "Reporter.configure() expects a table")
  for k, v in pairs(overrides) do
    Reporter._config[k] = v
  end
end

-- ============================================================
-- Traversal / rendering
-- ============================================================

-- One line for a single test result. THE method most likely to be
-- overridden by a subclass for a different line format (see the file
-- header's extensibility note) -- kept as a single, self-contained unit
-- for exactly that reason, rather than being inlined into writeResultsTree.
function Reporter:writeTestLine(name, passed, message, duration, trace, depth)
  local indent = string.rep("  ", depth or 0)
  local badge = passed and log.color.bold(log.color.green("[PASS]")) or log.color.bold(log.color.red("[FAIL]"))

  local durationText = nil
  if Reporter._config.verbosity == Reporter.VERBOSITY.VERBOSE and duration then
    durationText = string.format(" (%.3fs)", duration)
  end

  if durationText then
    self.logger:info(indent, badge, name, durationText)
  else
    self.logger:info(indent, badge, name)
  end

  if not passed then
    self.logger:error(indent, "  ", message)
    if Reporter._config.verbosity == Reporter.VERBOSITY.VERBOSE and trace then
      self.logger:error(indent, "  Stack trace:", trace)
    end
  end
end

-- A describe()-block title line (group()'d children are flattened by
-- chai_testsuite.lua and never reach this -- see its recordChild()).
function Reporter:writeGroupTitle(name, depth)
  if not name or name == "" then
    return
  end
  self.logger:info(string.rep("  ", depth or 0), log.color.bold(log.color.blue(name)))
end

-- Recursively walks one `results` subtree (and the matching `durations`/
-- `traces` subtrees, which mirror its shape key-for-key -- see
-- chai_testsuite.lua). Skipped ENTIRELY when verbosity is "summary" (see
-- report() below) -- this function is never even called in that case.
function Reporter:writeResultsTree(node, depth)
  for _, name in ipairs(node.order) do
    local value = node.results[name]
    if value == true then
      self:writeTestLine(name, true, nil, node.durations[name], nil, depth)
    elseif type(value) == "table" and type(value[1]) == "string" then
      -- A failed leaf: { message }.
      self:writeTestLine(name, false, value[1], node.durations[name], node.traces[name], depth)
    elseif type(value) == "table" then
      -- A nested describe() subtree -- recurse into the full child node.
      self:writeGroupTitle(name, depth)
      self:writeResultsTree(node.childNodes[name], (depth or 0) + 1)
    end
  end
end

-- The final summary: total counts, plus (if any describe() blocks exist
-- directly under `root`) a per-suite log.table() -- reporter-spec.md
-- section 4's decision to reserve log.table() for this FLAT case rather
-- than individual, variably-indented test lines.
function Reporter:writeSummary(root)
  self.logger:info(" ")
  self.logger:info(log.color.bold(log.color.blue("Test: " .. tostring(root.name))))
  self.logger:info(
    "Tests:", root.testCount,
    "Passed:", log.color.green(tostring(root.passCount)),
    "Failed:", log.color.red(tostring(root.failCount))
  )

  if root.stats then
    local rows = {}
    for _, name in ipairs(root.order) do
      local stat = root.stats[name]
      if stat then
        rows[#rows + 1] = { suite = name, total = stat.total, passed = stat.passed, failed = stat.failed }
      end
    end
    self.logger:info(log.table(rows, { "suite", "total", "passed", "failed" }))
  end
end

-- Main entry point (reporter-spec.md's `Reporter.report(root)`). `root`
-- is whatever chai_testsuite.lua's TestSuite(...) returned.
function Reporter:report(root)
  self:writeSummary(root)

  if Reporter._config.verbosity == Reporter.VERBOSITY.SUMMARY then
    return
  end

  self.logger:info(" ")
  self:writeResultsTree(root, 0)
end

return Reporter
