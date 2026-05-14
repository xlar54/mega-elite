# MEGA Elite TODO

Living task list for the MEGA65 Elite port. Keep this file current as Codex,
Claude, or a human changes direction. Prefer small checked-off commits over
large vague rewrites.

Last updated: 2026-05-14

## Current Baseline

- [x] Native MEGA65 build boots title attract -> full-screen docked
      Commander Status screen -> F1 launches into cockpit flight. Boot flow:
      `main_entry -> setup_cockpit_chrome -> bay_init -> animate_cobra`.
      RUN/STOP from flight still drops to BASIC for now.
- [x] Title Cobra renders and tumbles smoothly, with a compact SID title
      sequencer playing during `load_commander_screen`.
- [x] In-game ships render, move, rotate, and survive full TIDY orientation
      cleanup (`ENABLE_TIDY` / `TIDY_PERP_ROOFV` / `TIDY_REBUILD_SIDEV` on,
      `TIDY_CLEAR_LO_BYTES` off because the renderer folds lo bytes).
- [x] Core live ship state lives in Elite-shaped K% slots. Dynamic combat/debris
      ships use the low `K_PCT` slots; planet/station reserve high `K_PCT`
      slots; the first five dynamic slots still support the original death
      animation's five debris objects.
- [x] Dynamic ships spawn through `spawn_ship` / `respawn_ship` /
      `despawn_ship` / `find_free_ship_slot` with `ship_type_*` defaults
      instead of hand-poking `FRIN+0/1`. `tactics_update`, `mveit_advance`,
      scanner, and renderer all walk FRIN.
- [x] Dynamic slot system expanded to the original `NOSH=13` storage: slots
      0..10 are allocator-visible traffic slots, slots 11/12 reserve
      planet/station, and resident FRIN walkers scan the slot-indexed table
      instead of stopping at the first zero.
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
      the yellow panel border. The first-pass Coriolis station is also plotted
      as a green scanner contact while in range, matching upstream `SCAN` for
      ship type `SST`; planets/suns stay off the scanner.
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
      `NWSPS` shape: station at negative z, z_hi=1), with the station rendered
      through the same MVEIT/PLUT path and its own staggered TIDY cleanup, so
      rear view shows it receding from the launch bay without orient drift. The
      planet now also owns an Elite-shaped orientation block and draws
      near-half meridian/equator details from projected conjugate vectors when
      its circle fully fits in the viewport. Planet and station core
      position/orientation data now live in reserved high K% slots. FRIN
      carries negative type markers for those slots, and the current ship-only
      walkers skip them while their specialised update/render routines remain
      in `celestial.asm` until full planet/station dispatch is ported. After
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
      follows the original TT100 shape at the 256-frame cadence: friendly
      trader/shuttle traffic can appear with AI disabled; wanted commanders
      attract Vipers; and the extra-vessel path uses the original 35% roll,
      government gate, bounty-hunter set, and Sidewinder-through-pirate-Cobra
      pack range from the full SHIPS.bin roster. Expanded-slot encounter caps
      keep ambient traffic to 7 active ships, 4 hostiles/pirates, and 4 police
      Vipers. Hostiles get AI enabled, NEWB hostile bit 2 set, chase the player,
      obey the original laser range cube, and fire into the front or aft
      shields/energy based on relative position. Hidden FIST/BAD-style legal
      badness now feeds contraband launch checks, cop kills, hyperspace decay,
      and ambient Viper weighting. The fixed launch/hyperspace dummy combat
      ships are gone. Still TODO: Thargoid/mission special cases and
      mixed-object dispatch for missiles/cargo/asteroids.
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
- [~] Attic-backed disk overlays are live for non-flight screens. The resident
      build ends at `$AC66`; the shared overlay window is `$AD00-$BCFF`.
      `screen_routes.asm` KERNAL-loads each overlay from the D81 at boot into
      its own Attic slot, and `show_*` wrappers DMA the selected overlay into
      the window before tail-calling its entry table. Current overlay sizes:
      `OVLNAV` 3100 bytes, `OVLTRADE` 3852 bytes, `OVLEQUIP` 1879 bytes,
      `OVLSTAT` 1695 bytes, and `OVLTITLE` 940 bytes. `OVLEQUIP` was split out
      from `OVLTRADE`, so the largest live overlay now fits inside a 4 KB
      window with room to grow. Future candidates are pure lookup tables and
      helpers that do not touch hardware; rendering, input, audio, raster
      waits, and MEGA65 `$D7xx` math-register code must stay below `$C000` or
      run only while unmapped.
