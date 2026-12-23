-- What a permission prompt shows. It is the call as it was asked about, copied
-- then: a later update of the call doesn't change what an answer allows. The
-- call as the agent sent it (exact.lua) is what is allowed, so all of it is
-- shown, but for what stands above it word for word; the command, the files and
-- the changes above it are there to read it by. The prompt is a question
-- (`whole`): typo marks what can't be seen in it, and what allows it is off
-- while something in it is cut or hasn't been in view

local format = string.format
local transcript = require("transcript")
local exact = require("exact")

local text_of, list_of = transcript.text_of, transcript.list_of

local M = {}

-- A text of more lines, characters or empty lines in a row than these says how
-- many it has, as the prompt scrolls
local LINES_SAID = 12
local CHARS_SAID = 1000
local EMPTY_SAID = 8
-- How tall the prompt's box gets before it scrolls
local BOX_HEIGHT = 320
-- The files and changes shown over the call itself, which has them all
local SHOWN_MOST = 20

local TOO_LONG = "This is too long to show whole, so it can't be allowed here. Decline it and "
  .. "ask the agent for smaller steps, or choose another mode."

-- Why a call can't be allowed when typo doesn't have all of it
local UNREAD = "typo couldn't read all of this request, so it can't be allowed"
local LET_GO = "typo no longer has all of this call, so it can't be allowed. Decline it and "
  .. "ask the agent to try again"
local NOTHING = "The agent doesn't say what this would do, so it can't be allowed"

-- What a call of each kind asks for
local KIND_ASKS = {
  read = "to read a file",
  edit = "to change a file",
  delete = "to delete a file",
  move = "to move a file",
  search = "to search",
  execute = "to run a command",
  fetch = "to fetch from the web",
  switch_mode = "to go on with its plan",
}

-- What an option does, by its kind: its name is the agent's
local OPTION_TIPS = {
  allow_once = "Allows this, this time",
  allow_always = "Allows this and others like it from now on, without asking",
  reject_once = "Doesn't allow this",
  reject_always = "Doesn't allow this or others like it from now on",
}

-- The call an ask is about: its entry's, `taken` the request's own parts. What
-- the entry holds is replaced by its updates, never changed in place, so its
-- tables are the ask's as they are. `problem` says why it can't be allowed when
-- typo doesn't have all of it, or it is empty
function M.call_of(entry, taken)
  local call = {
    title = entry.title,
    kind = entry.tool_kind,
    input = entry.rawInput,
    content = entry.content,
    locations = entry.locations,
    exact = {},
    others = taken and taken.others or {},
  }
  local lost, any = false, false
  for _, part in ipairs(call.others) do
    any = any or exact.says(part.json)
  end
  for _, name in ipairs(exact.PARTS) do
    local json = entry.exact and entry.exact[name]
    call.exact[name] = json
    local had = entry[name] ~= nil and not (name == "title" and entry.untitled)
    lost = lost or (had and json == nil)
    any = any or (name == "content" and exact.content_says or exact.says)(json)
  end

  if entry.unread or not taken then
    call.problem = UNREAD
  elseif lost or entry.gone then
    call.problem = LET_GO
  elseif not any then
    call.problem = NOTHING
  end
  return call
end

-- Whether a call's `command` is one
local function runs(command)
  local kind = type(command)
  return kind == "table" or kind == "number" or text_of(command):find("%S") ~= nil
end

function M.heading(ask)
  local who = ask.sub and "A subagent" or "The agent"
  if ask.kind == "form" then
    return who .. " has a question"
  end

  -- The kind is the agent's word: a call with a command runs it, whatever that says
  local call = ask.call
  local command = type(call.input) == "table" and call.input.command
  local kind = runs(command) and "execute" or call.kind
  return who .. " asks " .. (KIND_ASKS[kind] or "to go on")
end

-- --- What is asked -------------------------------------------------------------

