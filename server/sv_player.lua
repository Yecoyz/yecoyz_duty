-- Player, job and employee lookups for duty, on top of yecoyz_core.

-- Runs fn(item) for every item at the same time and waits for all of them, so queries don't queue up behind each other.
-- Returns one result per item, in order. A call that fails is printed and gives nil.
function AwaitAll(items, fn)
    local waiting, results = {}, {}
    for i = 1, #items do
        local done = promise.new()
        waiting[i] = done
        CreateThread(function()
            local ok, result = pcall(fn, items[i])
            if (ok) then
                results[i] = result
            else
                print(("^1[yecoyz_duty] %s^7"):format(tostring(result)))
            end
            done:resolve(true)
        end)
    end

    for i = 1, #waiting do Citizen.Await(waiting[i]) end
    return table.unpack(results, 1, #items)
end

local function EndShiftOf(src)
    if (IsOnShift(src)) then
        StopDuty(src)
    end
    Cache.DutyData[src] = nil
end

AddEventHandler("playerDropped", function() EndShiftOf(source) end)
-- Back to the character selection: the next character must not go on with this one's shift.
Core.OnPlayerUnloaded(EndShiftOf)

-- qbx_core always keeps duty on the framework, so treat it as framework based.
function UsesFrameworkDuty()
    return Config.FrameworkBased or (Core.Framework == "qbox")
end

-- Identities in yecoyz_core (off there by default): a job can be held under a false name, and nobody may see who is
-- behind it. Staff lists then show the name the job was taken with, clients get a personnummer instead of the character
-- identifier, and a false identity's shifts are tagged with its number, so they don't follow the person to another name.
-- The exports keep the character identifier: they are for other server scripts.
local identitiesFound, identitiesOn = pcall(function() return Core.IdentityEnabled() end)
local IDENTITIES = (identitiesFound) and (identitiesOn == true)

---@return { personnummer: string, firstname: string, lastname: string }?
function GetFalseIdentity(identifier, jobName)
    if (not IDENTITIES) or (not identifier) or (not jobName) then return nil end
    return Core.GetFalseEmployment(identifier, jobName)
end

-- What a client gets to point at an employee.
local function ClientKey(identifier, jobName)
    if (not IDENTITIES) then return identifier end
    local identity = GetFalseIdentity(identifier, jobName)
    return identity and identity.personnummer or Core.GetPersonnummerByIdentifier(identifier)
end

-- The employee a client points at.
function IdentifierFromClient(source, key)
    if (not IDENTITIES) then return key end
    local jobName = GetPlayerJob(source)
    if (type(key) ~= "string") or (not jobName) then return nil end
    return Core.FindEmployee(jobName, key)
end

-- A staff list as a client may see it.
function ForClient(employees, jobName)
    if (not IDENTITIES) then return employees end
    for i = 1, #employees do
        -- The client lists people by this, so it can't be nil.
        employees[i].identifier = ClientKey(employees[i].identifier, jobName) or ("unknown-" .. (employees[i].source or i))
        employees[i].source = nil
    end
    return employees
end

function GetIdentifier(source)
    return Core.GetIdentifier(source)
end

function GetPlayerJob(source)
    local job = Core.GetJob(source)
    return job and job.name or nil
end

function GetPlayerJobLabel(source)
    local job = Core.GetJob(source)
    return job and job.label or nil
end

function GetPlayerOnDuty(source)
    if (not UsesFrameworkDuty()) then
        local dutyData = Cache.DutyData[source]
        return dutyData ~= nil and dutyData.onDuty == true
    end

    local job = Core.GetJob(source)
    if (not job) then return nil end
    return job.onDuty
end

-- Only plain table/column names are allowed since they are put straight into the query.
local function IsSafeSqlName(name)
    return type(name) == "string" and name:match("^[%w_]+$") ~= nil
end

local phoneColumnExists = nil
local phoneColumnCheck = nil -- the running check, shared by lookups made at the same time

-- ESX does not ship a phone column, it is added by the phone script (if at all).
-- Check once that the configured table and column exist so the query can't fail.
local function HasPhoneColumn()
    if (phoneColumnExists ~= nil) then return phoneColumnExists end

    local settings = Config.PhoneNumber
    if (not settings) or (not IsSafeSqlName(settings.table)) or (not IsSafeSqlName(settings.column)) or (not IsSafeSqlName(settings.identifierColumn)) then
        phoneColumnExists = false
        return false
    end

    if (phoneColumnCheck) then
        Citizen.Await(phoneColumnCheck)
        return phoneColumnExists == true
    end
    phoneColumnCheck = promise.new()

    local count = MySQL.scalar.await([[
        SELECT COUNT(*) FROM INFORMATION_SCHEMA.COLUMNS
        WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = ? AND COLUMN_NAME IN (?, ?)
    ]], { settings.table, settings.column, settings.identifierColumn })

    phoneColumnExists = (tonumber(count) or 0) >= 2
    if (not phoneColumnExists) then
        print(("^3[yecoyz_duty] Could not find `%s`.`%s`, phone numbers will show as Unknown. Change Config.PhoneNumber to match your phone script.^7"):format(settings.table, settings.column))
    end
    phoneColumnCheck:resolve(true)

    return phoneColumnExists
end

-- yecoyz_core reads the phone script (sd-phone) and the framework, online or offline. Older cores have no
-- GetPhoneNumber, then only the framework is read below.
---@param identifier string
---@return string?
local function GetCorePhoneNumber(identifier)
    local ok, phone = pcall(Core.GetPhoneNumber, identifier)
    if (ok) and (type(phone) == "string") and (phone ~= "") then return phone end
    return nil
end

local function GetFrameworkPhoneNumber(identifier)
    if (Core.Framework == "esx") then
        if (not HasPhoneColumn()) then return "Unknown" end

        local settings = Config.PhoneNumber
        local phone = MySQL.scalar.await(("SELECT `%s` FROM `%s` WHERE `%s` = ? LIMIT 1"):format(
            settings.column, settings.table, settings.identifierColumn
        ), { identifier })

        return phone or "Unknown"
    elseif (Core.Framework == "qb") or (Core.Framework == "qbox") then
        local result = MySQL.single.await("SELECT `charinfo` FROM `players` WHERE `citizenid` = ? LIMIT 1", {
            identifier
        })

        if (not result) then return "Unknown" end
        local charinfo = json.decode(result.charinfo) or {}
        return charinfo.phone or "Unknown"
    end
    return "Unknown"
end

function GetPhoneNumber(identifier)
    return GetCorePhoneNumber(identifier) or GetFrameworkPhoneNumber(identifier)
end

-- Fills in phone_number for a whole staff list. A number that is already there is used when yecoyz_core has none.
local function AddPhoneNumbers(employees)
    local function AddPhoneNumber(employee)
        employee.phone_number = GetCorePhoneNumber(employee.identifier) or employee.phone_number
            or GetFrameworkPhoneNumber(employee.identifier)
    end

    -- The first one alone: yecoyz_core checks the database's columns on its first lookup, and that has to be done
    -- before the others ask.
    if (employees[1]) then AddPhoneNumber(employees[1]) end
    AwaitAll({ table.unpack(employees, 2) }, AddPhoneNumber)
end

-- yecoyz_multijob (when it runs): people who keep the job but work another one right now. The framework's tables
-- only know the job they work now, so these come from the multijob, with the rank they keep in this job.
local MULTIJOB = "yecoyz_multijob"

local function AddSecondJobMembers(jobName, employees)
    if (GetResourceState(MULTIJOB) ~= "started") then return employees end
    local ok, members = pcall(function() return exports[MULTIJOB]:GetJobMembers(jobName) end)
    if (not ok) or (type(members) ~= "table") then return employees end

    local listed = {}
    for i = 1, #employees do listed[employees[i].identifier] = true end

    local gradeLabels, jobLabel = {}, jobName
    local found, jobData = pcall(Core.GetJobData, jobName)
    if (found) and (type(jobData) == "table") then
        jobLabel = jobData.label or jobName
        for _, grade in ipairs(jobData.grades or {}) do gradeLabels[grade.grade] = grade.label or grade.name end
    end

    for _, member in ipairs(members) do
        if (not member.active) and (type(member.identifier) == "string") and (not listed[member.identifier]) then
            listed[member.identifier] = true
            local firstname, lastname = (member.name or ""):match("^(%S+)%s*(.*)$")
            employees[#employees + 1] = {
                identifier = member.identifier,
                firstname = firstname or "Unknown",
                lastname = lastname or "",
                job = jobLabel,
                job_grade = gradeLabels[member.grade] or tostring(member.grade),
            }
        end
    end

    return employees
end

-- Every employee of a job, online or not, read from the framework's tables (and yecoyz_multijob).
---@param jobName string
---@param withoutPhone? boolean Skip the phone number lookups, which take a query per employee.
function GetAllEmployees(jobName, withoutPhone)
    local employees = AddSecondJobMembers(jobName, GetFrameworkEmployees(jobName))
    if (not withoutPhone) then AddPhoneNumbers(employees) end
    if (IDENTITIES) then
        for i = 1, #employees do
            local employee = employees[i]
            local identity = GetFalseIdentity(employee.identifier, jobName)
            if (identity) then
                -- The phone number would show who it really is.
                employee.firstname, employee.lastname, employee.phone_number = identity.firstname, identity.lastname, nil
            end
        end
    end
    return employees
end

-- phone_number is only the number in the framework's own data (QBCore / Qbox), see AddPhoneNumbers.
function GetFrameworkEmployees(jobName)
    if (Core.Framework == "esx") then
        local employees = MySQL.query.await([[
            SELECT u.identifier, u.firstname, u.lastname, g.label AS grade_label
            FROM users u
            LEFT JOIN job_grades g ON g.job_name = u.job AND g.grade = u.job_grade
            WHERE u.job = ?
        ]], {jobName}) or {}
        local jobLabel = MySQL.scalar.await("SELECT label FROM jobs WHERE name = ?", {jobName})

        for i = 1, #employees do
            employees[i] = {
                identifier = employees[i].identifier,
                firstname = employees[i].firstname,
                lastname = employees[i].lastname,
                job = jobLabel or "Unknown",
                job_grade = employees[i].grade_label or "Unknown",
            }
        end

        return employees
    elseif (Core.Framework == "qb") or (Core.Framework == "qbox") then
        local rawEmployees = MySQL.query.await("SELECT citizenid, charinfo, job FROM players WHERE JSON_UNQUOTE(JSON_EXTRACT(job, '$.name')) = ?", {jobName}) or {}
        local employees = {}

        for i = 1, #rawEmployees do
            local charinfo = json.decode(rawEmployees[i].charinfo) or {}
            local jobinfo = json.decode(rawEmployees[i].job) or {}

            employees[i] = {
                identifier = rawEmployees[i].citizenid,
                firstname = charinfo.firstname or "Unknown",
                lastname = charinfo.lastname or "Unknown",
                phone_number = charinfo.phone or "Unknown",
                job = jobinfo.label or "Unknown",
                job_grade = jobinfo.grade and jobinfo.grade.name or "Unknown"
            }
        end

        return employees
    end
    return {}
end

-- QBCore / Qbox: the job's boss flag. ESX: the boss grades in Config.BossGrades (and yecoyz_core's).
function GetBossPermission(source)
    local job = Core.GetJob(source)
    if (not job) then return false end
    if (job.isBoss) then return true end

    if (Core.Framework == "esx") then
        for i = 1, #Config.BossGrades do
            if (job.gradeName == Config.BossGrades[i]) then
                return true
            end
        end
    end

    return false
