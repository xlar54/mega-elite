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
SHIP_REAR_RESPAWN_HI = SCANNER_RANGE_CUTOFF_HI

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
;   8   Status Mode / Inventory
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
CHART_JOY_TICK_DIV = 4                  ; repeat chart cursor at ~12.5 Hz while held
DEATH_ANIM_FRAMES = 128                ; upstream LASCT path runs ~127 M% frames
DEATH_DEBRIS_COUNT = 5                 ; upstream waits until FRIN+4 is occupied
LAUNCH_TUNNEL_FRAMES = 96              ; launch-slot progress target; step accelerates
DOCK_TUNNEL_START_FRAME = 0            ; docking plays the full tunnel sequence
HYPERSPACE_COUNTDOWN_DELAY = 15         ; vblanks per visible countdown number
DAMAGE_BORDER_FLASH_FRAMES = 4
DAMAGE_BORDER_COLOR = $0b              ; dark grey C64 palette entry
STATION_BUMP_DAMAGE = 5                ; original MA67/OOPS small station dent

animate_cobra:
        ; main_entry now routes through bay_init before this main loop, so
        ; we open in docked mode (qq12 = $FF, qq11 = VIEW_STATUS). The
        ; docked F1 handler in dispatch_buffered_key calls launch when the
        ; player undocks. animate_cobra itself is a pure main loop -- no
        ; flag or bubble setup lives here anymore.

_ac_loop:
        jsr wait_vblank                 ; frame-lock to ~50 Hz
        jsr update_damage_border_flash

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

        ; -------- Matrix scan for A/Z (held detection, Elite-style) --------
        ; A and Z both live on row 1: A=col 2, Z=col 4.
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
        ; SPACE = col 4, RUN/STOP = col 7. Cleared bits = pressed.
        lda #$7F                        ; %01111111 -- select row 7
        sta $DC00
        lda $DC01
        sta ac_kbd_row7
        and #$80                        ; bit 7 = STOP column
        beq _ac_done                    ; STOP held -> exit cockpit

        ; -------- Matrix scan for roll keys (row 5) --------
        ; Row 5: "." = col 4, "," = col 7. Cleared bits = pressed.
        lda #$DF                        ; %11011111 -- select row 5
        sta $DC00
        lda $DC01
        sta ac_kbd_row5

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

        ; A held? bit 2 clear means pressed.
        lda ac_kbd_row1
        and #$04
        bne _ac_check_z
        lda player_speed
        cmp #SPEED_MAX
        beq _ac_check_z
        clc
        adc #1
        sta player_speed
_ac_check_z:
        lda ac_kbd_row1
        and #$10                        ; bit 4 = Z col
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

        ; -------- Pulse-laser cooldowns + death flash bookkeeping --------
        lda cb_fire_cd
        beq _ac_tick_flash
        dec cb_fire_cd
_ac_tick_flash:
        lda cb_fire_flash
        beq _ac_tick_death
        dec cb_fire_flash
_ac_tick_death:
        ; Death flash: every active slot has an INWK+31 explosion timer.
        ; Tick all active timers; a slot that transitions 1 -> 0 respawns.
        ldx #0
_ac_death_loop:
        lda FRIN,x
        beq _ac_check_fire
        bmi _ac_death_skip_celestial
        stx ac_xsav
        lda ship_expl_lo,x
        sta cur_self_ptr
        lda ship_expl_hi,x
        sta cur_self_ptr+1
        ldy #0
        lda (cur_self_ptr),y
        beq _ac_death_next
        sec
        sbc #1
        sta (cur_self_ptr),y
        bne _ac_death_next              ; still flashing
        ldx ac_xsav
        jsr respawn_ship                ; timer just ended -> fresh ship
_ac_death_next:
        ldx ac_xsav
_ac_death_skip_celestial:
        inx
        bra _ac_death_loop

