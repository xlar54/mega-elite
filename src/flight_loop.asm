;=======================================================================================
; flight_loop.asm - the in-cockpit gameplay loop.
;
; animate_cobra is the per-frame loop: read keyboard, update player state
; (speed, roll/pitch rates, view, fire/death timers), step physics for every
; ship (mveit_advance via tactics_update_x), render the visible target into
; the back buffer, refresh the radar/compass, then flip pages and wait for
; vblank. Exits to BASIC on '.'. load_commander_screen is the lighter
; companion loop for the attract/title screen: same render + double-buffer
; cadence, but only Y/N input and no physics.
;
; Beyond the loop bodies, this file also currently owns the global ZP map
; for the rendering/physics pipeline (cb_*, sa_*, rx_/ry_/rz_*, cur_orient_ptr,
; etc.) plus the per-frame control state (ac_*, cb_pitch_rate, cb_visible_page,
; cb_fire_*, cb_color, etc.) and a handful of render scratch slots
; (target_*, tgt_*, cur_*, eff_*, cobra_off_screen). The render scratch can
; migrate to render.asm in a follow-up cleanup; the rest belongs here.
;=======================================================================================

; ZP slots (after elite_math which ends at $A6)
cb_vptr       = $A8                     ; ptr to current vertex/face (2 bytes)
cb_eptr       = $AA                     ; ptr to current edge (2 bytes)
cb_wz         = $AC                     ; world_z = Z_DIST + signed rz (2 bytes)
cb_sign       = $AE                     ; sign byte from current vertex/face
cb_idx        = $AF                     ; loop counter

; ZP slots $B0..$CC freed by the MVEIT refactor (used to be the camera
; pitch/roll trig snapshot + the four pitch*roll composites that the old
; render-time camera transform consumed; that pipeline is gone now).

; cb_a_zdist used to live at ZP $CD/$CE (Cobra A camera-frame z, 16-bit).
; It now lives in main RAM next to cb_a_wx/wy/z_sgn in ships.asm so cobras
; A and B share an identical position-block layout, which lets tactics and
; mveit address either ship through one pointer instead of two routines.

; ZP pointer to the active ship's orientation block (12 bytes, packed).
; Read by compute_effective_orientation and set_orientation_from_yaw, both
; via (cur_orient_ptr),y -- so it must live in zero page.
cur_orient_ptr = $D0                    ; word

; ZP pointers used by the small-angle rotation primitives. pos_a_ptr/pos_b_ptr
; address 16-bit signed-magnitude position axes (3 bytes each); orient_vec_ptr
; addresses a 16-bit orientation vector for the orient-rotation helpers.
pos_a_ptr      = $D2                    ; word
pos_b_ptr      = $D4                    ; word
orient_vec_ptr = $D6                    ; word

; ZP pointer to the active ship's blueprint header (used by
; setup_blueprint_state, which parses the header bytes via (cur_blueprint_ptr),y).
cur_blueprint_ptr = $D8                 ; word

; ZP pointers to the active ship's position block and self-rotation byte
; pair. Used by tactics_update, mveit_advance_one, and respawn_ship to
; address any cobra through a single routine instead of one per ship.
; Note: $DA-$DB is INF (the K_PCT slot pointer) declared in inwk.asm.
cur_pos_ptr   = $DC                     ; word -- &ship.wx_lo (8-byte block)
cur_self_ptr  = $DE                     ; word -- &ship.self_alpha (2-byte pair)

; Pair pointers used by mvs5 (Elite-style 16-bit Minsky-form orient pair
; rotation). MVS5 reads/writes (lo, hi) at (mvs5_x_ptr),y and
; (mvs5_y_ptr),y, with Y as the per-component byte offset within the
; orient vector (0/2/4 for x/y/z).
mvs5_x_ptr    = $E0                     ; word -- &first orient vector base
mvs5_y_ptr    = $E2                     ; word -- &second orient vector base

; Pointer used by mvs4 (player camera-frame rotation). Points at the base
; of one orient vector (6 bytes: x_lo, x_hi, y_lo, y_hi, z_lo, z_hi). MVS4
; rotates the vector through mveit_alpha and mveit_beta in place.
mvs4_ptr      = $E4                     ; word -- &orient vector base

; ZP pointer used by render_one_ship to dereference the per-ship blueprint
; pointer LUT entry: ship_blueprint_lo/hi gives the ADDRESS of the
; cb_*_blueprint_ptr storage variable, which itself contains the actual
; blueprint header address. Two levels of indirection -> need ZP for the
; indirect-Y dereference.
ros_bp_ptr    = $E6                     ; word -- &cb_*_blueprint_ptr

; Per-vertex rotated coords (sign-magnitude). rx_mag/rz_mag can reach ~156 for
; the Cobra (sqrt(128^2 + 90^2)), so 8-bit unsigned magnitude is enough.
rx_mag        = $B5
rx_sgn        = $B6
ry_mag        = $B7
ry_sgn        = $B8
rz_mag        = $B9
rz_sgn        = $BA

; signed_add scratch (input/output)
sa_a_mag      = $BB
sa_a_sgn      = $BC
sa_b_mag      = $BD
sa_b_sgn      = $BE

cb_tmp        = $BF


; --- tunables ---
; The ship's z-distance is animated between Z_MID +/- Z_AMP. World
; geometry values are on the original (historic) scale: the orient
; widening kept storage on Elite's $60 = 1.0, but compute_effective_orientation
; rescales the renderer's eff_*_mag back up to the 0..255 range, so
; projection / world geometry / blueprint vertex magnitudes all stay
; on the same scale they had pre-widening.
COBRA_Z_MID     = 850
COBRA_Z_AMP     = 200                   ; amplitude in world units (peak sin*amp/256)
COBRA_CX        = 160
COBRA_CY        = 70                    ; raised fore-view centre
COBRA_COLOR     = $0d                   ; light green
; Counts vary per ship type; setup_blueprint_state derives them from the
; blueprint header bytes 8 (verts*6), 9 (edges), 12 (faces*4) at render
; time. The Cobra Mk III happens to have 28/38/13.
COBRA_NUM_VERTS = 28
COBRA_NUM_EDGES = 38
COBRA_NUM_FACES = 13

; Camera near plane. Original Elite clamps per-vertex z to 4 before projection
; (LL9/LL140), then lets the 2D line clipper handle oversized projected lines.
; We keep the same threshold for close station mouths and ship fly-bys; the
; renderer still clips one unsafe endpoint back onto this plane when needed.
COBRA_NEAR_Z    = 4

; Diagnostic: leave the bitmap viewport uncleared between frames. This should
; make any successfully plotted ship pixels accumulate/trail on screen.
COBRA_DEBUG_NO_VIEW_CLEAR = 0

; Diagnostic: draw only the rear-face detail edges (cockpit/window and engines)
; in a contrasting colour. Edges 23..37 are the detail range in the Cobra data.
COBRA_DEBUG_DETAIL_EDGES_ONLY = 0
COBRA_DEBUG_DETAIL_EDGES_FIRST = 0
COBRA_DEBUG_DETAIL_EDGES_WHITE = 0
COBRA_DEBUG_DETAIL_COLOR = $01




;---------------------------------------------------------------------------------------
; animate_cobra - clear+redraw loop, incrementing yaw each frame. SPACE exits.
; clear_bitmap wipes pixel data without disturbing the screen-RAM char codes that
; hold the title/prompt text, so labels stay put while the ship spins underneath.
;---------------------------------------------------------------------------------------
; Roll rate (alpha) and pitch rate (beta) follow Elite's ALPHA/BETA model:
; each frame the rate value is applied directly as a small-angle rotation to
; every ship's position and orientation vectors (mveit_advance). Upstream
; converts JSTX/JSTY to effective caps of ALP1 ~= 31 and BET1 ~= 8; keep the
; live caps aligned with that so docking rotation rates stay in the same band.
RATE_MAX        = 31                    ; max alpha (per-frame roll, signed)
RATE_MIN        = $E1                   ; -31 in 2's complement
ROLL_TICK_DIV   = 1                     ; frames per roll acceleration/deceleration step
ROLL_RATE_STEP  = 4                     ; held-roll ramp; approximates Elite's JSTX += 14 curve

; Throttle model: A increments player_speed (capped at MAX_SPEED), Z decrements
; (capped at MIN_SPEED). Each frame, target positions move opposite the current
; camera-forward vector, so after pitching/rolling the flight path follows the
; ship's nose instead of staying pinned to old world-Z.
SPEED_MAX       = 40                    ; matches Elite DELTA's 1..40 range
SPEED_MIN       = 1
; Z_MIN must keep the cobra fully on-screen. Worst case rotated extent is
; sqrt(128^2 + 90^2) ~= 156 in xz and 94 in y. With Z_MIN=250 -> world_z
; >= 94 -> max delta_x = 156*255/94 = 423; in practice the cobra stays
; on-screen because the renderer clips off-viewport edges anyway.
COBRA_Z_MIN     = 250                   ; close-pass distance: ship fills viewport
COBRA_Z_MAX     = 5000                  ; spawn far enough to start as a tiny dot

; Scanner range tuning. The C64 scanner rejects ships when any high-byte
; magnitude has bit 6/7 set (|axis_hi| >= $40). SCANNER_RANGE_SHIFT = 0
; preserves that original range; 1 doubles scanner range by compressing the
; displayed x/y/z by one bit and rejecting at |axis_hi| >= $80. Keep this at
; 0 or 1; larger values would exceed the 8-bit high-byte scanner input.
SCANNER_RANGE_SHIFT = 1
SCANNER_RANGE_CUTOFF_HI = $40 << SCANNER_RANGE_SHIFT
SCANNER_RANGE_REJECT_MASK = $ff - (SCANNER_RANGE_CUTOFF_HI - 1)
SHIP_FAROF_HI = 224                    ; upstream FAROF removes ships beyond this
SHIP_REAR_RESPAWN_HI = SCANNER_RANGE_CUTOFF_HI
SECURITY_SHIP_SPEED = 12                ; station-launched Viper speed
STATION_SECURITY_MOUTH_OFFSET = 160     ; Coriolis slot face offset along station nosev
STATION_TRAFFIC_APPROACH_OFFSET = 240   ; docking traffic starts just outside the mouth
STATION_TRAFFIC_DOCK_CLOSE = 32         ; remove docking traffic when it reaches the mouth
STATION_TRAFFIC_CUTOFF = 128            ; station-safe traffic roll per 256 frames; 0 disables
STATION_TRAFFIC_MAX_ACTIVE = 5          ; cap station traffic so combat/debris still has room
IN_SYSTEM_JUMP_SPEED = $ff              ; torus/space-skip effective DELTA
IN_SYSTEM_JUMP_TICKS = 128              ; max MVEIT ticks per J keypress
IN_SYSTEM_JUMP_PLANET_LOCK_HI = (>PLANET_WORLD_RADIUS) + 25
IN_SYSTEM_JUMP_SHIP_LOCK_MASK = %11100000
IN_SYSTEM_JUMP_STATION_LOCK_MASK = %10000000
CABIN_TEMP_BASE = 30                   ; original deep-space CABTMP value
CABIN_TEMP_CHECK_PHASE = 20            ; original sun check phase in mcnt & 31
CABIN_TEMP_CHECK_MASK = $1f
CABIN_TEMP_FAR_MASK = %11100000        ; mapped MAS2 top-byte gate: hi >= $20
FUEL_SCOOP_TEMP_MIN = 224              ; original CABTMP threshold for scooping
FUEL_MAX_TENTHS = 70                   ; QQ14 full tank = 7.0 light years
CARGO_SCOOP_XY_MAX = 72                ; near-centre pickup window for loose cargo
CARGO_SCOOP_Z_MAX = 96                 ; close-range pickup depth
CARGO_TONNE_ITEM_COUNT = 13            ; Food..Minerals consume hold tonnage
CARGO_ITEM_ALLOYS = 9
CARGO_ITEM_ALIEN_ITEMS = 16
LASER_TEMP_BASE = 8                    ; dashboard LT resting width
LASER_TEMP_HEAT = 12                   ; compact per-shot GNTMP-style heat
LASER_TEMP_OVERHEAT = 48               ; block firing while LT is in the red
ENEMY_FIRE_RATE_MASK = $0f              ; hostile fire on (mcnt EOR slot) & mask == 0
ENEMY_FIRE_DAMAGE   = 9                 ; original-ish enemy laser byte #19 / 2
ENEMY_FIRE_VIS_FRAMES = 4               ; frames an enemy laser line stays visible after a shot
ENEMY_FIRE_VIS_SLOT = 0                 ; draw_enemy_laser reuses vertex scratch after ship rendering
ENEMY_FIRE_VIS_COLOR = $02              ; red (PETSCII red == colour 2)
ENEMY_FIRE_IMPACT_Y = COBRA_VP_BOT      ; enemy lasers terminate near the bottom viewport
ENEMY_FIRE_HIT_X_BASE = COBRA_CX - 20   ; real hits land within +/-20 px of centre
ENEMY_FIRE_MISS_LEFT_X_BASE = COBRA_CX - 64
ENEMY_FIRE_MISS_RIGHT_X_BASE = COBRA_CX + 33
ENEMY_FIRE_RANGE_MASK = %11100000       ; original TACTICS: x_hi|y_hi|z_hi must be < $20
PLAYER_LASER_DAMAGE = 15                ; upstream pulse-laser power (POW)
STATION_LASER_HIT_RADIUS = 224          ; broad body cone for angering the station
DAMAGE_BORDER_FLASH_FRAMES = 4          ; how long the border stays red after a hit
DAMAGE_BORDER_COLOR = $0A               ; light red border on shield/energy hit
DEFENCE_RECHARGE_MASK = $07             ; original shield/energy cadence: MCNT & 7
ENERGY_LOW_CHECK_PHASE = 10             ; original MA93 low-energy message phase
ENERGY_LOW_CHECK_MASK = $1f
ENERGY_LOW_THRESHOLD = 50               ; original "ENERGY LOW" threshold
FLIGHT_MESSAGE_FRAMES = 80
MISSILE_STATE_NONE = 0
MISSILE_STATE_ARMED = 1
MISSILE_STATE_LOCKED = 2
MISSILE_NO_TARGET = $ff
MISSILE_LAUNCH_Y = 28
MISSILE_LAUNCH_Z = 160
MISSILE_HOMING_STEP = 80
MISSILE_IMPACT_DAMAGE = 250
ECM_TIMER_FRAMES = 32
ENCOUNTER_HOSTILE_CUTOFF = 90           ; original-style 35% extra-vessel test
ENCOUNTER_BENIGN_CUTOFF  = 35           ; original-style benign/junk/trader test
ENCOUNTER_LONE_HOSTILE_CUTOFF = 100     ; below this: hunter; otherwise: pirate pack
ENCOUNTER_MAX_DYNAMIC_ACTIVE = 7        ; leave room for churn/debris/missiles later
ENCOUNTER_MAX_HOSTILES = 4              ; keep expanded slots from becoming a dogpile
ENCOUNTER_MAX_PIRATES = 4               ; original packs, but one pack's worth locally
ENCOUNTER_MAX_POLICE = 4                ; original station cop cap shape
ENCOUNTER_MAX_JUNK = 3                  ; original JUNK gate for cargo/boulder/asteroid
ENCOUNTER_MAX_THARGOIDS = 1             ; normal-space rare alien cap
ENCOUNTER_THARGOID_ROLL = 136           ; original MTT1 rare alien/Cougar test value
ENCOUNTER_ROCK_HERMIT_CUTOFF = 252      ; 1.2% from the benign junk path
ENCOUNTER_HOSTILE_SPEED = 8             ; pirates close faster than traders
ENCOUNTER_HOSTILE_AI    = %11000000     ; AI on + minimum original aggression
ENCOUNTER_AGGRESSIVE_AI = %01000000     ; original byte #32 aggression bit
ENCOUNTER_PACIFIED_AI_MASK = %10000001  ; safe-zone pirates keep only passive AI bits
ENCOUNTER_HOSTILE_NEWB = %00000100      ; NEWB bit 2 = hostile
ENCOUNTER_PIRATE_NEWB = %00001000       ; NEWB bit 3 = pirate
ENCOUNTER_HOSTILE_PIRATE_NEWB = %00001100
ENCOUNTER_DOCKING_NEWB = %00010000      ; NEWB bit 4 = non-player docking intent
ENCOUNTER_FRIENDLY_NEWB = %00100000     ; innocent bystander/trader-style traffic
ENCOUNTER_POLICE_NEWB = %01000000       ; NEWB bit 6 = police/copper
LEGAL_RECORD_FUGITIVE = 50              ; upstream FIST >= 50 displays Fugitive
LEGAL_RECORD_MINOR_OFFENCE = 1          ; minimum FIST value for visible Offender
LEGAL_RECORD_POLICE_KILL = 64           ; upstream cop kills OR bit 6 into FIST

COBRA_VP_TOP    = 16                    ; viewport bounds for edge clipping
COBRA_VP_BOT    = 136
COBRA_VP_RIGHT_HI = 1                   ; x < 320 = (hi=1 AND lo<64) OR hi=0
COBRA_VP_RIGHT_LO = 64






; cb_pitch_rate is 16-bit signed (low + hi), capped at +/- PITCH_RATE_MAX.
; Holding S/X nudges the rate by INC; releasing both lets it return to zero.
; mveit_advance reads the high byte
; (cb_pitch_rate_hi) as beta -- the per-frame small-angle pitch applied to
; every ship. The 16-bit width gives sub-degree precision while ramping
; the rate up so tap-vs-hold has a real ramp instead of binary on/off.
;
; PITCH_RATE_MAX picks the top angular velocity at full ramp:
;   max_pitch_units_per_frame = MAX/256 = 8 at MAX=2048
;   per_frame_angle = beta/256 of a radian ~= 1.8deg max
; INC is the per-tap acceleration/deceleration step, including the first tap
; from rest. That keeps startup easing symmetrical with the nice gradual
; slowdown from opposite-direction input.
PITCH_RATE_MAX       = 2048
PITCH_RATE_MIN       = -2048
PITCH_RATE_INC       = 256
PITCH_TICK_DIV       = 1
; Deadzone: when |cb_pitch_rate| < this, snap to 0. Without it, decelerating
; with the opposite key can leave a tiny residual rate that keeps the world
; slowly drifting after the player has stopped tapping. Keep this equal to
; INC so the first pitch step survives the snap-to-zero test.
PITCH_RATE_DEADZONE  = 256


; Throttle tick divider: A/Z keys nudge speed once every SPEED_TICK_DIV frames
; while held. With 50fps and DIV=4, that's 12.5 speed changes/sec, so going
; from SPEED_MIN=1 to SPEED_MAX=40 takes just over 3 sec while holding A.
SPEED_TICK_DIV  = 4

;---------------------------------------------------------------------------------------
; QQ11 / QQ12: upstream Elite's "current view" + "docked flag". Together they
; replace any per-state-machine dispatch.
;
; QQ12 = $FF when docked, $00 when in flight. Bit 7 is what upstream tests --
; `bit qq12; bmi <docked>` -- so any nonzero high-bit value means docked.
;
; QQ11 selects which screen the main loop is currently presenting. Upstream
; values (elite-source.asm:886), reused verbatim so future ports of TT102 /
; STATUS / TT22 / TT23 / EQSHP / TT219 / TT208 / etc. drop in by name:
;
;   0   Space view (in flight; combine with cb_current_view 0..3 for which
;       view direction)
;   1   Data on System screen
;   2   Buy Cargo screen
;   3   Witch-space mis-jump arrival
;   4   Sell Cargo screen
;   6   Death screen
;   8   Status Mode
;   9   Inventory
;   10  File save/load
;   13  Title (rotating-ship attract)
;   16  Market Price screen
;   32  Equip Ship screen
;   64  Long-range (galactic) chart
;   128 Short-range (local) chart
;   255 Launch transition (just-pressed-f1, before flight begins)
VIEW_SPACE        = 0
VIEW_DATA         = 1
VIEW_BUY          = 2
VIEW_WITCHSPACE   = 3
VIEW_SELL         = 4
VIEW_DEATH        = 6
VIEW_STATUS       = 8
VIEW_INVENTORY    = 9
VIEW_FILE         = 10
VIEW_TITLE        = 13
VIEW_MARKET       = 16
VIEW_EQUIP        = 32
VIEW_GAL_CHART    = 64
VIEW_LOCAL_CHART  = 128
VIEW_LAUNCH       = 255
GAME_EXIT_BASIC   = 0
GAME_EXIT_TITLE   = 1
KEY_CURSOR_UP     = $AF
KEY_CURSOR_DOWN   = $11
KEY_CURSOR_RIGHT  = $1D
KEY_CURSOR_LEFT   = $5F
KEY_CURSOR_UP_ALT    = $91              ; $D610 unshifted cursor up on MEGA65
KEY_CURSOR_LEFT_ALT  = $9D              ; $D610 unshifted cursor left on MEGA65
CHART_JOY_TICK_DIV = 4                  ; galactic chart: repeat cursor at ~12.5 Hz while held
LOCAL_CHART_JOY_TICK_DIV = 1            ; local chart: repeat every frame (~50 Hz) for smooth motion
DEATH_ANIM_FRAMES = 128                ; upstream LASCT path runs ~127 M% frames
DEATH_DEBRIS_COUNT = 5                 ; upstream waits until FRIN+4 is occupied
LAUNCH_TUNNEL_FRAMES = 96              ; launch-slot progress target; step accelerates
DOCK_TUNNEL_START_FRAME = 0            ; docking starts at the mouth's first frame
DOCK_TUNNEL_END_FRAME = 41             ; exit just after the mouth fills the viewport
HYPERSPACE_COUNTDOWN_INITIAL_DELAY = 15 ; original QQ22 first countdown hold
HYPERSPACE_COUNTDOWN_TICK_DELAY = 5     ; original QQ22 hold after first tick
HYPERSPACE_TUNNEL_FRAMES = 150          ; about three seconds at 50 Hz
HYPERSPACE_STREAK_COUNT = 24
HYPERSPACE_STREAK_STAGES = 8
HYPERSPACE_STREAK_MAX_AGE = 16
STATION_BUMP_DAMAGE = 5                ; original MA67/OOPS small station dent

animate_cobra:
        ; main_entry now routes through bay_init before this main loop, so
        ; we open in docked mode (qq12 = $FF, qq11 = VIEW_STATUS). The
        ; docked F1 handler in dispatch_buffered_key calls launch when the
        ; player undocks. animate_cobra itself is a pure main loop -- no
        ; flag or bubble setup lives here anymore.

_ac_loop:
        jsr wait_vblank                 ; frame-lock to ~50 Hz
        jsr damage_border_update        ; red-border flash decays after a hit

        ; -------- Joystick scan (both C64 ports, active-low) --------
        ; Port 1 lives on CIA1 PRB ($DC01), which is already input. Port 2
        ; lives on PRA ($DC00), but the keyboard scan normally drives PRA as
        ; row-select output, so briefly switch DDRA to input, sample, then
        ; restore DDRA=$FF before scanning the keyboard matrix below.
        lda #$FF
        sta $DC00                       ; no keyboard row selected
        lda $DC01                       ; port 1: bits 0..4 = U/D/L/R/fire
        sta ac_joy_state
        lda #$00
        sta $DC02                       ; PRA DDR input for port 2 sample
        lda $DC00
        and ac_joy_state                ; active-low: either port can clear bit
        sta ac_joy_state
        lda #$FF
        sta $DC02                       ; restore PRA DDR for keyboard rows

        ; -------- Matrix scan for row 1 (A = fire) --------
        ; A = col 2 (upstream Elite fire key). Z = col 4 (currently unused;
        ; throttle moved off to SPACE / "?" per the manual).
        lda #$FD                        ; %11111101 -- select row 1 (PA bit 1 low)
        sta $DC00
        lda $DC01                       ; cleared bits = pressed columns
        sta ac_kbd_row1

        ; -------- Matrix scan for X (pitch up / pull up) --------
        ; X lives on row 2, col 7. Cleared bits = pressed.
        lda #$FB                        ; %11111011 -- select row 2
        sta $DC00
        lda $DC01
        sta ac_kbd_row2

        ; -------- Matrix scan for SPACE / RUN-STOP (row 7) --------
        ; SPACE = col 4 (now throttle-up), RUN/STOP = col 7. Cleared = pressed.
        lda #$7F                        ; %01111111 -- select row 7
        sta $DC00
        lda $DC01
        sta ac_kbd_row7
        and #$80                        ; bit 7 = STOP column
        bne _ac_stop_done
        ; Only let RUN/STOP leave the program once the commander is in flight.
        ; On the docked status page, a noisy/raw matrix read here can otherwise
        ; return to BASIC before the key dispatcher ever sees F1.
        bit qq12
        bpl _ac_done                    ; STOP held in flight -> exit cockpit
_ac_stop_done:

        ; -------- Matrix scan for roll keys (row 5) --------
        ; Row 5: "." = col 4, "," = col 7. Cleared bits = pressed.
        lda #$DF                        ; %11011111 -- select row 5
        sta $DC00
        lda $DC01
        sta ac_kbd_row5

        ; -------- Matrix scan for "?" / "/" throttle-down (row 6, col 7) --------
        ; The "/" key (shifted = "?") sits at row 6 col 7. Cleared = pressed.
        lda #$BF                        ; %10111111 -- select row 6
        sta $DC00
        lda $DC01
        sta ac_kbd_row6

        ; On chart screens the joystick steers the chart cursor instead of the
        ; ship. Fire selects the nearest system, matching the keyboard "6"
        ; route into the system-data screen.
        lda qq11
        cmp #VIEW_GAL_CHART
        beq _ac_handle_chart_joy
        cmp #VIEW_LOCAL_CHART
        bne _ac_after_chart_joy
_ac_handle_chart_joy:
        jsr handle_chart_joystick
_ac_after_chart_joy:

        ; Skip held flight inputs while docked or while a full-screen
        ; in-flight information page is up. Function keys return to
        ; VIEW_SPACE and rebuild the cockpit before controls resume.
        ; The universe still advances on those in-flight pages below, matching
        ; upstream Elite: charts/data/inventory do not make space safe.
        bit qq12
        bmi _ac_after_held_input
        lda qq11
        cmp #VIEW_SPACE
        bne _ac_after_held_input

        inc ac_speed_tick
        lda ac_speed_tick
        cmp #SPEED_TICK_DIV
        bcc _ac_after_throttle
        lda #0
        sta ac_speed_tick

        ; SPACE held? row 7 col 4 -> accelerate.
        lda ac_kbd_row7
        and #$10
        bne _ac_check_decel
        lda player_speed
        cmp #SPEED_MAX
        beq _ac_check_decel
        clc
        adc #1
        sta player_speed
_ac_check_decel:
        ; "?" / "/" held? row 6 col 7 -> decelerate.
        lda ac_kbd_row6
        and #$80
        bne _ac_after_throttle
        lda player_speed
        cmp #SPEED_MIN
        beq _ac_after_throttle
        bcc _ac_after_throttle
        sec
        sbc #1
        sta player_speed
_ac_after_throttle:

        ; -------- Held roll input with automatic return-to-centre --------
        inc ac_roll_tick
        lda ac_roll_tick
        cmp #ROLL_TICK_DIV
        bcc _ac_after_roll_input
        lda #0
        sta ac_roll_tick

        ; "," / joystick-left held alone -> roll left.
        ; "." / joystick-right held alone -> roll right.
        ; If neither or both are held, bleed the roll rate back toward zero.
        lda #0
        sta ac_input_flags
        lda ac_kbd_row5
        and #$80                        ; comma column clear = pressed
        bne _ac_roll_check_joy_left
        lda #1
        sta ac_input_flags
_ac_roll_check_joy_left:
        lda ac_joy_state
        and #$04                        ; joystick left
        bne _ac_roll_check_right
        lda ac_input_flags
        ora #1
        sta ac_input_flags
