lib.locale()

-- Everything the duty UI shows, in one request. Used by /duty and by the tablet app.
-- Returns nil when the player's job is not one of Config.Jobs.
function GetDutyData()
    return Core.Callback.Await("yecoyz_duty:getDutyData") or nil
end

RegisterCommand("duty", function()
    local dutyData = GetDutyData()
    if (not dutyData) then Core.Notify(locale("noAccess"), "error", nil, locale("ui_DutyTitle")) return end

    SetNuiFocus(true, true)
    dutyData.action = "showUI"
    SendNUIMessage(dutyData)
end, false)


AddEventHandler("onResourceStart", function(resourceName)
    if (GetCurrentResourceName() ~= resourceName) then
        return
    end
    local allowedJob = HasAllowedJob(GetPlayerJobName())
    if (not allowedJob) then return end

    if (GetPlayerOnDuty()) then
        Core.Callback.Await("yecoyz_duty:startDuty")
    end
end)