- [x] Removed obsolete disk-overlay experiment sources from the active tree:
      `src/overlay.asm` and `src/overlays/*.asm` are parked under
      `todelete/overlay_experiment/`. The live screen wrappers are now in
      `src/screen_routes.asm`.

## Path To A Minimum Playable Elite

The manual's player loop is **boot → status page (docked at Lave) → trade /
buy equipment / chart → launch → flight + combat → dock → repeat**. Right now
the cockpit is wired but there is no docked half. Land that first; everything
else hangs off it.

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

3. [~] **Status page (key 8)** -- Jameson/Lave full-screen page shipped,
   matching the original Commander layout. It now reads commander name,
   generated system names, condition, fuel, legal status, rating, and
   equipment ownership from state; cash now draws directly from
   `commander_cash_tenths`.

4. [~] **Galaxy seed + system table** -- first slice landed in `galaxy.asm`:
   upstream galaxy-0 seed, `TT54`/`TT20` twisting, `cpl`-style name generation,
   and `TT24`-style economy/government/tech/population/productivity/radius for
   a selected system. `TT111`-style cursor-nearest lookup now backs the
   hyperspace/selected target and computes QQ8-style current-to-target
   distance. Lave is system index `7` in galaxy 0. Chart cursor movement now
   updates that selected target. Still TODO: generated descriptions/species,
   precise local-chart zoom labels, and hyperspace jump execution.

5. [~] **Galactic chart (key 4) and local chart (key 5)** -- first Galactic
   Chart screen is wired on docked key `4`: full-screen frame, title band,
   256 generated systems plotted from galaxy seed, current-system crosshair,
   fuel-range circle, and selected-system crosshair. Cursor keys move the
   upstream-shaped QQ9/QQ10 cursor on chart pages, `O` recalls it to the
   current system, and the nearest-system target feeds status/data screens.
   Key `D` prints the selected-system distance on chart pages. Key `5` now
   draws a generated Short Range Chart: systems within the upstream local
   window are plotted as filled seed-sized circles, labels use a simple
   row-occupancy pass, and the cursor uses the original TT105 visibility rule
   instead of being clamped to artificial screen margins. Still TODO: precise
   label-placement polish and hyperspace jump execution.

6. [~] **System data (key 6)** -- distance, economy, government, tech level,
   population species + count, gross productivity, average radius. Key `6`
   now shows data for the selected hyperspace target rather than always the
   current system; generated description text is still only correct for Lave.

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

8. **Bubble encounter generation** -- replace the two-ship demo. On entry
   spawn ships per system flags: trader Cobras, Mambas, Sidewinders, Vipers
   (police), pirates around feudal/anarchy, occasional Thargoid. Use NEWB
   flags (trader/pirate/docking/innocent/police) for behaviour. Station and
   planet already occupy reserved FRIN/K% celestial slots, but the generic
   FRIN dispatcher still skips negative type IDs; full mixed-object dispatch
   remains pending.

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
   entering the station; docking now plays the full tunnel sequence after the
   manual docking gate succeeds. Failed close approaches at speed >= 8 route
   through the player death sequence, while slower failures match the
   original MA67/OOPS shape: knock speed down to 1, play a
   collision/shield screech, apply 5 damage to the forward shield, spill any
   leftover into the visible energy banks, and route to the death sequence if
   the energy banks reach zero. Successful DOENTRY now recharges front/aft
   shields and visible energy banks, clears the hyperspace countdown/laser
   cooldown, waits 44 frames, then drops to BAY/Status. The temporary `C`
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

12. **Save / load commander (key @)** -- menu: Load, Save, Change to
    Tape/Disk, Default JAMESON, Exit. MEGA65-friendly storage (D81 file
    via MEGA65 DOS or disk image direct sectors).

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

14. **Planet impact / altitude death** -- port the original fatal altitude
    check: when the planet distance falls below the safe radius, route through
    the same upstream-shaped death animation as energy-bank destruction. The
    AL gauge should be the warning; crossing the surface should trigger the
    explosion / `GAME OVER` debris sequence and then return to the main title /
    load-commander screen after a key press. First pass uses the same
    dominant-axis approximation as the current AL gauge; still TODO: replace
    with the original squared-distance/radius test when the full planet/sun
    collision path is ported.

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
- [ ] Combat condition while flying must update the status header.

