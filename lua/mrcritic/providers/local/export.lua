local job = require("mrcritic.job")
local util = require("mrcritic.util")
local config = require("mrcritic.config")
local rounds = require("mrcritic.providers.local.rounds")
local diff = require("mrcritic.providers.local.diff")
local targets = require("mrcritic.providers.local.targets")
local M = {}

-- Keep two surrounding lines on either side of an inline comment.
local CONTEXT_RADIUS = 2

-- Context lines around the commented line, read from the reviewed snapshot.
local function capture_context(self, commit, base, comments, cb)
  local cache = {}
  local function content_at(sha, path, done)
    local key = sha .. ":" .. path
    if cache[key] ~= nil then
      done(cache[key])
      return
    end
    self:file_content(sha, path, function(err, out)
      cache[key] = not err and out or false
      done(cache[key])
    end)
  end
  job.map_limit(comments, 3, function(c, done)
    if c._outdated then
      done(c) -- preserve the frozen context rather than sampling an unrelated line
      return
    end
    local sha = c.side == "LEFT" and base or commit
    content_at(sha, c.path, function(content)
      if not content then
        done(c)
        return
      end
      local lines = util.split_lines(content)
      c.line_text = lines[c.line]
      local first = math.max(1, c.line - CONTEXT_RADIUS)
      local last = math.min(#lines, c.line + CONTEXT_RADIUS)
      local ctx = {}
      for i = first, last do
        ctx[#ctx + 1] = string.format("%4d%s %s", i, i == c.line and "→" or " ", lines[i])
      end
      c.context = table.concat(ctx, "\n")
      done(c)
    end)
  end, function()
    cb(comments)
  end)
end

M.render = require("mrcritic.providers.local.render").render

---@param review { commit_id: string, base_sha?: string, event: string, body?: string, comments: table[] }
function M.submit(self, number, review, cb)
  local notice
  rounds.edit(self, number, function(rounds, done)
    local function load(eerr, ep)
      if eerr then
        done(eerr)
        return
      end
      self:viewer(function(_, me)
        local comments = vim.deepcopy(review.comments or {})
        -- open items from previous rounds; they get fresh line context too,
        -- since the export must be self-contained
        local carry = {}
        for _, round in ipairs(rounds) do
          for _, c in ipairs(round.comments or {}) do
            if not c.resolved then
              carry[#carry + 1] = vim.tbl_extend("force", vim.deepcopy(c), { round = round.n })
            end
          end
        end
        -- Reanchor immutable original positions against exactly the reviewed diff,
        -- not a newer worktree snapshot.
        self:files(number, function(ferr, files)
          if ferr then
            done(ferr)
            return
          end
          if type(files) == "table" then
            local by_path = {}
            for _, f in ipairs(files) do
              by_path[f.path] = f
            end
            for _, c in ipairs(carry) do
              local pos = diff.reanchor(c, by_path[c.path])
              if pos then
                diff.move_anchor(c, pos)
              else
                c._outdated = true
              end
            end
          end
          local all = vim.list_extend(vim.deepcopy(carry), comments)
          capture_context(self, review.commit_id, ep.base, all, function()
            local ok, failure = pcall(function()
              local carry_ctx = vim.list_slice(all, 1, #carry)
              local enriched = vim.list_slice(all, #carry + 1)
              local text = M.render({
                round = #rounds + 1,
                event = review.event or "COMMENT",
                target = ep.title,
                summary = review.body,
                carry = carry_ctx,
                fresh = enriched,
              })

              local dir = config.get().data_dir .. "/exports"
              local file = string.format("%s/%s__%d-round%d.md", dir, util.safe_name(self.repo), number, #rounds + 1)
              local written = pcall(util.write_file, file, text)
              local clip_ok, clip_result = pcall(vim.fn.setreg, "+", text)
              local clipped = clip_ok and clip_result == 0
              pcall(vim.fn.setreg, "*", text)
              if not written and not clipped then
                done("export failed: cannot write " .. file .. " and clipboard unavailable")
                return
              end

              local round = {
                n = #rounds + 1,
                submitted_at = os.time(),
                tree = review.commit_id,
                event = review.event or "COMMENT",
                summary = review.body or "",
                comments = {},
              }
              for _, c in ipairs(enriched) do
                round.comments[#round.comments + 1] = {
                  id = c.id or util.uid(),
                  path = c.path,
                  line = c.line,
                  start_line = c.start_line,
                  side = c.side,
                  body = c.body,
                  line_text = c.line_text,
                  context = c.context,
                  author = me or "you",
                  created_at = round.submitted_at,
                  resolved = false,
                }
              end
              rounds[#rounds + 1] = round

              local where = clipped and "copied to the clipboard — paste it to your agent"
                or (written and ("written to " .. file .. " (clipboard unavailable)"))
                or "export failed"
              notice = "Review feedback round " .. round.n .. ": " .. where
              done(nil, nil, rounds)
            end)
            if not ok then
              done("cannot submit local review: " .. tostring(failure))
            end
          end)
        end, ep)
      end)
    end
    if review.base_sha then
      load(nil, {
        base = review.base_sha,
        head = review.commit_id,
        title = review.title or targets.describe(number).title,
      })
    else
      self:endpoints(number, function(err, ep)
        if ep then
          ep.head = review.commit_id
        end
        load(err, ep)
      end)
    end
  end, function(err)
    if not err and notice then
      util.notify(notice)
    end
    cb(err)
  end)
end

return M
