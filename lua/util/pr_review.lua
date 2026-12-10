-- PR review workflow: octo.nvim + Copilot CLI drafting into the PENDING review.
--
-- Flow:
--   <leader>op  pick PR            <leader>or  start/resume review (octo)
--   <leader>oa  Copilot drafts review comments (tmux pane / terminal split)
--   <leader>oA  same, headless in the background (auto on opening a PR in octo)
--   <leader>oR  open/reload the review with Copilot's drafts
--   <leader>or  resume → drafted comments appear inline; edit/delete them
--   <leader>os  submit (summary prefilled from Copilot's draft)
-- Copilot writes via scripts/pr-review-draft; nothing is published until submit.
local M = {}

M.script_dir = vim.fn.stdpath 'config' .. '/scripts'
M.script = M.script_dir .. '/pr-review-draft'

local function notify(msg, level)
  vim.notify(msg, level or vim.log.levels.INFO, { title = 'PR review' })
end

local function summary_path(owner, name, number)
  local state = vim.env.XDG_STATE_HOME or (vim.env.HOME .. '/.local/state')
  return string.format('%s/pr-review/%s_%s_%s.md', state, owner, name, number)
end

---Resolve the PR in context: octo buffer/review, else the current branch's PR.
---@param cb fun(pr: {number: integer, repo: string, url: string})
local function make_pr(repo, number)
  number = tonumber(number)
  return { number = number, repo = repo, url = ('https://github.com/%s/pull/%d'):format(repo, number) }
end

---PR of the current octo review / PR buffer (sync), else nil.
function M.octo_pr()
  if not package.loaded['octo'] then
    return nil
  end
  local review = require('octo.reviews').get_current_review()
  if review and review.pull_request then
    return make_pr(review.pull_request.repo, review.pull_request.number)
  end
  local buf = _G.octo_buffers and _G.octo_buffers[vim.api.nvim_get_current_buf()]
  if buf and buf:isPullRequest() then
    return make_pr(buf.repo, buf.number)
  end
  local repo, num = vim.api.nvim_buf_get_name(0):match '^octo://([^/]+/[^/]+)/pull/(%d+)'
  if repo then
    return make_pr(repo, num)
  end
end

function M.current_pr(cb)
  local octo = M.octo_pr()
  if octo then
    return cb(octo)
  end
  vim.system({ 'gh', 'pr', 'view', '--json', 'number,url' }, { text = true }, function(res)
    vim.schedule(function()
      if res.code == 0 then
        local pr = vim.json.decode(res.stdout)
        pr.repo = pr.url:match 'github%.com/([^/]+/[^/]+)/pull'
        return cb(pr)
      end
      vim.ui.input({ prompt = 'PR number or URL: ' }, function(input)
        if not input or input == '' then
          return
        end
        local repo, num = input:match 'github%.com/([^/]+/[^/]+)/pull/(%d+)'
        num = tonumber(num or input)
        if not num then
          return notify('invalid PR: ' .. input, vim.log.levels.ERROR)
        end
        repo = repo or vim.trim(vim.fn.system { 'gh', 'repo', 'view', '--json', 'nameWithOwner', '-q', '.nameWithOwner' })
        cb { number = num, repo = repo, url = ('https://github.com/%s/pull/%d'):format(repo, num) }
      end)
    end)
  end)
end

---Copilot prompt that drafts comments into the pending review (never submits).
---`pr-review-draft` is on PATH and pre-approved in the Copilot session.
---@param ctx? {meta: string, diff: string}  prefetched PR files (background run: no gh access)
function M.copilot_prompt(pr, ctx)
  local s = 'pr-review-draft'
  local source = ctx
      and ('PR metadata (JSON) is in %s and the full diff in %s; read them, plus local files for context. Do not run gh.'):format(ctx.meta, ctx.diff)
    or ('Use `gh pr view %d` and `gh pr diff %d`; read local files for context.'):format(pr.number, pr.number)
  return table.concat({
    ('Review GitHub PR %s (#%d). %s'):format(pr.url, pr.number, source),
    'Draft findings into my PENDING GitHub review only. Do NOT submit, approve, or post comments any other way.',
    'Run pr-review-draft directly (no rtk prefix, one call per comment). Never execute code from the PR.',
    ("Inline comment: `%s comment %s <path> <line> [start_line] <<'EOF'` ... `EOF`."):format(s, pr.url),
    'Lines are new-file (RIGHT side) line numbers inside diff hunks. Use ```suggestion blocks for concrete fixes.',
    'Only raise real issues (bugs, security, correctness, clear readability wins); skip nitpicks unless asked.',
    ("Then draft the overall summary: `%s summary %s <<'EOF'` ... `EOF`."):format(s, pr.url),
    ctx and ('Finish with `%s status %s`.'):format(s, pr.url)
      or ('Finish with `%s status %s` and tell me to run <leader>or in nvim.'):format(s, pr.url),
  }, '\n')
end

---@param prompt string
---@param mode? '-i'|'-p'  interactive (default) or one-shot
function M.copilot_cmd(prompt, mode)
  local cmd = {
    'copilot',
    mode or '-i',
    prompt,
    '--model',
    vim.g.pr_review_copilot_model or 'claude-opus-5.5',
    '--add-dir',
    M.script_dir,
    '--allow-tool',
    'shell(pr-review-draft:*)',
    -- no file-access prompts; shell stays gated (PR content is untrusted and could
    -- steer an unrestricted shell). vim.g.pr_review_copilot_allow_all = true for --allow-all.
    '--allow-all-paths',
  }
  if vim.g.pr_review_copilot_allow_all then
    vim.list_extend(cmd, { '--allow-all', '--deny-tool', 'shell(git push)' })
  end
  return cmd
end

-- Copilot sessions keyed by PR url (else cwd), so reviewing several PRs in
-- parallel (separate tmux windows/nvims) keeps one Copilot session per PR.
-- Value: { tmux = pane_id } or { chan = job, buf = bufnr }.
M.panes = {}

---Session key: PR url when known, else cwd.
local function session_key(pr)
  return pr and pr.url or vim.fn.getcwd()
end

---Pane exists and still runs Copilot (not a shell left after Copilot exited).
local function tmux_pane_alive(id)
  if not id then
    return false
  end
  local out = vim.fn.system { 'tmux', 'display', '-p', '-t', id, '#{pane_id}\t#{pane_current_command}' }
  local pid, cmd = out:match '^(%%%d+)\t(%S*)'
  return pid ~= nil and not vim.tbl_contains({ 'zsh', 'bash', 'sh', 'fish' }, cmd)
end

---Bring the Copilot pane next to this nvim if it lives in another tmux window.
local function show_tmux_pane(id)
  local here = vim.env.TMUX_PANE
  if here then
    local win = function(p)
      return vim.trim(vim.fn.system { 'tmux', 'display', '-p', '-t', p, '#{window_id}' })
    end
    if win(id) ~= win(here) then
      vim.fn.system { 'tmux', 'join-pane', '-h', '-l', '45%', '-s', id, '-t', here }
    end
  end
  vim.fn.system { 'tmux', 'select-pane', '-t', id }
end

---Live Copilot pane for `key`: remembered, else tagged in this tmux session
---(survives nvim restarts). key == nil: any tagged Copilot pane in nvim's window.
local function find_tmux_pane(key)
  local p = key and M.panes[key]
  if p and p.tmux and tmux_pane_alive(p.tmux) then
    return p.tmux
  end
  local args = { 'tmux', 'list-panes', '-F', '#{pane_id}\t#{@pr_review_copilot}' }
  if key then
    table.insert(args, '-s')
  elseif vim.env.TMUX_PANE then
    vim.list_extend(args, { '-t', vim.env.TMUX_PANE })
  end
  local out = vim.fn.system(args)
  if vim.v.shell_error ~= 0 then
    return nil
  end
  for line in out:gmatch '[^\n]+' do
    local id, tag = line:match '^(%%%d+)\t(.*)$'
    if id and tag ~= '' and (key == nil or tag == key) and tmux_pane_alive(id) then
      return id
    end
  end
end

---Send text to the running Copilot session for `key` (if any) and focus it.
---Newlines would submit early, so the text is sent as one line.
---@return boolean sent
local function send_to_copilot(text, key)
  text = text:gsub('\n', ' ')
  if vim.env.TMUX then
    local id = find_tmux_pane(key)
    if not id then
      return false
    end
    if key then
      M.panes[key] = { tmux = id }
    end
    vim.fn.system { 'tmux', 'send-keys', '-t', id, '-l', text }
    vim.fn.system { 'tmux', 'send-keys', '-t', id, 'Enter' }
    show_tmux_pane(id)
    return true
  end
  local p = M.panes[key or vim.fn.getcwd()]
  if not key and not p then
    for _, v in pairs(M.panes) do
      p = v
    end
  end
  if p and p.chan and vim.api.nvim_buf_is_valid(p.buf) and vim.fn.jobwait({ p.chan }, 0)[1] == -1 then
    vim.fn.chansend(p.chan, text .. '\r')
    local win = vim.fn.bufwinid(p.buf)
    if win ~= -1 then
      vim.api.nvim_set_current_win(win)
    end
    return true
  end
  return false
end

---Wrap a copilot argv so Copilot runs without the repo's GH_TOKEN/proxy while
---pr-review-draft/gh (scripts/gh shim) get them back via PR_REVIEW_*.
---@return string[] cmd, table env
local function copilot_launch(copilot_argv)
  -- tmux ignores `-e PATH=`, so set PATH via env(1) for both backends
  local cmd = { 'env' }
  for _, k in ipairs { 'GH_TOKEN', 'GITHUB_TOKEN', 'HTTPS_PROXY', 'https_proxy', 'HTTP_PROXY', 'http_proxy' } do
    vim.list_extend(cmd, { '-u', k })
  end
  table.insert(cmd, 'PATH=' .. M.script_dir .. ':' .. vim.env.PATH)
  vim.list_extend(cmd, copilot_argv)
  local gh_account = require 'util.gh_account'
  return cmd, {
    COPILOT_GITHUB_TOKEN = gh_account.token(vim.g.pr_review_copilot_user or gh_account.WORK_USER),
    PR_REVIEW_GH_TOKEN = vim.env.GH_TOKEN,
    PR_REVIEW_HTTPS_PROXY = gh_account.proxy,
  }
end

---Open Copilot CLI with a prompt: tmux split when inside tmux, else :terminal.
---Reuses the Copilot session for `key` (PR url / cwd; nil = any in this window).
---Copilot runs without GH_TOKEN/proxy, authenticated as the work account via
---COPILOT_GITHUB_TOKEN (never the repo's gh account, e.g. stargate, whose org
---policy overrides the model) and talks to the API directly;
---the scripts/gh shim re-applies the repo's token/proxy from PR_REVIEW_*.
---@param key? string
function M.open_copilot(prompt, key)
  if send_to_copilot(prompt, key) then
    return
  end
  key = key or vim.fn.getcwd()
  local cmd, env = copilot_launch(M.copilot_cmd(prompt))
  if vim.env.TMUX then
    local args = { 'tmux', 'split-window', '-h', '-l', '45%', '-P', '-F', '#{pane_id}', '-c', vim.fn.getcwd() }
    if vim.env.TMUX_PANE then
      vim.list_extend(args, { '-t', vim.env.TMUX_PANE })
    end
    for k, v in pairs(env) do
      vim.list_extend(args, { '-e', k .. '=' .. v })
    end
    vim.list_extend(args, cmd)
    local out = vim.fn.system(args)
    if vim.v.shell_error ~= 0 then
      return notify('tmux split failed: ' .. out, vim.log.levels.ERROR)
    end
    local id = vim.trim(out)
    M.panes[key] = { tmux = id }
    vim.fn.system { 'tmux', 'set-option', '-p', '-t', id, '@pr_review_copilot', key }
  else
    vim.cmd 'botright vnew'
    local chan = vim.fn.jobstart(cmd, { term = true, env = env })
    M.panes[key] = { chan = chan, buf = vim.api.nvim_get_current_buf() }
    vim.cmd.startinsert()
  end
end

---<leader>oa: ask Copilot to draft a review of the PR in context.
function M.copilot_review()
  M.current_pr(function(pr)
    M.open_copilot(M.copilot_prompt(pr), session_key(pr))
    notify(('Copilot drafting review for #%d — <leader>or to load drafts'):format(pr.number))
  end)
end

-- Background drafting: headless `copilot -p` drafts into the pending review while
-- you do something else; when done, the review opens/reloads (if you're on that
-- PR) or you get a notification (<leader>oR opens it).
-- Safety: the PR is prefetched by nvim, so Copilot gets no gh access; the only
-- shell command it may run is pr-review-draft (no --allow-all, even if set for the pane).
-- vim.g.pr_review_auto_draft = false disables the automatic run on opening a PR.
M.jobs = {} -- PR url -> running background draft
M.auto_seen = {} -- PR urls already considered this session
M.last_done = nil -- PR of the most recently finished background draft

local function state_file(pr, ext)
  local owner, name = pr.repo:match '^([^/]+)/(.+)$'
  return (summary_path(owner, name, pr.number):gsub('%.md$', ext))
end

---gh with the repo's account + proxy (same as the review pane's shim).
local function gh(args, cb)
  local env = { GH_TOKEN = vim.env.GH_TOKEN, HTTPS_PROXY = require('util.gh_account').proxy }
  vim.system(vim.list_extend({ 'gh' }, args), { text = true, env = env }, function(res)
    vim.schedule(function()
      cb(res)
    end)
  end)
