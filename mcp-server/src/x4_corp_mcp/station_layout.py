"""Collision-free 3D layout engine for X4: Foundations construction plans (9.00).

Pure Python, no game access needed.  Positions are metres in plan space
(X4: left-handed, +Y up, +Z forward, yaw rotates +Z towards +X).

Pipeline:  classify -> calibrated sizes -> zone/tier planning ->
           pinned modules -> inner tiers (extreme-point packing) ->
           outward modules (ray marching with approach corridors) ->
           recenter -> verify_no_overlap -> recommended_plot_size -> XML.
"""

from __future__ import annotations

import math
import re
import xml.etree.ElementTree as ET
from dataclasses import dataclass, field
from heapq import heappop, heappush
from typing import Any, Iterable

Vec = tuple[float, float, float]


# --------------------------------------------------------------------------- geometry
@dataclass(frozen=True)
class Box:
    lo: Vec
    hi: Vec

    @staticmethod
    def around(center: Vec, size: Vec) -> "Box":
        h = tuple(s / 2 for s in size)
        return Box(tuple(c - e for c, e in zip(center, h)), tuple(c + e for c, e in zip(center, h)))

    def overlaps(self, other: "Box", gap: float = 0.0) -> bool:
        """True if boxes are closer than ``gap`` on every axis (gap=0 -> strict overlap)."""
        return all(self.lo[i] < other.hi[i] + gap and other.lo[i] < self.hi[i] + gap for i in range(3))

    def union(self, other: "Box") -> "Box":
        return Box(tuple(map(min, self.lo, other.lo)), tuple(map(max, self.hi, other.hi)))

    @property
    def size(self) -> Vec:
        return tuple(h - l for l, h in zip(self.lo, self.hi))

    @property
    def center(self) -> Vec:
        return tuple((l + h) / 2 for l, h in zip(self.lo, self.hi))


def rotated_size(size: Vec, yaw_deg: float) -> Vec:
    """World AABB extents of a box rotated around Y (exact for 0/90/180/270, conservative otherwise)."""
    c, s = abs(math.cos(math.radians(yaw_deg))), abs(math.sin(math.radians(yaw_deg)))
    w, h, d = size
    return (w * c + d * s, h, w * s + d * c)


# --------------------------------------------------------------------------- classification
@dataclass(frozen=True)
class ModuleClass:
    kind: str
    size: Vec                 # full extents (x width, y height, z length) in metres, incl. safety margin
    zone: str                 # core | production | energy | habitat | defence | misc | dock | wharf | shipyard | pier
    corridor: float = 0.0     # clear approach corridor length along the module's local +Z (outward)
    order: int = 50           # placement priority inside its zone (low = first)


OUTWARD_ZONES = {"dock", "wharf", "shipyard", "pier"}

