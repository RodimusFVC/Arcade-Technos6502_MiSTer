#!/usr/bin/env python3
"""Generate MRAs for the Technos6502 core straight from MAME source. Engine: RodimusCoresMaster_MiSTer/tools/mra_lib.py
(its docstring has the release layout, the ioctl index map and the game-ID block).

Usage:
    gen_mra.py <releases_dir> [set ...]      (no sets: every supported set)
    gen_mra.py --check                       every GAME() in DRIVERS accounted for, every ROM_START parsed
    gen_mra.py --rom-budget                  passaudit 5c: block-RAM pages of the index-0 map vs max-game packing

Index-0 layout (one packed store, per-board region bases; boards read it at their own bases):
    0x00000-0x35FFF  Shared ROM store (on-chip): each board's CPU programs (rebased to their lowest ROM address) and
                     graphics, packed from 0; the largest board (maniach) sets the size
    0x36000-0x361FF  colour PROM block (ROM_PARALLEL): read every pixel, same clock as the tile / sprite fetch
    0x36800-0x36FFF  maniach MC68705P5 EPROM (ROM_PARALLEL): loaded into the MCU's own 2K EPROM during the download
    0x40000-         sprites_ddr (ROM_OFFCHIP, DDR3 via ddr_rom): matmania / excthour / maniach / ssozumo sprites
"""
import sys
sys.path.insert(0, "/Work/Projects/RodimusCoresMaster_MiSTer/tools")
import mra_lib

PROM_BASE, MCU_BASE, DDR_BASE = 0x36000, 0x36800, 0x40000
V_BOGEYMAN, V_MYSTSTON, V_DOGFGT, V_TAGTEAM, V_MATMANIA, V_SSOZUMO, V_MANIACH = 1, 2, 3, 4, 5, 6, 7


def _layout(*regions):
    """(region, size) in pack order -> {region: (0, base, size)} from 0; proms -> the PROM block"""
    out, base = {}, 0
    for r, n in regions:
        out[r] = (0, base, n)
        base += n
    return out


