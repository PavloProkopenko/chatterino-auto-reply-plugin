-- Moderators and VIPs of watched channels, from the public IVR API (no login needed, works for
-- any public channel, also when we are only a moderator there). Cached per channel in
-- config.json (`roles_cache`); each successful fetch replaces the entry, so people who lost the
-- role drop out by themselves. Used for mute protection and skip_mods next to the badge check.
local json = require("chatterino.json")
local util = require("util")

local R = {}

R.URL = "https://api.ivr.fi/v2/twitch/modvip/"
R.INTERVAL_S = 1800 -- refresh every 30 minutes
R.RETRY_S = 300 -- after a failure

local inflight = {} -- channel -> true while a request runs
local retry_at = {} -- channel -> unix time of the next automatic attempt after a failure

local function logins(list)
    local out, seen = {}, {}
    if type(list) == "table" then
        for _, e in ipairs(list) do
            local l = type(e) == "table" and e.login or nil
            l = type(l) == "string" and util.norm_user(l) or ""
            if l ~= "" and l:match("^[%w_]+$") and not seen[l] then
                seen[l] = true
                out[#out + 1] = l
            end
        end
    end
    table.sort(out)
    return out
end

-- Body of the IVR answer -> {mods = {...}, vips = {...}} (lower-case logins), or nil, err.
function R.parse(body)
    if type(body) ~= "string" or body == "" then
        return nil, "пустой ответ"
    end
    local ok, t = pcall(json.parse, body)
    if not ok or type(t) ~= "table" or type(t.mods) ~= "table" or type(t.vips) ~= "table" then
        return nil, "неожиданный формат ответа"
    end
    return { mods = logins(t.mods), vips = logins(t.vips) }
end

-- Plain string lists only; anything else is dropped (config.json can be edited by hand).
function R.sanitize(cache)
    local out = {}
    if type(cache) ~= "table" then
        return out
    end
    for chan, e in pairs(cache) do
        if type(chan) == "string" and chan:match("^[%w_]+$") and type(e) == "table" then
            local function clean(list)
                local r = {}
                if type(list) == "table" then
                    for _, l in ipairs(list) do
                        if type(l) == "string" and l:match("^[%w_]+$") and not util.contains(r, l:lower()) then
                            r[#r + 1] = l:lower()
                        end
                    end
                end
                return r
            end
            out[chan:lower()] = {
                mods = clean(e.mods),
                vips = clean(e.vips),
                fetched_at = tonumber(e.fetched_at) or 0,
            }
        end
    end
    return out
end

-- cb(entry, err). Does not touch the cache.
function R.fetch(channel, cb)
    if type(channel) ~= "string" or not channel:match("^[%w_]+$") then
        cb(nil, "некорректное имя канала")
        return
    end
    require("helix").http("GET", R.URL .. channel, { Accept = "application/json" }, nil, function(status, body, err)
        if status ~= 200 then
            cb(nil, "IVR: " .. tostring(status or err or "нет ответа"))
            return
        end
        local entry, perr = R.parse(body)
        if not entry then
            cb(nil, "IVR: " .. perr)
            return
        end
        cb(entry)
    end)
end

local function same(a, b)
    if #a ~= #b then return false end
    for i = 1, #a do
        if a[i] ~= b[i] then return false end
    end
    return true
end

-- Fetches and stores the entry in cfg.roles_cache[channel]; save() runs only when the lists changed.
-- cb(entry, err) is optional.
function R.refresh(cfg, channel, save, cb)
    if inflight[channel] then
        if cb then cb(nil, "запрос уже выполняется") end
        return
    end
    inflight[channel] = true
    R.fetch(channel, function(entry, err)
        inflight[channel] = nil
        if not entry then
            retry_at[channel] = util.now_s() + R.RETRY_S
            if cb then cb(nil, err) end
            return
        end
        retry_at[channel] = nil
        entry.fetched_at = util.now_s()
        if type(cfg.roles_cache) ~= "table" then cfg.roles_cache = {} end
        local old = cfg.roles_cache[channel]
        cfg.roles_cache[channel] = entry
        if not old or not same(old.mods, entry.mods) or not same(old.vips, entry.vips) then
            save()
        end
        if cb then cb(entry) end
    end)
end

-- "mod" | "vip" | nil according to the cache.
function R.role(cfg, channel, login)
    local e = type(cfg.roles_cache) == "table" and cfg.roles_cache[channel] or nil
    if not e or type(login) ~= "string" or login == "" then
        return nil
    end
    if util.contains(e.mods, login) then return "mod" end
    if util.contains(e.vips, login) then return "vip" end
    return nil
end

-- Called from the poll tick: refreshes watched channels that need the lists (needed(channel), default:
-- all) and whose entry is missing or older than INTERVAL_S; drops entries of channels that are no longer watched.
function R.sync(cfg, save, needed)
    if type(cfg.roles_cache) ~= "table" then cfg.roles_cache = {} end
    local watched = {}
    local now = util.now_s()
    for _, ch in ipairs(cfg.channels) do
        watched[ch] = true
        local e = cfg.roles_cache[ch]
        if (needed == nil or needed(ch))
            and (not e or now - (e.fetched_at or 0) >= R.INTERVAL_S)
            and not inflight[ch] and (retry_at[ch] or 0) <= now
        then
            R.refresh(cfg, ch, save)
        end
    end
    for ch in pairs(cfg.roles_cache) do
        if not watched[ch] then cfg.roles_cache[ch] = nil end
    end
end

return R
