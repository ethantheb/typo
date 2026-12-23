-- What the conversation and the account have used: the context and the cost
-- (usage_update), and the plan's limits, which are the account's, so every pane
-- shares them. The limits come with the turns' usage (Claude's adapter names
-- the windows in its _meta) and, all of them, from the adapter's /usage
-- command, which it answers itself without a model call. That one is asked in
-- a session of its own that Claude doesn't save, so it is in no conversation
-- and no history. Only what an agent said is shown, with its age once old

local format = string.format
local transcript = require("transcript")
local text_of, one_line = transcript.text_of, transcript.one_line
local date, time_of = transcript.date, transcript.time_of

local M = {}

-- How long an answer to /usage does, and when a number's age is shown
local REFRESH_SECS = 5 * 60
local AGE_SECS = 5 * 60
-- The largest count of tokens and cost taken from an agent
local TOKENS_MAX = 1e12
local COST_MAX = 1e9
-- The windows kept, and the longest name of one
local LIMITS_MAX = 12
local LABEL_MAX = 60

-- The limits known, in the order shown: { label, percent, resets_at (seconds
-- since 1970), resets (as the agent wrote it), at (when it was said) }
local limits = {}

-- When /usage was last asked, and whether it isn't to be asked again (it took
-- tokens, so it isn't the local command it was taken for)
local asked_at, off = nil, false

-- The adapter's names of the windows
local WINDOWS = {
  five_hour = "5-hour limit",
  seven_day = "Weekly limit",
  seven_day_opus = "Weekly · Opus",
  seven_day_sonnet = "Weekly · Sonnet",
}

-- The order they show in: the 5-hour one, the week's, then the models'
local function rank(label)
  if label == WINDOWS.five_hour then
    return 1
  elseif label == WINDOWS.seven_day then
    return 2
  end
  return 3
end

