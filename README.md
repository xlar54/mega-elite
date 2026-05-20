# MEGA Elite

A native MEGA65 port of Elite, informed by the C64 version.

For current implementation status, memory layout, and open work, see
[TODO.md](TODO.md).

## Requirements

- Windows command prompt or PowerShell
- The checked-in `64tass.exe` assembler
- The checked-in `c1541.exe` disk-image tool
- Xemu MEGA65 at `C:\Emulation\Mega65\xmega65.exe` if using `run.bat`

## Build

From the repository root:

```bat
build.bat
```

This assembles the game and writes:

```text
target\mega-elite.d81
```

## Run In Xemu

From the repository root:

```bat
run.bat
```

This rebuilds the disk image and launches Xemu with the D81 attached.

## Run On MEGA65 Hardware

1. Build with `build.bat`.
2. Copy `target\mega-elite.d81` to your MEGA65 SD card.
3. Mount the D81 on the MEGA65.
4. Load and run `MEGA-ELITE`.

## Basic Controls

### Flight

- `Space`: speed up
- `?`: slow down
- `<` / `>`: roll left / right
- `X`: pull up
- `S`: pitch down
- `A`: fire laser
- `T`: arm or target missile
- `U`: unarm missile
- `M`: fire missile
- `E`: ECM
- `J`: in-system jump
- `H`: hyperspace
- `C`: docking computer
- `P`: cancel docking computer

### Views And Screens

- `F1`: launch when docked, front view in space
- `F3`: rear view
- `F5`: left view
- `F7`: right view
- `1`: buy cargo
- `2`: sell cargo
- `3`: equip ship
- `4`: galactic chart
- `5`: short-range chart
- `6`: system data
- `7`: market prices
- `8`: commander status
- `9`: inventory
- `@`: commander load/save menu while docked

### Charts

- Cursor keys: move crosshairs
- `Return`: faster cursor movement
- `D`: distance to selected system
- `F`: find system
- `O`: return crosshairs to current system

### Pause

- `INS/DEL`: pause
- `CLR/HOME`: unpause

## Notes

The project is still under active development. The live checklist, verified
features, known gaps, and current memory/overlay layout are maintained in
[TODO.md](TODO.md).
