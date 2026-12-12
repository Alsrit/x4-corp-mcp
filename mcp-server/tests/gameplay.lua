-- Run the real handlers without a game. The mock exposes zero-based C
-- buffers separately from the one-based Lua parameter lists.
local C, queue = {}, {}
ffi = { C = C, new = function() return { [0] = {} } end }
function ConvertStringTo64Bit(id) return tostring(id) end
function ConvertStringToLuaID(id) return tostring(id) end
function ConvertIDTo64Bit(id) return tostring(id) end
local state = dofile("state.lua")
local orders = dofile("orders.lua")
dofile("construction.lua")
dofile("combat.lua")
dofile("intel.lua")
dofile("economy.lua")

local data = {
    ["1"] = { assignedpilot = "4" },
    ["2"] = { tradenpc = "5", money = 0, productionmoney = 100, isplayerowned = false },
    ["4"] = { skills = { { textid = 501, value = 7 } } },
    ["5"] = { skills = { { id = "management", value = 0 } } },
    ["6"] = { classid = "gate", isactive = true, isaccelerator = true, destination = "7" },
    ["8"] = { classid = "satellite", macro = "sat_macro", isdeployable = true },
    ["9"] = { classid = "sector" }, ["10"] = { classid = "sector" },
}
function GetComponentData(id, ...)
    local row, result = data[id] or {}, {}
    for i, key in ipairs({...}) do result[i] = row[key] end
    return unpack(result, 1, select("#", ...))
end
function C.IsComponentClass(id, cls) return (data[id] or {}).classid == cls end
function C.IsOrderSelectableFor(id) return id ~= "MoveTo" and id ~= "DeployObjectAtPos" end
function C.GetNumOrders() return #queue end
function C.GetOrders3(buf)
    for i, entry in ipairs(queue) do buf[i-1] = entry end
    return #queue
end
function GetOrderParams(_, idx) return queue[idx].params end
function C.GetDefaultOrder(buf) buf[0].orderdef = "MiningRoutine"; return true end
function C.GetDefaultOrderFailure(f) f.message = "No buyers"; return true end
function C.GetNumStoredUnits(_, cat) return cat == "orecollector" and 0 or 3 end
function C.GetSupplyBudget() return 500 end
function C.GetTradeWareBudget() return 200 end
function C.GetDefensibleDeployableCapacity() return 5 end
for _, suffix in pairs(state.deployable_types) do
    C["GetNumAll" .. suffix] = function() return suffix == "Satellites" and 1 or 0 end
end
function C.GetAllSatellites(buf)
    buf[0] = { macro = "sat_macro", ware = "sat", amount = 2 }
    return 1
end
function GetGates() return {"6"} end
function GetContextByClass(id) if id == "7" then return "10" end end
function GetContainedObjectsByOwner(owner, sector)
    assert(owner == "player" and sector == "9")
    return {"1", "8"}
end
function C.IsKnownToPlayer(id) return id ~= "10" end
function C.GetObjectPositionInSector() return { x = -100, y = 0, z = 200 } end
local intel = state.handle("get_sector_intel", { sector_id = "9" })
assert(intel.gates[1].known and intel.gates[1].destination_known == false)
assert(intel.gates[1].is_accelerator)
assert(not intel.gates[1].destination_id and intel.deployed[1].macro == "sat_macro")
local station = state.handle("get_station_economy", { station_id = "2" }).operations
assert(station.manager_max_jumps == 0 and station.balance == 0 and station.recommended_budget == 107)
local ops = state.ship_operations("1", station)
assert(ops.drones.mining == 0 and ops.drones.transport == 3 and ops.skill_max_jumps == 2)
assert(ops.default_failure == "No buyers" and ops.default == "MiningRoutine")
function state.list_fleets()
    return {ok=true,count=1,ships={{id="1",commander="2",operations=ops}}}
end
function state.list_stations()
    return {ok=true,count=2,stations={{id="2",operations=station},{id="3",operations={}}}}
end
local diag = state.handle("corp_diagnostics", {})
assert(diag.summary.failed_ships == 1 and diag.failed_ships[1].operations.station.manager_stars == 0)
assert(diag.summary.stations_no_money == 1 and diag.summary.stations_no_manager == 0)