_ac_check_fire:
        ; Skip the fire path entirely when docked or while viewing a full-screen
        ; in-flight information page. Original Elite keeps the universe moving
        ; there, but skips missile/laser locking because it is not a space view.
        bit qq12
        bmi _ac_drain
        lda qq11
        cmp #VIEW_SPACE
        bne _ac_drain
        ; SPACE or joystick fire held + cooldown ready -> fire one shot.
        lda ac_kbd_row7
        and #$10                        ; col 4 = SPACE
        beq _ac_fire_pressed
        lda ac_joy_state
        and #$10                        ; joystick fire
        bne _ac_drain                   ; neither fire input held
_ac_fire_pressed:
        lda cb_fire_cd
        bne _ac_drain                   ; still cooling

        ; Arm cooldown + visible-flash.
        lda #FIRE_COOLDOWN
        sta cb_fire_cd
        lda #FIRE_FLASH_FRAMES
        sta cb_fire_flash

        ; SID: pulse-laser zap (sfxplas).
        lda #0
        jsr audio_play

        ; Hit if the line of fire passes through any active ship's bounding
        ; sphere. select_laser_target returns the nearest hit slot in X and
        ; laser_target_slot, skipping ships already exploding.
        jsr select_laser_target
        bcc _ac_drain                   ; missed -> drop into key drain

_ac_fire_hit:
        stx ac_xsav                     ; hit slot
        lda ship_energy_lo,x
        sta cur_self_ptr
        lda ship_energy_hi,x
        sta cur_self_ptr+1
        ldy #0
        lda (cur_self_ptr),y
        beq _ac_drain                   ; defensive: already dead
        sec
        sbc #1
        sta (cur_self_ptr),y
        bne _ac_drain

        ; Energy just hit zero -- start this slot's death flash.
        ldx ac_xsav
        lda ship_expl_lo,x
        sta cur_self_ptr
        lda ship_expl_hi,x
        sta cur_self_ptr+1
        ldy #0
        lda #DEATH_FLASH_FRAMES
        sta (cur_self_ptr),y
        ; SID: cobra exploding (sfxhit).
        lda #2
        jsr audio_play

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

        ; --- AI: every active ship chases the player. Each invocation
        ;     sets its own cb_*_self_alpha/beta from dot products of its
        ;     orientation with the vector from itself to the player, so
        ;     the next mveit_advance rotates its orient toward us. Runs
        ;     BEFORE mveit_advance so the new rates take effect this frame.
        ; tactics_update clobbers X (signed_add returns the sign byte in
        ; X), so save the loop slot to xsav before the JSR and restore
        ; before the INX. Same XSAV pattern upstream's MAL1 uses.
        ldx #0
_ac_tac_loop:
        lda FRIN,x
        beq _ac_tac_done
        bmi _ac_tac_skip_celestial
        stx ac_xsav
        jsr tactics_update
        ldx ac_xsav
_ac_tac_skip_celestial:
        inx
        bra _ac_tac_loop
_ac_tac_done:

        ; Elite-style MVEIT physics: in-place mutation of every ship's
        ; (camera-frame) position and orientation by the player's per-frame
        ; alpha (cb_roll_rate) and beta (cb_pitch_rate_hi). No more world-frame
        ; vs camera-frame split, no more accumulated cb_pangle/cb_angle, no
        ; more pre-frame trig snapshot needed at the player level.
        jsr mveit_advance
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
        bcc _ac_after_speed
        jsr player_death_sequence
        jmp _ac_leave_loop
_ac_after_speed:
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
        jsr render_planet               ; system body background, before ships
        jsr render_station              ; launch station, visible in rear view

        ; --- Per-ship render. Walk FRIN like tactics, MVEIT, and scanner.
        ;     render_one_ship reads the slot's pos block + orient + blueprint
        ;     via the LUTs in ships.asm, snapshots camera-frame coords for
        ;     radar, then draws either the blueprint or that slot's expanding
        ;     particle ring while INWK+31 is non-zero.
        ldx #0
_ac_render_ship_loop:
        lda FRIN,x
        beq _ac_render_ship_done
        bmi _ac_render_ship_skip_celestial
        stx ac_xsav
        lda #COBRA_COLOR
        sta cb_color
        jsr render_one_ship
        ldx ac_xsav
