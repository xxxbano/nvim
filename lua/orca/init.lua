-- Browse Orca (the agent IDE) from Neovim: a list of bots, worktrees and
-- agent sessions on the left, the details of the selected one on the right.
--
-- It changes nothing in Orca, except that `m` sends the message you write to an agent.
--
--   :Orca or <leader>o   open (or return to) the browser
--   <CR>                 show details       r   refresh
--   <Tab> / <S-Tab>      next / previous    q   close
--   m                    write a message to the agent or bot; <C-s> sends it, :q drops it

local M = {}

M.config = {
  -- Not `orca`: on Linux that name can be the GNOME screen reader.
  cmd = 'orca-ide',
  list_width = 46,
  -- Newest conversation entries to show for an agent (Orca allows at most 100).
  messages = 40,
  timeout_ms = 15000,
  -- How often to refresh while the shown agent is working, or was just sent a message.
  follow_ms = 3000,
  -- Orca runtimes to read. `data` is a profile folder; without it Orca picks its default one.
  sources = { { name = 'app' } },
}
-- A background server keeps its own profile, so its agents are not in the app's lists.
if vim.env.ORCA_SERVER_DATA then table.insert(M.config.sources, { name = 'server', data = vim.env.ORCA_SERVER_DATA }) end

local ns = vim.api.nvim_create_namespace 'orca'

local STATES = {
  working = { '●', 'DiagnosticInfo' },
  blocked = { '!', 'DiagnosticWarn' },
  waiting = { '!', 'DiagnosticWarn' },
  done = { '✓', 'DiagnosticOk' },
}

-- Everything about the open browser. `items` maps a list line to what is on it.
local ui = { items = {}, list_request = 0, detail_request = 0, follow = 0 }

-- ── Running commands ─────────────────────────────────────────────────────────

---Run a command; `done` gets its result on the main loop.
local function run(argv, opts, done)
  opts = vim.tbl_extend('force', { text = true, timeout = M.config.timeout_ms }, opts)
  local ok, err = pcall(vim.system, argv, opts, vim.schedule_wrap(done))
  if not ok then vim.schedule(function() done { code = -1, stdout = '', stderr = tostring(err) } end) end
end

---Run an Orca command. `done(result)` on success, `done(nil, message, code)` on failure.
local function orca(source, args, done)
  local argv = vim.list_extend({ M.config.cmd }, args)
  table.insert(argv, '--json')
  run(argv, { env = source.data and { ORCA_USER_DATA_PATH = source.data } or nil }, function(out)
    local ok, reply = pcall(vim.json.decode, out.stdout or '', { luanil = { object = true, array = true } })
    if ok and type(reply) == 'table' then
      if reply.ok and reply.result then return done(reply.result) end
      local e = reply.error or {}
      return done(nil, e.message or 'Orca reported an error without a message', e.code)
    end
    if out.code == 124 then return done(nil, 'Orca did not answer in time') end
    local message = vim.trim(out.stderr or '')
    done(nil, message ~= '' and message or 'Orca gave an answer that is not JSON')
  end)
end

---Start several jobs, each `function(finish)`, and call `done` when all have finished.
local function all(jobs, done)
  local left = #jobs
  if left == 0 then return done() end
  for _, job in ipairs(jobs) do
    job(function()
      left = left - 1
      if left == 0 then done() end
    end)
  end
end

-- ── Text helpers ─────────────────────────────────────────────────────────────

---Split text into buffer lines, without terminal colour codes or control characters.
local function to_lines(text)
  text = text:gsub('\r\n?', '\n'):gsub('\27%[[%d;?]*%a', ''):gsub('[%z\1-\8\11-\31\127]', '')
  return vim.split(text, '\n', { plain = true })
end

local function one_line(text) return (table.concat(to_lines(text or ''), ' '):gsub('%s+', ' ')) end

