-- Run: nvim --headless -u NONE -l tests/run.lua
vim.opt.rtp:prepend(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h"))

local failures, passed = 0, 0
local function test(name, fn)
  local ok, err = pcall(fn)
  if ok then
    passed = passed + 1
  else
    failures = failures + 1
    io.stderr:write("FAIL " .. name .. ": " .. tostring(err) .. "\n")
  end
end
local function eq(a, b, msg)
  if not vim.deep_equal(a, b) then
    error((msg or "") .. " expected " .. vim.inspect(b) .. " got " .. vim.inspect(a), 2)
  end
end

local tmp = vim.fn.tempname()
require("mrcritic.config").setup({ data_dir = tmp, ai = { agents = { claude = { cmd = { "echo" } } } } })

local diff = require("mrcritic.diff")
local PATCH = table.concat({
  "@@ -10,4 +10,5 @@ func foo() {",
  " a",
  "-b",
  "+B",
  "+C",
  " c",
  " d",
  "@@ -40 +41,2 @@",
  "-x",
  "+y",
  "+z",
  "\\ No newline at end of file",
}, "\n")

test("parse_patch", function()
  local h = diff.parse_patch(PATCH)
  eq(#h, 2)
  eq({ h[1].old_start, h[1].old_count, h[1].new_start, h[1].new_count }, { 10, 4, 10, 5 })
  eq({ h[2].old_start, h[2].old_count, h[2].new_start, h[2].new_count }, { 40, 1, 41, 2 })
  eq(#h[1].lines, 6)
  eq(h[1].lines[3], { kind = "+", text = "B", new = 11 })
  eq(#h[2].lines, 3)
end)

test("commentable", function()
  local c = diff.commentable(diff.parse_patch(PATCH))
  for _, l in ipairs({ 10, 11, 12, 13, 14, 41, 42 }) do
    eq(c.RIGHT[l], true, "RIGHT " .. l)
  end
  eq(c.RIGHT[15], nil)
  eq(c.LEFT[11], true)
  eq(c.LEFT[40], true)
  eq(c.LEFT[41], nil)
  local f = { hunks = diff.parse_patch(PATCH) }
  f.commentable = diff.commentable(f.hunks)
  eq(diff.nearest_commentable(f, "RIGHT", 16, 3), 14)
  eq(diff.nearest_commentable(f, "RIGHT", 30, 3), nil)
end)

test("annotate + snippet", function()
  local f = { path = "a.go", status = "modified", additions = 4, deletions = 2, hunks = diff.parse_patch(PATCH) }
  local out = diff.annotate(f)
  eq(out[1], "### a.go (modified, +4 -2)")
  eq(out[3], "R10     a")
  eq(out[4], "L11   - b")
  eq(out[5], "R11   + B")
  local sn = diff.snippet(f, "RIGHT", 12, 1)
  eq(sn, "-b\n+B\n+C\n c")
end)

test("build_input ignore + limit", function()
  local files = {
    { path = "go.sum", hunks = {} },
    { path = "a.go", hunks = diff.parse_patch(PATCH), additions = 1, deletions = 1 },
    { path = "b.go", hunks = diff.parse_patch(PATCH), additions = 1, deletions = 1 },
  }
  local text, inc, om = diff.build_input(files, { max_chars = 250, ignore = { "go%.sum$" } })
  eq(inc, { "a.go" })
  eq(om, { "go.sum (ignored)", "b.go (size limit)" })
  assert(text:find("### a.go"))
end)

test("github refs and remotes", function()
  local gh = require("mrcritic.providers.github")
  eq(gh.parse_ref("123"), { number = 123 })
  eq(gh.parse_ref("#7"), { number = 7 })
  eq(gh.parse_ref("o/r#5"), { number = 5, repo = "o/r" })
  eq(gh.parse_ref("https://github.com/o/r.nvim/pull/9/files"), { number = 9, repo = "o/r.nvim", host = "github.com" })
  eq({ gh.parse_remote("git@github.com:o/r.git") }, { "github.com", "o/r" })
  eq({ gh.parse_remote("https://github.com/o/r") }, { "github.com", "o/r" })
  eq({ gh.parse_remote("ssh://git@ghe.corp:2222/o/r.git") }, { "ghe.corp", "o/r" })
end)

test("config merge replaces lists, keeps maps", function()
  local c = require("mrcritic.config")
  local m = c._merge(c.defaults, { ai = { agents = { claude = { cmd = { "x" } } } }, keymaps = { files = false } })
  eq(m.ai.agents.claude.cmd, { "x" })
  eq(m.ai.agents.codex.cmd[1], "codex")
  eq(m.keymaps.files, false)
  eq(m.keymaps.comment, "c")
  eq(m.keymaps.back, "-")
  eq(c._merge(c.defaults, { ai = {} }).ai.agent, "claude")
end)

test("extract_json / extract_tag", function()
  local agent = require("mrcritic.ai.agent")
  eq(agent.extract_json('blah\n```json\n{"findings":[]}\n```\n'), { findings = {} })
  eq(agent.extract_json('Sure! {"findings":[{"path":"a"}]} done'), { findings = { { path = "a" } } })
  eq(agent.extract_json("nope"), nil)
  eq(agent.extract_tag("x <rules>\n## R1. a\n</rules> y", "rules"), "## R1. a")
end)

test("normalize findings", function()
  local f = { path = "a.go", hunks = diff.parse_patch(PATCH) }
  f.commentable = diff.commentable(f.hunks)
  local s = { by_path = { ["a.go"] = f } }
  local out = require("mrcritic.ai").normalize(s, {
    { path = "a.go", line = 12, title = "t", body = "b", suggestion = "X", start_line = 11 },
    { path = "b/a.go", line = 16, body = "near", suggestion = "Y" },
    { path = "a.go", line = 100, body = "far" },
    { path = "unknown.go", line = 1, body = "x" },
    { path = "a.go", line = 12, title = "t", body = "b" }, -- duplicate
  })
  eq(#out, 3)
  eq({ out[1].line, out[1].start_line, out[1].suggestion }, { 12, 11, "X" })
  eq({ out[2].line, out[2].suggestion }, { 14, nil })
  eq(out[3].general, true)
  assert(out[3].body:find("a.go:100", 1, true))
end)

test("memory record / dedupe", function()
  local mem = require("mrcritic.ai.memory")
  eq(mem.record({ { kind = "comment", body = "x" }, { kind = "imported", body = "y", external_id = "PR:1" } }), 2)
  eq(mem.record({ { kind = "imported", body = "y", external_id = "PR:1" } }), 0)
  eq(#mem.journal(), 2)
  eq(mem.undistilled_count(), 2)
end)

test("agent run with {output_file} and stdin", function()
  local cfg = require("mrcritic.config")
  cfg.setup({
    data_dir = tmp,
    ai = { agents = { t = { cmd = { "sh", "-c", 'cat > "$0"', "{output_file}" } }, s = { cmd = { "cat" } } } },
  })
  local agent = require("mrcritic.ai.agent")
  local got1, got2
  agent.run("t1", "hello-file", { agent = "t" }, function(err, out)
    got1 = err or out
  end)
  agent.run("t2", "hello-stdin", { agent = "s" }, function(err, out)
    got2 = err or out
  end)
  vim.wait(5000, function()
    return got1 ~= nil and got2 ~= nil
  end)
  eq(got1, "hello-file")
  eq(got2, "hello-stdin")
end)

test("agent label", function()
  local agent = require("mrcritic.ai.agent")
  local ai = require("mrcritic.config").get().ai
  eq(agent.label("pi"), "pi · swe-2.1") -- default spec: --model swe-2.1
  eq(agent.label("claude"), "claude") -- no --model flag
  ai.agents.lab1 = { cmd = { "x", "--model=foo-1" } }
  eq(agent.label("lab1"), "lab1 · foo-1")
  ai.agents.lab2 = { cmd = { "x", "-m", "bar" }, label = "custom name" }
  eq(agent.label("lab2"), "custom name")
  eq(agent.label("missing"), "missing")
end)

test("diff interleave", function()
  local function lines(n)
    local t = {}
    for i = 1, n do
      t[i] = "x" .. i
    end
    return t
  end
  local f = { hunks = diff.parse_patch("@@ -10,4 +10,5 @@\n a\n-b\n+B\n+C\n c") }
  local head = lines(13)
  head[11] = "B"
  head[12] = "C"
  local base = lines(12)
  base[11] = "b"
  local out, map, rpos, lpos = diff.interleave(f, head, base)
  eq(#out, 14) -- 13 head lines + 1 removed
  eq(map[11].kind, "removed")
  eq(map[11].old, 11)
  eq(map[12].kind, "added")
  eq(map[12].new, 11)
  eq(rpos[11], 12)
  eq(lpos[11], 11)
  -- pure deletion at EOF: removals stay at the end, not at the top
  local f3 = { hunks = diff.parse_patch("@@ -4,2 +3,0 @@\n-x\n-y") }
  local _, map3 = diff.interleave(f3, lines(3), lines(5))
  eq(map3[3].kind, "context")
  eq(map3[4].kind, "removed")
  eq(map3[4].old, 4)
  -- deletion at file start
  local f4 = { hunks = diff.parse_patch("@@ -1,2 +0,0 @@\n-p\n-q") }
  local _, map4 = diff.interleave(f4, lines(3), lines(5))
  eq(map4[1].kind, "removed")
  eq(map4[3].new, 1)
  -- inverse map roundtrip
  for ln, bl in pairs(rpos) do
    eq(map[bl].new, ln)
  end
end)

test("unified view render and cursor translation", function()
  local view = require("mrcritic.view")
  local review = require("mrcritic.review")
  local f = {
    path = "x.go",
    status = "modified",
    index = 1,
    additions = 2,
    deletions = 1,
    patch = "@@ -2,2 +2,3 @@\n a\n-b\n+B\n+C\n c",
  }
  f.hunks = diff.parse_patch(f.patch)
  f.commentable = diff.commentable(f.hunks)
  review.session = {
    repo = "o/r",
    number = 1,
    root = "/tmp",
    head_sha = "h",
    base_sha = "b",
    files = { f },
    by_path = { ["x.go"] = f },
    threads = {},
    pending = {},
    reviewed = {},
    dismissed = {},
    findings = {},
    content = {},
    provider = { label = "MR" },
  }
  local s = review.session
  local base, head = "z1\na\nb\nc\nz5", "z1\na\nB\nC\nc\nz5"
  view.render_unified(s, f, base, head, {})
  assert(s.view.unified == true, "unified view")
  -- z1 a b B C c z5 → bufline 3 is the removed line
  eq(vim.api.nvim_buf_line_count(s.view.buf), 7)
  vim.api.nvim_set_current_win(s.view.win)
  vim.api.nvim_win_set_cursor(s.view.win, { 3, 0 })
  local ctx = view.cursor_ctx()
  eq({ ctx.side, ctx.line }, { "LEFT", 3 })
  vim.api.nvim_win_set_cursor(s.view.win, { 4, 0 })
  ctx = view.cursor_ctx()
  eq({ ctx.side, ctx.line }, { "RIGHT", 3 })
  -- jump_to translates through the inverse map
  view.jump_to("x.go", 3, "LEFT")
  eq(vim.fn.line("."), 3)
  view.jump_to("x.go", 4, "RIGHT")
  eq(vim.fn.line("."), 5) -- RIGHT 4 is the added line C at bufline 5
  review.session = nil
end)

test("settings flag helpers", function()
  local st = require("mrcritic.settings")
  eq(st.get_flag({ "pi", "--model", "swe-2.1", "--provider", "devin" }, "--model"), "swe-2.1")
  eq(st.get_flag({ "pi", "--model=swe-2" }, "--model"), "swe-2")
  eq(st.get_flag({ "pi" }, "--model"), nil)
  -- replace existing
  local cmd = { "pi", "-p", "--model", "old", "--no-mcp" }
  st.set_flag(cmd, "--model", "new")
  eq(cmd, { "pi", "-p", "--model", "new", "--no-mcp" })
  -- append when missing
  st.set_flag(cmd, "--thinking", "max")
  eq(cmd, { "pi", "-p", "--model", "new", "--no-mcp", "--thinking", "max" })
  -- remove when nil
  st.set_flag(cmd, "--model", nil)
  eq(cmd, { "pi", "-p", "--no-mcp", "--thinking", "max" })
  -- duplicates collapse
  local dup = { "x", "--model", "a", "--model", "b" }
  st.set_flag(dup, "--model", "c")
  eq(dup, { "x", "--model", "c" })
end)

test("settings parse pi models", function()
  local st = require("mrcritic.settings")
  local out = table.concat({
    "provider      model        context  max-out  thinking  images",
    "devin         swe-2.1      262.1K   65.5K    yes       yes   ",
    "devin         swe-2-flash  262.1K   131.1K   yes       no    ",
    "openai-codex  gpt-6.1-sol  1M       128K     yes       yes   ",
  }, "\n")
  local models = st._parse_pi_models(out)
  eq(#models, 3)
  eq({ models[1].provider, models[1].id, models[1].thinking }, { "devin", "swe-2.1", true })
  eq(models[3].provider, "openai-codex")
end)

test("settings rows reflect the active agent", function()
  local st = require("mrcritic.settings")
  local ai = require("mrcritic.config").get().ai
  ai.agent = "pi"
  local rows = st.rows()
  local keys = {}
  for _, r in ipairs(rows) do
    keys[r.key or ""] = true
  end
  assert(keys.provider and keys.model and keys.thinking, "pi rows have provider/model/thinking")
  assert(keys.auto_refresh, "rows expose auto_refresh")
  ai.agent = "claude"
  rows = st.rows()
  keys = {}
  for _, r in ipairs(rows) do
    keys[r.key or ""] = true
  end
  assert(keys.model and not keys.thinking, "claude rows have model but no thinking")
end)

test("settings save / apply_saved roundtrip", function()
  local st = require("mrcritic.settings")
  local cfg = require("mrcritic.config")
  local ai = cfg.get().ai
  ai.agent = "pi"
  local spec = ai.agents.pi
  st.set_flag(spec.cmd, "--model", "swe-2-flash")
  ai.summary_language = "Kazakh"
  cfg.get().auto_refresh = true
  assert(st.save() ~= false)
  -- clobber the live config, then apply the snapshot
  cfg.setup({ data_dir = tmp })
  assert(cfg.get().ai.agent == "claude", "setup resets the agent")
  assert(cfg.get().auto_refresh == false, "setup resets auto_refresh")
  assert(st.apply_saved(), "snapshot applies")
  ai = cfg.get().ai
  eq(ai.agent, "pi")
  eq(ai.summary_language, "Kazakh")
  eq(cfg.get().auto_refresh, true)
  eq(st.get_flag(ai.agents.pi.cmd, "--model"), "swe-2-flash")
  -- reset drops the snapshot and reverts to setup() opts
  st.reset()
  ai = cfg.get().ai
  eq(ai.agent, "claude")
  eq(cfg.get().auto_refresh, false)
  eq(st.get_flag(ai.agents.pi.cmd, "--model"), "swe-2.1")
  assert(not st.has_saved())
end)

test("settings panel opens and renders", function()
  local st = require("mrcritic.settings")
  local buf, win, close = st.open()
  assert(vim.api.nvim_buf_is_valid(buf) and vim.api.nvim_win_is_valid(win))
  local text = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
  assert(text:find("Agent", 1, true) and text:find("cmd:", 1, true), "panel renders rows")
  close()
end)

test("commands complete", function()
  local c = require("mrcritic.commands")
  eq(c.complete("le", "MRCritic le"), { "learn" })
  eq(c.complete("", "MRCritic ai "), { "summary", "review", "cancel", "log", "status", "use" })
  local agents = c.complete("", "MRCritic ai use ")
  assert(vim.tbl_contains(agents, "pi") and vim.tbl_contains(agents, "claude"), "ai use completes agent names")
end)

test("counterpart", function()
  local f = { hunks = diff.parse_patch(PATCH) }
  -- before / between / after hunks
  eq(diff.counterpart(f, "RIGHT", 5), 5)
  eq(diff.counterpart(f, "RIGHT", 10), 10) -- context
  eq(diff.counterpart(f, "RIGHT", 11), nil) -- added
  eq(diff.counterpart(f, "RIGHT", 13), 12)
  eq(diff.counterpart(f, "RIGHT", 20), 19)
  eq(diff.counterpart(f, "LEFT", 19), 20)
  eq(diff.counterpart(f, "LEFT", 11), nil) -- removed
  eq(diff.counterpart(f, "RIGHT", 50), 48)
  eq(diff.counterpart(f, "LEFT", 48), 50)
  local add = { hunks = diff.parse_patch("@@ -0,0 +1,2 @@\n+a\n+b") }
  eq(diff.counterpart(add, "RIGHT", 1), nil)
end)

test("comment language follows summary language", function()
  local config = require("mrcritic.config")
  local saved = config.options
  config.setup({ data_dir = tmp, ai = { summary_language = "Russian" } })
  eq(require("mrcritic.ai").comment_language(), "Russian")
  config.setup({ data_dir = tmp, ai = { summary_language = "Russian", comment_language = "English" } })
  eq(require("mrcritic.ai").comment_language(), "English")
  config.options = saved
end)

test("style examples", function()
  local mem = require("mrcritic.ai.memory")
  mem.record({
    { kind = "comment", repo = "o/a", body = "Тут нужна проверка ошибки" },
    { kind = "imported", repo = "o/b", body = "Вынеси это в отдельную функцию" },
    { kind = "comment", repo = "o/a", body = "ok" },
    { kind = "dismissed", repo = "o/a", body = "AI: something long enough" },
  })
  eq(
    mem.style_examples("o/a", 5),
    { "Тут нужна проверка ошибки", "Вынеси это в отдельную функцию" }
  )
  eq(mem.style_examples("o/b", 1), { "Вынеси это в отдельную функцию" })
end)

test("parse graphql thread states", function()
  local gh = require("mrcritic.providers.github")
  local data = {
    repository = {
      pullRequest = {
        reviewThreads = {
          nodes = {
            { id = "PRRT_1", isResolved = true, comments = { nodes = { { databaseId = 100 } } } },
            { id = "PRRT_2", isResolved = false, comments = { nodes = { { databaseId = 200 } } } },
            { id = "PRRT_3", isResolved = false, comments = { nodes = {} } }, -- empty: skipped
          },
        },
      },
    },
  }
  local out = gh._parse_thread_states(data)
  eq(out[100], { thread_id = "PRRT_1", is_resolved = true })
  eq(out[200], { thread_id = "PRRT_2", is_resolved = false })
  assert(out[300] == nil, "no phantom entries")
  -- nulls and missing pieces don't error
  eq(gh._parse_thread_states({}), {})
  eq(gh._parse_thread_states(nil), {})
  eq(gh._parse_thread_states({ repository = vim.NIL }), {})
  eq(gh._parse_thread_states({ repository = { pullRequest = vim.NIL } }), {})
end)

test("set_resolved toggles the thread state upstream", function()
  local review = require("mrcritic.review")
  local comments = require("mrcritic.comments")
  local calls = {}
  local provider = {
    label = "PR",
    set_thread_resolved = function(_, thread_id, resolved, cb)
      calls[#calls + 1] = { thread_id = thread_id, resolved = resolved }
      cb(nil, resolved)
    end,
  }
  review.session = { provider = provider }
  local t = { id = 1, thread_id = "PRRT_x", is_resolved = false, author = "alice", body = "b" }
  comments.set_resolved(t, true)
  eq(calls[1], { thread_id = "PRRT_x", resolved = true })
  eq(t.is_resolved, true)
  comments.set_resolved(t, false)
  eq(calls[2].resolved, false)
  eq(t.is_resolved, false)
  -- a thread without a graphql id never hits the provider
  comments.set_resolved({ id = 2, author = "a", body = "b" }, true)
  eq(#calls, 2)
  -- a provider without support: same
  review.session = { provider = { label = "PR" } }
  comments.set_resolved(t, true)
  eq(#calls, 2)
  review.session = nil
end)

test("check_updates detects upstream changes exactly once", function()
  local review = require("mrcritic.review")
  local util = require("mrcritic.util")
  local head, state, calls = "sha-orig", "OPEN", 0
  local provider = {
    label = "PR",
    get = function(_, _, cb)
      calls = calls + 1
      cb(nil, { head_sha = head, state = state })
    end,
  }
  review.session = {
    provider = provider,
    repo = "o/r",
    number = 1,
    head_sha = "sha-orig",
    pr = { state = "OPEN" },
    files = {},
    by_path = {},
    threads = {},
    pending = {},
    reviewed = {},
    dismissed = {},
    findings = {},
    content = {},
  }
  local notes = {}
  local orig_notify = util.notify
  util.notify = function(msg)
    notes[#notes + 1] = msg
  end
  local function last_note()
    return notes[#notes] or ""
  end
  local function count()
    return #notes
  end

  -- nothing changed: silent
  review.check_updates()
  eq(calls, 1)
  eq(count(), 0)
  eq(review.upstream_note(), "")

  -- new commits: warned once, sticky note appears
  head = "sha-new"
  review.check_updates()
  eq(calls, 2)
  eq(count(), 1)
  assert(last_note():find("new commits", 1, true), "warns about new commits")
  assert(last_note():find("press U", 1, true), "points at the reload key (keymaps.refresh is set)")
  eq(review.upstream_note(), "↑ new commits upstream")

  -- same upstream state: not reported again
  review.check_updates()
  eq(calls, 3)
  eq(count(), 1)

  -- without the keymap the message falls back to the command name
  local km = require("mrcritic.config").get().keymaps
  local saved_refresh_key = km.refresh
  km.refresh = false
  head = "sha-keyless"
  review.check_updates()
  eq(count(), 2)
  assert(last_note():find(":MRCritic refresh", 1, true), "falls back to the command name")
  km.refresh = saved_refresh_key

  -- overlap guard: a second check while one is in flight does not hit the provider
  provider.get = function(_, _, cb)
    calls = calls + 1
    vim.defer_fn(function()
      cb(nil, { head_sha = head, state = state })
    end, 50)
  end
  review.check_updates()
  review.check_updates()
  eq(calls, 5)
  vim.wait(500, function()
    return not review.session.checking_updates
  end)
  provider.get = function(_, _, cb)
    calls = calls + 1
    cb(nil, { head_sha = head, state = state })
  end

  -- even newer commits: reported again
  head = "sha-newer"
  review.check_updates()
  eq(count(), 3)
  assert(last_note():find("new commits", 1, true))

  -- merged: state message wins over the commits one
  state = "MERGED"
  review.check_updates()
  eq(count(), 4)
  assert(last_note():find("merged", 1, true), "warns about the merge")
  assert(review.upstream_note():find("merged", 1, true), "note shows the merge")

  -- statusline carries the note
  assert(review.status():find("merged", 1, true), "status() mentions the merge")

  util.notify = orig_notify
  review.session = nil
end)

test("refresh reloads in place preserving user state", function()
  local review = require("mrcritic.review")
  local util = require("mrcritic.util")
  local P1 = "@@ -1 +1 @@\n-x\n+y"
  local P2 = "@@ -1 +1,2 @@\n-x\n+y\n+y2"
  local head = "sha2"
  local provider = {
    label = "PR",
    get = function(_, _, cb)
      cb(nil, { number = 1, head_sha = head, base_sha = "b1", state = "OPEN", title = "t", author = "a" })
    end,
    files = function(_, _, cb)
      cb(nil, {
        { path = "a.go", status = "modified", additions = 2, deletions = 1, patch = P2 },
        { path = "b.go", status = "added", additions = 1, deletions = 0, patch = "@@ -0,0 +1 @@\n+z" },
      })
    end,
    threads = function(_, _, cb)
      cb(nil, {})
    end,
    merge_base = function(_, _, _, cb)
      cb(nil, "mb2")
    end,
  }
  local old_file = { path = "a.go", status = "modified", additions = 1, deletions = 1, patch = P1, index = 1 }
  old_file.hunks = diff.parse_patch(P1)
  old_file.commentable = diff.commentable(old_file.hunks)
  review.session = {
    provider = provider,
    repo = "o/r",
    number = 1,
    root = "/tmp",
    head_sha = "sha1",
    base_sha = "mb1",
    pr = { state = "OPEN" },
    files = { old_file },
    by_path = { ["a.go"] = old_file },
    threads = {},
    pending = { { id = "p1", head_sha = "sha1", path = "a.go", line = 1, body = "draft" } },
    reviewed = { ["a.go"] = util.hash("" .. "\0" .. "modified" .. "\0" .. P1) },
    dismissed = { d1 = true },
    findings = { { id = "f1", path = "a.go", line = 1, body = "x" } },
    summary = "old summary",
    content = { stale = "cache" },
    upstream = { head_sha = "sha2", state = "OPEN" },
  }
  local s = review.session
  eq(review.review_state("a.go"), "reviewed")

  review.refresh({ auto = true })

  eq(s.head_sha, "sha2")
  eq(s.base_sha, "mb2")
  eq(#s.files, 2)
  assert(s.by_path["b.go"], "new file indexed")
  assert(s.by_path["a.go"].hunks, "patches reparsed")
  eq(s.upstream, nil)
  eq(s.summary, nil)
  eq(s.findings, {})
  eq(s.content, {})
  eq(s.reloading, false)
  -- user state survives
  eq(#s.pending, 1)
  eq(s.dismissed.d1, true)
  eq(review.review_state("a.go"), "changed") -- patch hash no longer matches
  assert(review.review_state("b.go") == nil, "new file unreviewed")

  -- manual mode without a view falls back to the files picker
  local picker = require("mrcritic.picker")
  local orig_files = picker.files
  local picked = false
  picker.files = function()
    picked = true
  end
  review.refresh()
  assert(picked, "manual refresh without a view opens the files picker")
  picker.files = orig_files

  -- auto_refresh wiring: a detected divergence reloads without any keypress
  local cfg = require("mrcritic.config").get()
  cfg.auto_refresh = true
  head = "sha3"
  local notes = {}
  local orig_notify = util.notify
  util.notify = function(msg)
    notes[#notes + 1] = msg
  end
  review.check_updates()
  util.notify = orig_notify
  eq(s.head_sha, "sha3")
  assert(notes[1] and notes[1]:find("reloading", 1, true), "auto reload announced")
  cfg.auto_refresh = false

  review.session = nil
end)

test("check_updates picks up comment activity", function()
  local review = require("mrcritic.review")
  local util = require("mrcritic.util")
  local threads = {
    { id = 1, author = "alice", body = "first", updated_at = "2024-01-01T10:00:00Z" },
  }
  local activity = { id = 1, updated_at = "2024-01-01T10:00:00Z", author = "alice" }
  local threads_calls = 0
  local provider = {
    label = "PR",
    get = function(_, _, cb)
      cb(nil, { head_sha = "sha", state = "OPEN" })
    end,
    thread_activity = function(_, _, cb)
      cb(nil, activity)
    end,
    threads = function(_, _, cb)
      threads_calls = threads_calls + 1
      cb(nil, vim.deepcopy(threads))
    end,
    viewer = function(_, cb)
      cb(nil, "me")
    end,
  }
  review.session = {
    provider = provider,
    repo = "o/r",
    number = 1,
    head_sha = "sha",
    pr = { state = "OPEN" },
    files = {},
    by_path = {},
    threads = vim.deepcopy(threads),
    threads_sig = "2024-01-01T10:00:00Z",
    pending = {},
    reviewed = {},
    dismissed = {},
    findings = {},
    content = {},
  }
  local notes = {}
  local orig_notify = util.notify
  util.notify = function(msg)
    notes[#notes + 1] = msg
  end

  -- probe timestamp == baseline: nothing happens
  review.check_updates()
  eq(threads_calls, 0)
  eq(#notes, 0)

  -- a new comment by someone else: threads reloaded, reported once with the author
  activity = { id = 2, updated_at = "2024-01-02T10:00:00Z", author = "alice" }
  threads[#threads + 1] = { id = 2, author = "alice", body = "reply", updated_at = "2024-01-02T10:00:00Z" }
  review.check_updates()
  eq(threads_calls, 1)
  eq(#notes, 1)
  assert(notes[1]:find("1 new comment", 1, true), "reports the new comment, got: " .. notes[1])
  assert(notes[1]:find("@alice", 1, true), "mentions the author")
  eq(review.session.threads_sig, "2024-01-02T10:00:00Z")

  -- same upstream state: not reported again
  review.check_updates()
  eq(threads_calls, 1)
  eq(#notes, 1)

  -- my own comment (posted from the browser): reloaded for correctness but not reported
  activity = { id = 3, updated_at = "2024-01-03T10:00:00Z", author = "me" }
  threads[#threads + 1] = { id = 3, author = "me", body = "mine", updated_at = "2024-01-03T10:00:00Z" }
  review.check_updates()
  eq(threads_calls, 2)
  eq(#notes, 1)
  eq(#review.session.threads, 3)

  -- an edited comment by someone else
  activity = { id = 2, updated_at = "2024-01-04T10:00:00Z", author = "alice" }
  threads[2].updated_at = "2024-01-04T10:00:00Z"
  review.check_updates()
  eq(threads_calls, 3)
  eq(#notes, 2)
  assert(notes[2]:find("edited", 1, true), "reports the edit, got: " .. notes[2])

  -- provider without the probe: no activity checks, no errors
  review.session.provider = { label = "PR", get = provider.get }
  review.check_updates()
  eq(threads_calls, 3)

  util.notify = orig_notify
  review.session = nil
end)

-- every module loads
for _, m in ipairs({
  "mrcritic",
  "mrcritic.review",
  "mrcritic.view",
  "mrcritic.picker",
  "mrcritic.comments",
  "mrcritic.keymaps",
  "mrcritic.health",
  "mrcritic.providers",
  "mrcritic.providers.gitlab",
}) do
  test("require " .. m, function()
    require(m)
  end)
end

vim.fn.delete(tmp, "rf")
print(string.format("%d passed, %d failed", passed, failures))
os.exit(failures == 0 and 0 or 1)
