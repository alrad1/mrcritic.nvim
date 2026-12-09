local M = {}

---@class mrcritic.AgentSpec
---@field cmd string[]  argv; "{output_file}" is replaced with a temp file whose content is used as the answer,
---                     "{prompt}" is replaced with the prompt (then stdin is not used)
---@field label? string  display name for the UI (default: the key plus the model parsed from --model flags)
---@field env? table<string,string>

M.defaults = {
  -- "auto" | "github" | "gitlab" (gitlab is planned) | "local" (no hosting, offline review)
  provider = "auto",

  pr_list = {
    state = "open",
    limit = 100,
  },

  -- Global keymaps (set by setup() or on plugin load). Set to false to disable.
  global_keymaps = {
    open = "<leader>mr", -- MR list; with an open review — back to its tab
    reviewed = false, -- e.g. "<leader>mv": toggle "reviewed" for the current review file
  },

  -- Show the full text of your drafts and AI recommendations under the code lines (like posted comments).
  -- AI recommendations are never sent by themselves: only after you edit & keep them.
  inline_comments = true,

  -- "split": two panes, BASE on the left and HEAD on the right (native diff mode).
  -- "unified": one pane — the HEAD file with removed lines spliced in at their positions.
  diff_mode = "split",

  -- After marking a file reviewed in the diff view, open the next unreviewed file
  advance_on_reviewed = false,

  -- Seconds between background checks for new commits / state changes of the open MR
  -- (0 = off, values below 30 are treated as 30). <leader>mr / :MRCritic with an open review
  -- triggers a check as well.
  update_check_interval = 60,

  -- Automatically reload the review in place when new commits arrive upstream: the file being
  -- viewed is re-rendered at the new head keeping the cursor position, drafts and reviewed marks
  -- survive. Beware: with ai.auto_summary/auto_review every reload also reruns the agent.
  auto_refresh = false,

  -- Buffer-local keymaps inside the review diff view. Set any of them to false to disable.
  keymaps = {
    comment = "c", -- add comment (normal / visual for a range)
    suggest = "s", -- add ```suggestion``` (normal / visual)
    reply = "r", -- reply to a thread on the line
    resolve = "gr", -- resolve / unresolve the thread on the line
    edit = "e", -- edit a draft or an AI recommendation on the line (an AI one becomes your draft)
    delete = "x", -- delete a draft or an AI recommendation on the line
    open = "<CR>", -- show everything attached to the line (threads, pending, AI)
    accept = "a", -- accept an AI recommendation on the line (opens editor, becomes pending comment)
    dismiss = "X", -- dismiss an AI recommendation on the line (remembered as negative feedback)
    toggle_reviewed = "R", -- mark / unmark the file as reviewed
    next_unreviewed = "]u",
    prev_unreviewed = "[u",
    files = "f",
    back = "-", -- back to the MR list (the session stays open in the background)
    next_file = "]f",
    prev_file = "[f",
    next_thread = "]t",
    prev_thread = "[t",
    next_finding = "]a",
    prev_finding = "[a",
    summary = "gs",
    findings = "gF",
    info = "p",
    goto_file = "gd",
    refresh = "U", -- reload the review at the upstream head (new commits)
    submit = "S",
    close = "Q",
    toggle_inline = "gA", -- show / collapse full comment text under the lines
    help = "g?",
  },

  ai = {
    enabled = false,
    agent = "claude", -- key of `ai.agents`
    auto_summary = true, -- build a summary when an MR is opened
    auto_review = true, -- pre-check the MR against learned rules when it is opened
    summary_language = "English",
    -- "auto" = the same language as summary_language; the tone and wording are taken from your own past comments
    comment_language = "auto",
    style_examples = 15, -- how many of your past comments are shown to the agent as style samples
    max_findings = 15,
    max_diff_chars = 150000,
    timeout_ms = 10 * 60 * 1000,
    -- Lua patterns of files that are not sent to the agent
    ignore_files = {
      "%.lock$",
      "lock%.json$",
      "go%.sum$",
      "%.min%.js$",
      "%.min%.css$",
      "%.pb%.go$",
      "_gen%.go$",
      "%.snap$",
      "^vendor/",
      "/vendor/",
    },
    agents = {
      claude = {
        cmd = {
          "claude",
          "-p",
          "--output-format",
          "text",
          "--tools",
          "Read,Grep,Glob",
          "--no-session-persistence",
        },
      },
      codex = {
        cmd = {
          "codex",
          "exec",
          "--sandbox",
          "read-only",
          "--skip-git-repo-check",
          "--color",
          "never",
          "--output-last-message",
          "{output_file}",
          "-",
        },
      },
      -- pi CLI (https://pi.dev) in print mode. The devin provider (swe-* models) comes from the
      -- pi-devin-local package (`pi install npm:pi-devin-local`), so extensions must stay enabled.
      -- "--model" accepts any catalog model, e.g. "swe-2-flash" (cheaper) or "swe-2.1:max" (thinking level).
      pi = {
        cmd = {
          "pi",
          "-p", -- print mode: run once, write the final answer to stdout, exit
          "--no-session", -- do not persist review sessions on disk
          "-na", -- ignore repo-local pi config/extensions: same behavior in every repository
          "--provider",
          "devin",
          "--model",
          "swe-2.1",
          "--tools",
          "read,grep,find,ls", -- read-only toolset
          "--no-mcp",
          "-ns", -- no skills
          "-np", -- no prompt templates
        },
      },
    },
  },

  -- Learning what you usually flag in reviews
  memory = {
    enabled = true,
    auto_distill = true, -- re-build the rules file once enough new observations are collected
    distill_every = 5,
    distill_batch = 150,
    max_rules = 40,
    record_dismissed = true, -- dismissed AI recommendations weaken rules
    project_rules_file = ".mrcritic.md", -- optional team rules in the repository root
  },

  data_dir = vim.fn.stdpath("data") .. "/mrcritic",
}

M.options = nil

-- Deep merge where lists are replaced as a whole (so a user `cmd = {...}` fully overrides the default one).
local function is_list(t)
  return type(t) == "table" and next(t) ~= nil and vim.islist(t)
end

local function merge(base, over)
  if type(over) ~= "table" or type(base) ~= "table" or is_list(over) or is_list(base) then
    return vim.deepcopy(over)
  end
  local out = vim.deepcopy(base)
  for k, v in pairs(over) do
    if out[k] ~= nil then
      out[k] = merge(out[k], v)
    else
      out[k] = vim.deepcopy(v)
    end
  end
  return out
end

M._merge = merge

function M.setup(opts)
  M.user_opts = vim.deepcopy(opts or {}) -- original setup() opts, for "reset to config" in the settings panel
  M.options = merge(M.defaults, opts or {})
  return M.options
end

function M.get()
  return M.options or M.setup({})
end

return M