local function age(ms)
  if not ms then return '' end
  local s = math.max(0, os.time() - math.floor(ms / 1000))
  if s < 60 then return 'now' end
  if s < 3600 then return math.floor(s / 60) .. 'm' end
  if s < 86400 then return math.floor(s / 3600) .. 'h' end
  return math.floor(s / 86400) .. 'd'
end

local function when(ms) return ms and ('%s (%s)'):format(os.date('%Y-%m-%d %H:%M', math.floor(ms / 1000)), age(ms)) or nil end

local function short_path(path) return path and vim.fn.fnamemodify(path, ':~') or nil end

---Cut or pad text to an exact screen width.
local function fit(text, width)
  if vim.fn.strdisplaywidth(text) > width then
    while vim.fn.strdisplaywidth(text) > width - 1 do
      text = vim.fn.strcharpart(text, 0, vim.fn.strchars(text) - 1)
    end
    text = text .. '…'
  end
  return text .. (' '):rep(width - vim.fn.strdisplaywidth(text))
end

---Collects detail lines. Fields without a value are left out.
local function page()
  local p = { lines = {} }
  function p.text(text) vim.list_extend(p.lines, to_lines(text)) end
  function p.heading(text)
    if #p.lines > 0 then table.insert(p.lines, '') end
    vim.list_extend(p.lines, { '## ' .. one_line(text), '' })
  end
  function p.field(name, value)
    if value ~= nil and value ~= '' then table.insert(p.lines, ('- **%s:** %s'):format(name, one_line(tostring(value)))) end
  end
  function p.code(text, language)
    -- Longer than any run of backticks inside, so the block cannot end early.
    local fence = '```'
    while text:find(fence, 1, true) do
      fence = fence .. '`'
    end
    table.insert(p.lines, fence .. (language or ''))
    p.text(text)
    table.insert(p.lines, fence)
  end
  return p
end

-- ── Windows ──────────────────────────────────────────────────────────────────

local function valid_win(win) return win ~= nil and vim.api.nvim_win_is_valid(win) end
local function valid_buf(buf) return buf ~= nil and vim.api.nvim_buf_is_valid(buf) end

local function set_lines(buf, lines)
  vim.bo[buf].modifiable = true
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
end

local function set_winbar(win, text) vim.wo[win][0].winbar = ' ' .. text:gsub('%%', '%%%%') end

-- ── Details ──────────────────────────────────────────────────────────────────

---Build the page for each kind of item, then call `done(page, at_end)`.
---`at_end` opens the page at its last line, where the newest message is.
local details = {}

function details.bot(item, done)
  local bot, p = item.data, page()
  p.text('# ' .. bot.name)
  p.text ''
  p.field('Agent', bot.agent)
  p.field('Paused', bot.paused and 'yes' or 'no')
  p.field('Orca', item.source.name)
  if bot.specialty then
    p.heading 'What it is for'
    p.text(bot.specialty)
  end
  orca(item.source, { 'bot', 'chats', '--bot', bot.name }, function(result, err)
    if not result then
      p.heading 'Chats'
      p.text(err)
      return done(p)
    end
    if #result.chats == 0 then
      p.heading 'Chats'
      p.text 'No open chats.'
    end
    for _, chat in ipairs(result.chats) do
      p.heading('Chat: ' .. (chat.title or chat.id))
      p.field('Last activity', when(chat.lastActivityAt))
      p.field('Last asked', chat.lastAsked)
      p.field('Last said', chat.lastSaid)
    end
    done(p)
  end)
end

