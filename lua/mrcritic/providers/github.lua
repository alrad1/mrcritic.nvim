-- GitHub provider on top of the `gh` CLI.
-- Every provider exposes the same interface (see providers/init.lua), so GitLab can be plugged in later.
local job = require("mrcritic.job")

local M = { name = "github", label = "PR" }

local P = { label = "PR" }
P.__index = P

---@return string|nil host, string|nil "owner/repo"
function M.parse_remote(url)
  if not url or url == "" then
    return nil
  end
  url = vim.trim(url):gsub("%.git$", ""):gsub("/$", "")
  local host, path = url:match("^[^@/]+@([^:/]+):(.+)$") -- git@github.com:owner/repo
  if not host then
    host, path = url:match("^%a[%w+.-]*://([^/]+)/(.+)$") -- https://, ssh://
    if host then
      host = host:gsub("^.*@", ""):gsub(":%d+$", "")
    end
  end
  if path then
    path = path:match("^([^/]+/[^/]+)")
  end
  return host, path
end

-- "123", "#123", "owner/repo#123", "https://github.com/owner/repo/pull/123"
---@return { number: integer, repo?: string, host?: string }|nil
function M.parse_ref(s)
  s = vim.trim(s or "")
  local n = s:match("^#?(%d+)$")
  if n then
    return { number = tonumber(n) }
  end
  local host, repo, num = s:match("^https?://([^/]+)/([^/]+/[^/]+)/pull/(%d+)")
  if host then
    return { number = tonumber(num), repo = repo, host = host }
  end
  repo, num = s:match("^([%w%._-]+/[%w%._-]+)#(%d+)$")
  if repo then
    return { number = tonumber(num), repo = repo }
  end
  return nil
end

function M.new(ctx)
  return setmetatable({ name = "github", repo = ctx.repo, host = ctx.host or "github.com", cwd = ctx.cwd }, P)
end

function M.detect(cwd, cb)
  job.json({ "gh", "repo", "view", "--json", "nameWithOwner,url" }, { cwd = cwd }, function(err, data)
    if not err and type(data) == "table" and data.nameWithOwner then
      local host = (data.url or ""):match("^https?://([^/]+)/") or "github.com"
      cb(nil, M.new({ repo = data.nameWithOwner, host = host, cwd = cwd }))
      return
    end
    local host, repo = M.parse_remote(require("mrcritic.util").git_remote(cwd))
    if not repo then
      cb("cannot detect a GitHub repository in " .. cwd .. (err and (": " .. err) or ""))
      return
    end
    cb(nil, M.new({ repo = repo, host = host, cwd = cwd }))
  end)
end

function P:repo_flag()
  if self.host ~= "github.com" then
    return self.host .. "/" .. self.repo
  end
  return self.repo
end

function P:api(args)
  local cmd = { "gh", "api" }
  if self.host ~= "github.com" then
    vim.list_extend(cmd, { "--hostname", self.host })
  end
  return vim.list_extend(cmd, args)
end

function P:web_url(number)
  return string.format("https://%s/%s/pull/%d", self.host, self.repo, number)
end

local function login(u)
  return type(u) == "table" and (u.login or u.name) or nil
end

-- JSON nulls decode to vim.NIL (userdata); indexing it would error, so nested payloads
-- are unwrapped through this guard.
local function obj(x)
  return type(x) == "table" and x or {}
end

-- GraphQL over `gh api graphql`. gh exits 0 even when the response carries an `errors` array,
-- so the payload itself is checked, not just the process status.
local function graphql(prov, query, vars, cb)
  local cmd = prov:api({ "graphql", "-f", "query=" .. query })
  for k, v in pairs(vars or {}) do
    vim.list_extend(cmd, { type(v) == "number" and "-F" or "-f", k .. "=" .. tostring(v) })
  end
  job.json(cmd, { cwd = prov.cwd }, function(err, data)
    if err then
      cb(err)
      return
    end
    local errs = obj(data).errors
    if type(errs) == "table" and type(errs[1]) == "table" then
      cb(tostring(obj(errs[1]).message or "GraphQL error"))
      return
    end
    if type(obj(data).data) ~= "table" then
      cb("empty GraphQL response")
      return
    end
    cb(nil, data.data)
  end)
