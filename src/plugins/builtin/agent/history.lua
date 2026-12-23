-- The project's recent chats, as the agent lists them (session/list): Claude
-- Code's own files, shared with its terminal app, which cleans them up itself.
-- typo only lists and loads them. How many are listed, and how old, is the
-- user's (the `history_count` and `history_days` settings)

local format = string.format
local transcript = require("transcript")
local text_of, one_line, date = transcript.text_of, transcript.one_line, transcript.date

local M = {}

-- The most chats listed (typo lists up to 256 choices), and pages asked for
local CHATS_MAX = 250
local PAGES_MAX = 20

local DAY = 86400

-- A number setting, 0 for none
local function limit_of(key)
  local value = tonumber(typo.settings[key]) or 0
  return math.max(math.floor(value), 0)
end

-- Days from 1970-01-01 to a date
local function days_to(year, month, day)
  if month <= 2 then
    year = year - 1
  end
  local era = math.floor(year / 400)
  local of_era = year - era * 400
  local of_year = math.floor((153 * ((month + 9) % 12) + 2) / 5) + day - 1
  local leaps = math.floor(of_era / 4) - math.floor(of_era / 100)
  return era * 146097 + of_era * 365 + leaps + of_year - 719468
end

-- A time as agents write it ("2026-12-23T16:25:06.007Z", or with an offset),
-- as seconds since 1970; nil for anything else
function M.utc_seconds(text)
  local pattern = "^(%d%d%d%d)%-(%d%d)%-(%d%d)T(%d%d):(%d%d):(%d%d)(.*)$"
  local year, month, day, hour, min, sec, rest = text_of(text):match(pattern)
  if not year then
    return nil
  end
  local at = days_to(tonumber(year), tonumber(month), tonumber(day)) * DAY
    + tonumber(hour) * 3600 + tonumber(min) * 60 + tonumber(sec)

  local sign, hours, mins = rest:match("([+-])(%d%d):?(%d%d)$")
  if sign then
    local offset = tonumber(hours) * 3600 + tonumber(mins) * 60
    at = sign == "+" and at - offset or at + offset
  end
  return at
end

-- How long ago, in a word or two; the date past a week
function M.ago(at)
  local now = os.time()
  local secs = now - at
  if secs < 60 then
    return "just now"
  elseif secs < 3600 then
    return format("%d min ago", math.floor(secs / 60))
  elseif secs < DAY then
    return format("%d h ago", math.floor(secs / 3600))
  elseif secs < 7 * DAY then
    local days = math.floor(secs / DAY)
    return days == 1 and "1 day ago" or format("%d days ago", days)
  end
  local same_year = date("%Y", at) == date("%Y", now)
  return (date(same_year and "%b %d" or "%b %d, %Y", at):gsub(" 0", " "))
end

-- A folder's path as it is compared: one agents may write their own way
local function folder_key(path)
  return (path:gsub("\\", "/"):gsub("/+$", ""):lower())
end

-- Takes a page's chats of this project into `chats`
local function take_page(s, chats, sessions)
  for _, session in ipairs(transcript.list_of(sessions)) do
    local fields = type(session) == "table" and session or {}
    local id = fields.sessionId
    local here = type(fields.cwd) ~= "string" or folder_key(fields.cwd) == folder_key(s.root)
    if type(id) == "string" and id ~= "" and here and #chats < CHATS_MAX then
      local title = one_line(text_of(fields.title):match("^%s*(.*)$"))
      chats[#chats + 1] = {
        id = id,
        title = title ~= "" and title or "Untitled chat",
        at = transcript.time_of(M.utc_seconds(fields.updatedAt)),
      }
    end
  end
end

-- Asks the agent for the project's chats, a page at a time; the ones known show
-- meanwhile
function M.fetch(view)
  local s = view.state
  local conn = s.conn
  if not conn or not conn.initialized or not s.can_list or s.chats_loading then
    return
  end
  s.chats_loading, s.chats_problem = true, nil

  local chats, pages = {}, 0
  local next_page
  next_page = function(cursor)
    conn:request("session/list", { cwd = s.root, cursor = cursor }, function(result, err)
      if s.conn ~= conn then
        return
      end
      pages = pages + 1
      if result then
        take_page(s, chats, result.sessions)
        local more = type(result.nextCursor) == "string" and result.nextCursor or nil
        if more and #chats < CHATS_MAX and pages < PAGES_MAX then
          next_page(more)
          return
        end
      else
        s.chats_problem = type(err) == "table" and text_of(err.message) or "no answer"
      end

      table.sort(chats, function(a, b) return (a.at or 0) > (b.at or 0) end)
      s.chats, s.chats_loading = chats, false
      view:update()
    end)
  end
  next_page(nil)
end

-- The chats listed: the newest within the settings' limits, the one shown now
-- whatever its age
function M.listed(s)
  local count, days = limit_of("history_count"), limit_of("history_days")
  local oldest = days > 0 and os.time() - days * DAY or nil
  local out = {}
  for _, chat in ipairs(s.chats or {}) do
    local recent = not oldest or not chat.at or chat.at >= oldest
    local room = count == 0 or #out < count
    if chat.id == s.session_id or (recent and room) then
      out[#out + 1] = chat
    end
  end
  return out
end

function M.find(s, id)
  for _, chat in ipairs(s.chats or {}) do
    if chat.id == id then
      return chat
    end
  end
  return nil
end

-- What the list says in place of chats
local function empty_note(s, any)
  if s.chats_loading or (s.conn and not s.conn.initialized) then
    return "Asking the agent for the chats…"
  elseif s.chats_problem then
    return "The agent didn't list its chats: " .. one_line(s.chats_problem)
  elseif not s.conn then
    return "The agent isn't running"
  elseif not s.can_list then
    return "This agent doesn't list its chats"
  end
  return any and "No chat matches" or "No chats of this project yet"
end

-- The dropdown: a filter over the chats, the newest first, each with how long
-- ago it was used, the one shown now checked. `choose` hears the chat picked
function M.popup(view, choose)
  local s = view.state
  local choices = {}
  for _, chat in ipairs(M.listed(s)) do
    choices[#choices + 1] = {
      value = chat.id,
      label = chat.title,
      tooltip = chat.at and M.ago(chat.at) or "",
      checked = chat.id == s.session_id,
    }
  end

  local close = function()
    s.history_open = false
    view:update()
  end
  return ui.popup({ id = "chats", on_close = close, padding = 8, gap = 6 }, {
    ui.textarea({
      id = "chat_filter",
      placeholder = "Find a recent chat",
      rows = 1,
      focus = true,
      choices = choices,
      empty = empty_note(s, #choices > 0),
      on_submit = function(id)
        local chat = M.find(s, id)
        if chat then
          s.history_open = false
          choose(chat)
        end
        view:update()
      end,
    }),
  })
end

return M
