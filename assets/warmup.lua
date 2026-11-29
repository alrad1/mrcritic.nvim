-- Warms the AI cache for the demo PR headlessly, so the demo recording
-- reads findings from the cache instead of waiting for the agent:
--
--   nvim --headless -u NONE -l assets/warmup.lua
--
-- Uses the same isolated data dir as assets/demo_init.lua.

vim.opt.rtp:prepend(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h"))

local base = vim.fn.expand("~/.cache/mrcritic-demo")
require("mrcritic").setup({
  data_dir = base .. "/data",
  ai = {
    enabled = true,
    agent = "pi",
    summary_language = "English",
    comment_language = "English",
  },
})

-- No picker interaction in headless mode.
require("mrcritic.picker").files = function() end

require("mrcritic.review").open("2")

local agent = require("mrcritic.ai.agent")
local start = vim.uv.hrtime()
local done = vim.wait(600000, function()
  local s = require("mrcritic.review").session
  return s ~= nil and s.summary ~= nil and next(agent.running) == nil
end, 1000)

local s = require("mrcritic.review").session
io.stdout:write(
  string.format(
    "warmup %s in %ds: summary=%s findings=%d\n",
    done and "done" or "TIMED OUT",
    (vim.uv.hrtime() - start) / 1e9,
    s and s.summary and "yes" or "no",
    s and #(s.findings or {}) or 0
  )
)
os.exit(done and 0 or 1)
