--[[
  log.lua - Log library for FicsIt-Networks (Satisfactory, Lua 5.4 / Eris)
  Version: 1 -- tracked in VERSIONS.md (repo root) for chai.lua sessions'
  benefit only (this is a separate sibling project, developed in its own
  sessions -- see NOTES.md's "sibling project" note and LOG_NOTES.md).

  Current implementation status: Steps 1-4 of the specification.
    - Level constants, config object (global + per instance), log.new()
    - Level/tag filtering (cheap check BEFORE any formatting)
    - Basic API (debug/info/warning/error/fatal), automatic parameter
      separation, *f variants (printf-style via string.format)
    - Segment/color architecture (flat segment list, VT100/SGR rendering)
    - Table pretty-printing incl. cycle detection, configurable colors

  NOT part of this implementation status (see NOTES.md for details/TODOs):
    - File sink with buffering/crash safety/Eris persistence (Step 5)
    - debug module integration / caller info (Step 6)

  See /mnt/user-data/outputs/log-library-spec.md for the full spec and
  NOTES.md (in the same directory as this file) for the current
  implementation progress and open decisions.
]]

local M = {}

-- ===========================================================================
-- Level constants
-- ===========================================================================

local LEVEL = {
  DEBUG = 0,
  INFO = 1,
  WARNING = 2,
  ERROR = 3,
  FATAL = 4,
}

local LEVEL_NAMES = {
  [0] = "DEBUG",
  [1] = "INFO",
  [2] = "WARNING",
  [3] = "ERROR",
  [4] = "FATAL",
}

M.LEVEL = LEVEL

-- ===========================================================================
-- Helper functions
-- ===========================================================================

-- Deep copy of simple config tables (no cycles to worry about -- config
-- objects are plain data). A table WITH a metatable (e.g. a callable
-- object like a chai.spy() used as console.output, or any other object
-- with identity/behavior) is treated as an OPAQUE value instead: returned
-- as-is, never cloned. Cloning would silently strip its metatable (a
-- plain-table copy has none), turning a callable object into a plain,
-- uncallable table -- exactly the kind of bug that's easy to introduce
-- and hard to notice until something tries to call it.
local function deepcopy(t)
  if type(t) ~= "table" then
    return t
  end
  if getmetatable(t) then
    return t
  end
  local copy = {}
  for k, v in pairs(t) do
    copy[k] = deepcopy(v)
  end
  return copy
end

-- Recursively merges `overrides` into `base` (destructive, mutates base).
-- Only PLAIN table values (no metatable on either side) are merged
-- recursively; everything else -- including metatable-bearing tables, see
-- deepcopy() above -- is treated as a single opaque value and overwrites
-- `base[k]` wholesale (via deepcopy(), which passes it through unchanged).
-- `nil` values in overrides are NOT interpreted as "delete this value"
-- (not cleanly distinguishable in Lua from "key was never set") -- anyone
-- wanting to reset a value should explicitly set it to false or a sentinel.
local function deepMerge(base, overrides)
  for k, v in pairs(overrides) do
    if type(v) == "table" and not getmetatable(v)
        and type(base[k]) == "table" and not getmetatable(base[k]) then
      deepMerge(base[k], v)
    else
      base[k] = deepcopy(v)
    end
  end
  return base
end

-- Turns a list {"a", "b", "c"} into a set {a=true, b=true, c=true}, so tag
-- lookups are O(1) instead of a linear scan on every log call. If the
-- value is already a set (or "*"/nil), it is passed through unchanged.
local function toSet(listOrSet)
  if listOrSet == nil or listOrSet == "*" then
    return listOrSet
  end
  -- Heuristic: if index 1 exists, we assume this is a list.
  if listOrSet[1] ~= nil then
    local set = {}
    for _, v in ipairs(listOrSet) do
      set[v] = true
    end
    return set
  end
  return listOrSet -- was already a set
end

-- ===========================================================================
-- Segment architecture (Step 3)
-- ===========================================================================
-- Log messages are built internally as a flat list of segments
-- ({text=string, style=table|nil}), NOT as a finished string. This allows
-- sink-dependent rendering (console with VT100 codes, file without) and
-- keeps the visible character length independent of escape codes (relevant
-- for the Step 4 line-width calculation).
--
-- NOTE on the nesting limitation: segments are FLAT for Step 3 (siblings,
-- no parent-child tree structure). Color composition like
-- `log.color.bold(log.color.red(text))` merges styles into ONE segment
-- instead of forming a real segment tree. The stack mechanism described in
-- the spec (4.3) (reset + re-emit of the previous state when leaving a
-- segment) is therefore trivial for v1: since all top-level segments are
-- siblings, a plain SGR_RESET after each styled segment is enough -- there
-- is no "previous outer state" to return to. A real segment tree (e.g. a
-- colored table INSIDE an already colored line) only becomes relevant once
-- Step 4 (pretty-print) is combined with colors -- see NOTES.md for the
-- TODO note on this.

local SEGMENT_MT = {} -- unique marker to distinguish segments from plain tables

local function isSegment(v)
  return type(v) == "table" and getmetatable(v) == SEGMENT_MT
end

local function newSegment(text, style)
  return setmetatable({ text = text, style = style or {} }, SEGMENT_MT)
end

-- A "pending" segment wraps a raw TABLE value that hasn't been pretty-
-- printed yet (no `cfg` available at `log.color.*` call time). It carries
-- the outer style plus the raw value; resolved later in buildArgSegments()
-- once `cfg` is available, via formatValueToSegments() + mergeOuterStyle().
-- Distinguished from a resolved segment by `.pending == true` (text is nil).
local function newPendingSegment(value, style)
  return setmetatable({ pending = true, pendingValue = value, style = style or {} }, SEGMENT_MT)
end

-- A "table view" segment wraps the (validated) rows/columns for
-- log.table(rows, columns) -- see M.table() below. Resolved later in
-- buildArgSegments() (once `cfg` is available) via tableViewSegments().
-- Distinguished from other segment kinds by `.tableView == true` (has
-- neither `.text` nor `.pendingValue`).
local function newTableSegment(rows, columns)
  return setmetatable({ tableView = true, rows = rows, columns = columns, style = {} }, SEGMENT_MT)
end

M._isSegment = isSegment -- exported for tests/debugging

-- SGR code tables (see spec section 4.4) -- only 3/4-bit colors + the most
-- common text attributes, no 256-color/truecolor.
local SGR_RESET = "\27[0m"

local FG_CODES = {
  black = 30, red = 31, green = 32, yellow = 33, blue = 34, magenta = 35, cyan = 36, white = 37,
  brightBlack = 90, brightRed = 91, brightGreen = 92, brightYellow = 93,
  brightBlue = 94, brightMagenta = 95, brightCyan = 96, brightWhite = 97,
}

local BG_CODES = {
  black = 40, red = 41, green = 42, yellow = 43, blue = 44, magenta = 45, cyan = 46, white = 47,
  brightBlack = 100, brightRed = 101, brightGreen = 102, brightYellow = 103,
  brightBlue = 104, brightMagenta = 105, brightCyan = 106, brightWhite = 107,
}

-- Builds the full SGR escape sequence for a style object. Returns "" if no
-- attributes are set (in that case no escape code is emitted).
local function styleToAnsi(style)
  local codes = {}
  if style.bold then codes[#codes + 1] = 1 end
  if style.faint then codes[#codes + 1] = 2 end
  if style.underline then codes[#codes + 1] = 4 end
  if style.reverse then codes[#codes + 1] = 7 end
  if style.crossedOut then codes[#codes + 1] = 9 end
  if style.fg and FG_CODES[style.fg] then codes[#codes + 1] = FG_CODES[style.fg] end
  if style.bg and BG_CODES[style.bg] then codes[#codes + 1] = BG_CODES[style.bg] end
  if #codes == 0 then
    return ""
  end
  return "\27[" .. table.concat(codes, ";") .. "m"
end

-- Creates a style wrapper function for `log.color.*`. `field` is
-- "fg"/"bg"/"bold"/"faint"/"underline"/"reverse"/"crossedOut", `value` is
-- the value to set (a color name string, or `true` for boolean attributes).
-- Three cases:
--   1. `input` is a raw TABLE (not yet a segment): becomes a PENDING
--      segment (see newPendingSegment()) -- pretty-printing happens later
--      once `cfg` is available (buildArgSegments() -> mergeOuterStyle()).
--   2. `input` is already a segment (resolved OR pending): style is
--      merged, preserving whichever kind it was (composition example:
--      `log.color.bold(log.color.red(text))` for resolved text, or
--      `log.color.bold(log.color.red(someTable))` for a pending table).
--   3. `input` is a plain scalar: resolved immediately (as before), no
--      `cfg` needed for scalars.
local function styleWrapper(field, value)
  return function(input)
    if isSegment(input) then
      if input.tableView then
        error("log.color.*: cannot wrap a log.table(...) result -- table views aren't colorable this way", 2)
      end
      local mergedStyle = {}
      for k, v in pairs(input.style) do
        mergedStyle[k] = v
      end
      mergedStyle[field] = value
      if input.pending then
        return newPendingSegment(input.pendingValue, mergedStyle)
      end
      return newSegment(input.text, mergedStyle)
    elseif type(input) == "table" then
      return newPendingSegment(input, { [field] = value })
    else
      return newSegment(tostring(input), { [field] = value })
    end
  end
end

M.color = {}
local bgName
for name, _ in pairs(FG_CODES) do
  M.color[name] = styleWrapper("fg", name)
  bgName = "bg" .. name:sub(1, 1):upper() .. name:sub(2)
  M.color[bgName] = styleWrapper("bg", name)
end
M.color.bold = styleWrapper("bold", true)
M.color.faint = styleWrapper("faint", true)
M.color.underline = styleWrapper("underline", true)
M.color.reverse = styleWrapper("reverse", true)
M.color.crossedOut = styleWrapper("crossedOut", true)

-- log.table(rows, columns) -- renders an array of similarly-shaped tables
-- as an aligned, column-based view instead of the usual nested {}/[]
-- pretty-print. Intended for logging a list of objects (e.g. players,
-- entities) where the caller wants to see specific properties side by
-- side, e.g.:
--   log.info("Players:", log.table(players, {"id", "name", "hp"}))
-- `columns` is a flat list of key names; missing properties render as the
-- literal word "nil" (deliberate user choice, not an empty cell -- makes
-- missing data visually obvious rather than blending into blank space).
-- Cell values that are themselves tables are NOT recursively pretty-printed
-- (would break column alignment) -- they fall back to a plain tostring(),
-- same as any other non-`__tostring` table would via scalarSegmentColored()
-- (see tableViewSegments() below, which does the actual rendering once
-- `cfg` is available).
--
-- Validation happens HERE (immediately, at the call site) rather than
-- deferred to resolution time in buildArgSegments() -- gives a correct,
-- immediate error location instead of a confusing failure deep inside the
-- dispatch machinery.
function M.table(rows, columns)
  assert(type(rows) == "table", "log.table(rows, columns): rows must be a table")
  assert(type(columns) == "table" and #columns > 0,
    "log.table(rows, columns): columns must be a non-empty array of key names")
  return newTableSegment(rows, columns)
end



local function makeDefaultConfig()
  return {
    minLevel = LEVEL.DEBUG,
    enabledTags = nil, -- nil/"*" = all tags active
    separator = "\t",  -- separator between automatically joined parameters

    console = {
      enabled = true,
      minLevel = nil, -- nil = inherits `minLevel` above
      colors = true,  -- controls VT100/SGR output, see renderAnsi()/renderPlain()
      -- Output function: signature (levelInt, string). Default = built-in `print`.
      -- In FIN this corresponds to the print function, which expects the
      -- log level as an int as its first parameter (0 Debug ... 4 Fatal).
      output = print,
    },

    file = {
      enabled = false,
      path = nil,
      minLevel = nil, -- nil = inherits `minLevel` above
      flushThresholdEntries = 20,   -- flush after this many buffered lines
      flushThresholdSeconds = 5,    -- flush after this many seconds since the last flush
      flushOnLevel = LEVEL.ERROR,   -- flush immediately for this level and above
      maxBufferedEntries = 1000,    -- hard cap; oldest entries are dropped (+ one-time
                                     -- warning) if io.open() keeps failing. false/0/nil disables.
    },

    maxTableDepth = 8, -- Step 4: hard depth limit for pretty-printing
    lineWidth = 80,    -- Step 4: static default (NO auto-detect via screen
                       -- component -- deliberate user decision). Determines
                       -- whether a table is rendered inline or multi-line.

    -- Step 6: whether to prepend caller info (source file:line) to each
    -- log line, via the `debug` library. Default OFF: `debug.getinfo()` is
    -- not free, and this way the cost is opt-in even in environments where
    -- `debug` is available. See getCallerInfo() below for the availability
    -- guard (some sandboxed Lua environments restrict/omit `debug`).
    includeCallerInfo = false,

    -- Group A, item 2: automatic coloring of the "[LEVEL]" prefix.
    -- Default OFF (opt-in, same reasoning as includeCallerInfo -- existing
    -- output shouldn't change unless explicitly requested). `levelColors`
    -- is a swappable table, same pattern as `prettyPrint` below.
    colorizeLevelPrefix = false,
    levelColors = {
      [LEVEL.DEBUG] = "brightBlack",
      [LEVEL.INFO] = "cyan",
      [LEVEL.WARNING] = "yellow",
      [LEVEL.ERROR] = "red",
      [LEVEL.FATAL] = "brightRed",
    },

    -- Step 4: color scheme for table pretty-printing. Deliberately kept as
    -- a separate, swappable table (user requirement: "may need to swap out
    -- just this one table later") -- simply override `prettyPrint.types` or
    -- `prettyPrint.bracketColor` via log.configure().
    prettyPrint = {
      bracketColor = "brightBlack", -- color for {}/[] -- "brackets always grey"
      keyColor = "blue",            -- color for table keys (values are colored by type, see `types` below)
      separatorColor = "brightBlack", -- color for structural punctuation: ", ", " = ", the trailing "," in
                                       -- multi-line mode. Same default as bracketColor (both are "structure",
                                       -- not data), but independently swappable/disableable (false = off).
      types = {
        ["nil"] = "brightBlack",
        boolean = "yellow",
        number = "cyan",
        string = "green",
        ["function"] = "magenta",
        table = "white",    -- used for cycle/reference markers, see prettyPrintTable()
        userdata = "blue",
        thread = "blue",
      },
    },
  }
end

-- Global (shared) configuration + versioning for the instances' config
-- cache (see Logger:_getConfig()).
M._globalConfig = makeDefaultConfig()
M._globalVersion = 0

-- Registered debug tags (see spec section 2.3: only registered tags are
-- recognized as tags, everything else is part of the actual message).
M._registeredTags = {}

-- ===========================================================================
-- Public module functions: configuration & tags
-- ===========================================================================

-- Merges the given config table into the global default configuration.
-- Affects all logger instances that have not overridden the respective
-- field themselves.
function M.configure(overrides)
  assert(type(overrides) == "table", "log.configure() expects a table")

  -- Convert enabledTags from a list to a set, if needed, before merging.
  if overrides.enabledTags ~= nil then
    overrides = deepcopy(overrides)
    overrides.enabledTags = toSet(overrides.enabledTags)
  end

  deepMerge(M._globalConfig, overrides)
  M._globalVersion = M._globalVersion + 1
end

-- Registers a tag name so that `log.debug(tagName, ...)` recognizes it as a
-- tag instead of treating it as a regular message parameter.
function M.registerTag(tagName)
  assert(type(tagName) == "string", "tag name must be a string")
  M._registeredTags[tagName] = true
end

function M.isTagRegistered(tagName)
  return M._registeredTags[tagName] == true
end

-- ===========================================================================
-- Logger class
-- ===========================================================================

local Logger = {}
Logger.__index = Logger

-- Creates a new, named logger instance. `name` is optional (nil = no name
-- prefix in the output, like the global default logger).
function M.new(name)
  local self = setmetatable({}, Logger)
  self.name = name
  self._overrides = {}      -- instance-specific config overrides
  self._overrideVersion = 0
  self._cacheGlobalVersion = -1
  self._cacheLocalVersion = -1
  self._effectiveConfig = nil
  return self
end

-- Merges overrides into this instance's own configuration (overrides the
-- global configuration only for this instance, see spec 3.1).
function Logger:configure(overrides)
  assert(type(overrides) == "table", "configure() expects a table")

  if overrides.enabledTags ~= nil then
    overrides = deepcopy(overrides)
    overrides.enabledTags = toSet(overrides.enabledTags)
  end

  deepMerge(self._overrides, overrides)
  self._overrideVersion = self._overrideVersion + 1
end

-- Returns the effective (merged) configuration of this instance. Cached,
-- and only recomputed if the global or local config has changed since the
-- last call (two integer comparisons on the hot path).
function Logger:_getConfig()
  if self._cacheGlobalVersion ~= M._globalVersion
      or self._cacheLocalVersion ~= self._overrideVersion then
    local effective = deepcopy(M._globalConfig)
    deepMerge(effective, self._overrides)
    self._effectiveConfig = effective
    self._cacheGlobalVersion = M._globalVersion
    self._cacheLocalVersion = self._overrideVersion
  end
  return self._effectiveConfig
end

-- ===========================================================================
-- Filtering (level + tag) -- MUST be cheap, runs before any formatting
-- ===========================================================================

-- Determines whether it's even worth formatting the message: true if AT
-- LEAST ONE enabled sink would accept this level. (A sink can be stricter
-- OR looser than the global minLevel, see spec 3.6 example:
-- file.minLevel=DEBUG while global minLevel=INFO.)
local function anySinkAccepts(cfg, level)
  if cfg.console.enabled then
    local consoleMin = cfg.console.minLevel or cfg.minLevel
    if level >= consoleMin then
      return true
    end
  end
  if cfg.file.enabled then
    local fileMin = cfg.file.minLevel or cfg.minLevel
    if level >= fileMin then
      return true
    end
  end
  return false
end

-- Tag filtering only applies to debug messages with a tag (spec 2.2).
local function tagAccepted(cfg, tag)
  if tag == nil then
    return true
  end
  local enabled = cfg.enabledTags
  if enabled == nil or enabled == "*" then
    return true
  end
  return enabled[tag] == true
end

-- ===========================================================================
-- Table pretty-printing (Step 4)
-- ===========================================================================
-- Produces a (flat) segment LIST for table values: brackets grey, values
-- colored depending on their data type (see cfg.prettyPrint). Detects
-- cycles AND multiple references (tables as keys, see spec 5.2), hard-stops
-- at cfg.maxTableDepth, and decides per table level, based on cfg.lineWidth,
-- between single-line and multi-line rendering.
--
-- SCOPE DECISION: active/seen are fresh per TOP-LEVEL argument (not shared
-- across multiple arguments of a single log call). Two different
-- arguments that happen to reference the same sub-table are therefore each
-- printed fully and independently. This is a deliberate simplification --
-- if the user wants cross-argument deduplication, active/seen would need
-- to be created one level higher (per log call instead of per argument).
-- Not requested so far.
--
-- LIMITATION (see NOTES.md): segments remain FLAT. A table value wrapped
-- by log.color.* (e.g. `log.color.red(someTable)`) would NOT be supported
-- -- log.color.* currently expects a string-convertible value, not a
-- segment list. Not part of this requirement, but documented as a boundary.

-- Checks whether `t` is a "dense" array table (keys 1..n without gaps).
local function isArrayLike(t)
  local n = 0
  for k in pairs(t) do
    n = n + 1
    if type(k) ~= "number" or k % 1 ~= 0 or k < 1 then
      return false, n
    end
  end
  for i = 1, n do
    if t[i] == nil then
      return false, n
    end
  end
  return true, n
end

-- Sum of the visible (style-free) character lengths of a segment list.
-- Important: NOT `#table.concat(...)`, since that would count escape codes
-- if segments are already styled -- here we only count `.text`.
local function plainLength(segments)
  local total = 0
  for _, seg in ipairs(segments) do
    total = total + #seg.text
  end
  return total
end

local function bracketSegment(cfg, text)
  local color = cfg.prettyPrint.bracketColor
  return newSegment(text, color and { fg = color } or nil)
end

local function keySegment(cfg, text)
  local color = cfg.prettyPrint.keyColor
  return newSegment(text, color and { fg = color } or nil)
end

-- Structural punctuation within a pretty-printed table: ", " between
-- entries, " = " between key and value, the trailing "," in multi-line
-- mode. Colored the same way brackets are (see bracketSegment() above),
-- via its own independently swappable/disableable config field.
local function sepSegment(cfg, text)
  local color = cfg.prettyPrint.separatorColor
  return newSegment(text, color and { fg = color } or nil)
end

-- Turns a scalar value (not a table) into a type-colored segment. Strings
-- are quoted/escaped (`%q`), everything else via `tostring()`.
local function scalarSegmentColored(v, cfg)
  local t = type(v)
  local text
  if t == "string" then
    text = string.format("%q", v)
  else
    text = tostring(v)
  end
  local color = cfg.prettyPrint.types[t]
  return newSegment(text, color and { fg = color } or nil)
end

local prettyPrintTable -- forward-declared (mutually recursive with valueToSegments)

-- Returns the segment list for an arbitrary value (table or scalar) at a
-- given point in the pretty-print tree.
local function valueToSegments(v, cfg, active, seen, path, depth)
  if type(v) == "table" then
    local mt = getmetatable(v)
    if mt and mt.__tostring then
      return { newSegment(tostring(v), nil) }
    end
    return prettyPrintTable(v, cfg, active, seen, path, depth)
  end
  return { scalarSegmentColored(v, cfg) }
end

-- Core function: builds the segment list for a table. `path` is the
-- root-relative path used for cycle/reference markers (e.g. "root.items[3]").
prettyPrintTable = function(t, cfg, active, seen, path, depth)
  if active[t] then
    return { newSegment("<circular: " .. active[t] .. ">", { fg = cfg.prettyPrint.bracketColor }) }
  end
  if seen[t] then
    return { newSegment("<ref: " .. seen[t] .. ">", { fg = cfg.prettyPrint.bracketColor }) }
  end
  if depth > cfg.maxTableDepth then
    return { newSegment("<max depth>", { fg = cfg.prettyPrint.bracketColor }) }
  end

  local mt = getmetatable(t)
  if mt and mt.__tostring then
    return { newSegment(tostring(t), nil) }
  end

  active[t] = path
  seen[t] = path

  local arrayLike, count = isArrayLike(t)
  local entries = {} -- list of { key = string|nil, value = segmentList }

  if arrayLike then
    local childPath
    for i = 1, count do
      childPath = path .. "[" .. i .. "]"
      entries[#entries + 1] = { key = nil, value = valueToSegments(t[i], cfg, active, seen, childPath, depth + 1) }
    end
  else
    local keys = {}
    for k in pairs(t) do
      keys[#keys + 1] = k
    end
    -- Deterministic order (Lua's pairs() is unspecified) -- important for
    -- reproducible logs/tests.
    table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
    local keyText, childPath
    for _, k in ipairs(keys) do
      keyText = (type(k) == "string") and k or ("[" .. tostring(k) .. "]")
      childPath = path .. "." .. tostring(k)
      entries[#entries + 1] = { key = keyText, value = valueToSegments(t[k], cfg, active, seen, childPath, depth + 1) }
    end
  end

  active[t] = nil -- IMPORTANT: leaving the branch, otherwise false cycle detection for siblings

  local openText, closeText = "{", "}"
  if arrayLike then
    openText, closeText = "[", "]"
  end

  -- Build the single-line ("compact") variant first and check its length.
  local compact = {}
  compact[#compact + 1] = bracketSegment(cfg, openText)
  for i, entry in ipairs(entries) do
    if i > 1 then
      compact[#compact + 1] = sepSegment(cfg, ", ")
    end
    if entry.key then
      compact[#compact + 1] = keySegment(cfg, entry.key)
      compact[#compact + 1] = sepSegment(cfg, " = ")
    end
    for _, seg in ipairs(entry.value) do
      compact[#compact + 1] = seg
    end
  end
  compact[#compact + 1] = bracketSegment(cfg, closeText)

  local availableWidth = cfg.lineWidth - (depth * 2)
  if #entries == 0 or plainLength(compact) <= availableWidth then
    return compact
  end

  -- Multi-line variant with indentation.
  local indent = string.rep("  ", depth)
  local closeIndent = string.rep("  ", depth - 1)
  local multi = {}
  multi[#multi + 1] = bracketSegment(cfg, openText)
  multi[#multi + 1] = newSegment("\n", nil)
  for i, entry in ipairs(entries) do
    multi[#multi + 1] = newSegment(indent, nil)
    if entry.key then
      multi[#multi + 1] = keySegment(cfg, entry.key)
      multi[#multi + 1] = sepSegment(cfg, " = ")
    end
    for _, seg in ipairs(entry.value) do
      multi[#multi + 1] = seg
    end
    if i < #entries then
      multi[#multi + 1] = sepSegment(cfg, ",")
    end
    multi[#multi + 1] = newSegment("\n", nil)
  end
  multi[#multi + 1] = newSegment(closeIndent, nil)
  multi[#multi + 1] = bracketSegment(cfg, closeText)
  return multi
end

-- ===========================================================================
-- Tabular view for log.table(rows, columns)
-- ===========================================================================
-- Renders `rows` (an array of tables) as an aligned, column-based grid
-- instead of nested {}/[] pretty-print -- see M.table()'s doc comment
-- above for the rationale and the "no recursive pretty-print in a cell"
-- limitation. Always starts on its own line below the log prefix
-- (deliberate user choice, for readability -- unlike normal pretty-printed
-- tables, which can start inline).
--
-- Column width = max(header length, every cell's plain-text length in
-- that column) -- computed from `.text` only (never `.text` +
-- surrounding escape codes), same principle as plainLength() above.
-- Cells are left-padded... no, RIGHT-padded with plain spaces to that
-- width (left-aligned columns; there's no numeric right-alignment --
-- not requested, would need a per-column type guess to do well).
--
-- Colors: header text uses `cfg.prettyPrint.keyColor` (columns are
-- conceptually "keys" being displayed, same as table pretty-print's
-- keys), cell values use the normal type-based colors via
-- scalarSegmentColored() (also handles the "missing property" case: a
-- missing key means `row[col] == nil`, and scalarSegmentColored(nil, cfg)
-- already renders that as the literal word "nil" in `types["nil"]`'s
-- color -- exactly the behavior requested, no special-casing needed
-- here). Structural punctuation (` | ` separators, the `-+-` divider
-- line) reuses `cfg.prettyPrint.separatorColor` rather than introducing a
-- third/fourth color knob just for this feature.
local function tableViewSegments(rows, columns, cfg)
  local rowCount = #rows

  local headerTexts = {}
  for i, col in ipairs(columns) do
    headerTexts[i] = tostring(col)
  end

  -- Precompute every cell's segment (for color+text) up front, since we
  -- need every cell's plain text length before we can decide column
  -- widths and start emitting any actual row.
  local cellSegs = {}
  for ri = 1, rowCount do
    local row = rows[ri]
    local rowSegs = {}
    for ci, col in ipairs(columns) do
      local value = (type(row) == "table") and row[col] or nil
      rowSegs[ci] = scalarSegmentColored(value, cfg)
    end
    cellSegs[ri] = rowSegs
  end

  local colWidth = {}
  for ci, header in ipairs(headerTexts) do
    local width = #header
    for ri = 1, rowCount do
      local len = #cellSegs[ri][ci].text
      if len > width then
        width = len
      end
    end
    colWidth[ci] = width
  end

  local segments = {}
  segments[#segments + 1] = newSegment("\n", nil)

  -- Header row.
  for ci, header in ipairs(headerTexts) do
    if ci > 1 then
      segments[#segments + 1] = sepSegment(cfg, " | ")
    end
    segments[#segments + 1] = keySegment(cfg, header)
    local pad = colWidth[ci] - #header
    if pad > 0 then
      segments[#segments + 1] = newSegment(string.rep(" ", pad), nil)
    end
  end
  segments[#segments + 1] = newSegment("\n", nil)

  -- Divider row (single segment for the whole line -- no per-cell
  -- coloring granularity needed for a run of dashes).
  local dividerParts = {}
  for ci, width in ipairs(colWidth) do
    dividerParts[ci] = string.rep("-", width)
  end
  segments[#segments + 1] = sepSegment(cfg, table.concat(dividerParts, "-+-"))

  -- Data rows.
  for ri = 1, rowCount do
    segments[#segments + 1] = newSegment("\n", nil)
    for ci = 1, #columns do
      if ci > 1 then
        segments[#segments + 1] = sepSegment(cfg, " | ")
      end
      local seg = cellSegs[ri][ci]
      segments[#segments + 1] = seg
      local pad = colWidth[ci] - #seg.text
      if pad > 0 then
        segments[#segments + 1] = newSegment(string.rep(" ", pad), nil)
      end
    end
  end

  return segments
end


-- Formatting
-- ===========================================================================

-- Turns a single value into either a plain string (scalars, tables with
-- __tostring) or a segment LIST (pretty-printed tables, see above). The
-- return type is distinguished by the caller (buildArgSegments) via
-- `type(result) == "string"` vs. a list. `active`/`seen` are optional; if
-- omitted, fresh tables are used (no cross-argument cycle/reference
-- sharing -- see buildArgSegments() for the cross-argument-sharing case).
-- `path` defaults to "root" (used when called standalone, e.g. from
-- tests); buildArgSegments() passes a per-argument path ("arg1", "arg2", ...).
local function formatValue(v, cfg, active, seen, path)
  if type(v) == "table" then
    local mt = getmetatable(v)
    if mt and mt.__tostring then
      return tostring(v)
    end
    return prettyPrintTable(v, cfg, active or {}, seen or {}, path or "root", 1)
  end
  return tostring(v)
end

-- Like formatValue(), but ALWAYS returns a segment list (never a plain
-- string), used to resolve pending log.color.*-wrapped table values (see
-- newPendingSegment()) where the caller needs a uniform list to apply the
-- outer style to via mergeOuterStyle().
local function formatValueToSegments(v, cfg, active, seen, path)
  if type(v) == "table" then
    local mt = getmetatable(v)
    if mt and mt.__tostring then
      return { newSegment(tostring(v), nil) }
    end
    return prettyPrintTable(v, cfg, active or {}, seen or {}, path, 1)
  end
  return { newSegment(tostring(v), nil) }
end

-- Applies an "outer" style (from a pending log.color.* wrapper) onto a
-- single leaf segment produced by pretty-printing: the leaf's OWN style
-- wins for any attribute it already sets (e.g. a value's type color, or a
-- bracket's grey), while the outer style fills in everything the leaf
-- left unset (e.g. plain separators/commas get the outer color, and
-- boolean attributes like `bold` apply on top of an existing fg color
-- since they don't conflict). This is what allows
-- `log.color.bold(log.color.red(someTable))` to add bold everywhere while
-- individual values keep their own type colors, and lets an outer fg
-- color "tint" the otherwise-plain structural parts of the table.
local function mergeOuterStyle(outerStyle, seg)
  local merged = {}
  for k, v in pairs(outerStyle) do
    merged[k] = v
  end
  for k, v in pairs(seg.style) do
    merged[k] = v
  end
  return newSegment(seg.text, merged)
end

-- Builds the segment list for the arguments (from startIdx). Values that
-- are already RESOLVED segments (created via log.color.* on a scalar or
-- on already-resolved text) are taken over directly. PENDING segments
-- (log.color.* wrapped around a raw table, see newPendingSegment()) are
-- resolved here via formatValueToSegments() + mergeOuterStyle(), since
-- only here is `cfg` available for pretty-printing. Values whose
-- formatValue() returns a segment LIST (plain, non-color-wrapped
-- pretty-printed tables) are spliced in as-is. Everything else is
-- inserted as an unstyled text segment. An unstyled separator segment is
-- inserted between arguments.
--
-- CROSS-ARGUMENT CYCLE/REFERENCE TRACKING: `active`/`seen` are created
-- ONCE per log call (not per argument) and shared across all of this
-- call's plain (non-color-wrapped) table arguments, so two arguments that
-- reference the same sub-table are deduplicated (`<ref: ...>`) instead of
-- each being printed in full. Each top-level argument gets its own path
-- prefix ("arg1", "arg2", ...) for unambiguous reference labels. NOTE:
-- pending (color-wrapped) table arguments intentionally use their OWN
-- fresh active/seen scope (see the `formatValueToSegments` call below) --
-- they are resolved independently of the plain-argument dedup pool, to
-- keep the pending-resolution path simple. Not expected to matter in
-- practice (rare to mix a color-wrapped and a plain reference to the same
-- table in one call), but documented here in case it ever causes
-- confusion.
local function buildArgSegments(cfg, packed, startIdx)
  local segments = {}
  local active, seen = {}, {} -- shared across this call's plain table arguments
  for i = startIdx, packed.n do
    if i > startIdx then
      segments[#segments + 1] = newSegment(cfg.separator, nil)
    end
    local v = packed[i]
    local argPath = "arg" .. (i - startIdx + 1)
    if isSegment(v) then
      if v.pending then
        local subSegments = formatValueToSegments(v.pendingValue, cfg, {}, {}, argPath)
        for _, sub in ipairs(subSegments) do
          segments[#segments + 1] = mergeOuterStyle(v.style, sub)
        end
      elseif v.tableView then
        local subSegments = tableViewSegments(v.rows, v.columns, cfg)
        for _, sub in ipairs(subSegments) do
          segments[#segments + 1] = sub
        end
      else
        segments[#segments + 1] = v
      end
    else
      local formatted = formatValue(v, cfg, active, seen, argPath)
      if type(formatted) == "string" then
        segments[#segments + 1] = newSegment(formatted, nil)
      else
        for _, seg in ipairs(formatted) do
          segments[#segments + 1] = seg
        end
      end
    end
  end
  return segments
end

-- ===========================================================================
-- Caller info (Step 6, via the `debug` library)
-- ===========================================================================
-- Guard is mandatory: `debug` can be missing/restricted in the FIN sandbox
-- (see spec section 7). If unavailable, caller info is silently omitted
-- rather than erroring.
--
-- STACK-DEPTH NOTE: this function is called directly from within
-- Logger:_dispatch()/_dispatchFormatted() (not through another wrapper),
-- and relies on Lua's guaranteed proper tail calls: the module-level
-- forwarding functions (`M.info = function(...) return
-- defaultLogger.info(defaultLogger, ...) end`) use `return f(...)`, so
-- their own stack frame is elided by the Lua runtime. This makes the call
-- depth from here identical whether the user called `log.info(...)`
-- (module-level) or `someInstance:info(...)` (direct instance call) --
-- both cases end up exactly 4 levels up from this function's own frame:
-- 1 = getCallerInfo (this function), 2 = _dispatch/_dispatchFormatted,
-- 3 = Logger:info/debug/warning/error/fatal (or the *f closure),
-- 4 = the actual user call site. Verified empirically in test.lua.
local function getCallerInfo()
  if not (debug and debug.getinfo) then
    return nil
  end
  local info = debug.getinfo(4, "Sl")
  if not info then
    return nil
  end
  return { source = info.short_src or info.source or "?", line = info.currentline }
end

-- Builds the full segment list including the level/name/tag/caller-info
-- prefix. `messageSegments` is either the result of buildArgSegments(), or,
-- for the *f variants, a single already-finished text segment list.
-- `callerInfo` is either nil or the result of getCallerInfo(). If
-- `cfg.colorizeLevelPrefix` is enabled, the `[LEVEL]` segment is colored
-- per `cfg.levelColors[level]` (swappable table, same pattern as
-- `cfg.prettyPrint` -- see makeDefaultConfig()).
local function buildLineSegments(cfg, loggerName, level, tag, callerInfo, messageSegments)
  local segments = {}
  local levelColor = cfg.colorizeLevelPrefix and cfg.levelColors[level]
  segments[#segments + 1] = newSegment("[" .. LEVEL_NAMES[level] .. "]", levelColor and { fg = levelColor } or nil)
  if loggerName then
    segments[#segments + 1] = newSegment(" [" .. loggerName .. "]", nil)
  end
  if tag then
    segments[#segments + 1] = newSegment(" [" .. tag .. "]", nil)
  end
  if callerInfo then
    segments[#segments + 1] = newSegment(" " .. callerInfo.source .. ":" .. callerInfo.line .. ":", nil)
  end
  segments[#segments + 1] = newSegment(" ", nil)
  for _, seg in ipairs(messageSegments) do
    segments[#segments + 1] = seg
  end
  return segments
end




-- Sink renderer: plain text concatenation, ignores styles entirely. Used
-- for the file sink (should not contain raw escape codes) and for the
-- console sink if `console.colors = false` is configured.
local function renderPlain(segments)
  local parts = {}
  for _, seg in ipairs(segments) do
    parts[#parts + 1] = seg.text
  end
  return table.concat(parts)
end

-- Sink renderer: inserts VT100/SGR codes. Since segments are flat
-- (siblings) as of Step 3, "style on, text, reset" per segment is
-- sufficient -- see the comment at the start of the segment architecture
-- section regarding the nesting limitation.
local function renderAnsi(segments)
  local parts = {}
  for _, seg in ipairs(segments) do
    if seg.style and next(seg.style) then
      local ansi = styleToAnsi(seg.style)
      if ansi ~= "" then
        parts[#parts + 1] = ansi
        parts[#parts + 1] = seg.text
        parts[#parts + 1] = SGR_RESET
      else
        parts[#parts + 1] = seg.text
      end
    else
      parts[#parts + 1] = seg.text
    end
  end
  return table.concat(parts)
end

-- ===========================================================================
-- File sink (Step 5): buffering, flush strategy, crash safety
-- ===========================================================================
-- DESIGN DECISION re: Eris persistence (see spec 6.4 / NOTES.md): the file
-- handle is NEVER held open across log calls. Each flush() opens the file,
-- writes the buffered lines, and closes it again immediately. This means
-- there is never a live file handle sitting in module state that could be
-- caught by an Eris persist/unpersist cycle -- the whole "__persist must
-- rebuild the sink without a stale handle" problem discussed earlier
-- simply does not arise, because no handle ever outlives a single flush()
-- call. The buffer itself (a plain list of pending strings + a couple of
-- numbers) is trivially persist-safe on its own.
--
-- Sinks are keyed by file path (not by logger instance), so multiple
-- logger instances writing to the same file share one buffer instead of
-- fighting over independent buffers for the same physical file.

M._fileSinks = {} -- path -> { path, buffer = {...}, count = n, lastFlushTime = t }

-- Returns the current time, or 0 if the environment doesn't expose a
-- usable clock (some sandboxed Lua environments restrict/omit the os
-- library).
local function nowOrZero()
  if os and os.time then
    return os.time()
  end
  return 0
end

local function getFileSink(cfg)
  local path = cfg.file.path
  if not path then
    return nil
  end
  local sink = M._fileSinks[path]
  if not sink then
    sink = { path = path, buffer = {}, count = 0, lastFlushTime = nowOrZero(), warnedOverflow = false }
    M._fileSinks[path] = sink
  end
  return sink
end

-- Writes all buffered lines to disk and clears the buffer. Safe to call
-- even if the buffer is empty (no-op) or if the file can't be opened (the
-- buffer is kept for a later retry rather than silently dropping data).
local function flushFileSink(sink)
  if #sink.buffer == 0 then
    return
  end
  local fh = io.open(sink.path, "a")
  if not fh then
    -- Can't open right now (e.g. disk/mount temporarily unavailable) --
    -- keep the buffer around and try again on the next append/flush
    -- instead of dropping log data.
    return
  end
  fh:write(table.concat(sink.buffer, "\n"), "\n")
  fh:close()
  sink.buffer = {}
  sink.count = 0
  sink.lastFlushTime = nowOrZero()
  sink.warnedOverflow = false -- allow a fresh warning if overflow happens again later
end

-- Group D, item 6: bounds the buffer so a persistently failing io.open()
-- (e.g. disk full, mount gone) can't grow the buffer unboundedly. Drops
-- the OLDEST entries once `cfg.file.maxBufferedEntries` is exceeded and
-- emits a single warning per overflow episode (not per dropped entry, to
-- avoid making the situation worse by spamming the console). Set
-- `maxBufferedEntries` to `false`/`0`/`nil` to disable the limit entirely.
local function enforceBufferLimit(cfg, sink)
  local limit = cfg.file.maxBufferedEntries
  if not limit or limit <= 0 then
    return
  end
  if #sink.buffer <= limit then
    return
  end
  local dropped = 0
  while #sink.buffer > limit do
    table.remove(sink.buffer, 1)
    dropped = dropped + 1
  end
  sink.count = #sink.buffer
  if not sink.warnedOverflow and cfg.console.enabled then
    cfg.console.output(LEVEL.WARNING, "[WARNING] file sink buffer overflow for '" .. sink.path ..
      "': dropped " .. dropped .. " oldest entr" .. (dropped == 1 and "y" or "ies") ..
      " (limit=" .. limit .. ")")
  end
  sink.warnedOverflow = true
end

-- Appends a rendered line to the sink's buffer and flushes according to
-- the configured strategy (see spec 6.2): immediately for `flushOnLevel`
-- and above, otherwise once `flushThresholdEntries`/`flushThresholdSeconds`
-- is reached. The line is appended to the buffer BEFORE the flush check,
-- so the immediate-flush case still includes the entry that triggered it.
local function appendToFileSink(cfg, level, line)
  local sink = getFileSink(cfg)
  if not sink then
    return
  end

  sink.buffer[#sink.buffer + 1] = line
  sink.count = sink.count + 1
  enforceBufferLimit(cfg, sink)

  local flushOnLevel = cfg.file.flushOnLevel or LEVEL.ERROR
  local thresholdEntries = cfg.file.flushThresholdEntries or 20
  local thresholdSeconds = cfg.file.flushThresholdSeconds or 5

  if level >= flushOnLevel
      or sink.count >= thresholdEntries
      or (nowOrZero() - sink.lastFlushTime) >= thresholdSeconds then
    flushFileSink(sink)
  end
end

-- Flushes a specific file sink by path, or all registered file sinks if
-- no path is given. Exposed for manual use and for `M.protectedCall()`.
function M.flush(path)
  if path then
    local sink = M._fileSinks[path]
    if sink then
      flushFileSink(sink)
    end
    return
  end
  for _, sink in pairs(M._fileSinks) do
    flushFileSink(sink)
  end
end

-- xpcall wrapper (spec 3.5): runs `fn(...)`, and on an unhandled error
-- logs it as fatal, flushes all file sinks (so the error and everything
-- before it survives on disk even if the host program terminates right
-- after), and then re-raises the original error so normal error handling
-- upstream still applies (this function does not swallow errors).
function M.protectedCall(fn, ...)
  local packed = table.pack(xpcall(fn, function(err)
    M.fatal(tostring(err))
    M.flush()
    return err
  end, ...))
  local ok = packed[1]
  if not ok then
    error(packed[2], 0)
  end
  return table.unpack(packed, 2, packed.n)
end

-- ===========================================================================
-- Central dispatch (shared by all level functions)
-- ===========================================================================

-- The shared work behind BOTH the normal and the *f call families: cheap
-- pre-formatting filters, caller-info acquisition, and console/file sink
-- dispatch. The two families differ ONLY in how their message segments are
-- built (see the two dispatch functions below), so everything else is shared
-- here -- one implementation instead of two parallel copies.
local function _emitLine(cfg, loggerName, level, tag, callerInfo, lineSegments)
  if cfg.console.enabled then
    local consoleMin = cfg.console.minLevel or cfg.minLevel
    if level >= consoleMin then
      local text = cfg.console.colors and renderAnsi(lineSegments) or renderPlain(lineSegments)
      cfg.console.output(level, text)
    end
  end

  if cfg.file.enabled then
    local fileMin = cfg.file.minLevel or cfg.minLevel
    if level >= fileMin then
      appendToFileSink(cfg, level, renderPlain(lineSegments)) -- file: never colored
    end
  end
end

function Logger:_dispatch(level, tag, packed, startIdx)
  local cfg = self:_getConfig()

  if not tagAccepted(cfg, tag) then
    return
  end
  if not anySinkAccepts(cfg, level) then
    return
  end

  local callerInfo = cfg.includeCallerInfo and getCallerInfo() or nil
  local lineSegments = buildLineSegments(cfg, self.name, level, tag, callerInfo,
    buildArgSegments(cfg, packed, startIdx))
  _emitLine(cfg, self.name, level, tag, callerInfo, lineSegments)
end

-- Analogous to _dispatch, but for the *f variants: message is already
-- fully formatted (string.format), no separator join, no segment
-- composition across multiple arguments (see NOTES.md: *f variants
-- currently do not support log.color.* segments in their format arguments).
-- `tag` is optional (only ever non-nil for `debugf`, see makeDebugfLogger()
-- below -- other *f variants always pass nil) and is filtered the same way
-- as for `debug()` (see tagAccepted()).
function Logger:_dispatchFormatted(level, tag, message)
  local cfg = self:_getConfig()

  if not tagAccepted(cfg, tag) then
    return
  end
  if not anySinkAccepts(cfg, level) then
    return
  end

  local callerInfo = cfg.includeCallerInfo and getCallerInfo() or nil
  local messageSegments = { newSegment(message, nil) }
  local lineSegments = buildLineSegments(cfg, self.name, level, tag, callerInfo, messageSegments)
  _emitLine(cfg, self.name, level, tag, callerInfo, lineSegments)
end

-- ===========================================================================
-- Public level functions (instance methods)
-- ===========================================================================

-- debug() is the only level with an optional tag as its first parameter
-- (see spec 2.3: only registered tag names are recognized as tags).
function Logger:debug(...)
  local packed = table.pack(...)
  local tag = nil
  local startIdx = 1

  if packed.n >= 1 and type(packed[1]) == "string" and M.isTagRegistered(packed[1]) then
    tag = packed[1]
    startIdx = 2
  end

  self:_dispatch(LEVEL.DEBUG, tag, packed, startIdx)
end

function Logger:info(...)
  self:_dispatch(LEVEL.INFO, nil, table.pack(...), 1)
end

function Logger:warning(...)
  self:_dispatch(LEVEL.WARNING, nil, table.pack(...), 1)
end

function Logger:error(...)
  self:_dispatch(LEVEL.ERROR, nil, table.pack(...), 1)
end

function Logger:fatal(...)
  self:_dispatch(LEVEL.FATAL, nil, table.pack(...), 1)
end

-- ===========================================================================
-- Printf variants (*f) -- see spec 3.3 for the reasoning behind separating
-- these from automatic parameter concatenation
-- ===========================================================================

-- Extracts a plain (unstyled) string from a value for use as a
-- string.format() argument. Segments created via log.color.* are
-- unwrapped to their plain text; pending (color-wrapped table) segments
-- are resolved via formatValueToSegments() and their leaf texts
-- concatenated. Everything else is passed through unchanged (so
-- string.format's own %d/%s/etc. handling still applies normally).
--
-- LIMITATION (deliberate, documented): this only prevents *f arguments
-- from stringifying into the useless raw `table: 0x...` (segments are
-- Lua tables under the hood). It does NOT preserve color/style in the
-- final formatted string -- string.format always produces one flat,
-- unstyled string, and there is no reliable way to know where a given
-- argument's substituted text ends up in the result (format specifiers
-- like width/padding, or an argument used more than once, make positional
-- tracking unreliable in the general case). True inline coloring within
-- *f output is therefore intentionally NOT supported.
local function stripSegmentForFormat(v, cfg)
  if not isSegment(v) then
    return v
  end
  if v.tableView then
    local subSegments = tableViewSegments(v.rows, v.columns, cfg)
    local parts = {}
    for _, seg in ipairs(subSegments) do
      parts[#parts + 1] = seg.text
    end
    return table.concat(parts)
  end
  if not v.pending then
    return v.text
  end
  local subSegments = formatValueToSegments(v.pendingValue, cfg, {}, {}, "arg")
  local parts = {}
  for _, seg in ipairs(subSegments) do
    parts[#parts + 1] = seg.text
  end
  return table.concat(parts)
end

-- Shared implementation for all *f variants. `supportsTag` enables the
-- same tag-detection behavior as Logger:debug() (see spec 2.3): if the
-- first argument is a string AND a registered tag, it's consumed as the
-- tag and the actual format string is the next argument. Only `debugf`
-- enables this (see the Logger.debugf/infof/... assignments below) --
-- this was a deliberate, user-requested EXTENSION beyond the original
-- spec (which only specifies tags for `debug()`), not an oversight.
--
-- STACK-DEPTH NOTE (see getCallerInfo() above -- READ THAT COMMENT FIRST):
-- this function is called from the closure returned by
-- makeFormattedLogger() via `return dispatchFormattedCall(...)`, i.e. as a
-- PROPER TAIL CALL. This is deliberate and required: it makes the
-- closure's own stack frame get eliminated by Lua's runtime, so
-- dispatchFormattedCall() ends up sitting at exactly the stack depth the
-- closure used to occupy before this helper existed. Do NOT change that
-- call to a plain (non-tail) call without re-verifying the caller-info
-- line numbers empirically (see test.lua Test 24 pattern) -- doing so
-- would silently shift getCallerInfo()'s hardcoded level by one for
-- every *f variant.
local function dispatchFormattedCall(self, level, supportsTag, packed)
  local cfg = self:_getConfig()

  local tag = nil
  local fmtIdx = 1
  if supportsTag and packed.n >= 1 and type(packed[1]) == "string" and M.isTagRegistered(packed[1]) then
    tag = packed[1]
    fmtIdx = 2
  end

  if not tagAccepted(cfg, tag) then
    return
  end
  if not anySinkAccepts(cfg, level) then
    return
  end

  local fmt = packed[fmtIdx]
  local stripped = {}
  for i = fmtIdx + 1, packed.n do
    stripped[#stripped + 1] = stripSegmentForFormat(packed[i], cfg)
  end
  local message = string.format(fmt, table.unpack(stripped, 1, #stripped))
  self:_dispatchFormatted(level, tag, message)
end

local function makeFormattedLogger(level, supportsTag)
  return function(self, ...)
    return dispatchFormattedCall(self, level, supportsTag or false, table.pack(...))
  end
end

Logger.debugf = makeFormattedLogger(LEVEL.DEBUG, true) -- tag support: user-requested extension, see comment above
Logger.infof = makeFormattedLogger(LEVEL.INFO, false)
Logger.warningf = makeFormattedLogger(LEVEL.WARNING, false)
Logger.errorf = makeFormattedLogger(LEVEL.ERROR, false)
Logger.fatalf = makeFormattedLogger(LEVEL.FATAL, false)

-- ===========================================================================
-- Global default logger + module-level forwarding
-- ===========================================================================

local defaultLogger = M.new(nil)
M._default = defaultLogger

-- Allows both `log.info(...)` (global default logger) and
-- `local myLog = log.new("foo"); myLog.info(...)`.
for _, fnName in ipairs({
  "debug", "info", "warning", "error", "fatal",
  "debugf", "infof", "warningf", "errorf", "fatalf",
}) do
  M[fnName] = function(...)
    return defaultLogger[fnName](defaultLogger, ...)
  end
end

return M
