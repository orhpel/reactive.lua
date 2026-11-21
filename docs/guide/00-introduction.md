# Introduction

`reactive.lua` gives you Vue-3-style reactivity in plain Lua: values
that know when they've changed, and code that automatically re-runs
when the values it cares about do. No framework, no build step, no
dependencies — just `require("reactive")` and go.

Here's the smallest possible taste of it:

```lua
local reactive = require("reactive")
local ref = reactive.ref
local computed = reactive.computed
local effect = reactive.effect

local count = ref(0)
local double = computed(function() return count.value * 2 end)

effect(function()
  print("count is now", count.value, "double is", double.value)
end)

count.value = 5  -- prints "count is now 5 double is 10", automatically
```

That's the whole idea. Set a value, and everything that depends on it
just... updates. No manual "don't forget to call `updateUI()`" calls
scattered through your code, no bugs from forgetting one.

## Why does this exist?

If you know [Vue 3](https://vuejs.org/), a lot of this will feel
instantly familiar — `ref`, `computed`, `reactive`, `watch` are all
here, doing roughly what you'd expect. That's on purpose: `reactive.lua`
is built on the same core ideas as Vue 3's `@vue/reactivity` package,
and full credit goes to the Vue team for the underlying design (the
dependency-tracking mechanism in particular is genuinely clever
engineering).

That said, this is **not** a mechanical port. It's a from-scratch
rewrite for a very different language:
Lua has no DOM, no proxy traps and it has never heard of TypeScript.
No matter if you pass it an `Array`, a `Map` or a `Set` - Lua will 
just shrug and call it *table*. If you're coming from Vue and
something behaves differently than you'd expect, check out 
[Where we differ from Vue](90-differences-from-vue.md) — we've tried to flag the interesting cases
as they come up, too.

If you've never touched Vue: don't worry about any of the above, none
of it is required knowledge. Just keep reading.

## Who built this

`reactive.lua` — code, tests, and this documentation — was built by
Lephro in collaboration with Claude (Anthropic). It's a decent proof
that you can build genuinely solid, well-tested software this way, so
we figured that was worth a mention. See [`README`](../../README.md) for the
full credits, including the Vue.js copyright notice.

## What's next

Head to [Installation](01-installation.md) to get it into your
project, or jump straight to [`ref()` and `effect()`](02-ref-and-effect.md)
if you'd rather learn by example.