end

---Open (or reload) the octo review of `pr`. Skips the reload when an octo buffer
---has unsaved edits, so a comment you're writing isn't lost.
function M.open_review(pr)
  pr = pr or M.last_done or M.octo_pr()
  if not pr then
    return notify('no PR to open', vim.log.levels.WARN)
  end
  local reviews = require 'octo.reviews'
  local current = reviews.get_current_review()
  if current and current.pull_request and current.pull_request.number == pr.number and current.pull_request.repo == pr.repo then
    for _, b in ipairs(vim.api.nvim_list_bufs()) do
      if vim.api.nvim_buf_is_loaded(b) and vim.bo[b].modified and vim.api.nvim_buf_get_name(b):match '^octo://' then
        return notify('unsaved octo comment; save it, then <leader>oR to reload drafts', vim.log.levels.WARN)
      end
    end
    reviews.close(vim.api.nvim_get_current_tabpage())
  end
  vim.cmd('Octo ' .. pr.url)
  local tries = 0
  local function resume()
    tries = tries + 1
    local b = _G.octo_buffers and _G.octo_buffers[vim.api.nvim_get_current_buf()]
    if b and b.isPullRequest and b:isPullRequest() and b.number == pr.number then
      return reviews.resume_review()
    end
    if tries < 50 then
      vim.defer_fn(resume, 200)
    else
      notify('PR buffer did not load; run <leader>or', vim.log.levels.WARN)
    end
  end
  resume()
