"""Terran closed-loop economy blueprint for X4: Foundations 9.00 (pure, offline).

Algorithm: integer fixed-point demand propagation.  Every module is assumed to run at
100 % and to consume its full input rate (ceil() never under-supplies), workforce bonus is
treated as surplus only, so the resulting blueprint is guaranteed to close the loop.
"""

from __future__ import annotations

import math
from dataclasses import dataclass, field
from typing import Any


@dataclass(frozen=True)
class Recipe:
    ware: str
    time_s: float
    amount: float
    inputs: dict[str, float]
    module: str
    workforce: int = 0            # workforce slots of one production module (max)
    sunlight: bool = False        # output multiplied by sector sunlight (1.0 = 100 %)
    work_bonus: float = 0.0       # extra output at 100 % workforce (not used for sizing)
    verified: bool = True

    def cycles_h(self) -> float:
        return 3600.0 / self.time_s

    def out_h(self, sunlight: float = 1.0) -> float:
        return self.amount * self.cycles_h() * (sunlight if self.sunlight else 1.0)


RAW = {"ore", "silicon", "ice", "hydrogen", "helium", "methane"}
SOLID, GAS = ("ore", "silicon", "ice"), ("hydrogen", "helium", "methane")

# X4 9.00: libraries/wares.xml with ego_dlc_terran additions, method=terran
# for energy, medical supplies and workunit_busy. Production/workforce and
# storage capacities from the corresponding DLC structure macros.
TERRAN_RECIPES: dict[str, Recipe] = {r.ware: r for r in [
    Recipe("energycells", 60, 50, {}, "prod_ter_energycells_macro", 45, True, 0.43, True),
    Recipe("metallicmicrolattice", 180, 190, {"energycells": 50, "helium": 130, "ore": 50},
           "prod_ter_metallicmicrolattice_macro", 120),
    Recipe("siliconcarbide", 300, 48, {"energycells": 200, "metallicmicrolattice": 2, "methane": 400, "silicon": 300},
           "prod_ter_siliconcarbide_macro", 750),
    Recipe("computronicsubstrate", 600, 98, {"energycells": 4000, "hydrogen": 2000, "ore": 3000, "silicon": 3000},
           "prod_ter_computronicsubstrate_macro", 1500),
    Recipe("proteinpaste", 300, 219, {"energycells": 80, "ice": 80, "methane": 200}, "prod_ter_proteinpaste_macro", 180),
    Recipe("terranmre", 240, 175, {"energycells": 60, "proteinpaste": 60}, "prod_ter_mre_macro", 135),
    Recipe("medicalsupplies", 300, 140, {"energycells": 100, "ice": 50, "proteinpaste": 24},
           "prod_ter_medicalsupplies_macro", 90),
]}
# workforce consumption per worker per hour (wares.xml: ware workunit_busy, method="terran")
TERRAN_WORKER_NEEDS = {"terranmre": 1.29, "medicalsupplies": 1.35}
TERRAN_HAB = {"macro": "hab_ter_l_01_macro", "capacity": 500}
TERRAN_VOLUME = {"ore": 10, "silicon": 10, "ice": 8, "hydrogen": 6, "helium": 6, "methane": 6, "energycells": 1,
                   "proteinpaste": 4, "terranmre": 2, "medicalsupplies": 2, "computronicsubstrate": 50,
                   "siliconcarbide": 20, "metallicmicrolattice": 1}
TERRAN_TRANSPORT = {"ore": "solid", "silicon": "solid", "ice": "solid",
                      "hydrogen": "liquid", "helium": "liquid", "methane": "liquid"}  # rest: container
STORAGE_L = {"container": ("storage_ter_l_container_01_macro", 1_000_000),
             "solid": ("storage_ter_l_solid_01_macro", 1_000_000),
             "liquid": ("storage_ter_l_liquid_01_macro", 1_000_000)}
