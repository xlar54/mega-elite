# MEGA Elite TODO

Living task list for the MEGA65 Elite port. Keep this file current as Codex,
Claude, or a human changes direction. Prefer small checked-off commits over
large vague rewrites.

Last updated: 2026-05-18

## Current Memory Layout

Clean build as of 2026-05-18:

- `LOWFILE`: `$1000-$13FF` (1024 bytes; commander KERNAL save/load
  trampoline, cached in Attic and paged below LOWGFX only during file I/O)
- `LOWGFX`: `$1400-$1F5A` (2907 bytes)
- BASIC stub: `$2001-$2010`
- Resident game code: `$2012-$AD66` (36181 bytes)
- Free resident headroom before overlays: `$AD67-$AFFF` (`$0299` / 665 bytes)
- Shared overlay window: `$B000-$BFFF` (4 KB)
- `OVLNAV`: `$B000-$BE58` (3673 bytes)
- `OVLTRADE`: `$B000-$BF36` (3895 bytes)
- `OVLEQUIP`: `$B000-$B756` (1879 bytes)
- `OVLSTAT`: `$B000-$B6B3` (1716 bytes)
- `OVLTITLE`: `$B000-$B55F` (1376 bytes; includes the title music player)
- `OVLFX`: `$B000-$B9A8` (2473 bytes; death, launch/dock tunnel,
  hyperspace tunnel)
- `OVLFILE`: `$B000-$BABF` (2752 bytes; PRG-style commander save/load)
- Bank-1 runtime `BLUEPRNT`: `$2000-$402C` (8237 bytes; PRG body is
  assembled at `$0000` and DMA-copied here at boot)
- Bank-1 runtime `THEME.BIN`: `$5000-$5B72` (2931 bytes; PRG body is
  assembled at `$0000` and DMA-copied here at boot)

## Current Baseline

- [x] Native MEGA65 build boots title attract -> full-screen docked
      Commander Status screen -> F1 launches into cockpit flight. Boot flow:
      `main_entry -> setup_cockpit_chrome -> bay_init -> animate_cobra`.
      RUN/STOP from flight still drops to BASIC for now.
- [x] Title Cobra renders and tumbles smoothly, with a compact SID title
      sequencer playing from inside `OVLTITLE` during `load_commander_screen`.
- [x] In-game ships render, move, rotate, and survive full TIDY orientation
      cleanup (`ENABLE_TIDY` / `TIDY_PERP_ROOFV` / `TIDY_REBUILD_SIDEV` on,
      `TIDY_CLEAR_LO_BYTES` off because the renderer folds lo bytes).
- [x] Core live ship state lives in Elite-shaped K% slots. Dynamic combat/debris
      ships use the low `K_PCT` slots; planet/sun reserves high slot 11 while
      the station uses high slot 12 as a generic Coriolis/Dodo ship entry; the
      first five dynamic slots still support the original death animation's
      five debris objects.
- [x] Dynamic ships spawn through `spawn_ship` / `respawn_ship` /
      `despawn_ship` / `find_free_ship_slot` with `ship_type_*` defaults
      instead of hand-poking `FRIN+0/1`. `tactics_update`, `mveit_advance`,
      scanner, and renderer all walk FRIN.
- [x] Dynamic slot system expanded to the original `NOSH=13` storage: slots
      0..10 are allocator-visible traffic slots, slot 11 reserves planet/sun,
      slot 12 carries the station through the generic ship walker, and resident
      FRIN walkers scan the slot-indexed table instead of stopping at the first
      zero.
- [x] F1/F3/F5/F7 view switching rotates all active FRIN slots rather than only
      the first two combat slots; ship positions and orientation blocks use the
      same 90-degree axis transform.
- [x] Starfield, cockpit chrome, scanner background, roll/dive-climb bars,
      crosshair, lasers, slot-aware laser hit selection, per-slot energy/HP
      damage, per-slot expanding-particle death flash, scanner-range respawn
      (ships pass through `z=0` to the rear half before respawning).
- [x] Scanner markers are view-neutral: changing front/rear/left/right view
      does not move radar contacts. Scanner range is tunable via
      `SCANNER_RANGE_SHIFT`; plotting uses widened sticks/markers and an
      oval-fit rejection based on the contact's base point, so heads and
      drop/rise sticks may overhang the oval inside the scanner panel up to
      the yellow panel border. Scanner contact colours now follow the original
      logical `scacol` table by ship type rather than hostility: missile/station
      green, pods/cargo/alloys/Worm blue, rocks red, most ships cyan,
      Python/Boa/Anaconda family magenta, Thargoid white, Cougar hidden.
      Planets/suns stay off the scanner.
- [x] Player flight controls wired: A/Z accel/decel, < > roll, X/S pitch,
      SPACE fire, joystick left/right roll, joystick forward/back pitch,
      joystick fire button, RUN/STOP exit. Matrix scan + CIA joystick scan in
      `_ac_loop`.
- [x] Upstream-shape game flow: `qq12` (docked flag) + `qq11` (current view)
      + `dispatch_buffered_key` (TT102-style key router). Held flight inputs,
      fire path, AI / MVEIT / star scroll / ship render / crosshair / lasers
      / engine drone all gated on `qq12 = 0`. Cockpit chrome + dashboard bars
      always draw. F1 split: docked -> `launch`, flying -> front view.
      `bay_init` and `launch` flip the flag and update the row-1 HUD label.
      Keys 4-9 also work during flight: they draw the same full-screen
      chart/data/market/status/inventory pages while the flight bubble keeps
      advancing behind them, so movement, docking, and planet/sun collision
      checks still happen like upstream Elite. F1/F3/F5/F7 rebuild the cockpit
      and return to space views.
- [x] First-pass launch tunnel: `launch` now reuses the normal cockpit and
      plays a slow Coriolis-slot exit animation before normal space rendering
      appears. Five nested station-mouth rectangles expand in the viewport with
      an accelerating progress step, so the ship starts gently and then clears
      the bay under power. The dashboard, engine drone, and reticle remain
      live. Static stars are clipped into the growing aperture; planet, ships,
      and `Front View` are revealed only after the ship clears the bay.
- [x] Flight-only blocking effects (`player_death_sequence`,
      launch/dock tunnel, hyperspace tunnel) now live in `OVLFX`, preserving
      their behavior while reclaiming resident headroom.
