-- Runtime: config state, channel hooks, matching, cooldowns, send queue.
local util = require("util")
local config = require("config")
local rules = require("rules")
local N = require("names")
local helix = require("helix")
local roles_list = require("roles")

local E = {}

local MAX_QUEUE = 10
local FIRST_DELAY_MS = 50
local MIN_SEND_GAP_MS = 1100 -- Chatterino's limiter drops faster sends for non-mods
local WATCH_MS = 3000
local POLL_MS = 5000
local INVISIBLE = " \u{E0000}" -- Twitch dup-message bypass

E.cfg = config.defaults()
E.active = false
E.expires = nil -- unix seconds or nil
E.session_only = false
E.notice_channel = nil -- where to print async notices

local handles = {} -- name -> { channel=, conn= }
local user_cd = {} -- "chan|user" -> unix seconds of last reply
local rule_cd = {} -- "chan|ruleid" -> unix seconds
local queue = {}
local pump_armed = false
local last_send_ms = 0
local last_sent_text = {}
local dup_flip = {}
local warned_anon = false
local expiry_armed = false
local timer_offline = {} -- timer id -> unix s since which the stream looked offline
local OFFLINE_GRACE_S = 120
local SEEN_WINDOW_S = 7200 -- a mute target must have chatted within this time
local seen = {} -- "chan|login" -> unix seconds of last message
local seen_count = 0
local mods = {} -- "chan|login" -> true when seen with a moderator badge
local done_ids = {} -- redemption message ids already handled
local done_count = 0
local warned_mod = {}
local DEFAULT_BOTS = {
    nightbot = true, streamelements = true, streamlabs = true,
    moobot = true, fossabot = true, wizebot = true,
}
E.debug_redeem = false -- session-only: print what the plugin sees on redemptions

-- ---------- notices ----------
function E.notify(text, channel)
    local ch = channel or E.notice_channel
    if ch then
        local ok = pcall(function()
            if ch:is_valid() then
                ch:add_system_message("[auto-reply] " .. text)
            else
                error("invalid")
            end
        end)
        if ok then
            return
        end
    end
    c2.log(c2.LogLevel.Info, "auto-reply: " .. text)
end

-- ---------- state ----------
function E.save()
    -- Persist activity: forever / future expiry; session-only is not saved.
    local cfg = E.cfg
    if E.active and not E.session_only then
        cfg.active_until = E.expires or "forever"
    else
        cfg.active_until = nil
    end
    local ok, written = config.save(cfg)
    if ok then
        E.last_text = written
        E.live_snap = E.snapshot_live(cfg)
    end
    if not ok and not E.warned_save then
        E.warned_save = true
        E.notify("не удалось записать data/config.json: настройки не сохранятся после перезапуска. "
            .. "Если папка data подключена ссылкой на внешнюю папку, проверьте, что она доступна (см. /autoreply help folder).")
    elseif ok then
        E.warned_save = false
    end
    return ok
end

function E.is_active()
    if not E.active then
        return false
    end
    if E.expires and util.now_s() >= E.expires then
        E.deactivate("время вышло, авто-ответ выключен.")
        return false
    end
    return true
end

function E.activate(duration_s, forever)
    E.active = true
    E.session_only = false
    E.expires = nil
    if forever then
        -- on across restarts
    elseif duration_s then
        E.expires = util.now_s() + duration_s
    else
        E.session_only = true
    end
    E.save()
    E.arm_expiry()
    E.sync_hooks()
end

function E.deactivate(reason)
    local was = E.active
    E.active = false
    E.expires = nil
    E.session_only = false
    queue = {}
    E.save()
    if was and reason then
        E.notify(reason)
    end
end

-- Timer that turns auto-reply off when the period ends, even if chat is quiet.
function E.arm_expiry()
    if expiry_armed then
        return
    end
    expiry_armed = true
    local function tick()
        expiry_armed = false
        if E.active and E.expires then
            E.is_active() -- deactivates itself when expired
            if E.active then
                E.arm_expiry()
            end
        end
    end
    c2.later(tick, 10000)
end

-- ---------- config (re)load ----------
function E.load()
    helix.load()
    local cfg, warn, raw = config.load()
    E.cfg = cfg
    E.last_text = raw
    E.bad_text = nil
    E.live_snap = E.snapshot_live(cfg)
    E.active, E.expires, E.session_only = false, nil, false
    local au = cfg.active_until
    if au == "forever" then
        E.active = true
    elseif type(au) == "number" and au > util.now_s() then
        E.active, E.expires = true, au
    end
    if warn then
        E.notify(warn)
    end
    if E.active then
        E.arm_expiry()
    end
    E.sync_hooks()
end

-- ---------- rules ----------
-- Validates reply text shared by rules and timers. Returns ok, err.
function E.check_reply(reply)
    if type(reply) ~= "string" or not reply:match("%S") then
        return false, "нужен текст ответа"
    end
    if #reply > 500 then
        return false, "ответ длиннее 500 символов"
    end
    local first = reply:sub(1, 1)
    if first == "/" or first == "." then
        return false, "ответ не должен начинаться с «/» или «.» (это выполнилось бы как команда)"
    end
    return true
end