_ac_roll_check_right:
        lda ac_kbd_row5
        and #$10                        ; period column clear = pressed
        bne _ac_roll_check_joy_right
        lda ac_input_flags
        ora #2
        sta ac_input_flags
_ac_roll_check_joy_right:
        lda ac_joy_state
        and #$08                        ; joystick right
        bne _ac_roll_dispatch
        lda ac_input_flags
        ora #2
        sta ac_input_flags
_ac_roll_dispatch:
        lda ac_input_flags
        cmp #1
        beq _ac_roll_left
        cmp #2
        beq _ac_roll_right
        bra _ac_roll_neutral

_ac_roll_left:
        lda cb_roll_rate
        bmi _ac_roll_left_neg
        sec
        sbc #ROLL_RATE_STEP
        bra _ac_roll_left_store
_ac_roll_left_neg:
        cmp #(RATE_MIN + ROLL_RATE_STEP)
        bcs _ac_roll_left_sub
        lda #RATE_MIN
        bra _ac_roll_left_store
_ac_roll_left_sub:
        sec
        sbc #ROLL_RATE_STEP
_ac_roll_left_store:
        sta cb_roll_rate
        bra _ac_after_roll_input

_ac_roll_right:
        lda cb_roll_rate
        bmi _ac_roll_right_neg
        cmp #(RATE_MAX - ROLL_RATE_STEP + 1)
        bcc _ac_roll_right_add
        lda #RATE_MAX
        bra _ac_roll_right_store
_ac_roll_right_neg:
        clc
        adc #ROLL_RATE_STEP
        bmi _ac_roll_right_store
        cmp #(RATE_MAX + 1)
        bcc _ac_roll_right_store
        lda #RATE_MAX
        bra _ac_roll_right_store
_ac_roll_right_add:
        clc
        adc #ROLL_RATE_STEP
_ac_roll_right_store:
        sta cb_roll_rate
        bra _ac_after_roll_input

_ac_roll_neutral:
        lda cb_roll_rate
        beq _ac_after_roll_input
        bmi _ac_roll_neutral_neg
        sec
        sbc #1
        sta cb_roll_rate
        bra _ac_after_roll_input
_ac_roll_neutral_neg:
        clc
        adc #1
        sta cb_roll_rate

_ac_after_roll_input:

        ; -------- Held pitch input with automatic return-to-centre --------
        inc ac_pitch_tick
        lda ac_pitch_tick
        cmp #PITCH_TICK_DIV
        bcc _ac_after_pitch_input
        lda #0
        sta ac_pitch_tick

        ; S / joystick-forward held alone -> pitch down / dive
        ; (negative beta, marker left). X / joystick-back held alone ->
        ; pitch up / pull up (positive beta, marker right).
        ; If neither or both are held, bleed the pitch rate back toward zero.
        lda #0
        sta ac_input_flags
        lda ac_kbd_row1
        and #$20                        ; S column clear = pressed
        bne _ac_pitch_check_joy_up
        lda #1
        sta ac_input_flags
_ac_pitch_check_joy_up:
        lda ac_joy_state
        and #$01                        ; joystick up/forward = dive
        bne _ac_pitch_check_x
        lda ac_input_flags
        ora #1
        sta ac_input_flags
_ac_pitch_check_x:
        lda ac_kbd_row2
        and #$80                        ; X column clear = pressed
        bne _ac_pitch_check_joy_down
        lda ac_input_flags
        ora #2
        sta ac_input_flags
_ac_pitch_check_joy_down:
        lda ac_joy_state
        and #$02                        ; joystick down/back = climb
        bne _ac_pitch_dispatch
        lda ac_input_flags
        ora #2
        sta ac_input_flags
_ac_pitch_dispatch:
        lda ac_input_flags
        cmp #1
        beq _ac_pitch_input_down
        cmp #2
        beq _ac_pitch_input_up
        bra _ac_pitch_neutral

_ac_pitch_input_down:
        sec
        lda cb_pitch_rate
        sbc #<PITCH_RATE_INC
        sta cb_pitch_rate
        lda cb_pitch_rate_hi
        sbc #>PITCH_RATE_INC
        sta cb_pitch_rate_hi
        ; Clamp to MIN.
        sec
        lda cb_pitch_rate
        sbc #<PITCH_RATE_MIN
        lda cb_pitch_rate_hi
        sbc #>PITCH_RATE_MIN
        bpl _ac_after_pitch_input
        lda #<PITCH_RATE_MIN
        sta cb_pitch_rate
        lda #>PITCH_RATE_MIN
        sta cb_pitch_rate_hi
        bra _ac_after_pitch_input

_ac_pitch_input_up:
        clc
        lda cb_pitch_rate
        adc #<PITCH_RATE_INC
        sta cb_pitch_rate
        lda cb_pitch_rate_hi
        adc #>PITCH_RATE_INC
        sta cb_pitch_rate_hi
        ; Clamp to MAX.
        sec
        lda #<PITCH_RATE_MAX
        sbc cb_pitch_rate
        lda #>PITCH_RATE_MAX
        sbc cb_pitch_rate_hi
        bpl _ac_after_pitch_input
        lda #<PITCH_RATE_MAX
        sta cb_pitch_rate
        lda #>PITCH_RATE_MAX
        sta cb_pitch_rate_hi
        bra _ac_after_pitch_input

_ac_pitch_neutral:
        lda cb_pitch_rate_hi
        bmi _ac_pitch_neutral_neg
        ora cb_pitch_rate
        beq _ac_after_pitch_input
        ; Positive: step down toward zero, snapping if we cross it.
        sec
        lda cb_pitch_rate
        sbc #<PITCH_RATE_INC
        sta cb_pitch_rate
        lda cb_pitch_rate_hi
        sbc #>PITCH_RATE_INC
        sta cb_pitch_rate_hi
        bpl _ac_after_pitch_input
        lda #0
        sta cb_pitch_rate
        sta cb_pitch_rate_hi
        bra _ac_after_pitch_input

_ac_pitch_neutral_neg:
        ; Negative: step up toward zero, snapping if we cross it.
        clc
        lda cb_pitch_rate
        adc #<PITCH_RATE_INC
        sta cb_pitch_rate
        lda cb_pitch_rate_hi
        adc #>PITCH_RATE_INC
        sta cb_pitch_rate_hi
        bmi _ac_after_pitch_input
        lda cb_pitch_rate_hi
        ora cb_pitch_rate
        beq _ac_after_pitch_input
        lda #0
        sta cb_pitch_rate
        sta cb_pitch_rate_hi

_ac_after_pitch_input:
_ac_after_held_input:
        ; Docked full-screen pages are static. In-flight information pages
        ; continue through the flight loop below so collisions, station/planet
        ; checks, AI, and object movement still happen like the original.
        bit qq12
        bmi _ac_drain

        ; -------- Pulse-laser heat/cooldown + death flash bookkeeping --------
        lda dash_left_levels+4          ; LT bar doubles as compact gun temp
        cmp #LASER_TEMP_BASE
        beq _ac_tick_fire_cd
        dec dash_left_levels+4
        ldx #4
        jsr redraw_left_bar_if_visible
_ac_tick_fire_cd:
        lda cb_fire_cd
        beq _ac_tick_flash
        dec cb_fire_cd
_ac_tick_flash:
        lda cb_fire_flash
        beq _ac_tick_death
        dec cb_fire_flash
_ac_tick_death:
        ; Death flash: every active slot has a small resident timer outside
        ; INWK+31, leaving the original tail byte free for missile metadata.
        ; Tick all active timers; a slot that transitions 1 -> 0 is removed
        ; from the bubble, matching upstream's killed-ship lifecycle. New
        ; traffic comes through the encounter/security spawners.
        ldx #0
_ac_death_loop:
        lda FRIN,x
        beq _ac_death_skip_celestial
        bmi _ac_death_skip_celestial
        stx ac_xsav
        lda ship_death_timer,x
        beq _ac_death_next
        sec
        sbc #1
        sta ship_death_timer,x
        bne _ac_death_next              ; still flashing
        ldx ac_xsav
        jsr cargo_maybe_drop_from_dead_slot
        bcs _ac_death_next
        ldx ac_xsav
        jsr despawn_ship                ; timer just ended -> remove ship
_ac_death_next:
        ldx ac_xsav
_ac_death_skip_celestial:
        inx
        cpx #SHIP_LUT_COUNT
        bcc _ac_death_loop

        jsr player_missile_lock_update
        jsr ecm_tick

_ac_check_fire:
        ; Skip the fire path entirely when docked or while viewing a full-screen
        ; in-flight information page. Original Elite keeps the universe moving
        ; there, but skips missile/laser locking because it is not a space view.
        bit qq12
        bmi _ac_drain
        lda qq11
        cmp #VIEW_SPACE
        bne _ac_drain
        ; A or joystick fire held + cooldown ready -> fire one shot.
        lda ac_kbd_row1
        and #$04                        ; row 1 col 2 = A
        beq _ac_fire_pressed
        lda ac_joy_state
        and #$10                        ; joystick fire
        bne _ac_drain                   ; neither fire input held
_ac_fire_pressed:
        lda cb_fire_cd
        bne _ac_drain                   ; still cooling
        lda dash_left_levels+4
        cmp #LASER_TEMP_OVERHEAT
        bcs _ac_drain                   ; laser overheated
        clc
        adc #LASER_TEMP_HEAT
        sta dash_left_levels+4

        ; Arm cooldown + visible-flash.
        lda #FIRE_COOLDOWN
        sta cb_fire_cd
        lda #FIRE_FLASH_FRAMES
        sta cb_fire_flash

        ; SID: pulse-laser zap (sfxplas).
        lda #0
        jsr audio_play
        jsr player_drain_laser_energy

        ; Original ANGRY only makes the station hostile when the station is
        ; actually hit (or an innocent is attacked), not for every shot inside
        ; the safe zone. Check the station before normal ship hits; station
        ; damage itself is not modelled yet, only the hostile response.
        jsr check_station_laser_hit
        bcc _ac_fire_check_ships
        jsr legal_register_offence
        jsr station_alert_on_player_fire

        ; Hit if the line of fire passes through any active ship's bounding
        ; sphere. select_laser_target returns the nearest hit slot in X and
        ; laser_target_slot, skipping ships already exploding.
_ac_fire_check_ships:
        jsr select_laser_target
        bcc _ac_drain                   ; missed -> drop into key drain

_ac_fire_hit:
        stx ac_xsav                     ; hit slot
        jsr register_ship_laser_offence
        ldx ac_xsav
        lda ship_energy_lo,x
        sta cur_self_ptr
        lda ship_energy_hi,x
        sta cur_self_ptr+1
        ldy #0
        lda (cur_self_ptr),y
        beq _ac_drain                   ; defensive: already dead
        sec
        sbc #PLAYER_LASER_DAMAGE
        bcc _ac_fire_kill
        sta (cur_self_ptr),y
        bne _ac_fire_survived

        ; Energy just hit zero -- start this slot's death flash.
_ac_fire_kill:
        ldx ac_xsav
        jsr combat_register_kill
        ldx ac_xsav
        lda #DEATH_FLASH_FRAMES
        sta ship_death_timer,x
        ; SID: cobra exploding (sfxhit).
        lda #2
        jsr audio_play
        jmp _ac_drain

_ac_fire_survived:
        ; Original ANGRY wakes a surviving ship after a laser strike. That
        ; turns friendly traffic into an active hostile instead of leaving it
        ; as passive scenery after the player shoots it.
        ldx ac_xsav
        jsr mark_ship_hostile

        ; -------- $D610 buffer for the other keys --------
        ; Held flight controls live on the matrix-scan path above; the
        ; buffer is only used for discrete controls such as function-key
        ; view changes. We process AT MOST ONE buffered key per frame --
        ; if a held key keeps refilling the buffer, draining all of them
        ; in one frame would starve rendering and the input would feel
        ; locked. One key per frame still feels instant at human typing
        ; rates.
_ac_drain:
        jsr dispatch_buffered_key
        lda game_exit_reason
        cmp #GAME_EXIT_TITLE
        beq _ac_leave_loop
        jsr hyperspace_countdown_tick
        jmp _ac_render

_ac_render:
        bit qq12
        bmi _ac_render_docked

        ; Pitch deadzone: if |cb_pitch_rate| < PITCH_RATE_DEADZONE, snap to 0.
        ; Stops the cobra drifting from a tiny residual rate that the stars'
        ; coarser scaling already rounds away to 0.
        ; Range check: rate >= DEADZONE OR rate <= -DEADZONE -> outside, keep.
        sec
        lda cb_pitch_rate
        sbc #<PITCH_RATE_DEADZONE
        lda cb_pitch_rate_hi
        sbc #>PITCH_RATE_DEADZONE
        bpl _ac_pitch_dz_done           ; rate >= DEADZONE
        clc
        lda cb_pitch_rate
        adc #<PITCH_RATE_DEADZONE
        sta cb_tmp
        lda cb_pitch_rate_hi
        adc #>PITCH_RATE_DEADZONE
        bmi _ac_pitch_dz_done           ; rate <= -DEADZONE
        ora cb_tmp
        beq _ac_pitch_dz_done           ; rate == -DEADZONE
        ; Inside (-DEADZONE, +DEADZONE): snap to 0.
        lda #0
        sta cb_pitch_rate
        sta cb_pitch_rate_hi
_ac_pitch_dz_done:

        ; --- AI: original-style TACTICS cadence. Normal ships only get a
        ;     tactics pass when (mcnt EOR slot) & 7 == 0; missiles would run
        ;     every frame once implemented. Runs before MVEIT so newly seeded
        ;     self-rotation/acceleration take effect in the same frame.
        ; tactics_update clobbers X (signed_add returns the sign byte in X),
        ; so save the loop slot to xsav before the JSR and restore before INX.
        ldx #0
_ac_tac_loop:
        lda FRIN,x
        beq _ac_tac_skip_celestial
        bmi _ac_tac_skip_celestial
        cpx #CELESTIAL_STATION_SLOT
        beq _ac_tac_skip_celestial
        cmp #SHIP_TYPE_MISSILE
        beq _ac_tac_now
        txa
        eor mcnt
        and #$07
        bne _ac_tac_skip_celestial
_ac_tac_now:
        stx ac_xsav
        jsr tactics_update
        ldx ac_xsav
_ac_tac_skip_celestial:
        inx
        cpx #SHIP_LUT_COUNT
        bcc _ac_tac_loop
_ac_tac_done:

        ; Hostile laser hits during the tactics loop only set a pending
        ; death flag (player_apply_laser_hit returns inside a deep tactics
        ; call stack). Resolve it here, outside the loop, so the regular
        ; death sequence runs with the same stack discipline as bump death.
        lda enemy_kill_pending
        beq _ac_no_enemy_kill
        lda #0
        sta enemy_kill_pending
        jsr player_death_sequence
        jmp _ac_leave_loop
_ac_no_enemy_kill:

        ; Elite-style MVEIT physics: in-place mutation of every ship's
        ; (camera-frame) position and orientation by the player's per-frame
        ; alpha (cb_roll_rate) and beta (cb_pitch_rate_hi). No more world-frame
        ; vs camera-frame split, no more accumulated cb_pangle/cb_angle, no
        ; more pre-frame trig snapshot needed at the player level.
        jsr mveit_advance
        jsr station_update_security
        jsr station_update_docking_traffic
        jsr maybe_spawn_encounter
        jsr player_update_defence_recharge
        jsr update_commander_condition

        jsr station_check_dock
        bcc _ac_check_planet_impact
        cmp #STATION_DOCK_RESULT_DOCK
        beq _ac_dock_success
        cmp #STATION_DOCK_RESULT_BUMP
        beq _ac_station_bump
        jsr player_death_sequence
        jmp _ac_leave_loop
_ac_dock_success:
        jsr player_dock_sequence
        jmp _ac_loop
_ac_station_bump:
        jsr player_station_bump_sequence
        bcc _ac_check_planet_impact
        jsr player_death_sequence
        jmp _ac_leave_loop
_ac_check_planet_impact:
        jsr planet_check_impact
        bcc _ac_check_cabin_temp
        jsr player_death_sequence
        jmp _ac_leave_loop
_ac_check_cabin_temp:
        jsr update_cabin_temperature
        bcc _ac_after_speed
        jsr player_death_sequence
        jmp _ac_leave_loop
_ac_after_speed:
        jsr cargo_scoop_update
        lda qq11
        cmp #VIEW_SPACE
        bne _ac_render_screen

        jsr cockpit_select_back_buffer

.if COBRA_DEBUG_NO_VIEW_CLEAR = 0
        lda #$00
        jsr clear_bitmap_viewport       ; partial clear so dashboard pixels survive
.endif
        jsr planet_prepare_star_occlusion
        jsr update_and_plot_stars       ; star field first
        jsr render_sun                  ; local star background, before planet
        jsr render_planet               ; system body background, before ships

        ; --- Per-ship render. Walk FRIN like tactics, MVEIT, and scanner.
        ;     render_one_ship reads the slot's pos block + orient + blueprint
        ;     via the LUTs in ships.asm, snapshots camera-frame coords for
        ;     radar, then draws either the blueprint or that slot's expanding
        ;     particle ring while the per-slot death timer is non-zero.
        ldx #0
_ac_render_ship_loop:
        lda FRIN,x
        beq _ac_render_ship_skip_celestial
        bmi _ac_render_ship_skip_celestial
        stx ac_xsav
        lda #COBRA_COLOR
        sta cb_color
        jsr render_one_ship
        ldx ac_xsav
        jsr draw_enemy_laser            ; red line ship->crosshair while fire-visible counter > 0
        ldx ac_xsav
_ac_render_ship_skip_celestial:
        inx
        cpx #SHIP_LUT_COUNT
        bcc _ac_render_ship_loop
_ac_render_ship_done:

        lda cb_current_view             ; crosshair only in front view; the
        bne _ac_skip_crosshair          ; rear/left/right views have no front-
        jsr draw_crosshair              ; mounted laser, so no aiming reticle.
_ac_skip_crosshair:
        jsr draw_lasers                 ; pulse-laser overlay (no-op unless flashing)
        bra _ac_render_chrome

_ac_render_docked:
        ; Docked: no flight bubble, no stars, no ships, no crosshair.
        ; Docked screens are static full-screen pages drawn on entry (or
        ; explicit key dispatch), so this path deliberately does not repaint
        ; cockpit chrome or flip the flight viewport buffers.
        jsr audio_update_frame
        jmp _ac_loop

_ac_render_screen:
        ; In-flight non-space pages (charts/data/market/status/inventory)
        ; use the same static full-screen drawing path as docked pages, while
        ; leaving qq12 clear so F1/F3/F5/F7 return to the live cockpit rather
        ; than launching a new bubble.
        jsr decay_enemy_laser_visibility ; age off-screen shot flashes in real time
        jsr engine_stop                 ; original has no continuous engine drone here
        jsr hyperspace_draw_countdown_if_active
        jsr audio_update_frame
        jsr wait_vblank                 ; match cockpit cadence even without 3D rendering
        jmp _ac_loop

_ac_render_chrome:
        jsr draw_cockpit_border         ; viewport clear erases the upper rim
        jsr hyperspace_draw_countdown_if_active
        jsr flight_message_render
        jsr redraw_sp_bar               ; live throttle gauge
        jsr redraw_rl_bar               ; live roll-rate centre gauge
        jsr redraw_dc_bar               ; live pitch-rate centre gauge
        jsr redraw_al_bar               ; live planet altitude gauge
        jsr redraw_missile_indicators   ; live missile count/armed/locked state
        jsr scanner_update              ; radar dots+sticks for both cobras (no-op when FRIN empty)
        jsr audio_update_frame          ; tick SID voices: counter, freq drift
        ; Engine drone: only run while in flight. engine_update is a one-shot
        ; that gates the noise voice on the first call; we don't want it
        ; firing while docked, otherwise the cockpit hum starts before the
        ; player has launched.
        bit qq12
        bmi _ac_render_no_engine
        jsr engine_update               ; drive engine drone from player_speed
_ac_render_no_engine:
        jsr wait_vblank
        jsr cockpit_flip_buffers
        jmp _ac_loop

_ac_done:
        lda #GAME_EXIT_BASIC
        sta game_exit_reason
_ac_leave_loop:
        jsr engine_stop                 ; silence the noise rumble on cockpit exit
        rts


;---------------------------------------------------------------------------------------
; handle_chart_joystick
; Move the galactic/local chart cursor from either joystick port. The joystick
; is active-low in ac_joy_state:
;   bit 0 up, bit 1 down, bit 2 left, bit 3 right, bit 4 fire.
;
; Fire selects the nearest cursor system by entering the system-data screen,
; the same visible action as pressing "6" after steering the crosshair.
;---------------------------------------------------------------------------------------
handle_chart_joystick:
        lda hyp_countdown
        bne _hcj_done                   ; original TT102 locks chart cursor during countdown

        ; Fire button edge: select once per press.
        lda ac_joy_state
        and #$10
        bne _hcj_fire_released
        lda chart_joy_fire_latch
        bne _hcj_after_fire
        lda #1
        sta chart_joy_fire_latch
        jsr galaxy_select_hyperspace_nearest_cursor
        lda #VIEW_DATA
        sta qq11
        jmp show_system_data_screen

_hcj_fire_released:
        lda #0
        sta chart_joy_fire_latch

_hcj_after_fire:
        ; No direction held? Prime the repeat counter so the next press moves
        ; immediately, then returns to the slower held-repeat cadence.
        lda ac_joy_state
        and #$0F
        cmp #$0F
        bne _hcj_direction_held
        lda chart_joy_cur_div
        sec
        sbc #1
        sta chart_joy_tick
        rts

_hcj_direction_held:
        inc chart_joy_tick
        lda chart_joy_tick
        cmp chart_joy_cur_div
        bcs _hcj_move
        rts

_hcj_move:
        lda #0
        sta chart_joy_tick
        sta ac_input_flags              ; bit 0 = cursor moved this frame

        lda ac_joy_state
        and #$04                        ; left
        bne _hcj_check_right
        jsr galaxy_cursor_left
        lda #1
        sta ac_input_flags

_hcj_check_right:
        lda ac_joy_state
        and #$08                        ; right
        bne _hcj_check_up
        jsr galaxy_cursor_right
        lda #1
        sta ac_input_flags

_hcj_check_up:
        lda ac_joy_state
        and #$01                        ; up
        bne _hcj_check_down
        jsr galaxy_cursor_up
        lda #1
        sta ac_input_flags

_hcj_check_down:
        lda ac_joy_state
        and #$02                        ; down
        bne _hcj_maybe_redraw
        jsr galaxy_cursor_down
        lda #1
        sta ac_input_flags

_hcj_maybe_redraw:
        lda ac_input_flags
        beq _hcj_done
        lda qq11
        cmp #VIEW_LOCAL_CHART
        beq _hcj_redraw_local
        jsr show_galactic_chart
        bra _hcj_done
_hcj_redraw_local:
        jsr show_local_chart
_hcj_done:
        rts


;---------------------------------------------------------------------------------------
; dispatch_buffered_key - upstream-shape key router (TT102 at
; elite-source.asm:30679). Reads at most one buffered key from the MEGA65
; ASCII queue at $D610, drains it, and dispatches.
;
; The held flight controls (A/Z throttle, ,/. roll, S/X pitch, SPACE fire)
; live on the matrix-scan path, not here -- they need every-frame integration
; which a buffered queue can't give us. Buffered drain is for discrete keys
; only: function-key view switches today, plus docked-screen keys (status,
; chart, market, equip, save) once those land.
;
; Cap: at most one buffered key per frame. If a held key keeps refilling
; the buffer, draining all of them in one frame would starve rendering and
; the input would feel locked. One per frame still feels instant at human
; typing rates.
;
; Inputs:  none (reads $D610 directly)
; Returns: nothing; key has been actioned or silently discarded
; Clobbers: A, X, Y (X/Y via switch_view on the F1/F3/F5/F7 paths). ac_key
;           holds the read code for any handler that needs it later.
;---------------------------------------------------------------------------------------
dispatch_buffered_key:
        lda #$FF
        sta $DC00                       ; release matrix rows before reading the MEGA65 key queue
        lda $D610
        beq _dbk_done                   ; queue empty -> nothing to do
        sta ac_key
        lda #0
        sta $D610
        lda ac_key

        ; Skip A/Z (already handled by matrix scan) -- discard.
        cmp #'A'
        beq _dbk_done
        cmp #'a'
        beq _dbk_done
        cmp #'Z'
        beq _dbk_done
        cmp #'z'
        beq _dbk_done
        ; Skip the PETSCII-shifted forms 64tass uses too
        cmp #$C1                        ; PETSCII 'A'
        beq _dbk_done
        cmp #$DA                        ; PETSCII 'Z'
        beq _dbk_done

        ; Drain SPACE without acting -- matrix scan owns it now (fire key).
        cmp #' '
        beq _dbk_done

        ; Drain roll keys without acting -- matrix scan owns held roll now.
        cmp #','
        beq _dbk_done
        cmp #'<'
        beq _dbk_done
        cmp #'.'
        beq _dbk_done
        cmp #'>'
        beq _dbk_done

        ; Function keys. F1's meaning depends on docked state: when docked,
        ; F1 launches; when flying, F1 is the front-view shortcut. F3/F5/F7
        ; only switch flight views (no docked equivalent yet).
        ;
        ; MEGA65 native mode reports function keys at \$F1/\$F3/\$F5/\$F7 in
        ; the \$D610 ASCII queue (confirmed against MEGA65 reference card).
        ; The C64 PETSCII codes \$85/\$86/\$87/\$88 are NOT used here -- a
        ; previous version of this dispatcher checked \$85 etc. and quietly
        ; never matched, which is why F1 view-switch only "appeared to work"
        ; (it never did).
        cmp #$F1                        ; F1
        beq _dbk_f1
        cmp #$F3                        ; F3 = rear
        beq _dbk_view_rear
        cmp #$F5                        ; F5 = left
        beq _dbk_view_left
        cmp #$F7                        ; F7 = right
        beq _dbk_view_right
        cmp #KEY_CURSOR_UP
        beq _dbk_chart_up
        cmp #KEY_CURSOR_UP_ALT
        beq _dbk_chart_up
        cmp #KEY_CURSOR_DOWN
        beq _dbk_chart_down
        cmp #KEY_CURSOR_LEFT
        beq _dbk_chart_left
        cmp #KEY_CURSOR_LEFT_ALT
        beq _dbk_chart_left
        cmp #KEY_CURSOR_RIGHT
        beq _dbk_chart_right
        cmp #'1'                        ; Buy cargo while docked
        beq _dbk_buy
        cmp #'2'                        ; Sell cargo while docked
        beq _dbk_sell
        cmp #'3'                        ; Equip ship while docked
        beq _dbk_equip
        cmp #'4'                        ; Galactic Chart
        beq _dbk_gal_chart
        cmp #'5'                        ; Short Range Chart
        beq _dbk_local_chart
        cmp #'6'                        ; System Data
        beq _dbk_data
        cmp #'7'                        ; Market Prices
        beq _dbk_market
        cmp #'8'                        ; Status mode
        beq _dbk_status
        cmp #'9'                        ; Inventory
        beq _dbk_inventory
        cmp #'@'                        ; Disk access while docked
        beq _dbk_file

        and #$5F                        ; case-fold for letters
        cmp #$53                        ; 'S'
        beq _dbk_done                   ; matrix scan owns held pitch now
        cmp #$58                        ; 'X'
        beq _dbk_done                   ; matrix scan owns held pitch now
        cmp #$44                        ; 'D' = chart distance to selected system
        beq _dbk_chart_distance
        cmp #$48                        ; 'H' = hyperspace to selected system
        beq _dbk_hyperspace
        cmp #$4A                        ; 'J' = in-system jump / torus drive
        beq _dbk_in_system_jump
        cmp #$54                        ; 'T' = target/arm missile
        beq _dbk_target_missile
        cmp #$4D                        ; 'M' = fire locked missile
        beq _dbk_fire_missile
        cmp #$55                        ; 'U' = unarm missile
        beq _dbk_unarm_missile
        cmp #$45                        ; 'E' = ECM
        beq _dbk_ecm
        cmp #$47                        ; 'G' = debug cash cheat on Inventory
        beq _dbk_cash_cheat
        cmp #$4F                        ; 'O' = recall chart cursor to current system
        beq _dbk_chart_origin
        ; unrecognised key -- discard, return
