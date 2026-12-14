-- The Agent pane: a chat with a coding agent about the project, over the Agent
-- Client Protocol (agentclientprotocol.com), as Zed's agent panel speaks it.
-- Each pane runs the agent's program (the `command` setting: Claude Code
-- through its ACP adapter by default) in the project's folder and speaks
-- JSON-RPC over its stdin and stdout, a message a line. The agent reads and
-- writes files through typo (an open file's text as its editor has it) and
-- asks before acting. Its commands run on its side; their output streams into
-- the pane as display terminals (`_meta.terminal_output`, as Zed shows them).
-- The agent and what it runs control the window with `typo ctl`, as the
-- pane (the `control` capability). The session's id is kept with the pane,
-- so after a restart the pane loads the conversation again once asked to
-- (Continue conversation, or the next message): a session file can't start
-- the agent by itself.

local json = typo.json
local format = string.format

local PROTOCOL_VERSION = 1
local STDERR_LINES = 20 -- the agent's last lines, shown if it ends badly
-- The nodes the conversation's latest entries may take of a tree's 2,000
-- (TREE_MAX_NODES): the box and its controls need the rest. A tree cut all
-- the same (tree_cut) lowers a pane's budget
local LOG_NODES = 1500
local LOG_NODES_LEAST = 300
-- A user's message shown whole up to this many lines, else its start
local USER_LINES = 12
-- A tool call's title on one line, at most this many characters
local TITLE_CHARS = 100
local INSTALL = "npm install -g @agentclientprotocol/claude-agent-acp"
-- The longest message taken from the agent (a file it writes comes in one)
local LINE_MAX = 96 * 1024 * 1024
-- A command's output kept (its end), the end of it split into lines when
-- shown, the lines shown at first and the most (a code node draws 500)
local TERMINAL_KEEP = 256 * 1024
local TERMINAL_TAIL = 64 * 1024
local TERMINAL_LINES = 120
local TERMINAL_LINES_MAX = 480

-- What the agent is told of where it runs, added to its system prompt
local SYSTEM_PROMPT = [[
You are running inside typo, a code editor, in its Agent pane. Your file reads
and writes go through typo: an open file reads as its editor has it, unsaved
edits included, and a write to an open file lands in its editor as one undo
step. Your shell commands can control this typo window with `typo ctl
<command>` (TYPO_IPC is set): open files and diffs beside the pane, start
terminals, arrange panes, take screenshots. Run `typo ctl --skill` once for its
manual before you use it. Your pane is `self` there.]]

-- Messages for a pane that isn't open yet (Ask about the selection)
local unsent = {}

-- --- Helpers -------------------------------------------------------------------

-- Adds an entry. The agent's go before the user's messages still queued, so
-- a conversation replayed while loading stays before what was typed meanwhile.
-- Each has a `uid` its nodes' ids are made of, so a widget keeps its place
-- (a selection, a click) whatever comes and goes before it
local function add(s, entry)
  s.next_uid = (s.next_uid or 0) + 1
  entry.uid = s.next_uid
  local entries = s.entries
  local at = #entries + 1
  if not entry.queued then
    while at > 1 and entries[at - 1].queued do
      at = at - 1
    end
  end
  table.insert(entries, at, entry)
  return entry
end

-- The last entry the agent's updates may go on with (not a queued message)
local function last_entry(s)
  for i = #s.entries, 1, -1 do
    if not s.entries[i].queued then
      return s.entries[i]
    end
  end
  return nil
end

-- A path inside the project, relative to it (the project's own folder, not
-- one whose name starts the same)
local function relative(s, path)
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

-- A value from the agent as text: a string as it is, anything else ""
local function text_of(value)
  return type(value) == "string" and value or ""
end

-- A value from the agent as a list: a table as it is, anything else empty
local function list_of(value)
  return type(value) == "table" and value or {}
end

-- A text cut to at most `bytes`, at a character's start
local function cut_text(text, bytes)
  local at = math.min(bytes, #text)
  while at > 0 and (text:byte(at + 1) or 0) >= 0x80 and text:byte(at + 1) < 0xC0 do
    at = at - 1
  end
  return text:sub(1, at)
end

-- A content block's text (an agent may send images and resources too)
local function block_text(block)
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

-- A streamed message: chunks kept as parts, joined when drawn
local function message_text(entry)
  if #entry.parts > 1 then
    entry.parts = { table.concat(entry.parts) }
  end
  return entry.parts[1] or ""
end

-- What an error from the agent says
local function why(err)
  if type(err) ~= "table" then
    return tostring(err)
  end
  local text = tostring(err.message or "error")
  if type(err.data) == "table" and err.data.message then
    text = text .. ": " .. tostring(err.data.message)
  elseif type(err.data) == "string" then
    text = text .. ": " .. err.data
  end
  return text
end

-- What the pane keeps for a restart: the session and its title
local function keep_state(view)
  local s = view.state
  view:set_state({ session_id = s.session_id, title = s.title })
end

local function set_title(view, title)
  view.state.title = title
  view:set_title(title and ("Agent · " .. title) or "Agent")
end

-- Whether an answer is still about the pane's agent and conversation: one
-- from an agent replaced since, or about a conversation left since (`epoch`
-- counts them), changes nothing
local function current(view, conn, epoch)
  local s = view.state
  return s.conn == conn and s.epoch == epoch
end

-- The messages still queued go unsent
local function drop_queue(s)
  for _, item in ipairs(s.queue) do
    item.entry.queued = nil
    item.entry.dropped = true
  end
  s.queue = {}
end

-- --- The connection ------------------------------------------------------------

-- One agent process and the JSON-RPC state over it
local Conn = {}
Conn.__index = Conn

-- Writes a message. One that can't go (the agent doesn't read what it is
-- sent, or its input is closed) would leave a request or an answer waiting
-- for good, so the agent is ended: its end shows why, and the next message
-- starts another. Whether it went
function Conn:send(message)
  message.jsonrpc = "2.0"
  if not self.proc or self.broken then
    return false
  end
  if self.proc:write(json.encode(message) .. "\n") then
    return true
  end

  self.broken = true
  self.stderr[#self.stderr + 1] = "typo couldn't write to the agent: it doesn't read its input"
  self.proc:kill()
  return false
end

-- Sends a request; on_done(result, error) runs with its answer, at once with
-- an error if it couldn't go
function Conn:request(method, params, on_done)
  self.next_id = self.next_id + 1
  local id = self.next_id
  self.pending[id] = on_done or function() end
  if not self:send({ id = id, method = method, params = params }) and self.pending[id] then
    local fn = self.pending[id]
    self.pending[id] = nil
    fn(nil, { message = "typo couldn't write to the agent" })
  end
end

function Conn:notify(method, params)
  self:send({ method = method, params = params })
end

function Conn:respond(id, result)
  self:send({ id = id, result = result })
end

function Conn:fail(id, code, message)
  self:send({ id = id, error = { code = code, message = message } })
end

-- Every answer still awaited fails (the process ended)
function Conn:fail_pending(reason)
  local pending = self.pending
  self.pending = {}
  for _, fn in pairs(pending) do
    fn(nil, { message = reason })
  end
end

-- --- Session updates ----------------------------------------------------------

-- A chunk of the user's, the agent's or its thinking's message
local function on_chunk(s, kind, update)
  local last = last_entry(s)
  local id = update.messageId
  local same = last and last.kind == kind and not last.typed
    and (id == nil or last.message_id == id)
  if not same then
    last = add(s, { kind = kind, parts = {}, message_id = id })
  end
  last.parts[#last.parts + 1] = block_text(update.content)
end

-- A tool call's fields kept as they come (its own `kind` is kept as
-- tool_kind: an entry's kind says what it is)
local TOOL_FIELDS = { "title", "status", "content", "locations", "rawInput" }

local function tool_entry(s, id)
  local entry = s.tools[id]
  if not entry then
    entry = add(s, { kind = "tool", id = id, title = "Tool", status = "pending" })
    s.tools[id] = entry
  end
  return entry
end

local function merge_tool(entry, fields)
  for _, key in ipairs(TOOL_FIELDS) do
    if fields[key] ~= nil then
      entry[key] = fields[key]
    end
  end
  if fields.kind ~= nil then
    entry.tool_kind = fields.kind
  end

  -- Lists the cards walk, lists whatever the agent sent
  if entry.content ~= nil then
    entry.content = list_of(entry.content)
  end
  if entry.locations ~= nil then
    entry.locations = list_of(entry.locations)
  end
end

-- --- Display terminals ---------------------------------------------------------

-- A command's output as the agent streams it, by terminal id (the tool call's)
local function terminal_for(s, id)
  local t = s.terminals[id]
  if not t then
    t = { parts = {}, size = 0 }
    s.terminals[id] = t
  end
  return t
end

-- Adds output (or replaces it), keeping its last TERMINAL_KEEP bytes from a
-- line's start
local function terminal_add(t, data, replace)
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
end

local function terminal_text(t)
  if #t.parts > 1 then
    t.parts = { table.concat(t.parts) }
  end
  return t.parts[1] or ""
end

-- A tool call's `_meta`: its terminal, the output (whole or added) and its end
local function on_terminal_meta(s, entry, meta)
  if type(meta) ~= "table" then
    return
  end

  local info = meta.terminal_info
  if type(info) == "table" and info.terminal_id ~= nil then
    entry.terminal_id = info.terminal_id
    terminal_for(s, info.terminal_id)
  end

  local whole, delta = meta.terminal_output, meta.terminal_output_delta
  if type(whole) == "table" and whole.terminal_id ~= nil then
    terminal_add(terminal_for(s, whole.terminal_id), whole.data, true)
  end
  if type(delta) == "table" and delta.terminal_id ~= nil then
    terminal_add(terminal_for(s, delta.terminal_id), delta.data, false)
  end

  local exit = meta.terminal_exit
  if type(exit) == "table" and exit.terminal_id ~= nil then
    local t = terminal_for(s, exit.terminal_id)
    t.exited = true
    t.exit_code = tonumber(exit.exit_code)
  end
end

-- What the status line says while a tool of a kind runs: a word, as its card
-- shows the whole call (a command's title is all of it)
local TOOL_STATUS = {
  read = "Reading…",
  edit = "Editing…",
  delete = "Deleting…",
  move = "Moving…",
  search = "Searching…",
  execute = "Running a command…",
  think = "Thinking…",
  fetch = "Fetching…",
}

-- The updates a loaded session replays its conversation with
local REPLAYED = {
  user_message_chunk = true,
  agent_message_chunk = true,
  agent_thought_chunk = true,
  tool_call = true,
  tool_call_update = true,
  plan = true,
}

local function on_update(view, u)
  local s = view.state
  local kind = u.sessionUpdate

  -- A conversation the pane shows already (a new agent loading it after
  -- the last one ended) isn't shown again
  if s.loading and s.quiet_load and REPLAYED[kind] then
    return
  end

  if kind == "agent_message_chunk" then
    on_chunk(s, "text", u)
    s.status = "Writing…"
  elseif kind == "user_message_chunk" then
    on_chunk(s, "user", u)
  elseif kind == "agent_thought_chunk" then
    on_chunk(s, "thought", u)
    s.status = "Thinking…"
  elseif (kind == "tool_call" or kind == "tool_call_update") and u.toolCallId ~= nil then
    local entry = tool_entry(s, u.toolCallId)
    merge_tool(entry, u)
    on_terminal_meta(s, entry, u._meta)
    if entry.status == "pending" or entry.status == "in_progress" then
      s.status = TOOL_STATUS[entry.tool_kind] or "Working…"
    end
  elseif kind == "plan" then
    s.plan = list_of(u.entries)
  elseif kind == "available_commands_update" then
    s.commands = list_of(u.availableCommands)
  elseif kind == "current_mode_update" then
    s.mode = u.currentModeId
  elseif kind == "config_option_update" then
    s.config = list_of(u.configOptions)
  elseif kind == "usage_update" then
    s.usage = u
  elseif kind == "session_info_update" and type(u.title) == "string" then
    set_title(view, u.title)
    keep_state(view)
  end
end

-- --- Requests from the agent --------------------------------------------------

local function on_permission(view, conn, id, params)
  local s = view.state
  local call = params.toolCall or {}
  local entry = tool_entry(s, call.toolCallId or ("permission" .. tostring(id)))
  merge_tool(entry, call)
  local options = {}
  for _, option in ipairs(list_of(params.options)) do
    if type(option) == "table" then
      options[#options + 1] = option
    end
  end
  entry.permission = { id = id, options = options, conn = conn }
  s.status = "Waiting for you…"
  s.window_end = nil -- back to the latest entries, where the prompt is
end

-- Answers a permission prompt (nil: cancelled)
local function answer_permission(view, entry, option_id)
  local p = entry.permission
  if not p then
    return
  end
  entry.permission = nil

  local outcome = { outcome = "cancelled" }
  if option_id then
    outcome = { outcome = "selected", optionId = option_id }
  end
  p.conn:respond(p.id, { outcome = outcome })
  view.state.status = nil
  view:update()
end

local function handle_request(view, conn, msg)
  local params = type(msg.params) == "table" and msg.params or {}
  if msg.method == "session/request_permission" then
    on_permission(view, conn, msg.id, params)

  elseif msg.method == "fs/read_text_file" then
    if type(params.path) ~= "string" then
      conn:fail(msg.id, -32602, "fs/read_text_file takes a path")
      return
    end
    local range = { line = params.line, limit = params.limit }
    local text, err = typo.files.read(params.path, range)
    if not text then
      conn:fail(msg.id, -32603, tostring(err))
      return
    end
    conn:respond(msg.id, { content = text })

  elseif msg.method == "fs/write_text_file" then
    if type(params.path) ~= "string" or type(params.content) ~= "string" then
      conn:fail(msg.id, -32602, "fs/write_text_file takes a path and content")
      return
    end
    local ok, err = typo.files.write(params.path, params.content)
    if ok then
      conn:respond(msg.id, {})
    else
      conn:fail(msg.id, -32603, tostring(err))
    end

  else
    conn:fail(msg.id, -32601, "typo doesn't offer " .. tostring(msg.method))
  end
end

-- A request from the agent always gets an answer, an error if answering failed
local function on_request(view, conn, msg)
  local ok, err = pcall(handle_request, view, conn, msg)
  if not ok then
    conn:fail(msg.id, -32603, "typo couldn't answer: " .. tostring(err))
  end
end

-- A request from an agent replaced since: answered, as it waits, with nothing done
local function answer_stale(conn, msg)
  if msg.method == "session/request_permission" then
    conn:respond(msg.id, { outcome = { outcome = "cancelled" } })
  else
    conn:fail(msg.id, -32603, "the conversation it was for has ended")
  end
end

-- The keys that tell a request (true) from an answer (false)
local MESSAGE_KEYS = { method = true, params = true, result = false, error = false }

-- A message longer than LINE_MAX came cut: a request gets an error, an
-- answer typo waits for fails. What it is and its id are read from its top
-- level before its first object or array (its params, result or error, the
-- part that is long), by the first of its keys there that says
local function on_cut_line(conn, start)
  local nested = start:find("[{%[]", 2)
  local head = nested and start:sub(1, nested) or start
  local first, request = nil, false
  for key, is_request in pairs(MESSAGE_KEYS) do
    local at = head:find('"' .. key .. '"', 1, true)
    if at and (not first or at < first) then
      first, request = at, is_request
    end
  end
  local number = tonumber(head:match('"id"%s*:%s*(%-?%d+)'))
  local id = number or head:match('"id"%s*:%s*"([^"]*)"')
  if not first or id == nil then
    return
  end

  local mb = math.floor(LINE_MAX / (1024 * 1024))
  if request then
    conn:fail(id, -32600, format("the message is larger than typo takes (%d MB)", mb))
  elseif conn.pending[id] then
    local fn = conn.pending[id]
    conn.pending[id] = nil
    fn(nil, { message = "the agent's answer was too large" })
  end
end

-- Whether a request from the agent is about the pane's conversation: one
-- about a session left since (New) is answered as one from an agent replaced
local function for_session(s, msg)
  local session = type(msg.params) == "table" and msg.params.sessionId
  return not session or session == s.session_id
end

-- --- The process ---------------------------------------------------------------

local start, send_next, set_mode

-- A message from the agent. One from an agent replaced since only has its
-- requests answered (and its answers go to callbacks that check they are
-- current)
local function on_line(view, conn, line, cut)
  if cut then
    on_cut_line(conn, line)
    return
  end
  local decoded, msg = pcall(json.decode, line)
  if not decoded or type(msg) ~= "table" then
    return
  end

  local stale = view.state.conn ~= conn
  if msg.method and msg.id ~= nil then
    if stale or not for_session(view.state, msg) then
      answer_stale(conn, msg)
    else
      on_request(view, conn, msg)
    end
  elseif msg.method == "session/update" then
    local params = type(msg.params) == "table" and msg.params or {}
    local ours = params.sessionId == view.state.session_id
    if not stale and ours and type(params.update) == "table" then
      on_update(view, params.update)
    end
  elseif msg.id ~= nil and conn.pending[msg.id] then
    local fn = conn.pending[msg.id]
    conn.pending[msg.id] = nil

    -- Without an error it went, whatever its result (null decodes to nil)
    local result = msg.result
    if msg.error == nil and type(result) ~= "table" then
      result = {}
    end
    fn(msg.error == nil and result or nil, msg.error)
  end
  view:update()
end

-- Ends the pane's agent (a new one starts with the next message)
local function stop_agent(s)
  local conn = s.conn
  if not conn then
    return
  end
  s.conn, s.ready = nil, false
  conn.stopping = true
  if conn.proc then
    conn.proc:kill()
  end
end

-- The agent couldn't be started, or start a session: the pane says why, its
-- agent ends and the queued messages go unsent, so nothing waits for it; the
-- next message starts another
local function failed(view, text)
  local s = view.state
  add(s, { kind = "error", text = text })
  stop_agent(s)
  drop_queue(s)
  s.busy, s.status, s.loading = false, nil, false
  view:update()
end

-- The model setting, for a new or loaded session
local function apply_model(view, conn)
  local model = typo.settings.model
  if type(model) ~= "string" or model == "" then
    return
  end
  local epoch = view.state.epoch
  local params = { sessionId = view.state.session_id, configId = "model", value = model }
  conn:request("session/set_config_option", params, function(result)
    if not current(view, conn, epoch) then
      return
    end
    if result and result.configOptions then
      view.state.config = list_of(result.configOptions)
      view:update()
    end
  end)
end

-- Asks the agent for a mode; the select shows it once the agent agrees
set_mode = function(view, mode)
  local s = view.state
  local conn, epoch = s.conn, s.epoch
  local params = { sessionId = s.session_id, modeId = mode }
  conn:request("session/set_mode", params, function(result, err)
    if not current(view, conn, epoch) then
      return
    end
    if result then
      s.mode = mode
    else
      add(s, { kind = "error", text = "The agent didn't change its mode: " .. why(err) })
    end
    view:update()
  end)
end

-- The session is ready: its modes and options, then the queued messages
local function session_ready(view, conn, result)
  local s = view.state
  s.ready = true
  s.shown_session = s.session_id
  if type(result.modes) == "table" then
    s.modes = list_of(result.modes.availableModes)
    s.mode = result.modes.currentModeId
  end
  if result.configOptions ~= nil then
    s.config = list_of(result.configOptions)
  end
  keep_state(view)

  apply_model(view, conn)
  local wanted = typo.settings.mode
  if type(wanted) == "string" and wanted ~= "" and wanted ~= s.mode then
    set_mode(view, wanted)
  end
  s.status = nil
  send_next(view)
end

-- Where the agent runs, added to its system prompt, if it takes one
local function add_system_prompt(s, params)
  if s.takes_prompt then
    params.systemPrompt = { mode = "append", content = { { type = "text", text = SYSTEM_PROMPT } } }
  end
  return params
end

local function new_session(view, conn)
  local s = view.state
  local epoch = s.epoch
  local params = add_system_prompt(s, { cwd = s.root, mcpServers = json.array() })
  conn:request("session/new", params, function(result, err)
    if not current(view, conn, epoch) then
      return
    end
    if not result then
      failed(view, "The agent couldn't start a session: " .. why(err))
      return
    end
    if type(result.sessionId) ~= "string" then
      failed(view, "The agent started no session")
      return
    end
    s.session_id = result.sessionId
    session_ready(view, conn, result)
  end)
end

-- A session from before a restart: the agent replays it as updates, shown
-- unless the pane shows that conversation already
local function load_session(view, conn)
  local s = view.state
  s.loading = true
  s.quiet_load = s.session_id == s.shown_session
  s.status = "Loading the conversation…"
  local epoch = s.epoch
  local params = { sessionId = s.session_id, cwd = s.root, mcpServers = json.array() }
  add_system_prompt(s, params)
  conn:request("session/load", params, function(result, err)
    if not current(view, conn, epoch) then
      return
    end
    s.loading = false
    if not result then
      add(s, { kind = "note", text = "Couldn't load the last conversation: " .. why(err) })
      s.session_id = nil
      new_session(view, conn)
      return
    end
    add(s, { kind = "note", text = "Conversation loaded" })
    session_ready(view, conn, result)
  end)
end

local function on_initialized(view, conn, result)
  local s = view.state
  local caps = list_of(result.agentCapabilities)
  local info = list_of(result.agentInfo)
  local name = info.title or info.name
  s.agent = type(name) == "string" and name or nil
  local session_caps = type(caps.sessionCapabilities) == "table" and caps.sessionCapabilities
  s.takes_prompt = session_caps and session_caps.systemPrompt ~= nil or false

  if s.session_id and caps.loadSession == true then
    load_session(view, conn)
  else
    s.session_id = nil
    new_session(view, conn)
  end
end

-- The agent ended: what is awaited fails, and the pane says why unless it
-- was asked to end
local function on_exit(view, conn, code)
  local s = view.state
  conn.proc = nil

  -- Its prompts for permission can't be answered now
  for _, entry in pairs(s.tools) do
    if entry.permission and entry.permission.conn == conn then
      entry.permission = nil
    end
  end

  -- No longer the pane's before what it was to answer fails, so the
  -- callbacks see it is gone (and a failed turn doesn't send the next)
  local mine = s.conn == conn
  if mine then
    s.conn, s.ready, s.busy, s.status, s.loading = nil, false, false, nil, false
  end
  conn:fail_pending("the agent ended")

  if mine and not conn.stopping then
    local text = format("The agent ended (exit code %s)", tostring(code))
    if #conn.stderr > 0 then
      text = text .. ":\n" .. table.concat(conn.stderr, "\n")
    end
    add(s, { kind = "error", text = text })
    drop_queue(s)
  end
  view:update()
end

start = function(view)
  local s = view.state
  s.resumable = nil
  if s.root == "" then
    failed(view, "Open a folder first: the agent works in a project's folder.")
    return
  end
  local command = typo.settings.command
  if type(command) ~= "table" or #command == 0 then
    failed(view, "The agent's command setting (plugins.agent.command) is empty.")
    return
  end

  local conn = setmetatable({ next_id = 0, pending = {}, stderr = {} }, Conn)
  local proc, err = typo.process.spawn({
    cmd = command,
    cwd = s.root,
    line_max = LINE_MAX,
    control = view.id, -- it and its commands reach the window as this pane
    on_stdout = function(line, _, cut) on_line(view, conn, line, cut) end,
    on_stderr = function(line)
      conn.stderr[#conn.stderr + 1] = line
      if #conn.stderr > STDERR_LINES then
        table.remove(conn.stderr, 1)
      end
    end,
    on_exit = function(code) on_exit(view, conn, code) end,
  })
  if not proc then
    -- What was queued for it isn't sent, as when an agent ends
    add(s, { kind = "install", text = tostring(err) })
    drop_queue(s)
    view:update()
    return
  end

  conn.proc = proc
  s.conn = conn
  s.status = "Starting the agent…"
  local epoch = s.epoch
  local params = {
    protocolVersion = PROTOCOL_VERSION,
    clientCapabilities = {
      fs = { readTextFile = true, writeTextFile = true },
      -- Commands run on the agent's side; their output streams to the pane
      terminal = false,
      _meta = { terminal_output = true, terminal_output_delta = true },
    },
    clientInfo = { name = "typo", title = "typo", version = "0.1.0" },
  }
  conn:request("initialize", params, function(result, err2)
    if not current(view, conn, epoch) then
      return
    end
    if not result then
      failed(view, "The agent didn't start: " .. why(err2))
      return
    end
    on_initialized(view, conn, result)
  end)
end

-- --- Messages ------------------------------------------------------------------

-- While a turn runs, the pane is drawn again each second for the time it has
-- taken (status_line); one timer at a time, none once the turn ends
local function tick(view)
  local s = view.state
  if s.ticker then
    return
  end
  s.ticker = typo.after(1000, function()
    s.ticker = nil
    if s.busy then
      view:update()
      tick(view)
    end
  end)
end

-- Sends the next queued message once the pane knows its project and the
-- agent is ready and idle
send_next = function(view)
  local s = view.state
  if s.busy or #s.queue == 0 or s.root == nil then
    return
  end
  if s.root == "" then
    -- ACP sessions need an absolute folder
    drop_queue(s)
    add(s, { kind = "error", text = "Open a folder first: the agent works in a project's folder." })
    return
  end
  if not s.conn then
    start(view)
    return
  end

  -- Not ready yet, or one that can't be written to (its end comes, which
  -- drops the queue and says why)
  if not s.ready or s.conn.broken then
    return
  end

  local item = table.remove(s.queue, 1)
  item.entry.queued = nil
  s.busy = true
  s.status = "Working…"
  s.turn_started = os.time()
  tick(view)
  s.turn = s.turn + 1
  local conn, epoch, turn = s.conn, s.epoch, s.turn
  local params = { sessionId = s.session_id, prompt = { { type = "text", text = item.text } } }
  conn:request("session/prompt", params, function(result, err)
    if not current(view, conn, epoch) or s.turn ~= turn then
      return
    end
    s.busy, s.status = false, nil
    if not result then
      add(s, { kind = "error", text = why(err) })
    elseif result.stopReason == "cancelled" then
      add(s, { kind = "note", text = "Stopped" })
    elseif result.stopReason ~= "end_turn" then
      add(s, { kind = "note", text = "Ended: " .. tostring(result.stopReason) })
    end
    view:update()
    send_next(view)
  end)
end

-- Queues a message: it goes when the agent is free, so Enter never loses one.
-- Its entry, if it wasn't empty
local function send(view, text)
  local s = view.state
  text = text:gsub("^%s+", ""):gsub("%s+$", "")
  if text == "" then
    return nil
  end

  local waits = s.busy or not s.ready or nil
  local entry = add(s, { kind = "user", parts = { text }, queued = waits, typed = true })
  s.queue[#s.queue + 1] = { text = text, entry = entry }
  send_next(view)
  view:update()
  return entry
end

-- The turn's tool calls not finished, marked cancelled as the turn is (ACP
-- asks clients to; an update from the agent after it still lands)
local function cancel_tools(s)
  for i = #s.entries, 1, -1 do
    local entry = s.entries[i]
    if entry.kind == "user" and not entry.queued then
      return
    end
    local running = entry.status == "pending" or entry.status == "in_progress"
    if entry.kind == "tool" and running then
      entry.status = "cancelled"
    end
  end
end

-- Stops the turn under way (the agent keeps the conversation) and drops the
-- queued messages
local function cancel(view)
  local s = view.state
  for _, entry in pairs(s.tools) do
    if entry.permission then
      answer_permission(view, entry, nil)
    end
  end
  if s.conn and s.busy then
    s.conn:notify("session/cancel", { sessionId = s.session_id })
    cancel_tools(s)
  end
  drop_queue(s)
  view:update()
end

-- An empty conversation; answers about the one before it change nothing
local function reset(view)
  local s = view.state
  s.entries, s.tools, s.queue, s.terminals = {}, {}, {}, {}
  s.window_end, s.node_budget = nil, nil
  s.plan, s.usage = nil, nil
  s.busy, s.status, s.loading = false, nil, false
  s.shown_session, s.resumable = nil, nil
  s.epoch = (s.epoch or 0) + 1
  s.turn = s.turn or 0
  set_title(view, nil)
end

-- A new conversation, with the same agent when it runs
local function new_conversation(view)
  local s = view.state
  cancel(view)
  reset(view)
  s.session_id = nil
  if s.conn and s.ready then
    s.ready = false
    new_session(view, s.conn)
  else
    stop_agent(s)
  end
  keep_state(view)
  view:update()
end

-- --- Drawing ------------------------------------------------------------------

local STATUS_MARKS = {
  pending = { "●", "faint" },
  in_progress = { "●", "accent" },
  completed = { "✓", "added" },
  failed = { "✕", "error" },
  cancelled = { "✕", "faint" },
}

-- The last `count` lines of a text, and how many came before them
local function last_lines(text, count)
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

-- How many earlier lines of a command's output come into view per Show more
local TERMINAL_MORE = 120

-- A command's output: its last lines in a code block (more of them behind
-- Show more), or a note while it has none
local function terminal_node(view, id, out)
  local t = view.state.terminals[id]
  if not t then
    return
  end

  -- Only its end is split into lines: it is rendered as it streams
  local whole = terminal_text(t)
  local cut = t.cut
  if #whole > TERMINAL_TAIL then
    whole = whole:sub(-TERMINAL_TAIL):gsub("^[^\n]*\n", "", 1)
    cut = true
  end
  local shown = t.lines or TERMINAL_LINES
  local text, hidden = last_lines(whole, shown)
  if text == "" then
    local note = t.exited and "No output" or "Running…"
    out[#out + 1] = ui.text(note, { style = "small", color = "faint" })
    return
  end

  -- What came before the lines shown, and the way to more of it
  if hidden > 0 or cut then
    local note = hidden > 0 and format("… %d earlier lines", hidden) or "… earlier output"
    local row = { ui.text(note, { style = "small", color = "faint" }) }
    if hidden > 0 and shown < TERMINAL_LINES_MAX then
      row[#row + 1] = ui.button({
        id = "more" .. tostring(id),
        label = "Show more",
        on_click = function()
          t.lines = math.min(shown + TERMINAL_MORE, TERMINAL_LINES_MAX)
          view:update()
        end,
      })
    end
    out[#out + 1] = ui.row({ gap = 8, align_y = "center" }, row)
  end
  out[#out + 1] = ui.code(text, { id = "term" .. tostring(id) })
end

-- Tools whose results are text as a program wrote it (search hits, a
-- listing): kept line for line rather than read as Markdown
local PLAIN_RESULTS = { search = true, execute = true, read = true, delete = true, move = true }

-- A block of a tool's result: an image as a note, Markdown when it has a
-- fence (the adapter fences files read and errors) or comes from a tool that
-- writes prose, else its lines as they are
local function result_node(entry, block, id)
  if type(block) == "table" and block.type == "image" then
    local what = format("Image (%s)", tostring(block.mimeType or "unknown type"))
    return ui.text(what, { style = "small", color = "faint" })
  end

  local text = block_text(block)
  local fenced = text:find("^%s*```") or text:find("\n```")
  if PLAIN_RESULTS[entry.tool_kind] and not fenced then
    return ui.code(text, { id = id })
  end
  return ui.markdown(text, { id = id, color = "dim" })
end

-- A tool call's command, when its title can't show all of it
local function command_of(entry)
  local input = entry.rawInput
  local command = type(input) == "table" and input.command
  if type(command) ~= "string" or command == "" then
    return nil
  end
  local one_line = not command:find("\n", 1, true) and #command <= TITLE_CHARS
  if one_line and command == entry.title then
    return nil
  end
  return command
end

-- The `k`th item of a tool call's content: a diff, a result or a terminal
local function content_node(view, entry, item, k, out)
  local uid = entry.uid
  if item.type == "diff" then
    local diff = { old = text_of(item.oldText), new = text_of(item.newText) }
    diff.path = text_of(item.path)
    diff.id = format("diff%d.%d", uid, k)
    out[#out + 1] = ui.diff(diff)
  elseif item.type == "content" then
    out[#out + 1] = result_node(entry, item.content, format("out%d.%d", uid, k))
  elseif item.type == "terminal" and item.terminalId ~= entry.terminal_id then
    if item.terminalId ~= nil and view.state.terminals[item.terminalId] then
      terminal_node(view, item.terminalId, out)
    else
      out[#out + 1] = ui.text("(terminal output)", { style = "small", color = "faint" })
    end
  end
end

local function tool_content(view, entry, out)
  local command = entry.tool_kind == "execute" and command_of(entry)
  if command then
    out[#out + 1] = ui.code(command, { id = "cmd" .. entry.uid, lang = "sh" })
  end

  if entry.terminal_id ~= nil then
    terminal_node(view, entry.terminal_id, out)
  end
  for k, item in ipairs(entry.content or {}) do
    if type(item) == "table" then
      content_node(view, entry, item, k, out)
    end
  end
end

-- A text's first line, cut with "…" past `chars` (TITLE_CHARS by default)
-- at a character's start
local function one_line(text, chars)
  chars = chars or TITLE_CHARS
  local whole = tostring(text or "")
  local line = whole:match("^[^\n]*") or ""
  local cut = line ~= whole
  if #line > chars then
    line = cut_text(line, chars)
    cut = true
  end
  return cut and (line .. "…") or line
end

-- Whether a tool call's card shows what it holds: an edit's diff and a
-- command's output as they come, the rest behind Show
local function tool_open(entry)
  if entry.open ~= nil then
    return entry.open
  end
  if entry.permission or entry.status == "failed" or entry.terminal_id ~= nil then
    return true
  end
  for _, item in ipairs(entry.content or {}) do
    if type(item) == "table" and item.type == "diff" then
      return true
    end
  end
  return false
end

-- How a command ended, for its card's header: its exit code unless 0
local function exit_note(s, entry)
  local t = entry.terminal_id ~= nil and s.terminals[entry.terminal_id]
  if not t or not t.exited or t.exit_code == nil or t.exit_code == 0 then
    return nil
  end
  return ui.text("exit " .. tostring(t.exit_code), { style = "small", color = "error" })
end

-- The newest tool call waiting for an answer to its permission prompt
local function newest_prompt(s)
  for i = #s.entries, 1, -1 do
    local entry = s.entries[i]
    if entry.kind == "tool" and entry.permission then
      return entry
    end
  end
  return nil
end

-- A permission prompt's options, on as many lines as a narrow pane needs.
-- On the newest prompt (several can wait), Enter allows once and Esc
-- rejects, the first option of each kind. One without options can be
-- dismissed, which answers it cancelled
local function permission_buttons(view, entry)
  local row = {}
  local keyed = newest_prompt(view.state) == entry
  local allow_key = keyed and "enter" or nil
  local reject_key = keyed and "escape" or nil
  if #entry.permission.options == 0 then
    row[1] = ui.button({
      id = format("perm%d.dismiss", entry.uid),
      label = "Dismiss",
      key = reject_key,
      on_click = function() answer_permission(view, entry, nil) end,
    })
  end
  for k, option in ipairs(entry.permission.options) do
    local kind = tostring(option.kind)
    local key
    if kind == "allow_once" and allow_key then
      key, allow_key = allow_key, nil
    elseif kind == "reject_once" and reject_key then
      key, reject_key = reject_key, nil
    end
    row[#row + 1] = ui.button({
      id = format("perm%d.%d", entry.uid, k),
      label = option.name or option.optionId,
      primary = k == 1 and kind:match("^allow") ~= nil,
      key = key,
      on_click = function() answer_permission(view, entry, option.optionId) end,
    })
  end
  return ui.row({ gap = 6, wrap = true }, row)
end

local function tool_node(view, entry)
  local s = view.state
  local uid = entry.uid
  local mark = STATUS_MARKS[entry.status] or STATUS_MARKS.pending
  local header = {
    ui.text(mark[1], { color = mark[2], style = "small" }),
    ui.text(one_line(entry.title or "Tool"), { style = "bold", max_lines = 1 }),
  }
  header[#header + 1] = exit_note(s, entry)
  header[#header + 1] = ui.spacer()

  -- Open, at the line it is about
  local place = entry.locations and entry.locations[1]
  if type(place) == "table" and type(place.path) == "string" then
    header[#header + 1] = ui.button({
      id = "open" .. uid,
      label = "Open",
      tooltip = relative(s, place.path),
      on_click = function()
        typo.call("panes.open", { path = place.path, line = place.line, focus = true })
      end,
    })
  end
  local has_content = (entry.content and #entry.content > 0) or entry.terminal_id ~= nil
    or (entry.tool_kind == "execute" and command_of(entry) ~= nil)
  local open = has_content and tool_open(entry)
  if has_content and not entry.permission then
    header[#header + 1] = ui.button({
      id = "show" .. uid,
      label = open and "Hide" or "Show",
      on_click = function()
        entry.open = not open
        view:update()
      end,
    })
  end

  local children = { ui.row({ gap = 8, align_y = "center" }, header) }
  if open then
    tool_content(view, entry, children)
  end
  if entry.permission then
    children[#children + 1] = permission_buttons(view, entry)
  end
  local border = entry.permission and "accent" or "border"
  local look = { id = "tool" .. uid, gap = 6, padding = { x = 10, y = 6 }, radius = 6 }
  look.border = border
  return ui.column(look, children)
end

local function install_node(view, entry)
  local uid = entry.uid
  local look = { gap = 8, padding = { x = 12, y = 8 }, radius = 6, border = "error" }
  return ui.column(look, {
    ui.text("Couldn't start the agent: " .. entry.text, { color = "error" }),
    ui.text("Claude Code speaks the protocol through its ACP adapter. Install it with:",
      { style = "small" }),
    ui.code(INSTALL, { id = "npm" .. uid, lang = "sh" }),
    ui.row({ gap = 6 }, {
      ui.button({
        id = "install" .. uid,
        label = "Install in a terminal",
        primary = true,
        on_click = function() typo.call("terminal.run", { command = INSTALL }) end,
      }),
      ui.button({
        id = "retry" .. uid,
        label = "Try again",
        on_click = function()
          entry.kind = "note"
          entry.text = "Trying again…"
          -- An agent started meanwhile (by a message, another card) is the pane's
          if not view.state.conn then
            start(view)
          end
          view:update()
        end,
      }),
    }),
  })
end

-- The agent's thinking: its first line, the rest behind Show
local function thought_node(view, entry)
  local text = message_text(entry)
  local first = text:match("^%s*([^\n]*)") or ""
  local shown = entry.open and text or first
  return ui.row({ gap = 8 }, {
    ui.text("Thinking", { style = "small", color = "faint" }),
    ui.text(shown, {
      style = "small",
      color = "faint",
      width = "grow",
      max_lines = not entry.open and 1 or nil,
    }),
    ui.button({
      id = "thought" .. entry.uid,
      label = entry.open and "Hide" or "Show",
      on_click = function()
        entry.open = not entry.open
        view:update()
      end,
    }),
  })
end

-- The first `count` lines of a text, and whether there are more
local function first_lines(text, count)
  local at = 0
  for _ = 1, count do
    at = text:find("\n", at + 1, true)
    if not at then
      return text, false
    end
  end
  return text:sub(1, at - 1), true
end

-- A message typed: whole, or past USER_LINES its start behind Show all
local function user_node(view, entry)
  local text = message_text(entry)
  local start, longer = first_lines(text, USER_LINES)
  local children = { ui.text(entry.open and text or start, { color = "bright" }) }

  local note
  if entry.queued then
    note = "Queued: goes when the agent is free"
  elseif entry.dropped then
    note = "Not sent"
  end
  if note then
    children[#children + 1] = ui.text(note, { style = "small", color = "faint" })
  end
  if longer then
    local _, lines = text:gsub("\n", "")
    children[#children + 1] = ui.row({}, {
      ui.button({
        id = "whole" .. entry.uid,
        label = entry.open and "Show less" or format("Show all %d lines", lines + 1),
        on_click = function()
          entry.open = not entry.open
          view:update()
        end,
      }),
    })
  end

  local look = { padding = { x = 12, y = 8 }, radius = 8, background = "selected", gap = 6 }
  return ui.column(look, children)
end

local function entry_node(view, entry)
  local kind = entry.kind
  if kind == "user" then
    return user_node(view, entry)
  elseif kind == "text" then
    return ui.markdown(message_text(entry), { id = "md" .. entry.uid })
  elseif kind == "thought" then
    return thought_node(view, entry)
  elseif kind == "tool" then
    return tool_node(view, entry)
  elseif kind == "install" then
    return install_node(view, entry)
  elseif kind == "error" then
    local look = { padding = { x = 12, y = 8 }, radius = 6, border = "error" }
    return ui.column(look, { ui.text(entry.text, { color = "error" }) })
  end
  return ui.text(entry.text, { style = "small", color = "faint" })
end

-- An entry's node, or a note in its place if what the agent sent for it
-- can't be shown, so one entry never takes the whole pane down
local function shown_entry(view, entry)
  local ok, node = pcall(entry_node, view, entry)
  if ok then
    return node
  end
  local note = "This entry can't be shown: " .. tostring(node)
  return ui.text(note, { style = "small", color = "error" })
end

local PLAN_MARKS = { pending = "○", in_progress = "◐", completed = "●" }

local function plan_node(s)
  local rows = {}
  for _, item in ipairs(s.plan or {}) do
    if type(item) == "table" then
      local done = item.status == "completed"
      rows[#rows + 1] = ui.row({ gap = 8 }, {
        ui.text(PLAN_MARKS[item.status] or "○", { color = done and "added" or "dim" }),
        ui.text(text_of(item.content), { color = done and "faint" or "text" }),
      })
    end
  end
  return ui.column({ gap = 4, padding = { x = 12, y = 8 } }, rows)
end

-- A restored pane's conversation goes on (its agent starts and loads it)
local function continue_conversation(view)
  if not view.state.conn then
    start(view)
  end
  view:update()
end

local function empty_state(view)
  local s = view.state
  local name = (s.root or ""):match("([^/\\]+)[/\\]*$") or "this project"
  local look = { width = "grow", height = "grow", align_x = "center", align_y = "center",
    gap = 6 }
  local children = {
    ui.text("Ask the agent about " .. name, { style = "heading" }),
    ui.text("It works in the project's folder and asks before it acts.", { style = "small" }),
    ui.text("Enter sends, Shift+Enter starts a new line.", { style = "small" }),
  }

  -- A restored pane's last conversation, which goes on only when asked
  if s.resumable then
    local what = s.title and format("“%s” can go on where it left off.", one_line(s.title, 60))
      or "The last conversation can go on where it left off."
    children[#children + 1] = ui.text(what, { style = "small" })
    children[#children + 1] = ui.button({
      id = "continue",
      label = "Continue conversation",
      primary = true,
      tooltip = "Starts the agent, which loads the conversation",
      on_click = function() continue_conversation(view) end,
    })
  end
  return ui.column(look, children)
end

-- How far back the status looks for a tool call under way
local RUNNING_LOOKBACK = 40

-- What the turn is doing, worked out from the entries as they are: a prompt
-- waiting, else the newest tool call under way (an update for an older call
-- can come after a newer one starts), else what the last update said
local function turn_status(s)
  if newest_prompt(s) then
    return "Waiting for you…"
  end
  for i = #s.entries, math.max(1, #s.entries - RUNNING_LOOKBACK), -1 do
    local entry = s.entries[i]
    local running = entry.status == "pending" or entry.status == "in_progress"
    if entry.kind == "tool" and running then
      return TOOL_STATUS[entry.tool_kind] or "Working…"
    end
  end
  return s.status or "Working…"
end

-- What the agent is doing, else its name, the context used and the cost
local function status_line(s)
  if s.busy and s.turn_started then
    local secs = math.max(os.time() - s.turn_started, 0)
    local took = secs < 60 and format("%ds", secs)
      or format("%dm %02ds", math.floor(secs / 60), secs % 60)
    return turn_status(s) .. " " .. took
  end
  if s.busy or s.loading or (s.conn and not s.ready) then
    return s.status or "Working…"
  end
  local parts = { s.agent or "Agent" }
  local usage = s.usage
  if usage and type(usage.size) == "number" and usage.size > 0 then
    local used = tonumber(usage.used) or 0
    parts[#parts + 1] = format("%d%% context", math.floor(100 * used / usage.size))
  end
  if usage and type(usage.cost) == "table" and tonumber(usage.cost.amount) then
    parts[#parts + 1] = format("$%.2f", tonumber(usage.cost.amount))
  end
  return table.concat(parts, " · ")
end

-- The session's modes, as a select
local function mode_select(view)
  local s = view.state
  if not s.modes or #s.modes == 0 then
    return nil
  end

  local options = {}
  for _, m in ipairs(s.modes) do
    if type(m) == "table" then
      options[#options + 1] = { value = m.id, label = m.name, tooltip = m.description }
    end
  end
  return ui.select({
    id = "mode",
    value = s.mode,
    options = options,
    tooltip = "How the agent asks before acting",
    on_change = function(value)
      if s.conn and s.ready then
        set_mode(view, value)
      end
    end,
  })
end

-- Asks the agent for a model; the select shows it once the agent agrees
local function set_model(view, model)
  local s = view.state
  local conn, epoch = s.conn, s.epoch
  local params = { sessionId = s.session_id, configId = "model", value = model }
  conn:request("session/set_config_option", params, function(result, err)
    if not current(view, conn, epoch) then
      return
    end
    if result and result.configOptions then
      s.config = list_of(result.configOptions)
    elseif not result then
      add(s, { kind = "error", text = "The agent didn't change its model: " .. why(err) })
    end
    view:update()
  end)
end

-- The session's model option, as a select
local function model_select(view)
  local s = view.state
  for _, option in ipairs(s.config or {}) do
    if type(option) == "table" and option.id == "model" and option.type == "select" then
      local options = {}
      for _, o in ipairs(list_of(option.options)) do
        if type(o) == "table" then
          options[#options + 1] = { value = o.value, label = o.name, tooltip = o.description }
        end
      end
      return ui.select({
        id = "model",
        value = option.currentValue,
        options = options,
        tooltip = "The model",
        on_change = function(value)
          if s.conn and s.ready then
            set_model(view, value)
          end
        end,
      })
    end
  end
  return nil
end

-- The selects and buttons on a row that wraps in a narrow pane, what the
-- agent is doing on a line of its own under them
local function controls(view)
  local s = view.state
  local controls = {}
  if s.ready then
    controls[#controls + 1] = mode_select(view)
    controls[#controls + 1] = model_select(view)
  end
  controls[#controls + 1] = ui.spacer()
  controls[#controls + 1] = ui.button({
    id = "new",
    label = "New",
    tooltip = "Start a new conversation",
    on_click = function() new_conversation(view) end,
  })
  if s.busy then
    controls[#controls + 1] = ui.button({
      id = "stop",
      label = "Stop",
      on_click = function() cancel(view) end,
    })
  else
    controls[#controls + 1] = ui.button({
      id = "send",
      label = "Send",
      primary = true,
      submits = "input",
    })
  end
  local look = { style = "small", color = s.busy and "accent" or "dim", max_lines = 1 }
  local status = ui.text(status_line(s), look)
  return ui.column({ gap = 6 }, {
    ui.row({ gap = 6, align_y = "center", wrap = true }, controls),
    status,
  })
end

-- --- The conversation's window --------------------------------------------------

-- The nodes Markdown text becomes, about (a block a node, a list item or a
-- quote three, a fenced block one), rounded up
local function markdown_cost(text)
  local cost, fenced = 1, false
  for line in (text .. "\n"):gmatch("([^\n]*)\n") do
    local trimmed = line:match("^%s*(.-)%s*$")
    if trimmed:match("^```") or trimmed:match("^~~~") then
      fenced = not fenced
      if fenced then
        cost = cost + 1
      end
    elseif not fenced and trimmed ~= "" then
      cost = cost + 3
    end
  end
  return cost
end

-- The nodes a node and those under it become in the tree
local function node_cost(n)
  local cost = 1
  if n.kind == "markdown" then
    cost = cost + markdown_cost(n.text or "")
  end
  for _, child in ipairs(n) do
    cost = cost + node_cost(child)
  end
  return cost
end

-- The entries shown, newest first back to `last` (the latest, or where Show
-- earlier went) within the pane's node budget: their nodes in order, and the
-- first entry shown
local function window(view)
  local s = view.state
  local budget = s.node_budget or LOG_NODES
  local last = math.min(s.window_end or #s.entries, #s.entries)
  local nodes, used, first = {}, 0, last + 1
  for i = last, 1, -1 do
    local node = shown_entry(view, s.entries[i])
    local cost = node_cost(node)
    if #nodes > 0 and used + cost > budget then
      break
    end
    table.insert(nodes, 1, node)
    used = used + cost
    first = i
  end
  return nodes, first, last
end

-- A button that moves the window: to the entries before it, or back to the latest
local function window_button(view, id, label, window_end)
  return ui.row({ align_x = "center" }, {
    ui.button({
      id = id,
      label = label,
      on_click = function()
        view.state.window_end = window_end
        view:update()
      end,
    }),
  })
end

-- The conversation: the entries that fit, with ways to the rest
local function conversation(view)
  local s = view.state
  local nodes, first, last = window(view)
  if first > 1 then
    table.insert(nodes, 1, window_button(view, "earlier", "Show earlier", first - 1))
  end
  if last < #s.entries then
    nodes[#nodes + 1] = window_button(view, "latest", "Show latest", nil)
  end
  local look = { id = "log", follow = s.window_end == nil, padding = { x = 14, y = 12 }, gap = 12 }

  -- A permission prompt waiting comes into view (once, as the reveal changes)
  for i = last, first, -1 do
    local entry = s.entries[i]
    if entry.kind == "tool" and entry.permission then
      look.reveal = "tool" .. entry.uid
      break
    end
  end
  return ui.scroll(look, nodes)
end

-- --- The box ---------------------------------------------------------------------

-- The most commands listed under a "/" typed, and past prompts Up recalls
local HINTS_MAX = 8
local HISTORY_MAX = 100

-- The most text the history takes of each tree (a long paste isn't kept)
local HISTORY_BYTES = 64 * 1024

-- What was typed before, oldest first, for Up in the box: the newest that
-- fit HISTORY_BYTES, as the history goes into every tree
local function typed_history(s)
  local out, used = {}, 0
  for i = #s.entries, 1, -1 do
    local entry = s.entries[i]
    if entry.kind == "user" then
      local text = message_text(entry)
      if used + #text <= HISTORY_BYTES then
        table.insert(out, 1, text)
        used = used + #text
      end
      if #out == HISTORY_MAX then
        break
      end
    end
  end
  return out
end

-- The agent's commands a draft that is a "/" and a word so far calls for
local function matching_commands(s)
  local word = (s.draft or ""):match("^/(%S*)$")
  if not word or type(s.commands) ~= "table" then
    return {}
  end
  local out = {}
  for _, command in ipairs(s.commands) do
    local name = type(command) == "table" and text_of(command.name) or ""
    if name ~= "" and name:sub(1, #word):lower() == word:lower() then
      out[#out + 1] = command
      if #out == HINTS_MAX then
        break
      end
    end
  end
  return out
end

-- The box's text changed: the commands listed follow it (drawn again only
-- when they change, not on every key)
local function on_typing(view, text)
  local s = view.state
  s.draft = tostring(text or "")
  local names = {}
  for _, command in ipairs(matching_commands(s)) do
    names[#names + 1] = command.name
  end
  local key = table.concat(names, "\n")
  if key ~= s.hints_key then
    s.hints_key = key
    view:update()
  end
end

-- A command's description as the list shows it: its first sentence, on one
-- line (some are paragraphs)
local HINT_CHARS = 80

local function short_description(text)
  local sentence = text:match("^(.-[%.!?])%s") or text
  return one_line(sentence, HINT_CHARS)
end

-- The commands listed over the box while a "/" is typed; a click puts one in
local function command_hints(view)
  local s = view.state
  local found = matching_commands(s)
  if #found == 0 then
    return nil
  end

  local rows = {}
  for _, command in ipairs(found) do
    local name = "/" .. command.name
    local row = {
      ui.button({
        id = "cmd:" .. command.name,
        label = name,
        on_click = function()
          s.input_value = name .. " "
          s.draft = s.input_value
          s.hints_key = nil
          view:update()
        end,
      }),
    }
    if type(command.description) == "string" and command.description ~= "" then
      local look = { style = "small", max_lines = 1 }
      row[#row + 1] = ui.text(short_description(command.description), look)
    end
    rows[#rows + 1] = ui.row({ gap = 8, align_y = "center" }, row)
  end
  local look = { gap = 4, padding = 6, radius = 6, border = "border" }
  return ui.column(look, rows)
end

local function render(view)
  local s = view.state

  -- The conversation, its latest entries
  local body
  if #s.entries == 0 then
    body = empty_state(view)
  else
    body = conversation(view)
  end

  local column = { body }
  if s.plan and #s.plan > 0 then
    column[#column + 1] = ui.divider()
    column[#column + 1] = plan_node(s)
  end

  -- The box, the commands its "/" calls for, and its controls
  column[#column + 1] = ui.divider()
  local box = {}
  local hints = command_hints(view)
  if hints then
    box[#box + 1] = hints
  end
  box[#box + 1] = ui.textarea({
    id = "input",
    placeholder = s.busy and "Queue a message…" or "Ask the agent…",
    focus = true,
    value = s.input_value,
    history = typed_history(s),
    on_change = function(text) on_typing(view, text) end,
    on_submit = function(text)
      s.input_value = "" -- the box empties: a command picked again sets it again
      s.draft = ""
      send(view, text)
    end,
  })
  box[#box + 1] = controls(view)
  column[#column + 1] = ui.column({ padding = 10, gap = 8 }, box)
  return ui.column({ width = "grow", height = "grow" }, column)
end

-- --- typo ctl ------------------------------------------------------------------

-- typo ctl plugin <pane> <command>: another program (an agent in a terminal)
-- talks to the pane's agent as the user would, without the pane taking the
-- keys: send and ask a message, read the conversation, wait for the turn

-- The most of the conversation one answer holds (typo ctl's frame is 64 KB,
-- and JSON escapes text)
local READ_BUDGET = 40 * 1024
-- The end of a command's output an answer shows
local READ_TERMINAL_LINES = 20

-- The tool call waiting for an answer to its permission prompt, if any
local function waiting_permission(s)
  for i = #s.entries, 1, -1 do
    local entry = s.entries[i]
    if entry.kind == "tool" and entry.permission then
      return entry, i
    end
  end
  return nil
end

-- "working" while a turn, a start, a load or a queued message is under way,
-- "permission" while one waits for its answer, else "idle"
local function agent_state(s)
  if waiting_permission(s) then
    return "permission"
  end
  if s.busy or #s.queue > 0 or s.loading or (s.conn and not s.ready) then
    return "working"
  end
  return "idle"
end

-- A value from the agent as a status shows it: a line of at most
-- STATUS_CHARS bytes (nil stays nil), so the status fits beside the entries
local STATUS_CHARS = 1000
local STATUS_OPTIONS = 16

local function short(value)
  return value ~= nil and one_line(value, STATUS_CHARS) or nil
end

local function status_of(view)
  local s = view.state
  local status = {
    state = agent_state(s),
    status = s.status,
    agent = short(s.agent),
    title = short(s.title),
    mode = short(s.mode),
    entries = #s.entries,
    queued = #s.queue,
  }
  local entry = waiting_permission(s)
  if entry then
    local options = {}
    for k, option in ipairs(entry.permission.options) do
      if k > STATUS_OPTIONS then
        break
      end
      local id, name = short(option.optionId), short(option.name)
      options[#options + 1] = { id = id, name = name, kind = short(option.kind) }
    end
    status.permission = { title = short(entry.title), options = options }
  end
  return status
end

-- An entry as plain fields: what it is and its text
local function entry_fields(s, entry, i)
  local fields = { i = i, kind = entry.kind }
  if entry.kind == "user" or entry.kind == "text" or entry.kind == "thought" then
    fields.text = message_text(entry)
    fields.queued = entry.queued
  elseif entry.kind == "tool" then
    fields.title = entry.title
    fields.status = entry.status
    fields.tool = entry.tool_kind
    fields.waiting = entry.permission ~= nil or nil
    local t = entry.terminal_id ~= nil and s.terminals[entry.terminal_id]
    if t then
      fields.output = last_lines(terminal_text(t), READ_TERMINAL_LINES)
      fields.exit = t.exit_code
    end
    local paths = {}
    for _, item in ipairs(entry.content or {}) do
      if type(item) == "table" and item.type == "diff" then
        paths[#paths + 1] = relative(s, item.path)
      end
    end
    if #paths > 0 then
      fields.edited = paths
    end
  else
    fields.text = entry.text
  end
  return fields
end

-- The entry after the last message typed: where the latest turn starts
local function turn_start(s)
  for i = #s.entries, 1, -1 do
    if s.entries[i].kind == "user" and not s.entries[i].queued then
      return i
    end
  end
  return 1
end

-- The texts of an entry's fields that are cut when it doesn't fit an answer
local CUT_FIELDS = { "text", "output", "title" }

-- An entry's fields within `budget` bytes as JSON: its longest text halved
-- until they fit (`cut` says so), else only what it is
local function fit_fields(fields, budget)
  for _, key in ipairs(CUT_FIELDS) do
    local value = fields[key]
    if type(value) == "string" and #value > budget then
      fields[key] = cut_text(value, budget)
      fields.cut = true
    end
  end

  for _ = 1, 64 do
    if #json.encode(fields) <= budget then
      return fields
    end
    local longest, size = nil, 0
    for _, key in ipairs(CUT_FIELDS) do
      local value = fields[key]
      if type(value) == "string" and #value > size then
        longest, size = key, #value
      end
    end
    if not longest then
      break
    end
    fields[longest] = cut_text(fields[longest], math.floor(size / 2))
    fields.cut = true
  end
  return { i = fields.i, kind = fields.kind, cut = true }
end

-- Entries from `from` on, as many as READ_BUDGET holds (at least one, cut to
-- fit it if it is larger)
local function read_from(view, from)
  local s = view.state
  local out, size = {}, 0
  local i = math.max(1, from)
  while i <= #s.entries do
    local fields = fit_fields(entry_fields(s, s.entries[i], i), READ_BUDGET)
    local cost = #json.encode(fields)
    if #out > 0 and size + cost > READ_BUDGET then
      break
    end
    out[#out + 1] = fields
    size = size + cost
    i = i + 1
  end
  local result = status_of(view)
  result.from = math.max(1, from)
  result.next = i
  result.more = i <= #s.entries
  result.items = json.array(out)
  return result
end

local function index_of(s, entry)
  for i = #s.entries, 1, -1 do
    if s.entries[i] == entry then
      return i
    end
  end
  return nil
end

-- Requests waiting for the agent to stop working, answered as each change
-- lands (view:update): with the conversation from their message on, if they
-- sent one and it is still there, else the status
local function settle_waiters(view)
  local s = view.state
  if not s.waiters or #s.waiters == 0 or agent_state(s) == "working" then
    return
  end
  local waiters = s.waiters
  s.waiters = {}
  for _, w in ipairs(waiters) do
    local from = w.entry and index_of(s, w.entry)
    if from then
      w.request:reply(read_from(view, from))
    else
      w.request:reply(status_of(view))
    end
  end
end

-- Holds a request until the agent stops working (now, if it isn't)
local function hold(view, request, entry)
  local s = view.state
  s.waiters = s.waiters or {}
  s.waiters[#s.waiters + 1] = { request = request, entry = entry }
  settle_waiters(view)
end

-- The pane closing: what waits on it fails
local function fail_waiters(view)
  for _, w in ipairs(view.state.waiters or {}) do
    w.request:fail("the Agent pane closed")
  end
  view.state.waiters = {}
end

local function joined(args)
  return table.concat(args, " ")
end

local CONTROL = {
  send = {
    doc = "Sends a message as if typed (queued while the agent works): <text>",
    run = function(view, args)
      local text = joined(args)
      if text:match("^%s*$") then
        return nil, "send needs the message"
      end
      send(view, text)
      return status_of(view)
    end,
  },
  ask = {
    doc = "Sends a message and answers once the agent stops, with what it did: <text> " ..
      "(give typo ctl --timeout for long turns)",
    run = function(view, args, request)
      local entry = send(view, joined(args))
      if not entry then
        return nil, "ask needs the message"
      end
      hold(view, request, entry)
    end,
  },
  read = {
    doc = "The conversation from entry <from> (default: the latest turn); next and more " ..
      "say where to go on",
    run = function(view, args)
      local from = tonumber(args[1]) or turn_start(view.state)
      return read_from(view, from)
    end,
  },
  status = {
    doc = "Whether the agent is working, idle or waits for a permission answer",
    run = function(view) return status_of(view) end,
  },
  wait = {
    doc = "Answers once the agent stops working (idle, or a permission prompt waits)",
    run = function(view, _, request) hold(view, request, nil) end,
  },
  permit = {
    doc = "Answers the waiting permission prompt: allow, deny or an option's id",
    run = function(view, args)
      local entry = waiting_permission(view.state)
      if not entry then
        return nil, "no permission prompt waits"
      end
      local want = args[1] or ""
      for _, option in ipairs(entry.permission.options) do
        local kind = tostring(option.kind)
        local fits = option.optionId == want
          or (want == "allow" and kind == "allow_once")
          or (want == "deny" and kind == "reject_once")
        if fits then
          answer_permission(view, entry, option.optionId)
          return status_of(view)
        end
      end
      return nil, "permit takes allow, deny or one of the prompt's option ids"
    end,
  },
  cancel = {
    doc = "Stops the turn under way and drops the queued messages",
    run = function(view)
      cancel(view)
      return status_of(view)
    end,
  },
  new = {
    doc = "Starts a new conversation",
    run = function(view)
      new_conversation(view)
      return status_of(view)
    end,
  },
}

-- --- The pane and its commands ------------------------------------------------

typo.ui.register_pane("agent", {
  control = CONTROL,
  title = "Agent",
  open = function(view, saved)
    local s = view.state

    -- Every change ends with an update: typo ctl's waits are answered then
    local update = view.update
    view.update = function(self)
      update(self)
      settle_waiters(self)
    end

    reset(view)
    if type(saved) == "table" and type(saved.session_id) == "string" then
      s.session_id = saved.session_id
      if type(saved.title) == "string" then
        set_title(view, saved.title)
      end
    end
    s.root = typo.call("project.root").root or ""

    -- A restored conversation loads once the user asks for it (Continue, or
    -- a message), as the session it comes from may be a repository's, which
    -- mustn't start a program by itself; messages asked for before the pane
    -- opened go now
    s.resumable = s.session_id ~= nil
    local waiting = unsent
    unsent = {}
    for _, text in ipairs(waiting) do
      send(view, text)
    end
    view:update()
  end,
  close = function(view)
    fail_waiters(view)
    if view.state.ticker then
      view.state.ticker:cancel()
      view.state.ticker = nil
    end
    stop_agent(view.state)
  end,
  render = render,
})

local function agent_view()
  return typo.ui.views("agent")[1]
end

-- Shows the Agent pane, opening one if there is none; its view, if open yet
local function open_pane()
  local view = agent_view()
  if view then
    typo.call("panes.focus_view", { view = view.id })
    return view
  end
  return typo.ui.open_pane("agent", { focus = true })
end

typo.commands.register("open", open_pane)

typo.commands.register("new_session", function()
  local view = agent_view()
  if view then
    new_conversation(view)
  else
    open_pane()
  end
end)

-- Sends the selection in the file in use, with where it is: at once if the
-- pane is open, else once it opens
typo.commands.register("ask_about_selection", function()
  local current = typo.call("editor.current")
  if type(current) ~= "table" or current.selection == "" then
    typo.call("notify", { title = "Agent", text = "Select some code first." })
    return
  end

  local view = agent_view()
  local root = view and view.state.root or typo.call("project.root").root or ""
  local where = format("%s, line %d", relative({ root = root }, current.path), current.line)
  local text = format("Explain this code from %s:\n```\n%s\n```", where, current.selection)

  if view then
    typo.call("panes.focus_view", { view = view.id })
    send(view, text)
  else
    unsent[#unsent + 1] = text
    open_pane()
  end
end)

-- A pane's tree past typo's limits all the same (Markdown took more nodes
-- than counted): it shows fewer entries from now on
typo.on("tree_cut", function(info)
  for _, view in ipairs(typo.ui.views("agent")) do
    if view.id == info.view then
      local s = view.state
      local budget = s.node_budget or LOG_NODES
      s.node_budget = math.max(math.floor(budget * 0.7), LOG_NODES_LEAST)
      view:update()
    end
  end
end)

-- Settings changed: a new model applies to the sessions under way; a new
-- command takes effect with the next agent
typo.on("settings", function()
  for _, view in ipairs(typo.ui.views("agent")) do
    if view.state.conn and view.state.ready then
      apply_model(view, view.state.conn)
    end
  end
end)
