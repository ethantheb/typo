-- typo's Lua, run before a plugin's own (docs/plugins.md). The host has set
-- `typo` to its C functions (typo._call, typo._tree, ...); this wraps them as
-- typo.call, typo.on, typo.ui, typo.process, defines the `ui` node
-- constructors and `require`, and routes what the host dispatches.

local C = typo
local select, tostring, type, pairs, ipairs = select, tostring, type, pairs, ipairs
local concat = table.concat

-- The string functions the checks below use, kept before the plugin can
-- change the shared `string` table (which a string's methods are looked up in)
local gsub, find = string.gsub, string.find

local raw_load = load

-- The host's errors (the time limit, stopping) start with STOP; protected
-- calls and coroutines pass them on rather than catch them. A task's call of
-- typo's API is yielded with HOST first
local HOST, STOP = C._host_tag, C._stop_mark
C._host_tag, C._stop_mark = nil, nil

local raw_pcall, raw_xpcall, raw_error = pcall, xpcall, error
local raw_create, raw_resume, raw_yield = coroutine.create, coroutine.resume, coroutine.yield
local raw_status = coroutine.status

local function is_stop(err)
  return type(err) == "string" and find(err, STOP, 1, true) ~= nil
end

local function pass_stop(ok, ...)
  if not ok and is_stop((...)) then
    raw_error((...), 0)
  end
  return ok, ...
end

function pcall(f, ...)
  return pass_stop(raw_pcall(f, ...))
end

function xpcall(f, handler, ...)
  local function handle(err)
    if is_stop(err) then
      return err
    end
    return handler(err)
  end
  return pass_stop(raw_xpcall(f, handle, ...))
end

-- A call of typo's API made inside the plugin's own coroutine goes up to the
-- task (which yields it to the host), and the answer comes back down
local function pass_up(co, ok, ...)
  if ok and (...) == HOST and raw_status(co) == "suspended" then
    return pass_up(co, raw_resume(co, raw_yield(...)))
  end
  return pass_stop(ok, ...)
end

function coroutine.resume(co, ...)
  return pass_up(co, raw_resume(co, ...))
end

local function unwrap(ok, ...)
  if not ok then
    raw_error((...), 0)
  end
  return ...
end

function coroutine.wrap(f)
  local co = raw_create(f)
  return function(...)
    return unwrap(pass_up(co, raw_resume(co, ...)))
  end
end

-- A reader function's pieces, joined here: LuaJIT calls a reader inside the
-- parser's own protected call, which would catch the hook's error and leave
-- the hook switched off for good. Nil or "" ends the text; an error is
-- returned as load returns its own
local protected = pcall

local function read_chunk(reader)
  local parts = {}
  while true do
    local ok, piece = protected(reader)
    if not ok then
      return nil, piece
    end
    if piece == nil or piece == "" then
      return concat(parts)
    end
    if type(piece) ~= "string" and type(piece) ~= "number" then
      return nil, "reader function must return a string"
    end
    parts[#parts + 1] = piece
  end
end

-- Text only: bytecode could break out of the VM
function load(chunk, name, _, env)
  if type(chunk) == "function" then
    local text, err = read_chunk(chunk)
    if not text then
      return nil, err
    end
    chunk, name = text, name or "=(load)"
  end
  return raw_load(chunk, name, "t", env)
end
loadstring = load

-- os.date with only the formats C89 has: others reach the C library's
-- invalid parameter handler, which ends typo
local raw_date = os.date

function os.date(format, t)
  if format ~= nil then
    format = tostring(format)
    local body = gsub(format, "^!", "")
    local rest = gsub(body, "%%[aAbBcdHIjmMpSUwWxXyYZ%%]", "")
    if body ~= "*t" and find(rest, "%", 1, true) then
      error("os.date: unsupported format " .. format, 2)
    end
  end
  return raw_date(format, t)
end

-- Only "count": a full collection runs in C, where the time limit can't stop it
local raw_collect = collectgarbage

function collectgarbage(what)
  if what == "count" then
    return raw_collect("count")
  end
  return 0
end

-- The log
function print(...)
  local parts = {}
  for i = 1, select("#", ...) do
    parts[#parts + 1] = tostring((select(i, ...)))
  end
  C._log(concat(parts, "\t"), false)
end

typo.log = print

function typo.error(...)
  local parts = {}
  for i = 1, select("#", ...) do
    parts[#parts + 1] = tostring((select(i, ...)))
  end
  C._log(concat(parts, "\t"), true)
end

-- Modules: the plugin's own files only
local loaded = {}

function require(name)
  local done = loaded[name]
  if done ~= nil then
    return done
  end

  if type(name) ~= "string" then
    error("require takes a module's name", 2)
  end
  local path = gsub(name, "%.", "/") .. ".lua"
  local source = C._source(path)
  if not source then
    error("module '" .. name .. "' not found in the plugin", 2)
  end

  local chunk, err = load(source, "@" .. path)
  if not chunk then
    error(err, 2)
  end

  local result = chunk(name)
  if result == nil then
    result = true
  end
  loaded[name] = result
  return result
end

-- JSON; json.array marks a table to encode as an array even when empty
local ARRAY_MT = C._array_mt
C._array_mt = nil

typo.json = { encode = C._json_encode, decode = C._json_decode }

-- json.members(text, key...): what the object or array in a JSON text holds (or
-- the one the keys lead to), as it is written: a list of { name, json, text }
-- in its order, `json` a value's own text, `text` what a string says when that
-- is all plain (nil for anything else). nil when it can't be told for sure: no
-- object or array there, or one of the keys given twice
typo.json.members = C._json_members
C._json_members = nil

function typo.json.array(t)
  return setmetatable(t or {}, ARRAY_MT)
end

-- Settings: what the manifest declares, the user's [plugins.<name>] values
-- over the defaults. A value of the wrong type, or a key the manifest doesn't
-- declare, is a problem (shown in the settings window), the default used
local specs, user_settings = C._setting_specs, C._settings_user
C._setting_specs, C._settings_user = nil, nil

local TYPE_WORDS = {
  string = "a string",
  bool = "true or false",
  number = "a number",
  list = "a list of strings",
}

local function fits(spec, v)
  local t = spec.type
  if t == "string" then
    return type(v) == "string"
  elseif t == "bool" then
    return type(v) == "boolean"
  elseif t == "number" then
    return type(v) == "number"
  elseif t == "list" then
    if type(v) ~= "table" then
      return false
    end
    for k, item in pairs(v) do
      if type(k) ~= "number" or type(item) ~= "string" then
        return false
      end
    end
    return true
  end
  for _, option in ipairs(spec.options) do
    if option == v then
      return true
    end
  end
  return false
end

-- A list copied, so a plugin changing its settings can't change the defaults
local function copy_value(v)
  if type(v) ~= "table" then
    return v
  end
  local out = {}
  for i, item in ipairs(v) do
    out[i] = item
  end
  return out
end

local function merge_settings(user)
  if type(user) ~= "table" then
    user = {}
  end
  local out, problems, known = {}, {}, {}
  local prefix = "plugins." .. typo.name .. "."

  for _, spec in ipairs(specs) do
    known[spec.key] = true
    local v = user[spec.key]
    if v ~= nil and not fits(spec, v) then
      local want = TYPE_WORDS[spec.type] or ("one of: " .. concat(spec.options, ", "))
      problems[#problems + 1] = prefix .. spec.key .. " must be " .. want
      v = nil
    end
    if v == nil then
      v = spec.default
    end
    out[spec.key] = copy_value(v)
  end
  for key in pairs(user) do
    if not known[key] then
      problems[#problems + 1] = prefix .. tostring(key) .. " isn't a setting of " .. typo.name
    end
  end

  table.sort(problems)
  C._settings_problems(problems)
  for _, problem in ipairs(problems) do
    typo.error(problem)
  end
  return out
end

typo.settings = merge_settings(user_settings)

-- typo.diff_counts(old, new): the lines a diff node of two texts adds and
-- removes, or nothing for texts too long to compare
typo.diff_counts = C._diff_counts
C._diff_counts = nil

-- typo.words(text): the words of a text as a tree counts them, which has room
-- for 20,000
typo.words = C._words
C._words = nil

-- typo.marked(text): what a question (a column with `whole`) shows marked in a
-- text: how many characters as codes, and the columns of its longest run of
-- spaces when that is shown as a number (else 0)
typo.marked = C._marked
C._marked = nil

-- Calls of typo's API: typo.call waits for the answer (inside a callback),
-- typo.send doesn't
function typo.call(name, args)
  local ok, result = C._call(name, args or {})
  if not ok then
    error(result, 2)
  end
  return result
end

function typo.send(name, args)
  C._send(name, args or {})
end

-- Work for a new task of its own, once what runs now is done
local later = C._later
C._later = nil

-- fn runs as a task of its own once ms have passed (at most 64 timers wait
-- at once); the timer, whose :cancel() stops it if it hasn't run
local after, cancel = C._after, C._cancel
C._after, C._cancel = nil, nil
local Timer = {}
Timer.__index = Timer

function Timer:cancel()
  return cancel(self.id)
end

function typo.after(ms, fn)
  if type(ms) ~= "number" or type(fn) ~= "function" then
    error("typo.after takes a time in ms and a function", 2)
  end
  return setmetatable({ id = after(ms, fn) }, Timer)
end

-- Files, with the `fs` capability: an open file's text as it is in its
-- editor, else the disk's; a write goes through the open editor (one undo
-- step, then saved), else to the disk. The C functions are reached only
-- through typo.files, so edits staged for an open file are always applied
local file_text, file_edits, file_write = C._file_text, C._file_edits, C._file_write
C._file_text, C._file_edits, C._file_write = nil, nil, nil

if file_text then
  typo.files = {}

  -- A file's text; with opts.line (1-based) and opts.limit, only those lines
  function typo.files.read(path, opts)
    if type(path) ~= "string" then
      return nil, "files.read takes a path"
    end
    opts = type(opts) == "table" and opts or {}
    local line = tonumber(opts.line)
    local limit = tonumber(opts.limit)

    local ok, r = pcall(typo.call, "files.open", { path = path })
    if not ok then
      return nil, r
    end
    return file_text(r.token, line, limit)
  end

  function typo.files.write(path, text)
    if type(path) ~= "string" or type(text) ~= "string" then
      return nil, "files.write takes a path and text"
    end

    -- Edits made against the editor's text, again if it changed meanwhile
    for attempt = 1, 2 do
      local ok, r = pcall(typo.call, "files.open", { path = path, write = true })
      if not ok then
        return nil, r
      end
      if not r.open then
        return file_write(r.token, text)
      end

      local edits, err = file_edits(r.token, text)
      if not edits then
        return nil, err
      end
      local applied, why = pcall(typo.call, "files.apply", { edits = edits })
      if applied then
        return true
      end
      if attempt == 2 or not tostring(why):find("changed", 1, true) then
        return nil, why
      end
    end
  end
end

-- Events: "view_open", "view_close", "command" and what the app adds
local handlers = {}

function typo.on(event, fn)
  local list = handlers[event] or {}
  handlers[event] = list
  list[#list + 1] = fn
end

-- Commands the manifest lists, answered here
local commands = {}
typo.commands = {}

function typo.commands.register(id, fn)
  commands[id] = fn
end

-- Views: a kind registered with typo.ui.register_pane; each open pane of the
-- kind is a view with its own state, rendered again after view:update(). A
-- pane opened before its kind is registered (a restored one) waits for it
local kinds, views, dirty, waiting = {}, {}, {}, {}
local view_opened
typo._handlers = {}

local View = {}
View.__index = View

function View:update()
  dirty[self.id] = self
end

function View:set_title(title)
  self.title = title
  self:update()
end

-- A small table kept with the pane (session.json, at most 4 KB as JSON),
-- handed to the kind's open when the pane is restored. Sent without waiting:
-- a pane that has closed meanwhile keeps nothing
function View:set_state(state)
  typo.send("panes.set_state", { view = self.id, state = state or {} })
end

typo.ui = {}

function typo.ui.register_pane(kind, def)
  kinds[kind] = def
  for id, info in pairs(waiting) do
    if info.kind == kind then
      waiting[id] = nil
      later(function() view_opened(info) end)
    end
  end
end

-- Opens a pane of one of the plugin's kinds. Its view comes with the
-- kind's open (after this returns), so this returns nil for a new kind's pane
function typo.ui.open_pane(kind, opts)
  local args = { kind = kind }
  for k, v in pairs(opts or {}) do
    args[k] = v
  end
  local result = typo.call("panes.open_plugin", args)
  return views[result.view]
end

function typo.ui.views(kind)
  local out = {}
  for _, view in pairs(views) do
    if kind == nil or view.kind == kind then
      out[#out + 1] = view
    end
  end
  return out
end

-- Nodes: a table with its kind, its props and its children in order
ui = {}

local function node(kind, props, children)
  local n = {}
  for k, v in pairs(props or {}) do
    n[k] = v
  end
  n.kind = kind
  for i, child in ipairs(children or {}) do
    n[i] = child
  end
  return n
end

function ui.column(props, children) return node("column", props, children) end
function ui.row(props, children) return node("row", props, children) end
function ui.scroll(props, children) return node("scroll", props, children) end
function ui.button(props) return node("button", props) end
function ui.textarea(props) return node("textarea", props) end
function ui.spacer(props) return node("spacer", props) end
function ui.divider(props) return node("divider", props) end

function ui.text(text, props)
  local n = node("text", props)
  n.text = tostring(text)
  return n
end

-- Code in the editor's font, highlighted by `lang` ("python", "rs", ...)
function ui.code(text, props)
  local n = node("code", props)
  n.text = tostring(text)
  return n
end

-- Markdown, laid out by typo as text, headings, lists, quotes and code
function ui.markdown(text, props)
  local n = node("markdown", props)
  n.text = tostring(text)
  return n
end

-- A line diff of `old` and `new`, highlighted by `path`'s language
function ui.diff(props) return node("diff", props) end

-- A button showing the option chosen, which opens typo's menu of `options`
-- ({value, label, tooltip}); on_change(value) hears a choice
function ui.select(props) return node("select", props) end

-- One of typo's icons by name ("search", "terminal", ...)
function ui.icon(name, props)
  local n = node("icon", props)
  n.name = name
  return n
end

-- A circle filled as far as `value` (0 to 1). Its children show as its tooltip,
-- on_show() hears the tooltip come up
function ui.ring(props, children) return node("ring", props, children) end

-- Buttons shown in the pane's header rather than in its body
function ui.actions(children) return node("actions", nil, children) end

-- A panel over the pane, under its header; on_close() hears Esc or a press
-- outside it
function ui.popup(props, children) return node("popup", props, children) end

-- Processes, with the `process` capability
local processes = {}

local Process = {}
Process.__index = Process

function Process:write(text) return C._write(self.id, text) end
function Process:close_stdin() C._close_stdin(self.id) end
function Process:kill() C._kill(self.id) end

if C._spawn then
  typo.process = {}

  function typo.process.spawn(opts)
    local id, err = C._spawn(opts)
    if not id then
      return nil, err
    end
    local p = setmetatable({ id = id, opts = opts }, Process)
    processes[id] = p
    return p
  end
end

-- What the host dispatches, each call in a task of its own. A restored pane
-- comes with what it saved (info.saved), which its kind's open gets
view_opened = function(info)
  local def = kinds[info.kind]
  if not def then
    waiting[info.view] = info
    return
  end

  local view = setmetatable({ id = info.view, kind = info.kind, state = {} }, View)
  views[info.view] = view
  view:update()
  if def.open then
    def.open(view, info.saved)
  end
end

local function view_closed(info)
  waiting[info.view] = nil
  local view = views[info.view]
  if not view then
    return
  end

  views[info.view] = nil
  typo._handlers[info.view] = nil
  dirty[info.view] = nil
  local def = kinds[view.kind]
  if def and def.close then
    def.close(view)
  end
end

-- typo ctl's requests for a pane ("typo ctl plugin P <command> <arg>..."): a
-- kind's `control` table names its commands, each function(view, args,
-- request) or {doc = "...", run = function}. What run returns answers the
-- request (nil, why fails it, as does an error); a run that returns nothing
-- answers later with request:reply(value) or request:fail(why), before the
-- request's time is up. Without a command, the pane lists the ones it has
local Request = {}
Request.__index = Request

function Request:reply(value)
  if self.done then
    return
  end
  self.done = true
  local encoded = "null"
  if value ~= nil then
    local ok, text = pcall(typo.json.encode, value)
    if not ok then
      self.done = false
      return self:fail("the answer isn't JSON: " .. tostring(text))
    end
    encoded = text
  end
  typo.send("control.reply", { id = self.id, ok = true, json = encoded })
end

function Request:fail(why)
  if self.done then
    return
  end
  self.done = true
  typo.send("control.reply", { id = self.id, ok = false, message = tostring(why) })
end

local function control_commands(view)
  local def = kinds[view.kind]
  return def and def.control or {}
end

local function control_list(commands)
  local list = {}
  for name, cmd in pairs(commands) do
    local doc = type(cmd) == "table" and cmd.doc or ""
    list[#list + 1] = { name = name, doc = doc }
  end
  table.sort(list, function(x, y) return x.name < y.name end)
  return { commands = typo.json.array(list) }
end

local function control_request(r)
  local request = setmetatable({ id = r.id, caller = r.caller }, Request)
  local view = views[r.view]
  if not view then
    return request:fail("the pane isn't open")
  end

  local commands = control_commands(view)
  if r.command == nil or r.command == "" then
    return request:reply(control_list(commands))
  end
  local cmd = commands[r.command]
  local run = type(cmd) == "table" and cmd.run or cmd
  if type(run) ~= "function" then
    return request:fail(string.format("the pane has no command %q", r.command))
  end

  local ok, result, why = pcall(run, view, r.args or {}, request)
  if not ok then
    request:fail(result)
  elseif result ~= nil then
    request:reply(result)
  elseif why ~= nil then
    request:fail(why)
  end
end

function typo._dispatch(kind, a, b, c, d)
  if kind == "event" then
    if a == "view_open" then
      view_opened(b)
    elseif a == "control" then
      control_request(b)
    elseif a == "view_close" then
      view_closed(b)
    elseif a == "command" then
      local fn = commands[b.id]
      if fn then fn(b) end
    elseif a == "settings" then
      typo.settings = merge_settings(b)
      b = typo.settings
    end
    for _, fn in ipairs(handlers[a] or {}) do
      fn(b)
    end

  elseif kind == "ui" then
    local h = typo._handlers[a]
    local fn = h and h[b .. "\0" .. c]
    if fn then
      fn(d, views[a])
    end

  elseif kind == "line" then
    local p = processes[a]
    if p then
      -- A line past the spawn's line_max comes cut (d): its start only
      local fn = b == "stderr" and p.opts.on_stderr or p.opts.on_stdout
      if fn then fn(c, p, d) end
    end

  elseif kind == "exit" then
    local p = processes[a]
    processes[a] = nil
    if p and p.opts.on_exit then
      p.opts.on_exit(b, p)
    end
  end
end

-- A view's tree, rendered and handed over
local function render_view(id, view)
  local def = kinds[view.kind]
  local tree = def.render(view)
  C._tree(id, tree, view.title or def.title or "")
end

-- After each batch of messages: the views that asked to be rendered. One
-- that fails (in its render, or a tree typo can't take) is logged, and the
-- others are rendered all the same
function typo._render()
  local list = dirty
  dirty = {}
  for id, view in pairs(list) do
    if views[id] then
      local ok, err = protected(render_view, id, view)
      if not ok then
        typo.error("render: " .. tostring(err))
      end
    end
  end
end
