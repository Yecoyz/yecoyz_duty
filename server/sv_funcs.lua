local function DecodeJson(value)
    if (type(value) ~= "string") or (value == "") then return {} end
    local ok, result = pcall(json.decode, value)
    if (not ok) or (type(result) ~= "table") then return {} end
    return result
end

local function GetDutyRow(identifier)
    return MySQL.single.await("SELECT `history`, `jobs` FROM `yecoyz_duty` WHERE `identifier` = ? LIMIT 1", {
        identifier
    })
end

function HasAllowedJob(jobName)
    for i = 1, #Config.Jobs do
        if (jobName == Config.Jobs[i]) then
            return true
        end
    end
    return false
end

function IsOnShift(source)
    local dutyData = Cache.DutyData[source]
    return (dutyData ~= nil) and (dutyData.startTime ~= nil)
end

function FormatDutyTime(startTime)
    if (not startTime) then return "N/A" end
    local elapsedSeconds = os.time() - startTime
    return string.format("%d h, %d m", math.floor(elapsedSeconds / 3600), math.floor((elapsedSeconds % 3600) / 60))
end

-- The stored multiplier for one job, minus the hourly loss since that job's last shift.
function GetMultiplier(identifier, jobName)
    if (not Config.MultiplierSettings.Multiplier[jobName]) then return 1.0 end

    local row = GetDutyRow(identifier)
    local jobData = row and DecodeJson(row.jobs)[jobName]
    if (not jobData) then return 1.0 end

    local multiplier = tonumber(jobData.multiplier) or 1.0
    local offDuty = tonumber(jobData.offDuty)

    if (offDuty) then
        local hoursPassed = (os.time() - offDuty) / 3600
        if (hoursPassed >= 1) then
            multiplier = multiplier - (Config.MultiplierSettings.Hourlyloss * hoursPassed)
        end
    end

    return math.max(1.0, multiplier)
end

local function GetShiftMultiplier(dutyData, now)
    local settings = Config.MultiplierSettings.Multiplier[dutyData.job]
    if (not settings) then return 1.0 end

    local hoursOnDuty = (now - dutyData.startTime) / 3600
    local multiplier = (dutyData.multiplier or 1.0) + (hoursOnDuty * settings.increasePerHour)

    return math.min(multiplier, settings.maxMultiplier)
end

function CalculateSalaryMultiplier(source)
    if (not Config.MultiplierSettings.SalaryMultiplier) then return 1.0 end
    if (not IsOnShift(source)) then return 1.0 end

    local dutyData = Cache.DutyData[source]
    -- The bonus only counts for the job the shift was started in.
    if (GetPlayerJob(source) ~= dutyData.job) then return 1.0 end

    return GetShiftMultiplier(dutyData, os.time())
end

function StartDuty(source)
    local jobName = GetPlayerJob(source)
    if (not jobName) or (not HasAllowedJob(jobName)) then return false end

    if (IsOnShift(source)) then
        if (Cache.DutyData[source].job == jobName) then return true end
        StopDuty(source)
    end

    local identifier = GetIdentifier(source)
    if (not identifier) then return false end

    local identity = GetFalseIdentity(identifier, jobName)
    Cache.DutyData[source] = {
        personnummer = identity and identity.personnummer or nil,
        onDuty = true,
        startTime = os.time(),
        identifier = identifier,
        job = jobName,
        jobLabel = GetPlayerJobLabel(source) or jobName,
        multiplier = GetMultiplier(identifier, jobName),
    }
    return true
end

