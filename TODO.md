# MEGA Elite TODO

Living task list for the MEGA65 Elite port. Keep this file current as Codex,
Claude, or a human changes direction. Prefer small checked-off commits over
large vague rewrites.

Last updated: 2026-05-07

## Current Baseline

- [x] Native MEGA65 build boots to title and cockpit.
- [x] Title Cobra renders and tumbles smoothly.
- [x] In-game ships render, move, rotate, and survive full TIDY cleanup.
- [x] Core live ship state for the first two ships lives in Elite-shaped K%
      slots (`K_PCT[0]`, `K_PCT[1]`).
- [x] Position/orientation/speed/self-rotation routines are mostly slot-driven
      through LUTs rather than duplicated A/B routines.
- [x] Demo ships spawn through a shared active-slot lifecycle (`spawn_ship`,
      `respawn_ship`, `despawn_ship`) instead of hand-poking `FRIN+0/1`.
- [x] Starfield, cockpit, scanner frame, roll/dive-climb bars, lasers, basic
      fire hit test, and simple target death/respawn are working.

## High-Priority Next Steps

- [ ] Playtest after every architecture step:
      title screen, launch to game, controls, stars, two ships, scanner,
      firing, death flash, respawn.
- [x] Move remaining per-ship metadata into K% / INWK fields:
      energy/HP (`INWK+35`), AI/aggression (`INWK+32`), flags (`INWK+31`,
      `INWK+36`), and per-slot death/explosion state.
- [x] Remove single-target globals where they block multiple ships:
      laser hit testing now chooses the nearest active hit slot, damage uses
      per-slot energy, and each slot renders/freezes/ticks its own explosion.
      `cb_hp` and `cb_death_flash` remain legacy slot-0 aliases for older
      setup/title call sites.
- [x] Replace two hard-coded active ships with a real active-slot lifecycle:
      current LUT-backed slots use `spawn_ship`, `respawn_ship`, and
      `despawn_ship`; `find_free_ship_slot` is in place for the next spawn
      pipeline.
- [ ] Convert rendering order to iterate FRIN when visual ordering is ready.
      Rendering is still partly explicit so the current target/demos are stable.
- [ ] Add a small debug/status mode for slot state:
      slot id, type, z, energy, alpha/beta, and flags.

## Original Elite Fidelity

- [ ] Keep the camera-relative universe model unless deliberately changing it.
      Player roll/pitch should rotate other ships and stars in the opposite
      screen direction because the camera frame is moving.
- [ ] Keep the INWK / K% / FRIN mental model:
      one 37-byte workspace shape, many K% slots, active slots listed in FRIN.
- [ ] Decide whether to eventually run routines through literal
      `load_inwk_from_slot` / `store_inwk_to_slot`, or keep direct K% pointers.
      Direct K% pointers are faster and currently working; literal INWK copy is
      closer to upstream source structure.
- [ ] Document every intentional upstream deviation:
      +z forward convention, MEGA65 hardware multiply/divide, FCM drawing,
      double-buffer/page model, and any timing changes from 1 MHz to 40 MHz.
- [ ] Avoid reintroducing the TIDY bug:
      the renderer consumes orientation low bytes, so any TIDY rewrite must
      preserve or consistently rebuild lo+hi precision.

## Ship And AI Work

- [ ] Add ship type table:
      FRIN entry should imply blueprint, max energy, bounty, speed, aggression,
      missile count, and behaviour flags.
- [ ] Port or recreate original NEWB / AI flag handling.
- [ ] Expand tactics beyond "turn toward player":
      attack, flee, evade, police, trader, pirate, innocent, missile, station,
      asteroid, cargo, escape pod.
- [ ] Add proper per-ship laser firing and hit detection against the player.
- [ ] Add per-ship explosion lifecycle and debris/cargo spawning.
- [ ] Add collision and near-miss behaviour.
- [ ] Add ship spawning by system government/economy/danger level.
- [ ] Add station, planet, sun, asteroids, cargo canisters, missiles,
      escape pods, and police Vipers.

## Flight And Physics

- [ ] Continue comparing MVEIT, TACTICS, TIDY, scanner, and projection paths
      against upstream source when adding features.
- [ ] Verify roll/pitch signs in all four views:
      front, rear, left, right.
