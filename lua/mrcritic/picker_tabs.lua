-- Picker-independent tab state, cached async loading and live/fallback switching.
local job = require("mrcritic.job")
local M = {}

function M.new(opts)
  local self = { names = opts.names, active = 1, cache = {}, flights = {} }
  for i, name in ipairs(self.names) do
    if name == opts.preferred then
      self.active = i
      break
    end
  end

  function self:entry()
    return self.cache[self.names[self.active]] or {}
  end

  function self:fetch(done)
    local name = self.names[self.active]
    local cached = self.cache[name]
    if cached and not cached.loading then
      done(cached)
      return
    end
    job.single_flight(self.flights, name, function(finish)
      self.cache[name] = { loading = true }
      opts.load(name, function(err, result)
        local entry = result or {}
        entry.err = err
        self.cache[name] = entry
        finish(nil, entry)
      end)
    end, function(_, entry)
      done(entry)
    end)
  end

  function self:title()
    local parts = {}
    for i, name in ipairs(self.names) do
      parts[i] = i == self.active and ("[" .. name .. "]") or name
    end
    local title = table.concat(parts, "  ")
    if #self.names > 1 and opts.live() then
      title = title .. " · <Tab>: switch"
    end
    return title .. opts.describe(self:entry())
  end

  function self:items()
    local items = vim.list_extend({}, opts.items(self:entry()))
    if not opts.live() and #self.names > 1 then
      items[#items + 1] = { _switch = true }
    end
    return items
  end

  local handle
  local function refresh()
    if handle then
      handle.refresh()
    end
  end

  function self:switch(delta)
    self.active = ((self.active - 1 + delta) % #self.names) + 1
    opts.on_switch(self.names[self.active])
    if opts.live() then
      refresh()
      self:fetch(refresh)
    else
      self:open()
    end
  end

  function self:open()
    local pick_opts = vim.tbl_extend("force", opts.pick_opts, {
      title = function()
        return self:title()
      end,
      items = function()
        return self:items()
      end,
      allow_empty = true,
      no_hints = #self.names > 1,
      on_select = function(item)
        if item._switch then
          self:switch(1)
        else
          opts.pick_opts.on_select(item)
        end
      end,
      mappings = {},
    })
    if #self.names > 1 then
      for key, delta in pairs({ ["<Tab>"] = 1, ["<S-Tab>"] = -1 }) do
        pick_opts.mappings[key] = {
          desc = delta == 1 and "next tab" or "previous tab",
          no_item = true,
          fn = function()
            self:switch(delta)
          end,
        }
      end
    end
    if opts.live() then
      handle = opts.pick(pick_opts)
      self:fetch(refresh)
    else
      self:fetch(function()
        opts.pick(pick_opts)
      end)
    end
  end

  return self
end

return M