_ac_render_ship_skip_celestial:
        inx
        bra _ac_render_ship_loop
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
        jsr engine_stop                 ; original has no continuous engine drone here
        jsr audio_update_frame
        jmp _ac_loop

_ac_render_chrome:
        jsr draw_cockpit_border         ; viewport clear erases the upper rim
        jsr redraw_sp_bar               ; live throttle gauge
        jsr redraw_rl_bar               ; live roll-rate centre gauge
        jsr redraw_dc_bar               ; live pitch-rate centre gauge
        jsr redraw_al_bar               ; live planet altitude gauge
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
        jmp draw_system_data_screen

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
        lda #CHART_JOY_TICK_DIV-1
        sta chart_joy_tick
        rts

_hcj_direction_held:
        inc chart_joy_tick
        lda chart_joy_tick
        cmp #CHART_JOY_TICK_DIV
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
        jsr draw_galactic_chart
        bra _hcj_done
_hcj_redraw_local:
        jsr draw_local_chart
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

        and #$5F                        ; case-fold for letters
        cmp #$53                        ; 'S'
        beq _dbk_done                   ; matrix scan owns held pitch now
        cmp #$58                        ; 'X'
        beq _dbk_done                   ; matrix scan owns held pitch now
        cmp #$44                        ; 'D' = chart distance to selected system
        beq _dbk_chart_distance
        cmp #$48                        ; 'H' = hyperspace to selected system
        beq _dbk_hyperspace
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
        jmp draw_status_screen          ; tail call

_dbk_gal_chart:
        lda #VIEW_GAL_CHART
        sta qq11
        jmp draw_galactic_chart         ; tail call

_dbk_local_chart:
        lda #VIEW_LOCAL_CHART
        sta qq11
        jmp draw_local_chart

_dbk_data:
        lda #VIEW_DATA
        sta qq11
        jmp draw_system_data_screen

_dbk_market:
        lda #VIEW_MARKET
        sta qq11
        jmp draw_market_screen

_dbk_inventory:
        lda #VIEW_STATUS
        sta qq11
        jmp draw_inventory_screen

_dbk_buy:
        bit qq12
        bpl _dbk_done
        lda #VIEW_BUY
        sta qq11
        jmp draw_buy_screen

_dbk_sell:
        bit qq12
        bpl _dbk_done
        lda #VIEW_SELL
        sta qq11
        jmp draw_sell_screen

_dbk_equip:
        bit qq12
        bpl _dbk_done
        lda #VIEW_EQUIP
        sta qq11
        jmp draw_equip_screen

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

_dbk_require_chart:
        lda qq11
        cmp #VIEW_GAL_CHART
        beq _drc_yes
        cmp #VIEW_LOCAL_CHART
        beq _drc_yes
        clc
        rts
_drc_yes:
        sec
        rts

_dbk_redraw_chart:
        lda qq11
        cmp #VIEW_LOCAL_CHART
        beq _drc_local
        jmp draw_galactic_chart
_drc_local:
        jmp draw_local_chart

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
; entry to the docked half). Sets the docked flag and routes the next main-
; loop iteration to the Status Mode screen, which is the docked default.
;
; Upstream "fakes a key press" of f8 (Status) by jumping into FRCE; we just
; set qq11 directly because our dispatcher (when it lands) will read qq11
; rather than re-injecting a key.
;
; main_entry calls bay_init between the title and the main loop, so the
; commander lands on the Status Mode screen before launching.
;---------------------------------------------------------------------------------------
bay_init:
        lda #$FF
        sta qq12
        lda #COND_DOCKED
        sta commander_condition
        lda #VIEW_STATUS
        sta qq11

        jmp draw_status_screen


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
        jmp draw_c000_petscii_string    ; tail call


