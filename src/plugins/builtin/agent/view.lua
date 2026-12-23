-- How the pane looks: the conversation, a line a tool call and a card a
-- subagent; then, docked over the box, what waits for the user, the plan, the
-- subagents that run, the queued messages and what the agent is doing; and the
-- box with its controls under it. New and the recent chats are in the pane's
-- header

local format = string.format
local transcript = require("transcript")
local forms = require("forms")
local history = require("history")
local usage = require("usage")
local prompt = require("prompt")

local text_of, list_of = transcript.text_of, transcript.list_of
local one_line, message_text = transcript.one_line, transcript.message_text

local M = {}

-- What the widgets do (init.lua), and the status of each kind of tool call
local act, tool_status

function M.setup(actions, statuses)
  act, tool_status = actions, statuses
end

local INSTALL = "npm install -g @agentclientprotocol/claude-agent-acp"

-- The nodes the conversation's latest entries may take of a tree's 2,000
-- (TREE_MAX_NODES): the box and what is docked over it need the rest. A tree
-- cut all the same (tree_cut) lowers a pane's budget. The same of its 20,000
-- words of text (TREE_MAX_WORDS)
local LOG_NODES = 1300
local LOG_NODES_LEAST = 100
local LOG_WORDS = 14000
local LOG_WORDS_LEAST = 1000
-- ... and a subagent's own entries, shown in its card (one inside another's
-- has half of its share)
local SUB_NODES = 400
local SUB_WORDS = 4000
-- The most words counted for a diff, which draws 500 lines at most
local DIFF_WORDS = 5000
-- A user's message shown whole up to this many lines, else its start
local USER_LINES = 12
-- A command's output: the end of it split into lines when shown, the lines
-- shown at first and the most (a code node draws 500), how many more come per
-- Show more, and the ones shown under a command that runs
local TERMINAL_TAIL = 64 * 1024
local TERMINAL_LINES = 120
local TERMINAL_LINES_MAX = 480
local TERMINAL_MORE = 120
local LIVE_LINES = 3

-- What the conversation's entries may take: nodes and words
function M.show_all(s)
  s.budget = { nodes = LOG_NODES, words = LOG_WORDS }
end

-- Lowers it. Whether there was less to show
function M.show_less(s)
  local was = s.budget
  s.budget = {
    nodes = math.max(math.floor(was.nodes * 0.7), LOG_NODES_LEAST),
    words = math.max(math.floor(was.words * 0.7), LOG_WORDS_LEAST),
  }
  return s.budget.nodes < was.nodes or s.budget.words < was.words
end

local function small(text, color)
  return ui.text(text, { style = "small", color = color or "faint", max_lines = 1 })
end

-- A conversation's line (a tool call, thinking, a notice): one height for all
local function line_look(id)
  return { id = id, gap = 8, padding = { x = 6 }, height = 28, radius = 4, align_y = "center" }
end

-- Flips a field of a table and draws again
local function toggle(view, table_, key)
  return function()
    table_[key] = not table_[key] or nil
    view:update()
  end
end

local function chevron(open)
  return ui.icon(open and "chevron_down" or "chevron_right", { color = "faint", width = 12 })
end

-- --- Tool calls ----------------------------------------------------------------

local KIND_ICONS = {
  read = "file",
  edit = "pencil",
  delete = "trash",
  move = "arrow_right",
  search = "search",
  execute = "terminal",
  think = "brain",
  fetch = "globe",
  switch_mode = "list",
}

