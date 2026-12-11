-- Regression coverage for local review consistency, persistence and failures.
return function(test, eq, data_dir)
  local util = require("mrcritic.util")
  local local_provider = require("mrcritic.providers.local")

  local function wait(fn)
    local finished, err, value = false
    fn(function(e, v)
      finished, err, value = true, e, v
    end)
    assert(
      vim.wait(10000, function()
        return finished
      end),
      "provider callback timed out"
    )
    return err, value
  end

  local function value(fn)
    local err, result = wait(fn)
    assert(not err, err)
    return result
  end

  local function fixture(name, fn)
    test(name, function()
      local dir = vim.fn.tempname()
      vim.fn.mkdir(dir, "p")
      local function git(args)
        local cmd = { "git", "-C", dir }
        vim.list_extend(cmd, args)
        local res = vim.system(cmd, { text = true }):wait()
        assert(res.code == 0, res.stderr)
        return vim.trim(res.stdout or "")
      end
      git({ "init", "-q", "-b", "main" })
      git({ "config", "user.name", "tester" })
      git({ "config", "user.email", "t@t" })
      util.write_file(dir .. "/a.txt", "base\n")
      git({ "add", "." })
      git({ "commit", "-qm", "base" })
      local prov = local_provider.new({ cwd = dir })
      local file = data_dir .. "/rounds/" .. util.safe_name(prov.repo) .. "__1.json"
      local originals = { write_file = util.write_file, write_json = util.write_json, setreg = vim.fn.setreg }
      vim.fn.setreg = function()
        return 0
      end
      local ok, err = xpcall(function()
        fn(prov, dir, git, file)
      end, debug.traceback)
      util.write_file, util.write_json, vim.fn.setreg = originals.write_file, originals.write_json, originals.setreg
      vim.fn.delete(dir, "rf")
      assert(ok, err)
    end)
  end

  fixture("local binary and mode-only paths", function(p, dir, git)
    util.write_file(dir .. "/image.bin", "a\0b")
    util.write_file(dir .. "/empty", "")
    git({ "add", "." })
    git({ "commit", "-qm", "binary base" })
    util.write_file(dir .. "/image.bin", "c\0d")
    assert(vim.uv.fs_chmod(dir .. "/a.txt", 493))
    vim.fn.delete(dir .. "/empty")
    local files = value(function(cb)
      p:files(1, cb)
    end)
    local by_path = {}
    for _, f in ipairs(files) do
      by_path[f.path] = f
    end
    assert(by_path["image.bin"])
    assert(by_path["a.txt"])
    eq(by_path["empty"].status, "removed")
    eq(by_path["image.bin"].patch, nil)
    eq(by_path["a.txt"].patch, nil)
    local parsed = local_provider._parse_diff(
      "diff --git a/image.bin b/image.bin\nBinary files a/image.bin and b/image.bin differ\n"
    )
    eq(parsed[1].path, "image.bin")
  end)

  fixture("local pinned snapshot survives subsequent worktree edits", function(p, dir)
    util.write_file(dir .. "/a.txt", "version A\n")
    local pr = value(function(cb)
      p:get(1, cb)
    end)
    util.write_file(dir .. "/a.txt", "version B\n")
    local files = value(function(cb)
      p:files(1, cb, pr)
    end)
    assert(files[1].patch:find("+version A", 1, true))
    eq(
      value(function(cb)
        p:file_content(pr.head_sha, "a.txt", cb)
      end),
      "version A\n"
    )
    value(function(cb)
      p:submit_review(1, {
        commit_id = pr.head_sha,
        base_sha = pr.base_sha,
        event = "COMMENT",
        comments = { { path = "a.txt", line = 1, body = "check", side = "RIGHT" } },
      }, cb)
    end)
    local threads = value(function(cb)
      p:threads(1, cb, pr)
    end)
    eq(threads[1].outdated, false)
    local exports = vim.fn.glob(data_dir .. "/exports/" .. util.safe_name(p.repo) .. "*.md", false, true)
    assert(util.read_file(exports[1]):find("version A", 1, true))
  end)

  fixture("local threads cannot undo resolve and narrow shifted ranges", function(p, _, _, file)
    util.write_json(file, {
      rounds = {
        {
          n = 1,
          comments = {
            {
              id = "id",
              path = "a.txt",
              line = 2,
              start_line = 1,
              line_text = "target",
              body = "check",
              resolved = false,
            },
          },
        },
      },
    })
    local deferred, result
    p.files = function(_, _, cb)
      deferred = cb
    end
    p:threads(1, function(err, threads)
      assert(not err, err)
      result = threads
    end)
    value(function(cb)
      p:set_thread_resolved("id", true, cb)
    end)
    deferred(nil, { { path = "a.txt", patch = "@@ -1 +1,4 @@\n+one\n+two\n+three\n target" } })
    eq(result[1].is_resolved, true)
    eq(result[1].line, 4)
    eq(result[1].start_line, nil)
    local saved = util.read_json(file).rounds[1].comments[1]
    eq(saved.resolved, true)
    eq(saved.line, 2) -- reanchoring is read-only
    value(function(cb)
      p:set_thread_resolved("id", false, cb)
    end)
    p.files = function(_, _, cb)
      cb(nil, { { path = "a.txt", patch = "@@ -1 +1,4 @@\n+one\n+two\n+three\n target" } })
    end
    p.file_content = function(_, _, _, cb)
      cb(nil, "one\ntwo\nthree\ntarget\n")
    end
    value(function(cb)
      p:submit_review(1, { commit_id = "head", base_sha = "base", comments = {}, body = "check again" }, cb)
    end)
    local exports = vim.fn.glob(data_dir .. "/exports/" .. util.safe_name(p.repo) .. "*.md", false, true)
    local text = util.read_file(exports[1])
    assert(text:find("`a.txt:4`", 1, true))
    assert(not text:find("`a.txt:1-4`", 1, true))
  end)

  fixture("local export and store failures reach callback without adding rounds", function(p, _, _, file)
    p.endpoints = function(_, _, cb)
      cb(nil, { base = "base", head = "head", title = "test" })
    end
    p.files = function(_, _, cb)
      cb(nil, {})
    end
    local review = { commit_id = "head", event = "COMMENT", body = "summary", comments = {} }
    local write = util.write_file
    util.write_file = function(path, text)
      if path:find("/exports/", 1, true) then
        error("disk unavailable")
      end
      return write(path, text)
    end
    vim.fn.setreg = function()
      return -1 -- failure need not throw
    end
    local err = wait(function(cb)
      p:submit_review(1, review, cb)
    end)
    assert(err and err:find("export failed", 1, true))
    eq(util.read_json(file), nil)
    eq(vim.uv.fs_stat(file .. ".lock"), nil)
    util.write_file = write
    util.write_json = function()
      error("store unavailable")
    end
    err = wait(function(cb)
      p:submit_review(1, review, cb)
    end)
    assert(err and err:find("cannot save local rounds", 1, true))
    eq(vim.uv.fs_stat(file .. ".lock"), nil)
  end)

  fixture("local writers respect cross-process rounds locks", function(p, _, _, file)
    util.write_json(file, { rounds = { { n = 1, comments = { { id = "id", resolved = false } } } } })
    assert(vim.uv.fs_mkdir(file .. ".lock", 448))
    local err = wait(function(cb)
      p:set_thread_resolved("id", true, cb)
    end)
    assert(err and err:find("busy", 1, true))
    eq(util.read_json(file).rounds[1].comments[1].resolved, false)
    assert(vim.uv.fs_rmdir(file .. ".lock"))
    value(function(cb)
      p:set_thread_resolved("id", true, cb)
    end)
    eq(util.read_json(file).rounds[1].comments[1].resolved, true)
  end)

  fixture("local target descriptions are shared by list, get and endpoints", function(p, dir, git)
    local targets = require("mrcritic.providers.local.targets")
    git({ "checkout", "-qb", "feature" })
    util.write_file(dir .. "/a.txt", "branch change\n")
    git({ "commit", "-qam", "change" })
    local entries = value(function(cb)
      p:list({}, cb)
    end)
    eq(#entries, 2)
    for _, entry in ipairs(entries) do
      local ep = value(function(cb)
        p:endpoints(entry.number, cb)
      end)
      local pr = value(function(cb)
        p:get(entry.number, cb)
      end)
      eq(entry.title, ep.title)
      eq(pr.title, ep.title)
      eq(pr.head, ep.head_label)
      eq(pr.base, ep.base_label)
      assert(pr.body:find(ep.base_label, 1, true))
    end
    local unborn = targets.describe(targets.TARGET.worktree, { base = "empty" })
    eq(unborn.base_label, "empty tree")
    assert(unborn.body:find(unborn.base_label, 1, true))
  end)

  fixture("local corrupted rounds are not overwritten", function(p, _, _, file)
    util.write_file(file, "{broken json")
    local err = wait(function(cb)
      p:submit_review(1, { commit_id = "head", base_sha = "base", comments = {} }, cb)
    end)
    assert(err and err:find("cannot read local rounds", 1, true))
    eq(util.read_file(file), "{broken json")
    eq(vim.uv.fs_stat(file .. ".lock"), nil)
  end)

  fixture("local snapshot instances coalesce without sharing another process index", function(p, dir)
    util.write_file(dir .. "/a.txt", "changed\n")
    local other = local_provider.new({ cwd = dir })
    local job = require("mrcritic.job")
    local original, indexes = job.run, {}
    job.run = function(cmd, opts, cb)
      if opts and opts.env and opts.env.GIT_INDEX_FILE then
        indexes[opts.env.GIT_INDEX_FILE] = true
      end
      return original(cmd, opts, cb)
    end
    local ok, err = xpcall(function()
      local results, errors = {}, {}
      for i, prov in ipairs({ p, other }) do
        prov:snapshot_worktree(function(e, snap)
          errors[i], results[i] = e, snap
        end)
      end
      assert(vim.wait(10000, function()
        return (results[1] or errors[1]) and (results[2] or errors[2])
      end))
      assert(not errors[1] and not errors[2], vim.inspect(errors))
      eq(results[1].head, results[2].head)
      eq(util.count(indexes), 1)
      local index = next(indexes)
      assert(not index:find("/cache/shadow-", 1, true))
      -- A live lock is never removed, even on add failure.
      util.write_file(index .. ".lock", "live lock")
      local lock_err = wait(function(cb)
        p:snapshot_worktree(cb)
      end)
      assert(lock_err)
      eq(util.read_file(index .. ".lock"), "live lock")
      vim.fn.delete(index .. ".lock")
    end, debug.traceback)
    job.run = original
    assert(ok, err)
  end)

  test("mrs keeps hosted session repository pinned outside git", function()
    local picker, review = require("mrcritic.picker"), require("mrcritic.review")
    local cwd, session, pick = vim.fn.getcwd(), review.session, picker.pick
    local dir = vim.fn.tempname()
    vim.fn.mkdir(dir, "p")
    local listed, selected
    local pinned = {
      name = "github",
      repo = "other/repo",
      host = "github.com",
      viewer = function(_, cb)
        cb(nil, "you")
      end,
      list = function(self, _, cb)
        listed = self.repo
        cb(nil, { { number = 123, title = "test", author = "you" } })
      end,
    }
    review.session = { provider = pinned, number = 123, repo = pinned.repo }
    picker.pick = function(opts)
      selected = opts.items()[1]
    end
    local ok, err = xpcall(function()
      vim.cmd("cd " .. vim.fn.fnameescape(dir))
      picker.mrs()
      eq(listed, "other/repo")
      eq(selected._prov, pinned)
    end, debug.traceback)
    vim.cmd("cd " .. vim.fn.fnameescape(cwd))
    review.session, picker.pick = session, pick
    vim.fn.delete(dir, "rf")
    assert(ok, err)
  end)
end