;---------------------------------------------------------------------------------------
; launch - upstream Elite's TT110 (elite-source.asm:21768). Called when the
; player presses F1 from the docked half (or, temporarily, from
; animate_cobra's first iteration before main_entry routes through
; bay_init). Drops every flight-relevant variable into a fresh state and
; populates the demo encounter bubble.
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
;   Slot 0 = cobra (chase target), slot 1 = sidewinder (wingman).
;   FRIN+2 = planet marker, FRIN+3 = station marker, FRIN+4 = terminator.
;   The celestial markers are skipped by the current ship-only FRIN walkers
;   and updated/rendered by celestial.asm until full dispatch is ported.
;   Slot 1 is nudged in from COBRA_Z_MAX to COBRA_B_INIT_Z so it's visible
;   at launch (demo-only; real bubble spawning later will pick entry points
;   from system context).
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
        sta station_bump_cooldown
        sta damage_border_flash
        sta BORDERCOL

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

        ; The launch tunnel is a front-view cockpit transition.
        lda #0
        sta cb_current_view

        ; First-pass LAUN: show the cockpit during a slow station-slot exit
        ; before exposing stars/planet/crosshair. The main flight loop starts
        ; only after this blocking transition returns.
        jsr launch_tunnel_animation

        lda #0                          ; front view
        jsr set_view_label

        ; Reset the supported active ship range, then spawn the current
        ; demo encounter through the shared lifecycle path. Celestial slots
        ; are appended after the ships so FRIN has the same mixed-object
        ; shape as upstream, while ship-only walkers skip negative type IDs.
        ldx #0
        jsr despawn_ship
        ldx #1
        jsr despawn_ship

        ldx #0
        lda #SHIP_TYPE_COBRA
        jsr spawn_ship                  ; cobra A
        ldx #1
        lda #SHIP_TYPE_SIDEWINDER
        jsr spawn_ship                  ; sidewinder B

        jsr planet_init                 ; first-pass system body for flight
        jsr station_init                ; launch station starts directly behind
        lda #SHIP_TYPE_PLANET
        sta FRIN+2
        lda #SHIP_TYPE_STATION
        sta FRIN+3
        lda #0
        sta FRIN+4                      ; null terminator

        ; Demo setup only: pull B in from the normal edge-of-radar spawn
        ; distance so there is something visible immediately after launch.
        ; Later encounter spawning should choose entry points from system
        ; context instead of doing this manual nudge.
        lda #<COBRA_B_INIT_Z
        sta cb_b_zdist
        lda #>COBRA_B_INIT_Z
        sta cb_b_zdist+1

        ; Always start in the front view (F1) regardless of where the
        ; previous run left things. cb_current_view is set before the
        ; launch tunnel so its static stars use front-view coordinates too.

        ; Drain any stale keys queued from the previous screens.
        lda #0
        sta $D610
        sta $D610
        sta $D610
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

        jsr hyperspace_countdown_animation

        sec
        lda commander_fuel_tenths
        sbc hyperspace_distance_lo
        sta commander_fuel_tenths

        jsr hyperspace_tunnel_animation

        jsr galaxy_commit_hyperspace_system
        jsr galaxy_cursor_recall_current

        jsr hyperspace_arrive
_hj_done:
        rts

_hj_range_fail:
        lda #1                          ; short warning chirp for RANGE?
        jsr audio_play
        rts


;---------------------------------------------------------------------------------------
; hyperspace_countdown_animation - first-pass QQ22-style countdown.
;
; Upstream starts the on-screen counter at 15, then TT102 ticks it down before
; calling TT18. Keep this blocking version short and readable for now: print
; the visible number at the top-left of the active view, print
; "HYPERSPACE -<system>" along the bottom, and keep SID updates alive while
; waiting.
;---------------------------------------------------------------------------------------
hyperspace_countdown_animation:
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

        lda #15
        sta hyp_countdown
_hca_outer:
        jsr hyperspace_draw_countdown
        lda #HYPERSPACE_COUNTDOWN_DELAY
        sta hyp_delay
_hca_delay:
        jsr audio_update_frame
        jsr wait_vblank
        dec hyp_delay
        bne _hca_delay
        dec hyp_countdown
        bne _hca_outer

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
        jsr draw_c000_petscii_string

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
        jmp draw_c000_petscii_string


hyperspace_draw_countdown:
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
        jsr draw_c000_petscii_string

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
        jsr draw_c000_petscii_string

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
        jsr draw_c000_petscii_string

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
        jsr draw_c000_petscii_string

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