end

local function ShiftStartFor(source, jobName)
    local dutyData = Cache.DutyData[source]
    if (dutyData) and (dutyData.startTime) and (dutyData.job == jobName) then
        return dutyData.startTime
    end
    return nil
end

function GetActiveWorkers(jobName)
    local activeWorkers = {}
    if (not jobName) then return activeWorkers end

    for _, src in ipairs(Core.GetPlayersByJob(jobName)) do
        if (GetPlayerOnDuty(src)) then
            local job = Core.GetJob(src) or {}
            local identifier = Core.GetIdentifier(src)
            local character = Core.GetCharacter(src) or {}
            local startTime = ShiftStartFor(src, jobName)

            activeWorkers[#activeWorkers + 1] = {
                source = src,
                identifier = identifier,
                name = GetFullName(src),
                job = job.label,
                grade = job.gradeLabel,
                phone = (not GetFalseIdentity(identifier, jobName)) and (character.phone or GetPhoneNumber(identifier)) or nil,
                dutyStarted = startTime,
                dutyTime = FormatDutyTime(startTime),
                online = true
            }
        end
    end

    return activeWorkers
end

function SetDuty(source, status)
    -- Close the running shift first so it is saved to the job it was worked in.
    if (not status) then
        StopDuty(source)
    end

    if (UsesFrameworkDuty()) then
        if (not Core.SetDuty(source, status)) then return false end
    end

    if (status) then
        StartDuty(source)
    end

    return GetPlayerOnDuty(source) == true