# First match wins.  Sizes are deliberately conservative (+15..30 % over visual hull);
# Terran modules below use measured extents instead.
MODULE_CLASSES: list[tuple[re.Pattern[str], ModuleClass]] = [
    (re.compile(r"^pier_.*_03"),                     ModuleClass("pier_3arm",   (2400, 900, 2400), "pier", 3000, 10)),
    (re.compile(r"^pier_.*_02"),                     ModuleClass("pier_2arm",   (2000, 800, 1500), "pier", 2500, 11)),
    (re.compile(r"^pier_"),                          ModuleClass("pier_1arm",   (1500, 800, 1000), "pier", 2500, 12)),
    (re.compile(r"^buildmodule_.*(ships_xl|_xl_|_xl$)"), ModuleClass("shipyard_xl", (2800, 1700, 3600), "shipyard", 4000, 1)),
    (re.compile(r"^buildmodule_.*(ships_l|_l_|_l$)"),    ModuleClass("shipyard_l",  (1900, 1200, 2600), "shipyard", 3000, 2)),
    (re.compile(r"^buildmodule_.*equip"),            ModuleClass("equipdock",   (1200, 800, 1200), "wharf", 1500, 21)),
    (re.compile(r"^buildmodule_"),                   ModuleClass("wharf_sm",    (1200, 800, 1300), "wharf", 1500, 20)),
    (re.compile(r"^dockarea_"),                      ModuleClass("dock_sm",     (1100, 700, 1100), "dock", 1500, 30)),
    (re.compile(r"^storage_.*_l_"),                  ModuleClass("storage_l",   (850, 850, 850), "core", order=10)),
    (re.compile(r"^storage_.*_m_"),                  ModuleClass("storage_m",   (550, 550, 550), "core", order=11)),
    (re.compile(r"^storage_"),                       ModuleClass("storage_s",   (380, 380, 380), "core", order=12)),
    (re.compile(r"^hab_.*_l_"),                      ModuleClass("hab_l",       (1100, 650, 1100), "habitat", order=10)),
    (re.compile(r"^hab_.*_m_"),                      ModuleClass("hab_m",       (750, 500, 750), "habitat", order=11)),
    (re.compile(r"^hab_"),                           ModuleClass("hab_s",       (500, 400, 500), "habitat", order=12)),
    (re.compile(r"^prod_.*energycells"),             ModuleClass("solar",       (1700, 500, 1700), "energy", order=10)),
    (re.compile(r"^prod_.*(computronicsubstrate|siliconcarbide|metallicmicrolattice)"),
                                                     ModuleClass("prod_heavy",  (1500, 900, 1900), "production", order=10)),
    (re.compile(r"^(prod_|proc_)"),                  ModuleClass("prod",        (1100, 700, 1500), "production", order=20)),
    (re.compile(r"^defence_.*(_l_|disc|bastion)"),   ModuleClass("defence_l",   (1000, 800, 1000), "defence", order=10)),
    (re.compile(r"^defence_"),                       ModuleClass("defence_m",   (650, 550, 650), "defence", order=11)),
    (re.compile(r"^(struct_|cnct_|connect)"),        ModuleClass("structure",   (600, 600, 600), "misc", order=50)),
]
UNKNOWN_CLASS = ModuleClass("unknown", (1500, 1000, 1500), "misc", 0, 90)


# X4 9.00 ego_dlc_terran: per axis 2 * max(abs(connection offset + part center)
# + part size.max), including reserved volumes, plus 15%, rounded up to 10 m.
TERRAN_SIZES = {
    "buildmodule_ter_equip_l_macro": (1920, 1900, 2130),
    "buildmodule_ter_equip_m_dockarea_01_macro": (1380, 620, 930),
    "buildmodule_ter_equip_xl_macro": (2310, 3010, 2950),
    "buildmodule_ter_ships_l_macro": (1910, 1570, 2810),
    "buildmodule_ter_ships_m_dockarea_01_macro": (1380, 620, 930),
    "buildmodule_ter_ships_xl_macro": (4150, 2810, 2950),
    "defence_ter_claim_01_macro": (450, 2300, 930),
    "defence_ter_disc_01_macro": (930, 470, 920),
    "defence_ter_tube_01_macro": (290, 250, 930),
    "dockarea_ter_m_station_01_hightech_macro": (1390, 470, 1390),
    "dockarea_ter_m_station_01_standard_macro": (1390, 470, 1390),
    "hab_ter_l_01_macro": (1850, 460, 1850),
    "hab_ter_m_01_macro": (1380, 460, 1390),
    "hab_ter_s_01_macro": (930, 460, 930),
    "pier_ter_harbor_01_macro": (8740, 2300, 8740),
    "pier_ter_harbor_02_macro": (13800, 2300, 2760),
    "pier_ter_harbor_03_macro": (6440, 2300, 9200),
    "pier_ter_harbor_04_macro": (9200, 9200, 9200),
    "pier_ter_harbor_05_macro": (8280, 2300, 2760),
    "pier_ter_tradestation_01_macro": (9200, 2300, 11500),
    "prod_ter_computronicsubstrate_macro": (1380, 1440, 770),
    "prod_ter_energycells_macro": (460, 60, 1150),
    "prod_ter_medicalsupplies_macro": (930, 2930, 520),
    "prod_ter_metallicmicrolattice_macro": (930, 1650, 930),
    "prod_ter_mre_macro": (710, 2760, 400),
    "prod_ter_proteinpaste_macro": (1390, 460, 1390),
    "prod_ter_scrap_recycler_macro": (930, 7820, 1850),
    "prod_ter_siliconcarbide_macro": (930, 1840, 770),
    "prod_ter_stimulants_macro": (1380, 1780, 770),
    "storage_ter_l_container_01_macro": (920, 1850, 920),
    "storage_ter_l_liquid_01_macro": (920, 1850, 920),
    "storage_ter_l_solid_01_macro": (920, 1850, 920),
    "storage_ter_m_container_01_macro": (910, 1390, 930),
    "storage_ter_m_container_tradestation_01_macro": (460, 2300, 430),
    "storage_ter_m_liquid_01_macro": (910, 1390, 930),
    "storage_ter_m_solid_01_macro": (910, 1390, 930),
    "storage_ter_s_container_01_macro": (470, 930, 480),
    "storage_ter_s_liquid_01_macro": (470, 930, 480),
    "storage_ter_s_liquid_tradestation_01_macro": (750, 470, 700),
    "storage_ter_s_solid_01_macro": (470, 930, 480),
    "struct_ter_base_01_macro": (360, 140, 470),
    "struct_ter_base_02_macro": (360, 140, 930),
    "struct_ter_base_03_macro": (460, 140, 3070),
    "struct_ter_cross_01_macro": (930, 470, 930),
    "struct_ter_vertical_01_macro": (360, 470, 320),
    "struct_ter_vertical_02_macro": (370, 930, 320),
}


