--[[
  tests/stdlib_interop_spec.lua
  Version: 1 -- see VERSIONS.md (repo root) before editing this file.

  Covers interop between reactive() proxies and Lua 5.4's standard
  library -- specifically the `table.*` functions, which is where
  Lephro raised a concrete concern: does table.sort() (and friends),
  which mutates its argument table IN PLACE via internal reads/writes
  rather than returning a new table, actually go through our
  __index/__newindex metamethods, or does it bypass them somehow?

  Short answer, verified empirically here: Lua's table library has
  respected __index/__newindex for table.insert/remove/sort/concat/
  unpack/move since Lua 5.2/5.3 (this is documented upstream, not
  reactive.lua-specific behavior) -- so all of these already work
  correctly, reactively, through a reactive() proxy with NO source
  changes needed in reactive.lua itself. This file formalizes that as
  real chai specs rather than leaving it as an informal probe, and
  separately documents+tests the two genuine points of concern found
  along the way:

  1. table.sort() (and any function doing many small writes) fires ONE
     trigger per internal write if not wrapped in a batch -- correct,
     but potentially a lot of redundant effect re-runs on a large
     array. effect.lua's existing startBatch()/endBatch() already
     coalesces this; nothing new was built, this just demonstrates and
     documents using it for this specific case. See "batching a
     table.sort() call" below.
  2. rawset()/rawget() on the PROXY table itself doesn't just skip
     tracking -- it causes actual data divergence between the proxy
     and its raw backing table, because the (normally empty) proxy
     table gets a real own-key written directly into it, which
     __index then finds BEFORE ever falling through to the raw table.
     This was already noted as a "known limitation" in ARCHITECTURE.md
     but not demonstrated -- see "rawset/rawget bypass the proxy
     entirely" below for why this isn't fixable (rawset/rawget exist
     specifically to skip all metamethods; there's no way to intercept
     them from Lua code) and shouldn't be attempted.

  Not covered here (deliberately, see the accompanying discussion):
  string.*, os.*, io.* -- none of these operate on arbitrary Lua
  tables in a way that could bypass reactive.lua's proxy mechanism in
  the first place (string.* takes strings, not tables; os.time() only
  ever READS from a plain table argument, never mutates one). No
  interop concern to test.

  Returns a function that registers its describe()/it() blocks -- run
  via tests/run_all.lua.
]]

