-- Run from this directory in a standalone LuaJIT process. No Kindle I/O.
local now, queue, disk, writes, flushes = 0, {}, {}, {}, 0
local owner, spin, lux, have_iio, sensor_reads = nil, nil, 0, true, 0
local function noop() end
local function copy(t)
    local result = {}
    for k, v in pairs(t) do result[k] = v end
    return result
end

local ui = {}
function ui:scheduleIn(delay, cb)
    assert(delay > 0 and not queue[cb], "invalid or duplicate timer")
    queue[cb] = now + delay
end
function ui:unschedule(cb) queue[cb] = nil end
function ui:show(widget) spin = widget end

local function run(seconds)
    local finish = now + seconds
    while true do
        local cb, due = nil, math.huge
        for f, at in pairs(queue) do
            if at < due then cb, due = f, at end
        end
        if due > finish then break end
        now, queue[cb] = due, nil
        cb()
    end
    now = finish
end

-- A failed flIntensity read is nil over LIPC. Newer PowerD versions turn it
-- into zero. Older ones return nil, so their own write readback raises an error.
local power, stock_auto, native_off = { fl_max = 24 }, 0, true
power.lipc_handle = { get_int_property = function(_, service, key)
    assert(service == "com.lab126.powerd")
    if key == "flAuto" then return stock_auto end
    assert(key == "flIntensity")
    if not power.read_error then return power.live end
end }
function power:frontlightIntensityHW()
    local level = self.lipc_handle:get_int_property("com.lab126.powerd", "flIntensity")
    return level or not self.legacy and 0 or nil