# average bill of materials per ship class for Terran hulls (replace with wares.xml ship entries)
TERRAN_SHIP_BOM = {
    "s":  {"computronicsubstrate": 20, "siliconcarbide": 30, "metallicmicrolattice": 60, "energycells": 200},
    "m":  {"computronicsubstrate": 120, "siliconcarbide": 200, "metallicmicrolattice": 400, "energycells": 1500},
    "l":  {"computronicsubstrate": 1500, "siliconcarbide": 2500, "metallicmicrolattice": 5000, "energycells": 20000},
    "xl": {"computronicsubstrate": 6000, "siliconcarbide": 10000, "metallicmicrolattice": 20000, "energycells": 80000},
}
SHIPYARD_TIERS = {  # ships per hour kept in continuous production + share of output sold on the market
    "none":   dict(ships_h={}, sell={}),
    "medium": dict(ships_h={"s": 4, "m": 2, "l": 0.25}, sell={"computronicsubstrate": 300, "siliconcarbide": 500}),
    "mega":   dict(ships_h={"s": 10, "m": 6, "l": 1.0, "xl": 0.25},
                   sell={"computronicsubstrate": 1000, "siliconcarbide": 1500, "metallicmicrolattice": 3000}),
}


@dataclass
class GameData:
    recipes: dict[str, Recipe] = field(default_factory=lambda: dict(TERRAN_RECIPES))
    worker_needs: dict[str, float] = field(default_factory=lambda: dict(TERRAN_WORKER_NEEDS))
    hab: dict[str, Any] = field(default_factory=lambda: dict(TERRAN_HAB))
    volume: dict[str, float] = field(default_factory=lambda: dict(TERRAN_VOLUME))
    transport: dict[str, str] = field(default_factory=lambda: dict(TERRAN_TRANSPORT))
    ship_bom: dict[str, dict[str, float]] = field(default_factory=lambda: dict(TERRAN_SHIP_BOM))
    sources: list[str] = field(default_factory=lambda: ["X4 9.00 + ego_dlc_terran", "estimated ship BOM"])


def normalize_sunlight(value: float | str) -> float:
    """'714%' / 714 / 7.14 -> 7.14 ; '13%' / 13 -> 0.13 (no X4 sector reaches 1000 % = 10.0)."""
    if isinstance(value, str):
        v = float(value.strip().rstrip("%"))
        return v / 100 if value.strip().endswith("%") else normalize_sunlight(v)
    return value / 100 if value >= 10 else float(value)


# ---------------------------------------------------------------- solver
def _consumer_first_order(recipes: dict[str, Recipe]) -> list[str]:
    """Wares ordered so that every consumer comes before the wares it consumes."""
    seen: set[str] = set()
    post: list[str] = []

    def visit(w: str, stack: frozenset[str]) -> None:
        if w in seen:
            return
        if w in stack:
            raise ValueError(f"cyclic recipe at {w}")
        for i in recipes[w].inputs if w in recipes else ():
            visit(i, stack | {w})
        seen.add(w)
        post.append(w)

    for w in recipes:
        visit(w, frozenset())
    return post[::-1]


