-- typo ctl plugin <pane> <command>: another program (an agent in a terminal)
-- talks to the pane's agent as the user would, without the pane taking the
-- keys: send and ask a message, read the conversation, wait for the turn,
-- look after the queue

local json = typo.json
local transcript = require("transcript")
local cut_text, one_line = transcript.cut_text, transcript.one_line
local message_text = transcript.message_text

local M = {}

local act

function M.setup(actions)
  act = actions
end

-- The most of the conversation one answer holds (typo ctl's frame is 64 KB,
-- and JSON escapes text)
local READ_BUDGET = 40 * 1024
-- The end of a command's output an answer shows
local READ_TERMINAL_LINES = 20

-- A value from the agent as a status shows it: a line of at most
-- STATUS_CHARS bytes (nil stays nil), so the status fits beside the entries
local STATUS_CHARS = 1000
local STATUS_OPTIONS = 16
local STATUS_SUBAGENTS = 16

-- The queued messages an answer lists, and the most of each one's text
local QUEUE_LISTED = 32
local QUEUE_CHARS = 500

local function short(value)
  return value ~= nil and one_line(value, STATUS_CHARS) or nil
end

-- The messages that go by themselves, and those held for the user
local function queue_counts(s)
  local queued, held = 0, 0
  for _, item in ipairs(s.queue) do
    if item.held then
      held = held + 1
    else
      queued = queued + 1
    end
  end
  return queued, held
end

-- "permission" while a prompt waits for its answer, "question" while the
-- agent's questions do, "working" while a turn, a start, a load or a queued
-- message is under way, else "idle" (subagents may still run)
local function agent_state(s)
  local ask = s.asks[1]
  if ask then
    return ask.kind == "form" and "question" or "permission"
  end
  local starting = s.conn and not s.conn.initialized and not s.conn.for_list
  if s.busy or s.opening or s.loading or starting or queue_counts(s) > 0 then
    return "working"
  end
  return "idle"
end