return function()
  local reactive_module = require("reactive.reactive")
  local effect = require("reactive.effect")

  -- Small helper: wraps `t` in an effect that reads it via ipairs()
  -- (the natural way to observe an array's current contents) and
  -- returns two accessors -- how many times the effect has run, and
  -- its most recent snapshot as a plain array.
  local function watchArrayViaIpairs(t)
    local runs = 0
    local snapshot = {}
    effect.effect(function()
      runs = runs + 1
      snapshot = {}
      for i, v in ipairs(t) do
        snapshot[i] = v
      end
    end)
    return function() return runs end, function() return snapshot end
  end

  describe("table.* interop: table.insert()", function()
    it("appends correctly to a reactive() array (return-value-less, in-place mutation)", function()
      local t = reactive_module.reactive({ 1, 2, 3 })
      table.insert(t, 4)
      expect(t[4]).to.equal(4)
      expect(#t).to.equal(4)
    end)

    it("inserts at a given position correctly, shifting later elements", function()
      local t = reactive_module.reactive({ 1, 2, 3 })
      table.insert(t, 2, 99)
      expect(t[1]).to.equal(1)
      expect(t[2]).to.equal(99)
      expect(t[3]).to.equal(2)
      expect(t[4]).to.equal(3)
    end)

    it("triggers an ipairs()-reading effect on append", function()
      local t = reactive_module.reactive({ 1, 2, 3 })
      local getRuns, getSnapshot = watchArrayViaIpairs(t)
      expect(getRuns()).to.equal(1)
      table.insert(t, 4)
      expect(getRuns() > 1).to.equal(true)
      local snap = getSnapshot()
      expect(snap[4]).to.equal(4)
    end)
  end)

  describe("table.* interop: table.remove()", function()
    it("removes the last element correctly by default", function()
      local t = reactive_module.reactive({ 1, 2, 3 })
      local removed = table.remove(t)
      expect(removed).to.equal(3)
      expect(#t).to.equal(2)
    end)

    it("removes an element at a given position, shifting later elements", function()
      local t = reactive_module.reactive({ 1, 2, 3 })
      local removed = table.remove(t, 1)
      expect(removed).to.equal(1)
      expect(t[1]).to.equal(2)
      expect(t[2]).to.equal(3)
    end)

    it("triggers an ipairs()-reading effect on removal", function()
      local t = reactive_module.reactive({ 1, 2, 3 })
      local getRuns, getSnapshot = watchArrayViaIpairs(t)
      expect(getRuns()).to.equal(1)
      table.remove(t)
      expect(getRuns() > 1).to.equal(true)
      local snap = getSnapshot()
      expect(#snap).to.equal(2)
    end)
  end)

  describe("table.* interop: table.sort()", function()
    it("sorts a reactive() array in place using the default comparator", function()
      local t = reactive_module.reactive({ 3, 1, 4, 1, 5, 9, 2, 6 })
      table.sort(t)
      local parts = {}
      for i, v in ipairs(t) do parts[i] = v end
      expect(table.concat(parts, ",")).to.equal("1,1,2,3,4,5,6,9")
    end)

    it("sorts using a custom comparator", function()
      local t = reactive_module.reactive({ 3, 1, 2 })
      table.sort(t, function(a, b) return a > b end)
      expect(t[1]).to.equal(3)
      expect(t[2]).to.equal(2)
      expect(t[3]).to.equal(1)
    end)

    it("triggers an ipairs()-reading effect (at least once) after sort()", function()
      local t = reactive_module.reactive({ 3, 1, 2 })
      local getRuns, getSnapshot = watchArrayViaIpairs(t)
      expect(getRuns()).to.equal(1)
      table.sort(t)
      expect(getRuns() > 1).to.equal(true)
      -- Whatever the intermediate run count was, the FINAL observed
      -- snapshot must reflect the fully-sorted end state -- this is
      -- the actual correctness guarantee; the exact number of
      -- intermediate re-runs is an implementation detail of Lua's sort
      -- algorithm, not a contract this project makes.
      local snap = getSnapshot()
      expect(snap[1]).to.equal(1)
      expect(snap[2]).to.equal(2)
      expect(snap[3]).to.equal(3)
    end)

    it("fires MANY redundant re-runs on a larger array when NOT wrapped in a batch", function()
      -- Documents the actual cost of the naive approach -- see the
      -- next test for the fix. This is not a bug: every intermediate
      -- write during sort() is individually correct and individually
      -- triggers, exactly as any other write would. It's just usually
      -- more triggers than the caller wants for a single logical
      -- operation.
      local raw = {}
      for i = 1, 50 do raw[i] = 51 - i end -- reverse order: near-worst-case swap count
      local t = reactive_module.reactive(raw)
      local getRuns = watchArrayViaIpairs(t)
      expect(getRuns()).to.equal(1)

      table.sort(t)

      -- Not asserting an exact number (that's an implementation detail
      -- of Lua's sort algorithm) -- just that it's clearly more than a
      -- handful, to make the cost concrete and regression-detectable
      -- if it ever became suspiciously small (which would suggest
      -- triggering silently broke) or unbounded (which would suggest
      -- something is re-triggering pathologically).
      local runs = getRuns()
      expect(runs > 10).to.equal(true)
      expect(runs < 1000).to.equal(true)
    end)

    it("batching a table.sort() call collapses it to a single re-run", function()
      -- The fix for the previous test's cost: effect.lua's existing
      -- startBatch()/endBatch() already coalesces this -- nothing new
      -- was built for table.* interop specifically. Recommended
      -- pattern for any multi-write stdlib call (sort, or a large
      -- insert/remove loop) on a reactive() array a caller cares about
      -- the trigger-count of.
      local raw = {}
      for i = 1, 50 do raw[i] = 51 - i end
      local t = reactive_module.reactive(raw)
      local getRuns = watchArrayViaIpairs(t)
      expect(getRuns()).to.equal(1)

      effect.startBatch()
      table.sort(t)
      effect.endBatch()

      -- Exactly one additional run: the batch coalesces every
      -- intermediate trigger from inside sort() into a single
      -- post-batch notification.
      expect(getRuns()).to.equal(2)
    end)
  end)

  describe("table.* interop: table.concat() and table.unpack() (read-only)", function()
    it("table.concat() reads a reactive() array's current values correctly", function()
      local t = reactive_module.reactive({ 1, 2, 3 })
      expect(table.concat(t, ",")).to.equal("1,2,3")
    end)

    it("table.concat() does NOT trigger a re-run on the array itself (it's a read, not a write)", function()
      local t = reactive_module.reactive({ 1, 2, 3 })
      local getRuns = watchArrayViaIpairs(t)
      expect(getRuns()).to.equal(1)
      table.concat(t, ",")
      expect(getRuns()).to.equal(1)
    end)

    it("table.unpack() reads a reactive() array's current values correctly", function()
      local t = reactive_module.reactive({ 10, 20, 30 })
      local a, b, c = table.unpack(t)
      expect(a).to.equal(10)
      expect(b).to.equal(20)
      expect(c).to.equal(30)
    end)
  end)

  describe("table.* interop: table.move()", function()
    it("moves a range from one reactive() array into another reactively", function()
      local src = reactive_module.reactive({ 1, 2, 3, 4 })
      local dst = reactive_module.reactive({})
      table.move(src, 1, 3, 1, dst)
      expect(dst[1]).to.equal(1)
      expect(dst[2]).to.equal(2)
      expect(dst[3]).to.equal(3)
    end)

    it("triggers an ipairs()-reading effect on the DESTINATION array", function()
      local src = reactive_module.reactive({ 1, 2, 3 })
      local dst = reactive_module.reactive({})
      local getRuns = watchArrayViaIpairs(dst)
      expect(getRuns()).to.equal(1)
      table.move(src, 1, 3, 1, dst)
      expect(getRuns() > 1).to.equal(true)
    end)
  end)

  describe("rawset()/rawget() bypass the proxy entirely -- known, unfixable divergence", function()
    -- rawset()/rawget() exist specifically to skip ALL metamethod
    -- dispatch -- that's their entire purpose, not a bug in Lua and
    -- not something reactive.lua can intercept from ordinary Lua code
    -- (there's no metamethod for "someone called rawset on me").
    -- Already noted as a known limitation in ARCHITECTURE.md; these
    -- tests exist to make the CONCRETE consequence -- actual data
    -- divergence, not just "tracking doesn't happen" -- visible and
    -- regression-detectable, and to serve as a clear demonstration for
    -- anyone reading the tests wondering "does this actually matter?"
    it("rawset() on the proxy writes an OWN key onto the (normally empty) proxy table", function()
      local t = reactive_module.reactive({ x = 1 })
      rawset(t, "x", 999)
      -- __index now finds the proxy's own "x" key BEFORE ever falling
      -- through to the raw backing table -- this is why the value
      -- changes at all, despite __newindex never having run.
      expect(t.x).to.equal(999)
    end)

    it("...which causes the proxy and its raw backing table to permanently diverge", function()
      local t = reactive_module.reactive({ x = 1 })
      local raw = reactive_module.toRaw(t)
      rawset(t, "x", 999)
      expect(t.x).to.equal(999)
      expect(raw.x).to.equal(1) -- untouched -- __newindex never ran, so the raw table was never written
      expect(t.x == raw.x).to.equal(false)
    end)

    it("...and does NOT trigger any tracked effect (no __newindex call happened)", function()
      local t = reactive_module.reactive({ x = 1 })
      local runs = 0
      effect.effect(function()
        local _ = t.x
        runs = runs + 1
      end)
      expect(runs).to.equal(1)
      rawset(t, "x", 999)
      -- The effect had already read t.x BEFORE the rawset -- at that
      -- point it saw the raw table's value (1), same key, so its
      -- tracked dep is keyed off that read. rawset() bypasses
      -- __newindex, so no trigger() call ever happens for this write
      -- -- the effect has no way to know anything changed.
      expect(runs).to.equal(1)
    end)
  end)
end