;---------------------------------------------------------------------------------------
; hyperspace_tunnel_animation - compact LL164/HFS2-style ring tunnel.
;
; The exact break-pattern tunnel is still future work. This draws expanding
; clipped rings in the cockpit viewport, with a dedicated hyperspace sound row
; ticking underneath. It is intentionally small and uses draw_circle rather
; than filled graphics so it remains cheap on the MEGA65.
;---------------------------------------------------------------------------------------
hyperspace_tunnel_animation:
        jsr engine_stop
        jsr setup_cockpit_chrome

        lda #4
        jsr audio_play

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

        lda hyp_tunnel_frame
        jsr hyperspace_draw_ring
        lda hyp_tunnel_frame
        clc
        adc #26
        jsr hyperspace_draw_ring
        lda hyp_tunnel_frame
        clc
        adc #52
        jsr hyperspace_draw_ring
        lda hyp_tunnel_frame
        clc
        adc #78
        jsr hyperspace_draw_ring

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

        clc
        lda hyp_tunnel_frame
        adc #2
        sta hyp_tunnel_frame
        cmp #156
        bcc _hta_loop
        rts


hyperspace_draw_ring:
        and #$7f
        cmp #8
        bcc _hdr_done
        sta circ_r
        lda #160
        sta circ_cx
        lda #0
        sta circ_cx+1
        lda #82
        sta circ_cy
        lda #$01
        sta circ_col
        clc
        jsr draw_circle
_hdr_done:
        rts


;---------------------------------------------------------------------------------------
; hyperspace_arrive - rebuild the in-flight scene at the new system.
;
; Launch has its own station-mouth animation. Hyperspace arrival should restore
; a clean front cockpit immediately, seed the normal test ships, planet, and the
; system's first-pass Coriolis station.
;---------------------------------------------------------------------------------------
hyperspace_arrive:
        lda #VIEW_SPACE
        sta qq11
        lda #COND_GREEN
        sta commander_condition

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
        sta station_bump_cooldown
        sta damage_border_flash
        sta BORDERCOL
        sta cb_current_view
        sta station_scan_visible
        sta planet_occludes_stars

        lda #COBRA_HP_MAX
        sta cb_hp
        lda #COBRA_COLOR
        sta cb_color

        lda #`CHAR_DATA_ALT
        sta bitmap_draw_bank

        lda #0
        jsr set_view_label

        ldx #0
        jsr despawn_ship
        ldx #1
        jsr despawn_ship

        ldx #0
        lda #SHIP_TYPE_COBRA
        jsr spawn_ship
        ldx #1
        lda #SHIP_TYPE_SIDEWINDER
        jsr spawn_ship

        jsr planet_init_hyperspace
        ; Match upstream's SSPR flow after hyperspace: there is no station
        ; until the player reaches the planet safe zone, where celestial.asm
        ; will call the NWSPS-shaped station spawn.
        lda #0
        sta station_active
        sta station_safe_zone
        sta station_scan_visible
        lda #SHIP_TYPE_PLANET
        sta FRIN+2
        lda #0
        sta FRIN+3
        sta FRIN+4

        lda #<COBRA_B_INIT_Z
        sta cb_b_zdist
        lda #>COBRA_B_INIT_Z
        sta cb_b_zdist+1

        lda #0
        sta $D610
        rts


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
launch_tunnel_animation:
        lda #1
        sta launch_tunnel_show_stars
        lda #0
        sta launch_tunnel_start_frame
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
        cmp #LAUNCH_TUNNEL_FRAMES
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


launch_tunnel_frame: .byte 0
launch_tunnel_show_stars: .byte 1
launch_tunnel_start_frame:.byte 0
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
station_bump_cooldown:.byte 0
damage_border_flash:.byte 0
psb_damage:          .byte 0
psb_tmp:             .byte 0