### Galactic Chart (key 4) -- p.14

- [x] Plot 256 stars per galaxy at `(x, y)` from system seed.
- [x] Render player position (large cross) and reachable circle (fuel range).
- [x] Draw selected-system cursor crosshair from TT111-style nearest lookup.
- [x] Cursor target movable with MEGA65 arrow keys.
- [x] `6` shows planet data card for cursor's nearest system.
- [x] `O` recalls cursor to player position.
- [ ] `4` toggles back from data card.

### Local Chart (key 5) -- p.15

- [x] First-pass high-power Lave neighbourhood page matching the reference
      layout.
- [ ] Generate nearby systems and labels from seed data instead of static Lave
      neighbourhood labels.
- [~] Same cursor target model + `6` data shortcut + `D` distance. Still TODO:
      visible local cursor/zoom math.

### System Data (key 6) -- p.14

- [x] First-pass Lave data page layout.
- [x] Economy, Government, Tech Level, Population count, Gross Productivity,
      and Average Radius draw from generated `galaxy.asm` selected-system
      fields.
- [~] Species draws from the system seed for Human/Alien; full upstream alien
      adjective/species phrase generation still needs porting.
- [x] Distance to selected chart cursor target shown from the chart `D` key.
- [ ] Description string built from system seed (manual mentions the
      "Black Fat Felines" style flavour text).

### Market Prices (key 7) -- p.39

- [x] First-pass Lave market page with all 17 rows in the manual order.
- [x] Table values generated from the upstream `QQ23` commodity table and
      current-system economy using a cached station-visit random byte.
- [x] Prices and quantities are cached per current system, so redraws of key
      `7` do not reshuffle the station market.
- [x] Highlight illegal items (Slaves, Narcotics, Firearms).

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
- [x] Enforce 20 TC (35 with cargo bay extension still TODO), per-item availability,
      and credit balance.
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
      scoops are buyable with cash/present/max checks.
- [x] Status screen reflects owned equipment beyond Front Pulse Laser.
- [ ] Refund pulse laser when buying a beam laser (manual rule, p.31).
- [ ] Track per-view laser type (front/rear/left/right). Crosshair only
      appears in views that have a laser.
- [ ] Add the remaining manual equipment rows: Escape Capsule, Energy Bomb,
      Extra Energy Unit, Docking Computer, Galactic Hyperdrive, Mining Laser,
      and Military Laser.

### Save / Load Menu (key @) -- p.62

- [ ] Five options exactly as the manual: Load New Commander, Save
      Commander `<name>`, Change to Tape/Disk, Default JAMESON, Exit.
- [ ] Filename prompt for load and save.
- [ ] "Are you sure?" confirm on Default.
- [ ] MEGA65 storage: D81 file or direct sector access via MEGA65 DOS.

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
- [ ] `T` Target missile (highlight square turns yellow, beep on lock when
      enemy enters cross-hairs, square turns red).
- [ ] `M` Fire missile.
- [ ] `U` Unarm missile.
- [ ] `E` ECM (clears missiles in vicinity, costs energy).
- [ ] `TAB` Energy bomb (one-shot consumable).
- [ ] `← (left arrow)` Eject escape capsule.
- [ ] Buy / sell / equip keys `1`..`3` remain docked-only for now.

## Combat / Equipment Behaviour

- [ ] Per-view laser slots (front, rear, left, right) with type per slot
      (none / pulse / beam / mining / military). Crosshair shows only when
      that view has a laser. Heat per slot, cool-down on overheat.
- [ ] Missile state machine: count (0..4), targetted (yellow), locked (red),
      flight, ECM-destroy, hit / miss outcomes. Manual p.32.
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
- [ ] Shields (fore + aft) -- regenerate from energy banks; energy banks
      regenerate from radiation absorption when not firing.
- [ ] "ENERGY LOW" message when 4th bank tapped.
- [ ] Hull damage past depleted shield destroys cargo / fittings.
- [ ] Extra Energy Unit doubles regen rate.
- [ ] ECM consumes energy, clears nearby missiles (yours and theirs).
- [ ] Escape capsule -- preserves cash, loses cargo, refunds equipment as
      a fresh Cobra; clears legal status (manual p.35 quirk).
