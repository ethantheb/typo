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
--
-- This file has the connection, the session and the messages; transcript.lua
-- what the agent sent (its subagents' too), view.lua the drawing, usage.lua the
-- ring and the limits, history.lua the recent chats, prompt.lua what a
-- permission prompt shows, exact.lua a call as it was sent, forms.lua the
-- agent's questions and control.lua `typo ctl plugin`.

local json = typo.json
local format = string.format

local transcript = require("transcript")
local exact = require("exact")
local forms = require("forms")
local history = require("history")
local usage = require("usage")
local prompt = require("prompt")
local drawing = require("view")
local control = require("control")

local text_of, list_of = transcript.text_of, transcript.list_of
local message_text, one_line = transcript.message_text, transcript.one_line
local cut_text = transcript.cut_text

local PROTOCOL_VERSION = 1
local MB = 1024 * 1024
-- The agent's last lines, shown if it ends badly, and the most of each
local STDERR_LINES = 20
local STDERR_CHARS = 2000
-- The longest message taken from the agent (a file it writes comes in one)
local LINE_MAX = 96 * MB
-- Of a message that can't be read: what the pane shows, and the most strings,
-- brackets and escapes passed over to find its id
local UNREAD_SHOWN = 200
local UNREAD_STEPS = 200000
-- The queued messages kept with the pane for a restart: how many bytes of them
-- as JSON (typo keeps 4 KB of a pane's state), and how many are read back
local KEPT_QUEUE = 3000
local KEPT_QUEUE_MAX = 32

-- What the agent is told of where it runs, added to its system prompt
local SYSTEM_PROMPT = [[
You are running inside typo, a code editor, in its Agent pane. Your file reads
and writes go through typo: an open file reads as its editor has it, unsaved
edits included, and a write to an open file lands in its editor as one undo
step. Your shell commands can control this typo window with `typo ctl
<command>` (TYPO_IPC is set): open files and diffs beside the pane, arrange
panes, take screenshots, and more if the user's settings let you (`typo ctl
permissions` says what). Run `typo ctl --skill` once for its manual before you
use it. Your pane is `self` there.]]

-- Messages for a pane that isn't open yet (Ask about the selection)
local unsent = {}

-- --- Helpers -------------------------------------------------------------------

-- Adds an entry to the user's conversation
local function add(s, entry)
  return transcript.add(s, s, entry)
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

-- What the pane keeps for a restart: the session, its title and the messages
-- still queued, each that fits. The row of one that doesn't says so (`unkept`),
-- and a restored pane how many there were
local function keep_state(view)
  local s = view.state
  local queue, size, lost = {}, 0, 0
  for _, item in ipairs(s.queue) do
    -- One the agent may have is kept as that
    local maybe = item.steering ~= nil or item.held == "maybe"
    local kept = maybe and { text = item.text, maybe = true } or item.text
    local more = #json.encode(kept) + 1
    item.unkept = size + more > KEPT_QUEUE or #queue >= KEPT_QUEUE_MAX or nil
    if item.unkept then
      lost = lost + 1
    else
      size = size + more
      queue[#queue + 1] = kept
    end
  end
  view:set_state({
    session_id = s.session_id,
    title = s.title and one_line(s.title, 200),
    queue = #queue > 0 and queue or nil,
    lost = lost > 0 and lost or nil,
  })
end

-- Gives a message that waits the number its buttons' ids are made of: its own,
-- so a press as the queue changes never acts on another
local function number_item(s, item)
  s.next_item_uid = (s.next_item_uid or 0) + 1
  item.uid = s.next_item_uid
  return item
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
-- an error if it couldn't go. An error that isn't the agent's own says what is
-- known of the request: `unsent`, or `unknown` when the agent may have done it.
-- Whether it went
function Conn:request(method, params, on_done)
  self.next_id = self.next_id + 1
  local id = self.next_id
  self.pending[id] = on_done or function() end
  local went = self:send({ id = id, method = method, params = params })
  if not went and self.pending[id] then
    local fn = self.pending[id]
    self.pending[id] = nil
    fn(nil, { message = "typo couldn't write to the agent", unsent = true })
  end
  return went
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
    fn(nil, { message = reason, unknown = true })
  end
end

-- --- What waits for the user ---------------------------------------------------

-- The agent's permission prompts and questions wait in `s.asks`, first come
-- first shown: { kind = "permission" or "form", id, uid (one of a kind in the
-- pane, so each settles anew), conn, sub (the subagent asking, nil for the agent
-- itself), and a permission's entry, call (as asked about) and options or a
-- form's fields }

-- Answers one as cancelled, whatever it is
local function answer_cancelled(ask)
  if ask.kind == "form" then
    ask.conn:respond(ask.id, { action = "cancel" })
  else
    ask.conn:respond(ask.id, { outcome = { outcome = "cancelled" } })
  end
end

local function forget_ask(s, ask)
  for i, waiting in ipairs(s.asks) do
    if waiting == ask then
      table.remove(s.asks, i)
      break
    end
  end
  if ask.entry and ask.entry.permission == ask then
    ask.entry.permission = nil
  end
end

-- Takes back what `which(ask)` picks, answered as cancelled unless `silent`
local function drop_asks(s, which, silent)
  for i = #s.asks, 1, -1 do
    local ask = s.asks[i]
    if which(ask) then
      forget_ask(s, ask)
      if not silent then
        answer_cancelled(ask)
      end
    end
  end
end

-- Answers a permission prompt (nil: cancelled)
local function answer_permission(view, ask, option_id)
  local s = view.state
  forget_ask(s, ask)
  if option_id == nil then
    answer_cancelled(ask)
  else
    ask.conn:respond(ask.id, { outcome = { outcome = "selected", optionId = option_id } })
  end
  s.status = nil
  view:update()
end

-- Answers the agent's questions (nil: skipped)
local function answer_form(view, ask, content)
  forget_ask(view.state, ask)
  if content then
    ask.conn:respond(ask.id, { action = "accept", content = content })
  else
    ask.conn:respond(ask.id, { action = "decline" })
  end
  view:update()
end

-- --- Session updates ----------------------------------------------------------

-- What the status line says while a tool of a kind runs: a word, as its line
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
  subagent_update = true,
  session_message = true,
  notice = true,
  compaction_update = true,
}

local tick

-- An update that adds to a conversation, the user's or a subagent's
local function on_log_update(view, log, u, line)
  local s = view.state
  local kind = u.sessionUpdate
  if kind == "agent_message_chunk" then
    transcript.on_chunk(s, log, "text", u)
  elseif kind == "user_message_chunk" then
    transcript.on_chunk(s, log, log == s and "user" or "asked", u)
  elseif kind == "agent_thought_chunk" then
    transcript.on_chunk(s, log, "thought", u)
  elseif (kind == "tool_call" or kind == "tool_call_update") and u.toolCallId ~= nil then
    local entry = transcript.tool_entry(s, log, u.toolCallId)
    local taken
    if exact.told(u) then
      taken = exact.take(line, "update") or false
    end
    transcript.merge_tool(s, entry, u, taken)
    transcript.on_terminal_meta(s, log, entry, u._meta)
  elseif kind == "notice" then
    transcript.on_notice(s, log, u)
  elseif kind == "compaction_update" then
    transcript.on_compaction(s, log, u)
  elseif kind == "session_message" then
    transcript.on_session_message(s, u)
  elseif kind == "subagent_update" then
    local sub = transcript.on_subagent(s, log, u, s.loading)
    if sub and not transcript.sub_running(sub) then
      drop_asks(s, function(ask) return ask.sub == sub end)
    end
    tick(view)
  end
end

-- What the last update of the user's conversation says the agent is doing
local function status_after(s, u)
  local kind = u.sessionUpdate
  if kind == "agent_message_chunk" then
    return "Writing…"
  elseif kind == "agent_thought_chunk" then
    return "Thinking…"
  elseif kind == "tool_call" or kind == "tool_call_update" then
    local entry = s.tools[u.toolCallId]
    if entry and transcript.running(entry) then
      return TOOL_STATUS[entry.tool_kind] or "Working…"
    end
  end
  return s.status
end

local function on_update(view, u, line)
  local s = view.state
  local kind = u.sessionUpdate
  if kind == "plan" then
    s.plan = list_of(u.entries)
  elseif kind == "available_commands_update" then
    s.commands = list_of(u.availableCommands)
  elseif kind == "current_mode_update" then
    s.mode = u.currentModeId
  elseif kind == "config_option_update" then
    s.config = list_of(u.configOptions)
  elseif kind == "usage_update" then
    s.usage = u
    usage.on_rate_limit(u._meta)
  elseif kind == "session_info_update" then
    if type(u.title) == "string" then
      set_title(view, u.title)
      keep_state(view)
    end
  else
    on_log_update(view, s, u, line)
    if s.busy then
      s.status = status_after(s, u)
    end
  end
end

-- An update (`line` as it came) is for a conversation: the pane's, one of its
-- subagents', or none of them (a session left since). A conversation the pane
-- shows already (a new agent loading it after the last one ended) isn't shown
-- again
local function on_session_update(view, conn, params, line)
  local s = view.state
  local u = params.update
  if type(u) ~= "table" then
    return
  end
  local sub = type(params.sessionId) == "string" and s.subs[params.sessionId]
  local again = s.loading and s.quiet_load

  if conn.hidden and params.sessionId == conn.hidden.id then
    usage.on_hidden(conn, u)
  elseif sub then
    if not again then
      on_log_update(view, sub, u, line)
    end
  elseif params.sessionId == s.session_id and not (again and REPLAYED[u.sessionUpdate]) then
    on_update(view, u, line)
  end
end

-- --- Requests from the agent --------------------------------------------------

local function on_permission(view, conn, id, params, line)
  if type(params.toolCall) ~= "table" then
    conn:fail(id, -32602, "session/request_permission takes a tool call")
    return
  end
  local s = view.state
  local sub = transcript.sub_of(s, params.sessionId)
  local log = sub or s
  local call = params.toolCall
  local call_id = call.toolCallId or ("permission" .. tostring(id))
  local entry = transcript.tool_entry(s, log, call_id)
  local taken = exact.take(line, "toolCall")
  transcript.merge_tool(s, entry, call, taken or false)

  local options = {}
  for _, option in ipairs(list_of(params.options)) do
    if type(option) == "table" then
      options[#options + 1] = option
    end
  end
  s.next_uid = (s.next_uid or 0) + 1
  local ask = { kind = "permission", id = id, uid = s.next_uid, conn = conn, sub = sub }
  ask.entry, ask.call, ask.options = entry, prompt.call_of(entry, taken), options
  entry.permission = ask
  s.asks[#s.asks + 1] = ask
end

-- The agent's questions, as a form; refused when they can't be shown
local function on_question(view, conn, id, params)
  local s = view.state
  local form, problem = forms.parse(params)
  if not form then
    conn:fail(id, -32602, "typo can't show the form: " .. tostring(problem))
    return
  end
  s.next_uid = (s.next_uid or 0) + 1
  form.uid = s.next_uid
  local ask = { kind = "form", id = id, uid = form.uid, conn = conn, form = form }
  ask.sub = transcript.sub_of(s, params.sessionId)
  s.asks[#s.asks + 1] = ask
end

local function handle_request(view, conn, msg, line)
  local params = type(msg.params) == "table" and msg.params or {}
  if msg.method == "session/request_permission" then
    on_permission(view, conn, msg.id, params, line)

  elseif msg.method == "elicitation/create" then
    on_question(view, conn, msg.id, params)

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
local function on_request(view, conn, msg, line)
  local ok, err = pcall(handle_request, view, conn, msg, line)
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

-- The agent takes a request back (`$/cancel_request`): its prompt goes
local function on_taken_back(view, conn, msg)
  local params = type(msg.params) == "table" and msg.params or {}
  drop_asks(view.state, function(ask)
    return ask.conn == conn and ask.id == params.requestId
  end)
end

-- The keys that tell a request from an answer
local MESSAGE_KEYS = {
  method = "request", params = "request", result = "answer", error = "answer",
}

-- What the pane says of messages it couldn't read and couldn't answer: one
-- entry for each agent, counting them, with the start of the last one
local function tell_unread(view, conn, line, problem)
  conn.unread = (conn.unread or 0) + 1
  local what = conn.unread == 1 and "a message" or format("%d messages", conn.unread)
  local start = cut_text(line, UNREAD_SHOWN):gsub("%c", " ")
  local text = format("The agent sent %s typo couldn't read: %s\n%s", what, problem, start)
  if conn.unread_entry then
    conn.unread_entry.text = text
  else
    conn.unread_entry = add(view.state, { kind = "error", text = text })
  end
end

-- Where the JSON string starting at `at` ends (after its quote); nil if it
-- doesn't, or `budget` ran out
local function string_end(line, at, budget)
  at = at + 1
  while budget.steps > 0 do
    budget.steps = budget.steps - 1
    local found, _, char = line:find('(["\\%c])', at)
    if char == '"' then
      return found + 1
    elseif char ~= "\\" then
      return nil
    end
    at = found + 2
  end
end

-- Where the object or array starting at `at` ends, its brackets all matched
local function nested_end(line, at, budget)
  local open, depth = {}, 0
  while budget.steps > 0 do
    budget.steps = budget.steps - 1
    local found, _, char = line:find('(["%[%]{}])', at)
    if not found then
      return nil
    end
    at = found + 1
    if char == '"' then
      at = string_end(line, found, budget)
      if not at then
        return nil
      end
    elseif char == "{" or char == "[" then
      depth = depth + 1
      open[depth] = char == "{" and "}" or "]"
    elseif open[depth] ~= char then
      return nil
    else
      depth = depth - 1
      if depth == 0 then
        return at
      end
    end
  end
end

-- What is surely a message's own of a line that can't be decoded: its `id`
-- as written, and whether it is a request or an answer (by its keys). The
-- members up to its first object or array are read as they come; those after
-- count only when the whole line is one object, its brackets matched
local function own_members(line, cut)
  local found, first_part = {}, nil
  local budget = { steps = UNREAD_STEPS }
  local at = line:match("^%s*{()")
  while at do
    local quote = line:match('^%s*()"', at)
    local after_key = quote and string_end(line, quote, budget)
    local value = after_key and line:match("^%s*:%s*()", after_key)
    if not value then
      break
    end
    local key = line:sub(quote + 1, after_key - 2)
    if MESSAGE_KEYS[key] then
      found[MESSAGE_KEYS[key]] = true
    end

    local first, after = line:sub(value, value), nil
    if first == "{" or first == "[" then
      first_part = first_part
        or { id = found.id, request = found.request, answer = found.answer }
      after = nested_end(line, value, budget)
    elseif first == '"' then
      after = string_end(line, value, budget)
    else
      after = line:match("^[%w+.-]+()", value)
    end

    -- A value is whole once what follows it is there
    local mark, next_at
    if after then
      mark, next_at = line:match("^%s*([,}])()", after)
    end
    if mark and key == "id" then
      found.id = found.id == nil and line:sub(value, after - 1) or false -- twice: neither
    end
    if mark == "}" then
      if not cut and not line:find("%S", next_at) then
        return found
      end
      return first_part or {}
    end
    at = next_at
  end
  return first_part or found
end

-- An id as JSON has it: a string, or a number that is written back the same
local function read_id(text)
  local list = text and json.decode("[" .. text .. "]")
  local id = list and list[1]
  if type(id) == "string" or (type(id) == "number" and json.encode(id) == text) then
    return id
  end
end

-- A message typo can't read: longer than LINE_MAX (it came cut), not JSON,
-- or nested or large past what decoding takes. A request gets an error, an
-- answer typo waits for fails, when its id and which of them it is are
-- surely its own (own_members). Whether its sender or what waits for it was
-- told
local function on_unread_line(conn, line, cut, code, problem)
  local own = own_members(line, cut)
  local id = read_id(own.id)
  if id == nil or own.request == own.answer then
    return false
  end

  if own.request then
    conn:fail(id, code, problem)
    return true
  elseif conn.pending[id] then
    local fn = conn.pending[id]
    conn.pending[id] = nil
    fn(nil, { message = "typo couldn't read the agent's answer: " .. problem, unknown = true })
    return true
  end
  return false
end

-- Whether a request from the agent is about the pane's conversation or one of
-- its subagents: one about a session left since (New) is answered as one from
-- an agent replaced
local function for_session(s, msg)
  local session = type(msg.params) == "table" and msg.params.sessionId
  return not session or session == s.session_id or transcript.sub_of(s, session) ~= nil
end

-- --- The process ---------------------------------------------------------------

local start, send_next, set_mode, next_item

-- A message from the agent. One from an agent replaced since only has its
-- requests answered (and its answers go to callbacks that check they are
-- current)
local function on_line(view, conn, line, cut)
  local stale = view.state.conn ~= conn
  local msg, invalid
  if not cut then
    if not line:find("%S") then
      return
    end
    msg, invalid = json.decode(line)
  end

  if type(msg) ~= "table" then
    local code, problem = -32600, "it isn't a JSON-RPC message"
    if cut then
      problem = format("it is larger than typo takes (%d MB)", math.floor(LINE_MAX / MB))
    elseif invalid then
      code, problem = -32700, tostring(invalid)
    end
    local told = on_unread_line(conn, line, cut, code, problem)
    if not told and not stale then
      tell_unread(view, conn, line, problem)
    end
    view:update()
    return
  end

  if msg.method and msg.id ~= nil then
    if stale or not for_session(view.state, msg) then
      answer_stale(conn, msg)
    else
      on_request(view, conn, msg, line)
    end
  elseif msg.method == "session/update" then
    if not stale and type(msg.params) == "table" then
      on_session_update(view, conn, msg.params, line)
    end
  elseif msg.method == "$/cancel_request" then
    on_taken_back(view, conn, msg)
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

-- The subagents of an agent that ended, or of a conversation left, end with it
local function end_subagents(s)
  for _, sub in ipairs(transcript.running_subs(s)) do
    sub.state, sub.ended = "gone", os.time()
    transcript.cancel_tools(sub)
  end
  s.extra_subs, s.extra_count = {}, 0
end

-- Ends the pane's agent (a new one starts with the next message)
local function stop_agent(s)
  local conn = s.conn
  if not conn then
    return
  end
  drop_asks(s, function(ask) return ask.conn == conn end)
  end_subagents(s)
  s.conn, s.ready, s.opening = nil, false, false
  s.chats_loading = false
  conn.stopping = true
  if conn.proc then
    conn.proc:kill()
  end
end

-- The queued messages wait for the user, who sends, edits or removes them: a
-- turn was stopped, or the agent couldn't take them. Nothing typed is lost. One
-- on its way to the agent (`steering`) is its answer's to settle; without one
-- it is held as "maybe": the agent may have it already
local function hold_queue(view, reason)
  for _, item in ipairs(view.state.queue) do
    item.held = item.held or reason
  end
end

-- The agent couldn't be started, or start a session: the pane says why, its
-- agent ends and the queued messages are held, so nothing waits for it; the
-- next message starts another
local function failed(view, text)
  local s = view.state
  add(s, { kind = "error", text = text })
  stop_agent(s)
  hold_queue(view, "failed")
  s.busy, s.status, s.loading, s.opening = false, nil, false, false
  view:update()
end

-- Asks the agent to change one of the session's options; the select shows it
-- once the agent agrees. `what` names it in the error, if it says no
local function set_option(view, id, value, what)
  local s = view.state
  local conn, epoch = s.conn, s.epoch
  local params = { sessionId = s.session_id, configId = id, value = value }
  conn:request("session/set_config_option", params, function(result, err)
    if not current(view, conn, epoch) then
      return
    end
    if result and result.configOptions then
      s.config = list_of(result.configOptions)
    elseif not result and what then
      add(s, { kind = "error", text = format("The agent didn't change its %s: %s", what, why(err)) })
    end
    view:update()
  end)
end

-- The model setting, for a new or loaded session
local function apply_model(view)
  local model = typo.settings.model
  if type(model) == "string" and model ~= "" then
    set_option(view, "model", model, nil)
  end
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
local function session_ready(view, result)
  local s = view.state
  s.ready, s.opening = true, false
  s.shown_session = s.session_id
  if type(result.modes) == "table" then
    s.modes = list_of(result.modes.availableModes)
    s.mode = result.modes.currentModeId
  end
  if result.configOptions ~= nil then
    s.config = list_of(result.configOptions)
  end
  keep_state(view)

  apply_model(view)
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

local function new_session(view)
  local s = view.state
  local conn, epoch = s.conn, s.epoch
  s.opening, s.resumable = true, nil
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
    session_ready(view, result)
  end)
end

-- The pane's conversation can't go on: a new one starts. What is queued was
-- written for the one before, so it waits for the user
local function leave_unloaded(view, reason)
  local s = view.state
  hold_queue(view, "left")
  add(s, { kind = "note", text = reason .. ". This is a new one" })
  s.session_id = nil
  set_title(view, nil)
  keep_state(view)
  new_session(view)
end

-- A session from before a restart, or one of the recent chats: the agent
-- replays it as updates, shown unless the pane shows that conversation already
local function load_session(view)
  local s = view.state
  s.loading, s.opening, s.resumable = true, true, nil
  s.quiet_load = s.session_id == s.shown_session
  s.status = "Loading the conversation…"
  local conn, epoch = s.conn, s.epoch
  local params = { sessionId = s.session_id, cwd = s.root, mcpServers = json.array() }
  add_system_prompt(s, params)
  conn:request("session/load", params, function(result, err)
    if not current(view, conn, epoch) then
      return
    end
    s.loading = false
    if not result then
      leave_unloaded(view, "Couldn't load the last conversation: " .. why(err))
      return
    end
    add(s, { kind = "note", text = "Conversation loaded" })
    session_ready(view, result)
  end)
end

-- Opens the pane's session: the one it has, if the agent loads sessions, else
-- a new one
local function open_session(view)
  local s = view.state
  if s.session_id and s.can_load then
    load_session(view)
  elseif s.session_id then
    leave_unloaded(view, "This agent doesn't load conversations")
  else
    new_session(view)
  end
end

local function on_initialized(view, conn, result)
  local s = view.state
  local caps = list_of(result.agentCapabilities)
  local info = list_of(result.agentInfo)
  local name = info.title or info.name
  s.agent = type(name) == "string" and name or nil
  s.agent_name = text_of(info.name)

  -- What it can do
  local session = list_of(caps.sessionCapabilities)
  local steering = list_of(list_of(result._meta).steering)
  s.can_load = caps.loadSession == true
  s.can_list = session.list ~= nil
  s.can_close = session.close ~= nil
  s.can_steer = steering.supported == true
  s.takes_prompt = session.systemPrompt ~= nil
  conn.initialized = true

  if s.history_open then
    history.fetch(view)
  end
  if conn.for_list and not next_item(s) then
    -- Started to list the chats: the one chosen, or the next message, opens
    -- a session
    s.status = nil
    return
  end
  open_session(view)
end

-- The agent ended: what is awaited fails, and the pane says why unless it
-- was asked to end
local function on_exit(view, conn, code)
  local s = view.state
  conn.proc = nil

  -- Its prompts can't be answered now
  drop_asks(s, function(ask) return ask.conn == conn end, true)

  -- No longer the pane's before what it was to answer fails, so the
  -- callbacks see it is gone (and a failed turn doesn't send the next)
  local mine = s.conn == conn
  if mine then
    s.conn, s.ready, s.busy, s.status, s.loading = nil, false, false, nil, false
    s.opening, s.chats_loading = false, false
    transcript.cancel_tools(s)
    end_subagents(s)

    -- Held first: a message left to go would start another agent, unasked
    if not conn.stopping then
      hold_queue(view, "ended")
    end
  end
  conn:fail_pending("the agent ended")

  if mine and not conn.stopping then
    local text = format("The agent ended (exit code %s)", tostring(code))
    if #conn.stderr > 0 then
      text = text .. ":\n" .. table.concat(conn.stderr, "\n")
    end
    add(s, { kind = "error", text = text })
  end
  if mine then
    keep_state(view)
  end
  view:update()
end

-- What typo offers the agent
local function client_capabilities()
  return {
    fs = { readTextFile = true, writeTextFile = true },
    -- Commands run on the agent's side; their output streams to the pane
    terminal = false,
    subagents = {},
    session = { notices = {}, compaction = {} },
    elicitation = { form = {} },
    _meta = { terminal_output = true, terminal_output_delta = true },
  }
end

-- Starts the agent, then its session; `for_list` to list the chats only
start = function(view, for_list)
  local s = view.state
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
  conn.for_list = for_list
  local proc, err = typo.process.spawn({
    cmd = command,
    cwd = s.root,
    line_max = LINE_MAX,
    control = view.id, -- it and its commands reach the window as this pane
    on_stdout = function(line, _, cut) on_line(view, conn, line, cut) end,
    on_stderr = function(line)
      conn.stderr[#conn.stderr + 1] = cut_text(line, STDERR_CHARS)
      if #conn.stderr > STDERR_LINES then
        table.remove(conn.stderr, 1)
      end
    end,
    on_exit = function(code) on_exit(view, conn, code) end,
  })
  if not proc then
    -- What was queued for it is held, as when an agent ends
    add(s, { kind = "install", text = tostring(err) })
    s.history_open = false
    hold_queue(view, "failed")
    view:update()
    return
  end

  conn.proc = proc
  s.conn = conn
  if not for_list then
    s.resumable = nil
  end
  s.status = "Starting the agent…"
  local epoch = s.epoch
  local params = {
    protocolVersion = PROTOCOL_VERSION,
    clientCapabilities = client_capabilities(),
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

-- While a turn or a subagent runs, the pane is drawn again each second for the
-- time it has taken; one timer at a time, none once they end
tick = function(view)
  local s = view.state
  if s.ticker or not (s.busy or #transcript.running_subs(s) > 0) then
    return
  end
  s.ticker = typo.after(1000, function()
    s.ticker = nil
    view:update()
    tick(view)
  end)
end

-- The first queued message that isn't held, and its place; none while one is on
-- its way into a turn, as it comes before them and may yet be the next
next_item = function(s)
  local first, at
  for i, item in ipairs(s.queue) do
    if item.steering then
      return nil
    elseif not item.held and not first then
      first, at = item, i
    end
  end
  return first, at
end

local function take_item(s, item)
  for i, queued in ipairs(s.queue) do
    if queued == item then
      table.remove(s.queue, i)
      return true
    end
  end
  return false
end

-- A plan all done goes with the next message: the agent makes a new one
local function forget_done_plan(s)
  for _, step in ipairs(s.plan or {}) do
    if type(step) == "table" and step.status ~= "completed" then
      return
    end
  end
  s.plan = nil
end

-- Sends the next queued message once the pane knows its project and the
-- agent is ready and idle
send_next = function(view)
  local s = view.state
  local item, at = next_item(s)
  if s.busy or not item or s.root == nil then
    return
  end
  if s.root == "" then
    -- ACP sessions need an absolute folder
    hold_queue(view, "failed")
    add(s, { kind = "error", text = "Open a folder first: the agent works in a project's folder." })
    return
  end
  if not s.conn then
    start(view)
    return
  end
  if s.conn.initialized and not s.ready and not s.opening then
    open_session(view)
    return
  end

  -- Not ready yet, or one that can't be written to (its end comes, which
  -- holds the queue and says why)
  if not s.ready or s.conn.broken then
    return
  end

  -- Its answer. One that can't be written goes back, held: the agent ends then,
  -- which says why
  table.remove(s.queue, at)
  keep_state(view)
  local conn, epoch, turn = s.conn, s.epoch, s.turn + 1
  local params = { sessionId = s.session_id, prompt = { { type = "text", text = item.text } } }
  local went = conn:request("session/prompt", params, function(result, err)
    if not current(view, conn, epoch) or s.turn ~= turn then
      return
    end
    s.busy, s.status = false, nil
    if not result then
      -- What failed this one (a limit, no network) would fail the next
      add(s, { kind = "error", text = why(err) })
      hold_queue(view, "failed")
    elseif result.stopReason == "cancelled" then
      add(s, { kind = "note", text = "Stopped" })
    elseif result.stopReason ~= "end_turn" then
      add(s, { kind = "note", text = "Ended: " .. tostring(result.stopReason) })
    end
    view:update()
    send_next(view)
  end)
  if not went then
    item.held = "failed"
    table.insert(s.queue, at, item)
    keep_state(view)
    return
  end

  forget_done_plan(s)
  item.entry = add(s, { kind = "user", parts = { item.text }, typed = true })
  s.window_end, s.reveal = nil, nil -- back to the latest entries, where it is
  drawing.show_all(s)
  s.queue_lost = nil
  s.busy = true
  s.status = "Working…"
  s.turn_started = os.time()
  tick(view)
  s.turn = turn
end

-- Queues a message: it goes when the agent is free, so Enter never loses one.
-- Its item (`entry` once it went), if it wasn't empty
local function send(view, text)
  local s = view.state
  text = text:gsub("^%s+", ""):gsub("%s+$", "")
  if text == "" then
    return nil
  end

  local item = { text = text }
  s.queue[#s.queue + 1] = item
  send_next(view)
  if not item.entry then
    number_item(s, item)
    keep_state(view)
  end
  view:update()
  return item
end

-- Sends a queued message now: into the turn under way when the agent can be
-- steered, else as the next one
local function send_now(view, item)
  local s = view.state
  if item.steering or item.entry then
    return
  end
  item.held, item.unsettled = nil, nil
  if not s.busy or not s.can_steer then
    if take_item(s, item) then
      table.insert(s.queue, 1, item)
    end
    send_next(view)
    view:update()
    return
  end

  -- `steering` is this try's own, so its answer doesn't settle a later one
  local try = {}
  item.steering = try
  keep_state(view)
  local conn, epoch = s.conn, s.epoch
  local params = {
    sessionId = s.session_id,
    prompt = { { type = "text", text = item.text } },
    _meta = { steering = { idleBehavior = "promptRequired" } },
  }
  conn:request("_session/steering", params, function(result, err)
    if item.steering ~= try and item.unsettled ~= try then
      return -- sent again since, or taken back
    end
    item.steering, item.unsettled = nil, nil
    local here = current(view, conn, epoch)
    if result and result.outcome ~= "promptRequired" then
      -- It went, to a conversation left since or to this one
      if take_item(s, item) and here then
        item.entry = add(s, { kind = "user", parts = { item.text }, typed = true, steered = true })
      end
    elseif err and err.unknown then
      item.held = "maybe"
      if here then
        add(s, { kind = "error", text = "The message may have been sent: " .. why(err) })
      end
    elseif not here then
      item.held = "left"
    elseif result and not item.held then
      -- The turn ended meanwhile: it is the next one
      if take_item(s, item) then
        table.insert(s.queue, 1, item)
      end
    elseif not result then
      add(s, { kind = "error", text = "The message waits for the turn's end: " .. why(err) })
    end
    keep_state(view)
    if here then
      send_next(view) -- what waited for this
    end
    view:update()
  end)
  view:update()
end

-- Lets every held message go, in order, but those the agent may have
local function send_held(view)
  for _, item in ipairs(view.state.queue) do
    if item.held ~= "maybe" then
      item.held = nil
    end
  end
  send_next(view)
  view:update()
end

-- Whether a queued message can still be taken back: not once it is on its way
local function remove_queued(view, item)
  if item.steering then
    return false
  end
  take_item(view.state, item)
  keep_state(view)
  view:update()
  return true
end

-- Puts a queued message back in the box, before what is typed there
local function edit_queued(view, item)
  local s = view.state
  if item.steering or not take_item(s, item) then
    return
  end
  local draft = s.draft or ""
  s.input_value = draft ~= "" and (item.text .. "\n\n" .. draft) or item.text
  s.draft = s.input_value
  keep_state(view)
  view:update()
end

-- Stops the turn under way (the agent keeps the conversation, and what it does
-- in the background goes on); the queued messages are held
local function cancel(view)
  local s = view.state
  drop_asks(s, function(ask) return ask.sub == nil end)
  if s.conn and s.busy then
    s.conn:notify("session/cancel", { sessionId = s.session_id })
    transcript.cancel_tools(s)
  end
  hold_queue(view, "stopped")
  keep_state(view)
  view:update()
end

-- Stops a subagent, if it can be
local function cancel_sub(view, sub)
  local s = view.state
  if not s.conn or not sub.can_cancel or not transcript.sub_running(sub) then
    return
  end
  drop_asks(s, function(ask) return ask.sub == sub end)
  s.conn:notify("session/cancel", { sessionId = sub.id })
  sub.stopping = true
  view:update()
end

-- --- Conversations -------------------------------------------------------------

-- An empty conversation; answers about the one before it change nothing. The
-- queued messages stay, held
local function reset(view)
  local s = view.state
  transcript.clear_log(s)
  s.holders, s.bulk = {}, 0
  if s.conn then
    s.conn.unread, s.conn.unread_entry = nil, nil
  end
  s.queue = s.queue or {}
  for _, item in ipairs(s.queue) do
    -- One whose answer hasn't come: it is still taken, if it ever does
    if item.steering then
      item.held, item.unsettled, item.steering = "maybe", item.steering, nil
    end
  end
  hold_queue(view, "left")
  s.asks, s.subs, s.sub_order = {}, {}, {}
  s.extra_subs, s.extra_count = {}, 0
  s.groups_open = {}
  s.window_end = nil
  drawing.show_all(s)
  s.plan, s.usage, s.leaving = nil, nil, nil
  s.busy, s.status, s.loading, s.opening = false, nil, false, false
  s.shown_session, s.resumable = nil, nil
  s.epoch = (s.epoch or 0) + 1
  s.turn = s.turn or 0
  set_title(view, nil)
end

-- Leaves the conversation: its turn and subagents end, the agent goes on when
-- it is ready for another
local function leave(view)
  local s = view.state
  cancel(view)
  if s.conn and s.ready then
    drop_asks(s, function() return true end)
    for _, sub in ipairs(transcript.running_subs(s)) do
      cancel_sub(view, sub)
    end
    if s.can_close then
      s.conn:request("session/close", { sessionId = s.session_id })
    end
    s.ready = false
  elseif s.conn and not (s.conn.initialized and not s.opening) then
    stop_agent(s)
  end
  reset(view)
  s.session_id = nil
end

-- A new conversation, with the same agent when it runs
local function new_conversation(view)
  local s = view.state
  local was_ready = s.ready
  leave(view)
  if s.conn and was_ready then
    new_session(view)
  end
  keep_state(view)
  view:update()
end

-- Shows one of the recent chats: the agent replays it
local function open_chat(view, chat)
  local s = view.state
  leave(view)
  s.session_id = chat.id
  set_title(view, chat.title)
  if s.conn then
    open_session(view)
  else
    start(view)
  end
  keep_state(view)
  view:update()
end

-- Leaves for a chat (nil: a new one), asking first while the agent or a
-- subagent works, as leaving ends that
local function go_to(view, chat)
  local s = view.state
  if chat and chat.id == s.session_id and (s.ready or s.opening) then
    s.leaving = nil
  elseif s.busy or #transcript.running_subs(s) > 0 then
    s.leaving = { chat = chat }
  elseif chat then
    open_chat(view, chat)
  else
    new_conversation(view)
  end
  view:update()
end

-- The answer to that question
local function answer_leaving(view, yes)
  local leaving = view.state.leaving
  view.state.leaving = nil
  if yes and leaving and leaving.chat then
    open_chat(view, leaving.chat)
  elseif yes and leaving then
    new_conversation(view)
  end
  view:update()
end

-- Shows the recent chats, or hides them. Listing them needs the agent, so it
-- starts if it doesn't run, with no session opened
local function toggle_history(view)
  local s = view.state
  s.history_open = not s.history_open
  if s.history_open then
    if s.conn then
      history.fetch(view)
    else
      start(view, true)
    end
  end
  view:update()
end

-- A restored pane's conversation goes on (its agent starts and loads it)
local function continue_conversation(view)
  local s = view.state
  s.resumable = nil
  if not s.conn then
    start(view)
  elseif not s.conn.initialized then
    s.conn.for_list = false -- it was started to list the chats
  elseif not s.ready and not s.opening then
    open_session(view)
  end
  view:update()
end

-- Tries the agent that didn't start again, for the messages held since
local function try_again(view)
  local s = view.state
  for _, item in ipairs(s.queue) do
    if item.held == "failed" then
      item.held = nil
    end
  end
  -- An agent started meanwhile (by a message, another card) is the pane's, and
  -- may be idle
  if s.conn then
    send_next(view)
  else
    start(view)
  end
  view:update()
end

-- What the pane's widgets and typo ctl do
local actions = {
  answer_permission = answer_permission,
  answer_form = answer_form,
  send = send,
  send_now = send_now,
  send_held = send_held,
  edit_queued = edit_queued,
  remove_queued = remove_queued,
  cancel = cancel,
  cancel_sub = cancel_sub,
  new_conversation = new_conversation,
  go_to = go_to,
  answer_leaving = answer_leaving,
  toggle_history = toggle_history,
  continue_conversation = continue_conversation,
  try_again = try_again,
  set_mode = set_mode,
  set_option = set_option,
}
drawing.setup(actions, TOOL_STATUS)
control.setup(actions)

-- --- The pane and its commands ------------------------------------------------

-- What a restored pane kept. Its queued messages come back held: a session
-- file, which may be a repository's, sends nothing by itself
local function restore(view, saved)
  local s = view.state
  if type(saved.session_id) == "string" then
    s.session_id = saved.session_id
    if type(saved.title) == "string" then
      set_title(view, saved.title)
    end
  end
  for i, kept in ipairs(list_of(saved.queue)) do
    local maybe = type(kept) == "table" and kept.maybe == true
    local text = type(kept) == "table" and kept.text or kept
    if type(text) == "string" and text ~= "" and i <= KEPT_QUEUE_MAX then
      local item = { text = text, held = maybe and "maybe" or "restored" }
      s.queue[#s.queue + 1] = number_item(s, item)
    end
  end

  -- The ones that didn't fit are told of, until the next message goes
  local lost = tonumber(saved.lost)
  s.queue_lost = lost and lost >= 1 and math.min(math.floor(lost), 999) or nil
end

typo.ui.register_pane("agent", {
  control = control.COMMANDS,
  title = "Agent",
  open = function(view, saved)
    local s = view.state

    -- Every change ends with an update: typo ctl's waits are answered then
    local update = view.update
    view.update = function(self)
      update(self)
      control.settle_waiters(self)
    end

    reset(view)
    if type(saved) == "table" then
      restore(view, saved)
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
    control.fail_waiters(view)
    if view.state.ticker then
      view.state.ticker:cancel()
      view.state.ticker = nil
    end
    stop_agent(view.state)
  end,
  render = drawing.render,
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
    go_to(view, nil)
  else
    open_pane()
  end
end)

typo.commands.register("history", function()
  local view = open_pane()
  if view and not view.state.history_open then
    toggle_history(view)
  end
end)

-- Sends the selection in the file in use, with where it is: at once if the
-- pane is open, else once it opens
typo.commands.register("ask_about_selection", function()
  local file = typo.call("editor.current")
  if type(file) ~= "table" or file.selection == "" then
    typo.call("notify", { title = "Agent", text = "Select some code first." })
    return
  end

  local view = agent_view()
  local root = view and view.state.root or typo.call("project.root").root or ""
  local path = transcript.relative({ root = root }, file.path)
  local where = format("%s, line %d", path, file.line)
  local text = format("Explain this code from %s:\n```\n%s\n```", where, file.selection)

  if view then
    typo.call("panes.focus_view", { view = view.id })
    send(view, text)
  else
    unsent[#unsent + 1] = text
    open_pane()
  end
end)

-- A pane's tree past typo's limits all the same (Markdown took more nodes
-- than counted): it shows fewer entries, until the next turn
typo.on("tree_cut", function(info)
  for _, view in ipairs(typo.ui.views("agent")) do
    if view.id == info.view and drawing.show_less(view.state) then
      view:update()
    end
  end
end)

-- Settings changed: a new model applies to the sessions under way; a new
-- command takes effect with the next agent
typo.on("settings", function()
  for _, view in ipairs(typo.ui.views("agent")) do
    if view.state.conn and view.state.ready then
      apply_model(view)
    end
    view:update()
  end
end)
