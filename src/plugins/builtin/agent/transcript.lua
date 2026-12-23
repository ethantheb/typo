-- What the agent sent, kept as the pane shows it. A log holds a conversation's
-- entries, its tool calls by id and its commands' output: the pane's state is
-- the root's (the user's conversation), each subagent has one of its own
-- (`s.subs`, by its session's id), its card an entry of its parent's. All of it
-- comes from another program: sizes are capped and types checked here, so what
-- draws it can rely on them

local format = string.format
local exact = require("exact")

local M = {}

-- A command's output kept (its end)
local TERMINAL_KEEP = 256 * 1024
-- A subagent's entries kept (its latest), and the subagents of a conversation
local SUB_ENTRIES_MAX = 400
local SUBS_MAX = 64
-- The ones past SUBS_MAX at once: known, so what they ask is asked, not shown
local EXTRA_SUBS_MAX = 4096
-- The longest name, role and id taken for one
local SUB_TITLE_MAX = 200
-- The longest summary, notice or error text kept
local NOTE_MAX = 16 * 1024
-- What the messages, diffs, results and output of a conversation and its
-- subagents may take together (the plugin's memory limit is 512 MB, and a
-- message is decoded in it): past it the oldest are let go
local BULK_KEEP = 64 * 1024 * 1024
-- The longest command kept of a call let go
local COMMAND_KEEP = 2000

M.GONE_NOTE = "(no longer kept, as the conversation is long)"

-- A tool call's title on one line, at most this many characters
M.TITLE_CHARS = 100

-- --- Text ----------------------------------------------------------------------

-- A value from the agent as text: a string as it is, anything else ""
function M.text_of(value)
  return type(value) == "string" and value or ""
end
local text_of = M.text_of

-- A value from the agent as a list: a table as it is, anything else empty
function M.list_of(value)
  return type(value) == "table" and value or {}
end
local list_of = M.list_of

-- A text cut to at most `bytes`, at a character's start
function M.cut_text(text, bytes)
  local at = math.min(bytes, #text)
  while at > 0 and (text:byte(at + 1) or 0) >= 0x80 and text:byte(at + 1) < 0xC0 do
    at = at - 1
  end
  return text:sub(1, at)
end
local cut_text = M.cut_text

-- A text's first line, cut with "…" past `chars` (TITLE_CHARS by default)
-- at a character's start
function M.one_line(text, chars)
  chars = chars or M.TITLE_CHARS
  local whole = tostring(text or "")
  local line = whole:match("^[^\n]*") or ""
  local cut = line ~= whole
  if #line > chars then
    line = cut_text(line, chars)
    cut = true
  end
  return cut and (line .. "…") or line
end
local one_line = M.one_line

-- The last `count` lines of a text, and how many came before them
function M.last_lines(text, count)
  local lines = {}
  for line in (text .. "\n"):gmatch("([^\n]*)\n") do
    lines[#lines + 1] = line
  end
  while #lines > 0 and lines[#lines] == "" do
    lines[#lines] = nil
  end
  local first = math.max(1, #lines - count + 1)
  return table.concat(lines, "\n", first), first - 1
end

-- The first `count` lines of a text, and whether there are more
function M.first_lines(text, count)
  local at = 0
  for _ = 1, count do
    at = text:find("\n", at + 1, true)
    if not at then
      return text, false
    end
  end
  return text:sub(1, at - 1), true
end

-- A path inside the project, relative to it (the project's own folder, not
-- one whose name starts the same)
function M.relative(s, path)
  if type(path) ~= "string" then
    return ""
  end
  local root = (s.root or ""):gsub("[/\\]+$", "")
  local inside = root ~= "" and path:sub(1, #root):lower() == root:lower()
  local after = path:sub(#root + 1, #root + 1)
  if inside and (after == "\\" or after == "/") then
    return path:sub(#root + 2)
  end
  return path
end

-- A content block's text (an agent may send images and resources too)
function M.block_text(block)
  if type(block) ~= "table" then
    return ""
  elseif block.type == "text" then
    return text_of(block.text)
  elseif block.type == "resource_link" then
    local uri = text_of(block.uri)
    local name = type(block.name) == "string" and block.name or uri
    return format("[%s](%s)", name, uri)
  elseif block.type == "resource" and type(block.resource) == "table" then
    local resource = block.resource
    if type(resource.text) == "string" then
      return resource.text
    end
    return "[" .. tostring(resource.uri) .. "]"
  end
  return "[" .. tostring(block.type) .. "]"
end
local block_text = M.block_text

-- The text of a content that is a block or a list of them
local function content_text(content)
  if type(content) ~= "table" then
    return ""
  elseif content.type ~= nil then
    return block_text(content)
  end
  local parts = {}
  for _, block in ipairs(content) do
    parts[#parts + 1] = block_text(block)
  end
  return table.concat(parts, "\n\n")
end

-- A streamed message: chunks kept as parts, joined when drawn
function M.message_text(entry)
  if #entry.parts > 1 then
    entry.parts = { table.concat(entry.parts) }
  end
  return entry.parts[1] or ""
end

-- A time from the agent, in seconds since 1970: nil for anything but one a date
-- can be made of (up to 2100)
function M.time_of(value)
  local at = tonumber(value)
  return at and at >= 0 and at <= 4102444800 and at or nil
end

-- A time as text, "" for one that has no date
function M.date(pattern, at)
  local ok, text = pcall(os.date, pattern, at)
  return ok and type(text) == "string" and text or ""
end

-- A time in seconds as "12s", "3m 04s" or "1h 02m"
function M.duration(secs)
  secs = math.max(math.floor(secs), 0)
  if secs < 60 then
    return format("%ds", secs)
  elseif secs < 3600 then
    return format("%dm %02ds", math.floor(secs / 60), secs % 60)
  end
  return format("%dh %02dm", math.floor(secs / 3600), math.floor(secs % 3600 / 60))
end

-- --- What a conversation keeps -------------------------------------------------

-- About what a value from the agent takes
local function size_of(value, depth)
  if type(value) == "string" then
    return #value
  elseif type(value) ~= "table" or depth > 20 then
    return 0
  end
  local size = 0
  for _, item in pairs(value) do
    size = size + 40 + size_of(item, depth + 1)
  end
  return size
end

-- Lets go of what an entry or a terminal holds, not that it was there: a
-- tool call keeps its title, its command and the files it edited
local function let_go(holder)
  holder.gone, holder.exact = true, nil
  if holder.size then -- a terminal's output
    holder.cut = holder.cut or holder.size > 0 -- more of it may still come
    holder.parts, holder.size = {}, 0
  elseif holder.parts then
    holder.parts = { M.GONE_NOTE }
  end
  if holder.content then
    local files = {}
    for _, item in ipairs(holder.content) do
      if type(item) == "table" and item.type == "diff" then
        files[#files + 1] = { type = "diff", path = item.path, gone = true }
      end
    end
    holder.content = files
  end
  if type(holder.rawInput) == "table" then
    local command = text_of(holder.rawInput.command)
    holder.rawInput = { command = #command < COMMAND_KEEP and command or nil }
  end
end

-- Notes what an entry or a terminal of any log holds now. Past BULK_KEEP
-- together, the oldest let go of theirs, but not this one, being added to, nor
-- a tool call waiting for the user
local function holds(s, holder, size)
  if not holder.bulk then
    s.holders[#s.holders + 1] = holder
  end
  s.bulk = s.bulk + size - (holder.bulk or 0)
  holder.bulk = size

  local at = 1
  while s.bulk > BULK_KEEP and at <= #s.holders do
    local oldest = s.holders[at]
    if oldest == holder or oldest.permission then
      at = at + 1
    else
      s.bulk = s.bulk - oldest.bulk
      oldest.bulk = nil
      let_go(oldest)
      table.remove(s.holders, at)
    end
  end
end

-- An entry or a terminal left its log: what it held no longer counts
local function release(s, holder)
  if not holder or not holder.bulk then
    return
  end
  for i, held in ipairs(s.holders) do
    if held == holder then
      table.remove(s.holders, i)
      break
    end
  end
  s.bulk = s.bulk - holder.bulk
  holder.bulk = nil
end

-- --- Entries -------------------------------------------------------------------

-- An empty log
function M.clear_log(log)
  log.entries, log.tools, log.terminals = {}, {}, {}
  log.messages, log.compaction = nil, nil
end

-- What a subagent's log loses with an entry that left it: nothing finds the
-- entry again by its call's, its message's or its compaction's id
local function forget(s, log, gone)
  release(s, gone)
  if gone.kind == "tool" then
    log.tools[gone.id] = nil
    if gone.terminal_id ~= nil then
      release(s, log.terminals[gone.terminal_id])
      log.terminals[gone.terminal_id] = nil
    end
  end
  local id = gone.message_id
  if id ~= nil and log.messages and log.messages[id] == gone then
    log.messages[id] = nil
  end
  if log.compaction == gone then
    log.compaction = nil
  end
end

-- Adds an entry to a log. Each has a `uid` its nodes' ids are made of, one of a
-- kind in the pane, so a widget keeps its place (a selection, a click) whatever
-- comes and goes before it
function M.add(s, log, entry)
  s.next_uid = (s.next_uid or 0) + 1
  entry.uid = s.next_uid
  local entries = log.entries
  entries[#entries + 1] = entry

  -- A subagent's log keeps its latest
  if log ~= s and #entries > SUB_ENTRIES_MAX then
    local gone = table.remove(entries, 1)
    log.trimmed = (log.trimmed or 0) + 1
    forget(s, log, gone)
  end
  return entry
end
local add = M.add

-- A chunk of the user's, the agent's or its thinking's message
function M.on_chunk(s, log, kind, update)
  local last = log.entries[#log.entries]
  local id = update.messageId
  local same = last and last.kind == kind and not last.typed
    and (id == nil or last.message_id == id)
  if not same then
    last = add(s, log, { kind = kind, parts = {}, message_id = id })
  end
  local text = block_text(update.content)
  last.parts[#last.parts + 1] = text
  holds(s, last, (last.bulk or 0) + #text)
end

-- A tool call's fields kept as they come (its own `kind` is kept as
-- tool_kind: an entry's kind says what it is)
local TOOL_FIELDS = { "title", "status", "content", "locations", "rawInput" }

function M.tool_entry(s, log, id)
  local entry = log.tools[id]
  if not entry then
    entry = add(s, log, {
      kind = "tool", id = id, title = "Tool", untitled = true, status = "pending",
    })
    log.tools[id] = entry
  end
  return entry
end

-- Takes an update of a tool call. Its parts as they were sent (`taken`, from
-- exact.take) are kept while it runs, as a prompt may ask about it by its id
-- alone
function M.merge_tool(s, entry, fields, taken)
  for _, key in ipairs(TOOL_FIELDS) do
    if fields[key] ~= nil then
      entry[key] = fields[key]
    end
  end
  if fields.title ~= nil then
    entry.untitled = nil
  end
  if type(entry.title) ~= "string" then
    entry.title = tostring(entry.title)
  end
  if type(fields.kind) == "string" then
    entry.tool_kind = fields.kind
  end

  -- Lists the cards walk, lists whatever the agent sent
  if fields.content ~= nil then
    entry.content = list_of(entry.content)
    entry.counts = nil -- of the diffs in it, counted again when shown
  end
  if fields.locations ~= nil then
    entry.locations = list_of(entry.locations)
  end

  if taken ~= nil then
    exact.note(entry, taken)
  end
  local ended = entry.exact and not M.running(entry)
  if ended then
    entry.exact = nil
  end

  if fields.content ~= nil or fields.rawInput ~= nil then
    entry.gone = nil
  elseif not ended then
    return
  end
  local size = size_of(entry.content, 0) + size_of(entry.rawInput, 0) + exact.size(entry)
  holds(s, entry, size)
end

function M.running(entry)
  return entry.status == "pending" or entry.status == "in_progress"
end

-- The lines a tool call's diffs add and remove, nil without a diff that could
-- be counted
function M.edit_counts(entry)
  if entry.counts == nil then
    local added, removed, any = 0, 0, false
    for _, item in ipairs(entry.content or {}) do
      if type(item) == "table" and item.type == "diff" then
        local more, less = typo.diff_counts(text_of(item.oldText), text_of(item.newText))
        if more then
          added, removed, any = added + more, removed + less, true
        end
      end
    end
    entry.counts = any and { added = added, removed = removed } or false
  end
  return entry.counts or nil
end

-- --- Display terminals ---------------------------------------------------------

-- A command's output as the agent streams it, by terminal id (the tool call's)
local function terminal_for(log, id)
  local t = log.terminals[id]
  if not t then
    t = { parts = {}, size = 0 }
    log.terminals[id] = t
  end
  return t
end

-- Adds output (or replaces it), keeping its last TERMINAL_KEEP bytes from a
-- line's start
local function terminal_add(s, t, data, replace)
  if replace then
    t.parts, t.size, t.cut = {}, 0, false
  end
  if type(data) ~= "string" or data == "" then
    return
  end
  t.parts[#t.parts + 1] = data
  t.size = t.size + #data
  if t.size > 2 * TERMINAL_KEEP then
    local text = table.concat(t.parts):sub(-TERMINAL_KEEP):gsub("^[^\n]*\n", "", 1)
    t.parts, t.size, t.cut = { text }, #text, true
  end
  t.gone = nil
  holds(s, t, t.size)
end

function M.terminal_text(t)
  if #t.parts > 1 then
    t.parts = { table.concat(t.parts) }
  end
  return t.parts[1] or ""
end

-- A tool call's `_meta`: its terminal, the output (whole or added) and its end
function M.on_terminal_meta(s, log, entry, meta)
  if type(meta) ~= "table" then
    return
  end

  local info = meta.terminal_info
  if type(info) == "table" and info.terminal_id ~= nil then
    entry.terminal_id = info.terminal_id
    terminal_for(log, info.terminal_id)
  end

  local whole, delta = meta.terminal_output, meta.terminal_output_delta
  if type(whole) == "table" and whole.terminal_id ~= nil then
    terminal_add(s, terminal_for(log, whole.terminal_id), whole.data, true)
  end
  if type(delta) == "table" and delta.terminal_id ~= nil then
    terminal_add(s, terminal_for(log, delta.terminal_id), delta.data, false)
  end

  local exit = meta.terminal_exit
  if type(exit) == "table" and exit.terminal_id ~= nil then
    local t = terminal_for(log, exit.terminal_id)
    t.exited = true
    t.exit_code = tonumber(exit.exit_code)
  end
end

-- A tool call's own terminal, if it runs a command
function M.terminal_of(log, entry)
  return entry.terminal_id ~= nil and log.terminals[entry.terminal_id] or nil
end

-- How a command ended if it went wrong: its exit code, else nil
function M.exit_code(log, entry)
  local t = M.terminal_of(log, entry)
  if t and t.exited and t.exit_code ~= nil and t.exit_code ~= 0 then
    return t.exit_code
  end
  return nil
end

-- --- Notices and compaction ----------------------------------------------------

local SEVERITIES = { info = true, warning = true, error = true }

function M.on_notice(s, log, u)
  add(s, log, {
    kind = "notice",
    severity = SEVERITIES[u.severity] and u.severity or "info",
    text = cut_text(text_of(u.title), NOTE_MAX),
    detail = cut_text(text_of(u.description), NOTE_MAX),
  })
end

-- The agent making room in its context: one entry from its start to its end
function M.on_compaction(s, log, u)
  local entry = log.compaction
  if not entry or entry.compaction_id ~= u.compactionId then
    entry = add(s, log, { kind = "compaction", compaction_id = u.compactionId })
    log.compaction = entry
  end
  if type(u.status) == "string" then
    entry.status = u.status
  end
  if u.summary ~= nil then
    entry.text = cut_text(type(u.summary) == "string" and u.summary
      or content_text(u.summary), NOTE_MAX)
  end
  if u.error ~= nil then
    local err = u.error
    entry.problem = type(err) == "table" and text_of(err.message) or tostring(err)
  end
end

-- --- Subagents -----------------------------------------------------------------

-- States a subagent works in
local WORKING = { running = true, requires_action = true }

function M.sub_running(sub)
  return WORKING[sub.state] == true
end

-- The subagent of a session's id, if it is one the conversation has
function M.sub_of(s, id)
  if type(id) ~= "string" then
    return nil
  end
  return s.subs[id] or s.extra_subs[id]
end

-- The subagents at work, in the order they started
function M.running_subs(s)
  local out = {}
  for _, sub in ipairs(s.sub_order) do
    if M.sub_running(sub) then
      out[#out + 1] = sub
    end
  end
  return out
end

-- Makes room for one more: the oldest that ended loses its transcript and its
-- place (its card stays, saying so). Whether there is room
local function room_for_sub(s)
  if #s.sub_order < SUBS_MAX then
    return true
  end
  for i, sub in ipairs(s.sub_order) do
    if not M.sub_running(sub) then
      table.remove(s.sub_order, i)
      s.subs[sub.id] = nil
      for _, entry in ipairs(sub.entries) do
        forget(s, sub, entry)
      end
      M.clear_log(sub)
      sub.dropped = true
      return true
    end
  end
  return false
end

-- One past the most shown: no card or transcript, but its requests are the
-- user's to answer. The subagent, if it ended
local function on_extra_sub(s, parent, id, u)
  local sub = s.extra_subs[id]
  if not sub then
    if s.extra_count >= EXTRA_SUBS_MAX then
      return nil
    end
    sub = { id = id, title = "Subagent", parent = parent, state = "running" }
    M.clear_log(sub)
    s.extra_subs[id], s.extra_count = sub, s.extra_count + 1
  end

  local state = type(u.state) == "table" and u.state.state
  if type(state) == "string" then
    sub.state = state
  end
  if M.sub_running(sub) then
    return nil
  end
  for _, entry in ipairs(sub.entries) do
    forget(s, sub, entry)
  end
  s.extra_subs[id], s.extra_count = nil, s.extra_count - 1
  return sub
end

-- A subagent's update, on its parent's stream: the first about an id is where
-- it was started. What one leaves out is unchanged. A replayed one (`replayed`:
-- a conversation loading) has no times: they aren't known. The subagent, if its
-- state changed
function M.on_subagent(s, parent, u, replayed)
  local id = u.sessionId
  if type(id) ~= "string" or id == "" or #id > SUB_TITLE_MAX or id == s.session_id then
    return nil
  end

  local sub = s.subs[id]
  if not sub then
    if s.extra_subs[id] or not room_for_sub(s) then
      return on_extra_sub(s, parent, id, u)
    end
    sub = { id = id, title = "Subagent", parent = parent, state = "unknown" }
    M.clear_log(sub)
    s.subs[id] = sub
    s.sub_order[#s.sub_order + 1] = sub
    sub.card = add(s, parent, { kind = "agent", sub = sub })
    if not replayed and u.state == nil then
      sub.state, sub.started = "running", os.time()
    end
  end

  if type(u.title) == "string" and u.title ~= "" then
    sub.title = one_line(u.title, SUB_TITLE_MAX)
  end
  if type(u.description) == "string" then
    sub.role = one_line(u.description, SUB_TITLE_MAX)
  end
  if type(u.capabilities) == "table" then
    sub.can_cancel = type(u.capabilities.cancel) == "table"
  end
  if type(u.state) ~= "table" or type(u.state.state) ~= "string" then
    return nil
  end

  -- Its state, timed from when it starts working to when it stops
  local was = M.sub_running(sub)
  sub.state = u.state.state
  sub.stop_reason = text_of(u.state.stopReason)
  local err = u.state.error
  sub.problem = type(err) == "table" and one_line(text_of(err.message), SUB_TITLE_MAX) or nil
  local now = M.sub_running(sub)
  if now and not was and not replayed then
    sub.started, sub.ended, sub.stopping = os.time(), nil, nil
  elseif was and not now then
    sub.ended = os.time()
    M.cancel_tools(sub)
  end
  return sub
end

-- A message between an agent and a subagent: what it was asked, or its
-- answer, in the subagent's log. It comes in both their streams, and a later
-- one with its id replaces it
function M.on_session_message(s, u)
  local asked = s.subs[u.recipientSessionId or ""]
  local answered = s.subs[u.senderSessionId or ""]

  -- Between two subagents, one is the other's: it is in the child's log
  local log, kind = asked, "asked"
  if answered and (not asked or answered.parent == asked) then
    log, kind = answered, "text"
  end
  if not log then
    return
  end

  local id = u.messageId
  local entry = id ~= nil and log.messages and log.messages[id]
  if not entry then
    entry = add(s, log, { kind = kind, message_id = id })
    log.messages = log.messages or {}
    if id ~= nil then
      log.messages[id] = entry
    end
  end
  local text = content_text(u.content)
  entry.parts = { text }
  holds(s, entry, #text)
end

-- Tool calls under way in a log, marked cancelled as the turn or the subagent
-- ended (ACP asks clients to; an update from the agent after it still lands)
function M.cancel_tools(log)
  for i = #log.entries, 1, -1 do
    local entry = log.entries[i]
    if entry.kind == "user" and not entry.steered then
      return
    end
    if entry.kind == "tool" and M.running(entry) then
      entry.status = "cancelled"
    end
  end
end

-- What a subagent is doing: the tool call under way, else the last it did
function M.sub_doing(sub)
  for i = #sub.entries, math.max(1, #sub.entries - 40), -1 do
    local entry = sub.entries[i]
    if entry.kind == "tool" then
      return one_line(entry.title)
    elseif entry.kind == "thought" then
      return "Thinking…"
    elseif entry.kind == "text" and M.message_text(entry) ~= "" then
      return one_line(M.message_text(entry):match("^%s*(.*)$"))
    end
  end
  return ""
end

-- Its last words, once it ended: its answer to the agent that started it
function M.sub_answer(sub)
  for i = #sub.entries, 1, -1 do
    if sub.entries[i].kind == "text" then
      return M.message_text(sub.entries[i])
    end
  end
  return ""
end

-- The time a subagent has worked, or took ("" when it isn't known, or took
-- under a second)
function M.sub_time(sub)
  if not sub.started then
    return ""
  end
  local took = (sub.ended or os.time()) - sub.started
  if sub.ended and took < 1 then
    return ""
  end
  return M.duration(took)
end

return M
