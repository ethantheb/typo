-- A tool call exactly as the agent sent it: the parts that say what it does, as
-- the JSON text of the message they came in, never decoded and encoded again
-- (which loses nulls, a large number's digits, a name given twice). A prompt
-- shows it whole, but for what its nicer view shows word for word. A message
-- with a name twice in one object is refused before it gets here (json.decode)

local M = {}

local members = typo.json.members

-- The parts of a call that say what it does, by their names in ACP. The others
-- say how it goes (status, rawOutput) or which it is
M.PARTS = { "title", "rawInput", "content", "locations" }
local ASKS = { title = true, rawInput = true, content = true, locations = true }
local KNOWN = {
  toolCallId = true, kind = true, status = true, rawOutput = true, sessionUpdate = true,
  _meta = true, title = true, rawInput = true, content = true, locations = true,
}

-- Whether an update tells of any of them
function M.told(update)
  for _, name in ipairs(M.PARTS) do
    if update[name] ~= nil then
      return true
    end
  end
  return false
end

-- The parts in the call a message holds as `params[key]`, by name, each the
-- text of its value; those ACP doesn't know are in `others`, a list. nil when
-- what it says can't be told for sure
function M.take(line, key)
  local list = members(line, "params", key)
  if not list then
    return nil
  end
  local out = { others = {} }
  for _, part in ipairs(list) do
    if part.json == "null" then
      -- Not given: it stays as it was
    elseif ASKS[part.name] then
      out[part.name] = part.json
    elseif not KNOWN[part.name] then
      out.others[#out.others + 1] = part
    end
  end
  return out
end

-- Notes the parts of an update on a call's entry, over those of before. One
-- that can't be told leaves the call unknown
function M.note(entry, taken)
  if not taken then
    entry.unread = true
    return
  end
  local exact = entry.exact or {}
  for _, name in ipairs(M.PARTS) do
    exact[name] = taken[name] or exact[name]
  end
  entry.exact = exact
end

-- What the parts noted take
function M.size(entry)
  local size = 0
  for _, name in ipairs(M.PARTS) do
    size = size + #(entry.exact and entry.exact[name] or "")
  end
  return size
end

-- --- Whether a part says anything ----------------------------------------------

-- Whether there is nothing in a value at all: "", an object or a list of nothing
function M.bare(json)
  local list = members(json)
  return list and #list == 0 or M.string(json) == ""
end

-- Whether a value says anything: a text that isn't blank, a number, true or
-- false, or an object or a list with one in it, but for the members named `skip`
function M.says(json, skip)
  if json == nil or json == "null" then
    return false
  end
  local list = members(json)
  if not list then
    local text = M.string(json)
    return text == nil or text:find("%S") ~= nil
  end
  for _, member in ipairs(list) do
    if member.name ~= (skip or false) and M.says(member.json, skip) then
      return true
    end
  end
  return false
end

-- Whether a call's content says what it does: the type of an item doesn't, nor
-- where a terminal's output is
function M.content_says(json)
  for _, part in ipairs(M.list(json) or {}) do
    local kind, text = M.item(part.json)
    local blank = kind == "text" and not text:find("%S")
    if kind ~= "terminal" and not blank and M.says(part.json, "type") then
      return true
    end
  end
  return json ~= nil and not M.list(json) and M.says(json)
end

-- --- What a view shows word for word -------------------------------------------

-- A string's text, nil unless it is one that says all its characters
function M.string(json)
  local list = json and members("[" .. json .. "]")
  return list and #list == 1 and list[1].text or nil
end

-- Whether a value is a number, true, false or null, which are shown as they are
-- written
function M.is_scalar(json)
  return json == "true" or json == "false" or json == "null"
    or json:find("^%-?%d[%deE%.%+%-]*$") ~= nil
end

-- An object's members as a list of { name, json, text } when each has a plain
-- name of its own and is a scalar (no `text`) or a string that says all its
-- characters, else nil
function M.fields(json)
  local list = json and json:find("^{") and members(json)
  if not list then
    return nil
  end
  local named = {}
  for _, field in ipairs(list) do
    local plain = field.name:find("^[%w_%-]+$") and not named[field.name]
    if not plain or not (field.text or M.is_scalar(field.json)) then
      return nil
    end
    named[field.name] = true
  end
  return list
end

-- An object's members by name when they are among these, else nil.
-- `_meta`, which ACP keeps for the programs' own use, is passed over
local function just(json, names)
  local list = json:find("^{") and members(json)
  if not list then
    return nil
  end
  local out = {}
  for _, field in ipairs(list) do
    if not names[field.name] and field.name ~= "_meta" then
      return nil
    end
    out[field.name] = field
  end
  return out
end

local BLOCK = { type = true, content = true }
local TEXT = { type = true, text = true }
local TERMINAL = { type = true, terminalId = true }
local DIFF = { type = true, path = true, oldText = true, newText = true }

-- What an item of a call's content is: a text the agent says ("text", the
-- text), the output of a terminal ("terminal"), a change ("diff", its texts and
-- whether a diff of them shows all there is to it), else nil
function M.item(json)
  local outer = just(json, BLOCK)
  if outer and outer.type and outer.type.text == "content" and outer.content then
    local inner = just(outer.content.json, TEXT)
    local is_text = inner and inner.type and inner.type.text == "text"
    if is_text and inner.text and inner.text.text then
      return "text", inner.text.text
    end
    return nil
  end

  local terminal = just(json, TERMINAL)
  if terminal and terminal.type and terminal.type.text == "terminal" then
    return "terminal"
  end

  -- A change of a file that isn't there yet has no oldText, or a null
  local diff = just(json, DIFF)
  local whole = diff and diff.type and diff.type.text == "diff"
    and diff.path and diff.path.text and diff.newText and diff.newText.text
  if not whole then
    return nil
  end
  local none = not diff.oldText or diff.oldText.json == "null"
  local old, new = none and "" or diff.oldText.text, diff.newText.text
  if not old then
    return nil
  end

  -- A diff doesn't show how lines end, nor whether the last one does
  local ends_alike = old ~= "" and (old:sub(-1) == "\n") == (new:sub(-1) == "\n")
  local told = old ~= new and ends_alike and not (old .. new):find("\r", 1, true)
  return "diff", old, new, told
end

local PLACE = { path = true, line = true }

-- The file and the line (nil for none) a location names, nil unless that is all
-- it says
function M.place(json)
  local place = just(json, PLACE)
  local path = place and place.path and place.path.text
  if not path or path == "" then
    return nil
  end
  local line = place.line and place.line.json ~= "null" and place.line.json or nil
  if line and not line:find("^%d+$") then
    return nil
  end
  return path, line
end

-- An array's elements, nil for anything else
function M.list(json)
  return json and json:find("^%[") and members(json) or nil
end

return M