- [ ] Energy bomb -- destroy all small ships / asteroids / missiles in
      range (one-shot).
- [ ] Fuel scoops -- skim sun for free fuel; pick up cargo canisters and
      Thargon wrecks. Manual p.34, p.36.
- [ ] Cargo bay extension -- 20 TC -> 35 TC.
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
- [~] Per-type table: all type IDs now have blueprint pointers plus first-pass
      speed/self-rotation defaults. Still TODO: max energy/HP scaling, bounty,
      AI flags, default missile count, and NEWB flags from blueprint metadata.
- [~] Implement upstream's `TACTICS` with the seven aggression / evasion /
      escape pod / missile launch / energy management / aim+fire layers.
      Current port has per-slot 8-frame TACTICS cadence, close-range break-away
      steering, the original aggression/random head-away roll, and aim+fire.
      Still TODO: richer evasion, escape pods, missile launch, energy
      management, per-type AI flags, and Thargoid/fearless special cases.
- [x] Per-ship laser firing at the player (with original-style range gate, hit
      cone, visible shot lines, and front/aft shield damage).
- [ ] Missile launch from enemy ships; player must dodge or ECM.
- [ ] Escape pod ejection from a damaged ship (manual p.27 picture).
- [ ] Cargo canister + Thargon wreck spawning on ship death.
- [ ] Asteroids: spawn occasionally; mineable with mining laser + scoops.
- [~] Coriolis/Dodo station: first-pass launch station renders behind the
      player and appears as a green scanner contact. Hyperspace arrivals now
      start stationless; the `SOLAR` / `NWSPS`-shaped safe-zone path computes
      the station candidate from the planet vector plus nose vector, registers
      it in FRIN when all high bytes are in range, selects Dodo for tech level
      10+, and drives the compass/safe-zone `S` indicator while active. It
      mirrors the ship path for player-frame orient rotation plus periodic
      TIDY cleanup, but still TODO: entry tunnel collision and final migration
      through the generic INWK ship walker.

## Universe / Galaxy

- [ ] Port upstream's 3-word LFSR (`TT114`) so the 256-system galaxy is
      reproducible between runs.
- [ ] System name generator (digram tables `QQ16` / `pairs0`).
- [ ] Per-system: economy, government, tech level, population, productivity,
      radius, species, description text.
- [ ] 8 galaxies, twist seed for galactic hyperjump.
- [ ] Hyperspace fuel cost = distance / 10 ly. Default tank = 7 ly.
- [ ] Witch-space transition graphic + danger of being intercepted by
      Thargoids while jumping (low probability).
- [ ] Special mission hooks (Constrictor, Cougar, Trumbles -- C64 doesn't
      have them, but leave the hooks).

## Renderer / Visuals

- [ ] All blueprints render correctly (not just Cobra/Sidewinder).
- [ ] View clipping behaves like upstream: ships leave the viewport
      naturally without popping early.
- [ ] Distance-based detail: faces / edges hide as a ship recedes
      (`SHIPS.bin` blueprint header has these thresholds per ship).
- [ ] Explosion -- replace placeholder ring with upstream-style debris
      cloud (random pixels expanding inside a bounding circle).
- [ ] Missile in-flight visual (small thrust trail + glow).
- [ ] Laser beams in all four views, not just front.
- [~] Planet sphere + meridian / equator latitude lines. First-pass planet
      body is wired as a scaled circle and now feeds compass + AL gauge. It
      no longer uses the original high-byte far-distance cutoff because that
      caused an abrupt pop-out in rear view on the current 16-bit scale, and
      its near-view circle now uses an original-style 248px one-byte radius
      cap with viewport clipping, so close approaches become large limb arcs
      instead of plateauing at 128px. Meridian/equator details are now drawn
      from the planet's live orientation block using PLS22-style projected
      conjugate vectors, and are skipped for close-up limb views just like the
      original skips detail when the circle does not fit. Still needs
      playtest/tuning of the detail cadence, system-driven spawn/distance,
      crash interaction, and full FRIN dispatch for planet/station
      slots; planet/station core storage is already in reserved high K% slots
      with negative FRIN type markers.
- [~] Sun disc. First-pass sun is a lightweight non-scanner celestial: seeded
      with the system, advanced through the same MVEIT front-frame path as the
      planet, rendered as a clipped yellow outline, and used for `J` mass-lock.
      Still TODO: fuel scooping/messages and richer shading.