end

local function on_draft_done(pr, res, started)
  M.jobs[pr.url] = nil
  local mins = math.floor((os.time() - started) / 60 + 0.5)
  local f = io.open(state_file(pr, '.log'), 'w')
  if f then
    f:write(res.stdout or '', '\n--- stderr ---\n', res.stderr or '')
    f:close()
  end
  if res.code ~= 0 then
    local err = vim.trim(res.stderr or ''):sub(-300)
    return notify(('Copilot draft for #%d failed (%d): %s\nlog: %s'):format(pr.number, res.code, err, state_file(pr, '.log')), vim.log.levels.ERROR)
  end
  M.last_done = pr
  local cmd, env = copilot_launch { M.script, 'status', pr.url }
  vim.system(cmd, { text = true, env = env }, function(st)
    vim.schedule(function()
      local n = select(2, ('\n' .. (st.stdout or '')):gsub('\n%S+:%d+', ''))
      local here = M.octo_pr()
      local viewing = here and here.url == pr.url
      notify(('Copilot drafted %d comment(s) for #%d in ~%dm%s'):format(n, pr.number, mins, viewing and '' or ' — <leader>oR to open'))
      if viewing then
        M.open_review(pr)
      end
    end)
  end)
end

---Draft `pr` in the background (prefetch PR, then headless Copilot).
function M.background_draft(pr)
  if M.jobs[pr.url] then
    return notify(('Copilot is already drafting #%d'):format(pr.number))
  end
  M.jobs[pr.url] = true
  local ctx = { meta = state_file(pr, '.pr.json'), diff = state_file(pr, '.diff') }
  vim.fn.mkdir(vim.fn.fnamemodify(ctx.meta, ':h'), 'p')
  local fields = 'title,body,author,baseRefName,headRefName,headRefOid,files,labels'
  gh({ 'pr', 'view', pr.url, '--json', fields }, function(meta)
    gh({ 'pr', 'diff', pr.url }, function(diff)
      if meta.code ~= 0 or diff.code ~= 0 then
        M.jobs[pr.url] = nil
        return notify('prefetch failed: ' .. vim.trim((meta.stderr or '') .. (diff.stderr or '')), vim.log.levels.ERROR)
      end
      vim.fn.writefile(vim.split(meta.stdout, '\n'), ctx.meta)
      vim.fn.writefile(vim.split(diff.stdout, '\n'), ctx.diff)
      local argv = {
        'copilot', '-p', M.copilot_prompt(pr, ctx),
        '--model', vim.g.pr_review_copilot_model or 'claude-opus-5.5',
        '--add-dir', M.script_dir,
        '--add-dir', vim.fn.fnamemodify(ctx.meta, ':h'),
        '--allow-tool', 'shell(pr-review-draft:*)',
        '--allow-all-paths',
      }
      local cmd, env = copilot_launch(argv)
      local started = os.time()
      local ok, job = pcall(vim.system, cmd, { text = true, env = env, cwd = vim.fn.getcwd() }, function(res)
        vim.schedule(function()
          on_draft_done(pr, res, started)
        end)
      end)
      if not ok then
        M.jobs[pr.url] = nil
        return notify('failed to start copilot: ' .. tostring(job), vim.log.levels.ERROR)
      end
      M.jobs[pr.url] = job
      notify(('Copilot drafting #%d in background — you will be notified'):format(pr.number))
    end)
  end)