_dbk_done:
        rts

; F1: launch when docked, switch to front view when flying.
_dbk_f1:
        bit qq12
        bmi _dbk_f1_launch
        ; In flight: F1 = front view. Update the row-1 label first, then
        ; switch the active render-time PLUT view.
        jsr _dbk_prepare_space_view
        lda #0
        jsr set_view_label
        lda #0
        jmp switch_view                 ; tail call, switch_view rts -> caller
_dbk_f1_launch:
        ; Docked: F1 = launch. launch sets qq12=0, populates the bubble,
        ; writes the "Front View" label, and drops us into front view.
        jmp launch                      ; tail call

_dbk_status:
        lda #VIEW_STATUS
        sta qq11
        jmp show_status_screen          ; tail call

_dbk_gal_chart:
        lda #VIEW_GAL_CHART
        sta qq11
        lda #4
        sta chart_cursor_step_x
        lda #8
        sta chart_cursor_step_y
        lda #CHART_JOY_TICK_DIV
        sta chart_joy_cur_div
        jmp show_galactic_chart         ; tail call

_dbk_local_chart:
        lda #VIEW_LOCAL_CHART
        sta qq11
        lda #1
        sta chart_cursor_step_x
        lda #2
        sta chart_cursor_step_y
        lda #LOCAL_CHART_JOY_TICK_DIV
        sta chart_joy_cur_div
        jmp show_local_chart

_dbk_data:
        lda #VIEW_DATA
        sta qq11
        jmp show_system_data_screen

_dbk_market:
        lda #VIEW_MARKET
        sta qq11
        jmp show_market_screen

_dbk_inventory:
        lda #VIEW_INVENTORY
        sta qq11
        jmp show_inventory_screen

_dbk_file:
        bit qq12
        bpl _dbk_done
        lda ovlfile_loaded
        beq _dbk_done
        lda #VIEW_FILE
        sta qq11
        jmp show_file_screen

_dbk_cash_cheat:
        lda qq11
        cmp #VIEW_INVENTORY
        bne _dbk_done
        clc
        lda commander_cash_tenths
        adc #<1000                      ; +100.0 Cr, cash is stored in tenths
        sta commander_cash_tenths
        lda commander_cash_tenths+1
        adc #>1000
        sta commander_cash_tenths+1
        bcc _dcc_redraw
        lda #$ff                        ; saturate instead of wrapping the debug cheat
        sta commander_cash_tenths
        sta commander_cash_tenths+1
_dcc_redraw:
        jmp show_inventory_screen

_dbk_buy:
        bit qq12
        bpl _dbk_done
        lda #VIEW_BUY
        sta qq11
        jmp show_buy_screen

_dbk_sell:
        bit qq12
        bpl _dbk_done
        lda #VIEW_SELL
        sta qq11
        jmp show_sell_screen

_dbk_equip:
        bit qq12
        bpl _dbk_done
        lda #VIEW_EQUIP
        sta qq11
        jmp show_equip_screen

_dbk_chart_up:
        jsr _dbk_require_chart
        bcc _dbk_done
        jsr galaxy_cursor_up
        jmp _dbk_redraw_chart

_dbk_chart_down:
        jsr _dbk_require_chart
        bcc _dbk_done
        jsr galaxy_cursor_down
        jmp _dbk_redraw_chart

_dbk_chart_left:
        jsr _dbk_require_chart
        bcc _dbk_done
        jsr galaxy_cursor_left
        jmp _dbk_redraw_chart

_dbk_chart_right:
        jsr _dbk_require_chart
        bcc _dbk_done
        jsr galaxy_cursor_right
        jmp _dbk_redraw_chart

_dbk_chart_origin:
        jsr _dbk_require_chart
        bcc _dbk_done
        jsr galaxy_cursor_recall_current
        jmp _dbk_redraw_chart

_dbk_chart_distance:
        jsr _dbk_require_chart
        bcc _dbk_done
        jmp draw_chart_distance

_dbk_hyperspace:
        jmp hyperspace_jump

_dbk_in_system_jump:
        jmp in_system_jump

_dbk_target_missile:
        jmp player_missile_arm

_dbk_fire_missile:
        jmp player_missile_fire

_dbk_unarm_missile:
        jmp player_missile_unarm

_dbk_ecm:
        jmp player_ecm_activate

_dbk_require_chart:
        lda hyp_countdown
        bne _drc_no                     ; destination is locked once countdown starts
        lda qq11
        cmp #VIEW_GAL_CHART
        beq _drc_yes
        cmp #VIEW_LOCAL_CHART
        beq _drc_yes
_drc_no:
        clc
        rts
_drc_yes:
        sec
        rts

_dbk_redraw_chart:
        lda qq11
        cmp #VIEW_LOCAL_CHART
        beq _drc_local
        jmp show_galactic_chart
_drc_local:
        jmp show_local_chart

_dbk_view_right:
        bit qq12
        bmi _dbk_done
        jsr _dbk_prepare_space_view
        lda #1
        jsr set_view_label
        lda #1
        jmp switch_view
_dbk_view_rear:
        bit qq12
        bmi _dbk_done
        jsr _dbk_prepare_space_view
        lda #2
        jsr set_view_label
        lda #2
        jmp switch_view
_dbk_view_left:
        bit qq12
        bmi _dbk_done
        jsr _dbk_prepare_space_view
        lda #3
        jsr set_view_label
        lda #3
        jmp switch_view

_dbk_prepare_space_view:
        lda qq11
        cmp #VIEW_SPACE
        beq _dpsv_done
        lda #VIEW_SPACE
        sta qq11
        jsr setup_cockpit_chrome
_dpsv_done:
        rts


;---------------------------------------------------------------------------------------
; bay_init - upstream Elite's BAY (elite-source.asm:31579). Called when the
; player has just docked (or after death / save / sell-all error / first
; entry to the docked half). Sets the docked flag and selects Status Mode,
; which is the docked default. The caller draws show_status_screen explicitly
; so overlay RTS unwinds to the immediate caller instead of through BAY.
;
; Upstream "fakes a key press" of f8 (Status) by jumping into FRCE; we just
; set qq11 directly because our dispatcher (when it lands) will read qq11
; rather than re-injecting a key.
;
; main_entry calls bay_init + show_status_screen between the title and the
; main loop, so the commander lands on the Status Mode screen before launching.
;---------------------------------------------------------------------------------------
bay_init:
        jsr engine_stop
        lda #$FF
        sta qq12
        stz commander_condition
        lda #VIEW_STATUS
        sta qq11
        lda #0
        sta hyp_countdown
        sta missile_state
        sta ecm_timer
        sta $D610                       ; discard stale flight key repeats
        lda #MISSILE_NO_TARGET
        sta missile_target_slot

        rts


view_name_lo:        .byte <front_view_text, <right_view_text, <rear_view_text, <left_view_text
view_name_hi:        .byte >front_view_text, >right_view_text, >rear_view_text, >left_view_text


;---------------------------------------------------------------------------------------
; set_view_label - write the view name string for view A (0=front, 1=right,
; 2=rear, 3=left) into screen RAM at row 1 col 15.
; A is clobbered.
;---------------------------------------------------------------------------------------
set_view_label:
        tax
        lda view_name_lo,x
        sta str_ptr
        lda view_name_hi,x
        sta str_ptr+1
        lda #1
        sta str_row
        lda #15
        sta str_col
        lda #$0d                        ; light green
        sta str_color
        jmp draw_petscii_string    ; tail call


;---------------------------------------------------------------------------------------
; check_station_laser_hit - C=1 if the current front laser shot hits station.
;
; First-pass station HITCH: project the station centre in the active view and
; accept a broad body cone. While SSPR/station-safe is active, the station is
; close enough that a visible rear-view shot should wake security even if the
; centre point is a little away from the laser line; this keeps the playtest
; behaviour ("shoot the station, get Vipers") without needing exact blueprint
; hit polys yet.
;---------------------------------------------------------------------------------------
check_station_laser_hit:
        lda station_active
        beq _cslh_miss

        lda station_x_lo
        sta tgt_wx_lo
        lda station_x_hi
        sta tgt_wx_hi
        lda station_x_sgn
        sta tgt_wx_sgn
        lda station_y_lo
        sta tgt_wy_lo
        lda station_y_hi
        sta tgt_wy_hi
        lda station_y_sgn
        sta tgt_wy_sgn
        lda station_z_lo
        sta tgt_wz_lo
        lda station_z_hi
        sta tgt_wz_hi
        lda station_z_sgn
        sta tgt_wz_sgn

        jsr apply_view_to_tgt_position
        jsr compute_target_camera_position
        lda cobra_off_screen
        bne _cslh_miss

        lda station_safe_zone
        beq _cslh_check_radius
        lda target_cx_world_hi
        bne _cslh_miss
        lda target_cy_world_hi
        bne _cslh_miss
        sec
        rts

_cslh_check_radius:
        lda target_cx_world_hi
        bne _cslh_miss
        lda target_cy_world_hi
        bne _cslh_miss
        lda target_cx_world_lo
        cmp #STATION_LASER_HIT_RADIUS
        bcs _cslh_miss
        lda target_cy_world_lo
        cmp #STATION_LASER_HIT_RADIUS
        bcs _cslh_miss
        sec
        rts
_cslh_miss:
        clc
        rts


;---------------------------------------------------------------------------------------
; station_alert_on_player_fire - upstream-shaped station anger hook.
;
; Original Elite calls ANGRY when a laser hit involves the station or annoys
; the station; ANGRY sets bit 2 in the station NEWB flags, and TACTICS then
; starts spawning cops. Our station is a specialised celestial slot, so the
; equivalent state is station_hostile.
;---------------------------------------------------------------------------------------
station_alert_on_player_fire:
        lda station_active
        beq _sapf_done
        lda station_hostile
        bne _sapf_spawn

        lda #1
        sta station_hostile
_sapf_spawn:
        jsr station_spawn_security_now
_sapf_done:
        rts


;---------------------------------------------------------------------------------------
; legal_register_offence - minor visible offence.
;
; This keeps the first-pass station/innocent-trader consequence while making
; the hidden FIST-style byte the source of truth. Serious offences use the more
; specific helpers below.
;---------------------------------------------------------------------------------------
legal_register_offence:
        lda #LEGAL_RECORD_MINOR_OFFENCE
        jmp legal_raise_record_to_a


;---------------------------------------------------------------------------------------
; update_commander_condition - original STATUS condition derivation.
;
; The visible condition is not a legal/hostility latch. Original STATUS prints
; Docked when QQ12 is docked; otherwise Green when there are no non-asteroid
; ships in the bubble, Yellow when ships are present and ENERGY >= 128, and
; Red when ships are present and ENERGY < 128.
;---------------------------------------------------------------------------------------
update_commander_condition:
        bit qq12
        bpl _ucc_flight
        lda #COND_DOCKED
        sta commander_condition
        rts

_ucc_flight:
        lda #COND_GREEN
        sta commander_condition

        ldx #0
_ucc_loop:
        lda FRIN,x
        beq _ucc_next
        bmi _ucc_next                   ; planet/station celestial markers
        cpx #CELESTIAL_STATION_SLOT
        beq _ucc_next                   ; station is a normal slot, not a threat
        cmp #SHIP_TYPE_ASTEROID
        beq _ucc_next                   ; original STATUS skips asteroids

        lda player_energy
        bmi _ucc_yellow                 ; bit 7 set => ENERGY >= 128
        lda #COND_RED
        sta commander_condition
        rts

_ucc_yellow:
        lda #COND_YELLOW
        sta commander_condition
        rts

_ucc_next:
        inx
        cpx #SHIP_LUT_COUNT
        bcc _ucc_loop
        rts


;---------------------------------------------------------------------------------------
; legal_register_trade_illegal - mark the commander as at least Offender.
;
; Called by the trade overlay when the player sells contraband. This deliberately
; avoids changing the condition light while docked; the Status page legal line
; and later police spawning are the visible consequences.
;---------------------------------------------------------------------------------------
legal_register_trade_illegal:
        lda #LEGAL_RECORD_MINOR_OFFENCE
        jmp legal_raise_record_to_a


legal_register_police_kill:
        lda #LEGAL_RECORD_POLICE_KILL
        jmp legal_or_record_with_a


;---------------------------------------------------------------------------------------
; legal_apply_contraband_cargo - upstream BAD/FIST launch consequence.
;
; BAD = (slaves + narcotics) * 2 + firearms. Original launch ORs this into FIST,
; so we do the same, then derive the visible Clean/Offender/Fugitive state.
;---------------------------------------------------------------------------------------
legal_apply_contraband_cargo:
        jsr legal_compute_contraband_badness
        beq _lacc_done
        jsr legal_or_record_with_a
_lacc_done:
        rts


legal_compute_contraband_badness:
        lda commander_cargo+3           ; Slaves
        clc
        adc commander_cargo+6           ; Narcotics
        asl a
        adc commander_cargo+10          ; Firearms
        rts


;---------------------------------------------------------------------------------------
; legal_decay_on_arrival - SOLAR-style legal forgiveness.
;
; The original halves FIST on arrival in a new system. This lets an Offender
; become Clean again after travelling, and lets Fugitive fall back toward
; Offender over time.
;---------------------------------------------------------------------------------------
legal_decay_on_arrival:
        lsr commander_legal_record
        jmp legal_sync_visible_status


legal_raise_record_to_a:
        cmp commander_legal_record
        bcc _lrr_sync
        beq _lrr_sync
        sta commander_legal_record
_lrr_sync:
        jmp legal_sync_visible_status


legal_or_record_with_a:
        ora commander_legal_record
        sta commander_legal_record
        jmp legal_sync_visible_status


legal_sync_visible_status:
        lda commander_legal_record
        beq _lsvs_clean
        cmp #LEGAL_RECORD_FUGITIVE
        bcs _lsvs_fugitive
        lda #LEGAL_OFFENDER
        bra _lsvs_store
_lsvs_clean:
        lda #LEGAL_CLEAN
        bra _lsvs_store
_lsvs_fugitive:
        lda #LEGAL_FUGITIVE
_lsvs_store:
        sta commander_legal_status
        rts


;---------------------------------------------------------------------------------------
; register_ship_laser_offence - legal consequences for hitting protected ships.
;
; Original ANGRY/anger logic treats innocent traffic and police differently from
; pirates. Friendly traders carry NEWB bit 5 in this port; Vipers are currently
; police-only, so either case is an offence. An innocent hit also annoys the
; station, which starts the cop launcher.
;---------------------------------------------------------------------------------------
register_ship_laser_offence:
        stx rsl_slot
        lda ship_pos_lo,x
        sta cur_pos_ptr
        lda ship_pos_hi,x
        sta cur_pos_ptr+1

        ldy #INWK_NEWB
        lda (cur_pos_ptr),y
        and #%00100000                  ; innocent bystander/trader
        beq _rsl_check_police

        jsr legal_register_offence
        jsr station_alert_on_player_fire
        ldx rsl_slot
        rts

_rsl_check_police:
        lda FRIN,x
        cmp #SHIP_TYPE_VIPER
        bne _rsl_done
        jsr legal_register_offence
_rsl_done:
        ldx rsl_slot
        rts


;---------------------------------------------------------------------------------------
; combat_register_kill - count confirmed ship kills toward combat rating.
;
; Original Elite tracks a commander kill counter and derives the visible rank
; from thresholds. Count actual ship kills and leave cargo/alloy/junk/celestial
; objects out. Bounty-bearing ships also pay their blueprint bounty into cash.
; Special Thargoid/asteroid handling is still a separate TODO.
;---------------------------------------------------------------------------------------
combat_register_kill:
        stx crk_slot
        lda FRIN,x
        cmp #SHIP_TYPE_COBRA
        bcc _crk_done
        cmp #SHIP_TYPE_COUGAR+1
        bcs _crk_done
        cmp #SHIP_TYPE_ROCK_HERMIT
        beq _crk_done
        bra _crk_count

_crk_done:
        ldx crk_slot
        rts

_crk_count:
        jsr combat_award_bounty
        ldx crk_slot
        jsr combat_register_kill_legal
        ldx crk_slot
        inc commander_kill_count
        bne _crk_update_rating
        inc commander_kill_count+1

_crk_update_rating:
        lda commander_kill_count+1
        cmp #>6400
        bcc _crk_deadly
        bne _crk_set_elite
        lda commander_kill_count
        cmp #<6400
        bcc _crk_deadly
_crk_set_elite:
        lda #RATING_ELITE
        bra _crk_store

_crk_deadly:
        lda commander_kill_count+1
        cmp #>2560
        bcc _crk_dangerous
        bne _crk_set_deadly
        lda commander_kill_count
        cmp #<2560
        bcc _crk_dangerous
_crk_set_deadly:
        lda #RATING_DEADLY
        bra _crk_store

_crk_dangerous:
        lda commander_kill_count+1
        cmp #>512
        bcc _crk_competent
        bne _crk_set_dangerous
        lda commander_kill_count
        cmp #<512
        bcc _crk_competent
_crk_set_dangerous:
        lda #RATING_DANGEROUS
        bra _crk_store

_crk_competent:
        lda commander_kill_count+1
        bne _crk_set_competent
        lda commander_kill_count
        cmp #128
        bcc _crk_above_average
_crk_set_competent:
        lda #RATING_COMPETENT
        bra _crk_store

_crk_above_average:
        lda commander_kill_count
        cmp #64
        bcc _crk_average
        lda #RATING_ABOVE_AVERAGE
        bra _crk_store

_crk_average:
        lda commander_kill_count
        cmp #32
        bcc _crk_poor
        lda #RATING_AVERAGE
        bra _crk_store

_crk_poor:
        lda commander_kill_count
        cmp #16
        bcc _crk_mostly
        lda #RATING_POOR
        bra _crk_store

_crk_mostly:
        lda commander_kill_count
        cmp #8
        bcc _crk_harmless
        lda #RATING_MOSTLY_HARMLESS
        bra _crk_store

_crk_harmless:
        lda #RATING_HARMLESS

_crk_store:
        sta commander_rating
        ldx crk_slot
        rts


combat_register_kill_legal:
        lda FRIN,x
        cmp #SHIP_TYPE_VIPER
        bne _crkl_check_innocent
        jmp legal_register_police_kill

_crkl_check_innocent:
        lda ship_pos_lo,x
        sta cur_pos_ptr
        lda ship_pos_hi,x
        sta cur_pos_ptr+1
        ldy #INWK_NEWB
        lda (cur_pos_ptr),y
        and #ENCOUNTER_FRIENDLY_NEWB
        beq _crkl_done
        lda #LEGAL_RECORD_MINOR_OFFENCE
        jmp legal_raise_record_to_a
_crkl_done:
        rts


;---------------------------------------------------------------------------------------
; combat_award_bounty - add blueprint bounty (bytes $0a/$0b) to commander cash.
;
; Original Elite pays bounty from the killed ship's blueprint in Cr * 10.
; Zero low byte means no bounty/message; we skip the on-screen cash message for
; now, but keep the cash economy behaviour.
;---------------------------------------------------------------------------------------
combat_award_bounty:
        jsr load_slot_blueprint_to_cache
        lda blueprint_cache+$0a
        beq _cab_done
        clc
        adc commander_cash_tenths
        sta commander_cash_tenths
        lda blueprint_cache+$0b
        adc commander_cash_tenths+1
        sta commander_cash_tenths+1
_cab_done:
        rts


;---------------------------------------------------------------------------------------
; Player missile / ECM controls.
;
; Original Elite tracks an armed/locked missile state separately from the live
; missile ship entry. This port keeps the same control shape: T arms, crosshair
; contact locks, M launches a SHIP_TYPE_MISSILE at the locked slot, U disarms,
; and E runs ECM against all active missiles.
;---------------------------------------------------------------------------------------
player_missile_arm:
        bit qq12
        bmi _pma_done
        lda qq11
        cmp #VIEW_SPACE
        bne _pma_done
        lda commander_missiles
        beq _pma_done
        lda missile_state
        cmp #MISSILE_STATE_LOCKED
        beq _pma_done
        lda #MISSILE_STATE_ARMED
        sta missile_state
        lda #MISSILE_NO_TARGET
        sta missile_target_slot
        lda #5
        jsr audio_play
_pma_done:
        rts


player_missile_unarm:
        lda missile_state
        beq _pmu_done
        jsr player_missile_reset
        lda #5
        jmp audio_play
_pmu_done:
        rts


player_missile_reset:
        lda #0
        sta missile_state
        lda #MISSILE_NO_TARGET
        sta missile_target_slot
        rts


player_missile_lock_update:
        bit qq12
        bmi _pmlu_done
        lda qq11
        cmp #VIEW_SPACE
        bne _pmlu_done
        lda commander_missiles
        bne _pmlu_have_missiles
        jsr player_missile_reset
        rts
_pmlu_have_missiles:
        lda missile_state
        cmp #MISSILE_STATE_ARMED
        beq _pmlu_try_lock
        cmp #MISSILE_STATE_LOCKED
        beq _pmlu_verify_lock
_pmlu_done:
        rts

_pmlu_try_lock:
        jsr select_laser_target
        bcc _pmlu_done
        stx missile_target_slot
        lda #MISSILE_STATE_LOCKED
        sta missile_state
        lda #5
        jmp audio_play

_pmlu_verify_lock:
        ldx missile_target_slot
        cpx #DYNAMIC_SHIP_SLOT_COUNT
        bcs _pmlu_lost_lock
        lda FRIN,x
        beq _pmlu_lost_lock
        lda ship_death_timer,x
        beq _pmlu_done
_pmlu_lost_lock:
        lda #MISSILE_STATE_ARMED
        sta missile_state
        lda #MISSILE_NO_TARGET
        sta missile_target_slot
        rts


player_missile_fire:
        bit qq12
        bmi _pmf_done
        lda qq11
        cmp #VIEW_SPACE
        bne _pmf_done
        lda missile_state
        cmp #MISSILE_STATE_LOCKED
        bne _pmf_done
        lda commander_missiles
        beq _pmf_clear
        ldx missile_target_slot
        cpx #DYNAMIC_SHIP_SLOT_COUNT
        bcs _pmf_clear
        lda FRIN,x
        beq _pmf_clear
        lda ship_death_timer,x
        bne _pmf_clear

        jsr find_free_ship_slot
        bcs _pmf_have_slot
        jsr flight_message_show_jammed
        rts

_pmf_have_slot:
        stx missile_slot
        lda #SHIP_TYPE_MISSILE
        jsr spawn_ship

        ldx missile_slot
        lda ship_pos_lo,x
        sta cur_pos_ptr
        lda ship_pos_hi,x
        sta cur_pos_ptr+1
        ldy #INWK_X_LO
        lda #0
        sta (cur_pos_ptr),y
        iny
        sta (cur_pos_ptr),y
        iny
        sta (cur_pos_ptr),y
        iny
        lda #MISSILE_LAUNCH_Y
        sta (cur_pos_ptr),y
        iny
        lda #0
        sta (cur_pos_ptr),y
        iny
        lda #$80
        sta (cur_pos_ptr),y
        iny
        lda #MISSILE_LAUNCH_Z
        sta (cur_pos_ptr),y
        iny
        lda #0
        sta (cur_pos_ptr),y
        iny
        sta (cur_pos_ptr),y

        ldy #INWK_AI
        lda missile_target_slot
        asl a
        ora #$80
        sta (cur_pos_ptr),y
        ldy #INWK_EXPL
        lda #0
        sta (cur_pos_ptr),y

        lda ship_speed_lo,x
        sta cur_self_ptr
        lda ship_speed_hi,x
        sta cur_self_ptr+1
        ldy #0
        lda #0
        sta (cur_self_ptr),y
        iny
        sta (cur_self_ptr),y

        lda ship_orient_lo,x
        sta cur_orient_ptr
        lda ship_orient_hi,x
        sta cur_orient_ptr+1
        lda #0
        jsr set_orientation_from_yaw

        ldx missile_target_slot
        jsr register_ship_laser_offence
        ldx missile_target_slot
        jsr mark_ship_hostile

        dec commander_missiles
        jsr player_missile_reset
        lda #4
        jmp audio_play
_pmf_clear:
        jmp player_missile_reset
_pmf_done:
        rts


player_ecm_activate:
        bit qq12
        bmi _pea_done
        lda commander_equipment_flags
        and #EQUIP_ECM
        beq _pea_done
        lda ecm_timer
        bne _pea_done
        lda #ECM_TIMER_FRAMES
        sta ecm_timer
        jsr flight_message_show_ecm
        jmp ecm_destroy_missiles
_pea_done:
        rts


ecm_tick:
        bit qq12
        bmi _et_done
        lda ecm_timer
        beq _et_done
        dec ecm_timer
        lda mcnt
        and #$03
        bne _et_clear
        jsr player_drain_energy_one
        jsr player_sync_energy_banks
_et_clear:
        jmp ecm_destroy_missiles
_et_done:
        rts


ecm_destroy_missiles:
        lda #0
        sta missile_any_destroyed
        ldx #0
_edm_loop:
        lda FRIN,x
        cmp #SHIP_TYPE_MISSILE
        bne _edm_next
        lda ship_death_timer,x
        bne _edm_next
        lda #DEATH_FLASH_FRAMES
        sta ship_death_timer,x
        inc missile_any_destroyed
_edm_next:
        inx
        cpx #DYNAMIC_SHIP_SLOT_COUNT
        bcc _edm_loop
        lda missile_any_destroyed
        beq _edm_done
        lda #4                          ; missile launch / hyperspace whoosh row
        jsr audio_stop_sfx
        lda #2
        jmp audio_play
_edm_done:
        rts


;---------------------------------------------------------------------------------------
; missile_tactics_update - per-frame AI for SHIP_TYPE_MISSILE.
;
; Player missiles store target slot in INWK+32 bits 1..5 with bit 7 set. Enemy
; missiles store bit 6 in INWK+32, matching upstream SFRMIS; that means "the
; player is the target". Missiles move by pulling each camera-frame axis toward
; their target before the shared MVEIT pass rotates/translates them with the
; rest of the bubble.
;---------------------------------------------------------------------------------------
missile_tactics_update:
        ldx ac_xsav
        lda ship_death_timer,x
        beq _mtu_live
        rts

_mtu_live:
        lda ecm_timer
        beq _mtu_no_ecm
        jmp missile_destroy_self

_mtu_no_ecm:
        ldy #INWK_AI
        lda (cur_pos_ptr),y
        sta missile_ai
        and #%01000000
        bne enemy_missile_update

        lda missile_ai
        and #$3e
        lsr a
        sta missile_tmp_target
        tax
        cpx #DYNAMIC_SHIP_SLOT_COUNT
        bcs missile_destroy_self
        lda FRIN,x
        beq missile_destroy_self
        lda ship_death_timer,x
        bne missile_destroy_self

        lda ship_pos_lo,x
        sta pos_a_ptr
        lda ship_pos_hi,x
        sta pos_a_ptr+1
        jsr missile_close_to_target
        bcc _mtu_player_steer

        ldx missile_tmp_target
        jsr combat_register_kill
        ldx missile_tmp_target
        lda #DEATH_FLASH_FRAMES
        sta ship_death_timer,x
        lda #2
        jsr audio_play
        jmp missile_destroy_self

_mtu_player_steer:
        jmp missile_steer_to_target