def classify(macro: str, overrides: dict[str, Vec] | None = None) -> ModuleClass:
    base = next((cls for rx, cls in MODULE_CLASSES if rx.search(macro)), UNKNOWN_CLASS)
    overrides = overrides or TERRAN_SIZES
    if macro in overrides:
        size = tuple(float(v) for v in overrides[macro])
        return ModuleClass(base.kind, size, base.zone, base.corridor, base.order)  # type: ignore[arg-type]
    return base


# --------------------------------------------------------------------------- layout
@dataclass
class Placed:
    index: int
    macro: str
    cls: ModuleClass
    pos: Vec
    yaw: float
    box: Box
    corridor: Box | None = None
    pinned: bool = False


@dataclass
class LayoutResult:
    placed: list[Placed]
    envelope: Box
    recommended_plot_size_km: Vec
    collisions: list[tuple[int, int, str]]
    warnings: list[str] = field(default_factory=list)

    @property
    def no_overlap(self) -> bool:
        return not self.collisions

    @property
    def recommended_plot_size(self) -> dict[str, int]:
        return {f"size_{axis}": int(km * 1000) for axis, km in zip("xyz", self.recommended_plot_size_km)}

    def report(self) -> dict[str, Any]:
        return dict(
            no_overlap=self.no_overlap,
            collisions=self.collisions,
            module_count=len(self.placed),
            envelope_m=[round(v) for v in self.envelope.size],
            recommended_plot_size=self.recommended_plot_size,
            recommended_plot_size_km=list(self.recommended_plot_size_km),
            by_kind={k: sum(p.cls.kind == k for p in self.placed) for k in sorted({p.cls.kind for p in self.placed})},
            warnings=self.warnings,
        )


# Vertical tier stack (top -> bottom); outward zones are ray-placed around the core tiers.
TIER_ORDER = ["defence_top", "energy", "production", "core", "habitat", "misc"]
ANGLES = {  # preferred approach headings (deg, 0=+Z north, 90=+X east)
    "shipyard": [90, 270, 0, 180, 45, 135, 225, 315],
    "pier":     [0, 180, 90, 270, 45, 225, 135, 315],
    "wharf":    [45, 135, 225, 315, 0, 90, 180, 270],
    "dock":     [315, 45, 135, 225, 0, 90, 180, 270],
}


