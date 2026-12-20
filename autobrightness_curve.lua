local M = {}

function M.finite(x)
    return type(x) == "number" and x == x and math.abs(x) < math.huge
end

function M.clamp(x, lo, hi)
    return math.max(lo, math.min(hi, x))
end

function M.tenths(x)
    return math.floor(x * 10 + 0.5)
end

function M.normalize_thresholds(dark, off)
    local d = M.tenths(M.clamp(M.finite(dark) and dark or 0, 0, 10))
    local o = M.tenths(M.clamp(M.finite(off) and off or 0.1, 0.1, 50))
    return d / 10, math.max(o, d + 1) / 10
end

function M.median(values)
    local n = #values
    if n == 0 then return nil end
    local copy = {}
    for i = 1, n do copy[i] = values[i] end
    table.sort(copy)
    local mid = math.floor(n / 2) + 1
    if n % 2 == 1 then return copy[mid] end
    return copy[mid - 1] + (copy[mid] - copy[mid - 1]) / 2
end

function M.curve(lux, cfg)
    if not M.finite(lux) then return nil end
    local dark, off = cfg.dark_lux, cfg.off_lux
    if lux <= dark then return cfg.max_level end
    if lux >= off then return 0 end
    if cfg.curve_mode == "log" then
        local lo = math.max(dark, 0.05)
        if off > lo then
            return cfg.max_level * math.log(off / math.max(lux, lo)) / math.log(off / lo)
        end
    end
    return cfg.max_level * (off - lux) / (off - dark)
end

local function level_at(lux, cfg)
    return math.floor(M.curve(lux, cfg) + 0.5)
end

function M.apply_hysteresis(lux, current, cfg)
    if not M.finite(lux) then return current end
    if lux <= cfg.dark_lux then return cfg.max_level end
    if lux >= cfg.off_lux then return 0 end

    -- A change lands inside the same hold band, even if several levels are crossed.
    local h = math.max(0, cfg.hysteresis_lux or 0)
    current = M.clamp(current, 0, cfg.max_level)
    if current < level_at(lux + h, cfg) or current > level_at(lux - h, cfg) then
        return level_at(lux, cfg)
    end
    return current
end

function M.next_ramp_step(current, target)
    if current < target then return current + 1 end
    if current > target then return current - 1 end
    return target
end

-- Samples belong to one stable hardware level. The caller resets after each ramp.
function M.step(state, raw, current, cfg, waking)
    if not M.finite(raw) or raw < 0 or not M.finite(current) or current < 0 then
        state.samples, state.dark_streak = {}, 0
        return nil, { reason = "invalid_reading" }
    end

    -- Resume starts with a fresh filter and can act on its first valid result.
    local window = waking and 1 or cfg.median_window or 3
    local samples = state.samples or {}
    state.samples = samples
    samples[#samples + 1] = raw
    if #samples > window then table.remove(samples, 1) end

    local dark = cfg.fast_dark and current == 0 and raw <= cfg.dark_lux
    state.dark_streak = dark and (state.dark_streak or 0) + 1 or 0
    if state.dark_streak == 2 then
        state.samples, state.dark_streak = {}, 0
        return cfg.max_level, { reason = "fast_dark", effective_lux = raw }
    end

    local needs_pair = current == 0 and window > 1
    local would_light = needs_pair and M.apply_hysteresis(raw, 0, cfg) > 0
    local needed = math.min(window, current == 0 and 2 or 3)
    if #samples < needed then
        return nil, {
            reason = "warming_up", count = #samples, needed = needed,
            fast_confirm = would_light,
        }
    end

    -- A dark sample averaged with a bright one can look like twilight.
    -- Both readings must independently qualify for switching on.
    if needs_pair and (not would_light or M.apply_hysteresis(samples[#samples - 1], 0, cfg) == 0) then
        return 0, { reason = "hold", fast_confirm = would_light }
    end

    local glow = current * (cfg.self_glow_per_level or 0)
    local lux = math.max(0, M.median(samples) - glow)
    local target = M.apply_hysteresis(lux, current, cfg)
    return target, {
        reason = target == current and "hold" or "changed",
        effective_lux = lux, glow_offset = glow,
        fast_confirm = dark and target == 0,
    }
end

return M
