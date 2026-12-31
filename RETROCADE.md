# Game Boy / Game Boy Color on the Papilio Retrocade

The MiSTer Gameboy core (GPL-3.0) from [open-pocket-gbc](https://github.com/LakoMoor/open-pocket-gbc) by LakoMoor, wrapped in the Retrocade shell:
ESP32-S3 FPGA-Companion link, cartridge `.gb` / `.gbc` files read from the SD card inside the FPGA, 16-bit external SDRAM,
HDMI picture and sound, saves on the SD card.

Status: **works on the board** (Dec 31 2026, SRAM load): Libbet and uCity run with an Xbox BLE pad, GBC colours are right,
HDMI sound is loud and clear, and a saved uCity city survives a core reload.

Bitstream: `gb_retrocade.bin` (907,418 bytes, GW2A-LV18 on the Tang Primer 20K).

## Use

1. SD card: copy your own `.gb` and `.gbc` files into `/roms` (any folder works). Games are not included.
2. Load the core with Papilio Loader (needs FPGA-Companion v2.2.12 or newer; see Saves below for the automatic save file).
3. Open the menu, choose **Cartridge:** and pick a file. The core starts when the menu is closed.
4. **Model: Auto** picks Game Boy or Game Boy Color from the cartridge header. Fast boot skips the boot logo.

### Pad (Xbox layout, Nintendo positions)

| Game Boy | Xbox pad |
|---|---|
| A | B or Y |
| B | A or X |
| Start | Menu |
| Select | View |
| D-pad | D-pad |

**System > Swap A/B** reverses A and B. Companion opens the menu when Select and Start are held together for 1 second, or
with the pad's Xbox button.

### Menu

| Setting | Choices |
|---|---|
| Cartridge / Save | file pickers (Save is filled in automatically, see below) |
| System > Model | Auto, Game Boy, Game Boy Color |
| System > Fast boot | off, on |
| System > Volume | x1, x2, x4 (default), x8: the Game Boy output is quiet, the gain clips instead of wrapping |
| System > Swap A/B | off, on |
| Display > Mode | Sharp, LCD grid, Scanlines |
| Display > DMG palette | Grey, Green, Pocket, Light, Amber, Contrast |
| Display > GBC colours | Raw, LCD correct (default) |
| Reset | restarts the game |

## Saves

The core copies a mounted save file into the cartridge RAM before the game starts, and writes changed sectors back 2 seconds
after the game's last cartridge-RAM write, and when the menu opens or the game is reset.

With an FPGA-Companion that has the automatic save (branch `feature/auto-sav`, not released at the time of writing) the file
`<rom name>.sav` next to the ROM is created (zero filled, 128 KB) and mounted when a cartridge is picked. With an older
Companion the Save picker stays empty: pick a 128 KB file yourself (any file of that size works) and the core keeps the saves in it.

## Build

Gowin 1.9.11.03 (Education), from the repository root: `gw_sh build_retrocade.tcl` (about 6 minutes). Output:
`impl/pnr/gb_retrocade.bin`. Environment options: `RC_DEBUG=1` (status boxes over the picture), `SDRAM_PHASE=<degrees>`.

| | Retrocade build |
|---|---|
| Logic | 57% (11,658 / 20,736) |
| Registers | 38% |
| BSRAM | 41 / 46 |
| clk_sys (33.75 MHz target) | 32.0 MHz, 9 failing endpoints, worst slack -2.3 ns (CPU side, clock-enable gated; no visible problem on the board) |
| hclk (27 MHz) | 77 MHz |

## What was changed for the Retrocade (`rtl/retrocade/`)

| File | What |
|---|---|
| `gb_retrocade_top.sv` | Top: PLLs, Game Boy core, Companion link, pads, SDRAM, HDMI, audio gain |
| `companion_gb.v`, `companion/` | Companion link (HID pads, sysctrl menu values, OSD, SD sector engine) |
| `gb_rom_feeder.sv` | Reads the cartridge file sector by sector and feeds the core's loader. Holds each data word stable until the core stored it (the core stores on a clock enable up to 8 cycles later) |
| `gb_save.sv` | Copies the save file into cartridge RAM and writes changed sectors back |
| `sdram16.sv` | 16-bit SDRAM controller; cartridge ROM at 0, cartridge RAM at 0x800000 |
| `pll_gb_rc.v` | 33.75 MHz system clock and SDRAM clock at **247.5 degrees** (180 degrees reads wrong data on the board; 225 to 270 work) |
| `gb.xml` | The menu, with the Save picker marked `auto` for the Companion |
| `retrocade.cst`, `.sdc` | Pins and timing |

Debug overlay (`RC_DEBUG=1`): status boxes at the top left of the HDMI picture, layout in the comments of `gb_retrocade_top.sv`.

## Not done

- Not tested: the MBC1, MBC3 (with real-time clock), MBC5 and HuC mappers beyond the two included games, Game Boy Color
  double speed in a long game session, the second pad.
- Cartridge RAM is limited to 128 KB (32 KB is typical for Game Boy games; larger needs a bigger save file).
- 720p output, link cable, Super Game Boy borders, the real-time clock saving are not built.
- The clk_sys timing miss above is not fixed.

## Licenses and credits

GPL-3.0 (see `LICENSE`), as the upstream core. Derived from the MiSTer Gameboy core (GPL-3.0) via LakoMoor's open-pocket-gbc;
the SameBoy boot ROMs (MIT, see `rtl/gb_port/BOOTROM_LICENSE_NOTE.md`) are included; the Retrocade shell comes from the
Papilio Retrocade cores (snescore). Games are not included in the release: bring your own cartridge files. The included
homebrew test games in `games/` are µCity (GPL-3.0, AntonioND) and Libbet and the Magic Floor (zlib, Damian Yerrick).
Game Boy and Game Boy Color are trademarks of Nintendo; this project is not affiliated with Nintendo.