-- Takes a window's number, the latest one said
local function set_limit(label, percent, resets_at, resets)
  if type(percent) ~= "number" or percent ~= percent or percent < 0 or percent > 1000 then
    return
  end
  label = one_line(label, LABEL_MAX)

  local limit
  for _, known in ipairs(limits) do
    if known.label == label then
      limit = known
    end
  end
  if not limit then
    if #limits >= LIMITS_MAX then
      return
    end
    limit = { label = label }
    limits[#limits + 1] = limit
    table.sort(limits, function(a, b)
      local x, y = rank(a.label), rank(b.label)
      if x ~= y then
        return x < y
      end
      return a.label < b.label
    end)
  end
  limit.percent, limit.resets_at, limit.resets = percent, time_of(resets_at), resets
  limit.at = os.time()
end

-- The windows a usage_update names (`_meta["_claude/rateLimit"]`): each used
-- so far as a fraction, and when it starts again
function M.on_rate_limit(meta)
  local rate = type(meta) == "table" and meta["_claude/rateLimit"]
  if type(rate) ~= "table" then
    return
  end

  local windows = type(rate.unifiedWindows) == "table" and rate.unifiedWindows or {}
  for name, window in pairs(windows) do
    local label = WINDOWS[name]
    if label and type(window) == "table" and type(window.utilization) == "number" then
      set_limit(label, window.utilization * 100, window.resetsAt, nil)
    end
  end

  -- An adapter that names only the window it is about
  local label = WINDOWS[rate.rateLimitType or ""]
  local whole = type(windows[rate.rateLimitType or ""]) == "table"
  if label and not whole and type(rate.utilization) == "number" then
    set_limit(label, rate.utilization * 100, rate.resetsAt, nil)
  end
end

local MONTHS = { Jan = 1, Feb = 2, Mar = 3, Apr = 4, May = 5, Jun = 6, Jul = 7, Aug = 8,
  Sep = 9, Oct = 10, Nov = 11, Dec = 12 }

-- A time as /usage writes it, in this computer's time zone ("Dec 23, 4:00 PM
-- EST"), as seconds since 1970; nil for one written another way
local function reset_time(text)
  local month, day, hour, min, half = text:match("^(%a%a%a)%a* (%d+), (%d+):?(%d*) ?([AP]M)")
  if not month or not MONTHS[month] then
    return nil
  end
  hour = tonumber(hour) % 12 + (half == "PM" and 12 or 0)
  local now = os.time()
  local at = os.date("*t", now)
  local when = os.time({
    year = at.year,
    month = MONTHS[month],
    day = tonumber(day),
    hour = hour,
    min = tonumber(min) or 0,
  })

  -- Written without its year: in January's first days is next year's
  if when and when < now - 180 * 86400 then
    when = os.time({ year = at.year + 1, month = MONTHS[month], day = tonumber(day),
      hour = hour, min = tonumber(min) or 0 })
  end
  return when
end

-- The limits in /usage's answer, a line each: "**Weekly · all models** —
-- **11%** · Resets Dec 25, 7:00 PM EST"
function M.on_report(text)
  for line in (text .. "\n"):gmatch("([^\n]*)\n") do
    local label, percent, rest = line:match("^%*%*(.-)%*%* — %*%*(%d+%.?%d*)%%%*%*(.*)$")
    if label and (label:match("limit$") or label:match("^Weekly")) then
      if label == "Weekly · all models" then
        label = WINDOWS.seven_day
      end
      local resets = rest:match("Resets (.+)$")
      set_limit(label, tonumber(percent), resets and reset_time(resets), resets)
    end
  end
end

-- --- /usage --------------------------------------------------------------------

-- Whether the agent has the command as a local one: Claude's adapter does, and
-- lists it among the session's commands
local function has_report(s)
  local name = s.agent_name or ""
  if off or not s.ready or not name:match("claude%-agent%-acp$") then
    return false
  end
  for _, command in ipairs(s.commands or {}) do
    if type(command) == "table" and command.name == "usage" then
      return true
    end
  end
  return false
end

-- Its options: nothing of it saved, and none of the user's settings, hooks or
-- tools started for it
local function hidden_session(s)
  local none = typo.json.array()
  local options = { persistSession = false, settingSources = none, tools = none }
  return { cwd = s.root, mcpServers = none, _meta = { claudeCode = { options = options } } }
end

-- Asks for them in the session `id`, which is closed after, or kept for the next
-- time with an agent that closes none
local function ask_report(view, conn, id)
  local s = view.state
  conn.hidden = { id = id, text = "" }
  local prompt = { { type = "text", text = "/usage" } }
  conn:request("session/prompt", { sessionId = id, prompt = prompt }, function(answer)
    local said = conn.hidden and conn.hidden.text or ""
    conn.hidden = nil
    if s.can_close then
      conn.usage_id = nil
      conn:request("session/close", { sessionId = id })
    else
      conn.usage_id = answer and id or nil
    end

    local usage = answer and type(answer.usage) == "table" and answer.usage
    if usage and (tonumber(usage.totalTokens) or 0) > 0 then
      off = true
    end
    if answer then
      M.on_report(said)
    end
    view:update()
  end)
end

-- Asks for the limits anew when the tooltip shows, at most every REFRESH_SECS.
-- The session's updates come to on_hidden
function M.refresh(view)
  local s = view.state
  local fresh = asked_at and os.time() - asked_at < REFRESH_SECS
  if fresh or not has_report(s) then
    return
  end
  asked_at = os.time()

  local conn = s.conn
  if conn.usage_id then
    ask_report(view, conn, conn.usage_id)
    return
  end
  conn:request("session/new", hidden_session(s), function(result)
    local id = result and result.sessionId
    if s.conn == conn and type(id) == "string" then
      ask_report(view, conn, id)
    end
  end)
end

-- An update of the session /usage was asked in
function M.on_hidden(conn, update)
  if update.sessionUpdate == "agent_message_chunk" then
    local more = transcript.block_text(update.content)
    if #conn.hidden.text + #more < 64 * 1024 then
      conn.hidden.text = conn.hidden.text .. more
    end
  end
end

-- --- The ring ------------------------------------------------------------------

-- A count of tokens as "840", "50.0k" or "1.2M"
local function tokens(count)
  if count < 1000 then
    return format("%d", count)
  elseif count < 100000 then
    return format("%.1fk", count / 1000)
  elseif count < 1000000 then
    return format("%dk", math.floor(count / 1000 + 0.5))
  end
  return format("%.1fM", count / 1000000)
end

-- The conversation's context: used and size, or nil while they aren't known
local function context(s)
  local usage = s.usage
  local size = usage and tonumber(usage.size)
  local used = usage and tonumber(usage.used)
  if not size or not used or size <= 0 or used < 0 then
    return nil
  end
  return math.min(used, TOKENS_MAX), math.min(size, TOKENS_MAX)
end

-- A color by how full: quiet, then a warning, then nearly out
local function fill_color(share)
  if share >= 0.9 then
    return "error"
  elseif share >= 0.7 then
    return "modified"
  end
  return "accent"
end

-- A time of day today, with the day for another ("Fri 7:00 PM"), the date past
-- a week
local function clock(at)
  local now = os.time()
  local time = date("%I:%M %p", at):gsub("^0", "")
  if date("%x", at) == date("%x", now) then
    return time
  elseif at - now < 6 * 86400 then
    return date("%a ", at) .. time
  end
  return date("%b %d, ", at):gsub(" 0", " ") .. time
end

local BAR_WIDTH = 260 -- the tooltip's rows, as wide as typo lays them out

-- A name at the left, what it is at the right, a bar of it and a line under it
local function meter(name, value, share, note)
  local row = {
    ui.text(name, { style = "small", color = "text" }),
    ui.spacer(),
    ui.text(value, { style = "small", color = "dim" }),
  }
  local children = { ui.row({ gap = 8, align_y = "center" }, row) }
  if share then
    local filled = math.max(math.min(share, 1) * BAR_WIDTH, share > 0 and 3 or 0)
    local look = { width = BAR_WIDTH, height = 4, radius = 2, background = "border" }
    local bar = {}
    if filled > 0 then
      bar[1] = ui.row({ width = filled, height = 4, radius = 2, background = fill_color(share) })
    end
    children[#children + 1] = ui.row(look, bar)
  end
  if note then
    children[#children + 1] = ui.text(note, { style = "small", color = "faint" })
  end
  return ui.column({ gap = 4 }, children)
end

-- A limit's row: how much of it is used and when it starts again. Past that
-- time the number is of a window gone, so none is shown
local function limit_row(limit)
  local now = os.time()
  if limit.resets_at and limit.resets_at <= now then
    return meter(limit.label, "", nil, "Started again at " .. clock(limit.resets_at)
      .. "; not known since")
  end

  local note
  if limit.resets_at then
    note = "Resets " .. clock(limit.resets_at)
  elseif limit.resets then
    note = "Resets " .. one_line(limit.resets, 40)
  end
  local age = now - limit.at
  if age >= AGE_SECS then
    local old = age < 3600 and format("%d min ago", math.floor(age / 60))
      or format("%d h ago", math.floor(age / 3600))
    note = (note and note .. " · " or "") .. "as of " .. old
  end
  local percent = format("%d%% used", math.floor(limit.percent + 0.5))
  return meter(limit.label, percent, limit.percent / 100, note)
end

-- The cost as the agent gave it: an estimate, in its currency
local function cost_text(s)
  local cost = s.usage and s.usage.cost
  local amount = type(cost) == "table" and tonumber(cost.amount)
  if not amount or amount < 0 or amount > COST_MAX then
    return nil
  end
  local currency = text_of(cost.currency)
  if currency == "" or currency == "USD" then
    return format("$%.2f", amount)
  end
  return format("%.2f %s", amount, one_line(currency, 8))
end

-- The ring in the box's row: the context used, its tooltip the rest. Nothing
-- before the agent is ready
function M.ring(view)
  local s = view.state
  local used, size = context(s)
  local cost = cost_text(s)
  if not s.ready and not used then
    return nil
  end

  local rows = {}
  local share = 0
  if used then
    share = used / size
    local count = format("%s of %s tokens", tokens(used), tokens(size))
    local percent = format("%d%%", math.floor(share * 100))
    rows[#rows + 1] = meter("Context", percent, share, count)
  end
  if cost then
    rows[#rows + 1] = meter("Cost of this conversation", cost .. " (estimate)")
  end
  if #rows == 0 and #limits == 0 then
    rows[1] = ui.text("Nothing is known of the usage yet", { style = "small" })
  end
  if #limits > 0 and #rows > 0 then
    rows[#rows + 1] = ui.divider()
  end
  for _, limit in ipairs(limits) do
    rows[#rows + 1] = limit_row(limit)
  end

  local look = { id = "ring", value = share, color = fill_color(share), gap = 10 }
  look.on_show = function() M.refresh(view) end
  return ui.ring(look, rows)
end

return M
