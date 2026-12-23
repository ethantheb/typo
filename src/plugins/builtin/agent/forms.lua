-- The agent's questions (elicitation/create, a form): a JSON schema of plain
-- properties, each shown as a question with its options or a box. A form with
-- anything else in it is refused, so the agent asks another way. The answers
-- are the user's: sending or skipping them is a `decision`

local format = string.format
local transcript = require("transcript")
local text_of, list_of = transcript.text_of, transcript.list_of
local cut_text = transcript.cut_text

local M = {}

-- The most questions, options and text of each a form may have
local FIELDS_MAX = 16
local OPTIONS_MAX = 32
local TEXT_MAX = 4000

local function some(text)
  text = cut_text(text_of(text), TEXT_MAX)
  return text ~= "" and text or nil
end

-- A schema's options: `oneOf`/`anyOf` ({const, title, description}) or `enum`
local function options_of(schema)
  local out = {}
  for _, o in ipairs(list_of(schema.oneOf or schema.anyOf)) do
    if type(o) == "table" and type(o.const) == "string" then
      out[#out + 1] = {
        value = o.const,
        label = some(o.title) or o.const,
        about = some(o.description),
      }
    end
  end
  if #out == 0 then
    for i, value in ipairs(list_of(schema.enum)) do
      if type(value) == "string" then
        local names = list_of(schema.enumNames)
        out[#out + 1] = { value = value, label = some(names[i]) or value }
      end
    end
  end
  return out
end

-- A property as a field, or nil and why it can't be asked
local function field_of(key, schema)
  local field = { key = key, title = some(schema.title), about = some(schema.description) }
  local kind = schema.type
  if kind == "string" then
    field.options = options_of(schema)
    field.kind = #field.options > 0 and "one" or "text"
    field.value = some(schema.default)
  elseif kind == "array" and type(schema.items) == "table" then
    field.kind, field.options = "many", options_of(schema.items)
    field.value = {}
    for _, value in ipairs(list_of(schema.default)) do
      field.value[tostring(value)] = true
    end
    if #field.options == 0 then
      return nil, "a list without options"
    end
  elseif kind == "boolean" then
    field.kind, field.value = "yes", schema.default == true
  elseif kind == "number" or kind == "integer" then
    field.kind, field.whole = "number", kind == "integer"
    field.value = type(schema.default) == "number" and tostring(schema.default) or nil
  else
    return nil, "a property of type " .. tostring(kind)
  end

  if field.options and #field.options > OPTIONS_MAX then
    return nil, "too many options"
  end
  return field
end

-- A key with its numbers padded, so they sort by their value
local function padded(key)
  return (key:gsub("%d+", function(n) return format("%012d", tonumber(n) or 0) end))
end

-- Keys in the order they are asked: the schema's own is lost in JSON's objects,
-- so by name (question_2 before question_10)
local function key_order(a, b)
  return padded(a) < padded(b)
end

-- What an elicitation asks, or nil and why it can't be shown
function M.parse(params)
  if params.mode ~= nil and params.mode ~= "form" then
    return nil, "typo only shows forms"
  end
  local schema = list_of(params.requestedSchema)
  local properties = list_of(schema.properties)

  local keys = {}
  for key, property in pairs(properties) do
    if type(key) ~= "string" or type(property) ~= "table" then
      return nil, "a form's properties are named schemas"
    end
    keys[#keys + 1] = key
  end
  if #keys > FIELDS_MAX then
    return nil, "too many questions"
  end
  table.sort(keys, key_order)

  local required = {}
  for _, key in ipairs(list_of(schema.required)) do
    required[tostring(key)] = true
  end

  local form = { message = some(params.message) or "", fields = {} }
  for _, key in ipairs(keys) do
    local field, why = field_of(key, properties[key])
    if not field then
      return nil, why
    end
    field.required = required[key]

    -- What a box starts with, until the user types
    if field.kind == "text" or field.kind == "number" then
      field.shown = field.value
    end
    form.fields[#form.fields + 1] = field
  end

  -- "Other": the text of an answer that isn't among a question's options
  for i, field in ipairs(form.fields) do
    local base = field.key:match("^(.*)_custom$")
    local before = form.fields[i - 1]
    if base and before and before.key == base and field.kind == "text" then
      field.other_of = before
    end
  end
  return form
end

-- A field's answer as the agent takes it, nil for none; false if what was typed
-- isn't one
local function answer_of(field)
  local value = field.value
  if field.kind == "many" then
    local chosen = {}
    for _, o in ipairs(field.options) do
      if value[o.value] then
        chosen[#chosen + 1] = o.value
      end
    end
    return #chosen > 0 and typo.json.array(chosen) or nil
  elseif field.kind == "yes" then
    return value
  elseif value == nil or value == "" then
    return nil
  elseif field.kind == "number" then
    local number = tonumber(value)
    if not number or (field.whole and number % 1 ~= 0) then
      return false
    end
    return number
  end
  return value
end

-- Whether the question an "Other" box is for, or the box itself, has an answer
local function answered(form, field)
  if answer_of(field) then
    return true
  end
  for _, other in ipairs(form.fields) do
    if other.other_of == field and answer_of(other) then
      return true
    end
  end
  return field.kind == "yes"
end

-- The answers by key, or nil and what is missing
function M.content(form)
  local content = {}
  for _, field in ipairs(form.fields) do
    local value = answer_of(field)
    if value == false and field.kind == "number" then
      return nil, (field.title or field.key) .. " takes a number"
    end
    if field.required and not answered(form, field) then
      return nil, (field.title or field.key) .. " needs an answer"
    end
    content[field.key] = value
  end
  return content
end

-- --- Drawing -------------------------------------------------------------------

-- An option as a line to click, its mark filled when it is chosen
local function option_row(id, mark, label, about, on_click)
  local texts = { ui.text(label, { color = "text" }) }
  if about then
    texts[2] = ui.text(about, { style = "small", color = "dim" })
  end
  local look = { id = id, gap = 8, padding = { x = 6, y = 4 }, radius = 4, on_click = on_click }

  -- The mark on the first line, whatever follows it
  local first = ui.row({ gap = 8, align_y = "center" }, { mark, texts[1] })
  if not about then
    look.gap = nil
    return ui.row(look, { first })
  end
  look.gap = 0
  return ui.column(look, { first, ui.column({ padding = { left = 22 } }, { texts[2] }) })
end

local function mark_of(chosen, round)
  if chosen then
    return ui.icon(round and "circle_dot" or "check", { color = "accent" })
  end
  return ui.icon(round and "circle" or "square", { color = "faint" })
end

local function field_nodes(view, form, field, k, submit, out)
  local id = format("form%d.%d", form.uid, k)
  if field.title and not field.other_of then
    out[#out + 1] = ui.text(field.title, { style = "bold" })
  end
  if field.about then
    out[#out + 1] = ui.text(field.about, { style = "small", color = "dim" })
  end

  if field.kind == "one" or field.kind == "many" then
    local rows = {}
    for i, o in ipairs(field.options) do
      local many = field.kind == "many"
      local chosen = many and field.value[o.value] or field.value == o.value
      rows[i] = option_row(id .. "." .. i, mark_of(chosen, not many), o.label, o.about,
        function()
          if many then
            field.value[o.value] = not chosen or nil
          else
            field.value = not chosen and o.value or nil
          end
          view:update()
        end)
    end
    out[#out + 1] = ui.column({ gap = 2 }, rows)
  elseif field.kind == "yes" then
    out[#out + 1] = option_row(id, mark_of(field.value), "Yes", nil, function()
      field.value = not field.value
      view:update()
    end)
  else
    out[#out + 1] = ui.textarea({
      id = id,
      placeholder = field.other_of and "Another answer, or a note" or "Answer",
      rows = 1,
      keep_text = true,
      value = field.shown,
      on_change = function(text) field.value, field.shown = text, nil end,
      on_submit = function(text)
        field.value = text
        submit()
      end,
    })
  end
end

-- The form's questions, then Submit and Skip. `answer(content)` sends the
-- answers, `answer(nil)` skips them
function M.node(view, form, answer)
  local submit = function()
    local content, missing = M.content(form)
    form.problem = missing
    if content then
      answer(content)
    end
    view:update()
  end

  local fields = {}
  for k, field in ipairs(form.fields) do
    field_nodes(view, form, field, k, submit, fields)
  end
  local out = {}
  if form.message ~= "" then
    out[1] = ui.text(form.message)
  end
  if #fields > 0 then
    out[#out + 1] = ui.scroll({ id = "form" .. form.uid, max_height = 300, gap = 6 }, fields)
  end
  if form.problem then
    out[#out + 1] = ui.text(form.problem, { style = "small", color = "error" })
  end

  out[#out + 1] = ui.row({ gap = 6, wrap = true }, {
    ui.button({
      id = format("form%d.submit", form.uid),
      label = "Submit",
      primary = true,
      key = "enter",
      decision = true,
      on_click = submit,
    }),
    ui.button({
      id = format("form%d.skip", form.uid),
      label = "Skip",
      key = "escape",
      decision = true,
      on_click = function() answer(nil) end,
    }),
  })
  return ui.column({ gap = 8 }, out)
end

return M