local last
function CreateOrder(_, id, params)
    last = params
    local defs = {}
    for _, name in ipairs({"destination", "objectstodeploy", "amountstodeploy", "gate", "targetspace"}) do
        if params[name] then defs[#defs+1] = { name = name, value = params[name] } end
    end
    queue[#queue+1] = { orderdef = id, params = defs, enabled = true }
    if id ~= "Explore" then return #queue end
end
local function give(id, params)
    return orders.give_order({ ship_id = "1", order_id = id, params = params })
end
local deploy = { ship_id = "1", sector_id = "9", x = -2, macro = "sat", amount = 2 }
local result = state.handle("ship_deploy_object", deploy)
assert(result.ok, result.error)
assert(last.destination[1] == "9" and last.destination[2][1] == -2)
assert(last.objectstodeploy[1] == "sat_macro" and last.amountstodeploy[1] == 2)
assert(not state.handle("ship_deploy_object", deploy).ok)
assert(not give("DeployObjectAtPos", {destination={sector="9"},objectstodeploy={"sat"},amountstodeploy={1,2}}).ok)
assert(not give("MoveWait", {gate="8"}).ok)
assert(not give("MoveWait", {gate="6", timeout=-1}).ok)
assert(not give("MoveTo", {destination={sector="9", x="bad"}}).ok)
assert(not give("MoveTo", {destination={sector="9", position={1,2,3}}}).ok)
data["1"].assignedpilot = nil
assert(not give("Explore", {targetspace="9"}).ok)
data["1"].assignedpilot = "4"
assert(not give("Explore", {targetspace="9", radius=350001}).ok)
assert(not give("Explore", {destination={"9"}}).ok)
assert(#queue == 1)
assert(give("MoveWait", {gate="6",timeout=30}).ok)
assert(last.destination[1] == "10" and last.gate == "6" and last.timeout == 30)
assert(give("Explore", {targetspace="9", radius=350000}).ok)
assert(last.destination[1] == "9" and last.targetspace == "9")

function C.CreateOrder(_, id)
    queue[#queue+1] = {orderdef=id, params={{name="destination",type="position"}}, enabled=false}
    return #queue
end
function SetOrderParam(_, idx, i, _, value) queue[idx].params[i].value = value end
function C.EnableOrder(_, idx) queue[idx].enabled = true; return true end
assert(give("MoveTo", {["1"]={"9",{1,2,3}}}).ok)
assert(queue[4].orderdef == "MoveWait" and queue[4].params[1].value[2][3] == 3)
function C.EnableOrder() return false end
function C.RemoveOrder2(_, idx) table.remove(queue, idx) end
assert(not give("Explore", {destination={sector="9"}}).ok and #queue == 4)
local loop
function C.GetOrderQueueFirstLoopIdx(_, flag) flag[0] = loop ~= nil; return loop or 0 end
function C.SetOrderLoop(_, idx, checkonly)
    if not checkonly then loop = idx end
    return true
end
function C.ResetOrderLoop() loop = nil end
assert(orders.manage_orders({ship_id="1",action="set_loop",loop=true,order_idx=2}).ok and loop == 2)
assert(orders.manage_orders({ship_id="1",action="set_loop",loop=false}).ok and loop == nil)
assert(not orders.manage_orders({ship_id="1",action="enable",order_idx=4}).ok)

local debited, recorded, task, existing = 0, 0, 0, false
function C.CanContainerSupplyShip() return true end
function C.GetNumBuildTasks() return existing and 1 or 0 end
function C.GetBuildTasks(buf) buf[0] = {component="1",id="99"}; return 1 end
function C.GetNumAvailableEquipment() return 1 end
function C.GetAvailableEquipment(buf)
    buf[0] = { type="resourceprobe", macro="probe_macro", ware="probe" }
    return 1
end
function GetWareData() return false end
function C.GetBuildWarePrice() return 10 end
function GetPlayerMoney() return 100 end
function TransferPlayerMoneyTo(price) debited = debited + price end
function C.SetBuildTaskTransferredMoney(_, price) recorded = recorded + price end
Helper = { callLoadoutFunction = function(loadout, _, callback) return callback(loadout) end }
function C.AddBuildTask6(_, _, _, loadout, price)
    assert(loadout.deployable.sat_macro == 2 and loadout.deployable.probe_macro == 3)
    assert(price == (data["2"].isplayerowned and 0 or 30))
    return task
end
local function equip(count, budget)
    return state.handle("ship_repair_resupply", {
        ship_id="1", shipyard_id="2", action="equip", budget=budget, deployables={probe_macro=count},
    })
end
assert(not equip(1.5).ok and not equip(4).ok and not equip(3,29).ok)
assert(not equip(3,30).ok and debited == 0)
task = 99
local paid = equip(3,30)
assert(paid.ok and paid.free == 3 and paid.payment == "recorded" and recorded == 30 and debited == 30)
existing = true
assert(not equip(3).ok and debited == 30)
existing = false
data["2"].isplayerowned = true
assert(equip(3,0).ok and debited == 30)
data["2"].isplayerowned = false
function C.SetBuildTaskTransferredMoney() error("not recorded") end
local partial = equip(3)
assert(not partial.ok and partial.build_task_id == "99" and partial.payment == "paid_unrecorded")
function TransferPlayerMoneyTo() return false end
assert(equip(3).payment == "unconfirmed")
orders.give_order = function(args) return args end
for _, action in ipairs({"repair", "resupply"}) do
    local r = state.handle("ship_repair_resupply", {ship_id="1", shipyard_id="2", action=action})
    assert(r.shipyard_id == "2" and r.enable and r.action == action)
    assert(action == "repair" and r.params.destination == "2" or r.params.param_station == "2")
end
