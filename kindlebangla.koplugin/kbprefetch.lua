--[[--
Background prefetching.

Runs a list of jobs in a forked process so the UI never waits on the
network. Jobs only fill KBApi's disk cache; the UI picks results up from
there. Only one prefetch runs at a time: starting a new one kills the old
one (everything it already cached stays cached).
]]

local UIManager = require("ui/uimanager")
local ffiutil = require("ffi/util")
local logger = require("logger")

local KBApi = require("kbapi")

local POLL_INTERVAL = 1 -- seconds

local Prefetch = {
    pid = nil,
    dead = {},  -- killed pids still to be reaped
    poll_id = 0,
}

function Prefetch:reap()
    for i = #self.dead, 1, -1 do
        if ffiutil.isSubProcessDone(self.dead[i]) then
            table.remove(self.dead, i)
        end
    end
end

function Prefetch:stop()
    self.poll_id = self.poll_id + 1 -- cancels the running poll loop
    if self.pid then
        if not ffiutil.isSubProcessDone(self.pid) then
            ffiutil.terminateSubProcess(self.pid)
            table.insert(self.dead, self.pid)
        end
        self.pid = nil
    end
    self:reap()
end

-- jobs: array of functions run in order in the child process.
-- on_progress(done): called in the UI every POLL_INTERVAL while running
-- and once with done = true at the end. A superseded run's callback is
-- cancelled without done = true; no callback fires for an empty job list.
function Prefetch:start(jobs, on_progress)
    self:stop()
    if #jobs == 0 then return end
    local pid, err = ffiutil.runInSubProcess(function(child_pid)
        KBApi.tmp_suffix = "." .. tostring(child_pid)
        KBApi.before_network = nil -- don't let the child kill itself
        KBApi.no_network = false
        for _i, job in ipairs(jobs) do
            local ok, e = pcall(job)
            if not ok then logger.dbg("KindleBangla prefetch job failed:", e) end
        end
    end)
    if not pid then
        logger.warn("KindleBangla: cannot start prefetch:", err)
        return
    end
    self.pid = pid
    local id = self.poll_id
    local function poll()
        if id ~= self.poll_id then return end
        local done = ffiutil.isSubProcessDone(pid)
        if done then self.pid = nil end
        if on_progress then
            local ok, e = pcall(on_progress, done)
            if not ok then logger.warn("KindleBangla prefetch progress:", e) end
        end
        if not done then UIManager:scheduleIn(POLL_INTERVAL, poll) end
    end
    UIManager:scheduleIn(POLL_INTERVAL, poll)
end

return Prefetch