function details.worktree(item, done)
  local tree, p = item.data, page()
  p.text('# ' .. item.label)
  p.text ''
  p.field('Path', short_path(tree.path))
  p.field('Branch', (tree.branch or ''):gsub('^refs/heads/', ''))
  p.field('Status', tree.workspaceStatus)
  p.field('Last activity', when(tree.lastActivityAt))
  p.field('Terminals', tree.liveTerminalCount)
  p.field('Bot', tree.bot)
  p.field('Comment', tree.comment)
  p.field('Host', tree.hostId ~= 'local' and tree.hostId or nil)
  p.field('Orca', item.source.name)
  for _, agent in ipairs(tree.agents or {}) do
    p.heading(('Agent: %s (%s)'):format(agent.conversationName or agent.taskTitle or agent.agentType or 'agent', agent.state or 'unknown'))
    p.field('Last asked', agent.botLatestRequest and agent.botLatestRequest.text or agent.prompt)
    p.field('Last said', agent.lastAssistantMessage)
  end

  local is_local = tree.workspaceKind == 'git' and tree.hostId == 'local' and vim.fn.isdirectory(tree.path) == 1
  if not is_local then return done(p) end
  local out = {}
  local function git(name, args)
    return function(finish)
      run(vim.list_extend({ 'git', '--no-optional-locks', '-C', tree.path }, args), {}, function(result)
        out[name] = result.code == 0 and result.stdout or result.stderr
        finish()
      end)
    end
  end
  all({ git('status', { 'status', '--short', '--branch' }), git('log', { 'log', '--oneline', '--no-color', '-10' }) }, function()
    p.heading 'Git status'
    p.code(vim.trim(out.status))
    p.heading 'Last commits'
    p.code(vim.trim(out.log))
    done(p)
  end)
end