enemy_missile_update:
        jsr enemy_missile_close_to_player
        bcc _emu_steer

        ldy #INWK_Z_SGN
        lda (cur_pos_ptr),y
        and #$80
        sta enemy_laser_rear_hit
        jsr player_apply_missile_hit
        lda #2
        jsr audio_play
        jmp missile_destroy_self

_emu_steer:
        jmp enemy_missile_steer_to_player


missile_destroy_self:
        lda #4                          ; silence missile launch whoosh on detonation
        jsr audio_stop_sfx
        ldx ac_xsav
        lda ship_death_timer,x
        bne _mds_done
        lda #DEATH_FLASH_FRAMES
        sta ship_death_timer,x
_mds_done:
        rts


missile_close_to_target:
        ldy #INWK_X_LO
        jsr missile_axis_diff_hi
        bne _mct_far
        ldy #INWK_Y_LO
        jsr missile_axis_diff_hi
        bne _mct_far
        ldy #INWK_Z_LO
        jsr missile_axis_diff_hi
        bne _mct_far
        sec
        rts
_mct_far:
        clc
        rts


enemy_missile_close_to_player:
        ldy #INWK_X_HI
        lda (cur_pos_ptr),y
        ldy #INWK_Y_HI
        ora (cur_pos_ptr),y
        ldy #INWK_Z_HI
        ora (cur_pos_ptr),y
        bne _emctp_far
        sec
        rts
_emctp_far:
        clc
        rts


missile_steer_to_target:
        ldy #INWK_X_LO
        jsr missile_steer_axis
        ldy #INWK_Y_LO
        jsr missile_steer_axis
        ldy #INWK_Z_LO
        jmp missile_steer_axis


missile_axis_diff_hi:
        sty missile_axis_y
        lda (cur_pos_ptr),y
        sta missile_axis_lo
        iny
        lda (cur_pos_ptr),y
        sta missile_axis_hi
        iny
        lda (cur_pos_ptr),y
        sta missile_axis_sgn

        ldy missile_axis_y
        lda (pos_a_ptr),y
        sta missile_target_lo
        iny
        lda (pos_a_ptr),y
        sta missile_target_hi
        iny
        lda (pos_a_ptr),y
        sta missile_target_sgn

        lda missile_axis_sgn
        eor missile_target_sgn
        and #$80
        beq _madh_same

        clc
        lda missile_axis_lo
        adc missile_target_lo
        lda missile_axis_hi
        adc missile_target_hi
        rts

_madh_same:
        lda missile_axis_hi
        cmp missile_target_hi
        bcc _madh_target_bigger
        bne _madh_axis_bigger
        lda missile_axis_lo
        cmp missile_target_lo
        bcc _madh_target_bigger
_madh_axis_bigger:
        sec
        lda missile_axis_hi
        sbc missile_target_hi
        rts
_madh_target_bigger:
        sec
        lda missile_target_hi
        sbc missile_axis_hi
        rts


missile_steer_axis:
        sty missile_axis_y
        lda (cur_pos_ptr),y
        sta ca_base_lo
        sta missile_axis_lo
        iny
        lda (cur_pos_ptr),y
        sta ca_base_hi
        sta missile_axis_hi
        iny
        lda (cur_pos_ptr),y
        sta ca_base_sgn
        sta missile_axis_sgn

        ldy missile_axis_y
        lda (pos_a_ptr),y
        sta missile_target_lo
        iny
        lda (pos_a_ptr),y
        sta missile_target_hi
        iny
        lda (pos_a_ptr),y
        sta missile_target_sgn

        lda missile_axis_sgn
        eor missile_target_sgn
        and #$80
        bne _msa_use_target_sign

        lda missile_target_hi
        cmp missile_axis_hi
        bcc _msa_use_opposite_sign
        bne _msa_use_target_sign
        lda missile_target_lo
        cmp missile_axis_lo
        bcc _msa_use_opposite_sign
_msa_use_target_sign:
        lda missile_target_sgn
        bra _msa_store_delta_sign
_msa_use_opposite_sign:
        lda missile_target_sgn
        eor #$80
_msa_store_delta_sign:
        sta ca_delta_sgn
        lda #MISSILE_HOMING_STEP
        sta ca_delta_mag
        jsr camera_axis_add

        ldy missile_axis_y
        lda ca_out_lo
        sta (cur_pos_ptr),y
        iny
        lda ca_out_hi
        sta (cur_pos_ptr),y
        iny
        lda ca_out_sgn
        sta (cur_pos_ptr),y
        rts


enemy_missile_steer_to_player:
        ldy #INWK_X_LO
        jsr enemy_missile_steer_axis
        ldy #INWK_Y_LO
        jsr enemy_missile_steer_axis
        ldy #INWK_Z_LO
        jmp enemy_missile_steer_axis


enemy_missile_steer_axis:
        sty missile_axis_y
        lda (cur_pos_ptr),y
        sta ca_base_lo
        iny
        lda (cur_pos_ptr),y
        sta ca_base_hi
        iny
        lda (cur_pos_ptr),y
        sta ca_base_sgn

        lda ca_base_lo
        ora ca_base_hi
        beq _emsa_done

        lda ca_base_sgn
        eor #$80
        sta ca_delta_sgn
        lda #MISSILE_HOMING_STEP
        sta ca_delta_mag
        jsr camera_axis_add

        ldy missile_axis_y
        lda ca_out_lo
        sta (cur_pos_ptr),y
        iny
        lda ca_out_hi
        sta (cur_pos_ptr),y
        iny
        lda ca_out_sgn
        sta (cur_pos_ptr),y
_emsa_done:
        rts


flight_message_show_jammed:
        lda #<missile_jammed_text
        sta flight_message_ptr
        lda #>missile_jammed_text
        sta flight_message_ptr+1
        bra flight_message_warn

flight_message_show_ecm:
        lda #<ecm_system_text
        sta flight_message_ptr
        lda #>ecm_system_text
        sta flight_message_ptr+1
        bra flight_message_warn

flight_message_show_incoming_missile:
        lda #<incoming_missile_text
        sta flight_message_ptr
        lda #>incoming_missile_text
        sta flight_message_ptr+1

flight_message_warn:
        lda #FLIGHT_MESSAGE_FRAMES
        sta flight_message_timer
        lda #5
        jmp audio_play

flight_message_show_scoops:
        lda #<fuel_scoops_on_text
        sta flight_message_ptr
        lda #>fuel_scoops_on_text
        sta flight_message_ptr+1
        lda #FLIGHT_MESSAGE_FRAMES
        sta flight_message_timer
        rts

flight_message_show_cargo_scooped:
        lda #<cargo_scooped_text
        sta flight_message_ptr
        lda #>cargo_scooped_text
        sta flight_message_ptr+1
        bra flight_message_show_cargo

flight_message_show_cargo_full:
        lda flight_message_timer
        bne flight_message_cargo_full_done
        lda #<cargo_bay_full_text
        sta flight_message_ptr
        lda #>cargo_bay_full_text
        sta flight_message_ptr+1

flight_message_show_cargo:
        lda #FLIGHT_MESSAGE_FRAMES
        sta flight_message_timer
        lda #5
        jmp audio_play
flight_message_cargo_full_done:
        rts


;---------------------------------------------------------------------------------------
; station_update_security - hostile-station cop launcher.
;
; Upstream TACTICS checks a hostile station and occasionally spawns Vipers
; (COPS), capped by the local-bubble count. We simulate the station's tactics
; cadence with an mcnt/8 gate, then use the original cmp #240 random test
; (16/256 = 6.25%) before launching a Viper.
;---------------------------------------------------------------------------------------
station_update_security:
        lda station_hostile
        beq station_security_done
        lda station_active
        beq station_security_done
        lda mcnt
        and #$07
        bne station_security_done
        jsr encounter_random
        cmp #240
        bcc station_security_done

station_spawn_security_now:
        jsr encounter_count_slots
        lda encounter_police_count
        cmp #ENCOUNTER_MAX_POLICE
        bcs station_security_done
        jsr find_free_ship_slot
        bcc station_security_done
        stx ac_xsav

        lda #SHIP_TYPE_VIPER
        jsr spawn_ship

        ldx ac_xsav
        lda #STATION_SECURITY_MOUTH_OFFSET
        jsr station_place_ship_along_nose

        ; Mark the spawned ship hostile/aggressive for future tactics ports,
        ; and give it enough speed that the existing chase AI feels active.
        ldx ac_xsav
        lda ship_pos_lo,x
        sta cur_pos_ptr
        lda ship_pos_hi,x
        sta cur_pos_ptr+1
        ldy #INWK_SPEED
        lda #SECURITY_SHIP_SPEED
        sta (cur_pos_ptr),y
        ldy #INWK_AI
        lda #%11110001
        sta (cur_pos_ptr),y
        ldy #INWK_NEWB
        lda #(ENCOUNTER_HOSTILE_NEWB | ENCOUNTER_POLICE_NEWB)
        sta (cur_pos_ptr),y

station_security_done:
        rts


;---------------------------------------------------------------------------------------
; station_update_docking_traffic - finish non-player docking when it reaches the bay.
;
; NEWB bit 4 marks a trader that is already flying toward the station mouth.
; Do not use a countdown: compare the ship's live position with the live
; station-mouth position and remove it only when the two meet. Launching ships
; are not marked docking, so they keep flying until the normal FAROF lifecycle
; removes them.
;---------------------------------------------------------------------------------------
station_update_docking_traffic:
        lda station_active
        beq _sudt_done

        ldx #0
_sudt_loop:
        lda FRIN,x
        beq _sudt_next
        bmi _sudt_next
        stx ac_xsav
        lda ship_pos_lo,x
        sta cur_pos_ptr
        lda ship_pos_hi,x
        sta cur_pos_ptr+1
        ldy #INWK_NEWB
        lda (cur_pos_ptr),y
        and #ENCOUNTER_DOCKING_NEWB
        beq _sudt_restore_next

        jsr station_docking_ship_at_mouth
        bcc _sudt_restore_next
        ldx ac_xsav
        jsr despawn_ship

_sudt_restore_next:
        ldx ac_xsav
_sudt_next:
        inx
        cpx #DYNAMIC_SHIP_SLOT_COUNT
        bcc _sudt_loop
_sudt_done:
        rts


;---------------------------------------------------------------------------------------
; maybe_spawn_encounter - original TT100-shaped ambient ship spawner.
;
; Upstream only considers new traffic when the main-loop counter wraps, then
; tries benign traffic/junk, police, and extra vessels weighted by government.
; This first playable slice keeps the same cadence and danger weighting with
; the original SHIPS.bin roster now loaded:
;   * trader and junk traffic: AI disabled, default NEWB role bits applied
;   * pirate pack and hunter traffic: AI enabled + NEWB hostile bit set
;   * wanted commanders can also attract Vipers
;   * rare normal-space Thargoid encounters can appear
;
; Station security Vipers are still handled by station_update_security above.
;---------------------------------------------------------------------------------------
maybe_spawn_encounter:
        lda mcnt
        bne _mse_done                   ; only once per 256 flight frames

        lda station_safe_zone
        beq _mse_open_space
        jsr encounter_try_station_trader
        bra _mse_done

_mse_open_space:
        jsr encounter_try_benign
        bcs _mse_done

        jsr encounter_try_police
        bcs _mse_done

        lda encounter_delay
        beq _mse_can_try_extra
        dec encounter_delay
        rts

_mse_can_try_extra:
        jsr encounter_try_extra_vessels
_mse_done:
        rts


;---------------------------------------------------------------------------------------
; encounter_try_station_trader - TT100 trader branch that can still run in S space.
;
; Upstream checks the benign/trader gate before the station-safe skip that
; suppresses junk and pirate/cop ambient traffic. Keep that station-safe
; trader shape, but give it a separate cutoff so orbit can be made visibly
; busier without also making pirate space busier.
;
; Returns: C set if a ship spawned, C clear otherwise.
;---------------------------------------------------------------------------------------
encounter_try_station_trader:
        lda station_active
        beq _etst_no_spawn
        lda station_hostile
        bne _etst_no_spawn

        jsr encounter_random
        cmp #STATION_TRAFFIC_CUTOFF
        bcs _etst_no_spawn

        jsr encounter_count_slots
        lda encounter_active_count
        cmp #STATION_TRAFFIC_MAX_ACTIVE
        bcs _etst_no_spawn

        jsr encounter_choose_trader_type
        sta encounter_type
        jsr find_free_ship_slot
        bcc _etst_no_spawn
        stx encounter_slot

        ldx encounter_slot
        lda encounter_type
        jsr spawn_ship
        ldx encounter_slot
        jsr mark_ship_friendly
        jsr encounter_random
        bmi _etst_docking

        ; Launching trader: starts at the bay mouth and flies along the
        ; station nose, then leaves through the normal FAROF path.
        ldx encounter_slot
        lda #STATION_SECURITY_MOUTH_OFFSET
        jsr station_place_ship_along_nose
        ldx encounter_slot
        jsr station_configure_launch_motion
        bra _etst_spawned

_etst_docking:
        ; Docking trader: starts just outside the mouth, points back at the
        ; station, and station_update_docking_traffic removes it only when it
        ; reaches the live mouth position.
        ldx encounter_slot
        lda #STATION_TRAFFIC_APPROACH_OFFSET
        jsr station_place_ship_along_nose
        ldx encounter_slot
        jsr station_flip_ship_for_docking
        ldx encounter_slot
        jsr mark_ship_docking

_etst_spawned:
        lda #1
        sta encounter_delay
        sec
        rts

_etst_no_spawn:
        clc
        rts


;---------------------------------------------------------------------------------------
; encounter_try_benign - TT100-style 13% trader/junk gate.
;
; The original uses this branch for either a trader or, if the 50% trader test
; fails, cargo/boulder/asteroid junk with a very small rock-hermit chance. Keep
; the same broad odds and the original three-junk cap.
;
; Returns: C set if a ship spawned, C clear otherwise.
;---------------------------------------------------------------------------------------
encounter_try_benign:
        jsr encounter_random
        cmp #ENCOUNTER_BENIGN_CUTOFF
        bcs _etb_no_spawn

        jsr encounter_count_slots
        lda encounter_active_count
        cmp #ENCOUNTER_MAX_DYNAMIC_ACTIVE
        bcs _etb_no_spawn
        lda encounter_junk_count
        cmp #ENCOUNTER_MAX_JUNK
        bcs _etb_no_spawn

        jsr encounter_random
        bmi _etb_trader

        jsr encounter_choose_junk_type
        jsr encounter_spawn_passive_type
        bcc _etb_no_spawn

        lda #1
        sta encounter_delay
        sec
        rts

_etb_trader:
        jsr encounter_choose_trader_type
        jsr encounter_spawn_friendly_type
        bcc _etb_no_spawn

        lda #1
        sta encounter_delay
        sec
        rts

_etb_no_spawn:
        clc
        rts


;---------------------------------------------------------------------------------------
; encounter_try_police - wanted commanders attract Vipers.
;
; The cutoff now follows upstream MTT1 more closely: use the hidden FIST-style
; badness byte directly as the random threshold. If cops are already present,
; fold in BAD*2 from live contraband, matching the original "they scanned us"
; shape.
;
; Returns: C set if a Viper spawned, C clear otherwise.
;---------------------------------------------------------------------------------------
encounter_try_police:
        jsr encounter_count_slots
        lda encounter_active_count
        cmp #ENCOUNTER_MAX_DYNAMIC_ACTIVE
        bcs _etp_no_spawn
        lda encounter_hostile_count
        cmp #ENCOUNTER_MAX_HOSTILES
        bcs _etp_no_spawn

        ; Original MTT1 has a very rare alien/Cougar branch before the normal
        ; police badness test. We do the Thargoid half here; Cougar remains a
        ; mission/special-case TODO.
        jsr encounter_random
        cmp #ENCOUNTER_THARGOID_ROLL
        bne _etp_check_police
        jsr encounter_try_thargoid
        bcs _etp_spawned

_etp_check_police:
        lda encounter_police_count
        cmp #ENCOUNTER_MAX_POLICE
        bcs _etp_no_spawn

        jsr encounter_compute_police_badness
        beq _etp_no_spawn
        sta encounter_badness
        jsr encounter_random
        cmp encounter_badness
        bcs _etp_no_spawn

        lda #SHIP_TYPE_VIPER
        jsr encounter_spawn_hostile_type
        bcc _etp_no_spawn
        ldx encounter_slot
        jsr mark_ship_police

        lda #1
        sta encounter_delay
_etp_spawned:
        sec
        rts

_etp_no_spawn:
        clc
        rts


encounter_compute_police_badness:
        lda commander_legal_record
        sta encounter_badness
        lda encounter_police_count
        beq _ecpb_return
        jsr legal_compute_contraband_badness
        asl a                           ; cops nearby scan the hold: BAD * 2
        bcc _ecpb_no_sat
        lda #$ff
_ecpb_no_sat:
        ora encounter_badness
        sta encounter_badness
_ecpb_return:
        lda encounter_badness
        rts


;---------------------------------------------------------------------------------------
; encounter_try_extra_vessels - hostile random ships. Mirrors the original
; "extra vessels" shape: a delay byte, a 35% roll, and a government gate where
; anarchy/feudal systems let many more hostiles through. Lone hunters use the
; bounty-hunter set; pirate packs use the original
; contiguous Sidewinder..Cobra Mk III pirate pack range.
;
; Returns: C set if at least one ship spawned, C clear otherwise.
;---------------------------------------------------------------------------------------
encounter_try_extra_vessels:
        ; Dangerous systems spawn pirates more often. This mirrors the
        ; original shape: first a 35% "extra vessels" chance, then a
        ; government gate where low government numbers let more ships through.
        jsr encounter_random
        sta encounter_roll
        cmp #ENCOUNTER_HOSTILE_CUTOFF
        bcs _ete_no_spawn

        lda current_government
        beq _ete_allowed
        lda encounter_roll
        and #7
        cmp current_government
        bcc _ete_no_spawn

_ete_allowed:
        jsr encounter_count_slots
        lda encounter_active_count
        cmp #ENCOUNTER_MAX_DYNAMIC_ACTIVE
        bcs _ete_no_spawn
        lda encounter_hostile_count
        cmp #ENCOUNTER_MAX_HOSTILES
        bcs _ete_no_spawn

        jsr encounter_random
        cmp #ENCOUNTER_LONE_HOSTILE_CUTOFF
        bcs _ete_pirate_pack

        jsr encounter_choose_hunter_type
        jsr encounter_spawn_hostile_type
        bcc _ete_no_spawn

        lda #1
        sta encounter_delay
        sec
        rts

_ete_pirate_pack:
        jsr encounter_random
        and #3
        clc
        adc #1
        sta encounter_pack_count

        sec
        lda #ENCOUNTER_MAX_DYNAMIC_ACTIVE
        sbc encounter_active_count
        sta encounter_headroom
        lda encounter_pack_count
        cmp encounter_headroom
        bcc _ete_cap_hostiles
        lda encounter_headroom
        sta encounter_pack_count

_ete_cap_hostiles:
        sec
        lda #ENCOUNTER_MAX_HOSTILES
        sbc encounter_hostile_count
        sta encounter_headroom
        lda encounter_pack_count
        cmp encounter_headroom
        bcc _ete_cap_pirates
        lda encounter_headroom
        sta encounter_pack_count

_ete_cap_pirates:
        sec
        lda #ENCOUNTER_MAX_PIRATES
        sbc encounter_pirate_count
        sta encounter_headroom
        lda encounter_pack_count
        cmp encounter_headroom
        bcc _ete_pack_count_ready
        lda encounter_headroom
        sta encounter_pack_count

_ete_pack_count_ready:
        lda encounter_pack_count
        beq _ete_no_spawn
        lda #0
        sta encounter_spawn_count

_ete_pack_loop:
        jsr encounter_choose_pirate_type
        jsr encounter_spawn_hostile_type
        bcc _ete_pack_done

        ldx encounter_slot
        jsr mark_ship_pirate
        inc encounter_spawn_count
        dec encounter_pack_count
        bne _ete_pack_loop

_ete_pack_done:
        lda encounter_spawn_count
        beq _ete_no_spawn

        lda encounter_spawn_count
        sta encounter_delay
        sec
        rts

_ete_no_spawn:
        clc
        rts


encounter_choose_trader_type:
        jsr encounter_random
        and #7
        tax
        lda encounter_trader_types,x
        rts


encounter_choose_hunter_type:
        jsr encounter_random
        and #3
        clc
        adc #SHIP_TYPE_COBRA_PIRATE     ; Cobra pirate, Asp, Python pirate, FDL
        rts


encounter_choose_pirate_type:
        jsr encounter_random
        sta encounter_roll
        jsr encounter_random
        and encounter_roll              ; original bias toward smaller pack ships
        and #7
        clc
        adc #SHIP_TYPE_SIDEWINDER       ; Sidewinder..Cobra Mk III pirate
        rts


encounter_choose_junk_type:
        jsr encounter_random
        cmp #ENCOUNTER_ROCK_HERMIT_CUTOFF
        bcc _ecjt_not_hermit
        lda #SHIP_TYPE_ROCK_HERMIT
        rts

_ecjt_not_hermit:
        cmp #10                         ; C set for 96% of non-hermit junk rolls
        and #1
        adc #SHIP_TYPE_CARGO            ; cargo 2%, boulder 50%, asteroid 48%
        rts


encounter_trader_types:
        .byte SHIP_TYPE_COBRA, SHIP_TYPE_PYTHON, SHIP_TYPE_BOA, SHIP_TYPE_ANACONDA
        .byte SHIP_TYPE_COBRA, SHIP_TYPE_PYTHON, SHIP_TYPE_BOA, SHIP_TYPE_ANACONDA


encounter_spawn_hostile_type:
        sta encounter_type
        jsr find_free_ship_slot
        bcc _esht_no_slot
        stx encounter_slot

        ldx encounter_slot
        lda encounter_type
        jsr spawn_ship
        jsr encounter_randomize_hostile_position
        ldx encounter_slot
        jsr mark_ship_hostile
        ldx encounter_slot
        jsr orient_ship_toward_player
        sec
        rts

_esht_no_slot:
        clc
        rts


encounter_spawn_friendly_type:
        sta encounter_type
        jsr find_free_ship_slot
        bcc _esft_no_slot
        stx encounter_slot

        ldx encounter_slot
        lda encounter_type
        jsr spawn_ship
        jsr encounter_randomize_benign_position
        ldx encounter_slot
        jsr mark_ship_friendly
        sec
        rts

_esft_no_slot:
        clc
        rts


encounter_spawn_passive_type:
        sta encounter_type
        jsr find_free_ship_slot
        bcc _espt_no_slot
        stx encounter_slot

        ldx encounter_slot
        lda encounter_type
        jsr spawn_ship
        jsr encounter_randomize_benign_position
        lda encounter_type
        cmp #SHIP_TYPE_CARGO
        bne _espt_spawned
        ldx encounter_slot
        jsr cargo_assign_random_to_slot
_espt_spawned:
        sec
        rts

_espt_no_slot:
        clc
        rts


encounter_try_thargoid:
        jsr encounter_count_slots
        lda encounter_thargoid_count
        cmp #ENCOUNTER_MAX_THARGOIDS
        bcs _ett_no_spawn
        lda encounter_active_count
        cmp #ENCOUNTER_MAX_DYNAMIC_ACTIVE
        bcs _ett_no_spawn
        lda encounter_hostile_count
        cmp #ENCOUNTER_MAX_HOSTILES
        bcs _ett_no_spawn

        lda #SHIP_TYPE_THARGOID
        jsr encounter_spawn_hostile_type
        bcc _ett_no_spawn
        ldx encounter_slot
        jsr mark_ship_thargoid

        ; Original GTHG also attempts a Thargon companion. If the bubble is
        ; tight, keep the Thargoid rather than failing the whole encounter.
        jsr encounter_count_slots
        lda encounter_active_count
        cmp #ENCOUNTER_MAX_DYNAMIC_ACTIVE
        bcs _ett_done
        lda encounter_hostile_count
        cmp #ENCOUNTER_MAX_HOSTILES
        bcs _ett_done
        lda #SHIP_TYPE_THARGON
        jsr encounter_spawn_hostile_type
        bcc _ett_done
        ldx encounter_slot
        jsr mark_ship_thargoid

_ett_done:
        lda #3
        sta encounter_delay
        sec
        rts

_ett_no_spawn:
        clc
        rts


encounter_randomize_benign_position:
        ldx encounter_slot
        lda ship_pos_lo,x
        sta cur_pos_ptr
        lda ship_pos_hi,x
        sta cur_pos_ptr+1

        jsr encounter_random
        sta encounter_pos_temp
        ldy #INWK_X_LO
        sta (cur_pos_ptr),y
        iny
        jsr encounter_random
        and #1
        asl
        sta (cur_pos_ptr),y             ; x_hi = 0 or 2, like TT100's off-centre bit
        iny
        lda encounter_pos_temp
        and #$80
        sta (cur_pos_ptr),y

        jsr encounter_random
        sta encounter_pos_temp
        ldy #INWK_Y_LO
        sta (cur_pos_ptr),y
        iny
        lda #0
        sta (cur_pos_ptr),y
        iny
        lda encounter_pos_temp
        and #$80
        sta (cur_pos_ptr),y

        ldy #INWK_Z_LO
        lda #0
        sta (cur_pos_ptr),y
        iny
        lda #38                         ; original benign/junk z_hi
        sta (cur_pos_ptr),y
        iny
        lda #0
        sta (cur_pos_ptr),y

        jsr encounter_random
        and #15
        ora #16                         ; original trader/junk speed band
        ldy #INWK_SPEED
        sta (cur_pos_ptr),y
        rts


encounter_randomize_hostile_position:
        ldx encounter_slot
        lda ship_pos_lo,x
        sta cur_pos_ptr
        lda ship_pos_hi,x
        sta cur_pos_ptr+1

        jsr encounter_random
        sta encounter_pos_temp
        ldy #INWK_X_LO
        sta (cur_pos_ptr),y
        iny
        lda #25                         ; Ze: x_hi = y_hi = z_hi = 25
        sta (cur_pos_ptr),y
        iny
        lda encounter_pos_temp
        and #$80
        sta (cur_pos_ptr),y

        jsr encounter_random
        sta encounter_pos_temp
        ldy #INWK_Y_LO
        sta (cur_pos_ptr),y
        iny
        lda #25
        sta (cur_pos_ptr),y
        iny
        lda encounter_pos_temp
        and #$80
        sta (cur_pos_ptr),y

        ldy #INWK_Z_LO
        lda #0
        sta (cur_pos_ptr),y
        iny
        lda #25
        sta (cur_pos_ptr),y
        iny
        lda #0
        sta (cur_pos_ptr),y

        ; Original MTT1/Ze seeds byte #32 as a random aggression value with
        ; bits 6/7 set. Keep that spread so hostile spawns do not all sit at
        ; the minimum chase threshold and spend too many passes flying away.
        jsr encounter_random
        cmp #200                        ; carry -> original-ish ECM bit chance
        rol a
        ora #ENCOUNTER_HOSTILE_AI
        ldy #INWK_AI
        sta (cur_pos_ptr),y
        rts


;---------------------------------------------------------------------------------------
; mark_ship_hostile / mark_ship_friendly - set original-shaped AI/NEWB bits.
; Legal consequences for player laser hits are handled before damage in
; register_ship_laser_offence, so one-shot kills are not missed and spawn-time
; hostile setup stays clean.
;---------------------------------------------------------------------------------------
mark_ship_hostile:
        stx mark_ship_slot
        lda ship_pos_lo,x
        sta cur_pos_ptr
        lda ship_pos_hi,x
        sta cur_pos_ptr+1

        ldy #INWK_AI
        lda (cur_pos_ptr),y
        ora #ENCOUNTER_HOSTILE_AI
        sta (cur_pos_ptr),y

        ldy #INWK_NEWB
        lda (cur_pos_ptr),y
        ora #ENCOUNTER_HOSTILE_NEWB
        sta (cur_pos_ptr),y

        ldy #INWK_SPEED
        lda (cur_pos_ptr),y
        cmp #ENCOUNTER_HOSTILE_SPEED
        bcs _msh_speed_ok
        lda #ENCOUNTER_HOSTILE_SPEED
        sta (cur_pos_ptr),y