end

function GetFullName(source)
    return (IDENTITIES and Core.GetWorkName(source) or Core.GetFullName(source)) or "Unknown Unknown"
end

-- Multijob: when the job changes mid shift the shift is closed and saved to the old job,
-- so hours can never be moved over to another job.
local function OnJobChanged(source, jobName, onDuty)
    source = tonumber(source)
    if (not source) or (not jobName) then return end

    local dutyData = Cache.DutyData[source]
    local onShift = (dutyData ~= nil) and (dutyData.startTime ~= nil)

    if (onShift) and (dutyData.job ~= jobName) then
        StopDuty(source)
        TriggerClientEvent("yecoyz_duty:notify", source, "dutyEndedJobChange", "inform")

        if (UsesFrameworkDuty()) and (onDuty) and (HasAllowedJob(jobName)) then
            StartDuty(source)
        end
        return
    end

    -- Keep in sync when duty is toggled by the framework or another script.
    if (UsesFrameworkDuty()) and (HasAllowedJob(jobName)) then
        if (onDuty) and (not onShift) then
            StartDuty(source)
        elseif (not onDuty) and (onShift) then
            StopDuty(source)
        end
    end
end

Core.OnJobUpdated(function(source, job)
    OnJobChanged(source, job.name, job.onDuty)
end)

-- The player clocks in or out.
---@return { onDuty: boolean, dutyStarted: number? }
function SetOwnDuty(source, status)
    -- Only jobs in Config.Jobs use duty here, whatever the client asks.
    if (not HasAllowedJob(GetPlayerJob(source))) then
        return { onDuty = GetPlayerOnDuty(source) == true }
    end

    local onDuty = SetDuty(source, status == true)
    local dutyData = Cache.DutyData[source]

    return {
        onDuty = onDuty,
        dutyStarted = dutyData and dutyData.startTime or nil,
    }
end

Core.Callback.Register("yecoyz_duty:setDuty", SetOwnDuty)

exports("SetDuty", function(source, status)
    return SetDuty(source, status)
end)
