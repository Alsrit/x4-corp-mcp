local C, callbacks = {}, {}
ffi = { C = C, new = function(kind, init)
    if kind == "AddBuildTask6Container" then return init end
    return { [0] = false }
end }
function RegisterEvent(name, fn) callbacks[name] = fn end
function ConvertStringToLuaID(v) return v end
function ConvertStringTo64Bit(v) return v end
function ConvertIDTo64Bit(v) return v end
local state = dofile("state.lua")
local build = dofile("construction.lua")
local task = { id=99, component="1", buildingcontainer="2" }
function C.GetNumPlayerShipBuildTasks(active, upgrades)
    assert(not active and upgrades)
    return 1
end
function C.GetPlayerShipBuildTasks(buf, n, active, upgrades)
    assert(n == 1 and not active and upgrades)
    buf[0] = task
    return 1
end
local global = build.get_build_tasks({})
assert(global.count == 1 and global.tasks[1].buildingcontainer == "2")
local purchases, balance, wanted, committed = 0, 20, 0, false
function C.GetNumBuildTasks(yard, _, active)
    assert(yard == "2")
    return active and 0 or purchases
end
function C.GetBuildTasks(buf) buf[0] = task; return 1 end
function C.GetBuildTaskInfo(id) assert(id == 99); return task end
function GetComponentData(id, key)
    if id == "1" then return true, "8" end
    if id == "2" then return true end
    if id == "3" then return true, "5", "4" end
    assert(id == "4")
    if key == "money" then return balance, wanted end
    return true
end
function C.CanContainerSupplyShip() return true end
function C.GetNumAvailableEquipment() return 1 end
function C.GetAvailableEquipment(buf)
    buf[0] = { type="resourceprobe", macro="probe", ware="probe" }
    return 1
end
function state.deployable_storage() return { items={}, free=5 } end
Helper = { callLoadoutFunction=function(loadout, _, fn) return fn(loadout) end }
function C.AddBuildTask6(yard, ship, _, loadout, price, _, immediate, _, additional)
    assert(yard == "2" and ship == "1" and not immediate and price == 0)
    assert(loadout.deployable.probe == 2 and additional.paintmodwareid == "")
    purchases = purchases + 1
    return 99
end
function AddUITriggeredEvent(screen, control, args)
    assert(screen == "x4corp.equip" and args[1] == "2" and args[2] == "1")
    local status = args[4] == 1 and "bound" or "linked"
    callbacks["x4corp.equip.result"](nil, args[3] .. "|" .. status .. "|0|0")
end
for _, action in ipairs({"equip", "bind_equip"}) do
    local r = build.ship_repair_resupply({ship_id="1", shipyard_id="2", action=action, deployables={probe=2}})
    assert(r.ok, r.error)
    assert(r.poll(1) and r.verified and purchases == 1)
    r.finish()
end
assert(build.get_build_tasks({container_id="2"}).tasks[1].id == "99")

local menu, current = {}, nil
View = { getMenu=function() return current end, hasMenu=function() return current ~= nil end }
function Helper.getMenu() return menu end
function OpenMenu(name, args)
    menu.param = args
    current, menu.container, menu.holomap, menu.moduletable = name, args[3], 11, 12
end
function menu.dropdownLoad(_, id) menu.currentCPID = id end
function menu.confirmModuleChangesActive() return true end
function menu.buttonConfirm() committed = true end
function menu.closeMenu() current = nil end
function C.GetNumStationModules() return 0 end
function C.GetNumPlannedStationModules() return committed and 2 or 0 end
function C.GetNumBuildMapConstructionPlan() return 2 end
function C.GetBuildMapConstructionPlan2(_, _, _, buf)
    buf[0], buf[1] = {macroid="dock"}, {macroid="dock"}
    return 2
end
function C.GetPlannedStationModules(buf) return C.GetBuildMapConstructionPlan2(nil,nil,nil,buf) end
function C.CompareMapConstructionSequenceWithPlanned() return committed end
function C.IsConstructionPlanValid() return true end
function C.GetMissingConstructionPlanBlueprints3() return "" end
function C.GetBuildPlotSize() return {x=4000,y=4000,z=4000} end
C.GetPaidBuildPlotSize = C.GetBuildPlotSize
function C.GetBuildPlotCenterOffset() return {} end
function C.GetObjectPositionInSector() return {} end
function C.GetBuildPlotPrice() return 1 end
function C.GetBuildPlotPayment() return 1 end
function GetTradeList() return {} end
function GetPlayerMoney() return 500 end
function TransferPlayerMoneyTo(amount, id)
    assert(id == "4" and committed)
    balance = balance + amount
end
local args = { station_id="3", plan_id="test", apply_plan=true, expected_modules={dock=2}, fund_build_storage=50 }
local r = build.station_project(args)
assert(r.ok, r.error)
assert(not r.poll(0) and not committed)
assert(not r.poll(1) and committed)
assert(not r.poll(2) and balance == 20)
wanted = 100
assert(r.poll(3) and r.verified and r.funded == 50 and balance == 70)
r.finish()
assert(not current and not build.station_project(args).ok)
local funded = build.station_project({station_id="3",fund_build_storage=200})
assert(funded.funded == 30 and balance == 100)