;---------------------------------------------------------------------------------------
; update_damage_border_flash - hardware-border feedback for real damage only.
;
; The station bump path sets damage_border_flash only on the frame that drains
; the front shield. Cooldown scrape frames leave it untouched, so this is a
; damage indicator rather than a generic contact indicator.
;---------------------------------------------------------------------------------------
update_damage_border_flash:
        lda damage_border_flash
        beq _udbf_black
        dec damage_border_flash
        lda #DAMAGE_BORDER_COLOR
        sta BORDERCOL
        rts
_udbf_black:
        lda #0
        sta BORDERCOL
        rts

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
        lda station_bump_cooldown
        beq _psb_apply
        dec station_bump_cooldown
        clc
        rts

_psb_apply:
        lda #12
        sta station_bump_cooldown
        lda #DAMAGE_BORDER_FLASH_FRAMES
        sta damage_border_flash

        lda #1                          ; shield/collision screech
        jsr audio_play

        lda #STATION_BUMP_DAMAGE
        sta psb_damage
        lda dash_left_levels            ; FS bar
        cmp psb_damage
        bcc _psb_spill_to_energy
        sec
        sbc psb_damage
        sta dash_left_levels
        jsr redraw_fs_bar
        clc
        rts

_psb_spill_to_energy:
        sta psb_tmp                     ; remaining damage = damage - old FS
        lda #0
        sta dash_left_levels
        jsr redraw_fs_bar
        sec
        lda psb_damage
        sbc psb_tmp
        sta psb_damage
        jsr player_apply_energy_damage
        rts

;---------------------------------------------------------------------------------------
; player_apply_energy_damage - drain right-panel energy banks bottom-up.
;
; This mirrors the visible effect of original ENERGY draining after shields
; fail: energy is drawn as four banks, so the bottom bank is consumed first.
; Input: psb_damage = overflow damage after the shield reached zero.
; Output: C=0 survived, C=1 all energy banks exhausted.
;---------------------------------------------------------------------------------------
player_apply_energy_damage:
        ldx #6                          ; bank 4, the bottom visible energy row
_paed_loop:
        lda psb_damage
        beq _paed_survived
        lda dash_right_levels,x
        beq _paed_next_bank
        cmp psb_damage
        bcs _paed_bank_absorbs
        sta psb_tmp
        lda #0
        sta dash_right_levels,x
        sec
        lda psb_damage
        sbc psb_tmp
        sta psb_damage
_paed_next_bank:
        dex
        cpx #2
        bne _paed_loop
        jsr redraw_energy_bars
        sec
        rts

_paed_bank_absorbs:
        sec
        sbc psb_damage
        sta dash_right_levels,x
        lda #0
        sta psb_damage
        lda dash_right_levels,x
        bne _paed_survived
        cpx #3
        bne _paed_survived
        jsr redraw_energy_bars
        sec
        rts
_paed_survived:
        jsr redraw_energy_bars
        clc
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
        jsr dock_tunnel_animation
        jsr engine_stop

        lda #0
        sta player_speed
        sta cb_roll_rate
        sta cb_pitch_rate
        sta cb_pitch_rate_hi
        sta cb_fire_cd
        sta cb_fire_flash
        sta planet_active
        sta station_active
        sta station_safe_zone
        sta compass_target_is_station

        ; Clear the active FRIN list; launch will rebuild the bubble.
        sta FRIN
        sta FRIN+1
        sta FRIN+2
        sta FRIN+3
        sta FRIN+4

        jmp bay_init


;---------------------------------------------------------------------------------------
; player_death_sequence - first-pass upstream-shaped DEATH flow.
;
; Original Elite's DEATH routine hides the dashboard, prints GAME OVER, spawns
; a small debris cloud, runs the normal flight loop for the timed animation,
; then restarts through the title/load-commander path. This routine keeps that
; control-flow shape: a full-screen death view, drifting debris, wait for a
; key, then animate_cobra returns with GAME_EXIT_TITLE.
;---------------------------------------------------------------------------------------
player_death_sequence:
        jsr engine_stop
        lda #3
        jsr audio_play                  ; upstream EXNO3 death/collision boom

        lda #VIEW_DEATH
        sta qq11
        lda #0
        sta qq12
        sta cb_current_view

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
        sta station_active
        sta station_safe_zone
        sta compass_target_is_station
        sta planet_occludes_stars
        sta mcnt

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
        lda #0
        sta current_galaxy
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
        lda #20
        sta commander_cargo_capacity
        lda #LEGAL_CLEAN
        sta commander_legal_status
        lda #RATING_HARMLESS
        sta commander_rating
        lda #EQUIP_FRONT_PULSE
        sta commander_equipment_flags

        lda #0
        ldx #COMMANDER_CARGO_SLOTS-1