_msh_speed_ok:
        ldx mark_ship_slot
        rts


mark_ship_pirate:
        stx mark_ship_slot
        lda ship_pos_lo,x
        sta cur_pos_ptr
        lda ship_pos_hi,x
        sta cur_pos_ptr+1

        ldy #INWK_NEWB
        lda (cur_pos_ptr),y
        ora #ENCOUNTER_PIRATE_NEWB
        sta (cur_pos_ptr),y

        ldx mark_ship_slot
        rts


mark_ship_police:
        stx mark_ship_slot
        lda ship_pos_lo,x
        sta cur_pos_ptr
        lda ship_pos_hi,x
        sta cur_pos_ptr+1

        ldy #INWK_NEWB
        lda (cur_pos_ptr),y
        ora #ENCOUNTER_POLICE_NEWB
        sta (cur_pos_ptr),y

        ldx mark_ship_slot
        rts


mark_ship_thargoid:
        stx mark_ship_slot
        lda ship_pos_lo,x
        sta cur_pos_ptr
        lda ship_pos_hi,x
        sta cur_pos_ptr+1

        ldy #INWK_AI
        lda #$ff                        ; fearless, ECM-capable, max aggression
        sta (cur_pos_ptr),y

        ldy #INWK_NEWB
        lda (cur_pos_ptr),y
        pha
        ldx mark_ship_slot
        lda FRIN,x
        cmp #SHIP_TYPE_THARGON
        beq _mst_thargon
        pla
        ora #ENCOUNTER_HOSTILE_PIRATE_NEWB
        bra _mst_store_newb
_mst_thargon:
        pla
        ora #ENCOUNTER_HOSTILE_NEWB
_mst_store_newb:
        sta (cur_pos_ptr),y

        ldx mark_ship_slot
        rts


mark_ship_friendly:
        stx mark_ship_slot
        lda ship_pos_lo,x
        sta cur_pos_ptr
        lda ship_pos_hi,x
        sta cur_pos_ptr+1

        ldy #INWK_AI
        lda #0
        sta (cur_pos_ptr),y

        ldy #INWK_NEWB
        lda (cur_pos_ptr),y
        ora #ENCOUNTER_FRIENDLY_NEWB
        sta (cur_pos_ptr),y

        ldx mark_ship_slot
        rts


mark_ship_docking:
        stx mark_ship_slot
        lda ship_pos_lo,x
        sta cur_pos_ptr
        lda ship_pos_hi,x
        sta cur_pos_ptr+1

        ldy #INWK_NEWB
        lda (cur_pos_ptr),y
        ora #ENCOUNTER_DOCKING_NEWB
        sta (cur_pos_ptr),y

        ldx mark_ship_slot
        rts


station_configure_launch_motion:
        stx ac_xsav

        lda ship_speed_max,x
        bne _sclm_have_max
        lda #16                         ; defensive fallback for non-blueprint traffic
_sclm_have_max:
        sta encounter_roll              ; max speed
        lsr a
        bne _sclm_half_nonzero
        lda #1
_sclm_half_nonzero:
        sta encounter_pos_temp          ; half speed

        ; Roughly 10% of launched traders loiter at half speed; most push
        ; toward their blueprint max with only a small random drop.
        jsr encounter_random
        cmp #26
        bcc _sclm_half_speed
        jsr encounter_random
        and #7
        sta encounter_headroom
        lda encounter_roll
        sec
        sbc encounter_headroom
        cmp encounter_pos_temp
        bcs _sclm_store_speed
_sclm_half_speed:
        lda encounter_pos_temp

_sclm_store_speed:
        ldx ac_xsav
        pha
        lda ship_speed_lo,x
        sta cur_self_ptr
        lda ship_speed_hi,x
        sta cur_self_ptr+1
        pla
        ldy #0
        sta (cur_self_ptr),y

        ldx ac_xsav
        lda ship_self_lo,x
        sta cur_self_ptr
        lda ship_self_hi,x
        sta cur_self_ptr+1
        ldy #0
        jsr station_random_turn_counter
        sta (cur_self_ptr),y
        iny
        jsr station_random_turn_counter
        sta (cur_self_ptr),y

        ldx ac_xsav
        rts


station_random_turn_counter:
        jsr encounter_random
        sta encounter_roll
        and #7
        clc
        adc #4                          ; short 4..11 frame self-rotation burst
        sta encounter_headroom
        lda encounter_roll
        and #$80
        ora encounter_headroom
        rts


orient_ship_toward_player:
        stx orient_spawn_slot
        lda ship_orient_lo,x
        sta cur_orient_ptr
        lda ship_orient_hi,x
        sta cur_orient_ptr+1
        lda #128                        ; nosev = (0, 0, -1), toward player
        jsr set_orientation_from_yaw
        ldx orient_spawn_slot
        rts


;---------------------------------------------------------------------------------------
; encounter_count_slots - count current dynamic traffic by coarse role.
;
; The expanded slot table gives the spawner enough room to create real packs,
; so spawning decisions need active-density caps. Count only the dynamic range;
; planet/sun and station reserve the high slots and are handled elsewhere.
;---------------------------------------------------------------------------------------
encounter_count_slots:
        lda #0
        sta encounter_active_count
        sta encounter_hostile_count
        sta encounter_pirate_count
        sta encounter_police_count
        sta encounter_junk_count
        sta encounter_thargoid_count

        ldx #0
_ecs_loop:
        lda FRIN,x
        beq _ecs_next

        inc encounter_active_count
        cmp #SHIP_TYPE_ALLOY
        bcc _ecs_check_thargoid
        cmp #SHIP_TYPE_SPLINTER+1
        bcs _ecs_check_thargoid
        inc encounter_junk_count

_ecs_check_thargoid:
        cmp #SHIP_TYPE_THARGOID
        bne _ecs_check_police
        inc encounter_thargoid_count

_ecs_check_police:
        cmp #SHIP_TYPE_VIPER
        bne _ecs_check_newb
        inc encounter_police_count

_ecs_check_newb:
        lda ship_pos_lo,x
        sta cur_pos_ptr
        lda ship_pos_hi,x
        sta cur_pos_ptr+1
        ldy #INWK_NEWB
        lda (cur_pos_ptr),y
        pha
        and #ENCOUNTER_HOSTILE_NEWB
        beq _ecs_check_pirate
        inc encounter_hostile_count

_ecs_check_pirate:
        pla
        and #ENCOUNTER_PIRATE_NEWB
        beq _ecs_next
        inc encounter_pirate_count

_ecs_next:
        inx
        cpx #DYNAMIC_SHIP_SLOT_COUNT
        bcc _ecs_loop
        rts


;---------------------------------------------------------------------------------------
; encounter_random - small private 8-bit LFSR for encounter scheduling.
;---------------------------------------------------------------------------------------
encounter_random:
        lda encounter_seed
        asl
        bcc _er_no_eor
        eor #$1d
_er_no_eor:
        sta encounter_seed
        rts


encounter_seed:  .byte $5a
encounter_delay: .byte 0
encounter_slot:  .byte 0
encounter_roll:  .byte 0
encounter_pack_count:.byte 0
encounter_spawn_count:.byte 0
encounter_type:  .byte 0
encounter_headroom:.byte 0
encounter_active_count:.byte 0
encounter_hostile_count:.byte 0
encounter_pirate_count:.byte 0
encounter_police_count:.byte 0
encounter_junk_count:.byte 0
encounter_thargoid_count:.byte 0
encounter_badness:    .byte 0
encounter_pos_temp:.byte 0
rsl_slot:       .byte 0
crk_slot:       .byte 0
mark_ship_slot:  .byte 0
orient_spawn_slot:.byte 0


;---------------------------------------------------------------------------------------
; station_place_ship_along_nose - position a slot on the station slot axis.
;
; Inputs: X = ship slot, A = offset scalar along station_nosev. The helper
; copies station orientation too, so the ship initially flies out through the
; slot. Hostile-station Vipers use this to emerge from the station mouth.
;---------------------------------------------------------------------------------------
station_place_ship_along_nose:
        sta station_axis_offset
        stx ac_xsav
        lda ship_pos_lo,x
        sta cur_pos_ptr
        lda ship_pos_hi,x
        sta cur_pos_ptr+1

        lda station_x_lo
        sta sv_pos_lo
        lda station_x_hi
        sta sv_pos_hi
        lda station_x_sgn
        sta sv_pos_sgn
        lda station_nosev + 1                    ; nosev_x_hi
        sta sv_nose_hi
        jsr station_axis_add_slot_offset
        ldy #INWK_X_LO
        lda sv_out_lo
        sta (cur_pos_ptr),y
        iny
        lda sv_out_hi
        sta (cur_pos_ptr),y
        iny
        lda sv_out_sgn
        sta (cur_pos_ptr),y

        lda station_y_lo
        sta sv_pos_lo
        lda station_y_hi
        sta sv_pos_hi
        lda station_y_sgn
        sta sv_pos_sgn
        lda station_nosev + 3                    ; nosev_y_hi
        sta sv_nose_hi
        jsr station_axis_add_slot_offset
        ldy #INWK_Y_LO
        lda sv_out_lo
        sta (cur_pos_ptr),y
        iny
        lda sv_out_hi
        sta (cur_pos_ptr),y
        iny
        lda sv_out_sgn
        sta (cur_pos_ptr),y

        lda station_z_lo
        sta sv_pos_lo
        lda station_z_hi
        sta sv_pos_hi
        lda station_z_sgn
        sta sv_pos_sgn
        lda station_nosev + 5                    ; nosev_z_hi
        sta sv_nose_hi
        jsr station_axis_add_slot_offset
        ldy #INWK_Z_LO
        lda sv_out_lo
        sta (cur_pos_ptr),y
        iny
        lda sv_out_hi
        sta (cur_pos_ptr),y
        iny
        lda sv_out_sgn
        sta (cur_pos_ptr),y

        ldx ac_xsav
        lda ship_orient_lo,x
        sta cur_orient_ptr
        lda ship_orient_hi,x
        sta cur_orient_ptr+1
        ldy #17
_spsan_copy_orient:
        lda station_nosev,y
        sta (cur_orient_ptr),y
        dey
        bpl _spsan_copy_orient
        ldx ac_xsav
        rts


station_flip_ship_for_docking:
        ldx ac_xsav
        lda ship_orient_lo,x
        sta cur_orient_ptr
        lda ship_orient_hi,x
        sta cur_orient_ptr+1
        ldx #5
_sfsfd_loop:
        ldy station_docking_flip_offsets,x
        lda (cur_orient_ptr),y
        eor #$80
        sta (cur_orient_ptr),y
        dex
        bpl _sfsfd_loop
        ldx ac_xsav
        rts


station_docking_flip_offsets:
        .byte 1, 3, 5, 13, 15, 17


;---------------------------------------------------------------------------------------
; station_docking_ship_at_mouth - C set when cur_pos_ptr is close to station mouth.
;---------------------------------------------------------------------------------------
station_docking_ship_at_mouth:
        lda #STATION_SECURITY_MOUTH_OFFSET
        sta station_axis_offset

        lda station_x_lo
        sta sv_pos_lo
        lda station_x_hi
        sta sv_pos_hi
        lda station_x_sgn
        sta sv_pos_sgn
        lda station_nosev + 1
        sta sv_nose_hi
        jsr station_axis_add_slot_offset
        ldy #INWK_X_LO
        jsr station_axis_close_to_ship
        bcc _sdsm_far

        lda station_y_lo
        sta sv_pos_lo
        lda station_y_hi
        sta sv_pos_hi
        lda station_y_sgn
        sta sv_pos_sgn
        lda station_nosev + 3
        sta sv_nose_hi
        jsr station_axis_add_slot_offset
        ldy #INWK_Y_LO
        jsr station_axis_close_to_ship
        bcc _sdsm_far

        lda station_z_lo
        sta sv_pos_lo
        lda station_z_hi
        sta sv_pos_hi
        lda station_z_sgn
        sta sv_pos_sgn
        lda station_nosev + 5
        sta sv_nose_hi
        jsr station_axis_add_slot_offset
        ldy #INWK_Z_LO
        jmp station_axis_close_to_ship

_sdsm_far:
        clc
        rts


station_axis_close_to_ship:
        lda (cur_pos_ptr),y
        sta sv_pos_lo
        iny
        lda (cur_pos_ptr),y
        sta sv_pos_hi
        iny
        lda (cur_pos_ptr),y
        sta sv_pos_sgn

        lda sv_pos_sgn
        eor sv_out_sgn
        and #$80
        beq _sacts_same_sign

        clc
        lda sv_pos_lo
        adc sv_out_lo
        sta sv_offset_lo
        lda sv_pos_hi
        adc sv_out_hi
        bne _sacts_far
        bra _sacts_check_lo

_sacts_same_sign:
        lda sv_pos_hi
        cmp sv_out_hi
        bcc _sacts_mouth_bigger
        bne _sacts_ship_bigger
        lda sv_pos_lo
        cmp sv_out_lo
        bcc _sacts_mouth_bigger

_sacts_ship_bigger:
        sec
        lda sv_pos_lo
        sbc sv_out_lo
        sta sv_offset_lo
        lda sv_pos_hi
        sbc sv_out_hi
        bne _sacts_far
        bra _sacts_check_lo

_sacts_mouth_bigger:
        sec
        lda sv_out_lo
        sbc sv_pos_lo
        sta sv_offset_lo
        lda sv_out_hi
        sbc sv_pos_hi
        bne _sacts_far

_sacts_check_lo:
        lda sv_offset_lo
        cmp #STATION_TRAFFIC_DOCK_CLOSE
        bcs _sacts_far
        sec
        rts

_sacts_far:
        clc
        rts


;---------------------------------------------------------------------------------------
; station_axis_add_slot_offset - 16-bit sign-magnitude add of a station axis
; coordinate with a slot-distance offset derived from station_nosev's high
; byte. Used to place freshly-spawned ships on the station slot axis rather
; than at the station centre.
;
; Inputs:  sv_pos_lo/_hi/_sgn  station's axis position
;          sv_nose_hi          station's nosev axis high byte (sign + mag)
; Outputs: sv_out_lo/_hi/_sgn  position + scaled nose component
;---------------------------------------------------------------------------------------
station_axis_add_slot_offset:
        lda sv_nose_hi
        and #$80
        sta sv_nose_sgn
        lda sv_nose_hi
        and #$7f
        jsr unscale_orient_mag
        sta em_Q
        lda station_axis_offset
        jsr elite_fmltu
        sta sv_offset_lo

        lda sv_pos_sgn
        eor sv_nose_sgn
        bmi _vaa_subtract

        ; Same sign: pos_mag + offset.
        clc
        lda sv_pos_lo
        adc sv_offset_lo
        sta sv_out_lo
        lda sv_pos_hi
        adc #0
        sta sv_out_hi
        bcc _vaa_add_done
        lda #$ff
        sta sv_out_lo
        sta sv_out_hi
_vaa_add_done:
        lda sv_pos_sgn
        sta sv_out_sgn
        rts

_vaa_subtract:
        ; Different signs: |pos| - |offset| if pos is the bigger magnitude,
        ; otherwise |offset| - |pos| and take the offset's sign.
        lda sv_pos_hi
        bne _vaa_pos_bigger
        lda sv_pos_lo
        cmp sv_offset_lo
        bcs _vaa_pos_bigger
        ; offset bigger
        sec
        lda sv_offset_lo
        sbc sv_pos_lo
        sta sv_out_lo
        lda #0
        sbc sv_pos_hi
        sta sv_out_hi
        lda sv_nose_sgn
        sta sv_out_sgn
        rts
_vaa_pos_bigger:
        sec
        lda sv_pos_lo
        sbc sv_offset_lo
        sta sv_out_lo
        lda sv_pos_hi
        sbc #0
        sta sv_out_hi
        lda sv_pos_sgn
        sta sv_out_sgn
        rts

sv_pos_lo:    .byte 0
sv_pos_hi:    .byte 0
sv_pos_sgn:   .byte 0
sv_nose_hi:   .byte 0
sv_nose_sgn:  .byte 0
station_axis_offset:.byte STATION_SECURITY_MOUTH_OFFSET
sv_offset_lo: .byte 0
sv_out_lo:    .byte 0
sv_out_hi:    .byte 0
sv_out_sgn:   .byte 0


;---------------------------------------------------------------------------------------
; launch - upstream Elite's TT110 (elite-source.asm:21768). Called when the
; player presses F1 from the docked half (or, temporarily, from
; animate_cobra's first iteration before main_entry routes through
; bay_init). Drops every flight-relevant variable into a fresh state and
; seeds the planet marker plus generic station slot. Combat ships now enter
; through normal gameplay paths (for example hostile-station Vipers), not fixed
; test spawns.
;
; Sets:
;   qq12 = 0          (in flight)
;   qq11 = VIEW_SPACE (cockpit / 3D scene)
;   cb_current_view = 0 (front)
;
; Resets:
;   player_speed, cb_roll_rate, cb_pitch_rate, *_tick counters,
;   cb_fire_cd / cb_fire_flash / cb_death_flash, ac_kbd_row{2,5,7}.
;   cb_hp = COBRA_HP_MAX, cb_color = COBRA_COLOR.
;   bitmap_draw_bank = CHAR_DATA_ALT (back-page).
;   cb_visible_page = 0.
;
; Spawns:
;   No test combat ships. The low dynamic slots start empty; the high reserved
;   FRIN entries hold the planet marker and generic station ship. Hostile-
;   station/security logic later fills free dynamic slots with Vipers when
;   needed.
;
; Drains the MEGA65 ASCII queue at $D610 three times to discard any
; stale keys queued by the title or save/load screens.
;---------------------------------------------------------------------------------------
launch:
        lda #GAME_EXIT_BASIC
        sta game_exit_reason
        lda #0
        sta qq12                        ; in flight
        lda #COND_GREEN
        sta commander_condition
        lda #VIEW_SPACE
        sta qq11

        ; Docked screens are full-screen static pages, not cockpit overlays.
        ; Rebuild the cockpit bitmap/screen map when launching so the status
        ; page border and text cannot leak into flight.
        jsr setup_cockpit_chrome

        ; Park controls + per-frame tick counters at zero.
        lda #0
        sta cb_roll_rate
        sta cb_pitch_rate
        sta cb_pitch_rate_hi
        sta ac_speed_tick
        sta ac_kbd_row7
        sta ac_kbd_row2
        sta ac_kbd_row5
        sta cb_visible_page
        sta ac_roll_tick
        sta ac_pitch_tick
        sta cb_fire_cd
        sta cb_fire_flash
        sta cb_death_flash
        sta hyp_countdown
        sta enemy_kill_pending
        sta enemy_laser_rear_hit
        sta damage_border_flash
        sta flight_message_timer
        sta flight_message_visible
        sta missile_state
        sta ecm_timer
        sta BORDERCOL
        lda #MISSILE_NO_TARGET
        sta missile_target_slot

        lda #COBRA_HP_MAX
        sta cb_hp
        lda #COBRA_COLOR
        sta cb_color

        lda #`CHAR_DATA_ALT
        sta bitmap_draw_bank

        ; Original TT110 launches at DELTA=12, already moving out of the
        ; station. Keep that so the station behind immediately recedes.
        lda #12
        sta player_speed

        ; Launching with contraband applies upstream BAD/FIST weighting:
        ; (Slaves + Narcotics) * 2 + Firearms.
        jsr legal_apply_contraband_cargo

        ; The launch tunnel is a front-view cockpit transition.
        lda #0
        sta cb_current_view

        ; First-pass LAUN: show the cockpit during a slow station-slot exit
        ; before exposing stars/planet/crosshair. The main flight loop starts
        ; only after this blocking transition returns.
        jsr launch_tunnel_animation

        lda #0                          ; front view
        jsr set_view_label

        ; Reset every slot. Celestial slots are re-added in their reserved
        ; high positions so ship-only walkers skip their negative type IDs
        ; while traffic can occupy the low dynamic range.
        jsr clear_all_ship_slots

        jsr planet_init                 ; first-pass system body for flight
        jsr station_init                ; launch station starts directly behind
        lda #SHIP_TYPE_PLANET
        sta FRIN+CELESTIAL_PLANET_SLOT

        ; Always start in the front view (F1) regardless of where the
        ; previous run left things. cb_current_view is set before the
        ; launch tunnel so its static stars use front-view coordinates too.

        ; Drain any stale keys queued from the previous screens.
        lda #0
        sta $D610
        sta $D610
        sta $D610

        ; Launch exits into live flight, so make sure the engine drone is
        ; armed after the tunnel handoff. bay_init/docking explicitly stop it.
        jsr engine_update
        rts


;---------------------------------------------------------------------------------------
; hyperspace_jump - first-pass upstream-shaped H key.
;
; Original Elite's hyp routine only starts hyperspace when the commander is in
; space or on a chart, the selected system is not the current system, and QQ8
; fits inside QQ14 fuel. This first pass keeps that gate, then runs a compact
; countdown and ring-tunnel transition before committing the arrival.
;---------------------------------------------------------------------------------------
hyperspace_jump:
        bit qq12
        bmi _hj_done                    ; docked ships cannot hyperspace
        lda hyp_countdown
        bne _hj_done                    ; already counting down

        lda qq11
        beq _hj_view_ok                 ; space view
        cmp #VIEW_GAL_CHART
        beq _hj_view_ok
        cmp #VIEW_LOCAL_CHART
        beq _hj_view_ok
        rts                             ; upstream hyp ignores other pages

_hj_view_ok:
        jsr galaxy_select_hyperspace_nearest_cursor

        lda hyperspace_distance_lo
        ora hyperspace_distance_hi
        beq _hj_done                    ; selected current system

        lda hyperspace_distance_hi
        bne _hj_range_fail
        lda commander_fuel_tenths
        cmp hyperspace_distance_lo
        bcc _hj_range_fail

        jmp hyperspace_start_countdown
_hj_done:
        rts

_hj_range_fail:
        lda #1                          ; short warning chirp for RANGE?
        jsr audio_play
        rts


;---------------------------------------------------------------------------------------
; hyperspace_start_countdown / hyperspace_countdown_tick - QQ22-style countdown.
;
; Upstream starts QQ22+1 at 15 and then TT102 ticks QQ22 once per main-loop
; pass, so the universe keeps moving while the visible counter runs. Mirror
; that shape here: H only arms the countdown; animate_cobra calls the tick
; helper every frame and only enters the blocking tunnel when the counter ends.
;---------------------------------------------------------------------------------------
hyperspace_start_countdown:
        lda hyperspace_distance_lo
        sta hyp_jump_distance_lo
        lda hyperspace_distance_hi
        sta hyp_jump_distance_hi
        lda #15
        sta hyp_countdown
        lda #HYPERSPACE_COUNTDOWN_INITIAL_DELAY
        sta hyp_delay
        jmp hyperspace_draw_countdown


hyperspace_countdown_tick:
        lda hyp_countdown
        beq _hct_done
        dec hyp_delay
        bne _hct_done

        dec hyp_countdown
        beq hyperspace_finish_jump

        lda #HYPERSPACE_COUNTDOWN_TICK_DELAY
        sta hyp_delay
        jsr hyperspace_draw_countdown
_hct_done:
        rts


hyperspace_draw_countdown_if_active:
        lda hyp_countdown
        beq _hdcia_done
        jmp hyperspace_draw_countdown
_hdcia_done:
        rts


hyperspace_update_countdown_rows:
        lda #1
        sta hyp_count_row

        lda qq11
        beq _hca_space_label_row
        lda #23
        bra _hca_store_label_row
_hca_space_label_row:
        lda #16
_hca_store_label_row:
        sta hyp_label_row
        rts


hyperspace_draw_countdown:
        jsr hyperspace_update_countdown_rows

        lda #<hyperspace_blank_text
        sta str_ptr
        lda #>hyperspace_blank_text
        sta str_ptr+1
        lda hyp_label_row
        sta str_row
        lda #3
        sta str_col
        lda #$01
        sta str_color
        jsr draw_petscii_string

        lda #<hyperspace_count_blank_text
        sta str_ptr
        lda #>hyperspace_count_blank_text
        sta str_ptr+1
        lda hyp_count_row
        sta str_row
        lda #3
        sta str_col
        lda #$01
        sta str_color
        jsr draw_petscii_string

        lda #<hyperspace_label_text
        sta str_ptr
        lda #>hyperspace_label_text
        sta str_ptr+1
        lda hyp_label_row
        sta str_row
        lda #7
        sta str_col
        lda #$01
        sta str_color
        jsr draw_petscii_string

        lda #<hyperspace_system_name
        sta str_ptr
        lda #>hyperspace_system_name
        sta str_ptr+1
        lda hyp_label_row
        sta str_row
        lda #19
        sta str_col
        lda #$01
        sta str_color
        jsr draw_petscii_string

        lda hyp_countdown
        cmp #10
        bcc _hdc_one_digit
        lda #'1'
        bra _hdc_tens_ready
_hdc_one_digit:
        lda #' '
_hdc_tens_ready:
        ldx hyp_count_row
        ldy #3
        ldz #$01
        jsr draw_petscii

        lda hyp_countdown
        cmp #10
        bcc _hdc_have_ones
        sec
        sbc #10
_hdc_have_ones:
        clc
        adc #'0'
        ldx hyp_count_row
        ldy #4
        ldz #$01
        jmp draw_petscii


hyperspace_finish_jump:
        lda #0
        sta hyp_countdown

        sec
        lda commander_fuel_tenths
        sbc hyp_jump_distance_lo
        sta commander_fuel_tenths

        jsr hyperspace_tunnel_animation

        jsr galaxy_commit_hyperspace_system
        jsr galaxy_cursor_recall_current

        jmp hyperspace_arrive


;---------------------------------------------------------------------------------------
; hyperspace_tunnel_animation - compact star-streak tunnel.
;
; The exact break-pattern tunnel is still future work. This keeps a small pool
; of randomised white streaks moving away from the cockpit centre. Each streak
; has its own direction, age, and speed, then respawns near the centre once it
; reaches the edge, giving a continuous jump-tunnel rush for the whole trip.
;---------------------------------------------------------------------------------------
.if 0   ; moved to OVLFX (src/overlays/flight_fx.asm)
hyperspace_tunnel_animation:
        jsr engine_stop
        jsr setup_cockpit_chrome

        lda #4
        jsr audio_play

        jsr hyperspace_init_streaks

        lda #0
        sta hyp_tunnel_frame
_hta_loop:
        jsr cockpit_select_back_buffer

        lda #0
        jsr clear_bitmap_viewport

        lda #1
        sta plot_clip_enabled
        lda #0
        sta plot_clip_left_hi
        sta plot_clip_left_lo
        lda #COBRA_VP_TOP
        sta plot_clip_top
        lda #COBRA_VP_BOT
        sta plot_clip_bot
        lda #COBRA_VP_RIGHT_HI
        sta plot_clip_right_hi
        lda #COBRA_VP_RIGHT_LO
        sta plot_clip_right_lo

        jsr hyperspace_draw_streaks

        lda #0
        sta plot_clip_enabled
        jsr draw_cockpit_border
        jsr redraw_sp_bar
        jsr redraw_rl_bar
        jsr redraw_dc_bar
        jsr redraw_al_bar
        jsr audio_update_frame
        jsr wait_vblank
        jsr cockpit_flip_buffers

        inc hyp_tunnel_frame
        lda hyp_tunnel_frame
        cmp #HYPERSPACE_TUNNEL_FRAMES
        bcc _hta_loop
        rts


