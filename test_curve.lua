local C = require("autobrightness_curve")
local cfg = {
    max_level = 6, dark_lux = 0.2, off_lux = 1.2, hysteresis_lux = 0.2,
    median_window = 5, curve_mode = "linear", fast_dark = true,
}

local function near(value, expected)
    assert(math.abs(value - expected) < 0.0001, tostring(value) .. " ~= " .. expected)
end

near(C.curve(0.7, cfg), 3)
cfg.curve_mode = "log"
near(C.curve(0.7, cfg), 6 * math.log(1.2 / 0.7) / math.log(6))
cfg.curve_mode = "linear"
assert(C.apply_hysteresis(0.90, 0, cfg) == 2)
assert(C.apply_hysteresis(0.95, 0, cfg) == 0)
assert(C.apply_hysteresis(1.10, 0, cfg) == 0)
assert(C.apply_hysteresis(1.12, 1, cfg) == 1)
assert(C.apply_hysteresis(1.20, 1, cfg) == 0)
assert(C.apply_hysteresis(1.30, 1, cfg) == 0)
assert(C.apply_hysteresis(0.20, 5, cfg) == 6)
assert(C.next_ramp_step(0, 6) == 1 and C.next_ramp_step(6, 0) == 5)
assert(C.next_ramp_step(3, 3) == 3)

local values = { 1.8, 0.1, 1.1, 0.2, 0.4 }
assert(C.median(values) == 0.4 and C.median({}) == nil)
assert(table.concat(values, ",") == "1.8,0.1,1.1,0.2,0.4")
near(C.median({ 0.4, 0.2 }), 0.3)

local state = {}
for i = 1, 5 do C.step(state, 330, 0, cfg) end
local target, info = C.step(state, 0.2, 0, cfg)
assert(target == 0 and info.fast_confirm)
target, info = C.step(state, 0.2, 0, cfg)
assert(target == 6 and info.reason == "fast_dark" and #state.samples == 0)
for _, bad in ipairs({ -1, -0.01, math.huge, -math.huge, 0/0, "0", false }) do
    state = {}
    assert(C.step(state, 0, 0, cfg) == nil)
    assert(C.step(state, bad, 0, cfg) == nil)
    assert(C.step(state, bad, 0, cfg) == nil)
    assert(C.step(state, 0, 0, cfg) == nil)
    assert(C.step(state, nil, 0, cfg) == nil)
    assert(C.step(state, 0, 0, cfg) == nil)
    assert(C.step(state, 0, 0, cfg) == 6)
end

for _, fast in ipairs({false, true}) do
    cfg.fast_dark = fast
    for _, window in ipairs({3, 5, 7, 9}) do
        cfg.median_window = window
        for _, bright in ipairs({1.2, 1.288, 57}) do
            for _, first in ipairs({0, 1}) do
                state = {}
                for i = 1, 12 do
                    local reading = i % 2 == first and 0 or bright
                    local t = C.step(state, reading, 0, cfg)
                    assert(not t or t == 0, "a single shadow switched on the light")
                end
                for i = 1, window do
                    target = C.step(state, 0, 0, cfg)
                    if target and target > 0 then break end
                end
                assert(target == 6)
            end
        end
    end
end
cfg.median_window = 5
cfg.fast_dark = false
state = {}
target, info = C.step(state, 0.5, 0, cfg)
assert(target == nil and info.fast_confirm and info.needed == 2)
assert(C.step(state, 0.5, 0, cfg) == 4)
state = {}
for i = 1, 2 do assert(C.step(state, 330, 6, cfg) == nil) end
assert(C.step(state, 330, 6, cfg) == 0)
cfg.median_window = 1
cfg.self_glow_per_level = 0.3
target, info = C.step({}, 1, 2, cfg)
assert(target == 5)
near(info.effective_lux, 0.4)
cfg.self_glow_per_level = 0.1
assert(C.step({}, 1.2, 12, cfg) == 6)

local function thresholds(a, b, dark, off)
    local d, o = C.normalize_thresholds(a, b)
    assert(d == dark and o == off)
end
thresholds(-1, 0, 0, 0.1)
thresholds(nil, 0/0, 0, 0.1)
thresholds(0.14, 0.19, 0.1, 0.2)
thresholds(1.24, 1.24, 1.2, 1.3)
thresholds(1.4, 0.8, 1.4, 1.5)
thresholds(15, 70, 10, 50)
for d = 0, 100 do
    for o = 1, 500 do thresholds(d/10, o/10, d/10, math.max(d + 1, o)/10) end
end

local cases = 0
for _, mode in ipairs({ "linear", "log" }) do
    cfg.curve_mode = mode
    for _, band in ipairs({ {0.2, 1.5}, {0.2, 1.2}, {0, 0.1}, {0, 1.2}, {10, 50} }) do
        cfg.dark_lux, cfg.off_lux = unpack(band)
        for _, h in ipairs({ 0, 0.2, 1.3 }) do
            cfg.hysteresis_lux = h
            for max = 1, 24 do
                cfg.max_level = max
                for current = 0, max do
                    assert(C.apply_hysteresis(cfg.dark_lux, current, cfg) == max)
                    assert(C.apply_hysteresis(cfg.off_lux, current, cfg) == 0)
                    local prev = max
                    for i = 0, 500 do
                        local lux = (cfg.off_lux + 2) * i / 500
                        local t = C.apply_hysteresis(lux, current, cfg)
                        assert(t >= 0 and t <= prev and t == math.floor(t))
                        assert(C.apply_hysteresis(lux, t, cfg) == t)
                        prev = t
                        cases = cases + 1
                    end
                end
            end
        end
    end
end
print("Curve checks passed, including " .. cases .. " stability cases.")