-- ---------- sender restrictions ----------
-- spec: {mods = true|false|nil, users = {...}} (see util.parse_skip); nil clears nothing.
local function apply_skip(item, spec)
    if not spec then
        return
    end
    item.skip_mods = spec.mods
    item.skip_users = (spec.users and #spec.users > 0) and spec.users or nil
end

-- Replaces the whole restriction of a rule/timer. spec = nil resets it (mods follow global).
function E.set_skip(item, spec)
    item.skip_mods = nil
    item.skip_users = nil
    apply_skip(item, spec)
    E.save()
end

-- v: true (mods never trigger), false (mods may trigger), nil (follow the global setting).
function E.set_skip_mods(item, v)
    item.skip_mods = v
    E.save()
end

-- Returns true when the user was added (false: already listed).
function E.add_skip_user(item, login)
    item.skip_users = item.skip_users or {}
    if util.contains(item.skip_users, login) then
        return false
    end
    item.skip_users[#item.skip_users + 1] = login
    E.save()
    return true
end

-- Returns true when the user was removed (false: not listed).
function E.remove_skip_user(item, login)
    local i = item.skip_users and util.contains(item.skip_users, login)
    if not i then
        return false
    end
    table.remove(item.skip_users, i)
    if #item.skip_users == 0 then
        item.skip_users = nil
    end
    E.save()
    return true
end

-- Effective "moderators don't trigger this": per item setting, else the global one.
function E.skips_mods(item)
    if item.skip_mods ~= nil then
        return item.skip_mods == true
    end
    return E.cfg.skip_mods == true
end

-- True when `sender` must not trigger `item`. is_mod: memoized function () -> boolean,
-- only called when the item actually restricts moderators.
function E.is_skipped(item, sender, is_mod)
    if item.skip_users and util.contains(item.skip_users, sender) then
        return true
    end
    return E.skips_mods(item) and is_mod() or false
end

-- conditions: list of {type=, match=}; ALL must match for the rule to fire.
-- reply_mode: nil/"mention" = plain message, "thread" = Twitch reply to the sender's message.
function E.add_rule(conditions, reply, channels, name, skip, reply_mode)
    if type(conditions) ~= "table" or #conditions == 0 then
        return nil, "в правиле должно быть хотя бы одно условие"
    end
    for _, c in ipairs(conditions) do
        local ok, err = rules.validate(c.type, c.match)
        if not ok then
            return nil, c.type .. ": " .. err
        end
    end
    local sok, serr = rules.validate_set(conditions)
    if not sok then
        return nil, serr
    end
    local rok, rerr = E.check_reply(reply)
    if not rok then
        return nil, rerr
    end
    if name ~= nil then
        local nok, nerr = N.check(E.cfg.rules, name, "rules")
        if not nok then
            return nil, nerr
        end
    end
    local cfg = E.cfg
    local id = cfg.next_rule_id
    cfg.next_rule_id = id + 1
    local rule = {
        id = id, name = name, conditions = conditions, reply = reply,
        enabled = true, channels = channels or {},
        reply_mode = reply_mode == "thread" and "thread" or nil,
    }
    apply_skip(rule, skip)
    cfg.rules[#cfg.rules + 1] = rule
    E.save()
    return id
end

function E.set_reply_mode(rule, mode)
    rule.reply_mode = mode == "thread" and "thread" or nil
    E.save()
end

-- chans: list of channel logins; {} = all channels.
function E.set_rule_channels(rule, chans)
    rule.channels = chans or {}
    E.save()
end

-- key: "rules" | "timers" | "redeems"; new = nil clears the name. Returns ok, err.
function E.rename(key, item, new)
    if new ~= nil then
        local ok, err = N.check(E.cfg[key], new, key, item)
        if not ok then
            return false, err
        end
    end
    item.name = new
    E.save()
    return true
end

function E.find_rule(id)
    for i, r in ipairs(E.cfg.rules) do
        if r.id == id then
            return r, i
        end
    end
end

-- ---------- time counters ----------
function E.find_timer(id)
    for i, t in ipairs(E.cfg.timers) do
        if t.id == id then
            return t, i
        end
    end
end

-- Cached stream status of a timer's channel, or nil when unknown.
local function stream_status(t)
    local h = handles[t.channel]
    if not h then
        return nil
    end
    local ok, st = pcall(function()
        if not h.channel:is_valid() then
            return nil
        end
        return h.channel:get_stream_status()
    end)
    if ok and type(st) == "table" then
        return st
    end
    return nil
end

local function start_counting(t, offset_s)
    t.enabled = true
    t.started_at = util.now_s() - (offset_s or 0)
    timer_offline[t.id] = nil
    local st = stream_status(t)
    t.game_id = (st and st.live and st.game_id ~= "" and st.game_id) or nil
end

-- conditions: list of {type=, match=}, ALL must match (same model as rules).
function E.add_timer(conditions, channel, reply, format, name, skip)
    if type(conditions) ~= "table" or #conditions == 0 then
        return nil, "нужно хотя бы одно условие (слово-триггер)"
    end
    for _, c in ipairs(conditions) do
        local ok, err = rules.validate(c.type, c.match)
        if not ok then
            return nil, c.type .. ": " .. err
        end
    end
    local sok, serr = rules.validate_set(conditions)
    if not sok then
        return nil, serr
    end
    local rok, rerr = E.check_reply(reply)
    if not rok then
        return nil, rerr
    end
    if not reply:find("{time}", 1, true) then
        return nil, "в ответе должен быть {time}"
    end
    if name ~= nil then
        local nok, nerr = N.check(E.cfg.timers, name, "timers")
        if not nok then
            return nil, nerr
        end
    end
    local cfg = E.cfg
    local t = {
        id = cfg.next_timer_id, name = name, conditions = conditions, channel = channel,
        reply = reply, format = format or "smart", on_category = "reset",
    }
    apply_skip(t, skip)
    cfg.next_timer_id = t.id + 1
    start_counting(t)
    cfg.timers[#cfg.timers + 1] = t
    E.save()
    return t.id
end

function E.set_timer_enabled(t, on, offset_s)
    if on then
        start_counting(t, offset_s)
    else
        t.enabled = false
        t.started_at = nil
        t.game_id = nil
        timer_offline[t.id] = nil
    end
    E.save()
end

function E.reset_timer(t, offset_s)
    start_counting(t, offset_s)
    E.save()
end

function E.timer_elapsed(t)
    if not t.started_at then
        return nil
    end
    return math.max(0, util.now_s() - t.started_at)
end

-- Guards, called from the poll tick: stop on offline, react to category change.
function E.check_timers()
    local now = util.now_s()
    local dirty = false
    for _, t in ipairs(E.cfg.timers) do
        local st = (t.enabled and t.started_at) and stream_status(t) or nil
        if st then
            if st.live then
                timer_offline[t.id] = nil
                local gid = st.game_id or ""
                if gid ~= "" then
                    if not t.game_id or t.game_id == "" then
                        t.game_id = gid
                        dirty = true
                    elseif gid ~= t.game_id and t.on_category ~= "off" then
                        local game = (st.game_name and st.game_name ~= "") and st.game_name or gid
                        if t.on_category == "stop" then
                            E.set_timer_enabled(t, false)
                            E.notify(string.format("счётчик %s (%s) остановлен: категория сменилась на %s.",
                                N.label(t), rules.describe(t), game), nil)
                        else
                            t.started_at = now
                            t.game_id = gid
                            dirty = true
                            E.notify(string.format("счётчик %s (%s) перезапущен: категория сменилась на %s.",
                                N.label(t), rules.describe(t), game), nil)
                        end
                    end
                end
            else
                local since = timer_offline[t.id] or now
                timer_offline[t.id] = since
                if now - since >= OFFLINE_GRACE_S then
                    E.set_timer_enabled(t, false)
                    E.notify(string.format("счётчик %s (%s) остановлен: стрим ушёл в офлайн.", N.label(t), rules.describe(t)))
                end
            end
        end
    end
    if dirty then
        E.save()
    end
end

-- ---------- channel hooks ----------
function E.sync_hooks()
    local wanted = {}
    for _, name in ipairs(E.cfg.channels) do
        wanted[name] = true
    end
    for name, h in pairs(handles) do
        if not wanted[name] then
            pcall(function() h.conn:disconnect() end)
            if h.conn_replaced then
                pcall(function() h.conn_replaced:disconnect() end)
            end
            handles[name] = nil
        end
    end
    for name in pairs(wanted) do
        local h = handles[name]
        local healthy = false
        if h then
            local ok, res = pcall(function()
                return h.channel:is_valid() and h.conn:is_connected()
            end)
            healthy = ok and res
            if not healthy then
                pcall(function() h.conn:disconnect() end)
                if h.conn_replaced then
                    pcall(function() h.conn_replaced:disconnect() end)
                end
                handles[name] = nil
            end
        end
        if not healthy then
            local ch = c2.Channel.by_name(name)
            if ch and ch:is_valid() then
                local conn = ch:on_message_appended(function(msg)
                    E.on_message(name, ch, msg)
                end)
                -- Chatterino first shows a reward redemption without the "Redeemed <title>" row and swaps in the
                -- full message once Twitch has sent the reward details: that swap is a replacement, not an append.
                -- Older builds have no such event; the engine then polls for the replaced message instead.
                local okr, conn_replaced = pcall(function()
                    return ch:on_message_replaced(function(_, old, new)
                        E.on_message_replaced(name, ch, old, new)
                    end)
                end)
                handles[name] = { channel = ch, conn = conn, conn_replaced = okr and conn_replaced or nil }
            end
        end
    end
end

function E.hooked(name)
    return handles[name] ~= nil
end

-- Re-hook channels that were opened/closed after startup.
function E.start_poll()
    local function tick()
        E.sync_hooks()
        pcall(E.check_timers)
        pcall(helix.sync_eventsub)
        pcall(roles_list.sync, E.cfg, E.save, E.roles_needed)
        c2.later(tick, POLL_MS)
    end
    c2.later(tick, POLL_MS)
    local function watch()
        pcall(E.watch_config)
        c2.later(watch, WATCH_MS)
    end
    c2.later(watch, WATCH_MS)
end

-- ---------- live reload of config.json (web UI edits) ----------
function E.snapshot_live(cfg)
    local snap = {}
    for _, t in ipairs(cfg.timers or {}) do
        if type(t) == "table" and type(t.id) == "number" then
            snap[t.id] = { enabled = t.enabled == true, started_at = t.started_at, game_id = t.game_id }
        end
    end
    return snap
end

local function same_live(a, b)
    return a and b and a.enabled == b.enabled and a.started_at == b.started_at and a.game_id == b.game_id
end

-- Adopt a freshly read config. Rules, channels, settings and timer definitions come from the
-- file. Live state stays with the plugin: on/off, and a timer's enabled/started_at/game_id
-- unless the file changed them since we last read/wrote it (web start/stop).
function E.apply_external(newcfg)
    local old = E.cfg
    local old_t = {}
    for _, t in ipairs(old.timers) do
        old_t[t.id] = t
    end
    local prev = E.live_snap or {}
    for _, t in ipairs(newcfg.timers) do
        local o = old_t[t.id]
        if o and same_live(prev[t.id], { enabled = t.enabled == true, started_at = t.started_at, game_id = t.game_id }) then
            t.enabled, t.started_at, t.game_id = o.enabled, o.started_at, o.game_id
        end
    end
    newcfg.next_rule_id = math.max(newcfg.next_rule_id or 1, old.next_rule_id or 1)
    newcfg.next_timer_id = math.max(newcfg.next_timer_id or 1, old.next_timer_id or 1)
    newcfg.next_redeem_id = math.max(newcfg.next_redeem_id or 1, old.next_redeem_id or 1)
    newcfg.active_until = old.active_until
    newcfg.roles_cache = old.roles_cache -- plugin-owned, never written by the web UI
    E.cfg = newcfg
    E.live_snap = E.snapshot_live(newcfg)
    local wanted = {}
    for _, name in ipairs(newcfg.channels) do
        wanted[name] = true
    end
    local kept = {}
    for _, item in ipairs(queue) do
        if wanted[item.channel] then
            kept[#kept + 1] = item
        end
    end
    queue = kept
    E.sync_hooks()
end

local function deep_eq(a, b, skip)
    if type(a) ~= type(b) then
        return false
    end
    if type(a) ~= "table" then
        return a == b
    end
    for k, v in pairs(a) do
        if not (skip and skip[k]) and not deep_eq(v, b[k], skip) then
            return false
        end
    end
    for k in pairs(b) do
        if not (skip and skip[k]) and a[k] == nil then
            return false
        end
    end
    return true
end

local LIVE_FIELDS = { enabled = true, started_at = true, game_id = true }
local SETTING_KEYS = {
    "channels", "ignore_users", "protect_users", "unprotect_users", "per_user_cooldown", "per_rule_cooldown",
    "global_min_gap", "only_when_live", "skip_mods", "mute_lurkers", "backfire", "helix_enabled",
}

-- Short Russian summary of what differs between two configs ("" when nothing visible).
function E.diff_summary(old, new)
    local parts = {}
    local function compare(kind_add, kind_rm, list_old, list_new, ignore_live)
        local by_old, by_new = {}, {}
        for _, it in ipairs(list_old) do by_old[it.id] = it end
        for _, it in ipairs(list_new) do by_new[it.id] = it end
        local added, removed, changed, started, stopped = {}, {}, {}, {}, {}
        for _, it in ipairs(list_new) do
            local o = by_old[it.id]
            if not o then
                added[#added + 1] = N.label(it)
            else
                if ignore_live then
                    local was, now = o.enabled and o.started_at, it.enabled and it.started_at
                    if now and not was then started[#started + 1] = N.label(it) end
                    if was and not now then stopped[#stopped + 1] = N.label(it) end
                end
                if not deep_eq(o, it, ignore_live and LIVE_FIELDS or nil) then
                    changed[#changed + 1] = N.label(it)
                end
            end
        end
        for _, it in ipairs(list_old) do
            if not by_new[it.id] then removed[#removed + 1] = N.label(it) end
        end
        local function put(prefix, list)
            if #list > 0 then parts[#parts + 1] = prefix .. " " .. table.concat(list, ", ") end
        end
        put(kind_add .. " добавлен(о):", added)
        put(kind_rm .. " удалён(о):", removed)
        put(kind_add .. " изменён(о):", changed)
        put(kind_add .. " запущен:", started)
        put(kind_add .. " остановлен:", stopped)
    end
    compare("правило", "правило", old.rules, new.rules, false)
    compare("счётчик", "счётчик", old.timers, new.timers, true)
    compare("награда", "награда", old.redeems, new.redeems, false)
    local ch = {}
    for _, k in ipairs(SETTING_KEYS) do
        if not deep_eq(old[k], new[k]) then ch[#ch + 1] = k end
    end
    if #ch > 0 then parts[#parts + 1] = "настройки: " .. table.concat(ch, ", ") end
    return table.concat(parts, "; ")
end

-- One-line state for notices: on/off, counts, channels.
function E.status_line()
    local cfg = E.cfg
    local state
    if not E.active then
        state = "ВЫКЛ"
    elseif E.expires then
        state = "ВКЛ, осталось " .. util.format_duration(E.expires - util.now_s())
    elseif E.session_only then
        state = "ВКЛ до закрытия приложения"
    else
        state = "ВКЛ (навсегда)"
    end
    local usable, running = 0, 0
    for _, r in ipairs(cfg.rules) do
        if rules.is_usable(r) then usable = usable + 1 end
    end
    for _, t in ipairs(cfg.timers) do
        if t.enabled and t.started_at then running = running + 1 end
    end
    local chans = #cfg.channels > 0 and table.concat(cfg.channels, ", ") or "нет"
    return string.format("авто-ответ: %s | правил %d (активных %d) | счётчиков %d (работает %d) | каналы: %s | плагин v%s",
        state, #cfg.rules, usable, #cfg.timers, running, chans, util.VERSION)
end

-- Where to print a notice when no command has been used yet: the first open watched channel.
function E.fallback_channel()
    if E.notice_channel then
        local ok, valid = pcall(function() return E.notice_channel:is_valid() end)
        if ok and valid then
            return E.notice_channel
        end
    end
    for _, name in ipairs(E.cfg.channels) do
        local h = handles[name]
        if h then
            local ok, valid = pcall(function() return h.channel:is_valid() end)
            if ok and valid then
                return h.channel
            end
        end
    end
    return nil
end

local RESTART_HINT_EVERY_S = 300

-- Files on disk were replaced by the web UI but this process still runs the old code.
function E.check_code_update()
    local marker = config.read_update_marker()
    if not marker or marker == util.VERSION then
        return false
    end
    local now = util.now_s()
    if E.restart_hint_at and now - E.restart_hint_at < RESTART_HINT_EVERY_S then
        return false
    end
    E.restart_hint_at = now
    E.notify(string.format("код плагина обновлён до %s, но работает версия %s. Выключите и снова включите плагин "
        .. "(Настройки, Плагины) или перезапустите Leafyrino.", marker, util.VERSION), E.fallback_channel())
    return true
end

-- Called every few seconds: picks up edits made outside the plugin.
function E.watch_config()
    pcall(E.check_code_update)
    pcall(helix.reload_if_changed)
    local raw = config.read_raw()
    if raw == nil or raw == E.last_text then
        return false
    end
    if raw == E.bad_text then
        return false -- already reported, wait for the next write
    end
    local cfg, err = config.parse(raw, true)
    if not cfg then
        E.bad_text = raw
        E.notify(err, E.fallback_channel())
        return false
    end
    E.bad_text = nil
    E.last_text = raw
    local old = E.cfg
    E.apply_external(cfg)
    local summary = E.diff_summary(old, E.cfg)
    if summary ~= "" then
        local ch = E.fallback_channel()
        E.notify("конфиг обновлён из файла: " .. summary, ch)
        E.notify(E.status_line(), ch)
    end
    return true
end

-- ---------- sending ----------
local function schedule_pump(delay_ms)
    if pump_armed then
        return
    end
    pump_armed = true
    c2.later(function()
        pump_armed = false
        E.pump()
    end, math.max(1, math.floor(delay_ms)))
end

function E.pump()
    if #queue == 0 then
        return
    end
    if not E.is_active() then
        queue = {}
        return
    end
    local gap_ms = math.max(E.cfg.global_min_gap * 1000, MIN_SEND_GAP_MS)
    local wait = last_send_ms + gap_ms - util.now_ms()
    if wait > 0 then
        schedule_pump(wait)
        return
    end
    local item = table.remove(queue, 1)
    local ch = c2.Channel.by_name(item.channel)
    if ch and ch:is_valid() then
        local text = item.text
        if item.command then
            -- moderation command built internally from a validated login: executed as a command
            ch:send_message(text, true)
        else
            if last_sent_text[item.channel] == text then
                dup_flip[item.channel] = not dup_flip[item.channel]
            else
                dup_flip[item.channel] = false
            end
            last_sent_text[item.channel] = text
            if dup_flip[item.channel] then
                text = text .. INVISIBLE
            end
            if item.thread then
                -- Twitch reply to the sender's latest message (Chatterino's /reply <login> <text>);
                -- login and text were validated in enqueue()
                ch:send_message("/reply " .. item.thread .. " " .. text, true)
            else
                ch:send_message(text, false) -- false: never run as a command
            end
        end
        last_send_ms = util.now_ms()
    end
    if #queue > 0 then
        schedule_pump(gap_ms)
    end
end

-- {user} in the reply becomes the sender's name.
local function render(reply, msg, time_text)
    local name = msg.display_name
    if not name or name == "" then
        name = msg.login_name
    end
    local out = reply:gsub("{user}", function() return name end)
    if time_text then
        out = out:gsub("{time}", function() return time_text end)
    end
    return out:sub(1, 500)
end

E.render = render -- also used by /autoreply test

local function enqueue(channel, text, command, thread)
    if thread then
        -- text goes through the command parser in thread mode: never let it start a command
        local first = text:sub(1, 1)
        if first == "/" or first == "." or not tostring(thread):match("^[%w_]+$") then
            thread = nil
        end
    end
    if #queue >= MAX_QUEUE then
        local dropped = table.remove(queue, 1)
        if E.debug_redeem and dropped and dropped.command then
            E.notify("redeem debug: send queue is full, the oldest message was dropped: " .. tostring(dropped.text))
        end
    end
    queue[#queue + 1] = { channel = channel, text = text, command = command, thread = thread }
    schedule_pump(FIRST_DELAY_MS)
end

-- ---------- channel-point rewards -> /timeout, /untimeout ----------
function E.add_redeem(channel, action, title, seconds, name)
    if action ~= "timeout" and action ~= "untimeout" then
        return nil, "действие должно быть timeout или untimeout"
    end
    if type(title) ~= "string" or not title:match("%S") then
        return nil, "нужно название награды"
    end
    if action == "timeout" and (type(seconds) ~= "number" or seconds < 1 or seconds > 1209600) then
        return nil, "время мута должно быть от 1s до 14d"
    end
    local lt = rules.lower(title)
    for _, r in ipairs(E.cfg.redeems) do
        if r.channel == channel and rules.lower(r.title) == lt then
            return nil, "для этой награды уже есть правило #" .. r.id
        end
    end
    if name ~= nil then
        local nok, nerr = N.check(E.cfg.redeems, name, "redeems")
        if not nok then
            return nil, nerr
        end
    end
    local cfg = E.cfg
    local r = {
        id = cfg.next_redeem_id, name = name, channel = channel, title = title, action = action,
        seconds = action == "timeout" and seconds or nil, enabled = true,
    }
    cfg.next_redeem_id = r.id + 1
    cfg.redeems[#cfg.redeems + 1] = r
    E.save()
    return r.id
end

function E.find_redeem(id)
    for i, r in ipairs(E.cfg.redeems) do
        if r.id == id then
            return r, i
        end
    end
end

local function has_redeems(chan_name)
    for _, r in ipairs(E.cfg.redeems) do
        if r.channel == chan_name then
            return true
        end
    end
    return false
end

-- Does anything in this channel use the moderator/VIP list? A redeem rule (mute protection) or an
-- enabled rule/timer that skips moderators. Only such channels are fetched from IVR.
function E.roles_needed(chan_name)
    for _, r in ipairs(E.cfg.redeems) do
        if r.channel == chan_name and r.enabled ~= false then
            return true
        end
    end
    for _, t in ipairs(E.cfg.timers) do
        if t.channel == chan_name and t.enabled and E.skips_mods(t) then
            return true
        end
    end
    for _, r in ipairs(E.cfg.rules) do
        if r.enabled ~= false and rules.applies_to_channel(r, chan_name) and E.skips_mods(r) then
            return true
        end
    end
    return false
end

-- Remembers who chatted recently and who wears a moderator badge.
local function note_user(chan_name, msg, login)
    if login == "" or not has_redeems(chan_name) then
        return
    end
    local now = util.now_s()
    if seen_count > 3000 then
        seen_count = 0
        for k, t in pairs(seen) do
            if now - t > SEEN_WINDOW_S then
                seen[k] = nil
            else
                seen_count = seen_count + 1
            end
        end
    end
    local key = chan_name .. "|" .. login
    if not seen[key] then
        seen_count = seen_count + 1
    end
    seen[key] = now
    if not mods[key] and rules.has_mod_badge(msg) then
        mods[key] = true
    end
end

-- redeem debug line (only while `redeem debug on`): why a redemption stopped or what was decided.
local function rdebug(ch, fmt, ...)
    if E.debug_redeem then
        E.notify("redeem debug: " .. string.format(fmt, ...), ch)
    end
end

-- Why `login` cannot be muted by a reward, or nil when they can.
local function protection_reason(chan_name, login, me)
    if login == chan_name then
        return "channel owner" -- the channel owner cannot be muted
    end
    if login == me then
        return "your own account" -- never ourselves
    end
    if util.contains(E.cfg.unprotect_users, login) ~= nil then
        return nil -- an explicit exception wins over badges, protect_users, bots and ignore_users
    end
    if util.contains(E.cfg.protect_users, login) ~= nil then
        return "listed in protect_users"
    end
    if util.contains(E.cfg.ignore_users, login) ~= nil then
        return "listed in ignore_users"
    end
    if DEFAULT_BOTS[login] == true then
        return "known bot"
    end
    if mods[chan_name .. "|" .. login] == true then
        return "moderator badge seen in chat"
    end
    local role = roles_list.role(E.cfg, chan_name, login)
    if role == "mod" then
        return "moderator (channel list)"
    elseif role == "vip" then
        return "VIP (channel list)"
    end
    return nil
end

local function is_protected(chan_name, login, me)
    return protection_reason(chan_name, login, me) ~= nil
end

local function debug_dump(ch, msg, flags, title)
    local parts = {}
    pcall(function()
        for _, el in ipairs(msg:elements()) do
            local w = ""
            if type(el.words) == "table" then w = " words=" .. table.concat(el.words, " ") end
            parts[#parts + 1] = string.format("%s(flags=%s%s%s)", tostring(el.type), tostring(el.flags),
                (type(el.tooltip) == "string" and el.tooltip ~= "") and (" tip=" .. el.tooltip) or "", w)
        end
    end)
    E.notify(string.format("redeem debug: flags=%s text=[%s] title=[%s] id=%s", tostring(flags),
        tostring(msg.message_text), tostring(title), tostring(msg.id)), ch)
    E.notify("redeem debug elements: " .. table.concat(parts, "; "), ch)
end

-- Does `rule` (a redeems[] item) match this reward? title/reward_id may be nil.
-- A rule bound to a reward id matches by id only (when the event carries one).
local function redeem_matches(r, chan_name, title, reward_id)
    if r.enabled == false or r.channel ~= chan_name then
        return false
    end
    if reward_id and r.reward_id then
        return r.reward_id == reward_id
    end
    return title ~= nil and rules.lower(title):find(rules.lower(r.title), 1, true) ~= nil
end

-- Picks the redeem rule for a reward. Order in the list does not matter: a rule bound to this
-- reward id wins, then an exact title match (case-insensitive), then the longest rule title
-- contained in the reward title (so "Анмут чудилы" beats "Мут"); ties go to the earlier rule.
local function pick_redeem(chan_name, title, reward_id)
    local best, best_len, exact
    local lt = title and rules.lower(title)
    for _, r in ipairs(E.cfg.redeems) do
        if redeem_matches(r, chan_name, title, reward_id) then
            if reward_id and r.reward_id then
                return r, "reward id" -- matched by id
            end
            local rt = rules.lower(r.title)
            if rt == lt then
                exact = exact or r
            elseif not best or #rt > best_len then
                best, best_len = r, #rt
            end
        end
    end
    if exact then
        return exact, "exact title"
    end
    return best, best and "longest title in the reward text" or nil
end

-- redeem debug: which rule was picked, why, and what it is bound to.
local function debug_pick(ch, via, rule, how, reward_id)
    if not E.debug_redeem then
        return
    end
    local text
    if rule then
        text = string.format("picked #%d «%s» -> %s (%s; reward id on the rule: %s)", rule.id, tostring(rule.title),
            tostring(rule.action), how or "?", tostring(rule.reward_id))
    else
        text = "no redeem rule matches"
    end
    E.notify(string.format("redeem debug (%s): %s; event reward id: %s", via, text, tostring(reward_id)), ch)
end

-- Marks a redemption as handled. Returns false when it was handled before.
local function first_time(id)
    if type(id) ~= "string" or id == "" then
        return true
    end
    if done_ids[id] then
        return false
    end
    if done_count > 500 then
        done_ids, done_count = {}, 0
    end
    done_ids[id] = true
    done_count = done_count + 1
    return true
end

-- Last step: the target is known. verified = Twitch confirmed the account exists.
local function apply_redeem(chan_name, ch, rule, target, sender, me, verified)
    if rule.action == "untimeout" then
        rdebug(ch, "decision: /untimeout %s (rule #%s «%s», redeemed by %s; no protection checks for untimeout)",
            target, tostring(rule.id), tostring(rule.title), sender)
        enqueue(chan_name, "/untimeout " .. target, true)
        E.notify(string.format("%s: размут %s.", sender, target), ch)
        return
    end
    local victim = target
    local why = protection_reason(chan_name, target, me)
    if why then
        if not E.cfg.backfire then
            rdebug(ch, "decision: nothing. target %s is protected (%s) and backfire is off", target, why)
            E.notify(string.format("%s: мут %s не выполнен: пользователь защищён.", sender, target), ch)
            return
        end
        local swhy = protection_reason(chan_name, sender, me)
        if swhy then
            rdebug(ch, "decision: nothing. target %s is protected (%s), backfire is on, but the redeemer %s is protected too (%s)",
                target, why, sender, swhy)
            E.notify(string.format("%s: целился в защищённого %s, но сам тоже защищён; ничего не сделано.", sender, target), ch)
            return
        end
        victim = sender
        rdebug(ch, "decision: /timeout the REDEEMER %s instead (backfire): target %s is protected (%s)", sender, target, why)
        E.notify(string.format("%s: целился в защищённого %s, мут получает он сам.", sender, target), ch)
    elseif not verified and not E.cfg.mute_lurkers then
        local t = seen[chan_name .. "|" .. target]
        if not t or util.now_s() - t > SEEN_WINDOW_S then
            rdebug(ch, "decision: nothing. %s was not seen in chat in the last 2 h and mutelurkers is off (and Twitch did not confirm the account)", target)
            E.notify(string.format("%s: мут %s не выполнен: его не было в чате за последние 2 часа (проверьте ник).", sender, target), ch)
            return
        end
        rdebug(ch, "decision: /timeout %s %ds (seen in chat recently, not protected)", victim, rule.seconds)
    else
        rdebug(ch, "decision: /timeout %s %ds (%s, not protected%s)", victim, rule.seconds,
            verified and "account confirmed by Twitch" or "mutelurkers is on",
            util.contains(E.cfg.unprotect_users, target) and "; has a mute exception" or "")
    end
    enqueue(chan_name, string.format("/timeout %s %d", victim, rule.seconds), true)
    E.notify(string.format("%s: мут %s на %s.", sender, victim, util.format_duration(rule.seconds)), ch)
end

-- Shared by the chat path and the EventSub path. input = what the redeemer typed
-- (chat path: the whole message text, parse_target skips the "Redeemed ... <cost>" part).
local function run_redeem(chan_name, ch, rule, input, me, sender)
    if not ch then
        rdebug(nil, "stopped: channel %s is not open in a window", chan_name)
        E.notify(string.format("награда «%s»: канал %s не открыт в окне, действие пропущено.", rule.title, chan_name))
        return
    end
    local okmod, ismod = pcall(function() return ch:is_mod() or ch:is_broadcaster() end)
    if not okmod or not ismod then
        rdebug(ch, "stopped: your account is not a moderator or the broadcaster in %s (is_mod unreadable: %s)", chan_name, tostring(not okmod))
        if not warned_mod[chan_name] then
            warned_mod[chan_name] = true
            E.notify("в " .. chan_name .. " нет прав модератора, награды-модерация не работают.", ch)
        end
        return
    end
    local target, err = rules.parse_target(input)
    if not target then
        rdebug(ch, "stopped: no usable nickname in the input [%s]: %s", tostring(input), tostring(err))
        E.notify(string.format("%s (%s): не выполнено: %s.", sender, rule.title, err), ch)
        return
    end
    if not helix.ready() then
        rdebug(ch, "target nickname: %s (Twitch API not used for the lookup)", target)
        apply_redeem(chan_name, ch, rule, target, sender, me, false)
        return
    end
    helix.get_user(target, function(user, herr)
        rdebug(ch, "target nickname: %s, Twitch lookup: %s", target,
            user and ("found as " .. tostring(user.login)) or (herr and ("error: " .. tostring(herr)) or "no such user"))
        if user then
            apply_redeem(chan_name, ch, rule, user.login, sender, me, true)
        elseif herr then
            E.notify(string.format("не удалось проверить ник %s через Twitch (%s); проверяю по чату.", target, herr), ch)
            apply_redeem(chan_name, ch, rule, target, sender, me, false)
        else
            E.notify(string.format("%s (%s): пользователь «%s» не найден на Twitch, ничего не сделано.", sender, rule.title, target), ch)
        end
    end)
end

-- Handles a redemption chat message. Returns true when it was consumed (matched a
-- redeem rule), so normal rules must not run on it.
-- Fallback for Leafyrino builds without Channel:on_message_replaced: look the message up again by id
-- (0.4, 1, 2 and 4 s after it appeared) until Chatterino has swapped in the version with the reward row.
local POLL_REWARD_MS = { 400, 600, 1000, 2000 }
local function wait_for_reward(chan_name, ch, msg_id)
    local h = handles[chan_name]
    if (h and h.conn_replaced) or type(msg_id) ~= "string" or msg_id == "" then
        return
    end
    local function step(i)
        c2.later(function()
            local ok, m = pcall(function() return ch:find_message_by_id(msg_id) end)
            if ok and m and rules.reward_title(m) then
                E.on_message_replaced(chan_name, ch, nil, m)
            elseif i < #POLL_REWARD_MS then
                step(i + 1)
            else
                rdebug(ch, "gave up: the message never got its reward row (4 s)")
            end
        end, POLL_REWARD_MS[i])
    end
    step(1)
end

local function handle_redeem(chan_name, ch, msg, text, me, sender, flags, replaced)
    if not has_redeems(chan_name) then
        rdebug(ch, "ignored: no redeem rules for channel %s (this message is handled as a normal chat message)", chan_name)
        return false
    end
    local title = rules.reward_title(msg)
    if E.debug_redeem then
        debug_dump(ch, msg, flags, title)
    end
    -- Without the reward row the message text is only what the viewer typed: never match rule titles against it.
    local hay = title
    if not hay and text:lower():match("^redeemed%s") then
        hay = text
    end
    if not hay then
        if replaced then
            rdebug(ch, "the replaced message still has no reward row; not acting on it")
        else
            rdebug(ch, "the reward name is not known yet (Chatterino adds the 'Redeemed <title>' row when Twitch sends the reward details); waiting for the message to be replaced")
            wait_for_reward(chan_name, ch, msg.id)
        end
        return false
    end
    local rule, how = pick_redeem(chan_name, hay, nil)
    debug_pick(ch, helix.covers(chan_name) and "chat, Twitch API does the action" or "chat", rule, how, nil)
    if not rule then
        rdebug(ch, "stopped: no enabled redeem rule for this channel matches the reward (handled as a normal chat message)")
        return false
    end
    if helix.covers(chan_name) then
        rdebug(ch, "chat line only consumed: the Twitch API (EventSub) does the action. If no 'redeem debug (EventSub)' line follows, the event did not arrive (check /autoreply helix status)")
        return true -- the EventSub event does the work (exact reward id and input)
    end
    if not first_time(msg.id) then
        rdebug(ch, "stopped: this message was already handled (duplicate message id)")
        return true
    end
    run_redeem(chan_name, ch, rule, text, me, sender)
    return true
end

-- Redemption event from Twitch EventSub: {id, channel, reward_id, title, user_input, user_login}.
function E.on_redemption(evt)
    local chan_name = util.norm_channel(evt.channel or "")
    if not has_redeems(chan_name) then
        return
    end
    if E.debug_redeem then
        E.notify(string.format("redeem debug (EventSub): reward=[%s] id=%s input=[%s] user=%s",
            tostring(evt.title), tostring(evt.reward_id), tostring(evt.user_input), tostring(evt.user_login)),
            handles[chan_name] and handles[chan_name].channel or nil)
    end
    local rule, how = pick_redeem(chan_name, evt.title, evt.reward_id)
    debug_pick(handles[chan_name] and handles[chan_name].channel or nil, "EventSub", rule, how, evt.reward_id)
    local dch = handles[chan_name] and handles[chan_name].channel or nil
    if not rule then
        rdebug(dch, "stopped: no enabled redeem rule for this channel matches the reward")
        return
    end
    if not E.is_active() then
        rdebug(dch, "stopped: auto-reply is off (/autoreply on)")
        return
    end
    if not first_time(evt.id) then
        rdebug(dch, "stopped: this event was already handled (duplicate event id)")
        return
    end
    -- remember the exact reward the first time its full title matches
    if evt.reward_id and not rule.reward_id and evt.title
        and rules.lower(evt.title) == rules.lower(rule.title) then
        rule.reward_id = evt.reward_id
        E.save()
    end
    local acct = c2.current_account()
    if not acct or not acct:is_valid() or acct:is_anon() then
        rdebug(dch, "stopped: no logged-in account")
        return
    end
    local me = util.norm_user(acct:login())
    local sender = util.norm_user(evt.user_login)
    if sender == "" or sender == me or util.contains(E.cfg.ignore_users, sender) then
        rdebug(dch, "stopped: the redeemer %s is %s", sender == "" and "(unknown)" or sender,
            sender == "" and "unknown" or sender == me and "your own account (own redemptions are ignored)" or "in ignore_users")
        return
    end
    local h = handles[chan_name]
    run_redeem(chan_name, h and h.channel or nil, rule, evt.user_input or "", me, sender)
end

-- Chatterino replaced a message (a redemption gets its "Redeemed <title>" row once Twitch has sent the reward
-- details). Only a redemption that gains its reward row is processed, and only by the redeem logic.
function E.on_message_replaced(chan_name, ch, old, new)
    if type(new) ~= "table" and type(new) ~= "userdata" then
        return
    end
    local ok, act = pcall(function()
        local redeem_bit = c2.MessageFlag.RedeemedChannelPointReward or 0
        if redeem_bit == 0 or ((new.flags or 0) & redeem_bit) == 0 then
            return false
        end
        if rules.reward_title(new) == nil then
            return false
        end
        return not (old and rules.reward_title(old) ~= nil) -- the old one already had the row: handled when it appeared
    end)
    if not (ok and act) then
        return
    end
    rdebug(ch, "the message was replaced with the full reward row; processing it now")
    E.on_message(chan_name, ch, new, true)
end

-- ---------- incoming ----------
local function skip_flags()
    local mask = 0
    for _, n in ipairs({ "System", "RecentMessage", "Debug", "Timeout", "Untimeout", "Disabled" }) do
        mask = mask | (c2.MessageFlag[n] or 0)
    end
    return mask
end
local SKIP = nil

function E.on_message(chan_name, ch, msg, replaced)
    SKIP = SKIP or skip_flags()
    local flags = msg.flags or 0
    local redeem_bit = c2.MessageFlag.RedeemedChannelPointReward or 0
    local is_redeem = redeem_bit ~= 0 and (flags & redeem_bit) ~= 0
    -- a redemption that is dropped before the redeem logic: say why, only in redeem debug mode
    local function dropped(reason)
        if is_redeem then
            rdebug(ch, "ignored before any redeem rule: %s", reason)
        end
    end
    if (flags & SKIP) ~= 0 then
        dropped("the message carries a skipped flag (System / RecentMessage / Debug / Timeout / ...); history is never acted on")
        return
    end
    note_user(chan_name, msg, util.norm_user(msg.login_name))
    if not E.is_active() then
        dropped("auto-reply is off (/autoreply on)")
        return
    end
    local acct = c2.current_account()
    if not acct or not acct:is_valid() or acct:is_anon() then
        dropped("no logged-in account (or anonymous)")
        if not warned_anon then
            warned_anon = true
            E.notify("нет аккаунта, в который выполнен вход: авто-ответ не сможет отправлять сообщения.", ch)
        end
        return
    end
    local me = util.norm_user(acct:login())
    local sender = util.norm_user(msg.login_name)
    if sender == "" or sender == me then
        dropped(sender == "" and "unknown sender" or "the redeemer is your own account (own messages are ignored)")
        return
    end
    if util.contains(E.cfg.ignore_users, sender) then
        dropped("the redeemer " .. sender .. " is in ignore_users")
        return
    end
    local text = msg.message_text or ""
    if text == "" then
        dropped("empty message text")
        return
    end

    if is_redeem
        and handle_redeem(chan_name, ch, msg, text, me, sender, flags, replaced) then
        return
    end
    if replaced then
        return -- the normal rules already saw the first version of this message
    end

    if E.cfg.only_when_live then
        local ok, status = pcall(function() return ch:get_stream_status() end)
        if not ok or not status or not status.live then
            return
        end
    end

    local now = util.now_s()
    local ukey = chan_name .. "|" .. sender
    local last_user = user_cd[ukey]
    if last_user and now - last_user < E.cfg.per_user_cooldown then
        return
    end

    -- moderator badge is read at most once per message, and only if an item needs it
    local mod_known, mod_value
    local function is_mod()
        if not mod_known then
            mod_known = true
            mod_value = roles_list.role(E.cfg, chan_name, sender) == "mod" or rules.has_mod_badge(msg) == true
        end
        return mod_value
    end

    -- time counters (explicit commands) take priority over rules
    for _, t in ipairs(E.cfg.timers) do
        if t.enabled and t.started_at and t.channel == chan_name
            and rules.matches(t, text, flags, me)
            and not E.is_skipped(t, sender, is_mod)
        then
            local rkey = chan_name .. "|t" .. tostring(t.id)
            local last_rule = rule_cd[rkey]
            if not (last_rule and now - last_rule < E.cfg.per_rule_cooldown) then
                user_cd[ukey] = now
                rule_cd[rkey] = now
                enqueue(chan_name, render(t.reply, msg, util.format_elapsed(E.timer_elapsed(t), t.format)))
            end
            return
        end
    end

    for _, rule in ipairs(E.cfg.rules) do
        if rules.is_usable(rule)
            and rules.applies_to_channel(rule, chan_name)
            and rules.matches(rule, text, flags, me)
            and not E.is_skipped(rule, sender, is_mod)
        then
            local rkey = chan_name .. "|" .. tostring(rule.id)
            local last_rule = rule_cd[rkey]
            if not (last_rule and now - last_rule < E.cfg.per_rule_cooldown) then
                user_cd[ukey] = now
                rule_cd[rkey] = now
                enqueue(chan_name, render(rule.reply, msg), false,
                    rule.reply_mode == "thread" and sender or nil)
            end
            return -- first matching rule wins
        end
    end
end

-- Helix wiring
helix.notify = function(text) E.notify(text, E.fallback_channel()) end
helix.enabled = function() return E.cfg.helix_enabled == true end
helix.on_redemption = function(evt) E.on_redemption(evt) end
helix.wanted = function()
    local out, seen_ch = {}, {}
    for _, r in ipairs(E.cfg.redeems) do
        if r.enabled ~= false and not seen_ch[r.channel] then
            seen_ch[r.channel] = true
            out[#out + 1] = r.channel
        end
    end
    return out
end

return E