end

---Auto-draft on opening a PR in octo: once per PR per session, only for open,
---non-draft PRs you didn't author that have no drafted comments yet.
function M.maybe_auto_draft()
  if vim.g.pr_review_auto_draft == false then
    return
  end
  local pr = M.octo_pr()
  if not pr or M.auto_seen[pr.url] or M.jobs[pr.url] then
    return
  end
  M.auto_seen[pr.url] = true
  local owner, name = pr.repo:match '^([^/]+)/(.+)$'
  gh({
    'api', 'graphql', '-f', 'o=' .. owner, '-f', 'r=' .. name, '-F', 'n=' .. pr.number,
    '-f', [[query=query($o:String!,$r:String!,$n:Int!){repository(owner:$o,name:$r){pullRequest(number:$n){
      state isDraft viewerDidAuthor reviews(last:100){nodes{viewerDidAuthor state comments{totalCount}}}}}}]],
    '-q', '.data.repository.pullRequest | [.reviews.nodes[] | select(.viewerDidAuthor)] as $m | "\\(.state) \\(.isDraft) \\(.viewerDidAuthor) \\([$m[] | select(.state == "PENDING") | .comments.totalCount] | add // 0) \\([$m[] | select(.state != "PENDING")] | length)"',
  }, function(res)
    -- skip: closed/draft PRs, your own PRs, already drafted, or already reviewed by you
    local state, draft, mine, pending, reviewed = vim.trim(res.stdout or ''):match '^(%S+) (%S+) (%S+) (%d+) (%d+)$'
    if res.code ~= 0 or state ~= 'OPEN' or draft == 'true' or mine == 'true' or tonumber(pending) > 0 or tonumber(reviewed) > 0 then
      return
    end
    M.background_draft(pr)
  end)