-- A command's output: its last lines in a code block (more of them behind
-- Show more), or a note while it has none
local function terminal_node(view, log, id, out)
  local t = log.terminals[id]
  if not t then
    return
  end

  -- Only its end is split into lines: it is rendered as it streams
  local whole = transcript.terminal_text(t)
  local cut = t.cut
  if #whole > TERMINAL_TAIL then
    whole = whole:sub(-TERMINAL_TAIL):gsub("^[^\n]*\n", "", 1)
    cut = true
  end
  local shown = t.lines or TERMINAL_LINES
  local text, hidden = transcript.last_lines(whole, shown)
  if text == "" then
    out[#out + 1] = small(t.gone and transcript.GONE_NOTE or t.exited and "No output" or "Running…")
    return
  end

  -- What came before the lines shown, and the way to more of it
  if hidden > 0 or cut then
    local note = hidden > 0 and format("… %d earlier lines", hidden) or "… earlier output"
    local row = { small(note) }
    if hidden > 0 and shown < TERMINAL_LINES_MAX then
      row[#row + 1] = ui.button({
        id = "more" .. tostring(id),
        label = "Show more",
        quiet = true,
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
    return small(format("Image (%s)", tostring(block.mimeType or "unknown type")))
  end

  local text = transcript.block_text(block)
  local fenced = text:find("^%s*```") or text:find("\n```")
  if PLAIN_RESULTS[entry.tool_kind] and not fenced then
    return ui.code(text, { id = id })
  end
  return ui.markdown(text, { id = id, color = "dim" })
end

-- The command a tool call runs, if it runs one
local function command_of(entry)
  local input = entry.rawInput
  local command = type(input) == "table" and text_of(input.command) or ""
  return entry.tool_kind == "execute" and command ~= "" and command or nil
end

-- What a call that runs a command says it is for, else its title
local function title_of(entry)
  if command_of(entry) then
    local about = text_of(entry.rawInput.description):match("^%s*(.*)$")
    if about ~= "" then
      return one_line(about)
    end
  end
  return (one_line(entry.title):gsub("`", ""))
end

-- The `k`th item of a tool call's content: a diff, a result or a terminal
local function content_node(view, log, entry, item, k, out)
  local place = format("%d.%d", entry.uid, k)
  if item.type == "diff" then
    out[#out + 1] = ui.diff({
      id = "diff" .. place,
      old = text_of(item.oldText),
      new = text_of(item.newText),
      path = text_of(item.path),
    })
  elseif item.type == "content" then
    out[#out + 1] = result_node(entry, item.content, "out" .. place)
  elseif item.type == "terminal" and item.terminalId ~= entry.terminal_id then
    if item.terminalId ~= nil and log.terminals[item.terminalId] then
      terminal_node(view, log, item.terminalId, out)
    else
      out[#out + 1] = small("(terminal output)")
    end
  end
end

-- What a call holds: its command whole, its output, its diffs and results
local function tool_content(view, log, entry, out)
  local command = command_of(entry)
  if command then
    local look = { background = "code", radius = 4, padding = { x = 8, y = 6 } }
    local text = ui.text(command, { id = "cmd" .. entry.uid, style = "mono" })
    out[#out + 1] = ui.column(look, { text })
  end
  if entry.terminal_id ~= nil then
    terminal_node(view, log, entry.terminal_id, out)
  end
  if entry.gone then
    out[#out + 1] = small(transcript.GONE_NOTE)
  end
  for k, item in ipairs(entry.content or {}) do
    if type(item) == "table" and not item.gone then
      content_node(view, log, entry, item, k, out)
    end
  end
end

local function has_content(entry)
  return (entry.content and #entry.content > 0) or entry.terminal_id ~= nil
    or command_of(entry) ~= nil
end

-- How a call stands, at its line's end: only what is worth a word
local function state_note(log, entry)
  local code = transcript.exit_code(log, entry)
  if entry.permission then
    return small("Waiting for you", "accent")
  elseif code then
    return small("exit " .. tostring(code), "error")
  elseif entry.status == "failed" then
    return small("failed", "error")
  elseif entry.status == "cancelled" then
    return small("stopped")
  end
  return nil
end

-- A call's icon: its kind's, in the accent while it runs, in red if it failed
local function tool_icon(log, entry)
  local color = "faint"
  if entry.permission or transcript.running(entry) then
    color = "accent"
  elseif entry.status == "failed" or transcript.exit_code(log, entry) then
    color = "error"
  end
  return ui.icon(KIND_ICONS[entry.tool_kind] or "wrench", { color = color })
end

-- Opens the file a call is about, at its line
local function open_button(s, entry)
  local place = entry.locations and entry.locations[1]
  if type(place) ~= "table" or type(place.path) ~= "string" then
    return nil
  end
  return ui.button({
    id = "open" .. entry.uid,
    icon = "go_to",
    quiet = true,
    tooltip = "Open " .. transcript.relative(s, place.path),
    on_click = function()
      typo.call("panes.open", { path = place.path, line = tonumber(place.line), focus = true })
    end,
  })
end

-- A tool call: a line, which a click anywhere on it opens to what it holds. A
-- command that runs shows the end of its output under it
local function tool_node(view, log, entry)
  local uid = entry.uid
  local line = {
    tool_icon(log, entry),
    ui.text(title_of(entry), { id = "title" .. uid, max_lines = 1, color = "dim" }),
  }
  local counts = transcript.edit_counts(entry)
  if counts and counts.added > 0 then
    line[#line + 1] = small("+" .. counts.added, "added")
  end
  if counts and counts.removed > 0 then
    line[#line + 1] = small("−" .. counts.removed, "removed")
  end
  line[#line + 1] = state_note(log, entry)
  line[#line + 1] = ui.spacer()
  line[#line + 1] = open_button(view.state, entry)

  local look = line_look("show" .. uid)
  local opens = has_content(entry)
  if opens then
    look.on_click = toggle(view, entry, "open")
    line[#line + 1] = chevron(entry.open)
  end

  local children = { ui.row(look, line) }
  local inside = {}
  if entry.open and opens then
    tool_content(view, log, entry, inside)
  elseif transcript.running(entry) and not entry.permission then
    local t = transcript.terminal_of(log, entry)
    local tail = t and transcript.last_lines(transcript.terminal_text(t):sub(-2000), LIVE_LINES)
    if tail and tail ~= "" then
      inside[1] = ui.code(tail, { id = "live" .. uid })
    end
  end
  if #inside > 0 then
    children[2] = ui.column({ gap = 6, padding = { left = 28, right = 6, bottom = 4 } }, inside)
  end
  return ui.column({ id = "tool" .. uid, gap = 2, line = true }, children)
end

-- --- Other entries -------------------------------------------------------------

local function box(border, children)
  local look = { gap = 8, padding = { x = 12, y = 8 }, radius = 6, border = border }
  return ui.column(look, children)
end

local function install_node(view, entry)
  local uid = entry.uid
  return box("error", {
    ui.text("Couldn't start the agent: " .. entry.text, { color = "error" }),
    ui.text("Claude Code speaks the protocol through its ACP adapter. Install it with:",
      { style = "small" }),
    ui.code(INSTALL, { id = "npm" .. uid, lang = "sh" }),
    ui.row({ gap = 6, wrap = true }, {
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
          act.try_again(view)
        end,
      }),
    }),
  })
end

-- A line that opens to a text: thinking, a notice's or a compaction's details
local function fold_node(view, entry, id, icon, label, first, text)
  local line = { icon, ui.text(label, { max_lines = 1, color = "faint" }) }
  if not entry.open and first ~= "" then
    line[#line + 1] = ui.text(first, { max_lines = 1, color = "faint" })
  end
  local look = line_look(id)
  if text ~= "" then
    look.on_click = toggle(view, entry, "open")
    line[#line + 1] = ui.spacer()
    line[#line + 1] = chevron(entry.open)
  end

  local children = { ui.row(look, line) }
  if entry.open and text ~= "" then
    local inside = ui.markdown(text, { id = id .. ".text", color = "dim" })
    children[2] = ui.column({ padding = { left = 28, right = 6, bottom = 4 } }, { inside })
  end
  return ui.column({ gap = 2, line = true }, children)
end

local function thought_node(view, entry)
  local text = message_text(entry)
  local first = one_line(text:match("^%s*([^\n]*)") or "")
  local icon = ui.icon("brain", { color = "faint" })
  return fold_node(view, entry, "thought" .. entry.uid, icon, "Thinking", first, text)
end

local NOTICE_LOOKS = {
  info = { "info", "dim" },
  warning = { "alert", "modified" },
  error = { "alert", "error" },
}

local function notice_node(view, entry)
  local look = NOTICE_LOOKS[entry.severity]
  local icon = ui.icon(look[1], { color = look[2] })
  local text = entry.detail
  if #entry.text > transcript.TITLE_CHARS or entry.text:find("\n", 1, true) then
    text = entry.text .. "\n\n" .. entry.detail
  end
  return fold_node(view, entry, "notice" .. entry.uid, icon, one_line(entry.text), "", text)
end

local function compaction_node(view, entry)
  local label = "Making room: summing up the conversation…"
  if entry.problem then
    label = "The conversation couldn't be summed up: " .. one_line(entry.problem)
  elseif entry.status == "completed" then
    label = "Earlier conversation summed up to make room"
  elseif entry.status == "failed" or entry.status == "cancelled" then
    label = "The conversation wasn't summed up"
  end
  local icon = ui.icon("fold", { color = "faint" })
  return fold_node(view, entry, "compact" .. entry.uid, icon, label, "", entry.text or "")
end

-- A message typed: whole, or past USER_LINES its start behind Show all
local function user_node(view, entry)
  local text = message_text(entry)
  local start, longer = transcript.first_lines(text, USER_LINES)
  local id = "said" .. entry.uid
  local children = {
    ui.text(entry.open and text or start, { id = id .. ".text", color = "bright" }),
  }
  if longer then
    local _, lines = text:gsub("\n", "")
    children[#children + 1] = ui.row({}, {
      ui.button({
        id = "whole" .. entry.uid,
        label = entry.open and "Show less" or format("Show all %d lines", lines + 1),
        quiet = true,
        on_click = toggle(view, entry, "open"),
      }),
    })
  end
  local look = { id = id, padding = { x = 12, y = 8 }, radius = 8, background = "selected" }
  look.gap, look.copy = 6, text
  return ui.column(look, children)
end

-- The agent's words, with a button over them to copy their Markdown while the
-- pointer is there
local function reply_node(entry)
  local id = "reply" .. entry.uid
  local source = "md" .. entry.uid
  return ui.column({ id = id }, {
    ui.markdown(message_text(entry), { id = source, copy = true }),
    ui.button({
      id = "copy" .. entry.uid,
      icon = "copy",
      quiet = true,
      tooltip = "Copy message",
      copies = source,
      shown_on = id,
    }),
  })
end

-- --- Subagents -----------------------------------------------------------------

local SUB_STATES = {
  gone = { "ended with the agent", "error" },
  unknown = { "ended", "faint" },
  idle = { "done", "faint" },
}

-- Whether the user has something to answer for a subagent
local function sub_asks(s, sub)
  for _, ask in ipairs(s.asks) do
    if ask.sub == sub then
      return true
    end
  end
  return false
end

-- How a subagent stands and how long it took, as a text
local function sub_state(s, sub)
  local took = transcript.sub_time(sub)
  local after = took ~= "" and (" · " .. took) or ""
  if sub_asks(s, sub) then
    return small("Waiting for you", "accent")
  elseif sub.stopping and transcript.sub_running(sub) then
    return small("stopping" .. after)
  elseif transcript.sub_running(sub) then
    return small(took ~= "" and took or "running", "accent")
  elseif sub.problem then
    return small("failed" .. after, "error")
  elseif sub.stop_reason == "cancelled" then
    return small("stopped" .. after)
  end
  local look = SUB_STATES[sub.state] or SUB_STATES.idle
  return small(look[1] .. after, look[2])
end

local function sub_stop(view, sub, id)
  if not sub.can_cancel or sub.stopping or not transcript.sub_running(sub) then
    return nil
  end
  return ui.button({
    id = id,
    icon = "square",
    quiet = true,
    tooltip = "Stop this subagent",
    on_click = function() act.cancel_sub(view, sub) end,
  })
end

-- A child list that may have nils left out
local function present(...)
  local out = {}
  for i = 1, select("#", ...) do
    out[#out + 1] = (select(i, ...))
  end
  return out
end

-- The start of what a subagent answered, without its Markdown's marks
local function sub_summary(sub)
  local text = transcript.sub_answer(sub):gsub("[`*]", ""):gsub("^[%s#]+", "")
  return one_line(text, 200)
end

local log_nodes

-- A subagent where it was started: its name, role, state and time, what it is
-- doing now or what it answered, opening to all it did
local function agent_node(view, entry, budget)
  local s, sub = view.state, entry.sub
  local working = transcript.sub_running(sub)
  local head = present(
    ui.icon("bot", { color = working and "accent" or "dim" }),
    ui.text(sub.title, { style = "bold", max_lines = 1 }),
    ui.spacer(),
    sub_state(s, sub),
    sub_stop(view, sub, "stop_agent" .. entry.uid),
    chevron(entry.open)
  )
  local look = { id = "show" .. entry.uid, gap = 8, radius = 6, padding = { x = 10 } }
  look.height, look.align_y = 36, "center" -- with or without its Stop button
  look.on_click = toggle(view, entry, "open")
  local children = { ui.row(look, head) }

  -- Closed, a line of what it is at, or of how it ended
  local inside = {}
  if sub.problem then
    inside[1] = ui.text(sub.problem, { style = "small", color = "error", max_lines = 3 })
  end
  if sub.dropped then
    inside[#inside + 1] = small("Its transcript is no longer kept")
  elseif not entry.open then
    local now = working and transcript.sub_doing(sub) or sub_summary(sub)
    local role = text_of(sub.role)
    local about = role .. (role ~= "" and now ~= "" and " · " or "") .. now
    if about ~= "" then
      inside[#inside + 1] = ui.text(about, { style = "small", color = "dim", max_lines = 2 })
    end
  else
    if text_of(sub.role) ~= "" then
      inside[#inside + 1] = small(sub.role)
    end
    local share = {
      nodes = math.floor(math.min(budget.nodes, 2 * SUB_NODES) / 2),
      words = math.floor(math.min(budget.words, 2 * SUB_WORDS) / 2),
    }
    local nodes, hidden = log_nodes(view, sub, share)
    if hidden + (sub.trimmed or 0) > 0 then
      inside[#inside + 1] = small(format("%d earlier not shown", hidden + (sub.trimmed or 0)))
    end
    for _, node in ipairs(nodes) do
      inside[#inside + 1] = node
    end
  end
  if #inside > 0 then
    local pad = { left = entry.open and 14 or 32, right = 10, bottom = 8 }
    children[2] = ui.column({ gap = 8, padding = pad }, inside)
  end
  local border = sub_asks(s, sub) and "accent" or "border"
  return ui.column({ id = "agent" .. entry.uid, radius = 6, border = border }, children)
end

-- What an agent asked of a subagent, at its transcript's start
local function asked_node(view, entry)
  local text = message_text(entry)
  local first = one_line(text:match("^%s*([^\n]*)") or "")
  local icon = ui.icon("message", { color = "faint" })
  return fold_node(view, entry, "asked" .. entry.uid, icon, "Asked", first, text)
end

local function entry_node(view, log, entry, budget)
  local kind = entry.kind
  if kind == "user" then
    return user_node(view, entry)
  elseif kind == "text" then
    return reply_node(entry)
  elseif kind == "thought" then
    return thought_node(view, entry)
  elseif kind == "tool" then
    return tool_node(view, log, entry)
  elseif kind == "agent" then
    return agent_node(view, entry, budget)
  elseif kind == "asked" then
    return asked_node(view, entry)
  elseif kind == "notice" then
    return notice_node(view, entry)
  elseif kind == "compaction" then
    return compaction_node(view, entry)
  elseif kind == "install" then
    return install_node(view, entry)
  elseif kind == "error" then
    return box("error", { ui.text(entry.text, { color = "error" }) })
  end
  return ui.text(entry.text, { style = "small", color = "faint" })
end

-- An entry's node, or a note in its place if what the agent sent for it
-- can't be shown, so one entry never takes the whole pane down
local function shown_entry(view, log, entry, budget)
  local ok, node = pcall(entry_node, view, log, entry, budget)
  if ok then
    return node
  end
  local note = "This entry can't be shown: " .. tostring(node)
  return ui.text(note, { style = "small", color = "error" })
end

-- --- Runs of small calls ---------------------------------------------------------

-- Finished reads and searches: a run of them shows as one line
local function is_look(entry)
  local kind = entry.tool_kind
  return entry.kind == "tool" and (kind == "read" or kind == "search")
    and entry.status == "completed" and not entry.permission
end

-- The last entry of the run of looks from `at` on, the thinking between them in
-- it, and how many looks it has
local function run_end(entries, at, last)
  local stop, count = at, 0
  for i = at, last do
    if is_look(entries[i]) then
      stop, count = i, count + 1
    elseif count == 0 or entries[i].kind ~= "thought" then
      break
    end
  end
  return stop, count
end

-- The entries up to `last` as they show: { first, last }, one or a run
local function pieces_of(entries, last)
  local out, i = {}, 1
  while i <= last do
    local stop, count = run_end(entries, i, last)
    if count < 2 then
      stop = i
    end
    out[#out + 1] = { first = i, last = stop }
    i = stop + 1
  end
  return out
end

-- The most of a run's calls listed when it is open (its latest)
local RUN_SHOWN = 40

local function counted(count, one, many)
  return count == 1 and one or format(many, count)
end

-- A run as a line, opening to its calls
local function run_node(view, log, piece, budget)
  local s = view.state
  local reads, searches = 0, 0
  for i = piece.first, piece.last do
    local kind = log.entries[i].kind == "tool" and log.entries[i].tool_kind
    reads = reads + (kind == "read" and 1 or 0)
    searches = searches + (kind == "search" and 1 or 0)
  end
  local parts = {}
  if reads > 0 then
    parts[1] = counted(reads, "read a file", "read %d files")
  end
  if searches > 0 then
    parts[#parts + 1] = counted(searches, "searched once", "searched %d times")
  end
  local label = table.concat(parts, ", ")
  label = label:sub(1, 1):upper() .. label:sub(2)

  local uid = log.entries[piece.first].uid
  local open = s.groups_open[uid]
  local look = line_look("run" .. uid)
  look.on_click = toggle(view, s.groups_open, uid)
  local children = {
    ui.row(look, {
      ui.icon(reads > 0 and "file" or "search", { color = "faint" }),
      ui.text(label, { max_lines = 1, color = "dim" }),
      ui.spacer(),
      chevron(open),
    }),
  }
  if open then
    local inside = {}
    local from = math.max(piece.first, piece.last - RUN_SHOWN + 1)
    if from > piece.first then
      inside[1] = small(format("%d earlier not shown", from - piece.first))
    end
    for i = from, piece.last do
      inside[#inside + 1] = shown_entry(view, log, log.entries[i], budget)
    end
    children[2] = ui.column({ gap = 0, padding = { left = 16 } }, inside)
  end
  return ui.column({ gap = 0, line = true }, children)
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

-- The nodes a node and those under it become in the tree, and their words
local function node_cost(n)
  local nodes, words = 1, 0
  if n.kind == "markdown" then
    nodes = nodes + markdown_cost(n.text or "")
  end
  if n.kind == "diff" then
    words = math.min(typo.words(n.old) + typo.words(n.new), DIFF_WORDS)
  elseif type(n.text) == "string" then
    words = typo.words(n.text)
  end
  for _, child in ipairs(n) do
    local more, more_words = node_cost(child)
    nodes, words = nodes + more, words + more_words
  end
  return nodes, words
end

-- Lines that follow each other (tool calls, thinking) closer together than
-- messages and cards are
local function closed_up(nodes)
  local out, lines = {}, nil
  for _, node in ipairs(nodes) do
    if not node.line then
      out[#out + 1], lines = node, nil
    elseif lines then
      lines[#lines + 1] = node
    else
      lines = ui.column({ gap = 0 }, { node })
      out[#out + 1] = lines
    end
  end
  return out
end

-- A log's entries as nodes, newest first back to `last` (the latest by
-- default) within `budget`: the nodes in order, how many entries come
-- before them, and the last one shown
log_nodes = function(view, log, budget, last)
  last = math.min(last or #log.entries, #log.entries)
  local pieces = pieces_of(log.entries, last)
  local nodes, before = {}, last
  local used, used_words = 0, 0
  for i = #pieces, 1, -1 do
    local piece = pieces[i]
    local node
    if piece.last > piece.first then
      node = run_node(view, log, piece, budget)
    else
      node = shown_entry(view, log, log.entries[piece.first], budget)
    end
    local cost, words = node_cost(node)
    local fits = used + cost <= budget.nodes and used_words + words <= budget.words
    if #nodes > 0 and not fits then
      break
    end
    table.insert(nodes, 1, node)
    used, used_words = used + cost, used_words + words
    before = piece.first - 1
  end
  return closed_up(nodes), before, last
end

-- A button that moves the window: to the entries before it, or back to the latest
local function window_button(view, id, label, window_end)
  return ui.row({ align_x = "center" }, {
    ui.button({
      id = id,
      label = label,
      quiet = true,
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
  local nodes, before, last = log_nodes(view, s, s.budget, s.window_end)
  if before > 0 then
    table.insert(nodes, 1, window_button(view, "earlier", "Show earlier", before))
  end
  if last < #s.entries then
    nodes[#nodes + 1] = window_button(view, "latest", "Show latest", nil)
  end
  local look = { id = "log", follow = s.window_end == nil, padding = { x = 14, y = 12 }, gap = 10 }
  look.reveal = s.reveal
  return ui.scroll(look, nodes)
end

local function empty_state(view)
  local s = view.state
  local name = (s.root or ""):match("([^/\\]+)[/\\]*$") or "this project"
  local look = { width = "grow", height = "grow", align_x = "center", align_y = "center",
    gap = 6, padding = 14 }
  local children = {
    ui.text("Ask the agent about " .. name, { style = "heading" }),
    ui.text("It works in the project's folder, its mode saying what it asks about first.", { style = "small" }),
    ui.text("Enter sends, Shift+Enter starts a new line, / lists its commands.",
      { style = "small" }),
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
      on_click = function() act.continue_conversation(view) end,
    })
  end
  return ui.column(look, children)
end

-- --- Docked over the box: what waits for the user ------------------------------

local function panel(border, children)
  local look = { gap = 8, padding = { x = 12, y = 10 }, radius = 8, border = border }
  look.background = "panel"
  return ui.column(look, children)
end

-- The first of what waits for the user: a permission prompt or the agent's
-- questions, and how many wait
local function ask_panel(view)
  local s = view.state
  local ask = s.asks[1]
  if not ask then
    return nil
  end

  local head = {
    ui.icon(ask.kind == "form" and "question" or "shield", { color = "accent" }),
    ui.text(prompt.heading(ask), { style = "bold" }),
    ui.spacer(),
  }
  if #s.asks > 1 then
    head[#head + 1] = small(format("1 of %d", #s.asks))
  end

  local body
  if ask.kind == "form" then
    local answer = function(content) act.answer_form(view, ask, content) end
    local ok, node = pcall(forms.node, view, ask.form, answer)
    body = ok and node or prompt.failed(ask, node, answer)
  else
    body = prompt.node(s, ask, function(id) act.answer_permission(view, ask, id) end)
  end
  local out = panel("accent", { ui.row({ gap = 8, align_y = "center" }, head), body })
  out.whole = ask.kind == "permission"
  return out
end

-- Leaving a conversation that works ends that, so it asks
local function leaving_panel(view)
  local s = view.state
  local leaving = s.leaving
  if not leaving then
    return nil
  end
  local where = leaving.chat and format("open “%s”", one_line(leaving.chat.title, 60))
    or "start a new conversation"
  local busy = s.busy and "The agent is still working here." or "Subagents still run here."
  return panel("modified", {
    ui.text(format("%s Stop and %s?", busy, where)),
    ui.row({ gap = 6, wrap = true }, {
      ui.button({
        id = "leave",
        label = "Stop and go",
        primary = true,
        on_click = function() act.answer_leaving(view, true) end,
      }),
      ui.button({
        id = "stay",
        label = "Stay",
        on_click = function() act.answer_leaving(view, false) end,
      }),
    }),
  })
end

-- --- ... the plan, the queue, the subagents ---------------------------------------

local PLAN_ICONS = {
  completed = { "check", "added", "faint" },
  in_progress = { "circle_dot", "accent", "text" },
  pending = { "circle", "faint", "dim" },
}

-- The plan: how far it is and the step under way, opening to all of them. One
-- all done goes once the turn ends
local function plan_node(view)
  local s = view.state
  local steps, done, current = {}, 0, nil
  for _, step in ipairs(s.plan or {}) do
    if type(step) == "table" then
      steps[#steps + 1] = step
      done = done + (step.status == "completed" and 1 or 0)
      current = current or (step.status == "in_progress" and step) or nil
    end
  end
  if #steps == 0 or done == #steps and not s.busy then
    return nil
  end

  -- What waits for the user has the room meanwhile
  local open = s.plan_open and #s.asks == 0
  local head = {
    ui.icon("list", { color = "dim" }),
    small(format("Plan %d/%d", done, #steps), "text"),
  }
  if current and not open then
    head[#head + 1] = small(one_line(text_of(current.content)), "dim")
  end
  head[#head + 1] = ui.spacer()
  head[#head + 1] = chevron(open)
  local look = { id = "plan", gap = 8, padding = { x = 6, y = 4 }, radius = 4 }
  look.align_y, look.on_click = "center", toggle(view, s, "plan_open")
  local children = { ui.row(look, head) }

  if open then
    local rows = {}
    for i = 1, math.min(#steps, 60) do
      local mark = PLAN_ICONS[steps[i].status] or PLAN_ICONS.pending
      rows[i] = ui.row({ gap = 8 }, {
        ui.icon(mark[1], { color = mark[2] }),
        ui.text(text_of(steps[i].content), { style = "small", color = mark[3] }),
      })
    end
    local list = { id = "plan_steps", max_height = 180, gap = 4, padding = { x = 6, y = 2 } }
    children[2] = ui.scroll(list, rows)
  end
  return ui.column({ gap = 2 }, children)
end

-- The most queued messages and running subagents listed
local QUEUE_ROWS = 6
local SUB_ROWS = 8

local function queue_row(view, item)
  local s = view.state
  local row = {
    ui.row({ gap = 8, align_y = "center", width = "grow" }, {
      ui.icon(item.held and "pause" or "message", { color = "faint" }),
      ui.text(one_line(item.text, 300), { style = "small", color = "dim", max_lines = 2 }),
    }),
  }
  if item.unkept then
    row[#row + 1] = small("too long to keep if typo closes", "modified")
  end
  if item.steering then
    -- On its way: the agent's answer says whether it went
    row[#row + 1] = small("sending")
    return ui.row({ gap = 4, padding = { left = 6 }, align_y = "center" }, row)
  end
  if item.held == "maybe" then
    row[#row + 1] = small("may have been sent", "modified")
  end
  if item.held or not s.busy or s.can_steer then
    -- A held one goes on; one that waits its turn goes into this one
    local tip = "Send now"
    if s.busy then
      tip = s.can_steer and "Send now, into the turn under way" or "Send after this turn"
    end
    row[#row + 1] = ui.button({
      id = format("queue%d.send", item.uid),
      icon = "arrow_up",
      quiet = true,
      tooltip = tip,
      on_click = function() act.send_now(view, item) end,
    })
  end
  row[#row + 1] = ui.button({
    id = format("queue%d.edit", item.uid),
    icon = "pencil",
    quiet = true,
    tooltip = "Edit in the box",
    on_click = function() act.edit_queued(view, item) end,
  })
  row[#row + 1] = ui.button({
    id = format("queue%d.remove", item.uid),
    icon = "close",
    quiet = true,
    tooltip = "Remove",
    on_click = function() act.remove_queued(view, item) end,
  })
  return ui.row({ gap = 4, padding = { left = 6 }, align_y = "center" }, row)
end

-- The messages that wait: on their own for the turn's end, or held for the user
-- to send, edit or remove
local function queue_node(view)
  local s = view.state
  local lost
  if s.queue_lost then
    local what = counted(s.queue_lost, "A queued message was", "%d queued messages were")
    lost = small(what .. " too long to keep when typo closed", "modified")
  end
  if #s.queue == 0 then
    return lost
  end
  local held, unsure = 0, 0
  for _, item in ipairs(s.queue) do
    held = held + (item.held and 1 or 0)
    unsure = unsure + (item.held == "maybe" and 1 or 0)
  end

  local title = "Queued: sent when the agent is free"
  if held == #s.queue then
    title = held == 1 and "Not sent yet" or format("%d messages not sent yet", held)
    if unsure > 0 then
      title = "Held: send again or remove"
    end
  elseif held > 0 then
    title = format("Queued, %d held", held)
  end
  local head = { small(title, "dim"), ui.spacer() }
  if held - unsure > 1 then
    head[#head + 1] = ui.button({
      id = "queue.send_all",
      label = "Send all",
      quiet = true,
      on_click = function() act.send_held(view) end,
    })
  end

  local rows = { ui.row({ gap = 8, padding = { left = 6 }, align_y = "center" }, head) }
  for i, item in ipairs(s.queue) do
    if i > QUEUE_ROWS then
      rows[#rows + 1] = small(format("and %d more", #s.queue - QUEUE_ROWS))
      break
    end
    rows[#rows + 1] = queue_row(view, item)
  end
  rows[#rows + 1] = lost
  local look = { id = "queue", gap = 2, padding = 6, radius = 8, border = "border" }
  return ui.column(look, rows)
end

-- What the turn is doing, worked out from the entries as they are: a prompt
-- waiting, else the newest tool call under way (an update for an older call
-- can come after a newer one starts), else what the last update said
local RUNNING_LOOKBACK = 40

local function turn_status(s)
  if s.asks[1] then
    return "Waiting for you…"
  end
  for i = #s.entries, math.max(1, #s.entries - RUNNING_LOOKBACK), -1 do
    local entry = s.entries[i]
    if entry.kind == "tool" and transcript.running(entry) then
      return tool_status[entry.tool_kind] or "Working…"
    end
  end
  return s.status or "Working…"
end

-- What the agent is doing, nil while it is idle
local function status_text(s)
  if s.busy and s.turn_started then
    return turn_status(s) .. " " .. transcript.duration(os.time() - s.turn_started)
  elseif s.opening or s.loading or (s.conn and not s.conn.initialized) then
    return s.status or "Working…"
  end
  return nil
end

-- A running subagent on its line of the list: a click shows its card
local function sub_row(view, sub, i)
  local s = view.state
  local children = present(
    ui.icon("bot", { color = "accent" }),
    ui.text(sub.title, { style = "small", color = "text", max_lines = 1 }),
    small(transcript.sub_doing(sub)),
    ui.spacer(),
    sub_state(s, sub),
    sub_stop(view, sub, format("stop_sub%d", i))
  )
  local look = { id = "sub" .. i, gap = 8, padding = { x = 6, y = 3 }, radius = 4 }
  look.align_y = "center"
  look.on_click = function()
    -- Its card, opened with those it is in, scrolled to
    local card = sub.card
    s.reveal, s.window_end = "agent" .. card.uid, nil
    card.open = true
    local parent = sub.parent
    while parent and parent ~= s do
      parent.card.open = true
      parent = parent.parent
    end
    view:update()
  end
  return ui.row(look, children)
end

-- The line over the box: what the agent is doing, and how many subagents run,
-- which opens to a list of them. None while nothing goes on
local function status_node(view)
  local s = view.state
  local text = status_text(s)
  local running = transcript.running_subs(s)
  if not text and #running == 0 then
    return nil
  end

  local head = {}
  if text then
    head[1] = ui.text(text, { style = "small", color = "accent", max_lines = 1 })
  end
  local look = { id = "status", gap = 8, padding = { x = 6, y = 3 }, radius = 4 }
  look.align_y = "center"
  if #running > 0 then
    head[#head + 1] = ui.icon("bot", { color = "dim" })
    head[#head + 1] = small(counted(#running, "1 subagent running", "%d subagents running"), "dim")
    head[#head + 1] = ui.spacer()
    head[#head + 1] = chevron(s.subs_open)
    look.on_click = toggle(view, s, "subs_open")
  end

  local rows = { ui.row(look, head) }
  if s.subs_open then
    for i, sub in ipairs(running) do
      if i > SUB_ROWS then
        rows[#rows + 1] = small(format("and %d more", #running - SUB_ROWS))
        break
      end
      rows[#rows + 1] = sub_row(view, sub, i)
    end
  end
  return ui.column({ gap = 2 }, rows)
end

-- A part of the pane, or a line in its place if it can't be drawn, so what an
-- agent sent never takes the pane down with it
local function part(name, draw, ...)
  local ok, node = pcall(draw, ...)
  if ok then
    return node
  end
  typo.log(format("agent: %s can't be shown: %s", name, tostring(node)))
  return ui.text(name .. " can't be shown", { style = "small", color = "error" })
end

-- --- The box ---------------------------------------------------------------------

-- The past prompts Up recalls, and the most text of them a tree takes (a long
-- paste isn't kept)
local HISTORY_MAX = 100
local HISTORY_BYTES = 64 * 1024

-- What was typed before, oldest first, for Up in the box: the newest that
-- fit HISTORY_BYTES, as the history goes into every tree
local function typed_history(s)
  local out, used = {}, 0
  local function keep(text)
    if #out < HISTORY_MAX and used + #text <= HISTORY_BYTES then
      table.insert(out, 1, text)
      used = used + #text
    end
  end

  -- Newest first: the queued ones, then those sent
  for i = #s.queue, 1, -1 do
    keep(s.queue[i].text)
  end
  for i = #s.entries, 1, -1 do
    if #out == HISTORY_MAX then
      break
    end
    if s.entries[i].kind == "user" then
      keep(message_text(s.entries[i]))
    end
  end
  return out
end

-- The agent's commands, listed while a "/" and a word are typed, each with its
-- description's first sentence (some are paragraphs)
local function command_choices(s)
  local out = {}
  for _, command in ipairs(s.commands or {}) do
    local name = type(command) == "table" and text_of(command.name) or ""
    if name ~= "" then
      local about = text_of(command.description)
      out[#out + 1] = {
        value = name,
        label = name,
        tooltip = one_line(about:match("^(.-[%.!?])%s") or about),
      }
    end
  end
  return out
end

-- A select of the box's row
local function small_select(props)
  props.quiet = true
  return ui.select(props)
end

-- The session's modes, as a select: how the agent asks before acting is the
-- user's decision, so only their own pointer and keys change it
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
  return small_select({
    id = "mode",
    value = s.mode,
    options = options,
    tooltip = "How the agent asks before acting",
    decision = true,
    on_change = function(value)
      if s.conn and s.ready then
        act.set_mode(view, value)
      end
    end,
  })
end

-- The session's option of a category ("model", "thought_level"), as a select.
-- Only what doesn't change how the agent asks: modes go through mode_select
local function option_select(view, category, id, name)
  local s = view.state
  for _, option in ipairs(s.config or {}) do
    local fits = type(option) == "table" and option.type == "select"
      and type(option.id) == "string" and (option.category == category or option.id == id)
    if fits and option.id ~= "mode" and option.category ~= "mode" then
      local options, chosen = {}, nil
      for _, o in ipairs(list_of(option.options)) do
        if type(o) == "table" then
          options[#options + 1] = { value = o.value, label = o.name, tooltip = o.description }
          if o.value == option.currentValue then
            chosen = text_of(o.name)
          end
        end
      end
      return small_select({
        id = id,
        value = option.currentValue,
        -- "Default (recommended)" is long for the row: its menu says it
        label = chosen and chosen:gsub("%s*%(.*%)$", "") or nil,
        options = options,
        tooltip = "The agent's " .. name,
        on_change = function(value)
          if s.conn and s.ready then
            act.set_option(view, option.id, value, name)
          end
        end,
      })
    end
  end
  return nil
end

-- The row under the box: mode, model and effort at the left; the ring, Stop
-- while a turn runs, and Send at the right
local function controls(view)
  local s = view.state
  local row = {}
  if s.ready then
    row = present(
      part("The mode", mode_select, view),
      part("The model", option_select, view, "model", "model", "model"),
      part("The effort", option_select, view, "thought_level", "effort", "effort")
    )
  end
  row[#row + 1] = ui.spacer()
  row[#row + 1] = part("The usage", usage.ring, view)
  if s.busy then
    row[#row + 1] = ui.button({
      id = "stop",
      icon = "square",
      tooltip = "Stop",
      key = not s.asks[1] and "escape" or nil,
      on_click = function() act.cancel(view) end,
    })
  end
  if not s.busy or s.has_draft then
    row[#row + 1] = ui.button({
      id = "send",
      icon = "arrow_up",
      tooltip = s.busy and "Queue" or "Send",
      primary = true,
      submits = "input",
    })
  end
  return ui.row({ gap = 4, padding = { left = 6 }, align_y = "center" }, row)
end

-- The box's text changed: drawn again only when Send comes or goes
local function on_typing(view, text)
  local s = view.state
  s.draft = text_of(text)
  s.input_value = nil
  local has_draft = s.draft:find("%S") ~= nil
  if has_draft ~= s.has_draft then
    s.has_draft = has_draft
    view:update()
  end
end

local function composer(view)
  local s = view.state
  -- Before what is docked over it, so a large prompt leaves room for the box
  local look = { id = "composer", outlines = "input", border = "border", radius = 10, gap = 4 }
  look.first = true
  look.padding = { left = 2, right = 6, top = 4, bottom = 6 }
  return ui.column(look, {
    ui.textarea({
      id = "input",
      placeholder = s.busy and "Queue a message…" or "Ask the agent…",
      bare = true,
      rows = 2,
      focus = true,
      value = s.input_value,
      history = typed_history(s),
      choices = command_choices(s),
      trigger = "/",
      on_change = function(text) on_typing(view, text) end,
      on_submit = function(text)
        s.input_value, s.draft, s.has_draft = nil, "", false
        act.send(view, text)
      end,
    }),
    controls(view),
  })
end

-- --- The pane ------------------------------------------------------------------

function M.render(view)
  local s = view.state
  local column = {
    ui.actions({
      ui.button({
        id = "history",
        icon = "history",
        tooltip = "Recent chats",
        on_click = function() act.toggle_history(view) end,
      }),
      ui.button({
        id = "new",
        icon = "plus",
        tooltip = "New conversation",
        on_click = function() act.go_to(view, nil) end,
      }),
    }),
  }
  if s.history_open then
    column[2] = part("The recent chats", history.popup, view, function(chat)
      act.go_to(view, chat)
    end)
  end

  -- The conversation, its latest entries
  column[#column + 1] = part("The conversation", #s.entries == 0 and empty_state or conversation,
    view)

  -- What is docked over the box, and the box
  local docked = present(
    leaving_panel(view),
    ask_panel(view),
    part("The plan", plan_node, view),
    part("The queue", queue_node, view),
    part("The status", status_node, view),
    composer(view)
  )
  -- Before the conversation, so what waits for the user is there whatever the
  -- conversation takes
  local look = { padding = { left = 10, right = 10, top = 4, bottom = 10 }, gap = 6 }
  look.first = true
  column[#column + 1] = ui.column(look, docked)
  return ui.column({ width = "grow", height = "grow" }, column)
end

return M