-- What waits for the user: a prompt's title and options, or the questions
local function ask_fields(ask)
  local fields = { subagent = ask.sub and short(ask.sub.title) }
  if ask.kind == "form" then
    fields.title = short(ask.form.message)
    return fields
  end

  local options = {}
  for k, option in ipairs(ask.options) do
    if k > STATUS_OPTIONS then
      break
    end
    local id, name = short(option.optionId), short(option.name)
    options[#options + 1] = { id = id, name = name, kind = short(option.kind) }
  end
  fields.title, fields.options = short(ask.call.title), options
  return fields
end

local function status_of(view)
  local s = view.state
  local queued, held = queue_counts(s)
  local status = {
    state = agent_state(s),
    status = s.status,
    agent = short(s.agent),
    title = short(s.title),
    mode = short(s.mode),
    entries = #s.entries,
    queued = queued,
    held = held,
  }

  local ask = s.asks[1]
  if ask then
    status[ask.kind == "form" and "question" or "permission"] = ask_fields(ask)
  end

  local running = {}
  for i, sub in ipairs(transcript.running_subs(s)) do
    if i > STATUS_SUBAGENTS then
      break
    end
    running[i] = { title = sub.title, doing = transcript.sub_doing(sub) }
  end
  if #running > 0 then
    status.subagents = running
  end
  return status
end

-- An entry as plain fields: what it is and its text
local function entry_fields(s, entry, i)
  local fields = { i = i, kind = entry.kind }
  if entry.kind == "user" or entry.kind == "text" or entry.kind == "thought" then
    fields.text = message_text(entry)
  elseif entry.kind == "agent" then
    local sub = entry.sub
    fields.kind, fields.title, fields.role = "subagent", sub.title, sub.role
    fields.status = sub.state
    fields.text = transcript.sub_running(sub) and transcript.sub_doing(sub)
      or transcript.sub_answer(sub)
  elseif entry.kind == "tool" then
    fields.title = entry.title
    fields.status = entry.status
    fields.tool = entry.tool_kind
    fields.waiting = entry.permission ~= nil or nil
    local t = transcript.terminal_of(s, entry)
    if t then
      fields.output = transcript.last_lines(transcript.terminal_text(t), READ_TERMINAL_LINES)
      fields.exit = t.exit_code
    end
    local paths = {}
    for _, item in ipairs(entry.content or {}) do
      if type(item) == "table" and item.type == "diff" then
        paths[#paths + 1] = transcript.relative(s, item.path)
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

-- Where the latest turn starts: the last message sent, not one put in a turn
-- under way
local function turn_start(s)
  for i = #s.entries, 1, -1 do
    if s.entries[i].kind == "user" and not s.entries[i].steered then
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

-- --- Waiting for the agent -------------------------------------------------------

-- Requests waiting for the agent to stop working, answered as each change
-- lands (view:update): with the conversation from their message on, if they
-- sent one and it went, else the status
function M.settle_waiters(view)
  local s = view.state
  if not s.waiters or #s.waiters == 0 or agent_state(s) == "working" then
    return
  end
  local waiters = s.waiters
  s.waiters = {}
  for _, w in ipairs(waiters) do
    local from = w.item and w.item.entry and index_of(s, w.item.entry)
    if from then
      w.request:reply(read_from(view, from))
    else
      w.request:reply(status_of(view))
    end
  end
end

-- Holds a request until the agent stops working (now, if it isn't)
local function hold(view, request, item)
  local s = view.state
  s.waiters = s.waiters or {}
  s.waiters[#s.waiters + 1] = { request = request, item = item }
  M.settle_waiters(view)
end

-- The pane closing: what waits on it fails
function M.fail_waiters(view)
  for _, w in ipairs(view.state.waiters or {}) do
    w.request:fail("the Agent pane closed")
  end
  view.state.waiters = {}
end

-- --- The commands ----------------------------------------------------------------

local function joined(args)
  return table.concat(args, " ")
end

-- The queue as an answer lists it: each message's number (its own, whatever
-- goes before it), text and state
local function queue_list(view)
  local items = {}
  for i, item in ipairs(view.state.queue) do
    if i > QUEUE_LISTED then
      break
    end
    local text = one_line(item.text, QUEUE_CHARS)
    items[i] = { n = item.uid, text = text, held = item.held ~= nil or nil }
    items[i].sending = item.steering ~= nil or nil
    items[i].maybe_sent = item.held == "maybe" or nil
  end
  local result = status_of(view)
  result.items = json.array(items)
  return result
end

-- What the queue command does to a message
local QUEUE_ACTIONS = {
  send = function(view, item) act.send_now(view, item) end,
  remove = function(view, item)
    if not act.remove_queued(view, item) then
      return "that message is on its way to the agent"
    end
  end,
}

local function queued_item(s, number)
  for _, item in ipairs(s.queue) do
    if item.uid == number then
      return item
    end
  end
  return nil
end

M.COMMANDS = {
  send = {
    doc = "Sends a message as if typed (queued while the agent works): <text>",
    run = function(view, args)
      local text = joined(args)
      if text:match("^%s*$") then
        return nil, "send needs the message"
      end
      act.send(view, text)
      return status_of(view)
    end,
  },
  ask = {
    doc = "Sends a message and answers once the agent stops, with what it did: <text> " ..
      "(give typo ctl --timeout for long turns)",
    run = function(view, args, request)
      local item = act.send(view, joined(args))
      if not item then
        return nil, "ask needs the message"
      end
      hold(view, request, item)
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
    doc = "Whether the agent is working, idle or waits for the user (a permission prompt, " ..
      "a question), its queue and the subagents that run",
    run = function(view) return status_of(view) end,
  },
  wait = {
    doc = "Answers once the agent stops working (idle, or a permission prompt or a " ..
      "question waits for the user, who answers it in the pane)",
    run = function(view, _, request) hold(view, request, nil) end,
  },
  cancel = {
    doc = "Stops the turn under way; queued messages stay, held until they are sent " ..
      "or removed (queue)",
    run = function(view)
      act.cancel(view)
      return status_of(view)
    end,
  },
  queue = {
    doc = "Lists the queued messages; queue send <n> sends one now, queue remove <n> " ..
      "takes one out",
    run = function(view, args)
      if args[1] == nil then
        return queue_list(view)
      end
      local action = QUEUE_ACTIONS[args[1]]
      local item = queued_item(view.state, tonumber(args[2]))
      if not action then
        return nil, "queue takes send <n> or remove <n>"
      elseif not item then
        return nil, "no queued message " .. tostring(args[2])
      end
      local problem = action(view, item)
      if problem then
        return nil, problem
      end
      return queue_list(view)
    end,
  },
  new = {
    doc = "Starts a new conversation (the turn under way ends, queued messages are held)",
    run = function(view)
      act.new_conversation(view)
      return status_of(view)
    end,
  },
}

return M