class Core(mra_lib.Core):
    RBF = "Technos6502"
    DRIVERS = ["bogeyman.cpp", "mystston.cpp", "dogfgt.cpp", "tagteam.cpp", "matmania.cpp", "ssozumo.cpp"]
    PER_DRIVER = True
    MACRO_HEADERS = []
    CLK_HZ, FRAME_HZ = 48_000_000, 12_000_000 / 2 / (384 * 272)   # rtl/pll outclk_0; DECO CRTC 6 MHz, 384 x 272
    ART_NATIVE = (256, 240)
    FOUR_PLAYERS = True
    PORT_SLOTS = 6

    SUPPORTED = {
        ("bogeyman.cpp", "bogeyman", "empty_init"): V_BOGEYMAN,
        ("mystston.cpp", "mystston", "empty_init"): V_MYSTSTON,
        ("dogfgt.cpp", "dogfgt", "empty_init"): V_DOGFGT,
        ("tagteam.cpp", "tagteam", "empty_init"): V_TAGTEAM,
        ("matmania.cpp", "matmania", "empty_init"): V_MATMANIA,
        ("matmania.cpp", "maniach", "empty_init"): V_MANIACH,
        ("ssozumo.cpp", "ssozumo", "empty_init"): V_SSOZUMO,
    }

    # Last boot-time write to the hiscore.dat ranges, measured in the core (verilator board_tb +hw tap, 720 frames,
    # no inputs, 2026-12-02); same-layout clones use these. ssozumo: table done f3; its end sentinel 0787 (sprite RAM)
    # reads 40 only from f259, so the restore lands there.
    HISCORE_INIT_FRAME = {"bogeyman": 4, "mystston": 2, "dogfgt": 12, "bigprowr": 0, "matmania": 4, "ssozumo": 3,
                          "maniach": 4}
    # bigprowra: no hiscore.dat entry; it writes the same 303 bytes as bigprowr by f0 (board_tb tap, 2026-12-02)
    HISCORE_FROM = {"bigprowra": "bigprowr"}

    SERIES_BY_PARENT = {
        "bogeyman": ("Bogey Manor", "Platform"),
        "mystston": ("Mysterious Stones: Dr. John's Adventure", "Maze"),
        "dogfgt":   ("Acrobatic Dog-Fight", "Shooter"),
        "bigprowr": ("The Big Pro Wrestling!", "Sports"),
        "matmania": ("Mat Mania", "Sports"),
        "maniach":  ("Mania Challenge", "Sports"),
        "ssozumo":  ("Syusse Oozumou", "Sports"),
    }

    PORTS = [("P1",), ("P2",), ("DSW1",), ("DSW2",), ("-4",), ("-5",)]
    PORTS_BY_MACHINE = {
        "mystston": [("IN0",), ("IN1",), ("DSW0",), ("DSW1",), ("-4",), ("-5",)],
        "dogfgt":   [("P1",), ("P2",), ("DSW1",), ("DSW2",), ("DSW3",), ("-5",)],
        "matmania": [("IN0",), ("IN1",), ("DSW1",), ("DSW2",), ("-4",), ("-5",)],
        "maniach":  [("IN0",), ("IN1",), ("DSW1",), ("DSW2",), ("-4",), ("-5",)],
    }

    # CPU program regions start at the CPU's lowest ROM address (pre_place rebases them to 0)
    CPU_ROM_LO = {
        "bogeyman": {"maincpu": 0x4000},
        "mystston": {"maincpu": 0x4000},
        "dogfgt":   {"maincpu": 0x8000, "subcpu": 0x8000},
        "tagteam":  {"maincpu": 0x8000, "audiocpu": 0x4000},
        "matmania": {"maincpu": 0x4000, "audiocpu": 0x8000},
        "maniach":  {"maincpu": 0x4000, "audiocpu": 0x4000},
        "ssozumo":  {"maincpu": 0x6000, "audiocpu": 0x4000},
    }
    SPRITES_DDR = {"matmania", "maniach", "ssozumo"}

    REGIONS = {}
    REGION_OVERRIDE = {
        "bogeyman": _layout(("maincpu", 0xC000), ("chars", 0xB000), ("sprites", 0xC000), ("tiles", 0xF000)),
        "mystston": _layout(("maincpu", 0xC000), ("fgtiles_sprites", 0xC000), ("bgtiles", 0xC000)),
        "dogfgt":   _layout(("maincpu", 0x8000), ("subcpu", 0x8000), ("tiles", 0x6000), ("sprites", 0x12000)),
        "tagteam":  _layout(("maincpu", 0x8000), ("audiocpu", 0xC000), ("gfx", 0x12000)),
        "matmania": _layout(("maincpu", 0xC000), ("audiocpu", 0x8000), ("chars", 0x6000), ("tiles", 0xC000)),
        "maniach":  _layout(("maincpu", 0xC000), ("audiocpu", 0xC000), ("chars", 0x6000), ("tiles", 0x18000)),
        "ssozumo":  _layout(("maincpu", 0xA000), ("audiocpu", 0xC000), ("fgtiles", 0x6000), ("bgtiles", 0x6000)),
    }
    for _m in REGION_OVERRIDE:
        REGION_OVERRIDE[_m]["proms"] = (0, PROM_BASE, 0x200)
    REGION_OVERRIDE["maniach"]["mcu:mcu"] = (0, MCU_BASE, 0x800)
    for _m in SPRITES_DDR:
        REGION_OVERRIDE[_m]["sprites_ddr"] = (0, DDR_BASE, 0x54000)
    IGNORED_REGIONS = {"pals", "plds"}

    ROM_PARALLEL = {"proms": "colour PROM lookup every pixel, in the same clock as the tile / sprite ROM fetch",
                    "mcu:mcu": "MC68705 internal EPROM: the MCU fetches it every cycle, alongside both CPUs"}
    ROM_OFFCHIP = {"sprites_ddr": "matmania / excthour / maniach (336 KB) and ssozumo (120 KB) sprite ROMs: block RAM "
                                  "cannot hold them (owner OK 2026-12-02, if the fetch rate holds)"}

    def pre_place(self, segs, g, variant):
        lo, m = self.CPU_ROM_LO.get(g["machine"], {}), g["machine"]
        out = []
        for s in segs:
            r = s["region"]
            if r in lo:
                s = dict(s, dst=s["dst"] - lo[r])
            elif r == "sprites" and m in self.SPRITES_DDR:
                s = dict(s, region="sprites_ddr")
            out.append(s)
        return out


if __name__ == "__main__":
    Core().main(sys.argv)
