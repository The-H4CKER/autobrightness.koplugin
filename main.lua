local Curve = require("autobrightness_curve")
local DataStorage = require("datastorage")
local Device = require("device")
local LuaSettings = require("luasettings")
local Sensor = require("autobrightness_sensor")
local SpinWidget = require("ui/widget/spinwidget")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local logger = require("logger")
local time = require("ui/time")
local _ = require("gettext")
local T = require("ffi/util").template

local AutoBrightness = WidgetContainer:extend{ name = "autobrightness" }
local owners = {}

local defaults = {
    enabled = false,
    dark_lux = 0.2,
    off_lux = 1.5,
    max_level = 6,
    hysteresis_lux = 0.2,
    self_glow_per_level = 0,
    curve_mode = "linear",
    poll_seconds = 2,
    median_window = 3,
    fast_dark = true,
    ramp_up_step = 0.2,
    ramp_down_step = 0.30,
}

local function load_config(settings, hw_max)
    local cfg = {}
    for key, default in pairs(defaults) do
        local v = settings:readSetting(key)
        if type(v) ~= type(default) or (type(v) == "number" and not Curve.finite(v)) then
            v = default
        end
        cfg[key] = v
    end
    cfg.dark_lux, cfg.off_lux = Curve.normalize_thresholds(cfg.dark_lux, cfg.off_lux)
    cfg.max_level = Curve.clamp(math.floor(cfg.max_level), 1, hw_max)
    cfg.hysteresis_lux = Curve.clamp(cfg.hysteresis_lux, 0, 50)
    cfg.self_glow_per_level = math.max(0, cfg.self_glow_per_level)
    if cfg.curve_mode ~= "log" then cfg.curve_mode = "linear" end
    cfg.poll_seconds = Curve.clamp(math.floor(cfg.poll_seconds), 1, 30)
    local window = Curve.clamp(math.floor(cfg.median_window), 1, 9)
    cfg.median_window = window % 2 == 0 and window + 1 or window
    cfg.ramp_up_step = Curve.clamp(cfg.ramp_up_step, 0, 2)
    cfg.ramp_down_step = Curve.clamp(cfg.ramp_down_step, 0, 2)
    return cfg
end

function AutoBrightness:closeSensor()
    if self.sensor then self.sensor:close() end
    self.sensor, self.deadline = nil, nil
end

-- Newer PowerD versions report a failed read as zero. With native off support,
-- flIntensity uses PowerD's scale, so read it directly to keep failures distinct.
local function read_intensity(p)
    if p.lipc_handle and Device:canTurnFrontlightOff() then
        return p.lipc_handle:get_int_property("com.lab126.powerd", "flIntensity")
    end
    return (p.frontlightIntensityHW or p.frontlightIntensity)(p)
end

function AutoBrightness:readLevel()
    local ok, value = pcall(read_intensity, self.powerd)
    if ok and Curve.finite(value) and value >= 0 and value <= self.hw_max then
        return math.floor(value + 0.5)
    end
end

function AutoBrightness:save(key, value)
    self.cfg[key] = value
    self.settings:saveSetting(key, value)
    self.dirty = true
    UIManager:unschedule(self.flush_cb)
    UIManager:scheduleIn(0.5, self.flush_cb)
end

function AutoBrightness:flush()
    if not self.dirty then return end
    UIManager:unschedule(self.flush_cb)
    self.settings:flush()
    self.dirty = false
end

