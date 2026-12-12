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
