local M = {}

function M.check()
  local h = vim.health
  local config = require("mrcritic.config").get()

  h.start("mrcritic: core")
  if vim.fn.has("nvim-0.10") == 1 then
    h.ok("Neovim >= 0.10")
  else
    h.error("Neovim >= 0.10 is required")
  end
  if vim.fn.executable("git") == 1 then
    h.ok("git found")
  else
    h.error("git not found")
  end
  if pcall(require, "telescope") then
    h.ok("telescope.nvim found")
  else
    h.warn("telescope.nvim not found, falling back to vim.ui.select")
  end

  h.start("mrcritic: GitHub")
  if vim.fn.executable("gh") == 1 then
    local res = vim.system({ "gh", "auth", "status" }, { text = true }):wait()
    if res.code == 0 then
      h.ok("gh is authenticated")
    else
      h.error("gh is not authenticated: run `gh auth login`")
    end
  else
    h.error("gh CLI not found: https://cli.github.com/")
  end

  h.start("mrcritic: AI")
  if not config.ai.enabled then
    h.info("ai.enabled = false (summary / pre-review / learning are off)")
  end
  for name, spec in pairs(config.ai.agents) do
    local exe = spec.cmd and spec.cmd[1]
    local active = name == config.ai.agent and " (active)" or ""
    local lbl = require("mrcritic.ai.agent").label(name)
    local extra = lbl ~= name and string.format(" — %s", lbl) or ""
    if exe and vim.fn.executable(exe) == 1 then
      h.ok(string.format("agent %s%s: %s%s", name, active, exe, extra))
    elseif active ~= "" then
      h.error(string.format("agent %s%s: executable '%s' not found", name, active, tostring(exe)))
    else
      h.info(string.format("agent %s: executable '%s' not found", name, tostring(exe)))
    end
  end

  h.start("mrcritic: memory")
  local mem = require("mrcritic.ai.memory")
  local n = #mem.journal()
  local rules = mem.rules()
  h.info(
    string.format("%s: %d observation(s), rules %s", mem.paths().dir, n, rules ~= "" and "present" or "not built yet")
  )
  if n == 0 then
    h.info("Bootstrap with `:MRCritic learn import` (your past review comments)")
  end
end

return M
