--[[
  tests/scope_spec.lua
  Version: 1 -- see VERSIONS.md (repo root) before editing this file.

  Covers reactive/scope.lua -- effectScope(), run(), stop(),
  getCurrentScope(), onScopeDispose(), and (per Lephro's explicit
  request) whether watch()/watchEffect() watchers actually get
  collected by an active scope, since they're built on
  effect.ReactiveEffect.new() in a different module and that wiring
  was verified here rather than assumed. See docs/scope.lua.md for the
  deliberate scope cuts vs. Vue's effectScope.ts (no nesting, no
  detached, no computed() collection) -- this spec only tests what's
  actually implemented.

  Returns a function that registers its describe()/it() blocks -- run
  via tests/run_all.lua.
]]

return function()
  local ref_module = require("reactive.ref")
  local effect = require("reactive.effect")
  local watch_module = require("reactive.watch")
  local scope_module = require("reactive.scope")

  describe("effectScope(): run()", function()
    it("runs fn immediately and returns its return value", function()
      local ran = false
      local scope = scope_module.effectScope()
      local result = scope:run(function()
        ran = true
        return 42
      end)
      expect(ran).to.equal(true)
      expect(result).to.equal(42)
    end)

    it("starts active", function()
      local scope = scope_module.effectScope()
      expect(scope.active).to.equal(true)
    end)

    it("returns nil and does not call fn when run() is called on an already-stopped scope", function()
      local scope = scope_module.effectScope()
      scope:stop()
      local called = false
      local result = scope:run(function() called = true end)
      expect(called).to.equal(false)
      expect(result).to.equal(nil)
    end)

    it("propagates an error thrown by fn, and still restores the previous active scope", function()
      local outer = scope_module.effectScope()
      local innerRan = false
      local threw = false
      outer:run(function()
        local inner = scope_module.effectScope()
        local ok = pcall(function()
          inner:run(function()
            innerRan = true
            error("boom")
          end)
        end)
        threw = not ok
        -- After inner:run() unwinds (even via error), the active scope
        -- must be back to `outer`, not nil and not `inner`.
        expect(scope_module.getCurrentScope()).to.equal(outer)
      end)
      expect(innerRan).to.equal(true)
      expect(threw).to.equal(true)
    end)
  end)

  describe("effectScope(): effect() collection + stop()", function()
    it("collects an effect() created inside run() and stops it on scope:stop()", function()
      local count = ref_module.ref(0)
      local runs = 0
      local scope = scope_module.effectScope()
      scope:run(function()
        effect.effect(function()
          local _ = count.value
          runs = runs + 1
        end)
      end)
      expect(runs).to.equal(1)

      count.value = 1
      expect(runs).to.equal(2)

      scope:stop()
      count.value = 2
      -- effect was stopped by the scope, so it must NOT have re-run
      expect(runs).to.equal(2)
    end)

    it("does not collect an effect() created outside run()", function()
      local count = ref_module.ref(0)
      local runs = 0
      local scope = scope_module.effectScope()

      -- created before scope:run() is ever called at all
      effect.effect(function()
        local _ = count.value
        runs = runs + 1
      end)
      expect(runs).to.equal(1)

      scope:stop()
      count.value = 1
      -- unaffected: this effect was never inside the scope
      expect(runs).to.equal(2)
    end)

    it("collects multiple effect() calls made inside a single run()", function()
      local a = ref_module.ref(0)
      local b = ref_module.ref(0)
      local runsA, runsB = 0, 0
      local scope = scope_module.effectScope()
      scope:run(function()
        effect.effect(function() local _ = a.value; runsA = runsA + 1 end)
        effect.effect(function() local _ = b.value; runsB = runsB + 1 end)
      end)
      expect(runsA).to.equal(1)
      expect(runsB).to.equal(1)

      scope:stop()
      a.value = 1
      b.value = 1
      expect(runsA).to.equal(1)
      expect(runsB).to.equal(1)
    end)

    it("marks the scope inactive after stop()", function()
      local scope = scope_module.effectScope()
      scope:run(function() end)
      scope:stop()
      expect(scope.active).to.equal(false)
    end)

    it("is idempotent -- calling stop() twice does not error", function()
      local scope = scope_module.effectScope()
      scope:run(function()
        effect.effect(function() end)
      end)
      scope:stop()
      local ok = pcall(function() scope:stop() end)
      expect(ok).to.equal(true)
    end)
  end)

  describe("effectScope(): getCurrentScope()", function()
    it("returns nil when no scope is active", function()
      expect(scope_module.getCurrentScope()).to.equal(nil)
    end)

    it("returns the currently-running scope from inside run()", function()
      local scope = scope_module.effectScope()
      local seen
      scope:run(function() seen = scope_module.getCurrentScope() end)
      expect(seen).to.equal(scope)
    end)

    it("returns nil again after run() completes", function()
      local scope = scope_module.effectScope()
      scope:run(function() end)
      expect(scope_module.getCurrentScope()).to.equal(nil)
    end)

    it("restores the outer scope after a nested run() completes", function()
      local outer = scope_module.effectScope()
      local inner = scope_module.effectScope()
      local seenInside, seenAfter
      outer:run(function()
        inner:run(function() seenInside = scope_module.getCurrentScope() end)
        seenAfter = scope_module.getCurrentScope()
      end)
      expect(seenInside).to.equal(inner)
      expect(seenAfter).to.equal(outer)
    end)
  end)

  describe("effectScope(): onScopeDispose()", function()
    it("runs a registered dispose callback when the scope is stopped", function()
      local disposed = false
      local scope = scope_module.effectScope()
      scope:run(function()
        scope_module.onScopeDispose(function() disposed = true end)
      end)
      expect(disposed).to.equal(false)
      scope:stop()
      expect(disposed).to.equal(true)
    end)

    it("runs multiple dispose callbacks in LIFO order", function()
      local order = {}
      local scope = scope_module.effectScope()
      scope:run(function()
        scope_module.onScopeDispose(function() order[#order + 1] = "first" end)
        scope_module.onScopeDispose(function() order[#order + 1] = "second" end)
      end)
      scope:stop()
      expect(order[1]).to.equal("second")
      expect(order[2]).to.equal("first")
    end)

    it("errors when called with no active scope and failSilently is not set", function()
      local ok = pcall(function() scope_module.onScopeDispose(function() end) end)
      expect(ok).to.equal(false)
    end)

    it("does not error when called with no active scope and failSilently is true", function()
      local ok = pcall(function() scope_module.onScopeDispose(function() end, true) end)
      expect(ok).to.equal(true)
    end)
  end)

  describe("effectScope(): watch()/watchEffect() collection (verifying, not assuming)", function()
    -- watch()/watchEffect() (watch.lua) build their watcher via
    -- effect.ReactiveEffect.new(), the same constructor effect()
    -- itself uses -- so in principle they should be picked up by an
    -- active scope automatically, with no changes to watch.lua. This
    -- group checks that's actually true rather than assuming it.
    it("collects a watch() watcher created inside run() and stops it on scope:stop()", function()
      local count = ref_module.ref(0)
      local calls = 0
      local scope = scope_module.effectScope()
      scope:run(function()
        watch_module.watch(count, function() calls = calls + 1 end)
      end)

      count.value = 1
      expect(calls).to.equal(1)

      scope:stop()
      count.value = 2
      -- watcher was stopped by the scope, so it must NOT have re-run
      expect(calls).to.equal(1)
    end)

    it("collects a watchEffect() watcher created inside run() and stops it on scope:stop()", function()
      local count = ref_module.ref(0)
      local runs = 0
      local scope = scope_module.effectScope()
      scope:run(function()
        watch_module.watchEffect(function()
          local _ = count.value
          runs = runs + 1
        end)
      end)
      expect(runs).to.equal(1)

      count.value = 1
      expect(runs).to.equal(2)

      scope:stop()
      count.value = 2
      expect(runs).to.equal(2)
    end)

    it("stopping the scope also fires the watcher's own onStop cleanup (via onWatcherCleanup)", function()
      local count = ref_module.ref(0)
      local cleanedUp = false
      local scope = scope_module.effectScope()
      scope:run(function()
        watch_module.watchEffect(function(onCleanup)
          local _ = count.value
          onCleanup(function() cleanedUp = true end)
        end)
      end)
      expect(cleanedUp).to.equal(false)
      scope:stop()
      expect(cleanedUp).to.equal(true)
    end)

    it("does not collect a watch() watcher created outside any scope", function()
      local count = ref_module.ref(0)
      local calls = 0
      local scope = scope_module.effectScope()

      watch_module.watch(count, function() calls = calls + 1 end)

      scope:stop() -- nothing was ever collected, this must be a no-op re: the watcher
      count.value = 1
      expect(calls).to.equal(1)
    end)
  end)
end