end

---<leader>oA: background draft for the PR in context (no auto-draft checks).
function M.background_review()
  M.current_pr(M.background_draft)
end

---<leader>oq: send file:line(s) + a question to the running Copilot session.
function M.ask_copilot()
  local mode = vim.fn.mode()
  local l1, l2 = vim.fn.line '.', vim.fn.line '.'
  if mode:match '[vV\22]' then
    l1, l2 = vim.fn.line 'v', vim.fn.line '.'
    if l1 > l2 then
      l1, l2 = l2, l1
    end
    vim.api.nvim_feedkeys(vim.keycode '<Esc>', 'nx', false)
  end
  local file = vim.fn.expand '%:.'
  local review = package.loaded['octo'] and require('octo.reviews').get_current_review()
  if review then
    local f = review.layout and review.layout:get_current_file()
    file = f and f.path or file
  end
  -- PR session when in an octo review/PR buffer; else a Copilot pane in this window
  local pr = M.octo_pr()
  local key = pr and pr.url
  local ref = l1 == l2 and ('%s:%d'):format(file, l1) or ('%s:%d-%d'):format(file, l1, l2)
  vim.ui.input({ prompt = 'Ask Copilot about ' .. ref .. ': ' }, function(q)
    if not q or q == '' then
      return
    end
    local text = ('About %s: %s (if it warrants a review comment, draft it with pr-review-draft)'):format(ref, q)
    M.open_copilot(text, key)
  end)