class Layout:
    def __init__(self, gap: float = 200.0, plot_margin: float = 500.0, max_plot_km: float = 20.0):
        self.gap = gap
        self.plot_margin = plot_margin
        self.max_plot_km = max_plot_km
        self.placed: list[Placed] = []
        self._frontiers = {}

    # -- collision primitives
    def _free(self, box: Box, corridor: Box | None) -> bool:
        for p in self.placed:
            if box.overlaps(p.box, self.gap):
                return False
            if p.corridor is not None and box.overlaps(p.corridor, self.gap / 2):
                return False
            if corridor is not None and corridor.overlaps(p.box, self.gap / 2):
                return False
        return True

    @staticmethod
    def _corridor(cls: ModuleClass, pos: Vec, yaw: float) -> Box | None:
        if not cls.corridor:
            return None
        th = math.radians(yaw)
        dx, dz = math.sin(th), math.cos(th)
        start = cls.size[2] / 2          # leave the module face
        mid = start + cls.corridor / 2
        c = (pos[0] + dx * mid, pos[1], pos[2] + dz * mid)
        mouth = (cls.size[0], cls.size[1], cls.corridor)  # mouth = module width x height
        return Box.around(c, rotated_size(mouth, yaw))

    # -- inner tiers: extreme-point packing around the tier anchor
    def _place_inner(self, idx: int, macro: str, cls: ModuleClass, y: float, yaw: float) -> Placed:
        size = rotated_size(cls.size, yaw)
        w, h, d = size
        # A rejected position stays occupied. Reuse the candidate heap for
        # identical boxes, especially large solar arrays in low sunlight.
        key = (size, y)
        seen, heap = self._frontiers.get(key, (0, [(0.0, 0.0, 0.0)]))
        cands = []
        g = self.gap
        for p in self.placed[seen:]:
            if abs(p.pos[1] - y) > (h + p.box.size[1]) / 2 + g:
                continue  # different tier
            (x0, _, z0), (x1, _, z1) = p.box.lo, p.box.hi
            cx, cz = p.box.center[0], p.box.center[2]
            for z in (cz, z0 + d / 2, z1 - d / 2):
                cands += [(x1 + g + w / 2, z), (x0 - g - w / 2, z)]
            for x in (cx, x0 + w / 2, x1 - w / 2):
                cands += [(x, z1 + g + d / 2), (x, z0 - g - d / 2)]
        for x, z in set(cands):
            heappush(heap, (round(math.hypot(x, z), 1), x, z))
        self._frontiers[key] = len(self.placed), heap
        while heap:
            _, x, z = heappop(heap)
            box = Box.around((x, y, z), size)
            if self._free(box, None):
                return Placed(idx, macro, cls, (x, y, z), yaw, box)
        return self._spiral(idx, macro, cls, y, yaw)

    def _spiral(self, idx: int, macro: str, cls: ModuleClass, y: float, yaw: float) -> Placed:
        step = max(cls.size[0], cls.size[2]) / 2 + self.gap
        r = step
        while True:  # terminates: eventually beyond every reserved volume
            n = max(8, int(2 * math.pi * r / step))
            for k in range(n):
                a = 2 * math.pi * k / n
                pos = (r * math.sin(a), y, r * math.cos(a))
                box = Box.around(pos, rotated_size(cls.size, yaw))
                if self._free(box, None):
                    return Placed(idx, macro, cls, pos, yaw, box)
            r += step

    # -- outward modules: ray marching with approach corridor pointing away from centre
    def _place_outward(self, idx: int, macro: str, cls: ModuleClass, tiers: list[float], used: dict[float, int], heading: float | None) -> Placed:
        best: tuple[float, Placed] | None = None
        angles = ANGLES[cls.zone] if heading is None else [heading]
        for rank, ang in enumerate(angles):
            yaw = ang
            size = rotated_size(cls.size, yaw)
            dx, dz = math.sin(math.radians(ang)), math.cos(math.radians(ang))
            step = max(150.0, min(size[0], size[2]) / 3)
            for y in tiers:
                r = max(size[0], size[2]) / 2
                while r < 60_000:
                    pos = (dx * r, y, dz * r)
                    box = Box.around(pos, size)
                    cor = self._corridor(cls, pos, yaw)
                    if self._free(box, cor):
                        # prefer short radius, preferred heading, and spreading over headings
                        score = r + rank * 400 + used.get(ang, 0) * 2500 + abs(y) * 0.3
                        if best is None or score < best[0]:
                            best = (score, Placed(idx, macro, cls, pos, yaw, box, cor))
                        break
                    r += step
        if best is None:
            raise ValueError("no free approach corridor within 60 km; split this station")
        used[best[1].yaw] = used.get(best[1].yaw, 0) + 1
        return best[1]

    # -- tiers
    def _tier_levels(self, items: list[tuple[int, str, ModuleClass]]) -> dict[str, float]:
        height = {t: 0.0 for t in TIER_ORDER}
        for _, _, cls in items:
            t = "defence_top" if cls.zone == "defence" else cls.zone
            if t in height:
                height[t] = max(height[t], cls.size[1])
        levels, y = {}, 0.0
        # core at y=0, stack upwards then downwards
        levels["core"] = 0.0
        y = height["core"] / 2
        for t in ("production", "energy", "defence_top"):
            if height[t]:
                y += self.gap * 2 + height[t] / 2
                levels[t] = y
                y += height[t] / 2
        y = -height["core"] / 2
        for t in ("habitat", "misc"):
            if height[t]:
                y -= self.gap * 2 + height[t] / 2
                levels[t] = y
                y -= height[t] / 2
        return levels

    def run(self, modules: list[dict[str, Any]], overrides: dict[str, Vec] | None = None) -> LayoutResult:
        self.placed = []
        self._frontiers.clear()
        warnings: list[str] = []
        items: list[tuple[int, str, ModuleClass]] = []
        pinned: list[tuple[int, str, ModuleClass, dict[str, Any]]] = []
        if not modules or not math.isfinite(self.gap) or self.gap < 0:
            raise ValueError("modules and a finite nonnegative gap are required")
        headings = {}
        idx = 0
        for spec in modules:
            macro = str(spec.get("macro") or "").strip()
            if not macro:
                raise ValueError(f"module spec #{len(items) + 1} is missing 'macro'")
            cls = classify(macro, overrides)
            if cls is UNKNOWN_CLASS:
                warnings.append(f"unknown macro class, using conservative 1.5 km box: {macro}")
            count = spec.get("count", 1)
            if type(count) is not int or count < 1:
                raise ValueError("count must be a positive integer")
            if idx + count > 2048:
                raise ValueError("split layouts over 2048 modules into multiple stations")
            if not all(math.isfinite(float(spec.get(k, 0))) for k in ("x", "y", "z", "yaw")):
                raise ValueError("coordinates and yaw must be finite")
            for _ in range(count):
                idx += 1
                if "yaw" in spec:
                    headings[idx] = round(float(spec["yaw"]) % 360, 1)
                if any(k in spec for k in ("x", "y", "z")):
                    pinned.append((idx, macro, cls, spec))
                else:
                    items.append((idx, macro, cls))

        for i, macro, cls, spec in pinned:  # user-fixed positions are reserved first and verified
            pos = (float(spec.get("x", 0)), float(spec.get("y", 0)), float(spec.get("z", 0)))
            yaw = headings.get(i, 0.0)
            size = rotated_size(cls.size, yaw)
            box = Box.around(pos, size)
            if not self._free(box, self._corridor(cls, pos, yaw)):
                warnings.append(f"pinned module #{i} {macro} has less clearance than requested")
            self.placed.append(Placed(i, macro, cls, pos, yaw, box, self._corridor(cls, pos, yaw), True))

        levels = self._tier_levels(items)
        inner = sorted((it for it in items if it[2].zone not in OUTWARD_ZONES),
                       key=lambda it: (TIER_ORDER.index("defence_top" if it[2].zone == "defence" else it[2].zone),
                                       it[2].order, -it[2].size[0] * it[2].size[2], it[0]))
        for i, macro, cls in inner:
            tier = "defence_top" if cls.zone == "defence" else cls.zone
            self.placed.append(self._place_inner(i, macro, cls, levels.get(tier, 0.0), headings.get(i, 0.0)))

        # outward: biggest first (shipyards, piers), then wharfs, docks.  Docks/wharfs may use the core
        # or habitat tier (open space below production), L/XL traffic stays on the core tier.
        zone_rank = {"shipyard": 0, "pier": 1, "wharf": 2, "dock": 3}
        outward = sorted((it for it in items if it[2].zone in OUTWARD_ZONES),
                         key=lambda it: (zone_rank[it[2].zone], it[2].order, it[0]))
        used: dict[str, dict[float, int]] = {}
        for i, macro, cls in outward:
            tiers = [0.0] if cls.zone in ("shipyard", "pier") else sorted({0.0, levels.get("habitat", 0.0)})
            self.placed.append(self._place_outward(i, macro, cls, tiers, used.setdefault(cls.zone, {}), headings.get(i)))

        return self._finish(warnings)

    def _finish(self, warnings: list[str]) -> LayoutResult:
        env = self.placed[0].box
        for p in self.placed[1:]:
            env = env.union(p.box)
        if not any(p.pinned for p in self.placed):  # recenter so the plan is symmetric inside the plot
            c = env.center
            d = (-c[0], -c[1], -c[2])
            for p in self.placed:
                p.pos = tuple(a + b for a, b in zip(p.pos, d))  # type: ignore[assignment]
        # Audit the actual decimal coordinates emitted to XML, including pins.
        for p in self.placed:
            p.pos = tuple(round(v, 1) for v in p.pos)
            p.box = Box.around(p.pos, rotated_size(p.cls.size, p.yaw))
            p.corridor = self._corridor(p.cls, p.pos, p.yaw)
        env = self.placed[0].box
        for p in self.placed[1:]:
            env = env.union(p.box)
        collisions = verify_no_overlap(self.placed)
        plot = tuple(float(math.ceil((max(abs(lo), abs(hi)) + self.plot_margin) / 500)) for lo, hi in zip(env.lo, env.hi))
        if max(plot) > self.max_plot_km:
            warnings.append(f"plan needs {plot} km plot, above the {self.max_plot_km} km limit: split into several stations")
        return LayoutResult(sorted(self.placed, key=lambda p: p.index), env, plot, collisions, warnings)  # type: ignore[arg-type]