function AutoBrightness:active()
    return owners[#owners] == self and not self.suspended and self.cfg.enabled
end

function AutoBrightness:schedule(delay)
    if not self:active() then return end
    UIManager:unschedule(self.tick_cb)
    UIManager:scheduleIn(delay, self.tick_cb)
end

function AutoBrightness:stop()
    UIManager:unschedule(self.tick_cb)
    self:closeSensor()
    self.filter = {}
    self.target, self.expected, self.previous = nil, nil, nil
    self.cached, self.waking = nil, nil
end

function AutoBrightness:start(delay, resuming)
    self:stop()
    if not self:active() then return end
    if self:disableIfStockAuto() then return end
    self.cached = self.powerd:frontlightIntensity()
    self.waking = resuming
    if not resuming then self.expected = self:readLevel() end
    self:schedule(delay)
end

function AutoBrightness:takeOwnership()
    self.settings = LuaSettings:open(DataStorage:getSettingsDir() .. "/autobrightness.lua")
    self.cfg = load_config(self.settings, self.hw_max)
    self:start(1)
end

function AutoBrightness:init()
    if not Device:hasFrontlight() then return end
    self.powerd = Device:getPowerDevice()
    if not self.powerd then return end
    self.sensor_path = Sensor.find()
    if not self.sensor_path and not Device:isKindle() then return end
    logger.info("autobrightness: sensor", self.sensor_path or "no IIO sensor")
    local max = self.powerd.fl_max
    self.hw_max = Curve.finite(max) and max >= 1 and math.floor(max) or 24
    self.tick_cb = function() self:tick() end
    self.flush_cb = function() self:flush() end

    local previous = owners[#owners]
    if previous then
        previous:stop()
        previous:flush()
    end
    owners[#owners + 1] = self
    self:takeOwnership()
    if self.ui and self.ui.menu then self.ui.menu:registerToMainMenu(self) end
end

function AutoBrightness:onFlushSettings()
    self:flush()
end

function AutoBrightness:onSuspend()
    if not self.cfg then return end
    self.suspended = true
    self:stop()
    self:flush()
end

function AutoBrightness:onResume()
    if not self.cfg then return end
    self.suspended = false
    if owners[#owners] == self then self:start(0.1, true) end
end

function AutoBrightness:onCloseWidget()
    if not self.cfg then return end
    self:stop()
    self:flush()
    local was_owner = owners[#owners] == self
    for i = #owners, 1, -1 do
        if owners[i] == self then
            table.remove(owners, i)
            break
        end
    end
    if was_owner and #owners > 0 then owners[#owners]:takeOwnership() end
end

function AutoBrightness:disableForManualChange()
    self:stop()
    self:save("enabled", false)
    logger.info("autobrightness: manual brightness change detected, disabled")
end

-- PowerD also broadcasts warmth changes. Only a changed intensity is an override.
function AutoBrightness:onFrontlightStateChanged()
    if not self:active() or self.writing or self.cached == nil then return end
    if self.powerd:frontlightIntensity() ~= self.cached then
        self:disableForManualChange()
    end
end

local function write_level(p, level, final)
    local changed
    if level == 0 then
        changed = p:turnOffFrontlight()
    else
        -- Keep swipe calculations and interrupted ramps in sync with PowerD.
        -- Older builds ignore the optional no_broadcast argument.
        local was_off = not p:isFrontlightOn()
        changed = p:setIntensity(level, not final and not was_off)
        if was_off and not p:isFrontlightOn() then p:turnOnFrontlight() end
    end
    -- After a firmware restore the cache may already equal the target while
    -- the hardware differs. Repair only that skipped write, never normal steps.
    if changed == false and p:frontlightIntensity() == level and p.setIntensityHW then
        p:setIntensityHW(level)
    end
end

function AutoBrightness:disableIfStockAuto()
    local handle = self.powerd.lipc_handle
    if not handle then return false end
    local ok, auto = pcall(handle.get_int_property, handle, "com.lab126.powerd", "flAuto")
    if ok and auto == 1 then
        self:stop()
        self:save("enabled", false)
        logger.info("autobrightness: Kindle Auto Brightness is active, disabled")
        return true
    end
    return false
end

function AutoBrightness:advance(current)
    if self:disableIfStockAuto() then return end
    local cfg, target = self.cfg, self.target
    local delay = target > current and cfg.ramp_up_step or cfg.ramp_down_step
    local level = delay == 0 and target or Curve.next_ramp_step(current, target)
    local final = level == target

    self.writing = true
    local ok, err = pcall(write_level, self.powerd, level, final)
    self.writing = false
    if not ok then
        logger.warn("autobrightness: frontlight write failed", err)
        -- The light may have changed before the error. Accept the next readback.
        self.cached = self.powerd:frontlightIntensity()
        self.target, self.expected = nil, nil
        self.filter = {}
        self:schedule(self.cfg.poll_seconds)
        return
    end

    self.cached = self.powerd:frontlightIntensity()
    self.previous, self.expected = current, level
    if final then
        self.target = nil
        self.filter = {}
        delay = self.cfg.poll_seconds
    end
    self.settle_until = time.now() + time.s(math.max(1, delay + 0.25))
    self:schedule(delay)
end

function AutoBrightness:checkLevel()
    local current = self:readLevel()
    if not current then
        -- Recompute from fresh light measurements when PowerD recovers.
        self.target = nil
        self.filter = {}
        self:schedule(self.cfg.poll_seconds)
        return
    end
    if self.expected and current ~= self.expected then
        -- Never write through a possible swipe while waiting for hardware readback.
        if current == self.previous and time.now() < self.settle_until then
            self:schedule(0.1)
        else
            self:disableForManualChange()
        end
        return
    end
    self.expected, self.previous = current, nil
    return current
end

function AutoBrightness:sensorFailed()
    self:closeSensor()
    self.filter = {}
    self.sensor_path, self.waking = nil, nil
    if not self.sensor_error then
        logger.warn("autobrightness: sensor unavailable, retrying")
        self.sensor_error = true
    end
    if not self:disableIfStockAuto() then
        self:schedule(math.max(5, self.cfg.poll_seconds))
    end
end

function AutoBrightness:requestSample()
    self.sensor_path = self.sensor_path or Sensor.find()
    if not self.sensor_path then return self:sensorFailed() end
    self.sensor = self.sensor or Sensor.open(self.sensor_path)
    if not self.sensor or not self.sensor:request() then return self:sensorFailed() end

    self.deadline = time.now() + time.s(3)
    -- Overlap the measured 0.87 s conversion with Kindle's deferred restore.
    self:schedule(self.waking and 1.1 or 0.9)
end

function AutoBrightness:tick()
    if not self:active() then return end
    if self.target then
        local current = self:checkLevel()
        if current then self:advance(current) end
        return
    end
    if not self.deadline then
        if self.previous and not self:checkLevel() then return end
        return self:requestSample()
    end

    local late = time.now() >= self.deadline
    local lux, status = self.sensor:receive()
    if status == "closed" or (late and status == "pending") then return self:sensorFailed() end
    if status == "pending" then return self:schedule(0.1) end
    if late then
        -- The UI was busy, not the sensor. Discard the stale reply.
        self.filter = {}
        return self:requestSample()
    end
    local waking = self.waking
    self.deadline, self.waking = nil, nil
    if not Curve.finite(lux) or lux < 0 then
        if Sensor.find() ~= self.sensor_path then return self:sensorFailed() end
        if self:disableIfStockAuto() then return end
    else
        self.sensor_error = nil
    end

    -- Recheck after the conversion so a manual adjustment always wins.
    local current = self:checkLevel()
    if not current then return end
    local target, info = Curve.step(self.filter, lux, current, self.cfg, waking)
    if target and target ~= current then
        logger.dbg("autobrightness: lux", info.effective_lux, "level", current, "->", target)
        self.target = target
        self:advance(current)
    elseif info.fast_confirm then
        self:requestSample()
    else
        self:schedule(self.cfg.poll_seconds)
    end
end

local function insert_before_autowarmth(is_reader)
    local order = require(is_reader and "ui/elements/reader_menu_order"
        or "ui/elements/filemanager_menu_order")
    if not order.screen then return end
    local index
    for i, key in ipairs(order.screen) do
        if key == "autobrightness" then return end
        if key == "autowarmth" then index = i end
    end
    if index then table.insert(order.screen, index, "autobrightness") end
end

function AutoBrightness:edit(menu, key, title, lo, hi)
    local lux = key ~= "max_level"
    UIManager:show(SpinWidget:new{
        title_text = title,
        value = self.cfg[key],
        value_min = lo,
        value_max = hi,
        value_step = lux and 0.1 or 1,
        value_hold_step = lux and 0.5 or 4,
        precision = lux and "%.1f" or "%d",
        unit = lux and "lux" or nil,
        callback = function(spin)
            if owners[#owners] ~= self or not Curve.finite(spin.value) then return end
            local value = Curve.clamp(spin.value, lo, hi)
            value = lux and Curve.tenths(value) / 10 or math.floor(value + 0.5)
            self:save(key, value)
            self:start(0.3)
            if menu then menu:updateItems() end
        end,
    })
end

function AutoBrightness:addToMainMenu(menu_items)
    insert_before_autowarmth(self.ui and self.ui.document ~= nil)
    local function is_active() return self.cfg.enabled end

    menu_items.autobrightness = {
        text = _("Auto brightness"),
        sorting_hint = "screen",
        checked_func = is_active,
        sub_item_table = {
            {
                text = _("Activate"),
                separator = true,
                checked_func = is_active,
                keep_menu_open = true,
                no_refresh_on_check = true, -- v2025.04
                check_callback_updates_menu = true,
                callback = function(menu)
                    if owners[#owners] ~= self then return end
                    self:save("enabled", not self.cfg.enabled)
                    self:start(0.25)
                    if menu then menu:updateItems() end
                end,
            },
            {
                text_func = function()
                    return T(_("Lower threshold: %1 lux"), string.format("%.1f", self.cfg.dark_lux))
                end,
                enabled_func = is_active,
                keep_menu_open = true,
                callback = function(menu)
                    local hi = math.min(10, (Curve.tenths(self.cfg.off_lux) - 1) / 10)
                    self:edit(menu, "dark_lux", _("Lower threshold"), 0, hi)
                end,
            },
            {
                text_func = function()
                    return T(_("Upper threshold: %1 lux"), string.format("%.1f", self.cfg.off_lux))
                end,
                enabled_func = is_active,
                keep_menu_open = true,
                callback = function(menu)
                    local lo = (Curve.tenths(self.cfg.dark_lux) + 1) / 10
                    self:edit(menu, "off_lux", _("Upper threshold"), lo, 50)
                end,
            },
            {
                text_func = function() return T(_("Maximum brightness: %1"), self.cfg.max_level) end,
                enabled_func = is_active,
                keep_menu_open = true,
                callback = function(menu)
                    self:edit(menu, "max_level", _("Maximum brightness"), 1, self.hw_max)
                end,
            },
        },
    }
end

return AutoBrightness
