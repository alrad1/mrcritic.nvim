-- Telescope pickers (with a vim.ui.select fallback): MRs, changed files, threads, pending comments, AI findings.
local util = require("mrcritic.util")
local config = require("mrcritic.config")

local M = {}

-- "AI: pi · swe-2.1" when AI is on, "" otherwise — picker titles show which agent will work on the review.
local function ai_note()
  if not config.get().ai.enabled then
    return ""
  end
  return " · AI: " .. require("mrcritic.ai.agent").label()
end

local function R()
  return require("mrcritic.review")
end

local function has_telescope()
  return (pcall(require, "telescope.pickers"))
end

local function set_preview(bufnr, lines, ft)
  if not vim.api.nvim_buf_is_valid(bufnr) then
    return
  end
  vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, lines)
  if ft then
    vim.bo[bufnr].filetype = ft
  end
end

---@class mrcritic.PickOpts
---@field title string|fun(): string
---@field items fun(): table[]
---@field format fun(item): string
---@field ordinal? fun(item): string
---@field preview? fun(item, bufnr: integer)
---@field on_select fun(item)
---@field mappings? table<string, { fn: fun(item, ctx: { refresh: fun(), close: fun() }), desc: string }>
---@field layout? table

---@param opts mrcritic.PickOpts
function M.pick(opts)
  local function get_title()
    return type(opts.title) == "function" and opts.title() or opts.title
  end
  local items = opts.items()
  if #items == 0 and not opts.allow_empty then
    util.notify(get_title() .. ": nothing to show")
    return
  end

  if not has_telescope() then
    vim.ui.select(items, { prompt = get_title(), format_item = opts.format }, function(item)
      if item then
        opts.on_select(item)
      end
    end)
    return
  end

  local pickers = require("telescope.pickers")
  local finders = require("telescope.finders")
  local conf = require("telescope.config").values
  local actions = require("telescope.actions")
  local action_state = require("telescope.actions.state")
  local previewers = require("telescope.previewers")

  local function make_finder(list)
    return finders.new_table({
      results = list,
      entry_maker = function(item)
        local display = opts.format(item)
        return {
          value = item,
          display = display,
          ordinal = opts.ordinal and opts.ordinal(item) or display,
        }
      end,
    })
  end

  local hints = {}
  if not opts.no_hints then
    for lhs, m in pairs(opts.mappings or {}) do
      hints[#hints + 1] = lhs .. " " .. m.desc
    end
    table.sort(hints)
  end
  local function full_title()
    return get_title() .. (#hints > 0 and ("  (" .. table.concat(hints, " · ") .. ")") or "")
  end

  -- captured at creation time, so the picker can be refreshed from outside a keypress
  -- (e.g. when async data arrives) through the returned handle
  local captured = {}
  local function refresh_handle()
    local picker = captured.picker
    if not picker then
      return
    end
    local row = math.max(picker:get_selection_row() or 0, 0)
    local list = opts.items()
    pcall(function()
      picker:refresh(make_finder(list), { reset_prompt = false })
      if picker.prompt_border then
        pcall(picker.prompt_border.change_title, picker.prompt_border, full_title())
      end
    end)
    vim.defer_fn(function()
      pcall(picker.set_selection, picker, math.min(row, #list - 1))
    end, 20)
  end

  pickers
    .new({
      layout_strategy = "horizontal",
      layout_config = vim.tbl_extend("force", {
        width = 0.92,
        height = 0.85,
        preview_width = 0.5,
        prompt_position = "top",
      }, opts.layout or {}),
      sorting_strategy = "ascending",
    }, {
      prompt_title = full_title(),
      finder = make_finder(items),
      sorter = conf.generic_sorter({}),
      previewer = opts.preview and previewers.new_buffer_previewer({
        title = "Preview",
        define_preview = function(self, entry)
          opts.preview(entry.value, self.state.bufnr)
        end,
      }) or nil,
      attach_mappings = function(prompt_bufnr, map)
        captured.picker = action_state.get_current_picker(prompt_bufnr)
        actions.select_default:replace(function()
          local entry = action_state.get_selected_entry()
          actions.close(prompt_bufnr)
          if entry then
            opts.on_select(entry.value)
          end
        end)
        for lhs, m in pairs(opts.mappings or {}) do
          local function run()
            local entry = action_state.get_selected_entry()
            if not entry and not m.no_item then
              return
            end
            local picker = action_state.get_current_picker(prompt_bufnr)
            local row = math.max(picker:get_selection_row() or 0, 0)
            m.fn(entry and entry.value, {
              close = function()
                actions.close(prompt_bufnr)
              end,
              refresh = function()
                local list = opts.items()
                picker:refresh(make_finder(list), { reset_prompt = false })
                if picker.prompt_border then
                  pcall(picker.prompt_border.change_title, picker.prompt_border, full_title())
                end
                vim.defer_fn(function()
                  pcall(picker.set_selection, picker, math.min(row, #list - 1))
                end, 20)
              end,
            })
          end
          map("i", lhs, run)
          map("n", lhs, run)
        end
        return true
      end,
    })
    :find()
  return { refresh = refresh_handle }
end

---------------------------------------------------------------------------
-- MR list
---------------------------------------------------------------------------

local function decision_icon(d)
  if d == "APPROVED" then
    return "✓"
  elseif d == "CHANGES_REQUESTED" then
    return "✗"
  elseif d == "REVIEW_REQUIRED" then
    return "○"
  end
  return " "
end

-- The last provider tab the user picked; sticky for the rest of the nvim session.
M._last_provider = nil

-- MR/PR list with provider tabs: the hosted provider matching the repo's remote plus local
-- reviews (gitlab appears on gitlab-looking remotes even though it is not implemented yet —
-- the tab then shows why). `<Tab>`/`<S-Tab>` cycle the tabs in place; without telescope a
-- "switch provider" pseudo-item does the same by reopening the menu.
function M.mrs(opts)
  opts = opts or {}
  local cwd = vim.fn.getcwd()
  local root = util.git_root(cwd) or cwd
  local sesh = R().session
  local github = require("mrcritic.providers.github")

  -- explicit single-provider mode (:MRCritic list / pinned calls may still force one)
  local forced = opts.provider
  local host = github.parse_remote(util.git_remote(root))
  local tabs = {}
  if forced then
    tabs = { forced }
  else
    if host and host:find("gitlab", 1, true) then
      tabs[#tabs + 1] = "gitlab"
    else
      tabs[#tabs + 1] = "github"
    end
    tabs[#tabs + 1] = "local"
  end

  -- initial tab: the open session's provider first, then the sticky choice, then config, then first
  local active = 1
  local preferred = (sesh and sesh.provider and sesh.provider.name)
    or M._last_provider
    or (config.get().provider ~= "auto" and config.get().provider or nil)
  for i, n in ipairs(tabs) do
    if n == preferred then
      active = i
      break
    end
  end

  local cfg = config.get().pr_list
  local cache = {} -- provider name -> { prov?, prs?, err?, loading?, waiters? }

  local function entry(name)
    return cache[name] or {}
  end

  local function fetch(name, done)
    local c = cache[name]
    if c and (c.prs or c.err) then
      done(c)
      return
    end
    if c and c.loading then
      c.waiters[#c.waiters + 1] = done
      return
    end
    c = { loading = true, waiters = { done } }
    cache[name] = c
    local function finish()
      c.loading = false
      for _, w in ipairs(c.waiters) do
        w(c)
      end
    end
    require("mrcritic.providers").resolve(root, { provider = name }, function(rerr, prov)
      if rerr then
        c.err = rerr
        finish()
        return
      end
      require("mrcritic.job").parallel({
        list = function(done2)
          prov:list({ state = cfg.state, limit = cfg.limit, search = opts.search }, done2)
        end,
        me = function(done2)
          if type(prov.viewer) == "function" then
            prov:viewer(done2)
          else
            done2(nil, nil)
          end
        end,
      }, function(res)
        if res.list.err then
          c.err = res.list.err
        else
          local me = res.me.value
          local prs = res.list.value or {}
          for _, pr in ipairs(prs) do
            pr._prov = prov
            pr.requested_me = me ~= nil and vim.tbl_contains(pr.requested or {}, me)
          end
          -- review requests addressed to me first
          table.sort(prs, function(a, b)
            if a.requested_me ~= b.requested_me then
              return a.requested_me
            end
            return a.number > b.number
          end)
          c.prov = prov
          c.prs = prs
        end
        finish()
      end)
    end)
  end

  local handle -- telescope refresh handle of the open picker (nil for vim.ui.select or when closed)
  local function refresh_now()
    if handle then
      handle.refresh()
    end
  end

  local function cur_items()
    local items = vim.list_extend({}, entry(tabs[active]).prs or {})
    if not has_telescope() and #tabs > 1 then
      items[#items + 1] = { _switch = true }
    end
    return items
  end

  local function tabs_title()
    local parts = {}
    for i, n in ipairs(tabs) do
      parts[#parts + 1] = i == active and ("[" .. n .. "]") or n
    end
    -- the switch hint goes right after the tab strip, so it is always visible
    -- before the (truncatable) repo/error tail
    local title = table.concat(parts, "  ")
    if #tabs > 1 and has_telescope() then
      title = title .. " · <Tab>: switch"
    end
    local c = entry(tabs[active])
    if c.err then
      title = title .. " · ⚠ " .. util.first_line(c.err, 70)
    elseif c.loading or not c.prs then
      title = title .. " · loading…"
    elseif c.prov then
      local repo = (c.prov.repo or ""):gsub("^local:", "")
      local kind = c.prov.name == "local" and "targets" or (c.prov.label or "MR") .. "s"
      title = string.format("%s · %s · %s", title, kind, repo)
    end
    return title .. ai_note()
  end

  local open
  local function switch(delta)
    active = ((active - 1 + delta) % #tabs) + 1
    M._last_provider = tabs[active]
    if has_telescope() then
      refresh_now() -- repaint immediately: cached items or the loading state
      fetch(tabs[active], refresh_now)
    else
      -- vim.ui.select cannot refresh in place: reopen once the data arrives
      fetch(tabs[active], function()
        open()
      end)
    end
  end

  local mappings = {}
  if #tabs > 1 then
    mappings["<Tab>"] = {
      desc = "next provider",
      no_item = true,
      fn = function()
        switch(1)
      end,
    }
    mappings["<S-Tab>"] = {
      desc = "previous provider",
      no_item = true,
      fn = function()
        switch(-1)
      end,
    }
  end

  local function pick_opts()
    return {
      title = tabs_title,
      allow_empty = true,
      items = cur_items,
      format = function(pr)
        if pr._switch then
          return "⇄ switch provider (or use telescope for live <Tab> switching)"
        end
        local cur = R().session
        local prov = pr._prov or {}
        local open_mark = cur and cur.number == pr.number and cur.repo == prov.repo and cur.provider.name == prov.name
        return string.format(
          "%s%s #%-5d %s %s%s  @%s",
          pr.requested_me and "★" or " ",
          open_mark and "▸" or " ",
          pr.number,
          decision_icon(pr.decision),
          pr.draft and "[draft] " or "",
          pr.title,
          pr.author
        )
      end,
      preview = function(pr, bufnr)
        if pr._switch then
          set_preview(bufnr, { "Pick this to cycle to the next provider tab." }, "text")
          return
        end
        local prov = pr._prov or {}
        local header = {
          "# " .. (pr.title or ""),
          "",
          string.format("- #%d by @%s%s", pr.number, pr.author or "?", pr.draft and " (draft)" or ""),
          string.format("- `%s` → `%s`", pr.head or "?", pr.base or "?"),
          string.format("- updated %s", (pr.updated_at or ""):sub(1, 10)),
          pr.requested_me and "- ★ your review is requested" or "",
          "",
        }
        local function render()
          local lines = vim.deepcopy(header)
          vim.list_extend(lines, pr._body or { "_loading description…_" })
          set_preview(bufnr, lines, "markdown")
        end
        render()
        if not pr._body and type(prov.get) == "function" then
          prov:get(pr.number, function(gerr, full)
            pr._body = (gerr or not full) and { "_failed to load_" }
              or ((full.body or "") ~= "" and util.split_lines(full.body) or { "_No description_" })
            render()
          end)
        end
      end,
      on_select = function(pr)
        if pr._switch then
          switch(1)
          return
        end
        local prov = pr._prov or {}
        R().open({ number = pr.number, repo = prov.repo, host = prov.host, provider = prov.name })
      end,
      mappings = mappings,
      no_hints = #tabs > 1, -- the switch hint is baked into the tab strip instead
    }
  end

  function open()
    if has_telescope() then
      handle = M.pick(pick_opts())
      fetch(tabs[active], refresh_now)
    else
      -- vim.ui.select shows items immediately and cannot refresh, so wait for the data first
      fetch(tabs[active], function()
        M.pick(pick_opts())
      end)
    end
  end

  open()
end

---------------------------------------------------------------------------
-- Changed files
---------------------------------------------------------------------------

local STATUS = { added = "A", removed = "D", modified = "M", renamed = "R", copied = "C", changed = "M" }

function M.files()
  local s = R().session
  if not s then
    util.warn("No active review")
    return
  end
  local only_unreviewed = false
  M.pick({
    title = function()
      local parts = { R().label(s) }
      local note = R().upstream_note()
      if note ~= "" then
        parts[#parts + 1] = note
      end
      parts[#parts + 1] = R().progress_text()
      if only_unreviewed then
        parts[#parts + 1] = "showing unreviewed"
      end
      return table.concat(parts, " · ") .. ai_note()
    end,
    allow_empty = true,
    items = function()
      if not only_unreviewed then
        return s.files
      end
      return vim.tbl_filter(function(f)
        return R().review_state(f.path) ~= "reviewed"
      end, s.files)
    end,
    format = function(f)
      local c = R().counts(f.path)
      local marks = {}
      if c.threads > 0 then
        marks[#marks + 1] = "💬" .. c.threads
      end
      if c.pending > 0 then
        marks[#marks + 1] = "✎" .. c.pending
      end
      if c.findings > 0 then
        marks[#marks + 1] = "⚑" .. c.findings
      end
      return string.format(
        "%s %s %-60s +%d -%d %s",
        R().REVIEW_ICON[R().review_state(f.path) or ""] or "○",
        STATUS[f.status] or "?",
        f.path,
        f.additions,
        f.deletions,
        table.concat(marks, " ")
      )
    end,
    ordinal = function(f)
      return f.path
    end,
    preview = function(f, bufnr)
      local lines = {}
      if f.old_path and f.old_path ~= f.path then
        lines[#lines + 1] = "renamed from " .. f.old_path
      end
      vim.list_extend(lines, f.patch and util.split_lines(f.patch) or { "(binary or too large, no patch)" })
      set_preview(bufnr, lines, "diff")
    end,
    on_select = function(f)
      require("mrcritic.view").show(f.path)
    end,
    mappings = {
      ["<C-r>"] = {
        desc = "toggle reviewed",
        fn = function(f, ctx)
          R().toggle_reviewed(f.path)
          ctx.refresh()
        end,
      },
      ["<C-u>"] = {
        desc = "only unreviewed",
        no_item = true,
        fn = function(_, ctx)
          only_unreviewed = not only_unreviewed
          ctx.refresh()
        end,
      },
    },
  })
end

---------------------------------------------------------------------------
-- Threads, pending comments, AI findings
---------------------------------------------------------------------------

function M.threads()
  local s = R().session
  if not s then
    util.warn("No active review")
    return
  end
  M.pick({
    title = R().label(s) .. " · comment threads",
    items = function()
      return R().thread_roots()
    end,
    format = function(t)
      local replies = #R().thread_chain(t) - 1
      return string.format(
        "%s%s%s:%s @%s%s: %s",
        t.outdated and "[outdated] " or "",
        t.is_resolved and "[resolved] " or "",
        t.path,
        tostring(t.line or t.original_line or "?"),
        t.author,
        replies > 0 and string.format(" (+%d)", replies) or "",
        util.first_line(t.body, 80)
      )
    end,
    preview = function(t, bufnr)
      local lines = {}
      if t.diff_hunk then
        lines[#lines + 1] = "```diff"
        vim.list_extend(lines, util.split_lines(t.diff_hunk))
        lines[#lines + 1] = "```"
        lines[#lines + 1] = ""
      end
      for _, c in ipairs(R().thread_chain(t)) do
        lines[#lines + 1] = string.format("**@%s** · %s", c.author, (c.created_at or ""):sub(1, 10))
        vim.list_extend(lines, util.split_lines(c.body))
        lines[#lines + 1] = ""
      end
      set_preview(bufnr, lines, "markdown")
    end,
    on_select = function(t)
      if t.outdated then
        util.notify("Outdated thread: the line no longer exists in the diff; opening the file")
      end
      require("mrcritic.view").jump_to(t.path, t.line, t.side)
    end,
    mappings = {
      ["<C-r>"] = {
        desc = "reply",
        fn = function(t, ctx)
          ctx.close()
          require("mrcritic.comments").reply_to(t)
        end,
      },
      ["<C-z>"] = {
        desc = "resolve/unresolve",
        fn = function(t, ctx)
          require("mrcritic.comments").set_resolved(t, not t.is_resolved, ctx.refresh)
        end,
      },
    },
  })
end

function M.pending()
  local s = R().session
  if not s then
    util.warn("No active review")
    return
  end
  M.pick({
    title = R().label(s) .. " · pending comments",
    items = function()
      return s.pending
    end,
    format = function(p)
      if p.general then
        return "[general] " .. util.first_line(p.body, 100)
      end
      return string.format("%s:%d %s%s", p.path, p.line, p.source == "ai" and "⚑ " or "", util.first_line(p.body, 80))
    end,
    preview = function(p, bufnr)
      set_preview(bufnr, util.split_lines(p.body), "markdown")
    end,
    on_select = function(p)
      if p.general then
        require("mrcritic.comments").edit_pending(p)
      else
        require("mrcritic.view").jump_to(p.path, p.line, p.side)
      end
    end,
    mappings = {
      ["<C-e>"] = {
        desc = "edit",
        fn = function(p, ctx)
          ctx.close()
          require("mrcritic.comments").edit_pending(p)
        end,
      },
      ["<C-x>"] = {
        desc = "delete",
        fn = function(p, ctx)
          require("mrcritic.comments").delete_pending(p)
          if #s.pending == 0 then
            ctx.close()
          else
            ctx.refresh()
          end
        end,
      },
    },
  })
end

function M.findings()
  local s = R().session
  if not s then
    util.warn("No active review")
    return
  end
  local items = function()
    local list = R().active_findings()
    table.sort(list, function(a, b)
      if a.path ~= b.path then
        return a.path < b.path
      end
      return (a.line or 0) < (b.line or 0)
    end)
    return list
  end
  if #items() == 0 then
    util.notify("No AI recommendations" .. (require("mrcritic.ai").status() ~= "" and " yet (still running)" or ""))
    return
  end
  M.pick({
    title = R().label(s) .. " · AI recommendations",
    items = items,
    format = function(f)
      local icon = ({ error = "✗", warning = "⚑", info = "ℹ", hint = "·" })[f.severity] or "⚑"
      return string.format(
        "%s %s:%s  %s",
        icon,
        f.path,
        f.general and "-" or tostring(f.line),
        util.first_line(f.body or f.title or "", 100)
      )
    end,
    preview = function(f, bufnr)
      local lines = {
        string.format("# ⚑ %s", f.title or "AI"),
        "",
        string.format(
          "- `%s:%s` (%s)%s",
          f.path,
          f.general and "file" or tostring(f.line),
          f.side,
          f.general and " · outside the diff, goes to review summary" or ""
        ),
        string.format("- rule: %s · severity: %s", f.rule or "general", f.severity or "warning"),
        "",
      }
      vim.list_extend(lines, util.split_lines(f.body))
      if f.suggestion and f.suggestion ~= "" then
        lines[#lines + 1] = ""
        lines[#lines + 1] = "```" .. util.filetype(f.path)
        vim.list_extend(lines, util.split_lines(f.suggestion))
        lines[#lines + 1] = "```"
      end
      local file = s.by_path[f.path]
      if file and not f.general then
        lines[#lines + 1] = ""
        lines[#lines + 1] = "```diff"
        vim.list_extend(lines, util.split_lines(require("mrcritic.diff").snippet(file, f.side, f.line, 4)))
        lines[#lines + 1] = "```"
      end
      set_preview(bufnr, lines, "markdown")
    end,
    on_select = function(f)
      require("mrcritic.view").jump_to(f.path, not f.general and f.line or nil, f.side)
    end,
    mappings = {
      ["<C-a>"] = {
        desc = "accept",
        fn = function(f, ctx)
          ctx.close()
          require("mrcritic.comments").accept(f)
        end,
      },
      ["<C-x>"] = {
        desc = "dismiss",
        fn = function(f, ctx)
          require("mrcritic.comments").dismiss(f)
          if #items() == 0 then
            ctx.close()
          else
            ctx.refresh()
          end
        end,
      },
    },
  })
end

return M