-- What a prompt is made of as it goes: its nodes, and the texts that stand in
-- them word for word. `told` has the input's fields shown in a place of their
-- own, by name
local function sheet(s, uid)
  return { s = s, uid = uid, out = {}, shown = {}, told = {}, blocks = 0 }
end

local function put(page, node)
  page.out[#page.out + 1] = node
end

local function put_label(page, text)
  put(page, ui.text(text, { style = "small", color = "dim" }))
end

-- The most empty lines in a row
local function empty_run(text)
  local most = 0
  for run in text:gmatch("\n[ \t\r\n]*\n") do
    local _, breaks = run:gsub("\n", "")
    most = math.max(most, breaks - 1)
  end
  return most
end

-- For what is written like one of typo's own marks, as "<300 spaces>"
local ALIKE_ONE = "%d <…> mark is the text's own, not typo's"
local ALIKE = "%d <…> marks are the text's own, not typo's"

-- What to look out for in a text, said over it: how long it is, and what could
-- hide a part of it. nil for nothing
local function flags(text)
  local out, odd = {}, false
  local function flag(pattern, count, is_odd)
    out[#out + 1] = format(pattern, count)
    odd = odd or is_odd
  end

  local _, breaks = text:gsub("\n", "")
  if breaks >= LINES_SAID then
    flag("%d lines", breaks + 1)
  end
  if #text > CHARS_SAID then
    flag("%d characters", #text)
  end
  local _, wide = text:gsub("\r\n", "")
  if wide > 0 then
    flag(wide == 1 and "%d Windows line ending" or "%d Windows line endings", wide)
  end
  local empty = empty_run(text)
  if empty >= EMPTY_SAID then
    flag("%d empty lines in a row", empty, true)
  end
  local codes, blanks, alike = typo.marked(text)
  if blanks > 0 then
    flag("a run of %d spaces", blanks, true)
  end
  if codes > 0 then
    flag(codes == 1 and "%d character shown as its code" or "%d characters shown as their codes",
      codes, true)
  end
  if alike > 0 then
    flag(alike == 1 and ALIKE_ONE or ALIKE, alike, true)
  end
  if #out == 0 then
    return nil
  end
  return ui.text(table.concat(out, " · "), {
    style = "small", color = odd and "modified" or "faint",
  })
end

-- A text word for word, under what to look out for in it: a block on the code
-- background, or `as` the agent's own "words" or a "value" on lines of its own
local function put_text(page, text, id, as)
  page.blocks = page.blocks + 1
  id = id or format("ask%d.%d", page.uid, page.blocks)
  local node
  if as then
    node = ui.text(text, { id = id, style = as == "value" and "mono" or nil })
  else
    node = ui.column({ background = "code", radius = 4, padding = { x = 8, y = 6 } }, {
      ui.text(text, { id = id, style = "mono" }),
    })
  end
  local about = flags(text)
  put(page, about and ui.column({ gap = 4 }, { about, node }) or node)
  page.shown[text] = true
end

-- The fields of a tool's input whose text says what it is by their names
local FIELDS = {
  command = true, description = true, plan = true, prompt = true, content = true,
  path = true, file_path = true, notebook_path = true, old_string = true, new_string = true,
  pattern = true, query = true, url = true, host = true,
}

-- The most fields shown one by one
local FIELDS_MOST = 20

-- The input's fields when all it has are strings under such names and scalars,
-- else nil: each is shown word for word, by its name, so nothing is left to say
-- in JSON
local function known_fields(json)
  local fields = exact.fields(json)
  if not fields or #fields > FIELDS_MOST then
    return nil
  end
  for _, field in ipairs(fields) do
    if field.text and not FIELDS[field.name] then
      return nil
    end
  end
  return fields
end

-- What the agent says of the call: what it is for, its title unless that is
-- the command, and the texts it comes with. Its words, not what is allowed: a
-- text that is also a field of the input stands there, under its name
local function put_words(page, call, command, items, fields)
  local about = text_of(type(call.input) == "table" and call.input.description)
  if about:find("%S") then
    put_label(page, "The agent's description:")
    put_text(page, about, nil, "words")
    page.told.description = about
  end

  local words = {}
  local title = exact.string(call.exact.title)
  if title and title ~= command and title ~= "`" .. command .. "`" then
    words[#words + 1] = title
  end
  for _, item in ipairs(items) do
    words[#words + 1] = item.kind == "text" and item.text or nil
  end

  local is_field = {}
  for _, field in ipairs(fields or {}) do
    if field.text then
      is_field[field.text] = true
    end
  end

  local labeled = false
  for _, text in ipairs(words) do
    if text:find("%S") and not page.shown[text] and not is_field[text] then
      if not labeled then
        put_label(page, "The agent says:")
        labeled = true
      end
      put_text(page, text, nil, "words")
    end
  end
end

-- How a text's lines end: "\r\n", "\n", both, or nil without line breaks
local function endings(text)
  local _, breaks = text:gsub("\n", "")
  local _, wide = text:gsub("\r\n", "")
  if breaks == 0 then
    return nil
  end
  return wide == 0 and "\n" or wide == breaks and "\r\n" or "both"
end

-- What a diff of two texts doesn't show of how their lines end, if anything
local function ending_note(old, new)
  if old == "" or new == "" then
    return nil
  end
  local was, is = endings(old), endings(new)
  if old:gsub("\r\n", "\n") == new:gsub("\r\n", "\n") then
    return "Only its line endings change"
  elseif was and is and (was ~= is or was == "both") then
    return "Its line endings change too"
  elseif (old:sub(-1) == "\n") ~= (new:sub(-1) == "\n") then
    return new:sub(-1) == "\n" and "A line ending is added after its last line"
      or "The line ending after its last line goes"
  end
  return nil
end

-- Says that texts drawn without `flags` over them have what looks like a mark
local function put_alike(page, ...)
  local alike = 0
  for _, text in ipairs({ ... }) do
    alike = alike + select(3, typo.marked(text))
  end
  if alike > 0 then
    local said = format(alike == 1 and ALIKE_ONE or ALIKE, alike)
    put(page, ui.text(said, { style = "small", color = "modified" }))
  end
end

-- A change under its file's path
local function put_diff(page, item, k)
  local path = text_of(item.value.path)
  local old, new = item.old, item.new
  put_label(page, transcript.relative(page.s, path))
  put_alike(page, path, old, new)
  if old == new then
    put(page, ui.text("Nothing changes", { style = "small", color = "faint" }))
    return
  end
  put(page, ui.diff({ id = format("diff%d.%dp", page.uid, k), old = old, new = new, path = path }))
  local note = ending_note(old, new)
  if note then
    put_label(page, note)
  end
end

-- The files the call names, but those over their changes, then the changes.
-- Whether every one is there
local function put_files(page, call, items)
  local named, count, all = {}, 0, true
  for k, item in ipairs(items) do
    if item.kind == "diff" and k <= SHOWN_MOST then
      named[text_of(item.value.path)] = true
    end
  end
  for _, place in ipairs(exact.list(call.exact.locations) or {}) do
    local path, line = exact.place(place.json)
    local name = path and (line and format("%s, line %s", path, line) or path)
    if not name or not named[name] and count >= SHOWN_MOST then
      all = false
    elseif not named[name] then
      named[name], count = true, count + 1
      put_label(page, transcript.relative(page.s, name))
      put_alike(page, path)
    end
  end
  for k, item in ipairs(items) do
    if item.kind == "diff" and k <= SHOWN_MOST then
      put_diff(page, item, k)
    end
  end
  return all and exact.list(call.exact.locations) ~= nil
end

-- The input's numbers, booleans and nulls as they were sent, each by its name:
-- a command's timeout, whether it goes on in the background
local function put_scalars(page, fields)
  for _, field in ipairs(fields or {}) do
    if not field.text then
      put_text(page, field.name .. ": " .. field.json, nil, "value")
    end
  end
end

-- The call's input: its texts not shown yet, each under its name, word for word,
-- else its JSON as it was sent
local function put_input(page, json, fields)
  if not fields then
    put_label(page, "Exactly what it sends:")
    put_text(page, json)
    return
  end

  for _, field in ipairs(fields) do
    if field.text == "" then
      put_label(page, field.name .. " is empty")
    elseif field.text and page.told[field.name] ~= field.text then
      put_label(page, field.name)
      put_text(page, field.text)
    end
  end
end

-- Whether what stands above shows all of the call's content: the agent's texts
-- word for word, and with an input, which says what is done, the changes a diff
-- shows all of, or whose texts are the input's
local function content_shown(page, items, has_input)
  local function shown(text)
    return text == "" or page.shown[text]
  end
  for k, item in ipairs(items) do
    local ok = item.kind == "text" and shown(item.text)
    if has_input and item.kind == "diff" then
      ok = k <= SHOWN_MOST and (item.told or shown(item.old) and shown(item.new))
    elseif has_input and item.kind == "terminal" then
      ok = true
    end
    if not ok then
      return false
    end
  end
  return true
end

-- The items of a call's content, each with what it is (exact.item)
local function content_items(call)
  local items = {}
  for k, part in ipairs(exact.list(call.exact.content) or {}) do
    local kind, a, b, told = exact.item(part.json)
    local item = { kind = kind, value = list_of(call.content)[k] }
    if kind == "text" then
      item.text = a
    elseif kind == "diff" then
      item.old, item.new, item.told = a, b, told
      item.value = list_of(item.value)
    end
    items[k] = item
  end
  return items
end

-- What is asked for: what the agent says of it, its command, its files and
-- their changes, then the call itself, as far as it isn't shown yet
local function call_nodes(s, ask)
  local call = ask.call
  local page = sheet(s, ask.uid)
  if call.problem then
    put(page, ui.text(call.problem, { color = "error" }))
  end

  local parts = call.exact
  local items = content_items(call)
  local command = text_of(type(call.input) == "table" and call.input.command)
  local fields = known_fields(parts.rawInput)
  put_words(page, call, command, items, fields)
  put_scalars(page, fields)
  if command ~= "" then
    put_text(page, command, format("cmd%dp", ask.uid))
    page.told.command = command
  end
  local listed = put_files(page, call, items)

  local has_input = exact.says(parts.rawInput)
  if parts.rawInput and not exact.bare(parts.rawInput) then
    put_input(page, parts.rawInput, fields)
  end
  if parts.title and not exact.string(parts.title) then
    put_label(page, "Its title, exactly:")
    put_text(page, parts.title)
  end
  local whole = exact.list(parts.content) and content_shown(page, items, has_input)
  if parts.content and not exact.bare(parts.content) and not whole then
    put_label(page, "Its content, exactly:")
    put_text(page, parts.content)
  end
  local all_said = has_input and listed
  if parts.locations and not exact.bare(parts.locations) and not all_said then
    put_label(page, "Its files, exactly:")
    put_text(page, parts.locations)
  end
  for _, part in ipairs(call.others) do
    put_label(page, "Also in the request:")
    put_text(page, part.name .. ": " .. part.json)
  end
  return page.out
end

-- --- The answers ---------------------------------------------------------------

local function trimmed(text)
  return text:match("^%s*(.-)%s*$")
end

-- What an option does, added to its name when that doesn't say so: the name is
-- the agent's
local KIND_NOTES = {
  allow_once = "allows it once",
  allow_always = "always allows it",
  reject_once = "declines it",
  reject_always = "always declines it",
}
local YES = {
  allow = true, yes = true, approve = true, accept = true, run = true, proceed = true, ok = true,
}
local NO = {
  reject = true, no = true, deny = true, decline = true, cancel = true, refuse = true,
  ["don't"] = true, never = true, skip = true,
}

-- An option's label: its name, with what it does when the name says something
-- else or leaves it out
local function option_label(option, k)
  local name = trimmed(text_of(option.name))
  if name == "" then
    name = trimmed(text_of(option.optionId))
  end
  if name == "" then
    name = format("Option %d", k)
  end

  -- What its words say. "Don't ask again" is about asking, not a no
  local plain = name:lower():gsub("’", "'"):gsub("don't ask", "always")
  local yes, no, always = false, false, false
  for word in plain:gmatch("[%a']+") do
    yes, no = yes or YES[word] or false, no or NO[word] or false
    always = always or word == "always" or word == "never"
  end
  local kind = tostring(option.kind)
  local rejects, lasts = kind:find("^reject_") ~= nil, kind:find("_always$") ~= nil
  local agrees = yes == not rejects and no == rejects and always == lasts
  if KIND_NOTES[kind] and agrees then
    return name
  end
  return format("%s (%s)", name, KIND_NOTES[kind] or "typo doesn't know what it does")
end

local function dismiss_button(ask, answer)
  return ui.button({
    id = format("perm%d.dismiss", ask.uid),
    label = "Dismiss",
    key = "escape",
    tooltip = "Doesn't allow this",
    decision = true,
    declines = true,
    on_click = function() answer(nil) end,
  })
end

-- A prompt's options, on as many lines as a narrow pane needs. Enter allows once
-- and Esc rejects, the first option of each kind. One without a way to decline
-- can be dismissed, which answers it cancelled. They are decisions: only the
-- user's own pointer and keys press them, never typo ctl's (the agent has typo
-- ctl), and typo ctl's requests wait while one shows. Those that allow are off
-- when typo doesn't have all of what they would
local function buttons(ask, answer)
  local row = {}
  local allow_key, reject_key, declines = "enter", "escape", false
  for k, option in ipairs(ask.options) do
    local kind = tostring(option.kind)
    local rejects = kind == "reject_once" or kind == "reject_always"
    declines = declines or rejects
    local key
    if kind == "allow_once" and allow_key then
      key, allow_key = allow_key, nil
    elseif kind == "reject_once" and reject_key then
      key, reject_key = reject_key, nil
    end

    row[k] = ui.button({
      id = format("perm%d.%d", ask.uid, k),
      label = option_label(option, k),
      tooltip = OPTION_TIPS[kind],
      disabled = ask.call.problem ~= nil and not rejects,
      primary = k == 1 and kind:match("^allow") ~= nil,
      key = key,
      decision = true,
      declines = rejects,
      on_click = function() answer(option.optionId) end,
    })
  end
  if not declines then
    row[#row + 1] = dismiss_button(ask, answer)
  end
  -- Before what is asked, so a large one leaves room for them
  return ui.row({ gap = 6, wrap = true, first = true }, row)
end

-- In place of what couldn't be drawn: not known, so only to be dismissed
function M.failed(ask, problem, answer)
  return ui.column({ gap = 8 }, {
    ui.text("What it asks for can't be shown: " .. tostring(problem), { color = "error" }),
    ui.row({}, { dismiss_button(ask, answer) }),
  })
end

-- A prompt under its heading. `answer(option_id)` answers it, nil declining
function M.node(s, ask, answer)
  local ok, inside = pcall(call_nodes, s, ask)
  if not ok then
    return M.failed(ask, inside, answer)
  end

  local children = {}
  if ask.sub then
    local title = ui.text(ask.sub.title, { style = "small", color = "dim" })
    children[1] = ui.row({ gap = 6 }, { ui.icon("bot", { color = "dim" }), title })
  end
  local look = { id = "ask" .. ask.uid, max_height = BOX_HEIGHT, gap = 6 }
  children[#children + 1] = ui.scroll(look, inside)
  children[#children + 1] = buttons(ask, answer)
  children[#children + 1] = ui.text(TOO_LONG, { style = "small", color = "error", when_cut = true })
  return ui.column({ gap = 8 }, children)
end

return M