local function SaveShift(dutyData, endTime)
    local shift = {
        job = dutyData.job,
        jobLabel = dutyData.jobLabel,
        startTime = dutyData.startTime,
        endTime = endTime,
        startTimeFormatted = os.date("%Y-%m-%d %H:%M:%S", dutyData.startTime),
        endTimeFormatted = os.date("%Y-%m-%d %H:%M:%S", endTime),
        duration = endTime - dutyData.startTime,
        personnummer = dutyData.personnummer, -- only a false identity's shifts, see sv_player.lua
    }

    local row = GetDutyRow(dutyData.identifier)
    local history = row and DecodeJson(row.history) or {}
    local jobs = row and DecodeJson(row.jobs) or {}

    history[#history + 1] = shift
    jobs[dutyData.job] = {
        multiplier = GetShiftMultiplier(dutyData, endTime),
        offDuty = endTime,
    }

    if (not row) then
        local inserted = MySQL.insert.await("INSERT INTO `yecoyz_duty` (`identifier`, `history`, `jobs`) VALUES (?, ?, ?)", {
            dutyData.identifier, json.encode(history), json.encode(jobs)
        })
        return inserted ~= nil
    end

    local updated = MySQL.update.await("UPDATE `yecoyz_duty` SET `history` = ?, `jobs` = ? WHERE `identifier` = ?", {
        json.encode(history), json.encode(jobs), dutyData.identifier
    })
    return updated ~= nil
end

function StopDuty(source)
    if (not IsOnShift(source)) then return false end

    -- Clear the cache before saving so the same shift can't be saved twice.
    local dutyData = Cache.DutyData[source]
    Cache.DutyData[source] = nil

    return SaveShift(dutyData, os.time())
end

Core.Callback.Register("yecoyz_duty:startDuty", function(source)
    return StartDuty(source)
end)

Core.Callback.Register("yecoyz_duty:stopDuty", function(source)
    return StopDuty(source)
end)

-- Kept for scripts that call it, shifts are now saved when duty stops.
Core.Callback.Register("yecoyz_duty:updateHistory", function()
    return true
end)

local function GetOwnHistory(source)
    local identifier = GetIdentifier(source)
    if (not identifier) then return {} end

    local row = GetDutyRow(identifier)
    if (not row) then return {} end

    return DecodeJson(row.history)
end

Core.Callback.Register("yecoyz_duty:getHistory", GetOwnHistory)

-- Who is on duty first, then the rest of the staff.
local function GetWorkerList(jobName)
    local active, employees = AwaitAll({ GetActiveWorkers, GetAllEmployees }, function(read)
        return ForClient(read(jobName), jobName)
    end)
    local workers, listed = active or {}, {}
    for i = 1, #workers do
        listed[workers[i].identifier] = true
    end

    for _, employee in ipairs(employees or {}) do
        if (not listed[employee.identifier]) then
            listed[employee.identifier] = true
            workers[#workers + 1] = {
                identifier = employee.identifier,
                name = ("%s %s"):format(employee.firstname or "", employee.lastname or ""),
                job = employee.job,
                grade = employee.job_grade,
                phone = employee.phone_number or "Unknown",
                online = false
            }
        end
    end

    return workers
end

-- Everything the duty UI shows, in one answer: a request per part made the menu slow to open.
-- The job is read here, so a client can't ask for another job's staff. nil when it isn't in Config.Jobs.
Core.Callback.Register("yecoyz_duty:getDutyData", function(source)
    local job = Core.GetJob(source)
    if (not job) or (not HasAllowedJob(job.name)) then return nil end

    local workers, shifts = AwaitAll({
        function() return GetWorkerList(job.name) end,
        function() return GetOwnHistory(source) end,
    }, function(read) return read() end)

    local isOnDuty = GetPlayerOnDuty(source) == true
    local dutyData = Cache.DutyData[source]
    local settings = Config.HistoryManagement
    return {
        character = {
            name = GetFullName(source),
            job = job.label,
            jobName = job.name,
            grade = job.gradeLabel,
            isOnDuty = isOnDuty,
            dutyStarted = isOnDuty and dutyData and dutyData.startTime or nil,
            isBoss = GetBossPermission(source)
        },
        historyManagement = {
            edit = settings.AllowEdit == true,
            remove = settings.AllowRemove == true,
            maxHours = settings.MaxShiftHours,
        },
        workers = workers or {},
        shifts = shifts or {}
    }
end)

-- Old shifts only have the formatted date, so read the start time from that.
local function ShiftStartTime(shift)
    if (tonumber(shift.startTime)) then return tonumber(shift.startTime) end
    if (type(shift.startTimeFormatted) ~= "string") then return nil end

    local year, month, day, hour, min, sec = shift.startTimeFormatted:match("^(%d+)-(%d+)-(%d+) (%d+):(%d+):(%d+)$")
    if (not year) then return nil end
    return os.time({
        year = tonumber(year), month = tonumber(month), day = tonumber(day),
        hour = tonumber(hour), min = tonumber(min), sec = tonumber(sec),
    })
end

-- Whether a shift was worked in the job, under the name the employee has it with now.
---@param personnummer? string From GetShiftTag.
local function IsWorkersShift(shift, jobName, personnummer)
    if (shift.job ~= nil) and (shift.job ~= jobName) then return false end
    return shift.personnummer == personnummer
end

-- The false identity the employee's shifts in the job are tagged with, or nil.
local function GetShiftTag(identifier, jobName)
    local identity = GetFalseIdentity(identifier, jobName)
    return identity and identity.personnummer or nil
end

-- Bosses only see the shifts worked in their own job. Old shifts saved before
-- multijob support have no job and are still shown.
local function GetJobShifts(identifier, jobName, editable)
    local row = GetDutyRow(identifier)
    if (not row) then return {} end

    local shifts = {}
    local tag = GetShiftTag(identifier, jobName)
    for index, shift in ipairs(DecodeJson(row.history)) do
        if (IsWorkersShift(shift, jobName, tag)) then
            shift.personnummer = nil
            -- Index and start time point at the shift in the saved history, so the boss can edit it.
            shift.index = index
            shift.key = ShiftStartTime(shift)
            shift.editable = editable and (shift.key ~= nil)
            shifts[#shifts + 1] = shift
        end
    end

    return shifts
end

local function CanManageHistory(source, identifier)
    if (not GetBossPermission(source)) then return false end
    if (Config.HistoryManagement.AllowSelfEdit) then return true end
    return GetIdentifier(source) ~= identifier
end

local function GetWorkerShifts(source, identifier)
    if (type(identifier) ~= "string") or (not GetBossPermission(source)) then return {} end

    local settings = Config.HistoryManagement
    local editable = (settings.AllowEdit or settings.AllowRemove) and CanManageHistory(source, identifier)
    return GetJobShifts(identifier, GetPlayerJob(source), editable == true)
end

Core.Callback.Register("yecoyz_duty:getEmployeHistory", function(source, key)
    return GetWorkerShifts(source, IdentifierFromClient(source, key))
end)

local function LogHistoryChange(source, identifier, text)
    if (not Config.HistoryManagement.Log) then return end
    print(("^3[yecoyz_duty] %s (%s) %s for %s.^7"):format(GetFullName(source), GetIdentifier(source) or "?", text, identifier))
end

-- Edits or removes one shift. `key` (the start time) has to match the saved shift, so a shift that
-- moved in the history (new shift saved, another one removed) is never changed by mistake.
local function ChangeShift(source, data, action)
    if (type(data) ~= "table") or (type(data.identifier) ~= "string") then return { success = false } end

    local identifier = data.identifier
    if (not CanManageHistory(source, identifier)) then return { success = false } end

    local jobName = GetPlayerJob(source)
    local row = GetDutyRow(identifier)
    if (not row) then return { success = false } end

    local history = DecodeJson(row.history)
    local index = tonumber(data.index)
    local shift = index and history[index]
    if (not shift) or (not IsWorkersShift(shift, jobName, GetShiftTag(identifier, jobName))) then return { success = false } end

    local startTime = ShiftStartTime(shift)
    if (not startTime) or (tonumber(data.key) ~= startTime) then return { success = false } end

    local oldDuration = tonumber(shift.duration) or 0

    if (action == "remove") then
        table.remove(history, index)
        LogHistoryChange(source, identifier, ("removed a shift (%s, %d minutes)"):format(shift.job or "no job", math.floor(oldDuration / 60)))
    else
        local duration = math.floor(tonumber(data.duration) or 0)
        if (duration < 60) or (duration > Config.HistoryManagement.MaxShiftHours * 3600) then
            return { success = false }
        end

        shift.duration = duration
        shift.startTime = startTime
        shift.endTime = startTime + duration
        shift.endTimeFormatted = os.date("%Y-%m-%d %H:%M:%S", shift.endTime)
        -- Keep the first worked time so the change can always be seen.
        shift.edited = {
            by = GetFullName(source),
            at = os.time(),
            originalDuration = (shift.edited and shift.edited.originalDuration) or oldDuration,
        }
        LogHistoryChange(source, identifier, ("changed a shift (%s) from %d to %d minutes"):format(shift.job or "no job", math.floor(oldDuration / 60), math.floor(duration / 60)))
    end

    local updated = MySQL.update.await("UPDATE `yecoyz_duty` SET `history` = ? WHERE `identifier` = ?", {
        json.encode(history), identifier
    })
    if (not updated) then return { success = false } end

    return { success = true, shifts = GetJobShifts(identifier, jobName, true) }
end

local function EditShift(source, data)
    if (not Config.HistoryManagement.AllowEdit) then return { success = false } end
    return ChangeShift(source, data, "edit")
end

local function RemoveShift(source, data)
    if (not Config.HistoryManagement.AllowRemove) then return { success = false } end
    return ChangeShift(source, data, "remove")
end

-- From a client, which points at the employee with the key it got.
local function FromClient(handler)
    return function(source, data)
        if (type(data) ~= "table") then return { success = false } end
        data.identifier = IdentifierFromClient(source, data.identifier)
        return handler(source, data)
    end
end

Core.Callback.Register("yecoyz_duty:editShift", FromClient(EditShift))
Core.Callback.Register("yecoyz_duty:removeShift", FromClient(RemoveShift))

Core.Callback.Register("yecoyz_duty:getStandaloneDuty", function(source)
    return GetPlayerOnDuty(source)
end)

exports("GetDutyState", function(source)
    return GetPlayerOnDuty(source)
end)

-- Jobs outside Config.Jobs are never on duty here, so paycheck code uses this to leave them alone.
---@param jobName string
---@return boolean
exports("IsDutyJob", function(jobName)
    if (type(jobName) ~= "string") then return false end
    return UsesFrameworkDuty() or HasAllowedJob(jobName)
end)

exports("GetSalaryMultiplier", function(source)
    return CalculateSalaryMultiplier(source)
end)

exports("GetOffDutyPayInfo", function()
    local offDutyInfo = {
        offDutyPay = Config.OffDutySettings.PayOffDuty,
        multiplier  = Config.OffDutySettings.OffDutyMultiplier,
    }
    return offDutyInfo
end)

-- For another script that shows duty its own way (yecoyz_phone does). Server side only. The player's job is always
-- read here, and the boss has the same rights as in /duty.

-- The salary bonus of a player's own job right now, or nil when the job has none.
local function GetBonus(source, identifier, jobName)
    local settings = Config.MultiplierSettings.Multiplier[jobName]
    if (not Config.MultiplierSettings.SalaryMultiplier) or (not settings) then return nil end

    local dutyData = Cache.DutyData[source]
    local current = (IsOnShift(source)) and (dutyData.job == jobName) and GetShiftMultiplier(dutyData, os.time())
        or math.min(GetMultiplier(identifier, jobName), settings.maxMultiplier)
    return { current = current, perHour = settings.increasePerHour, max = settings.maxMultiplier }
end

-- A player's own job: the shift they are on, the bonus and the shifts they worked in it. nil when the job isn't in
-- Config.Jobs. startedAt and the shifts' times are in seconds (os.time).
---@param source number
---@return { job: string, label: string, grade: string, isBoss: boolean, onDuty: boolean, startedAt: number?, bonus: { current: number, perHour: number, max: number }?, manage: { edit: boolean, remove: boolean, maxHours: number }, shifts: table[] }?
exports("GetOverview", function(source)
    local job = Core.GetJob(source)
    local identifier = GetIdentifier(source)
    if (not job) or (not identifier) or (not HasAllowedJob(job.name)) then return nil end

    local dutyData = Cache.DutyData[source]
    local settings = Config.HistoryManagement
    return {
        job = job.name,
        label = job.label,
        grade = job.gradeLabel,
        isBoss = GetBossPermission(source),
        onDuty = GetPlayerOnDuty(source) == true,
        startedAt = dutyData and (dutyData.job == job.name) and dutyData.startTime or nil,
        bonus = GetBonus(source, identifier, job.name),
        manage = { edit = settings.AllowEdit == true, remove = settings.AllowRemove == true, maxHours = settings.MaxShiftHours },
        shifts = GetJobShifts(identifier, job.name, false),
    }
end)

-- The staff lists are read from the database at most twice a minute per job; who is online and on duty is always live.
local STAFF_SECONDS = 30
local staffCache = {}

-- Everyone in the player's own job, or an empty list when it isn't in Config.Jobs. No phone numbers.
---@param source number
---@return { identifier: string, name: string, grade: string, state: "duty"|"online"|"away" }[]
exports("GetStaff", function(source)
    local jobName = GetPlayerJob(source)
    if (not jobName) or (not HasAllowedJob(jobName)) then return {} end

    local now = os.time()
    local cached = staffCache[jobName]
    if (not cached) or (now - cached.at >= STAFF_SECONDS) then
        cached = { at = now, list = GetAllEmployees(jobName, true) }
        staffCache[jobName] = cached
    end

    local staff, listed = {}, {}
    for _, src in ipairs(Core.GetPlayersByJob(jobName)) do
        local identifier = GetIdentifier(src)
        if (identifier) and (not listed[identifier]) then
            listed[identifier] = true
            local job = Core.GetJob(src) or {}
            staff[#staff + 1] = {
                identifier = identifier,
                name = GetFullName(src),
                grade = job.gradeLabel or "",
                state = GetPlayerOnDuty(src) and "duty" or "online",
            }
        end
    end

    for i = 1, #cached.list do
        local employee = cached.list[i]
        if (not listed[employee.identifier]) then
            listed[employee.identifier] = true
            staff[#staff + 1] = {
                identifier = employee.identifier,
                name = ("%s %s"):format(employee.firstname or "", employee.lastname or ""),
                grade = employee.job_grade or "",
                state = "away",
            }
        end
    end

    return staff
end)

-- The player clocks in or out of their own job. Nothing happens for a job outside Config.Jobs.
---@param source number
---@param status boolean
---@return { onDuty: boolean, dutyStarted: number? }
exports("SetOwnDuty", SetOwnDuty)

-- One worker's shifts in the job `source` is the boss of. Empty for anyone else.
---@param source number
---@param identifier string
---@return table[] shifts { index, key, duration, editable, edited? ... }
exports("GetWorkerShifts", GetWorkerShifts)

-- The boss changes how long a shift was, or removes it. index and key are the ones GetWorkerShifts gave.
---@param source number
---@param data { identifier: string, index: number, key: number, duration?: number }
---@return { success: boolean, shifts: table[]? }
exports("EditShift", EditShift)
exports("RemoveShift", RemoveShift)