end

function M.draft_status()
  M.current_pr(function(pr)
    vim.system({ M.script, 'status', pr.url }, { text = true }, function(res)
      vim.schedule(function()
        notify(vim.trim(res.stdout .. res.stderr), res.code == 0 and vim.log.levels.INFO or vim.log.levels.ERROR)
      end)
    end)
  end)
end

---Patch octo: dupe-save guard, summary prefill/cleanup.
-- Soft-wrap long lines in review diff windows (vim.g.pr_review_wrap, default on).
function M.apply_wrap()
  local on = vim.g.pr_review_wrap ~= false
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    if vim.wo[win].diff then
      vim.wo[win].wrap = on
      vim.wo[win].linebreak = on
    end
  end
end

function M.toggle_wrap()
  vim.g.pr_review_wrap = vim.g.pr_review_wrap == false
  M.apply_wrap()
  notify('diff wrap ' .. (vim.g.pr_review_wrap and 'on' or 'off'))
end

function M.patch_octo()
  -- octo.nvim#323: repeated :w before the create callback returns re-creates
  -- the same new comment (id stays -1 until the async callback). Skip the
  -- save while a create is in flight.
  local ok, ob = pcall(require, 'octo.model.octo-buffer')
  if ok and ob.OctoBuffer and not ob.OctoBuffer._pr_review_patched then
    local OctoBuffer = ob.OctoBuffer
    local save = OctoBuffer.save
    OctoBuffer.save = function(self)
      for _, c in ipairs(self.commentsMetadata or {}) do
        if tonumber(c.id) == -1 and c._octo_pending then
          return notify('comment create in flight; skipped save to avoid duplicate', vim.log.levels.WARN)
        end
      end
      for _, c in ipairs(self.commentsMetadata or {}) do
        if tonumber(c.id) == -1 then
          c._octo_pending = true
          vim.defer_fn(function()
            c._octo_pending = nil
          end, 10000)
        end
      end
      return save(self)
    end
    OctoBuffer._pr_review_patched = true
  end

  -- which-key scans a buffer's maps on BufEnter, but octo sets its <localleader>
  -- maps after entering, so `,` gets no which-key trigger and a pause > timeoutlen
  -- after `,` runs the next key raw (`,A` -> append). Rescan after octo maps.
  local oku, ou = pcall(require, 'octo.utils')
  if oku and not ou._pr_review_wk_patched then
    local apply = ou.apply_mappings
    ou.apply_mappings = function(kind, bufnr, ...)
      local r = apply(kind, bufnr, ...)
      local buf = (bufnr == nil or bufnr == 0) and vim.api.nvim_get_current_buf() or bufnr
      vim.schedule(function()
        local okw, wkbuf = pcall(require, 'which-key.buf')
        if okw and vim.api.nvim_buf_is_valid(buf) then
          wkbuf.clear { buf = buf }
          if buf == vim.api.nvim_get_current_buf() then
            wkbuf.get { buf = buf }
          end
        end
      end)
      return r
    end
    ou._pr_review_wk_patched = true
  end

  -- :diffthis forces 'nowrap'; re-apply wrap to the review diff windows.
  local okf, fe = pcall(require, 'octo.reviews.file-entry')
  if okf and fe.FileEntry and not fe.FileEntry._pr_review_wrap_patched then
    local show_diff = fe.FileEntry.show_diff
    fe.FileEntry.show_diff = function(self, ...)
      local r = show_diff(self, ...)
      M.apply_wrap()
      return r
    end
    fe.FileEntry._pr_review_wrap_patched = true
  end

  -- custom octo action, bound via mappings.review_diff in the octo spec
  require('octo.mappings').pr_review_delete_comment = M.delete_comment_at_cursor

  local okr, reviews = pcall(require, 'octo.reviews')
  if okr and reviews.Review and not reviews.Review._pr_review_patched then
    local Review = reviews.Review
    local collect, submit, discard = Review.collect_submit_info, Review.submit, Review.discard
    local function path_of(self)
      local pr = self.pull_request
      return summary_path(pr.owner, pr.name, pr.number)
    end
    Review.collect_submit_info = function(self, ...)
      collect(self, ...)
      local f = path_of(self)
      if self.id ~= -1 and vim.fn.filereadable(f) == 1 and vim.bo.syntax == 'octo' then
        vim.api.nvim_buf_set_lines(0, 0, -1, false, vim.fn.readfile(f))
        vim.cmd 'normal! G'
      end
      if self.id ~= -1 and vim.bo.syntax == 'octo' then
        -- ,A/,C/,R are normal-mode only; <C-s> works while still typing the body
        local review = self
        vim.keymap.set({ 'n', 'i' }, '<C-s>', function()
          vim.cmd 'stopinsert'
          local win = vim.api.nvim_get_current_win()
          local events = { 'APPROVE', 'COMMENT', 'REQUEST_CHANGES' }
          local labels = { APPROVE = 'Approve', COMMENT = 'Comment', REQUEST_CHANGES = 'Request changes' }
          vim.ui.select(events, {
            prompt = 'Submit review',
            format_item = function(e)
              return labels[e]
            end,
          }, function(event)
            if event and vim.api.nvim_win_is_valid(win) then
              vim.api.nvim_set_current_win(win)
              review:submit(event)
            end
          end)
        end, { buffer = 0, desc = 'submit review (approve/comment/request changes)' })
      end
    end
    Review.submit = function(self, ...)
      local f = path_of(self)
      submit(self, ...)
      os.remove(f)
    end
    Review.discard = function(self, ...)
      os.remove(path_of(self))
      return discard(self, ...)
    end
    Review._pr_review_patched = true
  end