- [x] Per-view star fields: front (STARS1), rear (STARS6 with sign-flipped
      perspective + alpha-flipped roll), left/right (STARS2 -- delta_x lateral
      motion, cross-coupled pitch `x += beta*y; y -= beta*x_new`, curved
      upstream roll `x -= alpha*x*y; y += alpha*y*y + alpha*256` with alpha
      negated on right view per upstream `ST2`). View-aware respawn brings
      new dust in from the entering edge instead of randomising.
- [x] First-pass planet object: camera-frame position follows upstream MVEIT's
      planet/sun movement path (`MV40 -> MV45`: roll `(y,x)`, pitch `(z,y)`,
      then subtract player speed from front-frame z). F1/F3/F5/F7 no longer
      mutate live positions; ships and planets are PLUT-transformed only at
      render time, matching the original active-view model. Like upstream
      `WPSHPS`, planet/sun bodies are not scanner contacts; the compass and AL
      gauge now carry the planet feedback instead. Launch now seeds a large
      distant planet in front and a Coriolis station directly behind (`TT110` /
      `NWSPS` shape: station at negative z, z_hi=1); the station now advances,
      renders, and scans through the generic FRIN/INWK ship walker with a
      permanent no-damping roll counter. The planet now also owns an
      Elite-shaped orientation block; the
      meridian/equator detail renderer is present but currently compiled out
      behind `PLANET_DETAILS_ENABLED = 0`. Planet and station core
      position/orientation data now live in reserved high K% slots. FRIN
      carries a negative planet/sun marker in slot 11 and a normal station ship
      type in slot 12. After
      hyperspace the station is no longer spawned immediately; an
      SSPR/NWSPS-shaped safe-zone test computes the station candidate from the
      planet vector plus the planet nose vector (adjusted for this port's +z
      convention), the compass switches from planet to station while that safe
      zone is active, and systems with tech level 10+ select a Dodo station
      instead of a Coriolis. The station is removed again at the upstream
      `FAROF` limit (any high-byte axis > 224), which clears the scanner
      contact and purple station-safe `S`.
- [~] Hostile station/security response started: firing while in the station
      safe zone now marks the station hostile, makes ISDK-style docking refuse
      entry, turns the condition red, and launches a hostile Viper from the
      station using the bank-1 Viper blueprint. Ambient encounter spawning now
      follows the original TT100/MTT1 shape at the 256-frame cadence: trader
      traffic and cargo/boulder/asteroid junk use the original 13% benign gate,
      three-junk cap, and cargo/boulder/asteroid weighting, with a small
      rock-hermit chance; wanted commanders attract Vipers; rare normal-space
      Thargoid + Thargon encounters can appear; and the extra-vessel path uses
      the original 35% roll, government gate, Cobra-pirate/Asp/Python-pirate/
      Fer-de-Lance hunter set, and biased Sidewinder-through-pirate-Cobra pack
      roll from the full SHIPS.bin roster. Expanded-slot encounter caps keep
      ambient traffic to 7 active ships, 4 hostiles/pirates, and 4 police
      Vipers. Spawned ships also receive the original E% default NEWB role
      flags. Hostiles get AI enabled, chase the player, obey the original laser
      range cube, and fire into the front or aft shields/energy based on
      relative position. Hidden FIST/BAD-style legal badness now feeds
      contraband launch checks, cop kills, hyperspace decay, and ambient Viper
      weighting. The station-safe part of the benign trader gate now remains
      live like upstream: non-hostile stations can produce trader-class traffic
      at the station mouth, with outbound ships launching along the slot axis
      and getting a near-max-speed bias plus short random pitch/roll burst
      (about 10% loiter at half max speed); inbound ships are marked with the
      docking NEWB bit, aimed back at the bay, and removed only when their live
      position reaches the live mouth position. `STATION_TRAFFIC_CUTOFF` is the
      local orbit-activity knob
      (`128` is a busy 50% roll per 256 frames; `35` is closer to the sparse
      original benign gate; `0` disables it). Junk/pirate/cop ambient paths
      stay suppressed and hostile stations launch Vipers instead. The fixed
      launch/hyperspace dummy combat ships are gone. Still TODO: mission
      special cases, Cougar, and full object-specific handling for
      missiles/cargo/asteroids.
- [x] Graphics runtime trimmed for code size: unused gradient/gradfill support,
      NCM/text/80-column mode setup, custom character editing, and bitmap
      `get_pixel` were removed from the linked build. The game keeps only
      bitmap40 setup, PETSCII string drawing, plotting/lines, flat rectangles,
      circles, and ellipses.
- [x] Unlinked graphics source modules parked under
      `todelete/graphics_unused/` (`polygon`, `floodfill`, NCM scroll, NCM,
      gradient, gradfill); stale commented includes removed from `main.asm`.
- [x] MEGA65 native function-key codes ($F1/$F3/$F5/$F7) confirmed against
      reference card. C64 PETSCII $85-$88 are NOT used in $D610 here.
- [~] Attic-backed disk overlays are live for non-flight screens. See
      "Current Memory Layout" above for resident, overlay, and bank-1 asset
      sizes. `screen_routes.asm` KERNAL-loads each overlay from the D81 at
      boot into its own Attic slot, and `show_*` wrappers DMA the selected
      overlay into the window before tail-calling its entry table. `OVLEQUIP`
      and `OVLFILE` are split out from the larger docked-screen bodies, so the
      largest live overlay still fits inside a 4 KB window with room to grow.
      Future candidates are pure lookup
      tables and helpers that do not touch hardware; rendering, input, audio,
      raster waits, and MEGA65 `$D7xx` math-register code must stay below
      `$C000` or run only while unmapped.
- [x] Removed obsolete disk-overlay experiment sources from the active tree:
      `src/overlay.asm` and `src/overlays/*.asm` are parked under
      `todelete/overlay_experiment/`. The live screen wrappers are now in
      `src/screen_routes.asm`.

## Path To A Minimum Playable Elite

The manual's player loop is **boot → status page (docked at Lave) → trade /
buy equipment / chart → launch → flight + combat → dock → repeat**. The
docked half, flight half, launch/dock transitions, trade pages, chart/data
screens, hyperspace, and first-pass combat loop are now live; the remaining
work is mostly exact original behaviour, missing equipment systems, mission
specials, and renderer/audio polish.

