-- Exercise actual dispatch, zero-based FFI buffers, and JSON serialization.
local C = {}
ffi = { C = C, typeof = function() return true end, new = function(kind, n)
    if kind == "Coord3D" then return n end
    return { [0] = {} }
end }
function ConvertStringTo64Bit(id) return tostring(id) end
ConvertIDTo64Bit, C.ConvertStringTo64Bit = ConvertStringTo64Bit, ConvertStringTo64Bit
local json = dofile("json.lua")
local state = dofile("state.lua")
dofile("orders.lua")
dofile("intel.lua")
local function read(method, p)
    local raw = state.handle(method, p)
    assert(raw.ok, raw.error)
    return assert(json.decode(assert(json.encode(raw))))
end

local data = {
    ["1"] = { name="Scout", idcode="AAA", shiptype="scout", assignedpilot="4", isplayerowned=true, primarypurpose="fight" },
    ["2"] = { name="Mine", idcode="BBB", assignedpilot="5", isplayerowned=true, primarypurpose="mine" },
    ["3"] = { name="Base", idcode="CCC", money=20, productionmoney=100 },
    ["4"] = { name="Pilot", isplayerowned=true, poststring="aipilot",
        skills={{name="piloting",value=15},{name="management",value=6}} },
    ["5"] = { name="Guest", isplayerowned=false, skills={{name="management",value=15}} },
    ["6"] = { name="Boss", isplayerowned=true, poststring="manager", skills={{name="management",value=12}} },
    ["7"] = { classid="gate", isactive=true, destination="8", isaccelerator=true },
    ["9"] = { classid="sector", name="Here" }, ["10"] = {classid="sector", name="There"},
    ["11"] = { classid="satellite", macro="eq_arg_satellite_02_macro" },
}
function GetComponentData(id, ...)
    local result = {}
    for i, key in ipairs({...}) do result[i] = (data[id] or {})[key] end
    return unpack(result, 1, select("#", ...))
end
function C.GetNumAllFactionShips() return 2 end
function C.GetAllFactionShips(buf) buf[0], buf[1] = "1", "2"; return 2 end
function C.GetNumAllFactionStations() return 1 end
function C.GetAllFactionStations(buf) buf[0] = "3"; return 1 end
function C.GetPlayerOccupiedShipID() return "0" end
function C.GetDefaultOrder(buf) buf[0].orderdef = "Wait"; return true end
function C.GetDefaultOrderFailure() return false end
function C.GetNumOrders() return 0 end
function C.GetSupplyBudget() return 200 end
function C.GetTradeWareBudget() return 0 end
function GetPlayerMoney() return 1000 end
function GetCommander() return nil end
function C.GetDefensibleDeployableCapacity() return 5 end
for _, suffix in pairs(state.deployable_types) do
    C["GetNumAll"..suffix] = function() return suffix == "Satellites" and 1 or 0 end
end
function C.GetAllSatellites(buf)
    buf[0] = { macro="eq_arg_satellite_01_macro", amount=2, ware="sat" }
    return 1
end
function C.GetNumSkills() return 4 end
function C.GetNumAllRoles() return 2 end
function C.IsUnit() return false end
function GetNPCs(id) return id == "3" and {"6"} or {"4","5"} end
function C.GetPeople2(buf, n, ship)
    if ship ~= "1" then return 0 end
    buf[0] = {id="unassigned", numtiers=0}
    buf[1] = {id="marine", numtiers=1}
    return 2
end
function C.GetRoleTiers(buf) buf[0] = {amount=1,skilllevel=3}; return 1 end
function GetRoleTierNPCs(ship, role, level)
    return {{seed=level == 0 and "18446744073709551003" or "42", name=role}}
end
function C.GetPersonSkills3(buf, n, seed, ship)
    assert(n == 4 and ship == "1")
    buf[0], buf[1] = {id="engineering",value=9}, {id="boarding",value=9}
    buf[2] = {id="morale",value=seed == "42" and 15 or 6}
    return 3
end
local function best(role, assigned, stars)
    return read("best_crew", {role=role, include_assigned=assigned, min_stars=stars or 0, limit=1})
end
assert(best("manager",true).candidates[1].entity_id == "6")
assert(best("manager",true,4.5).count == 0)
assert(best("pilot",true).candidates[1].stars == 5)
assert(best("service",false).candidates[1].person_seed == "18446744073709551003")
assert(best("marine",true).candidates[1].person_seed == "42")

