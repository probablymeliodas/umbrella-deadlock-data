---@diagnostic disable
-- umbrella_data.lua — Remote data loader for Umbrella Deadlock scripts
-- Usage:
--   local UData = require("umbrella_data")
--   UData.load(function(data)
--       local PARRY_DB   = data.parry_db
--       local ITEMS_DB   = data.items_db
--       local HERO_META  = data.hero_meta
--       -- ... initialize your script here
--   end)

local M = {}

local BASE_URL = "https://raw.githubusercontent.com/probablymeliodas/umbrella-deadlock-data/main/v1/counterspell"
local CACHE_PREFIX = "udd_cs_"
local LOG_TAG = "[UDD]"

local ENDPOINTS = {
    parry_db  = "/parry-db.json",
    items_db  = "/items-db.json",
    hero_meta = "/hero-meta.json",
}

-- =========[ ENUM RESOLUTION ]=========
-- JSON stores enum names as strings ("MODIFIER_STATE_POWER_SLASHING").
-- We resolve them to runtime integer values here so the data stays patch-safe.

local function resolve_state(name)
    if not name or not EModifierState then return nil end
    return EModifierState[name]
end

local function resolve_input_bit(name)
    if not name or not InputBitMask_t then return nil end
    return InputBitMask_t[name]
end

-- =========[ POST-PROCESSING ]=========
-- Transform raw JSON into the Lua table shapes the scripts expect.

local function process_parry_db(raw, hero_meta_raw)
    local heroes = hero_meta_raw and hero_meta_raw.heroes or {}
    local result = {}

    for hero_key, hero_data in pairs(raw.heroes or {}) do
        local meta = heroes[hero_key] or {}
        local entry = {
            name        = meta.name or hero_key,
            icon        = meta.icon or "",
            hero_id     = meta.hero_id or "",
            alt_hero_id = meta.alt_hero_id,
            modes       = {},
        }

        for mode_key, mode in pairs(hero_data.modes or {}) do
            -- Shallow copy so we don't mutate cached data
            local m = {}
            for k, v in pairs(mode) do m[k] = v end

            -- Resolve state enum names to runtime IDs
            if m.state_name then
                m.state_id = resolve_state(m.state_name)
                if not m.state_id then
                    print(string.format("%s WARN: unresolved state %s for %s.%s", LOG_TAG, m.state_name, hero_key, mode_key))
                end
            end

            if m.state_combo then
                m.state_ids = {}
                for _, sn in ipairs(m.state_combo) do
                    local id = resolve_state(sn)
                    if id then
                        table.insert(m.state_ids, id)
                    else
                        print(string.format("%s WARN: unresolved combo state %s for %s.%s", LOG_TAG, sn, hero_key, mode_key))
                    end
                end
            end

            entry.modes[mode_key] = m
        end

        result[hero_key] = entry
    end

    return result
end

local function process_items_db(raw)
    local result = {
        categories = raw.categories or {},
        modes      = {},
    }

    for key, item in pairs(raw.items or {}) do
        local m = {}
        for k, v in pairs(item) do m[k] = v end

        -- Compute dist_sqr from dist if not present
        if m.dist and not m.dist_sqr then
            m.dist_sqr = m.dist * m.dist
        end

        result.modes[key] = m
    end

    return result
end

local function process_hero_meta(raw)
    local result = {
        heroes         = raw.heroes or {},
        hero_overrides = {},
    }

    for k, v in pairs(raw.hero_overrides or {}) do
        local bit = resolve_input_bit(v.input_bit)
        if not bit then
            print(string.format("%s WARN: unresolved input_bit %s for override %s", LOG_TAG, tostring(v.input_bit), k))
        end
        result.hero_overrides[k] = {
            name   = v.name,
            ui_key = v.ui_key,
            label  = v.label,
            bit    = bit,
        }
    end

    return result
end

-- =========[ FETCH ENGINE ]=========

local function try_decode(raw_json, label)
    if not raw_json then return nil end
    local ok, data = pcall(json.decode, raw_json)
    if ok and data then return data end
    print(string.format("%s Failed to decode %s", LOG_TAG, label))
    return nil
end

local function assemble_and_callback(results, callback)
    local ok, err = pcall(function()
        local hero_meta = process_hero_meta(results.hero_meta)
        local parry_db  = process_parry_db(results.parry_db, results.hero_meta)
        local items_db  = process_items_db(results.items_db)

        callback({
            parry_db  = parry_db,
            items_db  = items_db,
            hero_meta = hero_meta,
            version   = results.parry_db.schema_version or 0,
        })
    end)

    if not ok then
        print(string.format("%s Assembly failed: %s", LOG_TAG, tostring(err)))
    end
end

--- Fetch all data files from GitHub, fall back to db cache on failure.
--- Calls `callback(data)` once when all files are ready.
---@param callback fun(data: table): nil
function M.load(callback)
    local results = {}
    local total = 0
    local remaining = 0

    for _ in pairs(ENDPOINTS) do total = total + 1 end
    remaining = total

    local all_failed = false

    local function check_done()
        if all_failed then return end
        remaining = remaining - 1
        if remaining > 0 then return end

        -- Verify we have all three
        for key in pairs(ENDPOINTS) do
            if not results[key] then
                print(string.format("%s Missing data for %s — cannot initialize", LOG_TAG, key))
                all_failed = true
                return
            end
        end

        print(string.format("%s All data loaded (v%s)", LOG_TAG, tostring(results.parry_db.schema_version or "?")))
        assemble_and_callback(results, callback)
    end

    for key, endpoint in pairs(ENDPOINTS) do
        local url = BASE_URL .. endpoint
        local cache_key = CACHE_PREFIX .. key

        http.request(url)
            :get()
            :accept_json()
            :timeout(10)
            :param(key)
            :send(function(status, body, success, param)
                -- Try network response
                if success and status == 200 and body then
                    local data = try_decode(body, param)
                    if data then
                        results[param] = data
                        db[cache_key] = body
                        print(string.format("%s Fetched %s", LOG_TAG, param))
                        check_done()
                        return
                    end
                end

                -- Network failed or bad response — try cache
                print(string.format("%s Fetch failed for %s (status=%s), trying cache", LOG_TAG, param, tostring(status)))
                local cached = db[cache_key]
                if cached then
                    local data = try_decode(cached, param .. " (cache)")
                    if data then
                        results[param] = data
                        print(string.format("%s Loaded %s from cache", LOG_TAG, param))
                        check_done()
                        return
                    end
                end

                -- Total failure for this endpoint
                print(string.format("%s FATAL: no data for %s (no network, no cache)", LOG_TAG, param))
                all_failed = true
            end)
    end
end

--- Load from db cache only, skip network. Returns nil if cache is empty.
---@param callback fun(data: table): nil
function M.load_cached(callback)
    local results = {}

    for key in pairs(ENDPOINTS) do
        local cached = db[CACHE_PREFIX .. key]
        if not cached then
            print(string.format("%s Cache miss for %s", LOG_TAG, key))
            return
        end
        local data = try_decode(cached, key .. " (cache)")
        if not data then return end
        results[key] = data
    end

    print(string.format("%s All data loaded from cache", LOG_TAG))
    assemble_and_callback(results, callback)
end

return M