**Architecture:** match upstream Elite's shape -- a single main loop gated by
a docked flag, NOT a modern multi-state dispatcher. Upstream uses one
top-level loop (`MLOOP` / `TT100`), one docked flag `QQ12` (`$FF` = docked,
`$00` = in flight), one current-view byte `QQ11`, and a `TT102`-style key
router that JSRs into screen routines (`STATUS`, `TT22`, `EQSHP`, `TT219`,
etc.) which draw and return. Transitions are JSRs and flag flips, not state
changes. Keeping that shape means future ports of `TACTICS` / spawn /
docking / save-load drop in by name.

Suggested order:

1. [x] **`qq12` docked flag + `qq11` view byte + `TT102`-style key router.**
   Done. `dispatch_buffered_key` reads from `$D610`, branches on `qq12`,
   routes F1 to `launch` (docked) or front-view switch (flying). F3/F5/F7
   wired to `switch_view` for rear/left/right. Boot flow is now
   `main_entry -> setup_cockpit_chrome -> bay_init -> animate_cobra`.
   `bay_init` at flight_loop.asm sets `qq12 = $FF`, `qq11 = VIEW_STATUS`,
   and writes the row-1 "Status" header + viewport hint. `launch` clears
   `qq12`, seeds the planet/station bubble, switches to front view, and
   restores the hint cells to bitmap.

2. [x] **Gate flight mutation behind `qq12 = 0`.** Done. Held flight
   inputs (A/Z/,/./S/X/SPACE), fire path, `tactics_update`,
   `mveit_advance`, ship render, star scroll, crosshair, lasers, and
   `engine_update` all skip when docked. Cockpit chrome, dashboard
   bars, and scanner background still draw every frame.

3. [x] **Status page (key 8)** -- Jameson/Lave full-screen page shipped,
   matching the original Commander layout. It now reads commander name,
   generated system names, condition, fuel, legal status, rating, and
   equipment ownership from state; cash now draws directly from
   `commander_cash_tenths`.

4. [x] **Galaxy seed + system table** -- first slice landed in `galaxy.asm`:
   upstream galaxy-0 seed, `TT54`/`TT20` twisting, `cpl`-style name generation,
   and `TT24`-style economy/government/tech/population/productivity/radius for
   a selected system. `TT111`-style cursor-nearest lookup now backs the
   hyperspace/selected target and computes QQ8-style current-to-target
   distance. Lave is system index `7` in galaxy 0. Chart cursor movement now
   updates that selected target. The system data page now has compact
   seed-based species/description text for every target, while Lave keeps its
   familiar canonical description. The local chart now uses the upstream TT23 /
   TT105 range and placement math with a C64-style title-safe vertical centre.

5. [x] **Galactic chart (key 4) and local chart (key 5)** -- first Galactic
   Chart screen is wired on docked key `4`: full-screen frame, title band,
   256 generated systems plotted from galaxy seed, current-system crosshair,
   fuel-range circle, and selected-system crosshair. Cursor keys move the
   upstream-shaped QQ9/QQ10 cursor on chart pages, `O` recalls it to the
   current system, and the nearest-system target feeds status/data screens.
   Key `D` prints the selected-system distance on chart pages. Key `5` now
   draws a generated Short Range Chart: systems within the upstream local
   window are plotted as filled seed-sized circles, labels use the original
   TT23 row / row-below / row-above placement pass, and the cursor uses the
   original TT105 visibility rule instead of being clamped to artificial screen
   margins. The fuel circle and current-system crosshair use a title-safe
   `(104,102)` centre so a full 7.0LY circle stays below the divider in our
   docked frame.

6. [~] **System data (key 6)** -- distance, economy, government, tech level,
   population species + count, gross productivity, average radius. Key `6`
   now shows data for the selected hyperspace target rather than always the
   current system; compact seed-based species/description text now draws for
   every target, and Lave keeps its familiar canonical description. Still
   TODO: exact upstream inhabitant and goat-soup phrase tables.

7. [~] **Hyperspace jump (H)** -- first playable slice is wired. `H` works
   while flying from the space view or either chart, rejects current-system
   jumps, checks selected-system distance against `commander_fuel_tenths`,
   runs a TT102/QQ22-style live `HYPERSPACE - <system>` countdown while the
   normal flight loop keeps updating, locks the chart cursor during the
   countdown, plays a dedicated hyperspace whoosh row, draws a roughly
   three-second random star-streak tunnel in the cockpit viewport, consumes fuel, commits the selected
   hyperspace system as the current system, invalidates the station market
   cache, recalls the chart cursor to the new current system, and rebuilds the
   flight bubble without replaying the launch tunnel. Hyperspace arrival now starts stationless,
   then the planet approach triggers an SSPR/NWSPS-shaped station spawn;
   tech level 10+ systems use a Dodo station, lower-tech systems use Coriolis.
   Still TODO: exact upstream break-pattern tunnel, misjump chance, and
   `CTRL-H` galactic hyperdrive.

8. [~] **Bubble encounter generation** -- ambient TT100-shaped encounters are
   live: trader traffic, cargo/boulder/asteroid junk with a rock-hermit chance,
   wanted-commander Vipers, pirate/hunter packs weighted by government, rare
   normal-space Thargoid + Thargon pairs, active-slot caps, and original E%
   NEWB role defaults. Station safe space now preserves the original-shaped
   benign trader branch before suppressing junk/pirate/cop ambient paths:
   trader-class ships can appear around non-hostile stations, launch from the
   mouth, or approach the mouth with the upstream docking NEWB bit set. Docking
   traffic is removed by a close-to-mouth position test rather than a timer.
   Outbound launches bias toward blueprint max speed with a 10% half-speed
   loiter chance and short random self pitch/roll bursts, so station exits do
   not all fly the same straight line.
   Station orbit activity is intentionally tunable via `STATION_TRAFFIC_CUTOFF`
   and capped by `STATION_TRAFFIC_MAX_ACTIVE` so it can feel alive without
   filling every dynamic slot.
   Hostiles now use richer tactics, energy management, laser fire, and
   first-pass missile launch/homing. Loose cargo canisters now carry commodity
   contents, can be scooped with fuel scoops, and killed ships can leave
   first-pass cargo drops. Still TODO: exact upstream station docking AI for
   non-player ships, object-specific asteroid/boulder mining, exact cargo/drop
   probabilities, Cougar, and mission special cases.

