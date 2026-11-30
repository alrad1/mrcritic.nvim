local config = require("mrcritic.config")

local M = {}

local function C()
  return require("mrcritic.comments")
end
local function R()
  return require("mrcritic.review")
end
local function V()
  return require("mrcritic.view")
end

-- name -> { modes, fn, description }
M.actions = {
  comment = {
    { "n", "x" },
    function()
      C().add("comment")
    end,
    "Add comment (visual: range)",
  },
  suggest = {
    { "n", "x" },
    function()
      C().add("suggestion")
    end,
    "Add suggestion (visual: range)",
  },
  reply = {
    "n",
    function()
      C().reply()
    end,
    "Reply to thread on line",
  },
  resolve = {
    "n",
    function()
      C().toggle_resolve()
    end,
    "Resolve / unresolve thread on line",
  },
  edit = {
    "n",
    function()
      C().edit()
    end,
    "Edit draft / AI recommendation on line",
  },
  delete = {
    "n",
    function()
      C().delete()
    end,
    "Delete draft / AI recommendation on line",
  },
  open = {
    "n",
    function()
      C().show()
    end,
    "Show threads / pending / AI on line",
  },
  accept = {
    "n",
    function()
      C().accept_here()
    end,
    "Accept AI recommendation on line",
  },
  dismiss = {
    "n",
    function()
      C().dismiss_here()
    end,
    "Dismiss AI recommendation on line",
  },
  toggle_reviewed = {
    "n",
    function()
      R().toggle_reviewed()
    end,
    "Toggle file reviewed",
  },
  next_unreviewed = {
    "n",
    function()
      R().next_unreviewed(1)
    end,
    "Next unreviewed file",
  },
  prev_unreviewed = {
    "n",
    function()
      R().next_unreviewed(-1)
    end,
    "Previous unreviewed file",
  },
  files = {
    "n",
    function()
      require("mrcritic.picker").files()
    end,
    "Changed files",
  },
  back = {
    "n",
    function()
      require("mrcritic.picker").mrs()
    end,
    "Back to the MR list",
  },
  next_file = {
    "n",
    function()
      R().step_file(1)
    end,
    "Next file",
  },
  prev_file = {
    "n",
    function()
      R().step_file(-1)
    end,
    "Previous file",
  },
  next_thread = {
    "n",
    function()
      V().jump_thread(1)
    end,
    "Next comment",
  },
  prev_thread = {
    "n",
    function()
      V().jump_thread(-1)
    end,
    "Previous comment",
  },
  next_finding = {
    "n",
    function()
      V().jump_finding(1)
    end,
    "Next AI recommendation",
  },
  prev_finding = {
    "n",
    function()
      V().jump_finding(-1)
    end,
    "Previous AI recommendation",
  },
  summary = {
    "n",
    function()
      require("mrcritic.ai").show_summary()
    end,
    "AI summary",
  },
  findings = {
    "n",
    function()
      require("mrcritic.picker").findings()
    end,
    "AI recommendations",
  },
  info = {
    "n",
    function()
      R().info()
    end,
    "MR description",
  },
  goto_file = {
    "n",
    function()
      V().goto_file()
    end,
    "Open working-tree file",
  },
  refresh = {
    "n",
    function()
      R().refresh()
    end,
    "Reload review at upstream head",
  },
  submit = {
    "n",
    function()
      R().submit()
    end,
    "Submit review",
  },
  close = {
    "n",
    function()
      R().close()
    end,
    "Close review",
  },
  toggle_inline = {
    "n",
    function()
      V().toggle_inline()
    end,
    "Show / collapse inline comments",
  },
  help = {
    "n",
    function()
      M.help()
    end,
    "Help",
  },
}

M.order = {
  "files",
  "back",
  "next_file",
  "prev_file",
  "toggle_reviewed",
  "next_unreviewed",
  "prev_unreviewed",
  "comment",
  "suggest",
  "reply",
  "resolve",
  "edit",
  "delete",
  "open",
  "next_thread",
  "prev_thread",
  "summary",
  "findings",
  "next_finding",
  "prev_finding",
  "accept",
  "dismiss",
  "toggle_inline",
  "info",
  "goto_file",
  "refresh",
  "submit",
  "close",
  "help",
}

function M.attach(buf)
  local maps = config.get().keymaps
  for name, spec in pairs(M.actions) do
    local lhs = maps[name]
    if lhs then
      vim.keymap.set(
        spec[1],
        lhs,
        spec[2],
        { buffer = buf, silent = true, nowait = true, desc = "mrcritic: " .. spec[3] }
      )
    end
  end
end

-- Global (not buffer-local) keymaps. A mapping that already exists and is not ours is left untouched.
M.global_actions = {
  open = {
    function()
      require("mrcritic.commands").run({ args = "" })
    end,
    "Open MR review",
  },
  reviewed = {
    function()
      R().toggle_reviewed()
    end,
    "Toggle file reviewed",
  },
}

local applied = {}

function M.apply_global()
  for _, lhs in pairs(applied) do
    pcall(vim.keymap.del, "n", lhs)
  end
  applied = {}
  for name, lhs in pairs(config.get().global_keymaps or {}) do
    local spec = M.global_actions[name]
    if spec and lhs then
      local existing = vim.fn.maparg(lhs, "n", false, true)
      local ours = type(existing) == "table" and type(existing.desc) == "string" and existing.desc:find("^mrcritic")
      if vim.tbl_isempty(existing) or ours then
        vim.keymap.set("n", lhs, spec[1], { silent = true, desc = "mrcritic: " .. spec[2] })
        applied[name] = lhs
      end
    end
  end
end

function M.help()
  local maps = config.get().keymaps
  local lines = {
    "Review buffer keymaps",
    "",
    "  " .. R().progress_text(),
    "  Mark the file reviewed: "
      .. (maps.toggle_reviewed or ":MRCritic reviewed")
      .. " here, <C-r> in the files picker",
    "",
  }
  for _, name in ipairs(M.order) do
    local lhs = maps[name]
    if lhs then
      lines[#lines + 1] = string.format("  %-8s %s", lhs, M.actions[name][3])
    end
  end
  vim.list_extend(lines, {
    "",
    "  ]c / [c  Next / previous change",
    "  zo / zc  Unfold / fold unchanged lines",
    "",
    "Editor: <C-s> or :w save, q / <C-c> cancel",
  })
  require("mrcritic.ui").float({ title = "mrcritic", lines = lines })
end

return M