end
function power:frontlightIntensity() return self.on and self.cache or 0 end
function power:isFrontlightOn() return self.on end
function power:setIntensityHW(level)
    assert(level >= 0 and level <= 24)
    writes[#writes + 1] = level
    self.live = level
    if self.fail_write then self.read_error = true end
    self.on = self:frontlightIntensityHW() > 0
end
function power:setIntensity(level, quiet)
    if self:frontlightIntensity() == level then return false end
    self.cache = level
    self:setIntensityHW(level)
    if self.legacy or not quiet then owner:onFrontlightStateChanged() end
    return true
end
function power:turnOffFrontlight()
    if not self.on then return false end
    self:setIntensityHW(0)
    self.on = false
    owner:onFrontlightStateChanged()
end
function power:turnOnFrontlight()
    if not self.on then self:setIntensity(math.max(self.cache, 1)) end
end

local function stream(line)
    return { read = function() return line end, close = noop }
end
local fake_io = {
    open = function(path)
        if not have_iio then return nil end
        if path:match("/name$") then
            return stream(path:match("device1/") and "opt3001" or "other")
        end
        error("sensor read on UI thread")
    end,
}
local latency, fault, live_workers = 0.87, nil, 0
local sensor = {}
function sensor.open(path)
    if fault == "open" then return end
    assert(path and path:match("device1/in_illuminance_input$"), "wrong IIO sensor")
    live_workers = live_workers + 1
    assert(live_workers == 1)
    local busy, value, closed
    return {
        request = function()
            assert(not closed and not busy)
            if fault == "send" then return false end
            sensor_reads = sensor_reads + 1
            busy, value = now + latency, lux
            return true
        end,
        receive = function()
            assert(not closed and busy)
            if fault == "closed" then return nil, "closed" end
            if now < busy then return nil, "pending" end
            busy = nil
            if have_iio then return value end
        end,
        close = function()
            assert(not closed)
            closed = true
            live_workers = live_workers - 1
        end,
    }
end
local function menu_order() return { screen = { "rotation", "autowarmth" } } end
local modules = {
    autobrightness_sensor = sensor,
    ["ffi/posix_h"] = {},
    datastorage = { getSettingsDir = function() return "settings" end },
    device = {
        hasFrontlight = function() return true end, isKindle = function() return true end,
        canTurnFrontlightOff = function() return native_off end,
        getPowerDevice = function() return power end,
    },
    luasettings = { open = function(_, path)
        assert(path == "settings/autobrightness.lua")
        local data = copy(disk)
        return {
            readSetting = function(_, k) return data[k] end,
            saveSetting = function(_, k, v) data[k] = v end,
            flush = function() disk, flushes = copy(data), flushes + 1 end,
        }
    end },
    ["ui/widget/spinwidget"] = { new = function(_, t) return t end },
    ["ui/widget/container/widgetcontainer"] = { extend = function(_, t) return t end },
    ["ui/uimanager"] = ui,
    ["ui/time"] = {
        now = function() return math.floor(now * 1e6 + 0.5) end,
        s = function(s) return s * 1e6 end, to_s = function(t) return t / 1e6 end,
    },
    ["libs/libkoreader-lfs"] = {
        dir = function()
            local i = 0
            return function()
                i = i + 1
                if have_iio then return ({ "iio:device0", "iio:device1" })[i] end
            end
        end,
        attributes = function() if have_iio then return "file" end end,
    },
    ["ui/elements/reader_menu_order"] = menu_order(),
    ["ui/elements/filemanager_menu_order"] = menu_order(),
    logger = { info = noop, dbg = noop, warn = noop },
    gettext = function(s) return s end,
    ["ffi/util"] = { template = function(s, v) return (s:gsub("%%1", tostring(v))) end },
}
local env = setmetatable({
    io = fake_io,
    require = function(name) return modules[name] or require(name) end,
}, { __index = _G })
-- Use the real discovery routine with simulated IIO metadata.
sensor.find = setfenv(assert(loadfile("autobrightness_sensor.lua")), env)().find
local Plugin = setfenv(assert(loadfile("main.lua")), env)()

local function open(reader)
    local instance = { ui = { menu = { registerToMainMenu = noop }, document = reader or nil } }
    owner = setmetatable(instance, { __index = Plugin })
    owner:init()
    local items = {}
    owner:addToMainMenu(items)
    owner:addToMainMenu(items)
    local prefix = reader and "reader" or "filemanager"
    local order = modules["ui/elements/" .. prefix .. "_menu_order"].screen
    assert(table.concat(order, ",") == "rotation,autobrightness,autowarmth")
    local row = items.autobrightness
    assert(row.text == "Auto brightness" and #row.sub_item_table == 4)
    assert(row.checked_func == row.sub_item_table[1].checked_func)
    owner.rows = row.sub_item_table
    return owner
end
local function setup(level, ambient, cfg)
    if owner then owner:onCloseWidget() end
    assert(next(queue) == nil and live_workers == 0, "timer or worker survived close")
    power.live, power.cache, power.on = level, level, level > 0
    writes, disk, lux = {}, cfg or { enabled = true }, ambient
    return open()
end

local function check_ramps(legacy)
    power.legacy = legacy
    for start = 0, 24 do
        for target = 0, 24 do
            local a = setup(start, target == 0 and 330 or 0,
                { enabled = true, max_level = math.max(1, target) })
            run(15)
            assert(power.live == target and a.cfg.enabled)
            assert(#writes == math.abs(start - target))
            for i, value in ipairs(writes) do
                assert(value == start + i * (target > start and 1 or -1))
            end
        end
    end

    -- Interrupt both full-range ramps at every intermediate level.
    for _, up in ipairs({ true, false }) do
        for step = 1, 23 do
            local level = up and step or 24 - step
            for manual = 0, 24 do
                if manual ~= level then
                    local a = setup(up and 0 or 24, up and 0 or 330,
                        { enabled = true, max_level = 24 })
                    run((up and 2.80 or 7.7) + (step - 1) * (up and 0.20 or 0.30) + 0.01)
                    assert(power.live == level)
                    if manual == 0 then power:turnOffFrontlight() else power:setIntensity(manual) end
                    run(4)
                    assert(power.live == manual and not a.cfg.enabled and not disk.enabled)
                    assert(not next(queue))
                end
            end
        end
    end
end

local refreshes = 0
local menu = { updateItems = function() refreshes = refreshes + 1 end }
local a = setup(0, 0, {})
assert(not a.cfg.enabled and next(queue) == nil and sensor_reads == 0)
assert(a.cfg.median_window == 3 and a.cfg.poll_seconds == 2)
assert(a.cfg.ramp_up_step == 0.2 and a.cfg.ramp_down_step == 0.3)
assert(a.rows[2].text_func() == "Lower threshold: 0.2 lux")
assert(a.rows[3].text_func() == "Upper threshold: 1.5 lux")
assert(a.rows[4].text_func() == "Maximum brightness: 6")
a.rows[1].callback(menu)
assert(refreshes == 1 and a.rows[1].checked_func() and disk.enabled == nil)
run(0.51)
assert(disk.enabled and power.live == 0 and a.deadline)
run(1.55)
assert(power.live == 1)
run(1.2)
assert(table.concat(writes, ",") == "1,2,3,4,5,6")
lux = 1.5
run(10.1)
assert(table.concat(writes, ",") == "1,2,3,4,5,6,5,4,3,2,1,0")
lux = 0
run(3.85)
assert(power.live > 0, "dark confirmation after a full bright history")
a.rows[2].callback(menu)
assert(spin.value_min == 0 and spin.value_max == 1.4)
spin.callback({ value = 50 })
assert(a.cfg.dark_lux == 1.4)
a.rows[3].callback(menu)
assert(spin.value_min == 1.5 and spin.value_max == 50)
spin.callback({ value = 0 })
assert(a.cfg.off_lux == 1.5)
a.rows[4].callback(menu)
assert(spin.value_min == 1 and spin.value_max == 24)
spin.callback({ value = 32 })
assert(a.cfg.max_level == 24 and refreshes == 4)

for _, legacy in ipairs({ true, false }) do
    check_ramps(legacy)
    a = setup(6, 330)
    run(8.05)
    assert(power.live == 4 and power.cache == 4)
    a.rows[4].callback(menu)
    spin.callback({ value = 6 })
    lux = 0
    run(8)
    assert(power.live == 6 and a.cfg.enabled, "interrupted ramp")
    a:onFrontlightStateChanged()
    assert(a.cfg.enabled, "unchanged intensity / warmth only")
    a = setup(0, 0)
    run(3.21)
    assert(power.live == 3)
    power:setIntensity(2)
    assert(not a.cfg.enabled and disk.enabled and not queue[a.tick_cb])
    run(2)
    assert(not disk.enabled and power.live == 2 and not next(queue))
end

a = setup(0, 0)
run(3.21)
power.live = 2
run(0.3)
assert(#writes == 3 and a.cfg.enabled, "no write through lag")
power.live = 3
run(1)
assert(power.live == 6 and a.cfg.enabled)
a = setup(0, 0)
run(3.21)
power.live = 2
run(2)
assert(power.live == 2 and #writes == 3 and not disk.enabled, "persistent reversal")
a = setup(6, 330)
run(7.75)
power.live = 1
run(0.31)
assert(not a.cfg.enabled and power.live == 1)
a = setup(24, 0)
run(13)
assert(power.live == 6 and #writes == 18)
for _, levels in ipairs({ {6, 5, 0}, {0, 1, 330} }) do
    local cached, actual, ambient = unpack(levels)
    a = setup(cached, ambient)
    a:onSuspend()
    power.live = actual
    a:onResume()
    run(7)
    assert(a.cfg.enabled and power.live == cached and #writes == 1, "restore cache mismatch")
end
a = setup(6, 330, { enabled = true, ramp_down_step = 0 })
run(7.8)
assert(power.live == 0 and #writes == 1)
power.live = 6
run(1.95)
assert(a.cfg.enabled and power.live == 6)
run(1)
assert(not disk.enabled and power.live == 6)

a = setup(0, -1)
run(2)
lux = 0
run(2)
lux = nil
run(2)
assert(#writes == 0)
lux = 0
power.read_error = true
run(2)
assert(#writes == 0 and a.cfg.enabled)
power.read_error = false
run(6)
assert(power.live == 6)
a:onSuspend()
run(20)
assert(not next(queue))
power.live = 0
a:onResume()
run(0.8)
power.live = 6
run(2)
assert(a.cfg.enabled)
a:onSuspend()
a:onResume()
power:setIntensity(3)
assert(not a.cfg.enabled, "swipe before resume poll")
a:onSuspend()
assert(not disk.enabled and not next(queue))

a = setup(3, 0, {})
a.rows[1].callback(menu)
local before = flushes
local b = open(true)
assert(b.cfg.enabled and flushes == before + 1 and not queue[a.tick_cb])
b.rows[1].callback(menu)
b:onCloseWidget()
owner = a
assert(not a.cfg.enabled and not next(queue))
a.rows[1].callback(menu)
a:onFlushSettings()
assert(disk.enabled and queue[a.tick_cb])
b = open(true)
a:onCloseWidget()
assert(queue[b.tick_cb] and b.cfg.enabled)

a = setup(0, 0, { enabled = true, max_level = 0/0, poll_seconds = math.huge,
    median_window = 6, self_glow_per_level = -math.huge, dark_lux = "x" })
assert(a.cfg.max_level == 6 and a.cfg.poll_seconds == 2 and a.cfg.dark_lux == 0.2)
assert(a.cfg.median_window == 7 and a.cfg.self_glow_per_level == 0)
-- Saved tuning survives upgrades. Obsolete settings cannot enable a fallback.
have_iio = false
a = setup(6, 330, { enabled = true, lipc_fallback = true, off_lux = 1.2,
    fast_confirm_seconds = 1, poll_seconds = 1, median_window = 5 })
run(20)
assert(a.cfg.off_lux == 1.2 and a.cfg.median_window == 5)
assert(a.cfg.lipc_fallback == nil and a.cfg.fast_confirm_seconds == nil)
assert(#writes == 0 and live_workers == 0)
have_iio = true
run(11)
assert(power.live == 0 and live_workers == 1)
have_iio = false
run(10)
assert(live_workers == 0 and power.live == 0)
have_iio, lux = true, 0
run(10)
assert(a.sensor_path and power.live == 6)

-- Interrupt a conversion that would otherwise switch the light on.
local function in_flight()
    local instance = setup(0, 0, { enabled = true, median_window = 1 })
    run(1.5)
    assert(instance.deadline and live_workers == 1 and #writes == 0)
    return instance
end
a = in_flight()
power:setIntensity(4)
assert(not a.cfg.enabled and not queue[a.tick_cb] and live_workers == 0)
run(2)
assert(not disk.enabled and power.live == 4 and #writes == 1)
a = in_flight()
power.live = 4
run(2)
assert(not disk.enabled and #writes == 0)
a = in_flight()
a:onSuspend()
assert(not next(queue) and live_workers == 0)
lux = 57
a:onResume()
run(4)
assert(#writes == 0)
a = in_flight()
lux = 57
b = open(true)
assert(live_workers == 0)
run(1.5)
b:onCloseWidget()
owner = a
assert(live_workers == 0)
run(4)
assert(#writes == 0)
a = in_flight()
a.rows[1].callback(menu)
run(2)
assert(#writes == 0 and live_workers == 0 and not next(queue))

-- A slow UI callback must discard even a reply waiting in the socket.
a = in_flight()
queue[a.tick_cb] = now + 3
lux = 57
run(10)
assert(#writes == 0 and a.cfg.enabled and live_workers == 1)

for _, problem in ipairs({ "open", "send", "closed", "timeout" }) do
    fault = problem
    latency = problem == "timeout" and 3.5 or 0.87
    a = setup(0, 0, { enabled = true, median_window = 1 })
    run(4.5)
    assert(#writes == 0 and a.cfg.enabled)
    fault, latency = nil, 1.05
    run(9)
    assert(power.live == 6 and a.cfg.enabled)
end
latency = 0.87
for _, second in ipairs({1.288, 1.5, 1.656, 57}) do
    a = setup(0, 0)
    run(1.5) -- The mock captures each value when the conversion begins.
    lux = second
    run(8)
    assert(#writes == 0 and a.cfg.enabled, "single shadow switched on the light")
end

-- Only wake-up bypasses confirmation. Never race the deferred light restore.
for _, case in ipairs({{0, 0, 6}, {0, 0.85, 3}, {6, 1.5, 0}, {6, 0.2, 6}}) do
    local start, ambient, target = unpack(case)
    a = setup(start, ambient)
    a:onSuspend()
    local before_reads = sensor_reads
    a:onResume()
    run(1.19)
    assert(#writes == 0 and sensor_reads == before_reads + 1)
    run(0.02)
    assert(#writes == (start == target and 0 or 1))
    run(1.6)
    assert(power.live == target and #writes == math.abs(start - target))
end
a = setup(0, 0)
a:onSuspend()
a:onResume()
run(0.6)
power:setIntensity(5)
run(3)
assert(not disk.enabled and #writes == 1 and power.live == 5 and live_workers == 0)

-- A failed wake-up sample never counts as darkness.
a = setup(0, -1)
a:onSuspend()
a:onResume()
run(1.3)
lux = 0
run(3)
assert(#writes == 0)
run(2)
assert(power.live == 6)

-- Steady room, then two back-to-back dark conversions.
a = setup(0, 57)
local readings = sensor_reads
run(3600)
assert(sensor_reads - readings == 1242 and #writes == 0 and live_workers == 1)
if a.deadline then run(queue[a.tick_cb] - now + 0.01) end
lux = 0
run(queue[a.tick_cb] - now + 1.79)
assert(#writes == 0)
run(0.02)
assert(power.live == 1)
for _, up in ipairs({ true, false }) do
    a = setup(up and 0 or 6, up and 0 or 57)
    run(up and 2.81 or 7.71)
    assert(#writes == 1 and a.target)
    power.read_error = true
    lux = up and 57 or 0
    run(12)
    assert(#writes == 1 and not a.target)
    power.read_error = false
    run(12)
    assert(#writes == 2 and power.live == (up and 0 or 6) and a.cfg.enabled)
end
a = in_flight()
stock_auto = 1
run(2)
assert(not disk.enabled and live_workers == 0 and #writes == 0)
a = setup(6, 330)
run(3)
assert(not a.cfg.enabled and #writes == 0 and live_workers == 0)
stock_auto = 0
setup(0, 0)
run(2.81)
assert(power.live == 1)
stock_auto = 1
run(3)
assert(power.live == 1 and not disk.enabled and live_workers == 0)
stock_auto = 0

for _, legacy in ipairs({ true, false }) do
    power.legacy = legacy
    -- Failed reads, including at startup, are neither zero nor a manual change.
    for _, outage in ipairs({ 1, 30 }) do
        a = setup(6, 0)
        run(4)
        power.read_error = true
        run(outage)
        power.read_error = false
        run(8)
        assert(a.cfg.enabled and disk.enabled and power.live == 6 and #writes == 0)
        power.read_error = true
        a = setup(6, 0)
        run(outage)
        power.read_error = false
        run(8)
        assert(a.cfg.enabled and power.live == 6 and #writes == 0, "startup read failure")
    end
    -- A genuine zero, or a change made during an outage, still disables.
    for _, level in ipairs({ 0, 3 }) do
        setup(6, 0)
        run(4)
        power.read_error = level == 3
        power.live = level
        run(5)
        power.read_error = false
        run(5)
        assert(not disk.enabled and power.live == level and #writes == 0)
    end
    -- An event is immediate even while hardware reads fail.
    a = setup(6, 0)
    run(4)
    power.read_error, power.cache = true, 4
    a:onFrontlightStateChanged()
    assert(not a.cfg.enabled)
    power.read_error = false

    -- The light changes, then PowerD's own readback fails.
    for _, case in ipairs({ {0, 0, 6}, {6, 57, 0}, {1, 57, 0} }) do
        local start, ambient, target = unpack(case)
        a = setup(start, ambient)
        power.fail_write = true
        while #writes == 0 do run(0.01) end
        power.fail_write = nil
        run(5)
        power.read_error = false
        a:onFrontlightStateChanged()
        assert(a.cfg.enabled, "stale cache after a failed write")
        run(20)
        assert(a.cfg.enabled and disk.enabled and power.live == target)
    end
end
-- Without native off support, PowerD must translate the raw property itself.
native_off = false
power.lipc_handle.get_int_property = function(_, _, key)
    return key == "flAuto" and stock_auto or power.live - 1
end
function power:frontlightIntensityHW() return self.live end
a = setup(6, 57)
run(12)
assert(a.cfg.enabled and power.live == 0)

-- A late UI tick discards a finished reply without restarting the worker.
for _, resuming in ipairs({ false, true }) do
    a = setup(0, resuming and 0 or 57)
    if resuming then
        a:onSuspend()
        a:onResume()
    else
        run(8) -- Build up a history that the late reply must clear.
        assert(#a.filter.samples > 0)
    end
    while not a.deadline do run(0.01) end
    local worker, count = a.sensor, sensor_reads
    queue[a.tick_cb] = now + 3.5
    run(3.51)
    assert(a.sensor == worker and sensor_reads == count + 1 and not a.sensor_error)
    assert(#writes == 0 and #(a.filter.samples or {}) == 0)
    run(1.2)
    assert(#writes == (resuming and 1 or 0), "wake-up still acts on its first fresh reply")
end
a:onCloseWidget()
assert(not next(queue) and live_workers == 0)

-- Run the real worker loop: answer each request, then end quietly on EOF or a
-- failed read. Reading a directory fails like a socket reset.
local path = os.tmpname()
local function worker(input)
    local pipe = assert(io.popen(string.format(
        "%s '%s' autobrightness_sensor.lua --worker '%s' 2>&1", input, arg[-1], path)))
    local output = pipe:read("*a")
    pipe:close()
    return output
end
local file = assert(io.open(path, "w"))
file:write("0.184320\n")
file:close()
assert(worker("printf '\\n\\n' |") == "0.184320\n0.184320\n")
assert(worker("< .") == "", "worker reported a closed socket as an error")
os.remove(path)
assert(worker("printf '\\n' |") == "\n", "missing sensor")
print("Runtime checks passed.")
