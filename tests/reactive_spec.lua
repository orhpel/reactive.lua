--[[
  tests/reactive_spec.lua
  Version: 4 -- see VERSIONS.md (repo root) before editing this file.

  Covers reactive/reactive.lua -- reactive(), toRaw(), isReactive(),
  markRaw(), nested lazy wrapping, ADD-vs-SET trigger types, __pairs/
  __len iteration reactivity, ipairs() reactivity, ref interop inside a
  reactive table, and (v4) shallowReactive()/readonly()/
  shallowReadonly(). Formalizes Session 1's informal smoke tests as
  real chai specs.

  v3: added "ipairs() reactivity" group -- no source change was needed
  in reactive.lua; ipairs() already works reactively through the
  existing __index per-key tracking. See docs/reactive.lua.md and
  PROGRESS.md for why.

  v4: added readonly()/shallowReactive()/shallowReadonly() groups, plus
  isReadonly()/isShallow()/isProxy() and toRaw()/markRaw() coverage
  across all four variants. See docs/reactive.lua.md for the design
  (one shared ReactiveProxy metatable + two per-instance flag sets,
  rather than Vue's four separate handler objects) and the documented
  simplification vs. Vue's real 4-way variant composition matrix.

  Returns a function that registers its describe()/it() blocks -- run
  via tests/run_all.lua.
]]

return function()
  local reactive_module = require("reactive.reactive")
  local ref_module = require("reactive.ref")
  local effect = require("reactive.effect")

  describe("reactive(): basic get/set tracking", function()
    it("tracks a property read inside an effect and re-runs on change", function()
      local state = reactive_module.reactive({ count = 0 })
      local runs, lastSeen = 0, nil
      effect.effect(function()
        lastSeen = state.count
        runs = runs + 1
      end)
      expect(runs).to.equal(1)
      expect(lastSeen).to.equal(0)

      state.count = 5
      expect(runs).to.equal(2)
      expect(lastSeen).to.equal(5)
    end)

    it("does not trigger when set to the same value", function()
      local state = reactive_module.reactive({ count = 5 })
      local runs = 0
      effect.effect(function()
        local _ = state.count
        runs = runs + 1
      end)
      state.count = 5
      expect(runs).to.equal(1)
    end)

    it("tracks per-key, not per-table -- unrelated key writes don't trigger", function()
      local state = reactive_module.reactive({ count = 0, other = nil })
      local runs = 0
      effect.effect(function()
        local _ = state.count
        runs = runs + 1
      end)
      expect(runs).to.equal(1)

      state.other = "hello"
      expect(runs).to.equal(1)
    end)

    it("triggers on ADD (a previously-nil key becoming non-nil)", function()
      local state = reactive_module.reactive({})
      local runs = 0
      effect.effect(function()
        local _ = state.newKey
        runs = runs + 1
      end)
      expect(runs).to.equal(1)

      state.newKey = "value"
      expect(runs).to.equal(2)
    end)
  end)

  describe("reactive(): proxy identity", function()
    it("returns the same proxy for the same raw table on repeated calls", function()
      local raw = { a = 1 }
      local p1 = reactive_module.reactive(raw)
      local p2 = reactive_module.reactive(raw)
      expect(p1).to.equal(p2)
    end)

    it("returns the proxy unchanged when reactive() is called on a proxy", function()
      local p = reactive_module.reactive({ a = 1 })
      expect(reactive_module.reactive(p)).to.equal(p)
    end)

    it("passes non-table values through unchanged", function()
      expect(reactive_module.reactive(42)).to.equal(42)
      expect(reactive_module.reactive("str")).to.equal("str")
    end)
  end)

  describe("isReactive() / toRaw()", function()
    it("isReactive is true only for reactive() proxies", function()
      local state = reactive_module.reactive({ a = 1 })
      expect(reactive_module.isReactive(state)).to.equal(true)
      expect(reactive_module.isReactive({})).to.equal(false)
      expect(reactive_module.isReactive(42)).to.equal(false)
    end)

    it("toRaw returns the underlying plain table", function()
      local state = reactive_module.reactive({ a = 1 })
      local raw = reactive_module.toRaw(state)
      expect(reactive_module.isReactive(raw)).to.equal(false)
      expect(raw.a).to.equal(1)
    end)
  end)

  describe("reactive(): nested objects", function()
    it("lazily wraps a nested table the first time it's read", function()
      local state = reactive_module.reactive({ inner = { x = 1 } })
      local inner = state.inner
      expect(reactive_module.isReactive(inner)).to.equal(true)
    end)

    it("tracks changes through a nested reactive property", function()
      local state = reactive_module.reactive({ inner = { x = 1 } })
      local runs = 0
      effect.effect(function()
        local _ = state.inner.x
        runs = runs + 1
      end)
      expect(runs).to.equal(1)

      state.inner.x = 2
      expect(runs).to.equal(2)
    end)
  end)

  describe("reactive(): iteration (__pairs) and length (__len)", function()
    it("iterates the raw table's contents via pairs()", function()
      local state = reactive_module.reactive({ a = 1, b = 2, c = 3 })
      local seen = {}
      for k, v in pairs(state) do
        seen[k] = v
      end
      expect(seen.a).to.equal(1)
      expect(seen.b).to.equal(2)
      expect(seen.c).to.equal(3)
    end)

    it("wraps nested tables and unwraps refs the same way __index does", function()
      local innerRef = ref_module.ref(42)
      local state = reactive_module.reactive({ nested = { y = 1 }, r = innerRef })
      local seenNested, seenR
      for k, v in pairs(state) do
        if k == "nested" then
          seenNested = v
        elseif k == "r" then
          seenR = v
        end
      end
      expect(reactive_module.isReactive(seenNested)).to.equal(true)
      expect(seenR).to.equal(42)
    end)

    it("re-runs a pairs()-iterating effect when a key is added", function()
      local state = reactive_module.reactive({ x = 1 })
      local runs = 0
      effect.effect(function()
        local count = 0
        for _ in pairs(state) do
          count = count + 1
        end
        runs = runs + 1
      end)
      expect(runs).to.equal(1)

      state.y = 2
      expect(runs).to.equal(2)
    end)

    it("re-runs a pairs()-iterating effect when an existing value changes", function()
      local state = reactive_module.reactive({ n = 1 })
      local runs, total = 0, nil
      effect.effect(function()
        local t = 0
        for _, v in pairs(state) do
          if type(v) == "number" then
            t = t + v
          end
        end
        total = t
        runs = runs + 1
      end)
      expect(total).to.equal(1)

      state.n = 5
      expect(total).to.equal(5)
      expect(runs).to.equal(2)
    end)

    it("tracks and returns a reactive table's length via #", function()
      local arr = reactive_module.reactive({ 1, 2, 3 })
      expect(#arr).to.equal(3)
    end)

    it("re-runs a #-reading effect when a key is added", function()
      local arr = reactive_module.reactive({ 1, 2, 3 })
      local runs, lastLen = 0, nil
      effect.effect(function()
        lastLen = #arr
        runs = runs + 1
      end)
      expect(lastLen).to.equal(3)

      arr[4] = 4
      expect(lastLen).to.equal(4)
      expect(runs).to.equal(2)
    end)
  end)

  describe("reactive(): ipairs() reactivity", function()
    -- No dedicated __ipairs hook exists (Lua 5.4 has none) -- these
    -- pass "for free" because ipairs() walks 1, 2, 3, ... via __index,
    -- which already tracks per-key, including the miss (raw[key] ==
    -- nil) that stops the loop. See docs/reactive.lua.md.
    it("iterates a reactive array's contents via ipairs()", function()
      local arr = reactive_module.reactive({ 10, 20, 30 })
      local seen = {}
      for i, v in ipairs(arr) do
        seen[i] = v
      end
      expect(seen[1]).to.equal(10)
      expect(seen[2]).to.equal(20)
      expect(seen[3]).to.equal(30)
    end)

    it("re-runs an ipairs()-iterating effect when a value at an existing index changes", function()
      local arr = reactive_module.reactive({ 10, 20, 30 })
      local runs, lastSum = 0, nil
      effect.effect(function()
        local sum = 0
        for _, v in ipairs(arr) do
          sum = sum + v
        end
        lastSum = sum
        runs = runs + 1
      end)
      expect(lastSum).to.equal(60)

      arr[2] = 99
      expect(lastSum).to.equal(139)
      expect(runs).to.equal(2)
    end)

    it("re-runs an ipairs()-iterating effect when a value is appended right after the end", function()
      local arr = reactive_module.reactive({ 10, 20, 30 })
      local runs, lastCount = 0, nil
      effect.effect(function()
        local count = 0
        for _ in ipairs(arr) do
          count = count + 1
        end
        lastCount = count
        runs = runs + 1
      end)
      expect(lastCount).to.equal(3)

      arr[4] = 40
      expect(lastCount).to.equal(4)
      expect(runs).to.equal(2)
    end)

    it("re-runs an ipairs()-iterating effect when the array is truncated", function()
      local arr = reactive_module.reactive({ 10, 20, 30 })
      local runs, lastCount = 0, nil
      effect.effect(function()
        local count = 0
        for _ in ipairs(arr) do
          count = count + 1
        end
        lastCount = count
        runs = runs + 1
      end)
      expect(lastCount).to.equal(3)

      arr[3] = nil
      expect(lastCount).to.equal(2)
      expect(runs).to.equal(2)
    end)

    it("does NOT re-run when a change happens beyond where the loop stopped (break)", function()
      local arr = reactive_module.reactive({ 10, 20, 30 })
      local runs = 0
      effect.effect(function()
        for i, _ in ipairs(arr) do
          if i == 1 then break end -- never probes index 2, so never tracks it
        end
        runs = runs + 1
      end)
      expect(runs).to.equal(1)

      arr[2] = 999
      expect(runs).to.equal(1)
    end)
  end)

  describe("reactive(): ref interop", function()
    it("auto-unwraps a ref-valued property on read", function()
      local innerRef = ref_module.ref(10)
      local state = reactive_module.reactive({ n = innerRef })
      expect(state.n).to.equal(10)
    end)

    it("forwards a write to a ref-valued property onto the ref's .value", function()
      local innerRef = ref_module.ref(10)
      local state = reactive_module.reactive({ n = innerRef })
      local runs = 0
      effect.effect(function()
        local _ = state.n
        runs = runs + 1
      end)

      state.n = 20
      expect(runs).to.equal(2)
      expect(innerRef.value).to.equal(20)
    end)
  end)

  describe("markRaw()", function()
    it("prevents a table from ever being wrapped by reactive()", function()
      local raw = { z = 1 }
      reactive_module.markRaw(raw)
      expect(reactive_module.reactive(raw)).to.equal(raw)
    end)
  end)

  describe("cross-module: reactive() + ref() together", function()
    it("lets a single effect depend on both a ref and a reactive property", function()
      local r = ref_module.ref(1)
      local state = reactive_module.reactive({ n = 1 })
      local runs, total = 0, nil
      effect.effect(function()
        total = r.value + state.n
        runs = runs + 1
      end)
      expect(total).to.equal(2)

      r.value = 10
      expect(total).to.equal(11)
      expect(runs).to.equal(2)

      state.n = 5
      expect(total).to.equal(15)
      expect(runs).to.equal(3)
    end)

    it("lets a computed read a reactive property", function()
      local state = reactive_module.reactive({ n = 5 })
      local double = ref_module.computed(function() return state.n * 2 end)
      expect(double.value).to.equal(10)

      state.n = 7
      expect(double.value).to.equal(14)
    end)
  end)

  describe("readonly()", function()
    it("reads work normally", function()
      local state = reactive_module.readonly({ x = 1 })
      expect(state.x).to.equal(1)
    end)

    it("writing errors", function()
      local state = reactive_module.readonly({ x = 1 })
      local ok = pcall(function() state.x = 2 end)
      expect(ok).to.equal(false)
    end)

    it("is deep -- a nested table is ALSO readonly", function()
      local state = reactive_module.readonly({ nested = { y = 1 } })
      local ok = pcall(function() state.nested.y = 2 end)
      expect(ok).to.equal(false)
      expect(reactive_module.isReadonly(state.nested)).to.equal(true)
    end)

    it("does not track reads (a readonly proxy can't be a change source)", function()
      local raw = { x = 1 }
      local ro = reactive_module.readonly(raw)
      local runs = 0
      effect.effect(function()
        local _ = ro.x
        runs = runs + 1
      end)
      expect(runs).to.equal(1)
      raw.x = 99 -- mutate the underlying raw table directly
      expect(runs).to.equal(1)
    end)

    it("pairs()/# still work for reading", function()
      local state = reactive_module.readonly({ 1, 2, 3 })
      local sum = 0
      for _, v in pairs(state) do sum = sum + v end
      expect(sum).to.equal(6)
      expect(#state).to.equal(3)
    end)

    it("returns the same proxy when called twice on the same raw table", function()
      local raw = { x = 1 }
      expect(reactive_module.readonly(raw)).to.equal(reactive_module.readonly(raw))
    end)
  end)

  describe("shallowReactive()", function()
    it("tracks the top level reactively", function()
      local state = reactive_module.shallowReactive({ x = 1 })
      local runs = 0
      effect.effect(function()
        local _ = state.x
        runs = runs + 1
      end)
      state.x = 2
      expect(runs).to.equal(2)
    end)

    it("does NOT wrap a nested table value", function()
      local state = reactive_module.shallowReactive({ nested = { y = 1 } })
      expect(reactive_module.isReactive(state.nested)).to.equal(false)
    end)

    it("does not track a mutation into a nested (unwrapped) table", function()
      local state = reactive_module.shallowReactive({ nested = { y = 1 } })
      local runs = 0
      effect.effect(function()
        local _ = state.nested.y
        runs = runs + 1
      end)
      state.nested.y = 2
      expect(runs).to.equal(1)
    end)
  end)

  describe("shallowReadonly()", function()
    it("top-level writes error", function()
      local state = reactive_module.shallowReadonly({ x = 1 })
      local ok = pcall(function() state.x = 2 end)
      expect(ok).to.equal(false)
    end)

    it("a nested table is left fully mutable and untouched", function()
      local state = reactive_module.shallowReadonly({ nested = { y = 1 } })
      local ok = pcall(function() state.nested.y = 2 end)
      expect(ok).to.equal(true)
      expect(state.nested.y).to.equal(2)
      expect(reactive_module.isReadonly(state.nested)).to.equal(false)
    end)
  end)

  describe("isReactive() / isReadonly() / isShallow() / isProxy() across all four variants", function()
    it("reports the correct flag combination for each variant", function()
      local r = reactive_module.reactive({})
      local sr = reactive_module.shallowReactive({})
      local ro = reactive_module.readonly({})
      local sro = reactive_module.shallowReadonly({})

      expect(reactive_module.isReactive(r)).to.equal(true)
      expect(reactive_module.isReadonly(r)).to.equal(false)
      expect(reactive_module.isShallow(r)).to.equal(false)

      expect(reactive_module.isShallow(sr)).to.equal(true)
      expect(reactive_module.isReadonly(sr)).to.equal(false)

      expect(reactive_module.isReadonly(ro)).to.equal(true)
      expect(reactive_module.isShallow(ro)).to.equal(false)

      expect(reactive_module.isReadonly(sro)).to.equal(true)
      expect(reactive_module.isShallow(sro)).to.equal(true)
    end)

    it("is false for a plain (non-proxy) table", function()
      local plain = {}
      expect(reactive_module.isReactive(plain)).to.equal(false)
      expect(reactive_module.isReadonly(plain)).to.equal(false)
      expect(reactive_module.isShallow(plain)).to.equal(false)
      expect(reactive_module.isProxy(plain)).to.equal(false)
    end)

    it("isProxy() is true for all four variants (alias for isReactive() here)", function()
      expect(reactive_module.isProxy(reactive_module.reactive({}))).to.equal(true)
      expect(reactive_module.isProxy(reactive_module.shallowReactive({}))).to.equal(true)
      expect(reactive_module.isProxy(reactive_module.readonly({}))).to.equal(true)
      expect(reactive_module.isProxy(reactive_module.shallowReadonly({}))).to.equal(true)
    end)
  end)

  describe("toRaw() / markRaw() across all four variants", function()
    it("toRaw() unwraps a readonly() proxy back to the original table", function()
      local raw = { x = 1 }
      local ro = reactive_module.readonly(raw)
      expect(reactive_module.toRaw(ro)).to.equal(raw)
    end)

    it("markRaw() prevents wrapping by every variant", function()
      local raw = reactive_module.markRaw({ x = 1 })
      expect(reactive_module.reactive(raw)).to.equal(raw)
      expect(reactive_module.readonly(raw)).to.equal(raw)
      expect(reactive_module.shallowReactive(raw)).to.equal(raw)
      expect(reactive_module.shallowReadonly(raw)).to.equal(raw)
    end)
  end)

  describe("variant composition (documented simplification vs. Vue)", function()
    -- See createReactiveObject()'s doc comment in reactive.lua: this
    -- project does NOT implement Vue's real 4-way composition matrix.
    -- Calling any variant constructor on a table that's ALREADY some
    -- reactive-family proxy returns that existing proxy unchanged,
    -- regardless of which variant was requested. This test exists to
    -- pin that documented behavior down, not to claim it matches Vue.
    it("reactive() on an already-readonly() proxy returns the readonly proxy unchanged", function()
      local ro = reactive_module.readonly({ x = 1 })
      expect(reactive_module.reactive(ro)).to.equal(ro)
    end)
  end)

  describe("init.lua's combined isShallow() (cross-module wiring, not reactive.lua's own)", function()
    -- reactive.lua's OWN isShallow() (tested above) only recognizes
    -- shallowReactive()/shallowReadonly() proxies -- it correctly
    -- returns false for a shallowRef(), which is ref.lua's shape, not
    -- this module's. init.lua's top-level reactive.isShallow() (this
    -- group) combines both checks so callers don't need to know which
    -- module a given shallow-flagged value came from. Tested here
    -- (not in ref_spec.lua) since this file already covers all four
    -- reactive.lua proxy variants and this group specifically needs
    -- both a shallowRef() AND a shallowReactive()/shallowReadonly() to
    -- demonstrate the combination is correct.
    it("recognizes a shallowRef() via the top-level reactive.isShallow()", function()
      local reactive = require("reactive")
      expect(reactive.isShallow(reactive.shallowRef(1))).to.equal(true)
    end)

    it("recognizes a shallowReactive()/shallowReadonly() via the same function", function()
      local reactive = require("reactive")
      expect(reactive.isShallow(reactive.shallowReactive({}))).to.equal(true)
      expect(reactive.isShallow(reactive.shallowReadonly({}))).to.equal(true)
    end)

    it("is false for a non-shallow ref, a non-shallow proxy, and a plain value", function()
      local reactive = require("reactive")
      expect(reactive.isShallow(reactive.ref(1))).to.equal(false)
      expect(reactive.isShallow(reactive.reactive({}))).to.equal(false)
      expect(reactive.isShallow(42)).to.equal(false)
    end)
  end)
end
