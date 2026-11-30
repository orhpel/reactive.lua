--[[
  tests/ref_spec.lua
  Version: 3 -- see VERSIONS.md (repo root) before editing this file.

  Covers reactive/ref.lua -- ref(), computed(), isRef(), unref(),
  toValue(), triggerRef(), and (v3) shallowRef()/isShallow()/toRef()/
  toRefs()/proxyRefs(). Formalizes the informal smoke tests run during
  Session 1 (see PROGRESS.md) as real chai specs.

  v3: added shallowRef()/isShallow()/toRef()/toRefs()/proxyRefs() test
  groups, per Lephro's request to bring these four in as a separate
  step. See docs/ref.lua.md for design notes, including the
  toRaw()-based fix for a bug found during implementation (toRef() on
  a key already holding a ref must read the RAW value at that key, not
  through the reactive() proxy's own auto-unwrapping __index, or it
  would never recognize an existing ref and would wrongly re-wrap it
  in an ObjectRefImpl instead of returning it as-is).

  Returns a function that registers its describe()/it() blocks -- run
  via tests/run_all.lua.
]]

return function()
  local ref_module = require("reactive.ref")
  local effect = require("reactive.effect")

  describe("ref()", function()
    it("wraps a value and exposes it via .value", function()
      local count = ref_module.ref(0)
      expect(count.value).to.equal(0)
    end)

    it("tracks .value reads inside an effect and re-runs on change", function()
      local count = ref_module.ref(0)
      local runs, lastSeen = 0, nil
      effect.effect(function()
        lastSeen = count.value
        runs = runs + 1
      end)
      expect(runs).to.equal(1)
      expect(lastSeen).to.equal(0)

      count.value = 5
      expect(runs).to.equal(2)
      expect(lastSeen).to.equal(5)
    end)

    it("does not trigger when set to the same value", function()
      local count = ref_module.ref(5)
      local runs = 0
      effect.effect(function()
        local _ = count.value
        runs = runs + 1
      end)
      count.value = 5
      expect(runs).to.equal(1)
    end)

    it("returns the same ref unchanged when given an existing ref", function()
      local r = ref_module.ref(1)
      expect(ref_module.ref(r)).to.equal(r)
    end)
  end)

  describe("isRef() / unref() / toValue()", function()
    it("isRef distinguishes refs, computed refs, and plain values", function()
      local r = ref_module.ref(1)
      local c = ref_module.computed(function() return 1 end)
      expect(ref_module.isRef(r)).to.equal(true)
      expect(ref_module.isRef(c)).to.equal(true)
      expect(ref_module.isRef(42)).to.equal(false)
      expect(ref_module.isRef({ value = 1 })).to.equal(false)
    end)

    it("unref returns .value for refs, the value unchanged otherwise", function()
      local r = ref_module.ref(7)
      expect(ref_module.unref(r)).to.equal(7)
      expect(ref_module.unref(42)).to.equal(42)
    end)

    it("toValue also calls through zero-arg getter functions", function()
      local r = ref_module.ref(7)
      expect(ref_module.toValue(r)).to.equal(7)
      expect(ref_module.toValue(function() return 99 end)).to.equal(99)
      expect(ref_module.toValue(42)).to.equal(42)
    end)
  end)

  describe("computed()", function()
    it("computes a derived value lazily and caches it", function()
      local count = ref_module.ref(5)
      local computeCount = 0
      local double = ref_module.computed(function()
        computeCount = computeCount + 1
        return count.value * 2
      end)

      expect(computeCount).to.equal(0) -- not evaluated until first read
      expect(double.value).to.equal(10)
      expect(computeCount).to.equal(1)
      expect(double.value).to.equal(10)
      expect(computeCount).to.equal(1) -- cached, no recompute
    end)

    it("recomputes only after a dependency actually changes", function()
      local count = ref_module.ref(5)
      local computeCount = 0
      local double = ref_module.computed(function()
        computeCount = computeCount + 1
        return count.value * 2
      end)
      local _ = double.value

      count.value = 7
      expect(double.value).to.equal(14)
      expect(computeCount).to.equal(2)
    end)

    it("propagates changes to effects that read the computed value", function()
      local count = ref_module.ref(5)
      local double = ref_module.computed(function() return count.value * 2 end)
      local seen = {}
      effect.effect(function()
        table.insert(seen, double.value)
      end)
      expect(seen[1]).to.equal(10)

      count.value = 8
      expect(seen[2]).to.equal(16)
    end)

    it("propagates through a chain of computed-depending-on-computed", function()
      local count = ref_module.ref(1)
      local double = ref_module.computed(function() return count.value * 2 end)
      local quad = ref_module.computed(function() return double.value * 2 end)

      expect(quad.value).to.equal(4)
      count.value = 3
      expect(double.value).to.equal(6)
      expect(quad.value).to.equal(12)
    end)

    it("supports a writable computed via get/set", function()
      local count = ref_module.ref(8)
      local sum = ref_module.computed({
        get = function() return count.value + 100 end,
        set = function(v) count.value = v - 100 end,
      })
      expect(sum.value).to.equal(108)

      sum.value = 200
      expect(count.value).to.equal(100)
    end)

    it("errors when writing to a read-only computed", function()
      local double = ref_module.computed(function() return 42 end)
      local ok = pcall(function()
        double.value = 999
      end)
      expect(ok).to.equal(false)
    end)
  end)

  describe("triggerRef()", function()
    it("force-notifies subscribers even when the stored reference is unchanged", function()
      local objRef = ref_module.ref({ x = 1 })
      local runs = 0
      effect.effect(function()
        local _ = objRef.value
        runs = runs + 1
      end)
      expect(runs).to.equal(1)

      -- mutate the table in place -- same reference, a plain .value = x
      -- set would NOT detect this as a change
      objRef.value.x = 2
      ref_module.triggerRef(objRef)
      expect(runs).to.equal(2)
    end)
  end)

  describe("ref(): deep reactivity", function()
    it("wraps a table value in a reactive proxy automatically", function()
      local reactive_module = require("reactive.reactive")
      local r = ref_module.ref({ x = 1 })
      expect(reactive_module.isReactive(r.value)).to.equal(true)
    end)

    it("tracks a mutation on a nested property WITHOUT needing triggerRef", function()
      local r = ref_module.ref({ x = 1 })
      local runs = 0
      effect.effect(function()
        local _ = r.value.x
        runs = runs + 1
      end)
      expect(runs).to.equal(1)

      r.value.x = 2
      expect(runs).to.equal(2)
    end)

    it("does not re-wrap a value that's already reactive", function()
      local reactive_module = require("reactive.reactive")
      local state = reactive_module.reactive({ y = 1 })
      local r = ref_module.ref(state)
      expect(r.value).to.equal(state)
    end)

    it("still treats setting .value to a new equal-content table as a change", function()
      -- comparison happens on the RAW form, but two *different* raw
      -- tables are never == to each other in Lua even with identical
      -- contents -- so this remains a trigger, matching plain
      -- reference-identity semantics for non-reactive-source .value sets
      local r = ref_module.ref({ x = 1 })
      local runs = 0
      effect.effect(function()
        local _ = r.value
        runs = runs + 1
      end)
      r.value = { x = 1 }
      expect(runs).to.equal(2)
    end)

    it("does not trigger when .value is set to the raw form of its own current reactive value", function()
      local reactive_module = require("reactive.reactive")
      local r = ref_module.ref({ x = 1 })
      local raw = reactive_module.toRaw(r.value)
      local runs = 0
      effect.effect(function()
        local _ = r.value
        runs = runs + 1
      end)
      r.value = raw -- same underlying raw table as what's already stored
      expect(runs).to.equal(1)
    end)
  end)

  describe("shallowRef()", function()
    it("does NOT wrap a table value in a reactive proxy", function()
      local reactive_module = require("reactive.reactive")
      local sr = ref_module.shallowRef({ x = 1 })
      expect(reactive_module.isReactive(sr.value)).to.equal(false)
    end)

    it("triggers when the whole .value is reassigned", function()
      local sr = ref_module.shallowRef({ x = 1 })
      local runs = 0
      effect.effect(function()
        local _ = sr.value
        runs = runs + 1
      end)
      sr.value = { x = 2 }
      expect(runs).to.equal(2)
    end)

    it("does NOT track a mutation into the stored value's contents", function()
      local sr = ref_module.shallowRef({ x = 1 })
      local runs = 0
      effect.effect(function()
        local _ = sr.value.x
        runs = runs + 1
      end)
      expect(runs).to.equal(1)
      sr.value.x = 2 -- mutates the raw table directly, no proxy involved
      expect(runs).to.equal(1)
      expect(sr.value.x).to.equal(2) -- the mutation DID happen, just wasn't tracked
    end)

    it("can be manually re-triggered via triggerRef() after an untracked mutation", function()
      local sr = ref_module.shallowRef({ x = 1 })
      local runs = 0
      effect.effect(function()
        local _ = sr.value.x
        runs = runs + 1
      end)
      sr.value.x = 2
      ref_module.triggerRef(sr)
      expect(runs).to.equal(2)
    end)

    it("returns itself unchanged when given an existing ref (same as ref())", function()
      local r = ref_module.ref(1)
      expect(ref_module.shallowRef(r)).to.equal(r)
    end)
  end)

  describe("isShallow()", function()
    it("is true for a shallowRef() and false for everything else", function()
      local sr = ref_module.shallowRef(1)
      local r = ref_module.ref(1)
      local c = ref_module.computed(function() return 1 end)
      expect(ref_module.isShallow(sr)).to.equal(true)
      expect(ref_module.isShallow(r)).to.equal(false)
      expect(ref_module.isShallow(c)).to.equal(false)
      expect(ref_module.isShallow(5)).to.equal(false)
    end)

    it("is false for a toRef()-produced ObjectRefImpl/GetterRefImpl", function()
      local reactive_module = require("reactive.reactive")
      local state = reactive_module.reactive({ x = 1 })
      local objRef = ref_module.toRef(state, "x")
      local getterRef = ref_module.toRef(function() return 1 end)
      expect(ref_module.isShallow(objRef)).to.equal(false)
      expect(ref_module.isShallow(getterRef)).to.equal(false)
    end)
  end)

  describe("toRef(): linked to a reactive() table's key (ObjectRefImpl)", function()
    it("reads the current value at the key", function()
      local reactive_module = require("reactive.reactive")
      local state = reactive_module.reactive({ foo = 1 })
      local fooRef = ref_module.toRef(state, "foo")
      expect(fooRef.value).to.equal(1)
    end)

    it("is a ref (isRef returns true)", function()
      local reactive_module = require("reactive.reactive")
      local state = reactive_module.reactive({ foo = 1 })
      expect(ref_module.isRef(ref_module.toRef(state, "foo"))).to.equal(true)
    end)

    it("writing the ref updates the source object", function()
      local reactive_module = require("reactive.reactive")
      local state = reactive_module.reactive({ foo = 1 })
      local fooRef = ref_module.toRef(state, "foo")
      fooRef.value = 2
      expect(state.foo).to.equal(2)
    end)

    it("writing the source object updates the ref", function()
      local reactive_module = require("reactive.reactive")
      local state = reactive_module.reactive({ foo = 1 })
      local fooRef = ref_module.toRef(state, "foo")
      state.foo = 3
      expect(fooRef.value).to.equal(3)
    end)

    it("stays reactively tracked through the link inside an effect", function()
      local reactive_module = require("reactive.reactive")
      local state = reactive_module.reactive({ foo = 1 })
      local fooRef = ref_module.toRef(state, "foo")
      local runs = 0
      effect.effect(function()
        local _ = fooRef.value
        runs = runs + 1
      end)
      state.foo = 99
      expect(runs).to.equal(2)
    end)

    it("returns a usable ref for a key that doesn't exist yet, with a default value", function()
      local reactive_module = require("reactive.reactive")
      local state = reactive_module.reactive({})
      local optRef = ref_module.toRef(state, "missing", "fallback")
      expect(optRef.value).to.equal("fallback")
      state.missing = "now set"
      expect(optRef.value).to.equal("now set")
    end)

    it("returns an existing ref stored at the key AS-IS, not wrapped again", function()
      local reactive_module = require("reactive.reactive")
      local innerRef = ref_module.ref(5)
      local state = reactive_module.reactive({ x = innerRef })
      expect(ref_module.toRef(state, "x")).to.equal(innerRef)
    end)
  end)

  describe("toRef(): wrapping a getter function (GetterRefImpl)", function()
    it("calls the getter for .value", function()
      local doubled = ref_module.toRef(function() return 21 * 2 end)
      expect(doubled.value).to.equal(42)
    end)

    it("re-evaluates the getter on every read (reflects live state)", function()
      local reactive_module = require("reactive.reactive")
      local state = reactive_module.reactive({ x = 1 })
      local doubled = ref_module.toRef(function() return state.x * 2 end)
      expect(doubled.value).to.equal(2)
      state.x = 5
      expect(doubled.value).to.equal(10)
    end)

    it("tracks reactively inside an effect, same as a plain getter would", function()
      local reactive_module = require("reactive.reactive")
      local state = reactive_module.reactive({ x = 1 })
      local doubled = ref_module.toRef(function() return state.x * 2 end)
      local runs, lastSeen = 0, nil
      effect.effect(function()
        lastSeen = doubled.value
        runs = runs + 1
      end)
      state.x = 5
      expect(runs).to.equal(2)
      expect(lastSeen).to.equal(10)
    end)

    it("errors on write -- readonly, same as a getter-only computed()", function()
      local doubled = ref_module.toRef(function() return 42 end)
      local ok = pcall(function() doubled.value = 99 end)
      expect(ok).to.equal(false)
    end)
  end)

  describe("toRef(): other overload shapes", function()
    it("returns an existing ref unchanged (early-out)", function()
      local r = ref_module.ref(1)
      expect(ref_module.toRef(r)).to.equal(r)
    end)

    it("wraps a plain value the same way ref() would", function()
      local r = ref_module.toRef(42)
      expect(ref_module.isRef(r)).to.equal(true)
      expect(r.value).to.equal(42)
    end)
  end)

  describe("toRefs()", function()
    it("converts every key of a reactive() table into a linked ref", function()
      local reactive_module = require("reactive.reactive")
      local state = reactive_module.reactive({ foo = 1, bar = 2 })
      local refs = ref_module.toRefs(state)
      expect(ref_module.isRef(refs.foo)).to.equal(true)
      expect(ref_module.isRef(refs.bar)).to.equal(true)
      expect(refs.foo.value).to.equal(1)
      expect(refs.bar.value).to.equal(2)
    end)

    it("keeps each ref linked to the source object in both directions", function()
      local reactive_module = require("reactive.reactive")
      local state = reactive_module.reactive({ foo = 1 })
      local refs = ref_module.toRefs(state)
      state.foo = 100
      expect(refs.foo.value).to.equal(100)
      refs.foo.value = 200
      expect(state.foo).to.equal(200)
    end)

    it("does not pick up a key added to the source AFTER toRefs() was called", function()
      local reactive_module = require("reactive.reactive")
      local state = reactive_module.reactive({ a = 1 })
      local refs = ref_module.toRefs(state)
      state.b = 2
      expect(refs.b).to.equal(nil)
    end)

    it("works on a reactive() table with an array part", function()
      local reactive_module = require("reactive.reactive")
      local state = reactive_module.reactive({ 10, 20, 30 })
      local refs = ref_module.toRefs(state)
      expect(ref_module.isRef(refs[1])).to.equal(true)
      expect(refs[1].value).to.equal(10)
      state[1] = 99
      expect(refs[1].value).to.equal(99)
    end)
  end)

  describe("proxyRefs()", function()
    it("auto-unwraps a ref-valued key on read", function()
      local obj = { count = ref_module.ref(0), label = "hello" }
      local p = ref_module.proxyRefs(obj)
      expect(p.count).to.equal(0)
      expect(p.label).to.equal("hello")
    end)

    it("forwards a write to a ref-valued key into the ref's .value, not replacing the ref", function()
      local countRef = ref_module.ref(0)
      local obj = { count = countRef }
      local p = ref_module.proxyRefs(obj)
      p.count = 5
      expect(countRef.value).to.equal(5)
      expect(p.count).to.equal(5)
    end)

    it("writing a NEW ref to a key that held a ref replaces the ref itself", function()
      local oldRef = ref_module.ref(1)
      local newRef = ref_module.ref(2)
      local obj = { x = oldRef }
      local p = ref_module.proxyRefs(obj)
      p.x = newRef
      expect(p.x).to.equal(2)
      expect(newRef.value).to.equal(2)
    end)

    it("writes to a plain (non-ref) key normally", function()
      local obj = { label = "hello" }
      local p = ref_module.proxyRefs(obj)
      p.label = "world"
      expect(p.label).to.equal("world")
    end)

    it("is a no-op on an already-reactive() table (returns it unchanged)", function()
      local reactive_module = require("reactive.reactive")
      local state = reactive_module.reactive({ x = 1 })
      expect(ref_module.proxyRefs(state)).to.equal(state)
    end)
  end)
end
