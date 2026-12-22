local function read_line(path)
    local f = io.open(path, "r")
    if not f then return nil end
    local line = f:read("*l")
    f:close()
    return line
end

-- The worker runs under a fresh LuaJIT, without KOReader or its open documents.
-- One newline requests one conversion. EOF ends the worker.
if ... == "--worker" then
    local path = assert(select(2, ...), "missing IIO path")
    -- Unlike io.lines(), io.read() ends quietly if the socket is reset.
    while io.read() do
        if not io.write(read_line(path) or "", "\n") or not io.flush() then break end
    end
    return
end

local ffi = require("ffi")
local ffiUtil = require("ffi/util")
local lfs = require("libs/libkoreader-lfs")
require("ffi/posix_h")
local C = ffi.C

ffi.cdef[[
    int socketpair(int, int, int, int *);
    int shutdown(int, int);
    ssize_t send(int, const void *, size_t, int);
    int execv(const char *, char *const *);
]]

local Sensor = {}
Sensor.__index = Sensor

local script = debug.getinfo(1, "S").source:sub(2)
local AF_UNIX, SOCK_STREAM = 1, 1
local MSG_DONTWAIT, MSG_NOSIGNAL = 0x40, 0x4000

-- Checking the file metadata avoids triggering an IIO conversion during startup.
function Sensor.find()
    local base = "/sys/bus/iio/devices"
    local ok, iter, dir = pcall(lfs.dir, base)
    if not ok then return nil end
    local preferred, other
    for entry in iter, dir do
        if entry:match("^iio:device%d+$") then
            local path = base .. "/" .. entry
            local input = path .. "/in_illuminance_input"
            if lfs.attributes(input, "mode") == "file" then
                local chip = (read_line(path .. "/name") or ""):lower()
                if chip:find("opt3001", 1, true) then
                    preferred = preferred or input
                else
                    other = other or input
                end
            end
        end
    end
    return preferred or other
end

local function launch(fd, path)
    if C.dup2(fd, 0) < 0 or C.dup2(fd, 1) < 0 then return end
    -- Release inherited files, including the other end of our socket.
    local inherited = {}
    for name in lfs.dir("/proc/self/fd") do
        local n = tonumber(name)
        if n and n > 2 then inherited[#inherited + 1] = n end
    end
    for _, n in ipairs(inherited) do C.close(n) end
    local argv = ffi.new("const char *[5]", "luajit", script, "--worker", path, nil)
    C.execv("/proc/self/exe", ffi.cast("char **", argv))
end

function Sensor.open(path)
    local pair = ffi.new("int[2]")
    if C.socketpair(AF_UNIX, SOCK_STREAM + C.SOCK_CLOEXEC, 0, pair) ~= 0 then return end
    local parent, child = pair[0], pair[1]
    -- KOReader's double fork reaps the launcher and lets init reap the worker.
    local pid = ffiUtil.runInSubProcess(function() launch(child, path) end, false, true)
    C.close(child)
    if not pid then
        C.close(parent)
        return
    end
    return setmetatable({ fd = parent, buf = ffi.new("char[64]") }, Sensor)
end

function Sensor:request()
    self.line = ""
    return C.send(self.fd, "\n", 1, MSG_DONTWAIT + MSG_NOSIGNAL) == 1
end

function Sensor:receive()
    local n = C.recv(self.fd, self.buf, 64, MSG_DONTWAIT)
    if n < 0 and (ffi.errno() == C.EAGAIN or ffi.errno() == C.EINTR) then
        return nil, "pending"
    end
    if n <= 0 then return nil, "closed" end
    self.line = self.line .. ffi.string(self.buf, n)
    if self.line:sub(-1) == "\n" then return tonumber(self.line) end
    if #self.line >= 64 then return nil, "closed" end
    return nil, "pending"
end

function Sensor:close()
    C.shutdown(self.fd, 2)
    C.close(self.fd)
end

return Sensor