9. [~] **Docking** -- first pass wired. `station_check_dock` follows the
   upstream ISDK shape but now uses a wider manual-docking gate for playability:
   original close cube (all high bytes clear, all low bytes < 128), station nose
   alignment relaxed from `nosev_z_hi >= 214` to `>= 192`, an
   SPS1/TAS2/NORM-shaped planet safe-cone check relaxed from `normalised planet
   z >= 89` to `>= 64` (with the C64's omitted z-sign rejection preserved), and
   `|roofv_x_hi| >= 48` instead of 80 so the slot can be a little less level.
   Successful docking stops the engine, clears flight state, empties FRIN, and
   routes through `bay_init` to the full-screen Status page after replaying the
   same LAUN-style tunnel geometry used on launch, but with stars hidden while
   entering the station; docking now exits as soon as the entry rectangle fills
   the viewport instead of playing the longer launch-clearing tail. Failed close
   approaches at speed >= 8 route
   through the player death sequence, while slower failures match the
   original MA67/OOPS shape: knock speed down to 1, play a
   collision/shield screech, apply 5 damage to the forward shield, spill any
   leftover into the visible energy banks, and route to the death sequence if
   the energy banks reach zero. Successful DOENTRY now recharges front/aft
   shields and visible energy banks, clears the hyperspace countdown/laser
   cooldown, then drops directly to BAY/Status. The temporary `C`
   docking-assist hook has been removed so docking follows the original gate
   and failure path again. First-pass LAUN-style launch tunnel now reuses the
   cockpit and expands the station mouth before exposing normal flight. Still
   TODO: hostile-station rejection, full OOPS cargo/equipment damage chance,
   exact high-byte sign convention verification against real docking playtests,
   and the original LAUN break-pattern details.

10. [~] **Market prices (7), Buy mode (1), Sell mode (2)** -- 17 commodities
    per manual at p.39 (Food..Alien Items). Use upstream's GVL / TT151 /
    TT213 price formulas seeded by system + government + economy. First-pass
    trading is live: buy mode walks all 17 commodities with quantity prompts,
    enforcing current market availability, original-style cargo checks
    (Food..Minerals count against the 20t/35t hold; Gold/Platinum/Gems/Alien
    Items use the original `tnpr` 200-unit threshold), and cash; sell mode
    walks owned cargo with quantity prompts and supports partial selling.
    Illegal rows are highlighted, illegal sales mark the commander Offender,
    and contraband in the hold feeds BAD/FIST launch and police weighting.
    Still TODO: exact original edge cases for special cargo units.

11. [~] **Equipment shop (3)** -- the manual price table at p.32. Pulse $400,
    Beam $1000, ECM $600, Fuel scoops $525, Escape capsule $1000, Energy
    bomb $900, Extra energy $1500, Docking computer $1500, Galactic
    hyperdrive $5000, Mining $800, Military $6000, Large cargo bay $400,
    Missiles $30 each, Fuel always (limit 7 ly). First interactive slice is
    live: fuel, missiles, large cargo bay, ECM, extra pulse/beam lasers, and
    fuel scoops enforce cash/present/max checks and update commander state.

12. [~] **Save / load commander (key @)** -- `OVLFILE` is live with the
    requested MEGA65 disk-access slice: Load Commander, Save Commander under
    the current name, and Save New Commander under a new 16-character filename.
    Files are PRG-style commander blocks saved/loaded through KERNAL
    `SETLFS`/`SETNAM`/`LOAD`/`SAVE`, with the C64 CHECK/CHECK2/CHK^$A9 trailer.
    The title-screen `Load New Commander (Y/N)?` prompt now routes Y through the
    same load overlay. Still TODO: deeper parity for original mission bytes and
    future equipment fields as those systems land.

13. [~] **Death animation and title restart** -- when the player's energy banks
    empty or the player hits the planet/sun, follow upstream `DEATH`
    (elite-source.asm:31162): play the death sound, reset flight workspaces,
    hide the dashboard, draw the `GAME OVER` view, spawn drifting/exploding
    canister/alloy debris, and run the normal flight loop for the timed debris
    animation. After the animation, wait for player input and restart through
    the title/load-commander path (`DEATH2 -> RES2 -> BR1` shape), not directly
    through `bay_init`. Current pass is upstream-shaped: fullscreen
    `GAME OVER`, fresh-key wait, title restart, fresh stardust, and five
    real K% debris slots using the original `PLT` alloy and `OIL` canister
    blueprints through normal MVEIT/render. Player death now plays upstream
    `EXNO3`'s `sfxexpl` row (80-frame collision/death boom) instead of the
    short `sfxhit` ship-explosion thump. Still TODO for exactness: port the
    original random placement / 50% explosion-flag choice instead of the fixed
    seeded debris layout.

14. [x] **Planet impact / altitude death** -- the AL gauge and fatal surface
    check now share the squared-distance `planet_distance_hi` path. Crossing
    the surface routes through the same upstream-shaped death animation as
    energy-bank destruction: explosion / `GAME OVER` debris sequence, then
    title/load-commander restart after a key press.

## Per-Screen Checklists (Docked)

Each docked screen takes the same chrome footer; the cockpit viewport area
changes. Manual references in parentheses.

### Status (key 8) -- p.8

- [x] Static first-pass screen: `COMMANDER JAMESON`, Lave/Lave, Docked,
      7.0 LY, 100.0 CR, Clean, Harmless, Front Pulse Laser.
- [x] Add `commander.asm` state block and have the screen read commander
      name, current/hyperspace names, condition, fuel, legal status, rating,
      and equipment flags from that state.
- [x] Fuel (Light Years), Cash, Legal Status (CLEAN / OFFENDER / FUGITIVE),
      Rating (HARMLESS .. ELITE), and Equipment list draw from live state.
- [x] Present System / Hyperspace System names are generated from galaxy seed
      state (`galaxy.asm`) instead of fixed Lave strings.
- [x] Equipment list expands past Front Pulse Laser from equipment ownership
      bits.
- [x] Combat condition while flying uses the original STATUS derivation:
      `Docked` while docked, otherwise `Green` when no non-asteroid ships are
      in the bubble, `Yellow` when ships are present and ENERGY >= 128, and
      `Red` when ships are present and ENERGY < 128. The Status page draws the
      condition text plus a small matching colour indicator. This matches the
      original code's broad local-ship test, while lining up with the manual's
      player-facing GREEN/YELLOW/RED danger wording in normal play.

### Galactic Chart (key 4) -- p.14

- [x] Plot 256 stars per galaxy at `(x, y)` from system seed.
- [x] Render player position (large cross) and reachable circle (fuel range).
- [x] Draw selected-system cursor crosshair from TT111-style nearest lookup.
- [x] Cursor target movable with MEGA65 arrow keys.
- [x] `6` shows planet data card for cursor's nearest system.
- [x] `O` recalls cursor to player position.
- [x] `4` toggles back from data card to Galactic Chart.

### Local Chart (key 5) -- p.15

- [x] First-pass high-power Lave neighbourhood page matching the reference
      layout.
- [x] Generate nearby systems and labels from seed data instead of static Lave
      neighbourhood labels.
- [x] Same cursor target model + `6` data shortcut + `D` distance; visible
      local cursor/zoom math now uses the TT105 local-window rules and the
      C64-style title-safe local-chart centre.
- [x] Precise upstream label-placement polish: labels try the system row, then
      row below, then row above, with title/footer row rejection mapped to this
      port's taller docked title band.

### System Data (key 6) -- p.14

- [x] First-pass Lave data page layout.
- [x] Economy, Government, Tech Level, Population count, Gross Productivity,
      and Average Radius draw from generated `galaxy.asm` selected-system
      fields.
- [~] Species draws from the system seed with compact Human/alien phrase
      output; full upstream alien adjective/species phrase generation still
      needs porting.
- [x] Distance to selected chart cursor target shown from the chart `D` key.
- [~] Description string built from system seed with compact phrase tables.
      Full upstream goat-soup token expansion still needs porting.

### Market Prices (key 7) -- p.39

- [x] First-pass Lave market page with all 17 rows in the manual order.
- [x] Table values generated from the upstream `QQ23` commodity table and
      current-system economy using a cached station-visit random byte.
- [x] Prices and quantities are cached per current system, so redraws of key
      `7` do not reshuffle the station market.
- [x] Highlight illegal items (Slaves, Narcotics, Firearms).
- [x] Static market-prices list starts high enough to fit all 17 commodities
      on one page without the final row colliding with the bottom border.

### Inventory (key 9) -- p.40

- [x] First-pass page with Fuel and Cash.
- [x] Fuel and cash draw from `commander_fuel_tenths` /
      `commander_cash_tenths`.
- [x] Commander cargo array and default 20t capacity are in state; Inventory
      lists non-zero cargo rows with quantities and units.
- [x] Show only non-zero rows.

### Buy Mode (key 1) -- p.41

- [x] First-pass interactive buy mode.
- [x] Walk the 17 items; for each, prompt "Quantity Of <name>/<unit>".
- [x] RETURN with no digits / SPACE = skip; two-digit visible quantity input
      appears on the row below the prompt, then Return shows remaining cash
      briefly before advancing. INS/DEL exits back to Inventory, matching the
      original buy-flow shape.
- [x] Buy mode now keeps the commodity table on-screen while it walks the
      list: each asked commodity row is appended, the prompt/cash area clears,
      and the next commodity appears. The list paginates before the footer if
      the remaining commodities would collide with the prompt.
- [x] Zero-stock commodities print their dash row and advance without a
      quantity prompt. Buy-mode prices are right-aligned so the tenths digit
      sits under the `C` in `PRICE`, matching the C64 page more closely.
- [x] Buy quantity input rejects a digit before echoing it if the resulting
      amount would exceed the current stock, briefly prints `Quantity?`, plays
      a short SID warning, clears the input line, and lets the player retry
      the same commodity.
- [x] The same pre-echo validation now rejects quantities that would exceed
      current cash, briefly printing `Cash?` with the same warning beep.
- [x] Enforce the active cargo capacity (20 TC by default, 35 TC after buying
      the large cargo bay), per-item availability, and credit balance.
- [~] Multi-digit quantity entry is live for 0..99. Still TODO: user feedback
      when a requested purchase is partially filled due to cash / hold /
      availability.
- [x] Selling illegal goods marks the commander at least OFFENDER. Launching
      with contraband now applies upstream BAD weighting
      `(Slaves + Narcotics) * 2 + Firearms`, and hyperspace arrival halves the
      hidden FIST-style legal byte.

### Sell Mode (key 2) -- p.40

- [x] First-pass interactive Sell Cargo page.
- [x] Walk owned cargo with a quantity prompt.
- [x] Add credits at current price, subtract sold quantity from cargo, and
      return sold stock to the current market availability cap.
- [x] Partial selling / multi-quantity entry with pre-echo `Quantity?`
      validation when the player enters more than is currently owned.

### Equipment Shop (key 3) -- p.32

- [x] First-pass Equip Ship list through Fuel Scoops.
- [x] Price list filtered by current system tech level (manual lists
      threshold per item).
- [x] Fuel, missile, large cargo bay, ECM, extra pulse/beam lasers, and fuel
      scoops are buyable with cash/present/max checks; the large cargo bay
      raises `commander_cargo_capacity` from 20t to 35t.
- [x] Status screen reflects owned equipment beyond Front Pulse Laser.
- [ ] Refund pulse laser when buying a beam laser (manual rule, p.31).
- [ ] Track per-view laser type (front/rear/left/right). Crosshair only
      appears in views that have a laser.
- [ ] Add the remaining manual equipment rows: Escape Capsule, Energy Bomb,
      Extra Energy Unit, Docking Computer, Galactic Hyperdrive, Mining Laser,
      and Military Laser.

### Save / Load Menu (key @) -- p.62

- [x] `@` opens a docked disk-access overlay with Load Commander, Save
      Commander, Save New Commander, and Exit.
- [x] Filename prompt supports up to 16 characters and stores the entered name
      as the commander display name on successful load/save-new.
- [x] Commander files are PRG-style 77-byte data blocks with original C64
      CHECK/CHECK2 validation, saved to device 8 via KERNAL `SAVE` and replaced
      with the `@:` DOS prefix on save.
- [x] Title-screen `Load New Commander (Y/N)?` routes Y to the same load
      overlay before entering the Status page.
- [ ] Extend the saved block as future equipment/mission systems become live
      while preserving the original offsets where possible.

## Flight Loop Gaps (Per Manual p.23 Key Functions)

- [x] A / Z accelerate / decelerate.
- [x] `<` / `>` roll.
- [x] `X` / `S` pitch (X climb, S dive).
- [x] Joystick flight control: left/right roll, forward/back pitch
      (forward=dive, back=climb, matching the manual), fire button laser.
- [x] `f1` Launch (only meaningful from DOCKED state). Wired in
      `dispatch_buffered_key` -> `launch` when `qq12 = $FF`.
- [x] `f1` / `f3` / `f5` / `f7` Front / Rear / Left / Right view (during
      flight). Each updates the row-1 HUD label via `set_view_label` and
      calls `switch_view`. Star fields respond per view (STARS1/STARS6/STARS2).
- [x] `4` / `5` / `6` / `7` / `8` / `9` show chart/data/market/status/
      inventory pages both while docked and while flying. Function keys return
      from those in-flight pages to the cockpit. In-flight pages suppress live
      rendering and firing but keep MVEIT/collision checks running, so it is
      still possible to crash into a planet/station while reading a screen.
- [~] `H` Hyperspace -- jump is live from space/charts with a non-blocking
      TT102/QQ22-style countdown, random star-streak tunnel, and whoosh sound. Original
      break-pattern and misjump path still TODO.
- [ ] `CTRL-H` Galactic hyperdrive.
- [~] `J` In-system jump -- first-pass torus burst fast-forwards the normal
      MVEIT/celestial path, freezes the screen while moving, restores throttle,
      and mass-locks with an alarm on nearby ships, the station safe-zone cube,
      planet gravity, or the sun.
- [ ] `C` Docking computer ON -- original-style auto-docking still TODO.
- [ ] `P` Docking computer OFF.
- [x] SPACE / joystick button fire front laser.
- [x] `T` Target missile -- arms the current missile and locks/beeps when a
      ship enters the cross-hairs; the first carried missile block turns
      yellow while targeted and red when locked.
- [x] `M` Fire locked missile.
- [x] `U` Unarm missile.
- [x] `E` ECM (clears active missiles, costs energy).
- [ ] `TAB` Energy bomb (one-shot consumable).
- [ ] `← (left arrow)` Eject escape capsule.
- [ ] Buy / sell / equip keys `1`..`3` remain docked-only for now.

## Combat / Equipment Behaviour

- [ ] Per-view laser slots (front, rear, left, right) with type per slot
      (none / pulse / beam / mining / military). Crosshair shows only when
      that view has a laser. Heat per slot, cool-down on overheat.
- [~] Missile state machine: player missile arm/lock/fire/unarm, live missile
      flight, target-hit death flash, missile-jammed warning, enemy missile
      launch/incoming warning, enemy missile player impact damage, and ECM
      destroy are wired. Still TODO: miss/expiry tuning. Manual p.32.
- [x] Bounty payment on confirmed bounty-bearing ship kills reads the original
      blueprint bounty bytes and adds them to commander cash.
- [~] Full original legal status byte: contraband and combat now use a hidden
      FIST-style byte, BAD cargo weighting, SOLAR-style hyperspace decay,
      police kills OR in bit 6 for immediate FUGITIVE status, and ambient Viper
      spawning uses the hidden badness byte as its random cutoff. Still TODO:
      exact mission/Thargoid/cop edge cases and save/load persistence.
- [x] First-pass legal/rating consequences: station hits and innocent traffic
      raise the hidden legal record and visible status; confirmed ship kills
      update the commander kill counter and visible combat rating thresholds.
- [x] Police Vipers spawn from the hidden FIST/BAD badness byte instead of the
      coarse visible status enum.
- [x] Shields (fore + aft) -- hidden 0..255 FSH/ASH values now regenerate
      from ENERGY on the original 8-frame cadence; ENERGY regenerates from
      radiation absorption while the laser is not visibly firing.
- [x] "ENERGY LOW" message when the fourth bank is tapped (original
      ENERGY <= 50 check on the 32-frame phase).
- [ ] Hull damage past depleted shield destroys cargo / fittings.
- [ ] Extra Energy Unit doubles regen rate.
- [x] ECM consumes energy and clears active missiles (yours and future enemy
      missiles) from the bubble.
- [ ] Escape capsule -- preserves cash, loses cargo, refunds equipment as
      a fresh Cobra; clears legal status (manual p.35 quirk).
- [ ] Energy bomb -- destroy all small ships / asteroids / missiles in
      range (one-shot).
- [~] Fuel scoops -- sun-skimming fuel collection is live with the original
      CABTMP >= 224 gate, speed-based fuel gain, 7.0 ly cap, FU gauge sync,
      and "FUEL SCOOPS ON" message. Fuel scoops also now collect close loose
      cargo canisters/alloy plates into commander cargo, enforce hold capacity,
      and show "CARGO SCOOPED" / "CARGO BAY FULL". Still TODO: exact upstream
      below-player scoop geometry and escape-pod/wreck edge cases. Manual
      p.34, p.36.
- [x] Cargo bay extension -- buying Large Cargo Bay raises the active hold from
      20 TC to 35 TC and all buy/scoop capacity checks use that shared value.
- [ ] Docking computer -- auto-fly into station tunnel.

## Ship Roster + AI

The renderer + scanner are slot-driven, so adding ships is a data + AI job.
Manual chapter 6 lists the canonical roster (p.52..p.61):

Adder, Anaconda, Asp Mk II, Boa, Cobra Mk I, Cobra Mk III, Fer-de-Lance,
Gecko, Krait, Mamba, Moray, Orbit Shuttle, Python, Sidewinder, Thargoid,
Thargon, Transporter, Viper, Worm.

- [x] Full original `SHIPS.bin` blueprint block is in bank 1. Runtime type IDs
      1..33 now map to their original blueprint offsets, the renderer vertex
      scratch covers the largest loaded hull (Transporter, 37 vertices), and
      the 512-byte blueprint cache covers the largest blueprint (Transporter,
      482 bytes) with Dodo over-read padding.
- [x] Per-type table: all type IDs now have blueprint pointers, first-pass
      speed/self-rotation defaults, original E% NEWB defaults, default INWK+32
      AI flags for directly spawned hostile/hunter types, and blueprint-backed
      max energy/HP, missile counts, speed caps, and laser-power cache. Bounty
      is read from the active blueprint on confirmed kills. The death-flash
      timer now lives outside INWK+31 so that byte is free for original missile
      metadata.
- [~] Implement upstream's `TACTICS` with the seven aggression / evasion /
      escape pod / missile launch / energy management / aim+fire layers.
      Current port has per-slot 8-frame TACTICS cadence, close-range break-away
      steering, original aggression/random head-away rolls, occasional
      upstream-style roll jinks, blueprint-max energy recharge, low-energy
      missile launch gating, hostile missile homing/impact, no-laser weapon
      gating, and aim+fire. Still TODO: escape pods, per-type AI flags, and
      Thargoid/fearless special cases.
- [x] Per-ship laser firing at the player (with original-style range gate, hit
      cone, visible shot lines, and front/aft shield damage).
- [x] Missile launch from enemy ships; player must dodge or ECM.
- [ ] Escape pod ejection from a damaged ship (manual p.27 picture).
- [~] Cargo canister + Thargon wreck spawning on ship death: killed ships now
      have a first-pass chance to leave a scoopable cargo canister at the
      explosion position, and killed Thargons carry Alien Items. Still TODO:
      exact upstream debris probabilities and dedicated wreck behavior.
- [~] Asteroids/boulders/cargo junk can spawn occasionally from the ambient
      encounter path; loose cargo canisters now carry random commodity contents
      and can be scooped. Still TODO: mining-laser interactions for rocks.
- [x] Coriolis/Dodo station: station wireframes render from the bank-1
      Coriolis/Dodo blueprints, spin through the generic INWK ship walker, draw
      a small rotating docking-face break pattern, and appear as green scanner
      contacts. Hyperspace arrivals now
      start stationless; the `SOLAR` / `NWSPS`-shaped safe-zone path computes
      the station candidate from the planet vector plus nose vector, registers
      it in FRIN when all high bytes are in range, selects Dodo for tech level
      10+, and drives the compass/safe-zone `S` indicator while active. It
      keeps docking/safe-zone rules in `celestial.asm`, while movement, render,
      scanner, and FAROF removal now use the shared slot data. Close station
      contact routes through docking, bump, or death.

## Universe / Galaxy

- [~] Port upstream's 3-word LFSR (`TT114`) so the 256-system galaxy is
      reproducible between runs. Galaxy 0's original seed plus `TT20`/`TT54`
      twisting are live; remaining work is exact eight-galaxy state and
      galactic-hyperdrive seed twisting.
- [x] System name generator (`QQ16` / `pairs0`-style digram generation).
- [~] Per-system: economy, government, tech level, population, productivity,
      and radius are generated from the selected seed. Still TODO: full
      upstream species phrase and description text.
- [ ] 8 galaxies, twist seed for galactic hyperjump.
- [x] Hyperspace fuel range/cost uses the selected-system distance against
      the default 7.0 ly tank and debits fuel on arrival.
- [ ] Witch-space transition graphic + danger of being intercepted by
      Thargoids while jumping (low probability).
- [ ] Special mission hooks (Constrictor, Cougar, Trumbles -- C64 doesn't
      have them, but leave the hooks).

## Renderer / Visuals

- [~] Playtest all blueprints for rendering/hidden-line artifacts.
- [~] View clipping behaves like upstream: ships leave the viewport
      naturally without popping early. Near-plane edge clipping and projected
      Y viewport clipping are live; still needs full X-side line clipping /
      playtest against the upstream LL145 behaviour.
- [x] Distance-based detail: face and edge visibility thresholds from the
      `SHIPS.bin` blueprint headers are applied through `render_dist_reduced`.
- [~] Explosion -- ship kills use a slot-centred expanding particle ring.
      Still TODO: upstream-style random debris cloud tuning.
- [~] Missile in-flight visual -- fired missiles use the bank-1 missile
      blueprint and generic ship renderer. Still TODO: small thrust trail/glow.
- [~] Player laser beams / targeting across all four views. The pulse-laser
      overlay can draw in any live cockpit view, and station-hit checks apply
      the active view transform; ship hit selection is still front-frame only
      and needs proper per-view laser mounting/crosshair rules.
- [~] Planet sphere + meridian / equator latitude lines. First-pass planet
      body is wired as a scaled circle and now feeds compass + AL gauge. It
      no longer uses the original high-byte far-distance cutoff because that
      caused an abrupt pop-out in rear view on the current 16-bit scale, and
      its near-view circle now uses an original-style 248px one-byte radius
      cap with viewport clipping, so close approaches become large limb arcs
      instead of plateauing at 128px. Meridian/equator detail code exists using
      PLS22-style projected conjugate vectors, but is currently compiled out
      behind `PLANET_DETAILS_ENABLED = 0`. Still needs playtest/tuning of the
      detail cadence, system-driven spawn/distance, and full FRIN dispatch for
      the planet/sun slot; planet/sun core storage is already in reserved high
      K% slot 11 with a negative FRIN type marker.
- [~] Sun disc. The sun is a lightweight non-scanner celestial using the
      original SOLAR/KS4 slot shape: seeded from the system on hyperspace
      arrival, suppressed while the station occupies the shared sun/station
      slot, recreated when the station leaves the bubble, advanced through the
      same MVEIT front-frame path as the planet, rendered as a clipped yellow
      outline, used for `J` mass-lock, and now feeds CABTMP-gated fuel
      scooping. Still TODO: richer shading.
- [x] Coriolis/Dodo station wireframe + rotating texture. Bank-1 station
      blueprints, generic PLUT rendering, no-damping self-rotation, scanner
      contact, docking gate, safe-zone compass takeover, and docking-face break
      pattern are live.
- [ ] Docking tunnel break-pattern animation (manual p.21, p.22).
- [ ] Witch-space tunnel break-pattern animation.
- [x] Stars: roll/pitch with player view in all four views (STARS1 front,
      STARS6 rear, STARS2 lateral with cross-coupled pitch + curved roll).
      Open: row-1 HUD label cells still obscure stars passing behind them
      (character cells overlay the bitmap). Would need bitmap-pixel text
      rendering to fix; deferred.
- [x] Compass dot color (green = behind, yellow = front, "S" letter inside
      the compass when inside station safety zone), with station takeover while
      SSPR/safe-zone state is active.
- [~] Status page legal-status colour cues + condition LED (RED/YELLOW/GREEN).
      Condition text/indicator now uses the live Docked/Green/Yellow/Red
      state. Still TODO: legal-status colour cues.
- [ ] `bitmap.asm` has shown up as an editor-touched file before without a
      meaningful diff -- do not include it in commits unless it has real
      changes.

## Cockpit Instruments (Manual p.18--p.19)

- [x] Forward velocity bar (FS).
- [x] Roll bar.
- [x] Dive/climb bar.
- [x] 3D scanner (FS), with source-level range tuning via
      `SCANNER_RANGE_SHIFT`.
- [x] Scanner contact colours use the original logical `scacol` ship-type
      table instead of C64 palette-collapsed yellow or port-side friend/foe
      colouring.
- [x] Compass circle.
- [x] Compass dot colour and S-letter logic. Dot is yellow when the planet /
      station target is in front and green when behind; station safe-zone
      takeover and the purple station `S` are live.
- [x] Altitude meter (AL) -- squared-distance planet altitude bar is live, and
      crossing the planet surface routes through the Death/new-commander flow.
- [~] Cabin temperature (CT) -- 32-frame sun heat check now follows the
      original CABTMP flow: station safe space resets to the 30 baseline,
      a mapped MAS2 top-byte gate decides whether the sun is close enough to
      heat the cabin, and a MAS3-style squared-distance curve drives the CT bar
      and off-scale death; CABTMP >= 224 now enables equipped fuel scoops.
- [~] Laser temperature (LT) -- compact first-pass gun temp uses the LT bar as
      live heat storage: cools toward baseline, heats per shot, and blocks fire
      while overheated. Still TODO: full per-view/per-laser GNTMP/LASCT model.
- [x] Fuel level (FU) -- commander fuel, cockpit/status/inventory fuel,
      chart range, hyperspace debit, and sun-scoop refills are live.
- [x] Energy bank gauges (1, 2, 3, 4) -- hidden 0..255 ENERGY now drains on
      shield spillover, player laser fire, and ECM activation, regenerates
      passively, and renders through the original four-bank split.
- [x] Front/aft shield gauges (FS, AS) -- hidden 0..255 FSH/ASH values drain
      on front/aft damage and recharge from ENERGY when ENERGY is over half.
- [x] Missile status row -- `=>` indicator plus four status blocks: green for
      carried, yellow for targeted, red for locked/ready to fire.
- [~] On-screen messages: "ENERGY LOW", "MISSILE JAMMED", "ECM SYSTEM",
      "INCOMING MISSILE", and "FUEL SCOOPS ON" are live. Still TODO:
      "COMPUTER MALFUNCTION", "DOCKING COMPUTERS ON".

## Audio

- [x] Laser fire sound.
- [~] Hit on shield (screech), hit on hull (low screech). Shield/collision
      hits use the `sfxelas` row; distinct hull low-screech remains TODO.
- [~] Explosion -- player death/collision uses upstream `sfxexpl`; ship kills
      still use the shorter `sfxhit` row. Still TODO: tune remaining explosion
      events and distance/volume variants.
- [~] Missile launch / hit / ECM-destroy use existing whoosh/explosion rows.
      Still TODO: tune dedicated missile-specific SFX rows.
- [ ] ECM activation (warbling pulse).
- [x] Hyperspace transition whoosh.
- [ ] Docking music (Strauss "Blue Danube" -- manual credits David Dunn /
      Strauss / Aidan Bell).
- [x] Title music -- compact title-only SID sequencer now lives in `OVLTITLE`
      and reads the boot-loaded bank-1 `THEME.BIN`.
- [~] In-system jump bleep / "blocked" warning. Blocked/mass-locked warning
      chirps are live; success bleep remains TODO.
- [~] UI bleeps for buy / sell / equip. Invalid quantity/cash/purchase
      warnings chirp; original accept/complete bleeps remain TODO.
- [ ] Compass / status condition transitions.

## Build, Test, Tools

- [~] Keep `build.bat` producing a runnable `mega-elite.d81`. Current build
      assembles cleanly and writes the D81 despite local VICE/OpenCBM warnings;
      emulator/real-hardware smoke tests remain the proof step.
- [ ] Repeatable emulator smoke-test checklist (boot, title, launch, fight,
      dock, hyperspace, save, reload, death, new commander).
- [ ] Optional debug build flags for: render edges, TIDY cadence, slot
      state, AI counters, scanner points, encounter spawn log.
- [ ] Preserve reference-regeneration workflow for `src/generated/` and
      `target/*.bin`.
- [ ] Periodically diff our state machines + math helpers against upstream.
- [ ] Small assembly-level tests for math helpers: sign-magnitude add,
      MVS4/MVS5, TIDY, projection, divide wrappers, dot-product.

## Known Watch Items / MEGA65 Quirks

- [ ] `bitmap.asm` editor-touched-without-diff (see Renderer section).
- [ ] Git may warn about `~/.config/git/ignore` permissions in this
      environment. Treat as local noise unless it blocks a command.
- [ ] Build prints VICE / AppData / OpenCBM warnings while still succeeding;
      check the assembler output and D81 write before treating as failed.
- [ ] Avoid `STZ` writes to VIC-IV I/O registers on real hardware; use
      `lda #0` / `sta register` instead. Xemu accepted `stz $D063`, but a
      real MEGA65 left the screen-pointer megabyte byte nonzero.
- [ ] **MEGA65 hardware divider integer quotient is at `DIVOUT+4..+7`, not
      `DIVOUT+0..+3` (which is the fractional part).** Bit us once already.
- [ ] HW multiply / divide share `MULTINA` / `MULTINB` -- keep math
      sequences tight and don't interleave unrelated ops.
- [ ] Renderer folds orient lo bytes into the projected magnitude, so any
      TIDY rewrite must preserve or consistently rebuild lo+hi precision.
      The current full-16-bit TIDY does; the upstream "clear lo" path is
      compiled out behind `TIDY_CLEAR_LO_BYTES`.
- [x] `face_visible` is `.fill 16`, which covers the current full SHIPS.bin
      roster's max 15-face hull plus the sentinel entry.
- [ ] `compute_ship_velocity` shifts speed left twice; speed = 64 wraps to
      zero. Tighten the upper bound when more ship types arrive.
- [ ] `COBRA_Z_MAX` still seeds newly spawned/recycled ships near the radar
      edge for playtesting; front-flight overflow now uses upstream
      FAROF-style despawn instead of pinning ships at that distance. Real
      bubble population should choose entry points from system context.
- [ ] Document every intentional upstream deviation: `+z` forward, MEGA65
      hardware multiply / divide, FCM drawing, double-buffer / page model,
      40 MHz timing differences from the 1 MHz original.