hyperspace_init_streaks:
        lda encounter_seed
        eor hyperspace_system_index
        eor hyp_jump_distance_lo
        bne _his_seed_ok
        lda #$5a
_his_seed_ok:
        sta hyp_streak_seed

        ldx #0
_his_loop:
        stx hyp_streak_slot
        jsr hyperspace_respawn_streak
        jsr hyperspace_random
        and #$0f
        ldx hyp_streak_slot
        sta hyp_streak_age,x
        inx
        cpx #HYPERSPACE_STREAK_COUNT
        bcc _his_loop
        rts


hyperspace_draw_streaks:
        ldx #0
_hds_loop:
        stx hyp_streak_slot

        lda hyp_streak_age,x
        clc
        adc hyp_streak_speed,x
        sta hyp_streak_age,x
        cmp #HYPERSPACE_STREAK_MAX_AGE
        bcc _hds_draw
        jsr hyperspace_respawn_streak

_hds_draw:
        jsr hyperspace_draw_one_streak
        ldx hyp_streak_slot
        inx
        cpx #HYPERSPACE_STREAK_COUNT
        bcc _hds_loop
        rts


hyperspace_respawn_streak:
        jsr hyperspace_random
        and #$1f
        cmp #HYPERSPACE_STREAK_COUNT
        bcc _hrs_dir_ok
        sec
        sbc #8
_hrs_dir_ok:
        ldx hyp_streak_slot
        sta hyp_streak_dir,x

        jsr hyperspace_random
        and #$03
        ldx hyp_streak_slot
        sta hyp_streak_age,x

        jsr hyperspace_random
        and #$03
        bne _hrs_speed_ok
        lda #1
_hrs_speed_ok:
        ldx hyp_streak_slot
        sta hyp_streak_speed,x
        rts


hyperspace_draw_one_streak:
        ldx hyp_streak_slot
        lda hyp_streak_dir,x
        sta hyp_streak_dir_tmp
        lda hyp_streak_age,x
        lsr
        and #$07
        sta hyp_streak_head_stage
        tax
        lda hyp_streak_stage_offset,x
        clc
        adc hyp_streak_dir_tmp
        tax

        lda hyp_streak_x_lo,x
        sta line_x1
        lda hyp_streak_x_hi,x
        sta line_x1+1
        lda hyp_streak_y,x
        sta line_y1

        lda hyp_streak_head_stage
        cmp #2
        bcc _hdos_tail_center
        sec
        sbc #2
        tax
        lda hyp_streak_stage_offset,x
        clc
        adc hyp_streak_dir_tmp
        tax
        lda hyp_streak_x_lo,x
        sta line_x0
        lda hyp_streak_x_hi,x
        sta line_x0+1
        lda hyp_streak_y,x
        sta line_y0
        bra _hdos_tail_ready

_hdos_tail_center:
        lda #160
        sta line_x0
        lda #0
        sta line_x0+1
        lda #82
        sta line_y0

_hdos_tail_ready:
        lda #$01
        sta line_col
        jmp draw_line


hyperspace_random:
        lda hyp_streak_seed
        asl
        bcc _hr_no_eor
        eor #$1d
_hr_no_eor:
        sta hyp_streak_seed
        rts

HYPERSPACE_STREAK_COUNT = 24
HYPERSPACE_STREAK_STAGES = 8
HYPERSPACE_STREAK_MAX_AGE = 16

hyp_streak_stage_offset:
        .byte 0, 24, 48, 72, 96, 120, 144, 168

hyp_streak_x_lo:
        .byte $a0,$a4,$a8,$ab,$ae,$b0,$b1,$b0,$ae,$ab,$a8,$a4,$a0,$9c,$98,$95,$92,$90,$8f,$90,$92,$95,$98,$9c
        .byte $a0,$a8,$af,$b6,$bc,$c1,$c2,$c1,$bc,$b6,$af,$a8,$a0,$98,$91,$8a,$84,$7f,$7e,$7f,$84,$8a,$91,$98
        .byte $a0,$ab,$b6,$c1,$ca,$d2,$d3,$d2,$ca,$c1,$b6,$ab,$a0,$95,$8a,$7f,$76,$6e,$6d,$6e,$76,$7f,$8a,$95
        .byte $a0,$af,$be,$cc,$d8,$e2,$e4,$e2,$d8,$cc,$be,$af,$a0,$91,$82,$74,$68,$5e,$5c,$5e,$68,$74,$82,$91
        .byte $a0,$b3,$c6,$d7,$e6,$f2,$f5,$f2,$e6,$d7,$c6,$b3,$a0,$8d,$7a,$69,$5a,$4e,$4b,$4e,$5a,$69,$7a,$8d
        .byte $a0,$b6,$cd,$e2,$f4,$03,$06,$03,$f4,$e2,$cd,$b6,$a0,$8a,$73,$5e,$4c,$3d,$3a,$3d,$4c,$5e,$73,$8a
        .byte $a0,$ba,$d4,$ed,$02,$14,$17,$14,$02,$ed,$d4,$ba,$a0,$86,$6c,$53,$3e,$2c,$29,$2c,$3e,$53,$6c,$86
        .byte $a0,$be,$dc,$f8,$10,$24,$28,$24,$10,$f8,$dc,$be,$a0,$82,$64,$48,$30,$1c,$18,$1c,$30,$48,$64,$82

hyp_streak_x_hi:
        .byte $00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00
        .byte $00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00
        .byte $00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00
        .byte $00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00
        .byte $00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00
        .byte $00,$00,$00,$00,$00,$01,$01,$01,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00
        .byte $00,$00,$00,$00,$01,$01,$01,$01,$01,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00
        .byte $00,$00,$00,$00,$01,$01,$01,$01,$01,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00

hyp_streak_y:
        .byte $4a,$4a,$4a,$4b,$4d,$50,$52,$54,$57,$58,$59,$59,$59,$59,$59,$58,$57,$54,$52,$50,$4d,$4b,$4a,$4a
        .byte $42,$42,$42,$44,$48,$4d,$52,$57,$5c,$5f,$60,$60,$60,$60,$60,$5f,$5c,$57,$52,$4d,$48,$44,$42,$42
        .byte $3a,$3a,$3b,$3e,$43,$4a,$52,$5a,$61,$66,$66,$66,$66,$66,$66,$66,$61,$5a,$52,$4a,$43,$3e,$3b,$3a
        .byte $32,$32,$33,$37,$3e,$48,$52,$5c,$66,$6c,$6d,$6d,$6d,$6d,$6d,$6c,$66,$5c,$52,$48,$3e,$37,$33,$32
        .byte $2a,$2a,$2b,$30,$39,$46,$52,$5e,$6b,$72,$74,$74,$74,$74,$74,$72,$6b,$5e,$52,$46,$39,$30,$2b,$2a
        .byte $22,$22,$24,$2a,$34,$43,$52,$61,$70,$79,$7a,$7a,$7a,$7a,$7a,$79,$70,$61,$52,$43,$34,$2a,$24,$22
        .byte $1a,$1a,$1c,$23,$2f,$40,$52,$64,$75,$80,$81,$81,$81,$81,$81,$80,$75,$64,$52,$40,$2f,$23,$1c,$1a
        .byte $12,$12,$14,$1c,$2a,$3e,$52,$66,$7a,$86,$88,$88,$88,$88,$88,$86,$7a,$66,$52,$3e,$2a,$1c,$14,$12
.endif

;---------------------------------------------------------------------------------------
; hyperspace_arrive - rebuild the in-flight scene at the new system.
;
; Launch has its own station-mouth animation. Hyperspace arrival should restore
; a clean front cockpit immediately and seed only the planet/system state. As
; with launch, combat ships enter later through normal gameplay paths.
;---------------------------------------------------------------------------------------
hyperspace_arrive:
        lda #VIEW_SPACE
        sta qq11
        lda #COND_GREEN
        sta commander_condition
        lda #0
        sta hyp_countdown
        jsr legal_decay_on_arrival

        jsr setup_cockpit_chrome

        lda #0
        sta cb_roll_rate
        sta cb_pitch_rate
        sta cb_pitch_rate_hi
        sta ac_speed_tick
        sta ac_kbd_row7
        sta ac_kbd_row2
        sta ac_kbd_row5
        sta cb_visible_page
        sta ac_roll_tick
        sta ac_pitch_tick
        sta cb_fire_cd
        sta cb_fire_flash
        sta cb_death_flash
        sta BORDERCOL
        sta cb_current_view
        sta enemy_kill_pending
        sta enemy_laser_rear_hit
        sta damage_border_flash
        sta flight_message_timer
        sta flight_message_visible
        sta planet_occludes_stars

        lda #COBRA_HP_MAX
        sta cb_hp
        lda #COBRA_COLOR
        sta cb_color

        lda #`CHAR_DATA_ALT
        sta bitmap_draw_bank

        lda #0
        jsr set_view_label

        jsr clear_all_ship_slots

        jsr planet_init_hyperspace
        ; Match upstream's SSPR flow after hyperspace: there is no station
        ; until the player reaches the planet safe zone, where celestial.asm
        ; will call the NWSPS-shaped station spawn.
        lda #0
        sta station_active
        sta station_safe_zone
        sta station_hostile
        lda #SHIP_TYPE_PLANET
        sta FRIN+CELESTIAL_PLANET_SLOT

        lda #0
        sta $D610
        rts


;---------------------------------------------------------------------------------------
; in_system_jump - J key space-skip / torus drive.
;
; This is a blocking fast-forward through the normal MVEIT/celestial update
; path. The screen is intentionally frozen while the universe moves, and the
; drive cuts out if mass-locked by nearby traffic, the station safe-zone cube,
; or the planet's gravity well. Player throttle is restored afterwards.
;---------------------------------------------------------------------------------------
in_system_jump:
        bit qq12
        bmi _isj_done                   ; docked ships cannot use torus
        lda hyp_countdown
        bne _isj_done                   ; hyperspace countdown owns the drive
        lda qq11
        cmp #VIEW_SPACE
        bne _isj_done                   ; only the live cockpit owns J for now

        jsr in_system_jump_mass_locked
        bcc _isj_start
        lda #1                          ; blocked/alarm chirp
        jsr audio_play
_isj_done:
        rts

_isj_start:
        lda player_speed
        sta jump_saved_speed
        lda #IN_SYSTEM_JUMP_TICKS
        sta jump_ticks

_isj_loop:
        lda #IN_SYSTEM_JUMP_SPEED
        sta player_speed

        jsr mveit_advance
        jsr station_update_security
        jsr station_update_docking_traffic
        jsr maybe_spawn_encounter

        jsr station_check_dock
        bcc _isj_check_planet
        cmp #STATION_DOCK_RESULT_DOCK
        beq _isj_dock
        jmp _isj_cutout                 ; station scrape/crash mass-locks torus

_isj_check_planet:
        jsr planet_check_impact
        bcs _isj_death

        jsr in_system_jump_mass_locked
        bcs _isj_cutout

        dec jump_ticks
        bne _isj_loop

_isj_finish:
        lda jump_saved_speed
        sta player_speed
        rts

_isj_cutout:
        lda jump_saved_speed
        sta player_speed
        lda #1                          ; blocked/alarm chirp
        jsr audio_play
        rts

_isj_dock:
        lda jump_saved_speed
        sta player_speed
        jmp player_dock_sequence

_isj_death:
        lda jump_saved_speed
        sta player_speed
        jmp player_death_sequence


;---------------------------------------------------------------------------------------
; in_system_jump_mass_locked - C=1 when J must not continue.
;---------------------------------------------------------------------------------------
in_system_jump_mass_locked:
        ldx #0
_isjml_ship_loop:
        lda FRIN,x
        beq _isjml_next_ship
        bmi _isjml_next_ship

        lda ship_pos_lo,x
        sta cur_pos_ptr
        lda ship_pos_hi,x
        sta cur_pos_ptr+1
        ldy #INWK_X_HI
        lda (cur_pos_ptr),y
        ldy #INWK_Y_HI
        ora (cur_pos_ptr),y
        ldy #INWK_Z_HI
        ora (cur_pos_ptr),y
        and #IN_SYSTEM_JUMP_SHIP_LOCK_MASK
        beq _isjml_locked

_isjml_next_ship:
        inx
        cpx #DYNAMIC_SHIP_SLOT_COUNT
        bcc _isjml_ship_loop

        lda planet_active
        beq _isjml_check_station
        jsr planet_distance_hi
        bcs _isjml_check_station        ; overflow means safely far away
        cmp #IN_SYSTEM_JUMP_PLANET_LOCK_HI+1
        bcc _isjml_locked

_isjml_check_sun:
        lda sun_active
        beq _isjml_check_station
        lda sun_x_hi
        ora sun_y_hi
        ora sun_z_hi
        and #IN_SYSTEM_JUMP_SHIP_LOCK_MASK
        beq _isjml_locked

_isjml_check_station:
        lda station_active
        beq _isjml_clear
        lda station_x_hi
        ora station_y_hi
        ora station_z_hi
        and #IN_SYSTEM_JUMP_STATION_LOCK_MASK
        bne _isjml_clear

_isjml_locked:
        sec
        rts

_isjml_clear:
        clc
        rts


;---------------------------------------------------------------------------------------
; update_cabin_temperature - original-shaped sun heat gate.
;
; Every 32 flight ticks, original Elite resets CABTMP to 30, skips sun heat in
; station safe space, then uses MAS2/MAS3-style distance from the sun. Our
; 16-bit position scale maps one original top-byte unit to hi bit 5, so the
; MAS2 "top bytes must be zero" gate becomes (x_hi|y_hi|z_hi)&$e0 == 0.
; Within that near zone, rebuild the original middle coordinate byte as
; hi_low5:lo_top3 before applying MAS3's x^2+y^2+z^2 high-byte heat curve.
;
; Returns C=1 for fatal overheat, C=0 otherwise.
;---------------------------------------------------------------------------------------
update_cabin_temperature:
        lda mcnt
        and #CABIN_TEMP_CHECK_MASK
        cmp #CABIN_TEMP_CHECK_PHASE
        beq _uct_check
        clc
        rts

_uct_check:
        lda station_safe_zone
        bne _uct_base
        lda sun_active
        beq _uct_base

        lda sun_x_hi
        ora sun_y_hi
        ora sun_z_hi
        and #CABIN_TEMP_FAR_MASK
        bne _uct_base

        jsr sun_heat_mas3
        eor #$ff
        adc #CABIN_TEMP_BASE            ; preserves MAS3 overflow carry
        sta cabin_temp_value
        php
        jsr cabin_temp_store_width
        plp
        bcc _uct_ok
        sec
        rts

_uct_base:
        lda #CABIN_TEMP_BASE
        sta cabin_temp_value
_uct_store_hot:
        jsr cabin_temp_store_width
_uct_ok:
        lda cabin_temp_value
        cmp #FUEL_SCOOP_TEMP_MIN
        bcc _uct_no_scoop
        jsr fuel_scoop_try
_uct_no_scoop:
        clc
        rts


sun_heat_mas3:
        lda sun_x_hi
        ldx sun_x_lo
        jsr sun_heat_scaled_axis
        jsr planet_square_unsigned_hi
        sta em_R

        lda sun_y_hi
        ldx sun_y_lo
        jsr sun_heat_scaled_axis
        jsr planet_square_unsigned_hi
        clc
        adc em_R
        bcs _shm_overflow
        sta em_R

        lda sun_z_hi
        ldx sun_z_lo
        jsr sun_heat_scaled_axis
        jsr planet_square_unsigned_hi
        clc
        adc em_R
        bcs _shm_overflow
        clc
        rts

_shm_overflow:
        lda #$ff
        sec
        rts


sun_heat_scaled_axis:
        and #$1f
        asl
        asl
        asl
        sta sun_heat_axis
        txa
        lsr
        lsr
        lsr
        lsr
        lsr
        ora sun_heat_axis
        rts


cabin_temp_store_width:
        lsr
        lsr
        cmp #DASH_GAUGE_W+1
        bcc _ctsw_store
        lda #DASH_GAUGE_W
_ctsw_store:
        sta dash_left_levels+3
        jmp redraw_ct_bar_if_visible


;---------------------------------------------------------------------------------------
; fuel_scoop_try - original-shaped solar fuel scooping.
;
; Called from the same 32-frame sun heat cadence as CABTMP. Original Elite only
; scoops when CABTMP >= 224 and fuel scoops are fitted, then adds roughly
; speed/8 tenths of a light year, capped at 7.0 ly, and shows "FUEL SCOOPS ON".
;---------------------------------------------------------------------------------------
fuel_scoop_try:
        lda commander_equipment_flags
        and #EQUIP_FUEL_SCOOPS
        beq _fst_done

        lda player_speed
        lsr
        lsr
        lsr                             ; amount = speed / 8, no low-speed floor
        clc
        adc commander_fuel_tenths
        cmp #FUEL_MAX_TENTHS+1
        bcc _fst_store
        lda #FUEL_MAX_TENTHS
_fst_store:
        sta commander_fuel_tenths
        jsr player_sync_fuel_gauge
        jmp flight_message_show_scoops
_fst_done:
        rts


;---------------------------------------------------------------------------------------
; cargo_scoop_update - collect nearby loose canisters/alloy plates.
;
; Original fuel scoops also scoop loose objects. This first resident pass keeps
; the object check deliberately compact: a scoopable object must be close to
; the player in all three axes, fuel scoops must be fitted, and the hold must
; have room for the carried commodity.
;---------------------------------------------------------------------------------------
cargo_scoop_update:
        lda commander_equipment_flags
        and #EQUIP_FUEL_SCOOPS
        beq _csu_done

        ldx #0
_csu_loop:
        lda FRIN,x
        cmp #SHIP_TYPE_CARGO
        beq _csu_candidate
        cmp #SHIP_TYPE_ALLOY
        bne _csu_next
_csu_candidate:
        lda ship_death_timer,x
        bne _csu_next
        stx cargo_slot
        jsr cargo_scoop_slot_in_range
        bcc _csu_next
        jsr cargo_scoop_collect_slot
        rts

_csu_next:
        inx
        cpx #DYNAMIC_SHIP_SLOT_COUNT
        bcc _csu_loop
_csu_done:
        rts


cargo_scoop_slot_in_range:
        ldx cargo_slot
        lda ship_pos_lo,x
        sta cur_pos_ptr
        lda ship_pos_hi,x
        sta cur_pos_ptr+1

        ldy #INWK_X_HI
        lda (cur_pos_ptr),y
        bne _cssir_no
        ldy #INWK_Y_HI
        lda (cur_pos_ptr),y
        bne _cssir_no
        ldy #INWK_Z_HI
        lda (cur_pos_ptr),y
        bne _cssir_no

        ldy #INWK_X_LO
        lda (cur_pos_ptr),y
        cmp #(CARGO_SCOOP_XY_MAX+1)
        bcs _cssir_no
        ldy #INWK_Y_LO
        lda (cur_pos_ptr),y
        cmp #(CARGO_SCOOP_XY_MAX+1)
        bcs _cssir_no
        ldy #INWK_Z_LO
        lda (cur_pos_ptr),y
        cmp #(CARGO_SCOOP_Z_MAX+1)
        bcs _cssir_no
        sec
        rts

_cssir_no:
        clc
        rts


cargo_scoop_collect_slot:
        ldx cargo_slot
        lda FRIN,x
        cmp #SHIP_TYPE_ALLOY
        bne _csc_canister
        lda #CARGO_ITEM_ALLOYS
        bra _csc_have_item

_csc_canister:
        lda ship_cargo_type,x
        cmp #COMMANDER_CARGO_SLOTS
        bcc _csc_have_item
        lda #0
_csc_have_item:
        sta cargo_item_index
        jsr cargo_one_unit_fits
        bcc _csc_full

        ldx cargo_item_index
        inc commander_cargo,x
        ldx cargo_slot
        jsr despawn_ship
        jmp flight_message_show_cargo_scooped

_csc_full:
        jmp flight_message_show_cargo_full


cargo_one_unit_fits:
        ldx cargo_item_index
        cpx #CARGO_TONNE_ITEM_COUNT
        bcs _couf_special

        jsr cargo_compute_hold_used
        lda cargo_hold_used
        cmp commander_cargo_capacity
        bcc _couf_yes
        clc
        rts

_couf_special:
        lda commander_cargo,x
        cmp #199
        bcc _couf_yes
        clc
        rts

_couf_yes:
        sec
        rts


cargo_compute_hold_used:
        lda #0
        sta cargo_hold_used
        ldx #0
_cchu_loop:
        lda cargo_hold_used
        clc
        adc commander_cargo,x
        sta cargo_hold_used
        inx
        cpx #CARGO_TONNE_ITEM_COUNT
        bcc _cchu_loop
        rts


cargo_assign_random_to_slot:
        stx cargo_slot
        jsr encounter_random
        and #$0f
        tax
        lda cargo_random_goods,x
        ldx cargo_slot
        sta ship_cargo_type,x
        rts


cargo_maybe_drop_from_dead_slot:
        stx cargo_slot
        lda FRIN,x
        sta cargo_source_type
        cmp #SHIP_TYPE_COBRA
        bcc _cmdfds_no
        cmp #SHIP_TYPE_COUGAR
        bcs _cmdfds_no

        jsr encounter_random
        and #1
        bne _cmdfds_no

        ldx cargo_slot
        lda ship_pos_lo,x
        sta cur_pos_ptr
        lda ship_pos_hi,x
        sta cur_pos_ptr+1
        ldy #8
_cmdfds_save:
        lda (cur_pos_ptr),y
        sta cargo_saved_pos,y
        dey
        bpl _cmdfds_save

        ldx cargo_slot
        lda #SHIP_TYPE_CARGO
        jsr spawn_ship

        ldx cargo_slot
        lda ship_pos_lo,x
        sta cur_pos_ptr
        lda ship_pos_hi,x
        sta cur_pos_ptr+1
        ldy #8
_cmdfds_restore:
        lda cargo_saved_pos,y
        sta (cur_pos_ptr),y
        dey
        bpl _cmdfds_restore

        ldx cargo_slot
        lda cargo_source_type
        cmp #SHIP_TYPE_THARGON
        bne _cmdfds_random
        lda #CARGO_ITEM_ALIEN_ITEMS
        sta ship_cargo_type,x
        sec
        rts

_cmdfds_random:
        jsr cargo_assign_random_to_slot
        sec
        rts

_cmdfds_no:
        clc
        rts


cargo_random_goods:
        .byte 0, 1, 2, 3, 4, 5, 6, 7
        .byte 8, 9, 10, 11, 12, 0, 4, 9


;---------------------------------------------------------------------------------------
; launch_tunnel_animation - cockpit launch-slot transition.
;
; This is a lightweight first pass at upstream LAUN's "leaving the station"
; feeling: keep the normal cockpit/dashboard visible, draw nested Coriolis-slot
; rectangles into the flight viewport, and expand them slowly until the opening
; fills the view. The full flight renderer is still blocked here, so planets,
; ships, and the "Front View" label only appear after we are clear of the
; station mouth. Static stars are revealed through the growing aperture; the
; front reticle and engine drone stay live during launch.
;---------------------------------------------------------------------------------------
.if 0   ; moved to OVLFX (src/overlays/flight_fx.asm)
launch_tunnel_animation:
        lda #1
        sta launch_tunnel_show_stars
        lda #0
        sta launch_tunnel_start_frame
        lda #LAUNCH_TUNNEL_FRAMES
        sta launch_tunnel_end_frame
        bra launch_tunnel_animation_core


;---------------------------------------------------------------------------------------
; dock_tunnel_animation - reuse the LAUN-style station tunnel when docking.
;
; The original successful dock calls LAUN before entering BAY. During docking
; the player is moving into the station, so suppress the static star aperture
; used by launch and draw only the station-mouth geometry.
;---------------------------------------------------------------------------------------
dock_tunnel_animation:
        lda #0
        sta launch_tunnel_show_stars
        lda #DOCK_TUNNEL_START_FRAME
        sta launch_tunnel_start_frame
        lda #DOCK_TUNNEL_END_FRAME
        sta launch_tunnel_end_frame

launch_tunnel_animation_core:
        lda launch_tunnel_start_frame
        sta launch_tunnel_frame
_lta_loop:
        jsr cockpit_select_back_buffer

        lda #0
        jsr clear_bitmap_viewport

        lda #1
        sta plot_clip_enabled
        lda #0
        sta plot_clip_left_hi
        sta plot_clip_left_lo
        lda #COBRA_VP_TOP
        sta plot_clip_top
        lda #COBRA_VP_BOT
        sta plot_clip_bot
        lda #COBRA_VP_RIGHT_HI
        sta plot_clip_right_hi
        lda #COBRA_VP_RIGHT_LO
        sta plot_clip_right_lo

        jsr launch_tunnel_draw_frame
        lda launch_tunnel_show_stars
        beq _lta_skip_static_stars
        jsr launch_tunnel_plot_static_stars
_lta_skip_static_stars:
        jsr launch_tunnel_set_viewport_clip
        jsr launch_tunnel_draw_frame     ; restroke the bay frame above stars
        jsr draw_crosshair

        lda #0
        sta plot_clip_enabled
        jsr draw_cockpit_border
        jsr redraw_sp_bar
        jsr audio_update_frame
        jsr engine_update
        jsr wait_vblank
        jsr cockpit_flip_buffers

        jsr lt_advance_progress
        lda launch_tunnel_frame
        cmp launch_tunnel_end_frame
        bcc _lta_loop
        rts


launch_tunnel_set_viewport_clip:
        lda #1
        sta plot_clip_enabled
        lda #0
        sta plot_clip_left_hi
        sta plot_clip_left_lo
        lda #COBRA_VP_TOP
        sta plot_clip_top
        lda #COBRA_VP_BOT
        sta plot_clip_bot
        lda #COBRA_VP_RIGHT_HI
        sta plot_clip_right_hi
        lda #COBRA_VP_RIGHT_LO
        sta plot_clip_right_lo
        rts


launch_tunnel_set_inner_clip:
        lda #1
        sta plot_clip_enabled
        lda lt_left_hi
        sta plot_clip_left_hi
        lda lt_left_lo
        sta plot_clip_left_lo
        lda lt_top
        sta plot_clip_top
        lda lt_bottom
        cmp #COBRA_VP_BOT-1
        bcc _ltsic_inc_bot
        lda #COBRA_VP_BOT
        bra _ltsic_store_bot
_ltsic_inc_bot:
        clc
        adc #1
_ltsic_store_bot:
        sta plot_clip_bot
        lda lt_right_hi
        sta plot_clip_right_hi
        lda lt_right_lo
        cmp #COBRA_VP_RIGHT_LO-1
        bcc _ltsic_inc_right
        lda #COBRA_VP_RIGHT_LO
        bra _ltsic_store_right
_ltsic_inc_right:
        clc
        adc #1
_ltsic_store_right:
        sta plot_clip_right_lo
        rts


launch_tunnel_plot_static_stars:
        jsr launch_tunnel_set_inner_clip

        ; update_and_plot_stars already has the plotting, colour, viewport
        ; bounds, and optional planet-occlusion path we want. Hold all motion
        ; at zero for this transition so the stars act like a fixed backdrop
        ; seen through the expanding station mouth.
        lda player_speed
        sta lt_saved_speed
        lda #0
        sta player_speed
        sta planet_occludes_stars

        jsr update_and_plot_stars

        lda lt_saved_speed
        sta player_speed
        rts


lt_advance_progress:
        ; Start briskly, then accelerate like the ship is
        ; clearing the bay under power. launch_tunnel_frame is now a progress
        ; accumulator, not a literal frame count.
        lda launch_tunnel_frame
        cmp #64
        bcs _ltap_fast
        cmp #32
        bcs _ltap_medium
        lda #3
        bra _ltap_add
_ltap_medium:
        lda #5
        bra _ltap_add
_ltap_fast:
        lda #7
_ltap_add:
        clc
        adc launch_tunnel_frame
        sta launch_tunnel_frame
        rts


