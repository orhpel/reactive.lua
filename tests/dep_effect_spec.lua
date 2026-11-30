--[[
  tests/dep_effect_spec.lua
  Version: 1 -- see VERSIONS.md (repo root) before editing this file.

  Covers reactive/dep.lua + reactive/effect.lua at the level below
  ref()/reactive() -- exercises Dep/Link and ReactiveEffect directly,
  since testing them only indirectly through ref()/reactive() would
  leave gaps if a future ref()/reactive() change happened to mask a
  dep/effect-level regression. See NOTES.md/ARCHITECTURE.md for the
  overall design these implement.

  Returns a function that registers its describe()/it() blocks -- run
  via tests/run_all.lua, following chai_repo's own convention (see
  that project's chai_misc_spec.lua for the same pattern explained).
]]

return function()
  local dep_module = require("reactive.dep")
  local effect = require("reactive.effect")

  describe("Dep + ReactiveEffect: basic tracking", function()
    it("tracks a dep read inside an effect and re-runs on trigger", function()
      local d = dep_module.Dep.new()
      local value = 1
      local seen = {}

      effect.effect(function()
        d:track()
        table.insert(seen, value)
      end)

      expect(#seen).to.equal(1)
      expect(seen[1]).to.equal(1)

      value = 2
      d:trigger()
      expect(#seen).to.equal(2)
      expect(seen[2]).to.equal(2)
    end)

    it("stops re-running once the effect is stopped", function()
      local d = dep_module.Dep.new()
      local value = 1
      local runs = 0

      local runner = effect.effect(function()
        d:track()
        runs = runs + 1
      end)
      expect(runs).to.equal(1)

      runner.effect:stop()
      value = 2
      d:trigger()
      expect(runs).to.equal(1)
    end)

    it("does not track when there is no active subscriber", function()
      local d = dep_module.Dep.new()
      -- track() outside of any effect() run must be a safe no-op
      local link = d:track()
      expect(link).to.equal(nil)
    end)
  end)

  describe("ReactiveEffect: batching", function()
    it("coalesces multiple triggers inside one batch into a single re-run", function()
      local d1, d2 = dep_module.Dep.new(), dep_module.Dep.new()
      local runs = 0

      effect.effect(function()
        d1:track()
        d2:track()
        runs = runs + 1
      end)
      expect(runs).to.equal(1)

      effect.startBatch()
      d1:trigger()
      d2:trigger()
      effect.endBatch()

      expect(runs).to.equal(2)
    end)

    it("triggers immediately (no batch) when triggers happen outside startBatch/endBatch", function()
      local d = dep_module.Dep.new()
      local runs = 0
      effect.effect(function()
        d:track()
        runs = runs + 1
      end)
      d:trigger()
      d:trigger()
      expect(runs).to.equal(3) -- initial run + 2 separate triggers
    end)
  end)

  describe("ReactiveEffect: cleanup", function()
    it("runs the registered cleanup function before the next re-run", function()
      local d = dep_module.Dep.new()
      local cleaned = false

      effect.effect(function()
        d:track()
        effect.onEffectCleanup(function()
          cleaned = true
        end)
      end)
      expect(cleaned).to.equal(false)

      d:trigger()
      expect(cleaned).to.equal(true)
    end)

    it("errors if onEffectCleanup is called with no active effect", function()
      -- a hard programmer error (calling onEffectCleanup with nothing
      -- active) raises a real Lua error via error(), not a chai
      -- assertion failure -- .fail() only catches the latter (see
      -- chai/assertion.lua's own docs), so pcall is the right tool here,
      -- same convention chai_repo's own specs use for this exact case.
      local ok = pcall(function()
        effect.onEffectCleanup(function() end)
      end)
      expect(ok).to.equal(false)
    end)

    it("fails silently instead of erroring when failSilently is true", function()
      local ok = pcall(function()
        effect.onEffectCleanup(function() end, true)
      end)
      expect(ok).to.equal(true)
    end)
  end)
end