- [ ] Coriolis station wireframe + rotating texture.
- [ ] Docking tunnel break-pattern animation (manual p.21, p.22).
- [ ] Witch-space tunnel break-pattern animation.
- [x] Stars: roll/pitch with player view in all four views (STARS1 front,
      STARS6 rear, STARS2 lateral with cross-coupled pitch + curved roll).
      Open: row-1 HUD label cells still obscure stars passing behind them
      (character cells overlay the bitmap). Would need bitmap-pixel text
      rendering to fix; deferred.
- [~] Compass dot color (green = behind, yellow = front, "S" letter inside
      the compass when inside station safety zone). Planet currently owns the
      compass target; station takeover is still pending.
- [ ] Status page legal-status colour cues + condition LED (RED/YELLOW/GREEN).
- [ ] `bitmap.asm` has shown up as an editor-touched file before without a
      meaningful diff -- do not include it in commits unless it has real
      changes.

## Cockpit Instruments (Manual p.18--p.19)

- [x] Forward velocity bar (FS).
- [x] Roll bar.
- [x] Dive/climb bar.
- [x] 3D scanner (FS), with source-level range tuning via
      `SCANNER_RANGE_SHIFT`.
- [x] Compass circle.
- [~] Compass dot colour and S-letter logic. Dot is yellow when the planet /
      station target is in front and green when behind; station "S" takeover
      still needs the station/safe-zone object.
- [~] Altitude meter (AL) -- first-pass planet-distance bar is live. Still
      needs the fatal planet-impact threshold wired into the Death and new
      commander flow above.
- [~] Cabin temperature (CT) -- 32-frame sun heat check now keeps the original
      sign-byte gate, updates the CT bar, and routes off-scale heat to death.
      Still TODO: replace the compact max-axis proxy with MAS3 squared-distance
      heat once resident space allows it, and add fuel-scoop collection/messages.
- [~] Laser temperature (LT) -- compact first-pass gun temp uses the LT bar as
      live heat storage: cools toward baseline, heats per shot, and blocks fire
      while overheated. Still TODO: full per-view/per-laser GNTMP/LASCT model.
- [ ] Fuel level (FU) -- updates after hyperjump / scooping.
- [ ] Energy bank gauges (1, 2, 3, 4) -- drain on damage / firing /
      ECM, regen passively.
- [ ] Front/aft shield gauges (FS, AS).
- [ ] Missile status row -- 4 squares, colour by state.
- [ ] On-screen messages: "ENERGY LOW", "INCOMING MISSILE", "ECM SYSTEM",
      "FUEL SCOOPS ON", "COMPUTER MALFUNCTION", "DOCKING COMPUTERS ON".

## Audio

- [ ] Laser fire sound.
- [ ] Hit on shield (screech), hit on hull (low screech).
- [~] Explosion -- player death/collision uses upstream `sfxexpl`; ship kills
      still use the shorter `sfxhit` row. Still TODO: tune remaining explosion
      events and distance/volume variants.
- [ ] Missile launch / hit / ECM-destroy.
- [ ] ECM activation (warbling pulse).
- [ ] Hyperspace transition.
- [ ] Docking music (Strauss "Blue Danube" -- manual credits David Dunn /
      Strauss / Aidan Bell).
- [~] Title music -- compact title-only SID sequencer is wired. Exact
      upstream `C.THEME.bin` + Dave Dunn music-player port still TODO.
- [ ] In-system jump bleep / "blocked" warning.
- [ ] UI bleeps for buy / sell / equip.
- [ ] Compass / status condition transitions.

## Build, Test, Tools

- [ ] Keep `build.bat` producing a runnable `mega-elite.d81`.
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
- [~] `face_visible` was expanded to `.fill 16` for Coriolis. Bigger ships
      (Anaconda, Python) still need a max-blueprint allocation.
- [ ] `compute_ship_velocity` shifts speed left twice; speed = 64 wraps to
      zero. Tighten the upper bound when more ship types arrive.
- [ ] `COBRA_Z_MAX` respawn distance is intentionally near radar edge for
      playtesting; real bubble population should choose entry points from
      system context.
- [ ] Document every intentional upstream deviation: `+z` forward, MEGA65
      hardware multiply / divide, FCM drawing, double-buffer / page model,
      40 MHz timing differences from the 1 MHz original.
