return function(test, eq)
  test("single flight coalesces per key and starts a fresh operation after completion", function()
    local job = require("mrcritic.job")
    local owner, calls, received, pending = {}, 0, {}, {}
    local function operation(done)
      calls = calls + 1
      pending[#pending + 1] = done
    end
    job.single_flight(owner, "a", operation, function(err, result)
      received[1] = { err, result }
      job.single_flight(owner, "a", operation, function(e, r)
        received[4] = { e, r }
      end)
    end)
    job.single_flight(owner, "a", operation, function(err, result)
      received[2] = { err, result }
    end)
    job.single_flight(owner, "b", operation, function(err, result)
      received[3] = { err, result }
    end)
    eq(calls, 2)
    pending[1](nil, "shared")
    eq(calls, 3) -- reentrant waiter starts a new flight
    eq(received[1], { nil, "shared" })
    eq(received[2], received[1])
    pending[1]("duplicate", nil)
    eq(received[2], { nil, "shared" })
    pending[2]("failure", nil)
    eq(received[3], { "failure" })
    pending[3](nil, "fresh")
    eq(received[4], { nil, "fresh" })
  end)

  test("provider tabs coalesce loads, cache failures and switch while loading", function()
    local tabs = require("mrcritic.picker_tabs")
    local loads, callbacks, picker, refreshes, switched = {}, {}, nil, 0, nil
    local controller = tabs.new({
      names = { "github", "local" },
      preferred = "github",
      load = function(name, done)
        loads[name] = (loads[name] or 0) + 1
        callbacks[name] = done
      end,
      items = function(entry)
        return entry.prs or {}
      end,
      live = function()
        return true
      end,
      pick = function(opts)
        picker = opts
        return {
          refresh = function()
            refreshes = refreshes + 1
          end,
        }
      end,
      describe = function(entry)
        return entry.err and (" " .. entry.err) or ""
      end,
      on_switch = function(name)
        switched = name
      end,
      pick_opts = { on_select = function() end },
    })
    controller:open()
    eq(picker.items(), {})
    assert(picker.title():find("[github]", 1, true))
    local waiters = 0
    controller:fetch(function()
      waiters = waiters + 1
    end)
    controller:fetch(function()
      waiters = waiters + 1
    end)
    eq(loads.github, 1)
    picker.mappings["<Tab>"].fn()
    eq(switched, "local")
    eq(loads["local"], 1)
    callbacks.github("offline")
    eq(waiters, 2)
    callbacks["local"](nil, { prs = { { number = 1 } } })
    eq(picker.items()[1].number, 1)
    picker.mappings["<S-Tab>"].fn()
    assert(picker.title():find("offline", 1, true))
    eq(loads.github, 1)
    assert(refreshes >= 4)
  end)

  test("local export renderer is pure and repeatable", function()
    local render = require("mrcritic.providers.local.render").render
    local opts = {
      round = 2,
      event = "COMMENT",
      target = "test",
      summary = "summary",
      carry = { { path = "a", line = 2, body = "check", round = 1, _outdated = true } },
      fresh = { { path = "b", line = 3, body = "new" } },
    }
    local before = vim.deepcopy(opts)
    local text = render(opts)
    eq(opts, before)
    eq(render(opts), text)
    eq(opts, before)
    assert(text:find("(round 1)", 1, true))
    assert(text:find("line approximate", 1, true))
  end)

  test("local capability predicate is independent of provider identity", function()
    local providers = require("mrcritic.providers")
    eq(providers.is_local(nil), false)
    eq(providers.is_local({ name = "github" }), false)
    eq(providers.is_local({ name = "different", is_local = true }), true)
    eq(providers.is_local(require("mrcritic.providers.local")), true)
  end)
end