end

local function paginate(self, path, cb)
  job.json(self:api({ "--paginate", "--slurp", path }), { cwd = self.cwd }, function(err, pages)
    if err then
      cb(err)
      return
    end
    local out = {}
    for _, page in ipairs(pages or {}) do
      for _, item in ipairs(page) do
        out[#out + 1] = item
      end
    end
    cb(nil, out)
  end)
end

function P:viewer(cb)
  if self._viewer then
    cb(nil, self._viewer)
    return
  end
  job.run(self:api({ "user", "--jq", ".login" }), { cwd = self.cwd }, function(err, out)
    if err then
      cb(err)
      return
    end
    self._viewer = vim.trim(out)
    cb(nil, self._viewer)
  end)
end

function P:list(opts, cb)
  opts = opts or {}
  local cmd = {
    "gh",
    "pr",
    "list",
    "--repo",
    self:repo_flag(),
    "--state",
    opts.state or "open",
    "--limit",
    tostring(opts.limit or 100),
    "--json",
    "number,title,author,headRefName,baseRefName,isDraft,reviewDecision,reviewRequests,updatedAt,url",
  }
  if opts.search and opts.search ~= "" then
    vim.list_extend(cmd, { "--search", opts.search })
  end
  job.json(cmd, { cwd = self.cwd }, function(err, data)
    if err then
      cb(err)
      return
    end
    local out = {}
    for _, pr in ipairs(data or {}) do
      local requested = {}
      for _, r in ipairs(pr.reviewRequests or {}) do
        requested[#requested + 1] = r.login or r.slug or r.name
      end
      out[#out + 1] = {
        number = pr.number,
        title = pr.title or "",
        author = login(pr.author) or "?",
        draft = pr.isDraft,
        head = pr.headRefName,
        base = pr.baseRefName,
        decision = pr.reviewDecision,
        requested = requested,
        updated_at = pr.updatedAt,
        url = pr.url,
      }
    end
    cb(nil, out)
  end)
end

function P:get(number, cb)
  job.json({
    "gh",
    "pr",
    "view",
    tostring(number),
    "--repo",
    self:repo_flag(),
    "--json",
    "number,title,body,author,headRefName,baseRefName,headRefOid,baseRefOid,url,isDraft,state,additions,deletions,changedFiles",
  }, { cwd = self.cwd }, function(err, pr)
    if err then
      cb(err)
      return
    end
    cb(nil, {
      number = pr.number,
      title = pr.title or "",
      body = pr.body or "",
      author = login(pr.author) or "?",
      head = pr.headRefName,
      base = pr.baseRefName,
      head_sha = pr.headRefOid,
      base_sha = pr.baseRefOid,
      url = pr.url,
      draft = pr.isDraft,
      state = pr.state,
      additions = pr.additions,
      deletions = pr.deletions,
      changed_files = pr.changedFiles,
    })
  end)
end

-- The PR diff is computed against the merge base, not against the tip of the base branch.
function P:merge_base(base_sha, head_sha, cb)
  job.run({ "git", "merge-base", base_sha, head_sha }, { cwd = self.cwd }, function(err, out)
    if not err and vim.trim(out) ~= "" then
      cb(nil, vim.trim(out))
      return
    end
    local path = string.format("repos/%s/compare/%s...%s", self.repo, base_sha, head_sha)
    job.run(self:api({ path, "--jq", ".merge_base_commit.sha" }), { cwd = self.cwd }, function(err2, out2)
      if err2 or vim.trim(out2) == "" then
        cb(err2 or "empty merge base")
        return
      end
      cb(nil, vim.trim(out2))
    end)
  end)
end

-- The most recently updated review comment — a lightweight probe for the background freshness check:
-- any new or edited comment moves this timestamp forward. cb(err, nil) when the PR has no comments at all.
function P:thread_activity(number, cb)
  local path = string.format("repos/%s/pulls/%d/comments?per_page=1&sort=updated&direction=desc", self.repo, number)
  job.json(self:api({ path }), { cwd = self.cwd }, function(err, items)
    if err then
      cb(err)
      return
    end
    local c = type(items) == "table" and items[1] or nil
    if type(c) ~= "table" then
      cb(nil, nil)
      return
    end
    cb(nil, { id = c.id, updated_at = c.updated_at, author = login(c.user) })
  end)
end

function P:files(number, cb)
  paginate(self, string.format("repos/%s/pulls/%d/files?per_page=100", self.repo, number), function(err, items)
    if err then
      cb(err)
      return
    end
    local out = {}
    for _, f in ipairs(items) do
      out[#out + 1] = {
        path = f.filename,
        old_path = f.previous_filename,
        status = f.status, -- added | removed | modified | renamed | copied | changed
        additions = f.additions or 0,
        deletions = f.deletions or 0,
        patch = f.patch,
      }
    end
    cb(nil, out)
  end)
end

local function encode_path(p)
  return (p:gsub("[^%w%-%._~/]", function(c)
    return string.format("%%%02X", c:byte())
  end))
end

-- Local git objects first (fast, offline), then the API.
function P:file_content(sha, path, cb)
  job.run({ "git", "cat-file", "blob", sha .. ":" .. path }, { cwd = self.cwd }, function(err, out)
    if not err then
      cb(nil, out)
      return
    end
    local api_path = string.format("repos/%s/contents/%s?ref=%s", self.repo, encode_path(path), sha)
    job.run(self:api({ "-H", "Accept: application/vnd.github.raw", api_path }), { cwd = self.cwd }, function(err2, out2)
      if err2 then
        cb(err2)
        return
      end
      cb(nil, out2)
    end)
  end)
end

local function normalize_comment(c)
  return {
    id = c.id,
    path = c.path,
    line = c.line,
    start_line = c.start_line,
    side = c.side or "RIGHT",
    original_line = c.original_line,
    body = c.body or "",
    author = login(c.user) or "?",
    created_at = c.created_at,
    updated_at = c.updated_at,
    in_reply_to = c.in_reply_to_id,
    outdated = c.line == nil,
    diff_hunk = c.diff_hunk,
    url = c.html_url,
  }
end

-- GraphQL reviewThreads payload -> { [databaseId of the thread's first comment] = { thread_id, is_resolved } }.
-- The first comment's databaseId is the id the REST API gives the thread's root comment.
function M._parse_thread_states(data)
  local out = {}
  local threads = obj(obj(obj(data).repository).pullRequest).reviewThreads
  for _, n in ipairs(obj(obj(threads).nodes)) do
    local first = obj(obj(obj(n.comments).nodes)[1])
    if type(first.databaseId) == "number" and type(n.id) == "string" then
      out[first.databaseId] = { thread_id = n.id, is_resolved = n.isResolved == true }
    end
  end
  return out
end

local THREADS_QUERY = [[query($owner: String!, $name: String!, $number: Int!) {
  repository(owner: $owner, name: $name) {
    pullRequest(number: $number) {
      reviewThreads(first: 100) {
        nodes { id isResolved comments(first: 1) { nodes { databaseId } } }
      }
    }
  }
}]]

-- Resolution state of review threads (GraphQL — REST has no concept of it).
-- Capped at the first 100 threads of a PR.
function P:thread_states(number, cb)
  local owner, name = self.repo:match("^([^/]+)/(.+)$")
  graphql(self, THREADS_QUERY, { owner = owner, name = name, number = number }, function(err, data)
    if err then
      cb(err)
      return
    end
    cb(nil, M._parse_thread_states(data))
  end)
end

function P:threads(number, cb)
  job.parallel({
    comments = function(done)
      paginate(self, string.format("repos/%s/pulls/%d/comments?per_page=100", self.repo, number), done)
    end,
    states = function(done)
      self:thread_states(number, done)
    end,
  }, function(res)
    if res.comments.err then
      cb(res.comments.err)
      return
    end
    -- resolution info is best-effort: without it threads still load, they just can't be resolved in-place
    local states = type(res.states.value) == "table" and not res.states.err and res.states.value or {}
    local out = {}
    for _, c in ipairs(res.comments.value or {}) do
      local n = normalize_comment(c)
      local st = states[c.id]
      if st then
        n.thread_id = st.thread_id
        n.is_resolved = st.is_resolved
      end
      out[#out + 1] = n
    end
    cb(nil, out)
  end)
end

---@param thread_id string GraphQL node id of the review thread
---@param cb fun(err: string|nil, is_resolved: boolean|nil)
function P:set_thread_resolved(thread_id, resolved, cb)
  local field = resolved and "resolveReviewThread" or "unresolveReviewThread"
  local mutation = string.format("mutation($id: ID!) { %s(input: {threadId: $id}) { thread { isResolved } } }", field)
  graphql(self, mutation, { id = thread_id }, function(err, data)
    if err then
      cb(err)
      return
    end
    cb(nil, obj(obj(data[field]).thread).isResolved == true)
  end)
end

function P:reply(number, comment_id, body, cb)
  local path = string.format("repos/%s/pulls/%d/comments/%s/replies", self.repo, number, tostring(comment_id))
  job.json(self:api({ "-X", "POST", path, "-f", "body=" .. body }), { cwd = self.cwd }, cb)
end

---@param review { commit_id: string, event: "APPROVE"|"REQUEST_CHANGES"|"COMMENT", body?: string, comments: table[] }
function P:submit_review(number, review, cb)
  local payload = { commit_id = review.commit_id, event = review.event }
  if review.body and review.body ~= "" then
    payload.body = review.body
  end
  if #review.comments > 0 then
    payload.comments = {}
    for _, c in ipairs(review.comments) do
      local item = { path = c.path, body = c.body, line = c.line, side = c.side }
      if c.start_line and c.start_line < c.line then
        item.start_line = c.start_line
        item.start_side = c.side
      end
      payload.comments[#payload.comments + 1] = item
    end
  end
  local path = string.format("repos/%s/pulls/%d/reviews", self.repo, number)
  job.json(self:api({ "-X", "POST", path, "--input", "-" }), { cwd = self.cwd, stdin = vim.json.encode(payload) }, cb)
end

-- Your own historical top-level review comments, used to bootstrap the learning memory.
---@param opts { scope?: "repo"|"all", limit?: integer }
function P:my_review_comments(opts, cb)
  opts = opts or {}
  self:viewer(function(err, me)
    if err then
      cb(err)
      return
    end
    local q = "is:pr reviewed-by:" .. me
    if opts.scope ~= "all" then
      q = q .. " repo:" .. self.repo
    end
    local per_page = tostring(math.min(opts.limit or 30, 100))
    job.json(
      self:api({ "-X", "GET", "search/issues", "-f", "q=" .. q, "-f", "per_page=" .. per_page, "-f", "sort=updated" }),
      { cwd = self.cwd },
      function(serr, res)
        if serr then
          cb(serr)
          return
        end
        local prs = {}
        for _, it in ipairs(res.items or {}) do
          local repo = (it.repository_url or ""):match("/repos/([^/]+/[^/]+)$") or self.repo
          prs[#prs + 1] = { repo = repo, number = it.number }
        end
        job.map_limit(prs, 4, function(pr, done)
          local path = string.format("repos/%s/pulls/%d/comments?per_page=100", pr.repo, pr.number)
          paginate(self, path, function(cerr, items)
            local mine = {}
            for _, c in ipairs(cerr and {} or items) do
              if login(c.user) == me and not c.in_reply_to_id then
                local n = normalize_comment(c)
                n.repo = pr.repo
                n.number = pr.number
                mine[#mine + 1] = n
              end
            end
            done(mine)
          end)
        end, function(results)
          local all = {}
          for _, list in ipairs(results) do
            vim.list_extend(all, list)
          end
          cb(nil, all, #prs)
        end)
      end
    )
  end)
end

return M
