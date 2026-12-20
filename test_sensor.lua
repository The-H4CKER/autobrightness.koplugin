-- Optional Kindle check. Run from /mnt/us/koreader with both controllers off.
require("setupkoenv")
package.path = "plugins/autobrightness.koplugin/?.lua;" .. package.path
local Curve = require("autobrightness_curve")
local Sensor = require("autobrightness_sensor")
local ffiUtil = require("ffi/util")

local path = assert(Sensor.find(), "No IIO illuminance sensor found")
print("Testing", path)
local worker = assert(Sensor.open(path), "Cannot start the sensor worker")
local function sample()
    assert(worker:request(), "Cannot request a conversion")
    for _ = 1, 60 do
        ffiUtil.usleep(50000)
        local lux, status = worker:receive()
        if status ~= "pending" then
            assert(status ~= "closed", "Sensor worker exited")
            assert(Curve.finite(lux) and lux >= 0, "Invalid or unavailable sensor reading")
            return lux
        end
    end
    error("Sensor timeout")
end

local ok, err = pcall(function()
    for i = 1, 2 do print(i, sample(), "lux") end
end)
worker:close()
assert(ok, err)
print("Sensor checks passed.")