launch_tunnel_draw_frame:
        lda launch_tunnel_frame
        asl
        sta lt_xexp
        lda launch_tunnel_frame
        lsr
        sta lt_yexp

        lda #74
        sta lt_base_left_lo
        lda #0
        sta lt_base_left_hi
        lda #246
        sta lt_base_right_lo
        lda #0
        sta lt_base_right_hi
        lda #28
        sta lt_base_top
        lda #124
        sta lt_base_bottom
        jsr lt_compute_box
        jsr lt_draw_rect
        jsr lt_save_prev

        lda #98
        sta lt_base_left_lo
        lda #0
        sta lt_base_left_hi
        lda #222
        sta lt_base_right_lo
        lda #0
        sta lt_base_right_hi
        lda #38
        sta lt_base_top
        lda #114
        sta lt_base_bottom
        jsr lt_compute_box
        jsr lt_draw_rect
        jsr lt_draw_connectors_to_prev
        jsr lt_save_prev

        lda #122
        sta lt_base_left_lo
        lda #0
        sta lt_base_left_hi
        lda #198
        sta lt_base_right_lo
        lda #0
        sta lt_base_right_hi
        lda #48
        sta lt_base_top
        lda #104
        sta lt_base_bottom
        jsr lt_compute_box
        jsr lt_draw_rect
        jsr lt_draw_connectors_to_prev
        jsr lt_save_prev

        lda #138
        sta lt_base_left_lo
        lda #0
        sta lt_base_left_hi
        lda #182
        sta lt_base_right_lo
        lda #0
        sta lt_base_right_hi
        lda #56
        sta lt_base_top
        lda #96
        sta lt_base_bottom
        jsr lt_compute_box
        jsr lt_draw_rect
        jsr lt_draw_connectors_to_prev
        jsr lt_save_prev

        lda #150
        sta lt_base_left_lo
        lda #0
        sta lt_base_left_hi
        lda #170
        sta lt_base_right_lo
        lda #0
        sta lt_base_right_hi
        lda #64
        sta lt_base_top
        lda #88
        sta lt_base_bottom
        jsr lt_compute_box
        jsr lt_draw_rect
        jmp lt_draw_connectors_to_prev


lt_compute_box:
        ; left = max(0, base_left - xexp)
        sec
        lda lt_base_left_lo
        sbc lt_xexp
        sta lt_left_lo
        lda lt_base_left_hi
        sbc #0
        bpl _lt_left_ok
        lda #0
        sta lt_left_lo
        sta lt_left_hi
        bra _lt_right
_lt_left_ok:
        sta lt_left_hi

_lt_right:
        ; right = min(319, base_right + xexp)
        clc
        lda lt_base_right_lo
        adc lt_xexp
        sta lt_right_lo
        lda lt_base_right_hi
        adc #0
        sta lt_right_hi
        beq _lt_right_ok
        cmp #COBRA_VP_RIGHT_HI
        bne _lt_right_clamp
        lda lt_right_lo
        cmp #COBRA_VP_RIGHT_LO
        bcc _lt_top
_lt_right_clamp:
        lda #COBRA_VP_RIGHT_LO-1
        sta lt_right_lo
        lda #COBRA_VP_RIGHT_HI
        sta lt_right_hi
        bra _lt_top
_lt_right_ok:

_lt_top:
        ; top = max(viewport top, base_top - yexp)
        sec
        lda lt_base_top
        sbc lt_yexp
        bcc _lt_top_clamp
        cmp #COBRA_VP_TOP
        bcs _lt_top_ok
_lt_top_clamp:
        lda #COBRA_VP_TOP
_lt_top_ok:
        sta lt_top

        ; bottom = min(viewport bottom - 1, base_bottom + yexp)
        clc
        lda lt_base_bottom
        adc lt_yexp
        bcs _lt_bottom_clamp
        cmp #COBRA_VP_BOT
        bcc _lt_bottom_ok
_lt_bottom_clamp:
        lda #COBRA_VP_BOT-1
_lt_bottom_ok:
        sta lt_bottom
        rts


lt_draw_rect:
        ; top edge
        lda lt_left_lo
        sta line_x0
        lda lt_left_hi
        sta line_x0+1
        lda lt_right_lo
        sta line_x1
        lda lt_right_hi
        sta line_x1+1
        lda lt_top
        sta line_y0
        sta line_y1
        jsr lt_draw_line

        ; bottom edge
        lda lt_bottom
        sta line_y0
        sta line_y1
        jsr lt_draw_line

        ; left edge
        lda lt_left_lo
        sta line_x0
        sta line_x1
        lda lt_left_hi
        sta line_x0+1
        sta line_x1+1
        lda lt_top
        sta line_y0
        lda lt_bottom
        sta line_y1
        jsr lt_draw_line

        ; right edge
        lda lt_right_lo
        sta line_x0
        sta line_x1
        lda lt_right_hi
        sta line_x0+1
        sta line_x1+1
        lda lt_top
        sta line_y0
        lda lt_bottom
        sta line_y1
        jmp lt_draw_line


lt_draw_connectors_to_prev:
        ; upper-left connector
        lda lt_left_lo
        sta line_x0
        lda lt_left_hi
        sta line_x0+1
        lda lt_top
        sta line_y0
        lda lt_prev_left_lo
        sta line_x1
        lda lt_prev_left_hi
        sta line_x1+1
        lda lt_prev_top
        sta line_y1
        jsr lt_draw_line

        ; upper-right connector
        lda lt_right_lo
        sta line_x0
        lda lt_right_hi
        sta line_x0+1
        lda lt_top
        sta line_y0
        lda lt_prev_right_lo
        sta line_x1
        lda lt_prev_right_hi
        sta line_x1+1
        lda lt_prev_top
        sta line_y1
        jsr lt_draw_line

        ; lower-left connector
        lda lt_left_lo
        sta line_x0
        lda lt_left_hi
        sta line_x0+1
        lda lt_bottom
        sta line_y0
        lda lt_prev_left_lo
        sta line_x1
        lda lt_prev_left_hi
        sta line_x1+1
        lda lt_prev_bottom
        sta line_y1
        jsr lt_draw_line

        ; lower-right connector
        lda lt_right_lo
        sta line_x0
        lda lt_right_hi
        sta line_x0+1
        lda lt_bottom
        sta line_y0
        lda lt_prev_right_lo
        sta line_x1
        lda lt_prev_right_hi
        sta line_x1+1
        lda lt_prev_bottom
        sta line_y1
        jmp lt_draw_line


lt_save_prev:
        lda lt_left_lo
        sta lt_prev_left_lo
        lda lt_left_hi
        sta lt_prev_left_hi
        lda lt_right_lo
        sta lt_prev_right_lo
        lda lt_right_hi
        sta lt_prev_right_hi
        lda lt_top
        sta lt_prev_top
        lda lt_bottom
        sta lt_prev_bottom
        rts


lt_draw_line:
        lda #STATION_COLOR
        sta line_col
        jmp draw_line
.endif


launch_tunnel_frame: .byte 0
launch_tunnel_show_stars: .byte 1
launch_tunnel_start_frame:.byte 0
launch_tunnel_end_frame:.byte LAUNCH_TUNNEL_FRAMES
lt_xexp:             .byte 0
lt_yexp:             .byte 0
lt_base_left_lo:     .byte 0
lt_base_left_hi:     .byte 0
lt_base_right_lo:    .byte 0
lt_base_right_hi:    .byte 0
lt_base_top:         .byte 0
lt_base_bottom:      .byte 0
lt_left_lo:          .byte 0
lt_left_hi:          .byte 0
lt_right_lo:         .byte 0
lt_right_hi:         .byte 0
lt_top:              .byte 0
lt_bottom:           .byte 0
lt_prev_left_lo:     .byte 0
lt_prev_left_hi:     .byte 0
lt_prev_right_lo:    .byte 0
lt_prev_right_hi:    .byte 0
lt_prev_top:         .byte 0
lt_prev_bottom:      .byte 0
lt_saved_speed:      .byte 0
hyp_countdown:       .byte 0
hyp_count_row:       .byte 0
hyp_label_row:       .byte 0
hyp_delay:           .byte 0
hyp_tunnel_frame:    .byte 0
hyp_streak_slot:     .byte 0
hyp_streak_dir_tmp:  .byte 0
hyp_streak_head_stage:.byte 0
hyp_streak_seed:     .byte $5a
hyp_streak_dir:      .fill HYPERSPACE_STREAK_COUNT, 0
hyp_streak_age:      .fill HYPERSPACE_STREAK_COUNT, 0
hyp_streak_speed:    .fill HYPERSPACE_STREAK_COUNT, 0
hyp_jump_distance_lo:.byte 0
hyp_jump_distance_hi:.byte 0
jump_saved_speed:    .byte 0
jump_ticks:          .byte 0
psb_damage:          .byte 0
psb_tmp:             .byte 0
cargo_slot:          .byte 0
cargo_item_index:    .byte 0
cargo_hold_used:     .byte 0
cargo_source_type:   .byte 0
cargo_saved_pos:     .fill 9, 0
player_front_shield: .byte $ff
player_aft_shield:   .byte $ff
player_energy:       .byte $ff
flight_message_timer:.byte 0
flight_message_visible:.byte 0
flight_message_ptr: .word energy_low_text
missile_state:      .byte MISSILE_STATE_NONE
missile_target_slot:.byte MISSILE_NO_TARGET
missile_slot:       .byte 0
missile_ai:         .byte 0
missile_tmp_target: .byte 0
missile_any_destroyed:.byte 0
missile_axis_y:     .byte 0
missile_axis_lo:    .byte 0
missile_axis_hi:    .byte 0
missile_axis_sgn:   .byte 0
missile_target_lo:  .byte 0
missile_target_hi:  .byte 0
missile_target_sgn: .byte 0
ecm_timer:          .byte 0
cabin_temp_value:   .byte CABIN_TEMP_BASE
sun_heat_axis:       .byte 0

;---------------------------------------------------------------------------------------
; player_station_bump_sequence - low-speed bad station contact.
;
; Original Elite routes slow failed docking contact through OOPS and EXNO3:
; knock speed down, make a collision noise, and apply shield damage instead
; of immediately killing the player. OOPS drains the forward shield first;
; any leftover damage spills into the energy banks, and an energy underflow
; jumps to DEATH. This routine returns C=1 when that death handoff is needed.
;---------------------------------------------------------------------------------------
player_station_bump_sequence:
        lda #1
        sta player_speed
        lda #1                          ; shield/collision screech
        jsr audio_play

        lda #STATION_BUMP_DAMAGE
        sta psb_damage
        jmp player_apply_front_damage


;---------------------------------------------------------------------------------------
; player_apply_front_damage / player_apply_aft_damage / player_apply_energy_damage
;
; Original OOPS keeps hidden 0..255 FSH, ASH and ENERGY values. Shield damage
; lands in FSH/ASH first; only the amount that overflows a depleted shield is
; subtracted from ENERGY. ENERGY is rendered as four visible banks, so a small
; hidden-energy drop can move the fourth bank while the upper banks stay full.
;
; Input:  psb_damage = damage amount.
; Output: C=0 survived, C=1 energy exhausted.
;---------------------------------------------------------------------------------------
player_apply_front_damage:
        lda player_front_shield
        cmp psb_damage
        bcc _pafd_spill
        sec
        sbc psb_damage
        sta player_front_shield
        jsr player_sync_front_shield
        clc
        rts

_pafd_spill:
        sta psb_tmp                     ; old shield value
        lda #0
        sta player_front_shield
        jsr player_sync_front_shield
        sec
        lda psb_damage
        sbc psb_tmp
        sta psb_damage
        jmp player_apply_energy_damage


player_apply_aft_damage:
        lda player_aft_shield
        cmp psb_damage
        bcc _paad_spill
        sec
        sbc psb_damage
        sta player_aft_shield
        jsr player_sync_aft_shield
        clc
        rts

_paad_spill:
        sta psb_tmp                     ; old shield value
        lda #0
        sta player_aft_shield
        jsr player_sync_aft_shield
        sec
        lda psb_damage
        sbc psb_tmp
        sta psb_damage
        jmp player_apply_energy_damage


player_apply_energy_damage:
        lda psb_damage
        beq _paed_survived
        lda player_energy
        cmp psb_damage
        beq _paed_exhausted
        bcc _paed_exhausted
        sec
        sbc psb_damage
        sta player_energy
        jsr player_sync_energy_banks
_paed_survived:
        clc
        rts

_paed_exhausted:
        lda #0
        sta player_energy
        jsr player_sync_energy_banks
        sec
        rts


;---------------------------------------------------------------------------------------
; player_apply_laser_hit - hostile-ship laser strike against the player.
;
; Apply ENEMY_FIRE_DAMAGE through OOPS-shaped shield/energy state. Sets
; enemy_kill_pending if the hit drains all energy; animate_cobra resolves the
; actual death sequence on the next iteration so we never tear out of the
; active tactics loop.
;---------------------------------------------------------------------------------------
player_apply_laser_hit:
        lda #1                          ; shield/laser-hit screech
        jsr audio_play

        lda #DAMAGE_BORDER_FLASH_FRAMES
        sta damage_border_flash         ; light up the screen border red

        lda #ENEMY_FIRE_DAMAGE
        sta psb_damage
        lda enemy_laser_rear_hit
        bne _palh_aft
        jsr player_apply_front_damage
        bra _palh_check_death
_palh_aft:
        jsr player_apply_aft_damage
_palh_check_death:
        bcc _palh_done                  ; survived
        lda #1
        sta enemy_kill_pending          ; energy banks exhausted -> death pending
_palh_done:
        rts


;---------------------------------------------------------------------------------------
; player_apply_missile_hit - enemy missile strike against the player.
;
; Upstream hostile missiles call OOPS with damage 250 on impact. That nearly
; wipes a full shield and spills through to ENERGY if the shield is already
; weak, but still goes through the normal delayed death handoff.
;---------------------------------------------------------------------------------------
player_apply_missile_hit:
        lda #1                          ; shield/impact screech
        jsr audio_play

        lda #DAMAGE_BORDER_FLASH_FRAMES
        sta damage_border_flash

        lda #MISSILE_IMPACT_DAMAGE
        sta psb_damage
        lda enemy_laser_rear_hit
        bne _pamh_aft
        jsr player_apply_front_damage
        bra _pamh_check_death
_pamh_aft:
        jsr player_apply_aft_damage
_pamh_check_death:
        bcc _pamh_done
        lda #1
        sta enemy_kill_pending
_pamh_done:
        rts


;---------------------------------------------------------------------------------------
; player_update_defence_recharge - original shield/energy maintenance.
;
; Every eight main-loop ticks, original Elite:
;   * if ENERGY has bit 7 set, spends energy through SHD to recharge AS then FS
;   * absorbs radiation back into ENERGY by ENGY+1, saturating at $ff
;
; Energy units are not buyable yet, so ENGY is effectively zero and absorption
; is +1. The absorption leg is suppressed while the laser is visibly firing;
; firing itself drains one energy unit through player_drain_laser_energy.
;---------------------------------------------------------------------------------------
player_update_defence_recharge:
        jsr flight_message_tick
        jsr player_check_energy_low

        lda mcnt
        and #DEFENCE_RECHARGE_MASK
        beq _pudr_do
        rts

_pudr_do:
        lda player_energy
        bpl _pudr_absorb

        lda player_aft_shield
        cmp #$ff
        beq _pudr_front
        inc player_aft_shield
        jsr player_drain_energy_one
        jsr player_sync_aft_shield

_pudr_front:
        lda player_front_shield
        cmp #$ff
        beq _pudr_absorb
        inc player_front_shield
        jsr player_drain_energy_one
        jsr player_sync_front_shield

_pudr_absorb:
        lda cb_fire_flash
        bne _pudr_sync_energy
        lda player_energy
        cmp #$ff
        beq _pudr_sync_energy
        clc
        adc #1
        bcc _pudr_store_energy
        lda #$ff
_pudr_store_energy:
        sta player_energy

_pudr_sync_energy:
        jmp player_sync_energy_banks


player_drain_laser_energy:
        jsr player_drain_energy_one
        jmp player_sync_energy_banks


player_drain_energy_one:
        lda player_energy
        beq _pdeo_done
        dec player_energy
        bne _pdeo_done
        inc player_energy               ; DENGY keeps ENERGY from sticking at 0
_pdeo_done:
        rts


player_check_energy_low:
        lda mcnt
        and #ENERGY_LOW_CHECK_MASK
        cmp #ENERGY_LOW_CHECK_PHASE
        bne _pcel_done
        lda player_energy
        cmp #ENERGY_LOW_THRESHOLD+1
        bcs _pcel_done
        lda flight_message_timer
        bne _pcel_set_timer
        lda #5                          ; short warning beep, like MESS token
        jsr audio_play
_pcel_set_timer:
        lda #<energy_low_text
        sta flight_message_ptr
        lda #>energy_low_text
        sta flight_message_ptr+1
        lda #FLIGHT_MESSAGE_FRAMES
        sta flight_message_timer
_pcel_done:
        rts


flight_message_tick:
        lda flight_message_timer
        beq _fmt_done
        dec flight_message_timer
_fmt_done:
        rts


flight_message_render:
        lda hyp_countdown
        bne _fmr_done
        bit qq12
        bmi _fmr_done
        lda qq11
        cmp #VIEW_SPACE
        bne _fmr_done
        lda flight_message_timer
        beq _fmr_clear

        lda flight_message_ptr
        sta str_ptr
        lda flight_message_ptr+1
        sta str_ptr+1
        lda #16
        sta str_row
        lda #15
        sta str_col
        lda #$01
        sta str_color
        jsr draw_petscii_string
        lda #1
        sta flight_message_visible
        rts

_fmr_clear:
        lda flight_message_visible
        beq _fmr_done
        lda #0
        sta flight_message_visible
        lda #<energy_low_blank_text
        sta str_ptr
        lda #>energy_low_blank_text
        sta str_ptr+1
        lda #16
        sta str_row
        lda #15
        sta str_col
        lda #$01
        sta str_color
        jmp draw_petscii_string

_fmr_done:
        rts


player_sync_front_shield:
        lda player_front_shield
        jsr player_scale_255_to_gauge
        sta dash_left_levels
        jmp redraw_fs_bar_if_visible


player_sync_aft_shield:
        lda player_aft_shield
        jsr player_scale_255_to_gauge
        sta dash_left_levels+1
        jmp redraw_as_bar_if_visible


player_sync_fuel_gauge_state:
        lda commander_fuel_tenths
        cmp #FUEL_MAX_TENTHS+1
        bcc _psfg_input_ok
        lda #FUEL_MAX_TENTHS
_psfg_input_ok:
        sta psb_tmp
        lda #0
        sta psb_damage                  ; reused here as fuel gauge width

_psfg_loop:
        lda psb_tmp
        cmp #7
        bcc _psfg_remainder
        sec
        sbc #7
        sta psb_tmp
        lda psb_damage
        clc
        adc #5
        sta psb_damage
        bra _psfg_loop

_psfg_remainder:
        tax
        lda fuel_gauge_remainder_widths,x
        clc
        adc psb_damage
        cmp #DASH_GAUGE_W+1
        bcc _psfg_store
        lda #DASH_GAUGE_W
_psfg_store:
        sta dash_left_levels+2
        rts


player_sync_fuel_gauge:
        jsr player_sync_fuel_gauge_state
        jmp redraw_fu_bar_if_visible


player_sync_energy_banks:
        ldx #3
        lda #0
_pseb_clear:
        sta dash_right_levels,x
        inx
        cpx #7
        bne _pseb_clear

        lda player_energy
        lsr
        lsr
        sta psb_tmp                     ; ENERGY / 4, original DIALS Part 3 Q
        ldx #6                          ; fill bottom bank first
_pseb_loop:
        lda psb_tmp
        beq _pseb_done
        cmp #16
        bcc _pseb_partial
        lda #16
        sta psb_damage
        lda psb_tmp
        sec
        sbc #16
        sta psb_tmp
        bra _pseb_store
_pseb_partial:
        sta psb_damage
        lda #0
        sta psb_tmp
_pseb_store:
        ldy psb_damage
        lda energy_bank_widths,y
        sta dash_right_levels,x
        dex
        cpx #2
        bne _pseb_loop
_pseb_done:
        jmp redraw_energy_bars_if_visible


player_scale_255_to_gauge:
        sta psb_tmp
        ldx #0
_pstg_loop:
        lda psb_tmp
        cmp #5
        bcc _pstg_done
        sec
        sbc #5
        sta psb_tmp
        inx
        cpx #DASH_GAUGE_W
        bcc _pstg_loop
        ldx #DASH_GAUGE_W
_pstg_done:
        txa
        rts


player_reset_defence_state:
        lda #$ff
        sta player_front_shield
        sta player_aft_shield
        sta player_energy
        lda #0
        sta flight_message_timer
        sta flight_message_visible
        lda #DASH_GAUGE_W
        sta dash_left_levels
        sta dash_left_levels+1
        ldx #3
_prds_energy:
        sta dash_right_levels,x
        inx
        cpx #7
        bne _prds_energy
        rts


energy_bank_widths:
        .byte 0, 3, 6, 10, 13, 16, 20, 23, 26
        .byte 30, 33, 36, 40, 43, 46, DASH_GAUGE_W, DASH_GAUGE_W

fuel_gauge_remainder_widths:
        .byte 0, 0, 1, 2, 2, 3, 4

;---------------------------------------------------------------------------------------
; Damage redraw wrappers. The shield/energy state must keep changing while an
; in-flight information page is up, but the cockpit bitmap is hidden there.
; Only repaint dashboard widgets when the active page is the live space view;
; returning to space runs setup_cockpit_chrome, which redraws the whole panel
; from the current dash_*_levels state.
;---------------------------------------------------------------------------------------
cockpit_damage_redraw_visible:
        bit qq12
        bmi _cdr_hidden
        lda qq11
        cmp #VIEW_SPACE
        bne _cdr_hidden
        sec
        rts
_cdr_hidden:
        clc
        rts

redraw_fs_bar_if_visible:
        ldx #0
        bra redraw_left_bar_if_visible

redraw_as_bar_if_visible:
        ldx #1
        bra redraw_left_bar_if_visible

redraw_fu_bar_if_visible:
        ldx #2
        bra redraw_left_bar_if_visible

redraw_ct_bar_if_visible:
        ldx #3

redraw_left_bar_if_visible:
        jsr cockpit_damage_redraw_visible
        bcc _rdc_done
        jmp redraw_shield_bar
_rdc_done:
        rts

redraw_energy_bars_if_visible:
        jsr cockpit_damage_redraw_visible
        bcc _rde_done
        jmp redraw_energy_bars
_rde_done:
        rts

;---------------------------------------------------------------------------------------
; decay_enemy_laser_visibility - full-screen pages do not draw enemy laser
; lines, but their short visible-shot counters should still age so a stale
; shot does not appear when returning to the cockpit.
;---------------------------------------------------------------------------------------
decay_enemy_laser_visibility:
        ldx #0
_delv_loop:
        lda ship_fire_visible,x
        beq _delv_next
        dec ship_fire_visible,x
_delv_next:
        inx
        cpx #SHIP_LUT_COUNT
        bcc _delv_loop
        rts

enemy_kill_pending: .byte 0
enemy_laser_rear_hit:.byte 0
damage_border_flash: .byte 0


;---------------------------------------------------------------------------------------
; damage_border_update - per-frame BORDERCOL refresh for the laser/bump flash.
;
; Called once per main-loop iteration. While damage_border_flash > 0, paint
; the border red and decrement the counter. When the counter is 0, force the
; border back to black so a single hit produces a brief, self-clearing flash.
; Triggered by player_apply_laser_hit (and any future damage source) writing
; DAMAGE_BORDER_FLASH_FRAMES into damage_border_flash.
;---------------------------------------------------------------------------------------
damage_border_update:
        lda damage_border_flash
        beq _dbu_clear
        dec damage_border_flash
        lda #DAMAGE_BORDER_COLOR
        sta BORDERCOL
        rts
_dbu_clear:
        lda #0
        sta BORDERCOL
        rts

;---------------------------------------------------------------------------------------
; player_dock_sequence - first-pass DOENTRY/BAY transition after a valid dock.
;
; Upstream successful docking enters GOIN -> DOENTRY -> BAY: stop docking music,
; reset flight state, show LAUN's docking tunnel, recharge, then fake an F8
; Status keypress. DOENTRY calls the same LAUN tunnel used by launch, so this
; port reuses the tunnel geometry before clearing the flight bubble. The
; docking variant hides stars because the view is now inside the station mouth.
;---------------------------------------------------------------------------------------
player_dock_sequence:
        jsr engine_stop

        lda #0
        sta player_speed
        sta cb_roll_rate
        sta cb_pitch_rate
        sta cb_pitch_rate_hi
        sta cb_fire_cd
        sta cb_fire_flash
        sta planet_active
        sta sun_active
        sta station_active
        sta station_safe_zone
        sta station_hostile
        sta compass_target_is_station
        sta hyp_countdown
        sta enemy_kill_pending
        sta enemy_laser_rear_hit
        sta damage_border_flash
        sta flight_message_timer
        sta flight_message_visible
        sta missile_state
        sta ecm_timer
        lda #MISSILE_NO_TARGET
        sta missile_target_slot

        ; Clear the active slots; launch will rebuild the bubble.
        jsr clear_all_ship_slots

        jsr dock_tunnel_animation
        jsr engine_stop

        ; DOENTRY recharges shields and energy before returning to BAY.
        jsr player_reset_defence_state

        jsr bay_init
        jmp show_status_screen


;---------------------------------------------------------------------------------------
; player_death_sequence - first-pass upstream-shaped DEATH flow.
;
; Original Elite's DEATH routine hides the dashboard, prints GAME OVER, spawns
; a small debris cloud, runs the normal flight loop for the timed animation,
; then restarts through the title/load-commander path. This routine keeps that
; control-flow shape: a full-screen death view, drifting debris, wait for a
; key, then animate_cobra returns with GAME_EXIT_TITLE.
;---------------------------------------------------------------------------------------
.if 0   ; moved to OVLFX (src/overlays/flight_fx.asm)
player_death_sequence:
        jsr engine_stop
        lda #3
        jsr audio_play                  ; upstream EXNO3 death/collision boom

        lda #VIEW_DEATH
        sta qq11
        lda #0
        sta qq12
        sta cb_current_view
        sta hyp_countdown

        lda #0
        sta cb_visible_page
        sta cb_draw_page
        lda #`CHAR_DATA
        sta bitmap_draw_bank
        jsr init_bitmap
        lda #0
        jsr clear_bitmap

        DRAWSTR death_game_over_text, 12, 15, $01
        jsr death_setup_scene
        lda #DEATH_ANIM_FRAMES
        sta death_timer

_pds_loop:
        jsr mveit_advance               ; normal M% movement for debris objects
        lda #0
        jsr clear_bitmap
        jsr death_set_full_clip
        jsr update_and_plot_stars       ; nWq-style stardust backdrop

        ldx #0
_pds_render_loop:
        lda FRIN,x
        beq _pds_render_done
        stx ac_xsav
        lda #$01                        ; original death debris is white
        sta cb_color
        jsr render_one_ship
        ldx ac_xsav
        inx
        bra _pds_render_loop
_pds_render_done:
        jsr audio_update_frame
        jsr wait_vblank
        dec death_timer
        bne _pds_loop

        ; Require a fresh key after the animation, just like the title path
        ; drains old input before accepting Y/N.
        lda #0
        sta $D610
        sta $D610
        sta $D610
_pds_wait_key:
        jsr audio_update_frame
        jsr wait_vblank
        lda $D610
        beq _pds_wait_key
        lda #0
        sta $D610
        sta plot_clip_enabled
        sta qq12
        lda #GAME_EXIT_TITLE
        sta game_exit_reason
        rts


