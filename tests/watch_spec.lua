--[[
  tests/watch_spec.lua
  Version: 4 -- see VERSIONS.md (repo root) before editing this file.

  Covers reactive/watch.lua -- watch(), watchEffect(), immediate/once
  options, onCleanup, pause()/resume()/stop(), batching, deep option +
  reactive() sources, numeric deep = N depth limits, and (v4)
  shallowRef()/toRef()/toRefs() as watch() sources. See
  docs/watch.lua.md for the (substantial, deliberate) scope cuts vs.
  Vue's watch.ts -- this spec only tests what's actually implemented.

  v3: added "deep = N (numeric depth limit)" group -- see
  docs/watch.lua.md for the counting convention (deliberately our own,
  not a straight port of Vue's) and the non-regression this group
  specifically guards: introducing numeric deep must not silently
  narrow what a bare `watch(reactiveTable, cb)` already did in v2
  (implicitly fully unlimited depth).

  v4: added "shallowRef()/toRef()/toRefs() as sources" group -- verifies
  (rather than assumes) that watch.lua needed ZERO changes to support
  these new ref.lua v3 additions as sources, since buildGetter() already
  dispatches on ref_module.isRef(), which was itself extended to cover
  the new ref shapes.

  Returns a function that registers its describe()/it() blocks -- run
  via tests/run_all.lua.
]]

return function()
  local ref_module = require("reactive.ref")
  local reactive_module = require("reactive.reactive")
  local effect = require("reactive.effect")
  local watch_module = require("reactive.watch")

  describe("watch(): basic behavior", function()
    it("does not call the callback before any change", function()
      local count = ref_module.ref(0)
      local calls = 0
      watch_module.watch(count, function() calls = calls + 1 end)
      expect(calls).to.equal(0)
    end)

    it("calls the callback with (newValue, oldValue) when the ref changes", function()
      local count = ref_module.ref(0)
      local newV, oldV
      watch_module.watch(count, function(n, o) newV, oldV = n, o end)
      count.value = 1
      expect(newV).to.equal(1)
      expect(oldV).to.equal(0)
    end)

    it("supports a getter function as source, reacting to refs it reads", function()
      local a = ref_module.ref(1)
      local b = ref_module.ref(2)
      local newV, oldV
      watch_module.watch(function() return a.value + b.value end, function(n, o)
        newV, oldV = n, o
      end)
      a.value = 10
      expect(newV).to.equal(12)
      expect(oldV).to.equal(3)
    end)

    it("supports a computed ref as source", function()
      local base = ref_module.ref(1)
      local double = ref_module.computed(function() return base.value * 2 end)
      local newV, oldV
      watch_module.watch(double, function(n, o) newV, oldV = n, o end)
      base.value = 5
      expect(newV).to.equal(10)
      expect(oldV).to.equal(2)
    end)

    it("does not call the callback when the getter's result doesn't change", function()
      local a = ref_module.ref(1)
      local calls = 0
      watch_module.watch(function() return a.value end, function() calls = calls + 1 end)
      a.value = 1 -- same value, ref itself won't even trigger
      expect(calls).to.equal(0)
    end)

    it("accepts a reactive() table as a source (implicitly deep, see docs/watch.lua.md)", function()
      local state = reactive_module.reactive({ x = 1 })
      local calls = 0
      watch_module.watch(state, function() calls = calls + 1 end)
      state.x = 2
      expect(calls).to.equal(1)
    end)

    it("rejects a plain non-ref, non-function, non-reactive source", function()
      local ok = pcall(function()
        watch_module.watch(42, function() end)
      end)
      expect(ok).to.equal(false)
    end)
  end)

  describe("watch(): shallowRef()/toRef()/toRefs() as sources (cross-module, verified not assumed)", function()
    -- buildGetter() (watch.lua) recognizes any source ref_module.isRef()
    -- accepts, and isRef() was extended (ref.lua v3) to cover
    -- ObjectRefImpl/GetterRefImpl (toRef()'s two return shapes)
    -- alongside RefImpl/ComputedRefImpl -- so all of these should work
    -- as watch() sources with ZERO changes to watch.lua itself. Tested
    -- here rather than assumed, same practice as scope.lua's
    -- watch()/watchEffect() integration verification (see scope_spec.lua).
    it("works with a shallowRef() as source", function()
      local sr = ref_module.shallowRef({ x = 1 })
      local calls = 0
      watch_module.watch(sr, function() calls = calls + 1 end)
      sr.value = { x = 2 } -- whole-value reassignment -- shallowRef DOES track this
      expect(calls).to.equal(1)
    end)

    it("works with a toRef()-produced ObjectRefImpl as source", function()
      local state = reactive_module.reactive({ foo = 1 })
      local fooRef = ref_module.toRef(state, "foo")
      local calls = 0
      watch_module.watch(fooRef, function() calls = calls + 1 end)
      state.foo = 2
      expect(calls).to.equal(1)
    end)

    it("works with a toRef()-produced GetterRefImpl as source", function()
      local state = reactive_module.reactive({ x = 1 })
      local doubled = ref_module.toRef(function() return state.x * 2 end)
      local calls = 0
      watch_module.watch(doubled, function() calls = calls + 1 end)
      state.x = 2
      expect(calls).to.equal(1)
    end)

    it("works with an individual ref from toRefs() as source", function()
      local state = reactive_module.reactive({ a = 1, b = 2 })
      local refs = ref_module.toRefs(state)
      local calls = 0
      watch_module.watch(refs.a, function() calls = calls + 1 end)
      state.a = 100
      expect(calls).to.equal(1)
      state.b = 200 -- unrelated key -- must NOT trigger refs.a's watcher
      expect(calls).to.equal(1)
    end)
  end)

  describe("watch(): immediate option", function()
    it("calls the callback once immediately with oldValue = nil", function()
      local count = ref_module.ref(5)
      local calls = {}
      watch_module.watch(count, function(n, o)
        table.insert(calls, { n, o })
      end, { immediate = true })
      expect(#calls).to.equal(1)
      expect(calls[1][1]).to.equal(5)
      expect(calls[1][2]).to.equal(nil)
    end)

    it("still reacts normally to later changes after the immediate call", function()
      local count = ref_module.ref(5)
      local calls = 0
      watch_module.watch(count, function() calls = calls + 1 end, { immediate = true })
      expect(calls).to.equal(1)
      count.value = 6
      expect(calls).to.equal(2)
    end)
  end)

  describe("watch(): once option", function()
    it("stops itself after the first callback run", function()
      local count = ref_module.ref(0)
      local calls = 0
      watch_module.watch(count, function() calls = calls + 1 end, { once = true })
      count.value = 1
      expect(calls).to.equal(1)
      count.value = 2
      expect(calls).to.equal(1)
    end)
  end)

  describe("watch(): deep option / reactive() sources", function()
    it("reacts to a top-level property change on a reactive() source without deep", function()
      local state = reactive_module.reactive({ count = 0 })
      local calls = 0
      watch_module.watch(state, function() calls = calls + 1 end)
      state.count = 1
      expect(calls).to.equal(1)
    end)

    it("is implicitly deep for a reactive() source even without deep = true", function()
      local state = reactive_module.reactive({ nested = { y = 1 } })
      local calls = 0
      watch_module.watch(state, function() calls = calls + 1 end)
      state.nested.y = 2
      expect(calls).to.equal(1)
    end)

    it("catches a nested property change with deep = true", function()
      local state = reactive_module.reactive({ nested = { x = 1 } })
      local calls = 0
      watch_module.watch(state, function() calls = calls + 1 end, { deep = true })
      state.nested.x = 2
      expect(calls).to.equal(1)
    end)

    it("catches a key ADD via reactive.lua's __pairs/ITERATE_KEY tracking", function()
      local state = reactive_module.reactive({ a = 1 })
      local calls = 0
      watch_module.watch(state, function() calls = calls + 1 end, { deep = true })
      state.b = 2 -- ADD, no existing key's value changed
      expect(calls).to.equal(1)
    end)

    it("supports deep = true through a getter function that returns a reactive() table", function()
      local state = reactive_module.reactive({ z = { w = 1 } })
      local calls = 0
      watch_module.watch(function() return state end, function() calls = calls + 1 end, { deep = true })
      state.z.w = 2
      expect(calls).to.equal(1)
    end)

    it("supports deep = true on a ref containing a nested table", function()
      local r = ref_module.ref({ inner = { v = 1 } })
      local calls = 0
      watch_module.watch(r, function() calls = calls + 1 end, { deep = true })
      r.value.inner.v = 2
      expect(calls).to.equal(1)
    end)

    it("does NOT react to a nested mutation on a ref WITHOUT deep = true", function()
      local r = ref_module.ref({ inner = { v = 1 } })
      local calls = 0
      watch_module.watch(r, function() calls = calls + 1 end)
      r.value.inner.v = 99
      expect(calls).to.equal(0)
    end)

    it("still reacts to a top-level .value replacement on a ref WITHOUT deep = true", function()
      local r = ref_module.ref({ inner = { v = 1 } })
      local calls = 0
      watch_module.watch(r, function() calls = calls + 1 end)
      r.value = { inner = { v = 100 } }
      expect(calls).to.equal(1)
    end)

    it("reports the same proxy reference as both newValue and oldValue for a reactive() source", function()
      local state = reactive_module.reactive({ q = 1 })
      local seenNew
      watch_module.watch(state, function(n) seenNew = n end, { deep = true })
      state.q = 2
      expect(seenNew).to.equal(state)
    end)

    it("does not hang on a cyclic structure", function()
      local raw = { x = 1 }
      raw.self = raw
      local cyclic = reactive_module.reactive(raw)
      local calls = 0
      watch_module.watch(cyclic, function() calls = calls + 1 end, { deep = true })
      cyclic.x = 2
      expect(calls).to.equal(1)
    end)

    it("combines with once -- stops after the first deep-triggered call", function()
      local state = reactive_module.reactive({ a = { b = 1 } })
      local calls = 0
      watch_module.watch(state, function() calls = calls + 1 end, { deep = true, once = true })
      state.a.b = 2
      expect(calls).to.equal(1)
      state.a.b = 3
      expect(calls).to.equal(1)
    end)

    it("combines with immediate -- fires once right away, then reacts normally", function()
      local state = reactive_module.reactive({ n = 5 })
      local calls = 0
      watch_module.watch(state, function() calls = calls + 1 end, { deep = true, immediate = true })
      expect(calls).to.equal(1)
      state.n = 6
      expect(calls).to.equal(2)
    end)
  end)

  describe("watch(): deep = N (numeric depth limit)", function()
    -- Counting convention (deliberately our own, not a straight Vue
    -- port -- see traverse()'s doc comment in watch.lua and
    -- docs/watch.lua.md): `deep = N` means "read the root value's own
    -- keys, plus N further levels of descent below that." `deep = 0`
    -- still reads the root's own keys (so root-level changes AND
    -- root-level key add/remove are caught) but does not descend into
    -- any of their values. `deep = true` remains unlimited depth.
    it("deep = 0 reacts to a root-level property change", function()
      local state = reactive_module.reactive({ top = 0, nested = { x = 1 } })
      local calls = 0
      watch_module.watch(state, function() calls = calls + 1 end, { deep = 0 })
      state.top = 1
      expect(calls).to.equal(1)
    end)

    it("deep = 0 reacts to a root-level key ADD (ITERATE_KEY, still at depth 0)", function()
      local state = reactive_module.reactive({ top = 0 })
      local calls = 0
      watch_module.watch(state, function() calls = calls + 1 end, { deep = 0 })
      state.newKey = "x"
      expect(calls).to.equal(1)
    end)

    it("deep = 0 does NOT react to a change one level below root", function()
      local state = reactive_module.reactive({ nested = { x = 1 } })
      local calls = 0
      watch_module.watch(state, function() calls = calls + 1 end, { deep = 0 })
      state.nested.x = 2
      expect(calls).to.equal(0)
    end)

    it("deep = 1 reacts to a change exactly one level below root", function()
      local state = reactive_module.reactive({ a = { b = { c = 1 } } })
      local calls = 0
      watch_module.watch(state, function() calls = calls + 1 end, { deep = 1 })
      state.a.b = { c = 99 } -- reassigns key 'b' on state.a -- one level below root
      expect(calls).to.equal(1)
    end)

    it("deep = 1 does NOT react to a change two levels below root", function()
      local state = reactive_module.reactive({ a = { b = { c = 1 } } })
      local calls = 0
      watch_module.watch(state, function() calls = calls + 1 end, { deep = 1 })
      state.a.b.c = 2 -- two levels below root -- outside the depth = 1 budget
      expect(calls).to.equal(0)
    end)

    it("deep = 2 reacts to a change exactly two levels below root", function()
      local state = reactive_module.reactive({ a = { b = { c = 1 } } })
      local calls = 0
      watch_module.watch(state, function() calls = calls + 1 end, { deep = 2 })
      state.a.b.c = 2
      expect(calls).to.equal(1)
    end)

    it("deep = false behaves identically to omitting deep, for a non-reactive getter source", function()
      local r = ref_module.ref({ inner = { v = 1 } })
      local calls = 0
      watch_module.watch(r, function() calls = calls + 1 end, { deep = false })
      r.value.inner.v = 99
      expect(calls).to.equal(0)
      r.value = { inner = { v = 100 } }
      expect(calls).to.equal(1)
    end)

    it("omitting deep on a reactive() source still means fully unlimited depth (v2 guarantee preserved)", function()
      -- This is the important non-regression: introducing numeric
      -- `deep` must NOT quietly change what a bare
      -- watch(reactiveTable, cb) already did in v2.
      local state = reactive_module.reactive({ a = { b = { c = 1 } } })
      local calls = 0
      watch_module.watch(state, function() calls = calls + 1 end)
      state.a.b.c = 2
      expect(calls).to.equal(1)
    end)

    it("an explicit deep = 0 on a reactive() source narrows it below the implicit-unlimited default", function()
      local state = reactive_module.reactive({ a = { b = 1 } })
      local calls = 0
      watch_module.watch(state, function() calls = calls + 1 end, { deep = 0 })
      state.a.b = 2 -- one level below root -- outside depth = 0
      expect(calls).to.equal(0)
    end)

    it("deep = N works through a ref containing a nested table", function()
      local r = ref_module.ref({ a = { b = 1 } })
      local calls = 0
      watch_module.watch(r, function() calls = calls + 1 end, { deep = 1 })
      r.value.a = { b = 99 } -- one level below the ref's own .value
      expect(calls).to.equal(1)
    end)

    it("rejects a negative deep value with a clear error", function()
      local state = reactive_module.reactive({ a = 1 })
      local ok = pcall(function()
        watch_module.watch(state, function() end, { deep = -1 })
      end)
      expect(ok).to.equal(false)
    end)
  end)

  describe("watch(): stopping", function()
    it("stops via handle:stop()", function()
      local count = ref_module.ref(0)
      local calls = 0
      local handle = watch_module.watch(count, function() calls = calls + 1 end)
      count.value = 1
      expect(calls).to.equal(1)
      handle:stop()
      count.value = 2
      expect(calls).to.equal(1)
    end)

    it("stops via calling the handle directly", function()
      local count = ref_module.ref(0)
      local calls = 0
      local handle = watch_module.watch(count, function() calls = calls + 1 end)
      count.value = 1
      handle()
      count.value = 2
      expect(calls).to.equal(1)
    end)
  end)

  describe("watch(): batching", function()
    it("coalesces multiple dependency changes inside one batch into a single callback call", function()
      local r1, r2 = ref_module.ref(1), ref_module.ref(1)
      local calls = 0
      watch_module.watch(function() return r1.value + r2.value end, function()
        calls = calls + 1
      end)
      effect.startBatch()
      r1.value = 10
      r2.value = 10
      effect.endBatch()
      expect(calls).to.equal(1)
    end)
  end)

  describe("watchEffect()", function()
    it("runs immediately, tracking whatever it reads", function()
      local count = ref_module.ref(0)
      local runs, lastSeen = 0, nil
      watch_module.watchEffect(function()
        lastSeen = count.value
        runs = runs + 1
      end)
      expect(runs).to.equal(1)
      expect(lastSeen).to.equal(0)
    end)

    it("re-runs when a read dependency changes", function()
      local count = ref_module.ref(0)
      local runs = 0
      watch_module.watchEffect(function()
        local _ = count.value
        runs = runs + 1
      end)
      count.value = 5
      expect(runs).to.equal(2)
    end)

    it("supports the once option", function()
      local count = ref_module.ref(0)
      local runs = 0
      watch_module.watchEffect(function()
        local _ = count.value
        runs = runs + 1
      end, { once = true })
      expect(runs).to.equal(1)
      count.value = 1
      expect(runs).to.equal(1)
    end)

    it("runs a registered onCleanup callback before the next run", function()
      local count = ref_module.ref(0)
      local cleaned = false
      watch_module.watchEffect(function(onCleanup)
        local _ = count.value
        onCleanup(function() cleaned = true end)
      end)
      expect(cleaned).to.equal(false)
      count.value = 1
      expect(cleaned).to.equal(true)
    end)

    it("stops via handle:stop()", function()
      local count = ref_module.ref(0)
      local runs = 0
      local handle = watch_module.watchEffect(function()
        local _ = count.value
        runs = runs + 1
      end)
      expect(runs).to.equal(1)
      handle:stop()
      count.value = 1
      expect(runs).to.equal(1)
    end)

    it("pauses and resumes, flushing a pending change on resume", function()
      local count = ref_module.ref(0)
      local runs = 0
      local handle = watch_module.watchEffect(function()
        local _ = count.value
        runs = runs + 1
      end)
      expect(runs).to.equal(1)

      handle:pause()
      count.value = 1
      expect(runs).to.equal(1) -- paused, no immediate re-run

      handle:resume()
      expect(runs).to.equal(2) -- resume flushes the pending change
    end)

    it("coalesces multiple dependency changes inside one batch", function()
      local r1, r2 = ref_module.ref(1), ref_module.ref(1)
      local runs = 0
      watch_module.watchEffect(function()
        local _ = r1.value + r2.value
        runs = runs + 1
      end)
      expect(runs).to.equal(1)

      effect.startBatch()
      r1.value = 10
      r2.value = 10
      effect.endBatch()
      expect(runs).to.equal(2)
    end)
  end)
end