def terran_economy_blueprint(
    *,
    shipyard_tier: str = "medium",
    module_targets: dict[str, int] | None = None,   # e.g. {"computronicsubstrate": 6, "siliconcarbide": 8}
    sell_per_hour: dict[str, float] | None = None,  # extra market output on top of the tier preset
    ships_per_hour: dict[str, float] | None = None, # override the tier preset {"s":..,"m":..,"l":..,"xl":..}
    factory_sunlight: float | str = 1.0,            # sector of the industrial complex
    energy_site_sunlight: float | str | None = None,  # e.g. "714%" -> solar farm in Mercury, haul EC
    imports_per_hour: dict[str, float] | None = None,
    workforce: bool = True,
    miner_cargo_m3: dict[str, float] | None = None, # {"solid": 30000, "gas": 30000}
    miner_trip_min: float = 30.0,
    freighter_cargo_m3: float = 30000.0,
    freighter_trip_min: float = 40.0,
    buffer_hours: float = 3.0,
    data: GameData | None = None,
) -> dict[str, Any]:
    data = data or GameData()
    R = data.recipes
    if shipyard_tier not in SHIPYARD_TIERS:
        raise ValueError("shipyard_tier must be none, medium or mega")
    for values, allowed in ((module_targets, R), (sell_per_hour, R), (imports_per_hour, RAW | R.keys()),
                            (ships_per_hour, data.ship_bom), (miner_cargo_m3, {"solid", "gas"})):
        for key, value in (values or {}).items():
            if key not in allowed or not math.isfinite(value) or value < 0:
                raise ValueError(f"invalid economy input: {key}={value}")
    if any(type(n) is not int for n in (module_targets or {}).values()):
        raise ValueError("module targets must be whole counts")
    tier = SHIPYARD_TIERS[shipyard_tier]
    sun_f = normalize_sunlight(factory_sunlight)
    sun_e = normalize_sunlight(energy_site_sunlight) if energy_site_sunlight is not None else sun_f
    if not all(math.isfinite(x) and x > 0 for x in (sun_f, sun_e, buffer_hours, miner_trip_min,
               freighter_trip_min, freighter_cargo_m3, *(miner_cargo_m3 or {}).values())):
        raise ValueError("sunlight, trip times, buffers and cargo capacities must be positive and finite")
    imports = dict(imports_per_hour or {})

    # ---- external demand: shipyard BOM + market sales + minimum module counts
    external: dict[str, float] = {}
    for cls, n in (ships_per_hour if ships_per_hour is not None else tier["ships_h"]).items():
        for ware, q in data.ship_bom[cls].items():
            external[ware] = external.get(ware, 0.0) + q * n
    for sales in (tier["sell"], sell_per_hour or {}):
        for ware, q in sales.items():
            external[ware] = external.get(ware, 0.0) + q
    floor_modules = dict(module_targets or {})

    order = _consumer_first_order(R)
    modules: dict[str, int] = {}
    for _ in range(200):
        need = {w: q for w, q in external.items()}
        workers = sum(n * R[w].workforce for w, n in modules.items()
                      if energy_site_sunlight is None or w != "energycells") if workforce else 0
        habs = math.ceil(workers / data.hab["capacity"]) if workers else 0
        for w, per in data.worker_needs.items():
            need[w] = need.get(w, 0.0) + per * workers
        new: dict[str, int] = {}
        for w in order:
            if w in RAW or w not in R:
                continue
            r = R[w]
            rate = max(0.0, need.get(w, 0.0) - imports.get(w, 0.0))
            per_mod = r.out_h(sun_e if r.sunlight else 1.0)
            n = max(math.ceil(rate / per_mod), floor_modules.get(w, 0))
            if n:
                new[w] = n
                for i, q in r.inputs.items():   # full-capacity consumption => never under-supplied
                    need[i] = need.get(i, 0.0) + n * q * r.cycles_h()
        if new == modules:
            break
        modules = new
    else:
        raise RuntimeError("economy solver did not converge")

    # ---- balances
    prod_h = {w: n * R[w].out_h(sun_e if R[w].sunlight else 1.0) for w, n in modules.items()}
    cons_h: dict[str, float] = {}
    for w, n in modules.items():
        for i, q in R[w].inputs.items():
            cons_h[i] = cons_h.get(i, 0.0) + n * q * R[w].cycles_h()
    for w, per in data.worker_needs.items():
        cons_h[w] = cons_h.get(w, 0.0) + per * workers
    for w, q in external.items():
        cons_h[w] = cons_h.get(w, 0.0) + q
    wares = sorted(set(prod_h) | set(cons_h))
    balance = {w: dict(produced_h=round(prod_h.get(w, 0)), consumed_h=round(cons_h.get(w, 0)),
                       imported_h=round(imports.get(w, 0)),
                       surplus_h=round(prod_h.get(w, 0) + imports.get(w, 0) - cons_h.get(w, 0))) for w in wares}
    if any(b["surplus_h"] < 0 for w, b in balance.items() if w not in RAW):
        raise ValueError("incomplete production chain")

    # ---- miners (raw demand) and freighters (inter-site flows)
    cargo = {"solid": 30000.0, "gas": 30000.0, **(miner_cargo_m3 or {})}
    miners = {}
    for w in (*SOLID, *GAS):
        rate = max(0.0, cons_h.get(w, 0.0) - imports.get(w, 0.0))
        if rate:
            per_ship = cargo["solid" if w in SOLID else "gas"] / data.volume[w] * 60.0 / miner_trip_min
            miners[w] = dict(units_h=round(rate), m3_h=round(rate * data.volume[w]),
                             ships=math.ceil(rate / per_ship), per_ship_units_h=round(per_ship))
    flows_m3 = {}
    if energy_site_sunlight is not None and "energycells" in modules:
        energy_needed = max(0, cons_h.get("energycells", 0) - imports.get("energycells", 0))
        flows_m3["energycells: solar site -> industry"] = energy_needed * data.volume["energycells"]
    for w, q in external.items():
        flows_m3[f"{w}: industry -> shipyard/market"] = q * data.volume.get(w, 10)
    per_freighter = freighter_cargo_m3 * 60.0 / freighter_trip_min
    transports = {k: dict(m3_h=round(v), ships=math.ceil(v / per_freighter)) for k, v in flows_m3.items()}

    # ---- storage (buffer_hours of the largest of in/out flow per transport type)
    store: dict[str, float] = {}
    for w in wares:
        t = data.transport.get(w, "container")
        store[t] = store.get(t, 0.0) + max(prod_h.get(w, 0), cons_h.get(w, 0)) * data.volume.get(w, 10) * buffer_hours
    storage = {t: dict(m3=round(v), macro=STORAGE_L[t][0], modules=math.ceil(v / STORAGE_L[t][1]))
               for t, v in store.items() if t in STORAGE_L and v > 0}

    unverified = sorted({w for w in modules if not R[w].verified})
    layout = [dict(macro=R[w].module, count=n) for w, n in sorted(modules.items())]
    if habs:
        layout.append(dict(macro=data.hab["macro"], count=habs))
    layout += [dict(macro=s["macro"], count=s["modules"]) for s in storage.values()]
    stations = {"industry": layout}
    if energy_site_sunlight is not None and "energycells" in modules:  # solar farm is its own station
        ec = R["energycells"].module
        stations["industry"] = [m for m in layout if m["macro"] != ec]
        ec_m3 = prod_h["energycells"] * data.volume["energycells"] * buffer_hours
        stations["solar_farm"] = [dict(macro=ec, count=modules["energycells"]),
                                  dict(macro=STORAGE_L["container"][0], count=max(1, math.ceil(ec_m3 / STORAGE_L["container"][1])))]
    return dict(
        inputs=dict(shipyard_tier=shipyard_tier, factory_sunlight=sun_f, energy_site_sunlight=sun_e,
                    external_demand_h={k: round(v) for k, v in external.items()}),
        production_modules={w: dict(count=n, macro=R[w].module, per_module_h=round(R[w].out_h(sun_e if R[w].sunlight else 1)))
                            for w, n in sorted(modules.items())},
        workforce=dict(workers=workers, habitats=habs, habitat_macro=data.hab["macro"],
                       needs_h={w: round(p * workers) for w, p in data.worker_needs.items()}),
        balance=balance,
        miners=miners, miner_total=sum(m["ships"] for m in miners.values()),
        transports=transports, transport_total=sum(t["ships"] for t in transports.values()),
        storage=storage,
        layout_modules=layout,   # whole complex as one list
        stations=stations,       # per-site lists -> plans.layout_station / x4_design_station_plan (+ docks/piers)
        data_sources=data.sources,
        unverified_recipes=unverified,
        warnings=["Ship demand uses estimated class BOM. Add docks/piers for logistics; remote solar runs unstaffed."] +
                 ([f"recipes not verified against game data: {unverified}"] if unverified else []) +
                 ([f"factory sunlight {sun_f:.2f} < 0.5: build the solar farm in a bright sector "
                   f"(energy_site_sunlight) and haul energy cells"] if sun_f < 0.5 and energy_site_sunlight is None else []),
    )