death_set_full_clip:
        lda #1
        sta plot_clip_enabled
        lda #0
        sta plot_clip_top
        lda #200
        sta plot_clip_bot
        lda #>320
        sta plot_clip_right_hi
        lda #<320
        sta plot_clip_right_lo
        rts


death_setup_scene:
        ; Original DEATH calls RES2, nWq, then fills the first five FRIN
        ; slots with cargo canisters/alloy plates before running the normal
        ; flight loop. Keep the same shape here: disable celestials, seed
        ; fresh stars, and reuse the slot-driven MVEIT/render pipeline.
        lda #0
        sta player_speed
        sta cb_roll_rate
        sta cb_pitch_rate
        sta cb_pitch_rate_hi
        sta cb_fire_cd
        sta cb_fire_flash
        sta planet_active
        sta sun_active
        sta station_active
        sta station_safe_zone
        sta station_hostile
        sta compass_target_is_station
        sta planet_occludes_stars
        sta enemy_kill_pending
        sta enemy_laser_rear_hit
        sta damage_border_flash
        sta flight_message_timer
        sta flight_message_visible
        sta missile_state
        sta ecm_timer
        sta mcnt
        lda #MISSILE_NO_TARGET
        sta missile_target_slot

        jsr clear_all_ship_slots

        ldx #0
_dss_loop:
        stx death_idx
        jsr death_setup_debris_slot
        ldx death_idx
        inx
        cpx #DEATH_DEBRIS_COUNT
        bcc _dss_loop

        lda #0
        sta FRIN+DEATH_DEBRIS_COUNT
        jsr init_stars
        rts


death_setup_debris_slot:
        stx death_idx

        lda death_debris_type,x
        sta death_type
        sta FRIN,x
        tay
        lda ship_type_blueprint_lo,y
        sta death_bp_lo
        lda ship_type_blueprint_hi,y
        sta death_bp_hi

        ; Blueprint pointer storage for this slot.
        ldx death_idx
        lda ship_blueprint_lo,x
        sta cur_self_ptr
        lda ship_blueprint_hi,x
        sta cur_self_ptr+1
        ldy #0
        lda death_bp_lo
        sta (cur_self_ptr),y
        iny
        lda death_bp_hi
        sta (cur_self_ptr),y

        ; Position block (+0..+8).
        ldx death_idx
        lda ship_pos_lo,x
        sta cur_pos_ptr
        lda ship_pos_hi,x
        sta cur_pos_ptr+1
        ldy #0
        lda death_debris_x_lo,x
        sta (cur_pos_ptr),y
        iny
        lda death_debris_x_hi,x
        sta (cur_pos_ptr),y
        iny
        lda death_debris_x_sgn,x
        sta (cur_pos_ptr),y
        iny
        lda death_debris_y_lo,x
        sta (cur_pos_ptr),y
        iny
        lda death_debris_y_hi,x
        sta (cur_pos_ptr),y
        iny
        lda death_debris_y_sgn,x
        sta (cur_pos_ptr),y
        iny
        lda death_debris_z_lo,x
        sta (cur_pos_ptr),y
        iny
        lda death_debris_z_hi,x
        sta (cur_pos_ptr),y
        iny
        lda #0
        sta (cur_pos_ptr),y

        ; Orientation, through the normal writer.
        ldx death_idx
        lda ship_orient_lo,x
        sta cur_orient_ptr
        lda ship_orient_hi,x
        sta cur_orient_ptr+1
        lda death_debris_yaw,x
        jsr set_orientation_from_yaw

        ; Forward speed.
        ldx death_idx
        lda ship_speed_lo,x
        sta cur_self_ptr
        lda ship_speed_hi,x
        sta cur_self_ptr+1
        ldy #0
        lda death_debris_speed,x
        sta (cur_self_ptr),y

        ; Self alpha/beta counters.
        ldx death_idx
        lda ship_self_lo,x
        sta cur_self_ptr
        lda ship_self_hi,x
        sta cur_self_ptr+1
        ldy #0
        lda death_debris_alpha,x
        sta (cur_self_ptr),y
        iny
        lda death_debris_beta,x
        sta (cur_self_ptr),y

        ; Tail metadata: no AI, alive, enough energy not to vanish.
        ldx death_idx
        lda ship_pos_lo,x
        sta cur_pos_ptr
        lda ship_pos_hi,x
        sta cur_pos_ptr+1
        lda #0
        ldy #INWK_ACCEL
        sta (cur_pos_ptr),y
        ldy #INWK_EXPL
        sta (cur_pos_ptr),y
        ldy #INWK_AI
        sta (cur_pos_ptr),y
        ldy #INWK_HEAP_LO
        sta (cur_pos_ptr),y
        ldy #INWK_HEAP_HI
        sta (cur_pos_ptr),y
        ldy #INWK_NEWB
        sta (cur_pos_ptr),y
        lda #1
        ldy #INWK_ENERGY
        sta (cur_pos_ptr),y

        ldx death_idx
        lda #0
        sta ship_death_timer,x
        sta ship_energy_max,x
        sta ship_laser_power,x
        jsr clear_ship_scan_cache
        rts


death_debris_type:    .byte SHIP_TYPE_CARGO, SHIP_TYPE_ALLOY, SHIP_TYPE_CARGO, SHIP_TYPE_ALLOY, SHIP_TYPE_CARGO
death_debris_x_lo:    .byte <56, <38, <18, <44, <24
death_debris_x_hi:    .byte >56, >38, >18, >44, >24
death_debris_x_sgn:   .byte $80, $00, $00, $80, $00
death_debris_y_lo:    .byte <28, <46, <12, <36, <58
death_debris_y_hi:    .byte >28, >46, >12, >36, >58
death_debris_y_sgn:   .byte $80, $00, $80, $00, $80
death_debris_z_lo:    .byte <520, <650, <780, <900, <1040
death_debris_z_hi:    .byte >520, >650, >780, >900, >1040
death_debris_yaw:     .byte 0, 48, 96, 176, 224
death_debris_speed:   .byte 6, 6, 6, 6, 6
death_debris_alpha:   .byte $8b, $09, $86, $0d, $88
death_debris_beta:    .byte $05, $84, $07, $82, $04
.endif


;---------------------------------------------------------------------------------------
; reset_new_commander_state - upstream-shaped new Commander reinitialisation.
;
; Death returns through the title/load-commander path, so the title entry is
; the right place to restore the default Jameson state: Lave selected/current,
; full fuel, clean legal status, empty hold, healthy shields/energy, no live
; flight bubble, and a black border. Otherwise damage and hyperspace state from
; the previous run leak into the next "new commander" session.
;---------------------------------------------------------------------------------------
reset_new_commander_state:
        ldx #0
        lda #0
_rncs_clear_name:
        sta commander_name,x
        inx
        cpx #(COMMANDER_NAME_MAX + 1)
        bcc _rncs_clear_name
        ldx #0
_rncs_copy_name:
        lda commander_default_name,x
        sta commander_name,x
        beq _rncs_name_done
        inx
        bra _rncs_copy_name
_rncs_name_done:

        lda #0
        sta current_galaxy
        sta title_load_requested
        lda #7                          ; Lave in galaxy 0
        sta current_system_index
        sta hyperspace_system_index
        lda #20
        sta current_system_x
        sta hyperspace_system_x
        sta chart_cursor_x
        lda #173
        sta current_system_y
        sta hyperspace_system_y
        sta chart_cursor_y

        lda #COND_DOCKED
        sta commander_condition
        lda #70                         ; 7.0 light years
        sta commander_fuel_tenths
        lda #<1000                      ; 100.0 Cr, stored in tenths
        sta commander_cash_tenths
        lda #>1000
        sta commander_cash_tenths+1
        lda #COMMANDER_CARGO_DEFAULT_CAPACITY
        sta commander_cargo_capacity
        lda #3
        sta commander_missiles
        lda #$80
        sta commander_save_count
        lda #0
        sta commander_legal_record
        lda #LEGAL_CLEAN
        sta commander_legal_status
        lda #RATING_HARMLESS
        sta commander_rating
        lda #0
        sta commander_kill_count
        sta commander_kill_count+1
        lda #EQUIP_FRONT_PULSE
        sta commander_equipment_flags

        lda #0
        ldx #COMMANDER_CARGO_SLOTS-1
_rncs_clear_cargo:
        sta commander_cargo,x
        dex
        bpl _rncs_clear_cargo

        ; (Market cache invalidation is now implicit: every OVLDOCK reload
        ; refreshes market_cached_system back to its $FF initial value, so
        ; the first market screen visit after this point regenerates from
        ; scratch automatically.)

        lda #0
        sta qq12
        lda #VIEW_TITLE
        sta qq11
        lda #GAME_EXIT_BASIC
        sta game_exit_reason
        lda #0
        sta player_speed
        sta cb_roll_rate
        sta cb_pitch_rate
        sta cb_pitch_rate_hi
        sta cb_current_view
        sta cb_fire_cd
        sta cb_fire_flash
        sta cb_death_flash
        sta BORDERCOL
        sta BACKCOL
        sta planet_active
        sta sun_active
        sta station_active
        sta station_safe_zone
        sta station_hostile
        sta compass_target_is_station
        sta planet_occludes_stars
        sta enemy_kill_pending
        sta enemy_laser_rear_hit
        sta damage_border_flash
        sta flight_message_timer
        sta flight_message_visible
        sta missile_state
        sta ecm_timer
        sta mcnt
        lda #MISSILE_NO_TARGET
        sta missile_target_slot

        jsr clear_all_ship_slots

        jsr player_reset_defence_state
        jsr reset_dashboard_state
        jmp galaxy_init_defaults


; load_commander_screen and its tumbling-Cobra helpers / state now live in
; the OVLTITLE overlay (src/overlays/title_screen.asm). Resident code reaches
; the title screen via show_title_screen (defined in screen_routes.asm).

.if 0   ; -- BEGIN MOVED-TO-OVLTITLE BLOCK -----------------------------------

load_commander_screen:
        ; Reset title-loop tumble angles so every re-entry starts from the
        ; same pose.
        lda #0
        sta lcs_yaw_angle
        sta lcs_yaw_frac
        sta lcs_pitch_angle
        sta lcs_pitch_frac

        ; --- Cobra A: centred at LCS_Z_DIST, identity orientation, fast tumble ---
        lda #0
        sta cb_a_wx_lo
        sta cb_a_wx_hi
        sta cb_a_wx_sgn
        sta cb_a_wy_lo
        sta cb_a_wy_hi
        sta cb_a_wy_sgn
        sta cb_a_z_sgn
        lda #<LCS_Z_DIST
        sta cb_a_zdist
        lda #>LCS_Z_DIST
        sta cb_a_zdist+1

        lda #<cb_a_nosev
        sta cur_orient_ptr
        lda #>cb_a_nosev
        sta cur_orient_ptr+1
        lda #0
        jsr set_orientation_from_yaw

        lda #0
        sta cb_a_speed
        ; Title-screen tumble: cb_a_self_alpha/beta (the MVS5 fixed-step
        ; counters) are unused in the attract loop -- it drives rotation
        ; via MVS4 with a small alpha/beta below. Set to 0 so they don't
        ; accidentally compose if the loop later changes shape.
        lda #0
        sta cb_a_self_alpha
        sta cb_a_self_beta

        lda #<cobra_blueprint
        sta cb_a_blueprint_ptr
        lda #>cobra_blueprint
        sta cb_a_blueprint_ptr+1

        ; --- Cobra B: parked far away with no motion or self-rotation, never
        ;     drawn during attract. mveit_advance still touches it harmlessly.
        lda #0
        sta cb_b_wx_lo
        sta cb_b_wx_hi
        sta cb_b_wx_sgn
        sta cb_b_wy_lo
        sta cb_b_wy_hi
        sta cb_b_wy_sgn
        sta cb_b_z_sgn
        lda #<COBRA_Z_MAX
        sta cb_b_zdist
        lda #>COBRA_Z_MAX
        sta cb_b_zdist+1

        lda #<cb_b_nosev
        sta cur_orient_ptr
        lda #>cb_b_nosev
        sta cur_orient_ptr+1
        lda #0
        jsr set_orientation_from_yaw

        lda #0
        sta cb_b_speed
        sta cb_b_self_alpha
        sta cb_b_self_beta

        ; --- Player: stationary, no rotation, no fire/death state ---
        lda #0
        sta player_speed
        sta cb_roll_rate
        sta cb_pitch_rate
        sta cb_pitch_rate_hi
        sta cb_current_view
        sta cb_fire_cd
        sta cb_fire_flash
        sta cb_death_flash

        lda #COBRA_HP_MAX
        sta cb_hp
        lda #COBRA_COLOR
        sta cb_color

        lda #`CHAR_DATA_ALT
        sta bitmap_draw_bank

        ; Drain any keys queued before we got here.
        lda #0
        sta $D610
        sta $D610
        sta $D610
        jsr title_music_start

_lcs_loop:
        ; -------- STOP key (row 7 col 7) -> bail out --------
        lda #$7F
        sta $DC00
        lda $DC01
        and #$80
        beq lcs_done
        lda #$FF
        sta $DC00                       ; release keyboard rows before reading $D610

        ; -------- $D610 buffer: Y/N exits the attract loop, others ignored --
        ; Process AT MOST ONE buffered key per frame, same drain-cap rule the
        ; in-game loop uses. A repeated key (or any key the firmware keeps
        ; pushing into the buffer) was previously able to spin _lcs_drain
        ; forever and never reach _lcs_render.
        lda $D610
        beq _lcs_render
        sta cb_tmp
        lda #0
        sta $D610
        lda cb_tmp
        cmp #$D9                        ; shifted Y (64tass PETSCII form)
        beq lcs_done
        cmp #$59                        ; ASCII uppercase Y
        beq lcs_done
        cmp #$79                        ; ASCII lowercase y from $D610
        beq lcs_done
        cmp #$CE                        ; shifted N (64tass PETSCII form)
        beq lcs_done
        cmp #$4E                        ; ASCII uppercase N
        beq lcs_done
        cmp #$6E                        ; ASCII lowercase n from $D610
        beq lcs_done
        ; ignore everything else -- fall through to render this frame

_lcs_render:
        jsr title_music_update

        ; Re-anchor A at the centre every frame. The full mveit pipeline is
        ; bypassed below, but this keeps cb_a_w* clean in case anything else
        ; touches them between frames. Mirrors Elite TITLE's TLL2 loop, which
        ; forcibly stores 0 into x_lo/y_lo and distaway into z_lo every frame
        ; right before drawing.
        lda #0
        sta cb_a_wx_lo
        sta cb_a_wx_hi
        sta cb_a_wx_sgn
        sta cb_a_wy_lo
        sta cb_a_wy_hi
        sta cb_a_wy_sgn
        sta cb_a_z_sgn
        lda #<LCS_Z_DIST
        sta cb_a_zdist
        lda #>LCS_Z_DIST
        sta cb_a_zdist+1

        ; The title Cobra is not a live MVEIT object. Rebuild its orientation
        ; from absolute angles every frame so the attract loop can run forever
        ; without the matrix drift that accumulates when TIDY is deliberately
        ; kept out of this path.
        jsr lcs_advance_title_angles
        lda #<cb_a_nosev
        sta cur_orient_ptr
        lda #>cb_a_nosev
        sta cur_orient_ptr+1
        jsr lcs_set_orientation_from_angles

        jsr cockpit_select_back_buffer
        lda #$00
        jsr clear_bitmap_viewport
        ; Original title/load screen uses a clean black backdrop; leave the
        ; starfield for the in-game cockpit loop.

        ; Render only Cobra A.
        lda #COBRA_COLOR
        sta cb_color
        lda #<cb_a_nosev
        sta cur_orient_ptr
        lda #>cb_a_nosev
        sta cur_orient_ptr+1
        lda cb_a_wx_lo
        sta tgt_wx_lo
        lda cb_a_wx_hi
        sta tgt_wx_hi
        lda cb_a_wx_sgn
        sta tgt_wx_sgn
        lda cb_a_wy_lo
        sta tgt_wy_lo
        lda cb_a_wy_hi
        sta tgt_wy_hi
        lda cb_a_wy_sgn
        sta tgt_wy_sgn
        lda cb_a_zdist
        sta tgt_wz_lo
        lda cb_a_zdist+1
        sta tgt_wz_hi
        lda cb_a_z_sgn
        sta tgt_wz_sgn
        jsr compute_target_camera_position
        lda cb_a_blueprint_ptr
        sta cb_dma_bp_src
        lda cb_a_blueprint_ptr+1
        sta cb_dma_bp_src+1
        jsr load_blueprint_to_cache
        jsr draw_cobra_at

        jsr draw_cockpit_border
        jsr wait_vblank
        jsr cockpit_flip_buffers
        jmp _lcs_loop

lcs_done:
        jsr title_music_stop
        rts


;---------------------------------------------------------------------------------------
; lcs_advance_title_angles / lcs_set_orientation_from_angles
;
; The attract-screen Cobra is deliberately not a live MVEIT object: we pin its
; centre at a fixed z each frame and only need a pleasant title tumble. Earlier
; builds accumulated MVS4 rotations without TIDY, which eventually let the basis
; drift into a sheared matrix and the ship collapsed into long diagonal lines.
;
; Instead, keep two absolute angle counters and rebuild an orthonormal yaw+pitch
; basis every frame:
;   nosev = ( sin(yaw)*cos(pitch),  sin(pitch),  cos(yaw)*cos(pitch) )
;   roofv = (-sin(yaw)*sin(pitch),  cos(pitch), -cos(yaw)*sin(pitch) )
;   sidev = ( cos(yaw),             0,          -sin(yaw) )
;
; The resulting vectors are written in the same $6000-scale 16-bit
; signed-magnitude layout as normal ship orientation blocks, so the renderer
; remains unchanged.
;---------------------------------------------------------------------------------------
lcs_advance_title_angles:
        lda lcs_yaw_frac
        clc
        adc #LCS_TITLE_YAW_FRAC_STEP
        sta lcs_yaw_frac
        bcc lcs_ata_pitch
        inc lcs_yaw_angle
lcs_ata_pitch:
        lda lcs_pitch_frac
        clc
        adc #LCS_TITLE_PITCH_FRAC_STEP
        sta lcs_pitch_frac
        bcc lcs_ata_done
        inc lcs_pitch_angle
lcs_ata_done:
        rts


lcs_set_orientation_from_angles:
        lda lcs_yaw_angle
        jsr smooth_signed_sin
        sta lcs_sin_y_mag
        stx lcs_sin_y_sgn
        lda lcs_yaw_angle
        clc
        adc #64                         ; cos(yaw) = sin(yaw + pi/2)
        jsr smooth_signed_sin
        sta lcs_cos_y_mag
        stx lcs_cos_y_sgn

        lda lcs_pitch_angle
        jsr smooth_signed_sin
        sta lcs_sin_p_mag
        stx lcs_sin_p_sgn
        lda lcs_pitch_angle
        clc
        adc #64                         ; cos(pitch) = sin(pitch + pi/2)
        jsr smooth_signed_sin
        sta lcs_cos_p_mag
        stx lcs_cos_p_sgn

        ldy #0

        ; --- nosev = (sinY*cosP, sinP, cosY*cosP) ---
        lda lcs_sin_y_sgn
        eor lcs_cos_p_sgn
        sta lcs_pack_sgn
        lda lcs_sin_y_mag
        sta lcs_mul_a
        lda lcs_cos_p_mag
        sta lcs_mul_b
        jsr lcs_mul_trig_mags
        jsr lcs_pack_axis

        lda lcs_sin_p_sgn
        sta lcs_pack_sgn
        lda lcs_sin_p_mag
        jsr lcs_pack_axis

        lda lcs_cos_y_sgn
        eor lcs_cos_p_sgn
        sta lcs_pack_sgn
        lda lcs_cos_y_mag
        sta lcs_mul_a
        lda lcs_cos_p_mag
        sta lcs_mul_b
        jsr lcs_mul_trig_mags
        jsr lcs_pack_axis

        ; --- roofv = (-sinY*sinP, cosP, -cosY*sinP) ---
        lda lcs_sin_y_sgn
        eor lcs_sin_p_sgn
        eor #$80
        sta lcs_pack_sgn
        lda lcs_sin_y_mag
        sta lcs_mul_a
        lda lcs_sin_p_mag
        sta lcs_mul_b
        jsr lcs_mul_trig_mags
        jsr lcs_pack_axis

        lda lcs_cos_p_sgn
        sta lcs_pack_sgn
        lda lcs_cos_p_mag
        jsr lcs_pack_axis

        lda lcs_cos_y_sgn
        eor lcs_sin_p_sgn
        eor #$80
        sta lcs_pack_sgn
        lda lcs_cos_y_mag
        sta lcs_mul_a
        lda lcs_sin_p_mag
        sta lcs_mul_b
        jsr lcs_mul_trig_mags
        jsr lcs_pack_axis

        ; --- sidev = (cosY, 0, -sinY) ---
        lda lcs_cos_y_sgn
        sta lcs_pack_sgn
        lda lcs_cos_y_mag
        jsr lcs_pack_axis

        jsr lcs_pack_zero

        lda lcs_sin_y_sgn
        eor #$80
        sta lcs_pack_sgn
        lda lcs_sin_y_mag
        jsr lcs_pack_axis
        rts


; Multiply two 0..255 trig magnitudes and return the /256 product in A.
lcs_mul_trig_mags:
        lda lcs_mul_a
        sta MULTINA
        lda #0
        sta MULTINA+1
        sta MULTINA+2
        sta MULTINA+3
        lda lcs_mul_b
        sta MULTINB
        lda #0
        sta MULTINB+1
        sta MULTINB+2
        sta MULTINB+3
        lda MULTOUT+1
        rts


; Convert magnitude A + sign lcs_pack_sgn into a $6000-scale orient component.
lcs_pack_axis:
        sta MULTINA
        lda #0
        sta MULTINA+1
        sta MULTINA+2
        sta MULTINA+3
        lda #ORIENT_ONE_HI
        sta MULTINB
        lda #0
        sta MULTINB+1
        sta MULTINB+2
        sta MULTINB+3
        lda MULTOUT
        sta (cur_orient_ptr),y
        iny
        lda MULTOUT+1
        and #$7F
        ora lcs_pack_sgn
        sta (cur_orient_ptr),y
        iny
        rts


lcs_pack_zero:
        lda #0
        sta (cur_orient_ptr),y
        iny
        sta (cur_orient_ptr),y
        iny
        rts

.endif  ; -- END MOVED-TO-OVLTITLE BLOCK -------------------------------------


ac_key:              .byte 0
ac_xsav:             .byte 0           ; FRIN-loop slot save across calls that clobber X
game_exit_reason:    .byte GAME_EXIT_BASIC
death_timer:         .byte 0
death_idx:           .byte 0
death_type:          .byte 0
death_bp_lo:         .byte 0
death_bp_hi:         .byte 0

; Upstream Elite's docked flag and current-view byte. See VIEW_* constants
; near animate_cobra. Game-flow transitions are JSRs to bay_init / launch /
; etc. that flip these; the dispatcher (when it lands) reads qq12 to gate
; flight controls vs. docked-screen keys.
qq12:                .byte 0           ; $FF = docked, $00 = in flight
qq11:                .byte 0           ; current view (VIEW_*)
cb_roll_rate:        .byte 0
; cb_pitch_rate is 16-bit signed (cb_pitch_rate = low byte, cb_pitch_rate_hi =
; high/sign-extension byte). Wider than 8-bit so the ramp can keep climbing
; past +-127 -- top cap is +-1024.
cb_pitch_rate:       .byte 0
cb_pitch_rate_hi:    .byte 0
ac_kbd_row1:         .byte 0
ac_kbd_row2:         .byte 0
ac_kbd_row5:         .byte 0
ac_kbd_row6:         .byte 0
ac_kbd_row7:         .byte 0
ac_joy_state:        .byte $ff         ; active-low U/D/L/R/fire across both ports
chart_joy_tick:      .byte CHART_JOY_TICK_DIV-1
chart_joy_cur_div:   .byte CHART_JOY_TICK_DIV
chart_joy_fire_latch:.byte 0
ac_input_flags:      .byte 0           ; bit0 = negative/left, bit1 = positive/right
ac_speed_tick:       .byte 0
ac_roll_tick:        .byte 0
ac_pitch_tick:       .byte 0
cb_visible_page:     .byte 0
cb_draw_page:        .byte 1
cdb_count:           .word 0
cb_fire_cd:          .byte 0
cb_fire_flash:       .byte 0
cb_color:            .byte COBRA_COLOR
; Camera-space target centre after applying player pitch to a world-relative
; target position (tgt_w*). target_c[xy]_world also drive the line-of-fire hit
; test on whichever target was rendered last this frame.
target_cx_world_lo:  .byte 0
target_cx_world_hi:  .byte 0
target_cx_world_sgn: .byte 0
target_cy_world_lo:  .byte 0
target_cy_world_hi:  .byte 0
target_cy_world_sgn: .byte 0
target_cz_world_lo:  .byte 0
target_cz_world_hi:  .byte 0
target_cz_world_sgn: .byte 0
; World-space target position scratch -- caller fills these before invoking
; compute_target_camera_position to drive the camera-frame transform.
tgt_wx_lo:           .byte 0
tgt_wx_hi:           .byte 0
tgt_wx_sgn:          .byte 0
tgt_wy_lo:           .byte 0
tgt_wy_hi:           .byte 0
tgt_wy_sgn:          .byte 0
tgt_wz_lo:           .byte 0
tgt_wz_hi:           .byte 0
tgt_wz_sgn:          .byte 0





; Current view direction (Elite F1/F3/F5/F7). 0=front, 1=right (90 CW),
; 2=rear (180), 3=left (270 CW). switch_view only changes this byte; ships
; and planets stay in the front flight frame, and render code applies PLUT.
cb_current_view:     .byte 0

; Active ship's blueprint render state, computed by setup_blueprint_state
; at the start of draw_cobra_at from cur_blueprint_ptr's header bytes.
cur_vertices_lo:     .byte 0
cur_vertices_hi:     .byte 0
cur_edges_lo:        .byte 0
cur_edges_hi:        .byte 0
cur_faces_lo:        .byte 0
cur_faces_hi:        .byte 0
cur_num_verts:       .byte 0
cur_num_edges:       .byte 0
cur_num_faces:       .byte 0
render_dist_reduced: .byte 0            ; LL9 XX4-style z distance for visibility gates

; (Old cb_*_yaw_angle/rate state was removed -- per-ship rotation rates now
; live as direct mutations of nosev/roofv/sidev in MVEIT, matching Elite.)


; Effective orientation = R_camera * ship_orientation. Computed once per ship
; per frame (compute_effective_orientation) and read 9 times per vertex inside
; rotate_loaded_vector_combined. Unpacked sign-magnitude per component so the
; per-vertex matrix multiply doesn't need bit-shuffling on every read.
eff_nosev_xmag:      .byte 0
eff_nosev_xsgn:      .byte 0
eff_nosev_ymag:      .byte 0
eff_nosev_ysgn:      .byte 0
eff_nosev_zmag:      .byte 0
eff_nosev_zsgn:      .byte 0
eff_roofv_xmag:      .byte 0
eff_roofv_xsgn:      .byte 0
eff_roofv_ymag:      .byte 0
eff_roofv_ysgn:      .byte 0
eff_roofv_zmag:      .byte 0
eff_roofv_zsgn:      .byte 0
eff_sidev_xmag:      .byte 0
eff_sidev_xsgn:      .byte 0
eff_sidev_ymag:      .byte 0
eff_sidev_ysgn:      .byte 0
eff_sidev_zmag:      .byte 0
eff_sidev_zsgn:      .byte 0
; Render-gate flag. compute_target_camera_position sets this when the target
; centre is behind the camera or too close to the near plane for unclipped line
; rendering. draw_cobra_at bails out at the top when this is non-zero.
cobra_off_screen:    .byte 0