end

---<localleader>cd in a review diff buffer: octo only maps delete in the thread
---buffer, so jump into the thread at the cursor and delete your comment there
---(asks which one when several are deletable).
function M.delete_comment_at_cursor()
  local name = vim.api.nvim_buf_get_name(0)
  if name:match '^octo://.*/threads/' then
    return require('octo.commands').delete_comment()
  end
  if not require('octo.utils').in_diff_window() or not require('octo.reviews').get_current_review() then
    return notify('not in an active review diff', vim.log.levels.WARN)
  end
  require('octo.reviews.thread-panel').show_review_threads(true)
  local buffer = require('octo.utils').get_current_buffer()
  if not buffer or not vim.api.nvim_buf_get_name(0):match '/threads/' then
    return notify('no review thread on this line', vim.log.levels.WARN)
  end
  local review = require('octo.reviews').get_current_review()
  local mine = vim.tbl_filter(function(c)
    return c.viewerCanDelete and c.kind == 'PullRequestReviewComment'
  end, buffer.commentsMetadata or {})
  table.sort(mine, function(a, b) -- pending (current review) comments first
    return (review and a.reviewId == review.id and 0 or 1) < (review and b.reviewId == review.id and 0 or 1)
  end)
  local function delete(c)
    buffer:navigate_to_comment { id = c.id }
    require('octo.commands').delete_comment()
  end
  if #mine == 0 then
    return notify('no deletable comment in this thread', vim.log.levels.WARN)
  elseif #mine == 1 then
    return delete(mine[1])
  end
  vim.ui.select(mine, {
    prompt = 'Delete which comment?',
    format_item = function(c)
      local pending = review and c.reviewId == review.id and '[pending] ' or ''
      return pending .. (vim.split(vim.trim(c.body or ''), '\n')[1] or ''):sub(1, 80)
    end,
  }, function(c)
    if c then
      delete(c)
    end
  end)