_rncs_clear_cargo:
        sta commander_cargo,x
        dex
        bpl _rncs_clear_cargo

        lda #$FF
        sta market_cached_system        ; force market regeneration on first visit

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
        sta station_bump_cooldown
        sta damage_border_flash
        sta BORDERCOL
        sta BACKCOL
        sta planet_active
        sta station_active
        sta station_safe_zone
        sta station_scan_visible
        sta compass_target_is_station
        sta planet_occludes_stars
        sta mcnt
        sta FRIN
        sta FRIN+1
        sta FRIN+2
        sta FRIN+3
        sta FRIN+4

        jsr reset_dashboard_state
        jmp galaxy_init_defaults


;---------------------------------------------------------------------------------------
; load_commander_screen - attract loop. Caller has already drawn the cockpit
; chrome + ELITE banner + "Load New Commander (Y/N)?" prompt. This routine
; centres a tumbling Cobra in the viewport and waits for Y. Returns when Y
; is pressed; STOP also exits.
;---------------------------------------------------------------------------------------
; Attract-screen distance, matching Elite TITLE's ldy #210 + final z_hi=1:
;   z = 1 * 256 + 210 = 466. Closer than COBRA_Z_MID so the cobra fills
;   more of the viewport and the natural ~2x silhouette-width variation
;   between head-on and edge-on poses doesn't read as the ship "jumping".
LCS_Z_DIST = 466

; Title-screen tumble rate (alpha/beta magnitude fed to MVS4 each frame).
; Both alpha and beta apply each frame, so the apparent compound tumble
; rate is roughly sqrt(2) times a single-axis rate.
;
;   1 -> ~11 deg/sec each axis -> ~16 deg/sec compound
;   3 -> ~33 deg/sec each      -> ~47 deg/sec compound
;   8 -> ~90 deg/sec each      -> ~127 deg/sec compound (matches pre-MVS5)
;
; The attract Cobra now rebuilds its orientation from two absolute angle
; counters every frame instead of accumulating MVS4 deltas forever. These
; fractional steps give roughly the same gentle compound tumble without
; long-run matrix drift.
LCS_TITLE_YAW_FRAC_STEP   = 176         ; 0.688 angle units/frame ~= 48 deg/sec
LCS_TITLE_PITCH_FRAC_STEP = 132         ; 0.516 angle units/frame ~= 36 deg/sec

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
        sta cur_blueprint_ptr
        lda cb_a_blueprint_ptr+1
        sta cur_blueprint_ptr+1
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




ac_key:              .byte 0
ac_xsav:             .byte 0           ; FRIN-loop slot save across calls that clobber X
lcs_yaw_angle:       .byte 0
lcs_yaw_frac:        .byte 0
lcs_pitch_angle:     .byte 0
lcs_pitch_frac:      .byte 0
lcs_sin_y_mag:       .byte 0
lcs_sin_y_sgn:       .byte 0
lcs_cos_y_mag:       .byte 0
lcs_cos_y_sgn:       .byte 0
lcs_sin_p_mag:       .byte 0
lcs_sin_p_sgn:       .byte 0
lcs_cos_p_mag:       .byte 0
lcs_cos_p_sgn:       .byte 0
lcs_mul_a:           .byte 0
lcs_mul_b:           .byte 0
lcs_pack_sgn:        .byte 0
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
ac_kbd_row7:         .byte 0
ac_joy_state:        .byte $ff         ; active-low U/D/L/R/fire across both ports
chart_joy_tick:      .byte CHART_JOY_TICK_DIV-1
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