function C.GetNumBlueprints() return 1 end
function C.GetBlueprints(buf) buf[0] = {ware="module"}; return 1 end
function C.GetNumWares(tag, research, faction, exclusion)
    assert(not research and faction == "argon" and exclusion == "noplayerblueprint missiononly")
    return 1
end
function C.GetWares(buf, n, tag) buf[0] = (tag=="module" or tag=="ship") and tag or "eq"; return 1 end
function GetWareData(w) return 100, 200, true, w.."_macro", "licence" end
function GetMacroData() return false end
function HasLicence() return false end
local bp = read("blueprint_snapshot", {category="all", faction="argon"})
assert(#bp.blueprints == 3 and bp.player_money == 1000)
for _, b in ipairs(bp.blueprints) do
    assert(b.licensed == false)
    if b.ware == "module" then assert(b.owned and b.price == 200)
    else assert(not b.owned and b.price == 1000) end
end

function GetClusters() return {"20"} end
function GetSectors() return {"9","10"} end
function GetGates(id) return id == "9" and {"7"} or {} end
function GetContextByClass(id) assert(id == "8"); return "10" end
function C.IsKnownToPlayer(id) return id ~= "10" end
function C.IsComponentClass(id, class) return data[id].classid == class end
function GetContainedObjectsByOwner() return {"11"} end
function C.GetObjectPositionInSector() return {x=20,y=0,z=40} end
function GetContainedStations() return {"3"} end
function GetTradeList() return {{ware="ore",price=4,amount=12,isbuyoffer=true},{ware="ice",price=5,amount=4}} end
function C.GetNumDiscoveredSectorResources() return 1 end
function C.GetDiscoveredSectorResources(buf) buf[0] = {ware="ore",current=50,max=100}; return 1 end
function C.GetNumMineablesAtSectorPos(_,pos) return pos.x == 0 and pos.z == 25000 and 1 or 0 end
function C.GetMineablesAtSectorPos(buf) buf[0] = {amount=80}; return 1 end
local snap = read("opportunity_snapshot", {mode="all", wares={"ore"}, known_only=true})
assert(#snap.sectors == 1 and #snap.sectors[1].offers == 1 and snap.sectors[1].resources[1].current == 50)
assert(not snap.sectors[1].neighbors[1])
snap = read("opportunity_snapshot", {mode="trade", wares={}, known_only=false})
assert(snap.sectors[1].neighbors[1] == "10")
local sat = read("scout_snapshot", {action="satellites", sector_id="9"})
assert(#sat.ships == 1 and sat.ships[1].deployables.items.eq_arg_satellite_01_macro == 2)
assert(sat.sectors[1].stations[1].position.x == 20 and sat.sectors[1].deployed[1].class == "satellite")
assert(read("scout_snapshot", {action="gates"}).sectors[1].gates[1].destination_known == false)
local probes = read("scout_snapshot", {action="probes", sector_id="9", ship_ids={"2"}})
assert(probes.ships[1].id == "2" and probes.sectors[1].points[1].yield == 80)
local monitor = read("monitor_snapshot")
assert(#monitor.ships == 1 and monitor.ships[1].idcode == "BBB")
assert(monitor.stations[1].operations.recommended_budget == 102)
local orders = 0
function C.IsOrderSelectableFor() return true end
function C.CreateOrder3(id, order, default, override, temp)
    assert(id == "2" and order == "Flee" and not default and override and temp)
    orders = orders + 1
    return orders
end
function SetOrderParam(_,_,i,_,value) assert(i==1 and value=="boost" or i==3 and value==true) end
function C.EnableOrder() end
function C.AdjustOrder() return true end
function C.GetNumOrders() return orders end
function C.GetOrders3(buf) buf[0]={orderdef="Flee"}; return 1 end
assert(read("civilian_flee",{idcode="AAA"}).status=="ineligible")
assert(read("civilian_flee",{idcode="BBB"}).status=="Flee")
assert(read("civilian_flee",{idcode="BBB"}).status=="already fleeing" and orders==1)

-- Autopilot wire data, including a directed known gate and macro storage tags.
orders = 0
data["1"].sectorid, data["2"].sectorid, data["3"].sectorid = "9", "10", "9"
data["1"].macro, data["2"].macro = "trader", "miner"
data["2"].classid, data["3"].isplayerowned = "ship_l", true
data["5"].skills = {{name="piloting",value=9}}
function C.IsKnownToPlayer() return true end
function C.GetNumStoredUnits() return 0 end
function C.IsComponentClass(id, class) return class == "ship" and id == "1" or data[id].classid == class end
local scouts = read("scout_snapshot", {action="satellites",sector_id="9",ship_ids={"1","2"}})
assert(scouts.graph["9"][1]=="10" and scouts.ships[2].sector_id=="10" and scouts.ships[1].position.z==40)
function GetMacroData(macro, key)
    assert(key=="storagetags")
    return macro=="miner" and {liquid=true} or {container=true}
end
function GetWareData(_,key) assert(key=="transport"); return "solid" end
function C.IsOrderSelectableFor(id) return id~="TradeRoutine" end
local miner = read("opportunity_snapshot",{mode="mining",role="mine",wares={},known_only=true}).ships[1]
assert(miner.cargo=="liquid" and miner.class=="ship_l" and miner.operations.pilot_stars==3)
data["1"].primarypurpose="trade"
local trade = read("opportunity_snapshot",{mode="trade",role="trade",wares={},known_only=true})
assert(trade.ships[1].cargo=="container" and trade.ships[1].trade_order=="TradeRoutine_Advanced")
assert(trade.transport.ore=="solid")

-- Real queued ProtectPosition and planned defaults with vanilla parameter semantics.
local draft, default, queued, defs = nil, "Wait", nil, {}
function C.CreateOrder(_, id, isdefault)
    if isdefault then
        draft=id
        defs={{name="warebasket",type="list",value={"ore","ice"}},{name="range",type="sector"},
              {name="maxbuy",type="number"},{name="maxsell",type="number"}}
        return 0
    end
    queued={orderdef=id,enabled=false}
    defs={{name="destination",type="position"},{name="timeout",type="time"}}
    return 1
end
function C.GetPlannedDefaultOrder(buf) buf[0].orderdef=draft; return true end
function C.GetDefaultOrder(buf) buf[0].orderdef=default; return true end
function C.ResetOrderLoop() end
function C.EnablePlannedDefaultOrder(_,check) if not check then default=draft end; return true end
function C.GetNumOrders() return queued and 1 or 0 end
function C.GetOrders3(buf) buf[0]=queued; return 1 end
function C.EnableOrder() queued.enabled=true end
function GetOrderParams() return defs end
function RemoveOrderListParam(_,idx,i,n)
    assert(idx=="planneddefault" and n==#defs[i].value)
    table.remove(defs[i].value,n)
end
function SetOrderParam(_,idx,i,sub,value)
    if defs[i].type=="list" then
        assert(not sub and type(value)=="string")
        table.insert(defs[i].value,value)
    else defs[i].value=value end
end
local qrf={commander_id="1",idcode="AAA"}
assert(read("qrf_protect",qrf).status=="ineligible" and not queued)
qrf.idcode="CCC"
data["3"].isplayerowned=false
assert(read("qrf_protect",qrf).status=="target unavailable")
data["3"].isplayerowned=true
assert(read("qrf_protect",qrf).status=="ProtectPosition")
assert(defs[1].value[1]=="9" and defs[1].value[2][3]==40 and defs[2].value==120)
assert(read("qrf_protect",qrf).status=="busy")
local deploy={ship_id="2",order_id="MiningRoutine_Advanced",is_default=true,auto_deploy=true,only_idle=true,
    params={range="10",warebasket={"helium"},maxbuy=0,maxsell=1}}
assert(not state.handle("give_order",deploy).ok)
queued=nil
assert(read("give_order",deploy).verified and default==deploy.order_id)
assert(#defs[1].value==1 and defs[1].value[1]=="helium" and defs[2].value=="10" and defs[4].value==1)

dofile("economy.lua")
local cash=1000
function GetAccountData(id) return data[id].money end
function GetPlayerMoney() return cash end
function TransferPlayerMoneyTo(amount,id) cash=cash-amount; data[id].money=data[id].money+amount end
function TransferMoneyToPlayer(amount,id) TransferPlayerMoneyTo(-amount,id) end
local tx={station_id="3",amount=101,direction="to_station",min_player_reserve=900,target=150}
assert(not state.handle("station_transfer_funds",tx).ok and cash==1000)
tx.amount=100
assert(read("station_transfer_funds",tx).verified and cash==900)
tx.direction="to_player"
tx.target=100
assert(not state.handle("station_transfer_funds",tx).ok and cash==900)
tx.amount=20
assert(read("station_transfer_funds",tx).verified and cash==920)