end

function M.setup()
  local map = function(lhs, rhs, desc, mode)
    vim.keymap.set(mode or 'n', lhs, rhs, { desc = desc })
  end
  map('<leader>op', '<cmd>Octo pr list<CR>', 'PR: [p]ick open PR')
  map('<leader>oP', '<cmd>Octo search is:pr is:open review-requested:@me<CR>', 'PR: review-requested (@me)')
  map('<leader>oo', '<cmd>Octo pr<CR>', 'PR: [o]pen current branch PR')
  map('<leader>ok', '<cmd>Octo pr checkout<CR>', 'PR: chec[k]out')
  map('<leader>or', '<cmd>Octo review<CR>', 'Review: start/[r]esume')
  map('<leader>os', '<cmd>Octo review submit<CR>', 'Review: [s]ubmit')
  map('<leader>od', '<cmd>Octo review discard<CR>', 'Review: [d]iscard pending')
  map('<leader>oc', '<cmd>Octo review comments<CR>', 'Review: pending [c]omments')
  map('<leader>ox', '<cmd>Octo review close<CR>', 'Review: close tab')
  map('<leader>of', '<cmd>Octo pr changes<CR>', 'PR: changed [f]iles')
  map('<leader>ob', '<cmd>Octo pr browser<CR>', 'PR: open in [b]rowser')
  map('<leader>oa', M.copilot_review, 'Copilot: draft review ([a]gent)')
  map('<leader>oA', M.background_review, 'Copilot: draft review in background')
  map('<leader>oR', function()
    M.open_review()
  end, 'Review: open/reload with Copilot drafts')
  vim.api.nvim_create_autocmd('BufEnter', {
    group = vim.api.nvim_create_augroup('PrReviewAutoDraft', { clear = true }),
    pattern = 'octo://*',
    callback = function()
      vim.schedule(M.maybe_auto_draft)
    end,
  })
  map('<leader>oq', M.ask_copilot, 'Copilot: ask about line/selection', { 'n', 'x' })
  map('<leader>oi', M.draft_status, 'Review: drafted comments [i]nfo')
  map('<leader>ow', M.toggle_wrap, 'Review: toggle diff [w]rap')
end

return M