function details.agent(item, done)
  local agent, p = item.data, page()
  p.text('# ' .. item.label)
  p.text ''
  p.field('Agent', ('%s (%s)'):format(agent.agent or 'unknown', agent.kind or 'unknown'))
  p.field('State', agent.state)
  p.field('Workspace', agent.repo and agent.repo .. '/' .. agent.workspace or agent.workspace)
  p.field('Updated', when(agent.updatedAt))
  p.field('Session', agent.orcaSessionId)
  p.field('Orca', item.source.name)

  -- Some terminal agents have no conversation Orca can read; show their screen instead.
  local function show_screen(reason)
    p.heading 'Conversation'
    p.text(reason)
    if not agent.terminalHandle then return done(p) end
    orca(item.source, { 'terminal', 'read', '--terminal', agent.terminalHandle, '--screen' }, function(result, err)
      p.heading 'Terminal screen'
      if result then
        p.code((table.concat(result.terminal.tail or {}, '\n'):gsub('%s+$', '')), 'text')
      else
        p.text(err)
      end
      done(p)
    end)
  end

  if not agent.orcaSessionId then return show_screen 'This agent has not reported a session to Orca yet.' end
  orca(item.source, { 'agent', 'read', agent.orcaSessionId, '--limit', tostring(M.config.messages) }, function(result, err)
    if not result then return show_screen(err) end
    if #result.entries == 0 then return show_screen 'No messages yet.' end
    if result.limited then
      p.text ''
      p.text(('_Only the newest %d entries are shown._'):format(#result.entries))
    end
    local after_tool = false
    for _, entry in ipairs(result.entries) do
      if entry.kind == 'message' then
        p.heading(entry.role == 'user' and 'Asked' or entry.role == 'assistant' and 'Said' or entry.role or 'Message')
        p.text(entry.text or '')
      else
        if not after_tool then p.text '' end
        local state = entry.state and entry.state ~= 'completed' and ' (' .. entry.state .. ')' or ''
        p.text(('- _%s: %s%s_'):format(entry.kind or 'entry', entry.name or '', state))
      end
      after_tool = entry.kind ~= 'message'
    end
    done(p, true)
  end)
end

local function open_detail_window()
  if not valid_buf(ui.detail_buf) then
    ui.detail_buf = vim.api.nvim_create_buf(false, true)
    vim.bo[ui.detail_buf].bufhidden = 'hide'
    vim.bo[ui.detail_buf].modifiable = false
    vim.bo[ui.detail_buf].filetype = 'markdown'
    vim.keymap.set('n', 'q', M.close, { buffer = ui.detail_buf, nowait = true, desc = 'Close Orca' })
    vim.keymap.set('n', 'r', M.refresh, { buffer = ui.detail_buf, nowait = true, desc = 'Refresh Orca' })
    vim.keymap.set('n', 'm', function() M.message(ui.shown_item) end, { buffer = ui.detail_buf, nowait = true, desc = 'Message this agent' })
  end
  if not valid_win(ui.detail_win) then
    ui.detail_win = vim.api.nvim_open_win(ui.detail_buf, false, { split = 'right', win = ui.list_win })
    vim.api.nvim_win_set_width(ui.list_win, M.config.list_width)
  end
  local wo = vim.wo[ui.detail_win][0]
  wo.number, wo.relativenumber, wo.signcolumn, wo.spell, wo.list = false, false, 'no', false, false
  wo.wrap, wo.linebreak, wo.conceallevel = true, true, 2
end

---Show an item in the detail window. `keep_view` leaves the scroll position alone.
local function show(item, keep_view)
  open_detail_window()
  ui.shown, ui.shown_item = item.key, item
  ui.detail_request = ui.detail_request + 1
  local request = ui.detail_request
  if not keep_view then
    set_winbar(ui.detail_win, item.label .. ' · loading…')
    set_lines(ui.detail_buf, { 'Loading…' })
  end
  details[item.kind](item, function(p, at_end)
    -- Another item was selected, or the browser was closed, while this one loaded.
    if request ~= ui.detail_request or not valid_win(ui.detail_win) then return end
    set_winbar(ui.detail_win, item.label .. (item.state and ' · ' .. item.state or ''))
    local view, at_bottom
    vim.api.nvim_win_call(ui.detail_win, function()
      view, at_bottom = vim.fn.winsaveview(), vim.fn.line 'w$' == vim.fn.line '$'
    end)
    set_lines(ui.detail_buf, p.lines)
    vim.api.nvim_win_call(ui.detail_win, function()
      -- Someone reading the end of a conversation wants to see what is added to it.
      if keep_view and not (at_end and at_bottom) then
        vim.fn.winrestview(view)
      else
        vim.cmd('normal! ' .. (at_end and 'Gzb' or 'gg'))
      end
    end)
  end)
end

-- ── List ─────────────────────────────────────────────────────────────────────

local function item_at_cursor() return ui.items[vim.api.nvim_win_get_cursor(ui.list_win)[1]] end

---Move to the next (1) or previous (-1) item, skipping headings.
local function move(step)
  local line = vim.api.nvim_win_get_cursor(ui.list_win)[1] + step
  while line >= 1 and line <= vim.api.nvim_buf_line_count(ui.list_buf) do
    if ui.items[line] then return vim.api.nvim_win_set_cursor(ui.list_win, { line, 0 }) end
    line = line + step
  end
end

---Fetch the three lists of one Orca runtime.
local function load_source(source, finish)
  local got = { source = source, errors = {} }
  local function fetch(name, args)
    return function(done)
      orca(source, args, function(result, err, code)
        got[name] = result
        if code == 'runtime_unavailable' then
          got.offline = true
        elseif err and not vim.tbl_contains(got.errors, err) then
          table.insert(got.errors, err)
        end
        done()
      end)
    end
  end
  all({
    fetch('bots', { 'bot', 'list' }),
    fetch('worktrees', { 'worktree', 'ps', '--limit', '200' }),
    fetch('agents', { 'agent', 'list' }),
  }, function() finish(got) end)
end

---Turn what the sources answered into the three sections of the list.
local function build_sections(loaded)
  local bots, worktrees, agents = { title = 'Bots' }, { title = 'Worktrees' }, { title = 'Agent sessions' }
  local function add(section, source, kind, id, item)
    item.kind, item.source, item.key = kind, source, table.concat({ source.name, kind, id }, '|')
    table.insert(section, item)
  end

  for _, got in ipairs(loaded) do
    local source, asked, bot_state = got.source, {}, {}
    for _, tree in ipairs(got.worktrees and got.worktrees.worktrees or {}) do
      for _, agent in ipairs(tree.agents or {}) do
        if agent.orcaSessionId then asked[agent.orcaSessionId] = agent.conversationName or agent.taskTitle or agent.prompt end
      end
      if tree.botHome then
        -- A bot's own folder is listed under Bots.
        bot_state[tree.bot] = { state = tree.sidebarStatus, at = tree.lastActivityAt }
      elseif not tree.isArchived then
        local label = (tree.repo and tree.repo .. '/' or '') .. (tree.displayName or tree.path)
        add(worktrees, source, 'worktree', tree.worktreeId, { label = label, state = tree.sidebarStatus, at = tree.lastActivityAt, data = tree })
      end
    end
    worktrees.truncated = worktrees.truncated or (got.worktrees and got.worktrees.truncated)

    for _, bot in ipairs(got.bots and got.bots.bots or {}) do
      local home = bot_state[bot.name] or {}
      add(bots, source, 'bot', bot.id or bot.name, { label = bot.name, state = bot.paused and 'paused' or home.state, at = home.at, data = bot })
    end

    for _, agent in ipairs(got.agents and got.agents.agents or {}) do
      local title = one_line(agent.title or asked[agent.orcaSessionId] or '')
      local place = agent.repo and agent.repo .. '/' .. agent.workspace or agent.workspace or 'agent'
      local label = (title == '' or title == place) and place or title .. ' · ' .. place
      add(agents, source, 'agent', agent.orcaSessionId or agent.paneKey, { label = label, state = agent.state, at = agent.updatedAt, data = agent })
    end
    agents.truncated = agents.truncated or (got.agents and got.agents.truncated)
  end

  for _, section in ipairs { bots, worktrees, agents } do
    table.sort(section, function(a, b)
      if (a.at or 0) ~= (b.at or 0) then return (a.at or 0) > (b.at or 0) end
      return a.key < b.key
    end)
  end
  return { bots, worktrees, agents }
end

local function render_list(loaded)
  local selected = item_at_cursor()
  local lines, marks, items = {}, {}, {}
  local width = vim.api.nvim_win_get_width(ui.list_win)
  local function add(line, group, from, to)
    table.insert(lines, line)
    if group then table.insert(marks, { #lines - 1, from or 0, to or #line, group }) end
  end

  for _, section in ipairs(build_sections(loaded)) do
    if #lines > 0 then add '' end
    add(('%s (%d%s)'):format(section.title, #section, section.truncated and '+' or ''), 'Title')
    if #section == 0 then add('  none', 'Comment') end
    for _, item in ipairs(section) do
      local glyph, group = unpack(STATES[item.state] or { '·', 'Comment' })
      local time = age(item.at)
      local text = ('  %s %s '):format(glyph, fit(one_line(item.label), math.max(10, width - 10)))
      add(text .. (' '):rep(4 - #time) .. time, group, 2, 2 + #glyph)
      table.insert(marks, { #lines - 1, #text, #lines[#lines], 'Comment' })
      items[#lines] = item
    end
  end
  for _, got in ipairs(loaded) do
    if got.offline then
      add ''
      add(('Orca %s is not running'):format(got.source.name), 'Comment')
    end
    for _, err in ipairs(got.errors) do
      add ''
      add(('Orca %s: %s'):format(got.source.name, one_line(err)), 'DiagnosticError')
    end
  end

  ui.items = items
  set_lines(ui.list_buf, lines)
  vim.api.nvim_buf_clear_namespace(ui.list_buf, ns, 0, -1)
  for _, mark in ipairs(marks) do
    vim.api.nvim_buf_set_extmark(ui.list_buf, ns, mark[1], mark[2], { end_col = mark[3], hl_group = mark[4] })
  end

  -- Stay on the same item, even if it moved; otherwise go to the first one.
  local target, first
  for line = 1, #lines do
    if items[line] then
      first = first or line
      if selected and items[line].key == selected.key then target = line end
    end
  end
  if target or first then vim.api.nvim_win_set_cursor(ui.list_win, { target or first, 0 }) end
end

-- ── Messages ─────────────────────────────────────────────────────────────────

---Find where a message to this item goes, then call `done(args)` or `done(nil, reason)`.
local function find_address(item, done)
  local data = item.data
  if item.kind == 'worktree' then return done(nil, 'Select an agent session or a bot to write to') end
  if item.kind == 'bot' then
    return orca(item.source, { 'bot', 'chats', '--bot', data.name }, function(result, err)
      for _, chat in ipairs(result and result.chats or {}) do
        if chat.home then return done { 'agent', 'send', '--id', chat.id } end
      end
      done(nil, err or data.name .. ' has no open Home chat')
    end)
  end
  if data.kind == 'chat' and data.orcaSessionId then return done { 'agent', 'send', '--id', data.orcaSessionId } end
  -- Orca takes messages by session only for chats; a terminal agent is typed to.
  if data.terminalHandle then return done { 'terminal', 'send', '--terminal', data.terminalHandle, '--enter' } end
  done(nil, 'Orca gives no way to write to this agent; it may be asleep')
end

local function has_draft() return valid_buf(ui.message_buf) and vim.trim(table.concat(vim.api.nvim_buf_get_lines(ui.message_buf, 0, -1, false), '')) ~= '' end

---Send the message in `buf`. It stays open, text and all, unless Orca accepts it.
local function send(item, buf)
  local text = vim.trim(table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), '\n'))
  if text == '' or not vim.bo[buf].modifiable then return end
  vim.cmd 'stopinsert'
  vim.bo[buf].modifiable = false -- no second send while this one is on its way
  local function failed(err)
    if valid_buf(buf) then vim.bo[buf].modifiable = true end
    vim.notify('Orca: ' .. err, vim.log.levels.ERROR)
  end
  find_address(item, function(args, reason)
    if not args then return failed(reason) end
    orca(item.source, vim.list_extend(args, { '--text=' .. text }), function(result, err, code)
      -- Without an error code Orca itself did not answer, so the message may have arrived.
      if not result then return failed(err .. (code and '' or '. The message may have been sent; check before sending again')) end
      if valid_buf(buf) then vim.api.nvim_buf_delete(buf, { force = true }) end
      vim.notify('Sent to ' .. item.label)
      if ui.shown == item.key then ui.follow = 5 end
      M.refresh()
    end)
  end)
end

---Open a small window under the details to write a message to an item.
function M.message(item)
  if valid_buf(ui.message_buf) then
    local win = vim.fn.win_findbuf(ui.message_buf)[1]
    if win then return vim.api.nvim_set_current_win(win) end
  end
  if not item then return end
  if item.kind == 'worktree' then return vim.notify('Orca: select an agent session or a bot to write to', vim.log.levels.WARN) end
  if ui.shown ~= item.key or not valid_win(ui.detail_win) then show(item) end
  local buf = vim.api.nvim_create_buf(false, true)
  ui.message_buf = buf
  vim.bo[buf].bufhidden = 'wipe'
  vim.bo[buf].filetype = 'markdown'
  local win = vim.api.nvim_open_win(buf, true, { split = 'below', win = ui.detail_win, height = 8 })
  local wo = vim.wo[win][0]
  wo.number, wo.relativenumber, wo.signcolumn, wo.wrap, wo.linebreak = false, false, 'no', true, true
  set_winbar(win, 'To ' .. item.label .. ' · Ctrl-s send  :q cancel')
  vim.keymap.set({ 'n', 'i' }, '<C-s>', function() send(item, buf) end, { buffer = buf, desc = 'Send to Orca' })
  vim.cmd 'startinsert'
end

-- ── Commands ─────────────────────────────────────────────────────────────────

---Refresh once more in a moment if there is something to wait for in the shown agent.
local function follow(item)
  if ui.follow == 0 and item.state ~= 'working' then return end
  ui.follow = math.max(0, ui.follow - 1)
  local request = ui.list_request
  vim.defer_fn(function()
    -- Any refresh or close since then has taken over.
    if request ~= ui.list_request or not valid_win(ui.list_win) then return end
    -- Do not keep asking Orca while the user is in another tab.
    if vim.api.nvim_win_get_tabpage(ui.list_win) ~= vim.api.nvim_get_current_tabpage() then return follow(item) end
    M.refresh { quiet = true }
  end, M.config.follow_ms)
end

function M.refresh(opts)
  if not valid_win(ui.list_win) then return end
  ui.list_request = ui.list_request + 1
  local request, loaded, jobs = ui.list_request, {}, {}
  if not (opts and opts.quiet) then set_winbar(ui.list_win, 'Orca · loading…') end
  for i, source in ipairs(M.config.sources) do
    table.insert(jobs, function(finish)
      load_source(source, function(got)
        loaded[i] = got
        finish()
      end)
    end)
  end
  all(jobs, function()
    if request ~= ui.list_request or not valid_win(ui.list_win) then return end
    set_winbar(ui.list_win, '⏎ details  m message  r refresh  q close')
    render_list(loaded)
    if not (ui.shown and valid_win(ui.detail_win)) then return end
    for _, item in pairs(ui.items) do
      if item.key == ui.shown then
        show(item, true)
        return follow(item)
      end
    end
  end)
end

function M.close()
  if has_draft() then
    vim.notify('Orca: a message is not sent yet; send it with Ctrl-s or drop it with :q', vim.log.levels.WARN)
    return M.message(ui.shown_item)
  end
  local tab = valid_win(ui.list_win) and vim.api.nvim_win_get_tabpage(ui.list_win)
  -- Makes answers that are still on their way be ignored.
  ui.list_request, ui.detail_request, ui.shown = ui.list_request + 1, ui.detail_request + 1, nil
  ui.shown_item, ui.follow = nil, 0
  if tab and #vim.api.nvim_list_tabpages() > 1 then
    vim.cmd(vim.api.nvim_tabpage_get_number(tab) .. 'tabclose')
  else
    -- The browser is the only tab: leave one empty window instead of quitting Neovim.
    if valid_win(ui.list_win) then
      vim.api.nvim_set_current_win(ui.list_win)
      vim.cmd 'enew'
    end
    if valid_win(ui.detail_win) then pcall(vim.api.nvim_win_close, ui.detail_win, true) end
  end
  ui.list_win, ui.detail_win = nil, nil
end

function M.open()
  if valid_win(ui.list_win) and vim.api.nvim_win_get_buf(ui.list_win) == ui.list_buf then
    vim.api.nvim_set_current_win(ui.list_win)
    return M.refresh()
  end
  if not valid_buf(ui.list_buf) then
    ui.list_buf = vim.api.nvim_create_buf(false, true)
    vim.bo[ui.list_buf].bufhidden = 'hide'
    vim.bo[ui.list_buf].modifiable = false
    vim.bo[ui.list_buf].filetype = 'orca'
    local function map(key, action, desc) vim.keymap.set('n', key, action, { buffer = ui.list_buf, nowait = true, desc = desc }) end
    map('<CR>', function()
      local item = item_at_cursor()
      if item then show(item) end
    end, 'Show details')
    map('<Tab>', function() move(1) end, 'Next item')
    map('<S-Tab>', function() move(-1) end, 'Previous item')
    map('m', function() M.message(item_at_cursor()) end, 'Message this agent')
    map('r', M.refresh, 'Refresh Orca')
    map('q', M.close, 'Close Orca')
  end

  vim.cmd 'tabnew'
  vim.bo.bufhidden = 'wipe' -- the empty buffer that comes with a new tab
  ui.list_win, ui.detail_win, ui.shown = vim.api.nvim_get_current_win(), nil, nil
  vim.api.nvim_win_set_buf(ui.list_win, ui.list_buf)
  local wo = vim.wo[ui.list_win][0]
  wo.number, wo.relativenumber, wo.signcolumn, wo.wrap, wo.list, wo.spell = false, false, 'no', false, false, false
  wo.cursorline, wo.winfixwidth = true, true
  open_detail_window()
  set_winbar(ui.detail_win, 'Details')
  set_lines(ui.detail_buf, { 'Select an item on the left and press Enter.' })
  M.refresh()
end

return M