- [ ] Verify object movement stays consistent with starfield movement.
- [ ] Tune ship and player speed scales only after the slot model stabilises.
- [ ] Add acceleration field support (`INWK+28`) if needed for upstream tactics.
- [ ] Add in-system jump (`J`) and mass-lock behaviour.
- [ ] Add hyperspace and galactic hyperspace travel.
- [ ] Add docking approach and station rotation logic.

## Rendering And Visuals

- [ ] Render all ship blueprints correctly from `SHIPS.bin`, not just the
      currently tested Cobra/Sidewinder paths.
- [ ] Add view clipping that behaves like original Elite:
      ships should leave the viewport naturally, not pop early.
- [ ] Add distance-based detail/visibility rules from the original.
- [ ] Add explosion rings and fragments.
- [ ] Add missiles/laser visuals for all views.
- [ ] Add planet, sun, station, and docking tunnel visuals.
- [ ] Review palette and cockpit colors against the C64 reference.
- [ ] Keep title screen text, cockpit border, radar, compass, and bars aligned
      with the reference screenshots.

## Cockpit, Scanner, And Instruments

- [ ] Make scanner blips per-slot and source them from live K% state.
- [ ] Add altitude, cabin temperature, laser temperature, fuel, shields,
      energy banks, missile status, ECM, compass, and legal/status indicators.
- [ ] Add player damage model:
      shields, energy banks, equipment damage, death.
- [ ] Add target lock / missile lock UI.
- [ ] Add station/planet compass behaviour.
- [ ] Add pause/options display and controls.

## Combat And Equipment

- [ ] Implement equipment inventory:
      lasers by view, missiles, ECM, fuel scoops, escape capsule, energy bomb,
      extra energy unit, docking computer, large cargo bay, galactic hyperdrive,
      mining lasers, military lasers.
- [ ] Add laser heat and cooldown by weapon type.
- [ ] Add missile arming, targeting, firing, tracking, ECM countermeasures.
- [ ] Add bounty, kill count, rating, and legal-status changes.
- [ ] Add cargo scooping and mining.
- [ ] Add escape capsule behaviour.

## Trading, Galaxy, And Screens

- [ ] Port galaxy seed generation and system data.
- [ ] Port market generation, prices, cargo units, and inventory.
- [ ] Add commander status, inventory, market, equip, buy/sell screens.
- [ ] Add local and galactic charts with cursor controls.
- [ ] Add distance, find planet, hyperspace target selection.
- [ ] Add save/load commander using MEGA65-friendly storage.
- [ ] Add mission state hooks for later special missions.

## Audio

- [ ] Replace remaining stub sound effects.
- [ ] Add laser, hit, explosion, missile, ECM, hyperspace, docking, warning,
      and UI sounds.
- [ ] Add title/docking music options if desired.
- [ ] Check SID timing and volume against MEGA65 output.

## Build, Test, And Tools

- [ ] Keep `build.bat` producing a runnable `mega-elite.d81`.
- [ ] Add a repeatable emulator smoke-test checklist.
- [ ] Add optional debug build flags for:
      render edges, TIDY cadence, slot state, AI counters, scanner points.
- [ ] Preserve reference-regeneration workflow for `src/generated/` and
      `target/*.bin`.
- [ ] Periodically compare generated/reference assets against upstream.
- [ ] Consider small assembly-level tests for math helpers:
      sign-magnitude add, MVS4/MVS5, TIDY, projection, divide wrappers.

## Known Watch Items

- [ ] `bitmap.asm` has shown up as an editor-touched file before without a
      meaningful diff. Do not include it in commits unless it has real changes.
- [ ] Git may warn about `C:\Users\scott/.config/git/ignore` permissions in
      this environment. Treat as local noise unless it blocks a command.
- [ ] Build may print VICE/AppData/OpenCBM warnings while still succeeding.
      Check the assembler output and D81 write before treating it as failed.
- [ ] Any routine using MEGA65 divider must read the integer quotient from
      `DIVOUT+4..+7`, not the fractional bytes at `DIVOUT+0..+3`.
- [ ] Any routine using hardware multiply/divide must assume registers are
      shared. Keep sequences tight and avoid interleaving unrelated math.
- [ ] Current respawn renews ships at `COBRA_Z_MAX`, which is intentionally
      near the edge of radar for playtesting. Real encounter spawning should
      choose entry points from system context and bubble population rules.
