-- Windows dedicated server only. Set false and restart for inventory reports only.
local sharedBaseStorage = true
local ok, started, why = pcall(function()
    return require("industrial_server").start({ sharedBaseStorage = sharedBaseStorage })
end)
if ok and started then
    print("[PalIndustrialController] Loaded v1.0.4 (dedicated server, " .. why .. ")\n")
else
    print("[PalIndustrialController] Server disabled: " .. tostring(ok and why or started) .. "\n")
end