def verify_no_overlap(placed: Iterable[Placed], gap: float = 0.0) -> list[tuple[int, int, str]]:
    """Independent O(n^2) audit: module-module and module-corridor intersections."""
    items = list(placed)
    bad: list[tuple[int, int, str]] = []
    for a_i, a in enumerate(items):
        for b in items[a_i + 1:]:
            if a.box.overlaps(b.box, gap):
                bad.append((a.index, b.index, "module/module"))
            if a.corridor is not None and a.corridor.overlaps(b.box):
                bad.append((a.index, b.index, "corridor/module"))
            if b.corridor is not None and b.corridor.overlaps(a.box):
                bad.append((b.index, a.index, "corridor/module"))
    return bad


# --------------------------------------------------------------------------- XML
def plan_to_xml(plan_id: str, name: str, placed: list[Placed]) -> str:
    root = ET.Element("plans")
    plan = ET.SubElement(root, "plan", {"id": plan_id, "name": name})
    for n, p in enumerate(sorted(placed, key=lambda p: p.index), 1):
        entry = ET.SubElement(plan, "entry", {"index": str(n), "macro": p.macro})
        off = ET.SubElement(entry, "offset")
        ET.SubElement(off, "position", {a: f"{v:.1f}" for a, v in zip("xyz", p.pos)})
        if p.yaw % 360:
            ET.SubElement(off, "rotation", {"yaw": f"{p.yaw % 360:.1f}", "pitch": "0.0", "roll": "0.0"})
    ET.indent(root, space="  ")
    return '<?xml version="1.0" encoding="UTF-8"?>\n' + ET.tostring(root, encoding="unicode") + "\n"


def layout_station(modules: list[dict[str, Any]], *, gap: float = 200.0, plot_margin: float = 500.0) -> LayoutResult:
    result = Layout(gap=gap, plot_margin=plot_margin).run(modules)
    if result.collisions:
        raise ValueError(f"layout produced collisions: {result.collisions[:5]}")
    return result
