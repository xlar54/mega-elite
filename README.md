# ELITE for the MEGA65

A native MEGA65 port informed by the C64 version of Elite.

## Approach

Rather than literally translate the C64 source line-for-line (which is intimately
wedded to VIC-II hardware sprites, multi-colour bitmap mode, the SID, the
KERNAL/IEC disk loader, the split-screen raster IRQ, and the 64K memory map),
this is a **fresh native MEGA65 build** that cherry-picks the durable parts of
the original and pairs them with native MEGA65 platform code.

| Reuse from C64 Elite | Re-write for MEGA65 |
|----------------------|---------------------|
| Math routines (sine/cosine, matrix rotation, `LL9` 3D projection, `MULT3`/`MAS3`...) | Drawing primitives (use FCM via m65-fcm) |
| Game logic (galaxy seed, trade prices, mission state, AI tables) | Sound (MEGA65 SID + DMA audio) |
| Recursive token decoder + token tables (WORDS, IANTOK) | Input (MEGA65 keyboard + joystick + mouse) |
| Ship blueprints (33 ships' vertices/edges/faces, in `SHIPS.bin`) | Frame pacing / IRQ scheme |
| Dashboard image, font | Save/load (SD card via Hyppo, not IEC) |

The original source assembles cleanly under 64tass via the BeebAsm-to-64tass
preprocessor we built, but it is kept as a **reference asset**, not a runtime.
The build does not include any of it; new code in `src/main.asm` (and future
files) cherry-picks routines and data on a "first need it, port it" basis.

## Layout

```
mega-elite/
  64tass.exe                           assembler (Win)
  c1541.exe                            d81 packager
  build.bat                            normal build (assemble main + pack + run)
  tools/
    preprocess.py                      BeebAsm -> 64tass converter (developer tool)
    split_binaries.py                  splits combined source/data into per-section bins
    regenerate_reference.bat           one-shot: regenerate src/generated/ + target/*.bin
  src/
    main.asm                           BASIC stub + entry + graphics library
    graphics/                          copy of m65-fcm graphics routines
    generated/                         AUTO-GENERATED from temp_c64_elite/ (reference)
      elite-build-options.asm
      elite-sprites.asm
      elite-loader.asm
      elite-data.asm
      elite-source.asm
      elite-prelude.asm                hand-written constants (TRUE/FALSE/PI)
  target/                              build outputs (.prg, .d81). Per-section
                                       reference bins (SPRITE.bin, ELTA.bin etc.)
                                       go here when regenerate_reference is run.
  temp_c64_elite/                      upstream BeebAsm clone (read-only reference)
```

## Building

Run `build.bat` from a Command Prompt at the project root:

```
build.bat
```

That assembles `src/main.asm`, packs the PRG into `target/mega-elite.d81`, and
launches Xemu. Nothing else.

If you want to refresh the reference assets in `src/generated/` and `target/*.bin`
(after pulling upstream `temp_c64_elite/` changes, after editing
`tools/preprocess.py`, or before cherry-picking a new routine):

```
tools\regenerate_reference.bat
```

That runs the preprocessor and assembles each Elite section to its own raw
binary, splitting the combined outputs into per-section files
(`SPRITE.bin`, `LODATA.bin`, `IANTOK.bin`, `WORDS.bin`, `SHIPS.bin`,
`ELTA.bin` … `ELTK.bin`) which you can `.binary` into `main.asm` as you go.

## What's verified

The reference-regeneration pipeline produces these byte-for-byte against the
upstream pre-assembled binaries (when last verified):

| Section | Match |
|---------|-------|
| `SPRITE.bin` (448 B) | byte-for-byte |
| `WORDS.bin` (1024 B), `IANTOK.bin` (3789 B), `LODATA.bin` (5632 B), `SHIPS.bin` (8077 B) | byte-for-byte |
| `ELTK.bin` (6156 B) | byte-for-byte |
| `COMLOD.unprot.bin` | byte-for-byte modulo a 5-byte trailing pad that `elite-checksum.py` appends post-assembly |
| `ELTA.bin` … `ELTJ.bin` | content correct; minor 1-byte shift in absolute-address operands that the section-boundary gap absorbs (harmless for cherry-picking) |

So when we cherry-pick a routine or data table from the converted source, we
have high confidence the bytes match what the original game ran.

## Status

* [x] Project skeleton and 64tass build system in place.
* [x] m65-fcm graphics library compiled in and callable.
* [x] BeebAsm-to-64tass preprocessor (developer tool) handles all five
      upstream files; per-section binaries verified.
* [x] Title-screen launchpad rendering via FCM.
* [ ] Render Elite text via the recursive token decoder (port `TT27` family
      from `src/generated/elite-source.asm`, feed it the `WORDS.bin` data).
* [ ] Cobra Mk III wireframe via `LL9` projection + FCM `draw_line`.
* [ ] Cockpit view, dashboard, input, sound, save/load.

The `temp_c64_elite/` clone, `src/generated/` converted source, and
`target/*.bin` per-section binaries are the asset library we mine from.
Mark Moxon's commentary inside `temp_c64_elite/1-source-files/` is an
invaluable companion when porting any individual routine.

**Game Controls**

Flight

Space: speed up
?: slow down
<: roll left
>: roll right
X: pull up
S: pitch down / dive
A: fire lasers
T: arm/target missile
U: unarm missile
M: fire missile
E: ECM
J: in-system jump
C: docking computer
P: cancel docking computer
C= / Commodore key: energy bomb
Left Arrow: launch escape pod
H: hyperspace
CTRL-H: galactic hyperspace, if fitted
Views / Screens

F1: launch when docked, front view in space
F3: rear view
F5: left view
F7: right view
1: buy cargo
2: sell cargo
3: equip ship
4: long-range chart
5: short-range chart
6: data on system
7: market prices
8: commander/status
9: inventory
@: disk/save commander while docked
Charts

Cursor keys: move chart crosshairs
Shift + cursor direction: reverse cursor movement direction
Return: faster chart cursor movement
D: distance to selected system
F: find/search system
O: move crosshairs home/current system
Pause / Options

INS/DEL: pause
CLR/HOME: unpause
While paused:
Q: sound off
S: sound on
Left Arrow: quit/end game
RUN/STOP: toggle keyboard damping
A: toggle keyboard auto-recentre
X: toggle author names / manual mis-jump option
F: toggle flashing console bars
Y: reverse joystick Y
J: reverse both joystick channels
K: toggle keyboard/joystick
M: toggle docking music
D: toggle tape/disk media
P: toggle planetary details
C: toggle whether docking music can be changed
E: swap docking/title music, extended release option
B: toggle sound effects during music
Joystick

Joystick axes can replace roll/pitch controls when joystick mode is enabled.
Fire maps to laser/fire in flight.
On chart screens, joystick moves the crosshairs and fire speeds cursor movement.