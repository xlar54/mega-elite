;=======================================================================================
; celestial.asm - simple planet/world-object rendering.
;
; The flight model follows upstream Elite's MVEIT/PLUT split: live object
; positions stay in the front flight frame and are mutated each frame by player
; roll, pitch, and forward speed. F1/F3/F5/F7 are render-time PLUT transforms,
; so view changes do not permanently rotate the universe.
;=======================================================================================

PLANET_INIT_X       = 0
PLANET_INIT_Y       = 0
PLANET_INIT_Z       = 11200
PLANET_HYPER_UNIT_HI = >8192
; Upstream PLANET projects the body radius from numerator (0 96 0), so the
; original 24-bit universe can keep the body far away while still visible.
; This first-pass 16-bit object keeps that same feel by scaling the body up
; with the launch distance: a large planet fills the forward view but still
; takes several seconds to pass because it is physically far away.
PLANET_WORLD_RADIUS = 3072
PLANET_MIN_RADIUS   = 3
PLANET_MAX_RADIUS   = 248
PLANET_DETAILS_ENABLED = 0
PLANET_DETAIL_MIN_R = 6
PLANET_DETAIL_MAX_R = 127
PLANET_DETAIL_STEP  = 4
PLANET_DETAIL_MAX_DX = 128
PLANET_DETAIL_MAX_DY = 80
PLANET_COLOR        = $0d
PLANET_ALT_GAUGE_W  = 50
PLANET_IMPACT_RADIUS_HI = >PLANET_WORLD_RADIUS
PLANET_TIDY_PHASE   = 3
PLANET_SPIN_MAG     = $7f
PLANET_SPIN_SIGN    = $00
PLANET_STAR_OCCLUSION_ENABLED = 1

SUN_WORLD_RADIUS    = 1536
SUN_MIN_RADIUS      = 2
SUN_MAX_RADIUS      = 96
SUN_COLOR           = $07
SUN_MASS_LOCK_HI    = 32

; Upstream TT110/NWSPS spawn the station directly behind the player by setting
; z_sign=$80 and z_hi=1 before launch. In our sign-magnitude position layout
; that is simply z = -256, so looking rear immediately after launch shows a
; large station receding behind us.
STATION_INIT_Z      = 256
; Original Elite does not place the post-hyperspace station immediately.
; The main loop sets SSPR and calls NWSPS once the planet is close enough to
; count as the station safe zone. It tests the candidate station position,
; not the planet centre, against "all hi bytes < 192".
STATION_SAFE_ZONE_POINT_HI = 96
STATION_FAROF_HI        = 224           ; upstream FAROF removes ships beyond this
STATION_COLOR       = $0d
STATION_TIDY_PHASE  = 2
STATION_ROLL_MAG    = $7f
STATION_ROLL_SIGN   = $80
STATION_ROLL_TICK_DIV = 2              ; spin every N frames; keeps player roll untouched
STATION_DOCK_X_MAX  = 127              ; original close cube: all lo bytes < 128
STATION_DOCK_Y_MAX  = 127
STATION_DOCK_Z_MAX  = 127
; Manual docking on this port needs a slightly wider gate than original C64
; ISDK: 24-bit coordinate precision and frame pacing differ enough that the
; exact original thresholds feel harsher than intended on approach.
STATION_DOCK_NOSE_MIN = 192            ; original ISDK used 214
STATION_DOCK_PLANET_MIN = 64           ; original SPS1 z_norm gate used 89
STATION_DOCK_ROOF_MIN = 48             ; original uses |roofv_x_hi| >= 80
STATION_DOCK_CRASH_SPEED = 8           ; original MA62 used DELTA >= 5
STATION_DOCK_RESULT_DOCK  = 1
STATION_DOCK_RESULT_CRASH = 2
STATION_DOCK_RESULT_BUMP  = 3

; Reserve real K% slots for celestial bodies. Slot numbers are defined in
; ships.asm so dynamic encounter allocation can reserve the same high slots.
; FRIN carries negative type markers here, while current ship-only walkers skip
; them and the specialised planet/station update and render routines below
; handle them. Their INWK-shaped core state now lives in the same slot table as
; ships.
PLANET_SLOT            = K_PCT + CELESTIAL_PLANET_SLOT * NI
STATION_SLOT           = K_PCT + CELESTIAL_STATION_SLOT * NI


;---------------------------------------------------------------------------------------
; planet_init - seed the demo planet at a stable in-front camera-frame point.
;---------------------------------------------------------------------------------------
planet_init:
        lda #1
        sta planet_active
        jsr clear_planet_slot

        lda #<PLANET_INIT_X
        sta planet_x_lo
        lda #>PLANET_INIT_X
        sta planet_x_hi
        lda #0
        sta planet_x_sgn

        lda #<PLANET_INIT_Y
        sta planet_y_lo
        lda #>PLANET_INIT_Y
        sta planet_y_hi
        lda #0
        sta planet_y_sgn

        lda #<PLANET_INIT_Z
        sta planet_z_lo
        lda #>PLANET_INIT_Z
        sta planet_z_hi
        lda #0
        sta planet_z_sgn

        lda #<planet_nosev
        sta cur_orient_ptr
        lda #>planet_nosev
        sta cur_orient_ptr+1
        lda #0
        jsr set_orientation_from_yaw
        lda #0
        sta sun_active                 ; station occupies the sun/station slot after launch
        jsr planet_update_instruments
        rts


;---------------------------------------------------------------------------------------
; planet_init_hyperspace - seed the planet after an inter-system jump.
;
; Upstream SOLAR does not reuse the station-launch placement. It starts from a
; clean INWK and derives the new planet position from the selected system seed:
;
;   z_sign = (s0_hi & 3) + 3 + carry  ; roughly 3..7 units away
;   x_sign = y_sign = z_sign / 2      ; upper-right of the forward view
;
; Our live celestial state is 16-bit sign-magnitude rather than upstream's
; 24-bit coordinate triple, so one upstream unit maps to $2000 here. The ratio
; between x/y and z stays original-shaped, while the bigger unit keeps the
; planet visibly distant on arrival instead of reusing the close launch view.
;---------------------------------------------------------------------------------------
planet_init_hyperspace:
        lda #1
        sta planet_active
        jsr clear_planet_slot

        lda current_system_seed+1
        and #%00000011
        clc
        adc #3
        sta planet_tmp_hi

        lda #0
        sta planet_x_lo
        sta planet_y_lo
        sta planet_z_lo
        sta planet_x_sgn
        sta planet_y_sgn
        sta planet_z_sgn

        lda planet_tmp_hi
        jsr planet_seed_units_to_hi
        sta planet_z_hi

        lda planet_tmp_hi
        lsr a
        jsr planet_seed_units_to_hi
        sta planet_x_hi
        sta planet_y_hi

        lda #<planet_nosev
        sta cur_orient_ptr
        lda #>planet_nosev
        sta cur_orient_ptr+1
        lda #0
        jsr set_orientation_from_yaw
        jsr sun_init
        jsr planet_update_instruments
        rts


planet_seed_units_to_hi:
        asl
        asl
        asl
        asl
        asl
        rts


;---------------------------------------------------------------------------------------
; sun_init - seed the local star as a lightweight non-scanner celestial body.
;
; This mirrors SOLAR's seed-driven placement. The sun starts behind the player
; at 1..7 coarse units from s1_hi, with the same s2_hi off-axis component in
; x_sign/x_hi. One original top-byte unit maps to $2000 in this port, while one
; original middle-byte unit maps to $20.
;---------------------------------------------------------------------------------------
sun_init:
        lda #1
        sta sun_active

        lda #0
        sta sun_x_lo
        sta sun_x_sgn
        sta sun_y_lo
        sta sun_y_hi
        sta sun_y_sgn
        sta sun_z_lo

        lda current_system_seed+5       ; s2_hi: rear-centre or off-axis
        and #%00000011
        sta planet_tmp_hi
        jsr planet_seed_units_to_hi
        sta sun_x_hi
        lda planet_tmp_hi
        jsr planet_seed_units_to_hi
        sta sun_x_lo

        lda current_system_seed+3       ; s1_hi: rear distance 1..7 units
        and #%00000111
        ora #%00000001
        jsr planet_seed_units_to_hi
        sta sun_z_hi
        lda #$80
        sta sun_z_sgn
        rts


;---------------------------------------------------------------------------------------
; sun_init_after_station - KS4-style replacement when the station leaves the bubble.
;
; Original KS4 clears the station/sun slot and creates a sun with y_sign = 6.
; On our 16-bit scale that top-byte value maps to y_hi = $c0.
;---------------------------------------------------------------------------------------
sun_init_after_station:
        lda #1
        sta sun_active

        lda #0
        sta sun_x_lo
        sta sun_x_hi
        sta sun_x_sgn
        sta sun_y_lo
        sta sun_y_sgn
        sta sun_z_lo
        sta sun_z_hi
        sta sun_z_sgn

        lda #$c0
        sta sun_y_hi
        rts


;---------------------------------------------------------------------------------------
; planet_update - mutate the planet's camera-frame position by the player's
; current roll/pitch/throttle.
;
; This mirrors upstream Elite's planet/sun path in MVEIT (MV40 -> MV45),
; rather than the ship path:
;
;   K2 = y - alpha * x
;   z  = z + beta  * K2
;   y  = K2 - beta * z
;   x  = x + alpha * y
;   z  = z - player_speed
;
; Uses:
;   mveit_alpha_mag/sgn, mveit_beta_mag/sgn  (prepared by mveit_advance)
;   player_speed
;---------------------------------------------------------------------------------------
planet_update:
        lda planet_active
        bne _pu_active
        jsr sun_update
        jmp station_update
_pu_active:
        ; Keep the planet as an INWK-shaped body, like upstream SOS1/NWSHP:
        ; its live orientation stays in the front flight frame and is rotated
        ; with the universe before its own no-damping spin is applied.
        lda #<planet_nosev
        sta cur_orient_ptr
        sta orient_vec_ptr
        lda #>planet_nosev
        sta cur_orient_ptr+1
        sta orient_vec_ptr+1

        .if ENABLE_TIDY != 0
            lda mcnt
            eor #PLANET_TIDY_PHASE
            and #TIDY_MASK
            bne _pu_skip_tidy
            jsr tidy_ship
        .endif
_pu_skip_tidy:

        ; MV40 uses the same interleaved MVEIT Part 5 position rotation as
        ; ships. planet_x_lo..planet_z_sgn are laid out as the same contiguous
        ; 9-byte x/y/z block, so point cur_pos_ptr at it and share the exact
        ; routine instead of keeping a subtly divergent planet copy.
        lda #<planet_x_lo
        sta cur_pos_ptr
        lda #>planet_x_lo
        sta cur_pos_ptr+1
        jsr mveit_rotate_position_block

        ; Player speed is applied in the persistent front flight frame, exactly
        ; like upstream MV45. F3/F5/F7 views are render-time PLUT transforms.
        lda planet_z_lo
        sta ca_base_lo
        lda planet_z_hi
        sta ca_base_hi
        lda planet_z_sgn
        sta ca_base_sgn
        lda player_speed
        sta ca_delta_mag
        lda #$80
        sta ca_delta_sgn
        jsr camera_axis_add
        lda ca_out_lo
        sta planet_z_lo
        lda ca_out_hi
        sta planet_z_hi
        lda ca_out_sgn
        sta planet_z_sgn

        jsr mveit_rotate_orient_block

        ; Upstream SOS1 seeds planets with pitch/roll counters of $7f, which
        ; means "keep rotating, do not damp". Our MVS5 wrapper treats any
        ; non-zero magnitude as one fixed Minsky step, so $7f documents the
        ; same no-damping intent while preserving the original cadence.
        lda mveit_alpha_mag
        sta planet_saved_alpha_mag
        lda mveit_alpha_sgn
        sta planet_saved_alpha_sgn
        lda mveit_beta_mag
        sta planet_saved_beta_mag
        lda mveit_beta_sgn
        sta planet_saved_beta_sgn

        lda #PLANET_SPIN_MAG
        sta mveit_alpha_mag
        lda #PLANET_SPIN_SIGN
        sta mveit_alpha_sgn
        lda #PLANET_SPIN_MAG
        sta mveit_beta_mag
        lda #PLANET_SPIN_SIGN
        sta mveit_beta_sgn
        jsr mveit_rotate_self_block

        lda planet_saved_alpha_mag
        sta mveit_alpha_mag
        lda planet_saved_alpha_sgn
        sta mveit_alpha_sgn
        lda planet_saved_beta_mag
        sta mveit_beta_mag
        lda planet_saved_beta_sgn
        sta mveit_beta_sgn

        jsr planet_update_instruments
        jsr sun_update
        jsr station_maybe_spawn
        jmp station_update


;---------------------------------------------------------------------------------------
; sun_update - move the sun through the same front-frame MVEIT path as planets.
;---------------------------------------------------------------------------------------
sun_update:
        lda sun_active
        bne _sunu_active
        rts
_sunu_active:
        lda #<sun_x_lo
        sta cur_pos_ptr
        lda #>sun_x_lo
        sta cur_pos_ptr+1
        jsr mveit_rotate_position_block

        lda sun_z_lo
        sta ca_base_lo
        lda sun_z_hi
        sta ca_base_hi
        lda sun_z_sgn
        sta ca_base_sgn
        lda player_speed
        sta ca_delta_mag
        lda #$80
        sta ca_delta_sgn
        jsr camera_axis_add
        lda ca_out_lo
        sta sun_z_lo
        lda ca_out_hi
        sta sun_z_hi
        lda ca_out_sgn
        sta sun_z_sgn
        rts


;---------------------------------------------------------------------------------------
; station_init - seed the Coriolis station directly behind the player, matching
; upstream TT110's "z_sign=$80, z_hi=1" launch setup.
;---------------------------------------------------------------------------------------
station_init:
        lda #1
        sta station_active
        sta station_safe_zone
        lda #0
        sta station_hostile
        jsr station_select_blueprint
        jsr clear_station_slot

        lda #0
        sta station_x_lo
        sta station_x_hi
        sta station_x_sgn
        sta station_y_lo
        sta station_y_hi
        sta station_y_sgn
        sta station_z_lo
        lda #>STATION_INIT_Z
        sta station_z_hi
        lda #$80
        sta station_z_sgn
        lda #0
        sta station_scan_visible
        sta station_spin_tick

        lda #<station_nosev
        sta cur_orient_ptr
        lda #>station_nosev
        sta cur_orient_ptr+1
        lda #0
        jsr set_orientation_from_yaw
        rts


;---------------------------------------------------------------------------------------
; station_init_hyperspace - seed the system station after entering safe zone.
;
; Launch uses the special TT110/NWSPS placement behind the player. A normal
; system bubble gets its main station only after the planet is close enough to
; trigger the upstream SSPR/NWSPS safe-zone path.
;---------------------------------------------------------------------------------------
station_init_hyperspace:
        lda #1
        sta station_active
        sta station_safe_zone
        lda #0
        sta station_hostile
        jsr station_select_blueprint
        jsr clear_station_slot

        lda #0
        sta station_scan_visible
        sta station_spin_tick

        jsr station_place_from_planet_nosev
        jsr station_copy_planet_orient_for_spawn
        rts


;---------------------------------------------------------------------------------------
; station_place_from_planet_nosev - calculate the upstream NWSPS spawn point.
;
; Original Elite copies the planet INWK, then calls MAS1 three times to place
; the station at:
;
;   station_pos = planet_pos + 2 * planet_nosev
;
; In upstream, that nose basis is in the same practical scale as the planet
; radius used by PLANET. In this port the orientation basis is normalised
; ($6000 = 1.0), while PLANET_WORLD_RADIUS is $0c00, so the matching offset is:
;
;   2 * radius / $6000 = $1800 / $6000 = 1/4 orientation unit
;
; Upstream's fresh nose points along -z (toward the camera). This port uses
; +z as forward, so the equivalent near-side point is:
;
;   station_pos = planet_pos - (planet_nosev / 4)
;
; The helper below is a direct sign-magnitude 16-bit add/subtract of the
; planet coordinate and the scaled orientation component.
;---------------------------------------------------------------------------------------
station_place_from_planet_nosev:
        lda planet_x_lo
        sta spn_pos_lo
        lda planet_x_hi
        sta spn_pos_hi
        lda planet_x_sgn
        sta spn_pos_sgn
        lda planet_nosev+0
        sta spn_nose_lo
        lda planet_nosev+1
        eor #$80
        sta spn_nose_hi
        jsr station_axis_add_spawn_offset
        lda spn_out_lo
        sta station_x_lo
        lda spn_out_hi
        sta station_x_hi
        lda spn_out_sgn
        sta station_x_sgn

        lda planet_y_lo
        sta spn_pos_lo
        lda planet_y_hi
        sta spn_pos_hi
        lda planet_y_sgn
        sta spn_pos_sgn
        lda planet_nosev+2
        sta spn_nose_lo
        lda planet_nosev+3
        eor #$80
        sta spn_nose_hi
        jsr station_axis_add_spawn_offset
        lda spn_out_lo
        sta station_y_lo
        lda spn_out_hi
        sta station_y_hi
        lda spn_out_sgn
        sta station_y_sgn

        lda planet_z_lo
        sta spn_pos_lo
        lda planet_z_hi
        sta spn_pos_hi
        lda planet_z_sgn
        sta spn_pos_sgn
        lda planet_nosev+4
        sta spn_nose_lo
        lda planet_nosev+5
        eor #$80
        sta spn_nose_hi
        jsr station_axis_add_spawn_offset
        lda spn_out_lo
        sta station_z_lo
        lda spn_out_hi
        sta station_z_hi
        lda spn_out_sgn
        sta station_z_sgn
        rts


;---------------------------------------------------------------------------------------
; station_copy_planet_orient_for_spawn - seed station axes from the planet.
;
; NWSPS starts from the planet INWK. Because station_place_from_planet_nosev
; already scales and inverts the offset for this port's +z-forward convention, the
; station nose can keep the planet nose basis and still point back toward the
; planet. This preserves the same relationship as upstream's "add +2*nosev,
; then flip station nose signs" sequence.
;---------------------------------------------------------------------------------------
station_copy_planet_orient_for_spawn:
        ldy #17
_scpos_loop:
        lda planet_nosev,y
        sta station_nosev,y
        dey
        bpl _scpos_loop
        rts


station_axis_add_spawn_offset:
        lda spn_nose_hi
        and #$80
        sta spn_delta_sgn

        lda spn_nose_hi
        and #$7f
        lsr
        sta spn_delta_hi
        lda spn_nose_lo
        ror
        lsr spn_delta_hi
        ror
        sta spn_delta_lo

        lda spn_pos_sgn
        eor spn_delta_sgn
        bmi _saa_subtract

        lda spn_pos_lo
        clc
        adc spn_delta_lo
        sta spn_out_lo
        lda spn_pos_hi
        adc spn_delta_hi
        sta spn_out_hi
        bcc _saa_store_add_sign
        lda #$ff
        sta spn_out_lo
        sta spn_out_hi
_saa_store_add_sign:
        lda spn_pos_sgn
        sta spn_out_sgn
        rts

_saa_subtract:
        lda spn_pos_hi
        cmp spn_delta_hi
        bcc _saa_delta_bigger
        bne _saa_pos_bigger
        lda spn_pos_lo
        cmp spn_delta_lo
        bcc _saa_delta_bigger
        beq _saa_zero

_saa_pos_bigger:
        lda spn_pos_lo
        sec
        sbc spn_delta_lo
        sta spn_out_lo
        lda spn_pos_hi
        sbc spn_delta_hi
        sta spn_out_hi
        lda spn_pos_sgn
        sta spn_out_sgn
        rts

_saa_delta_bigger:
        lda spn_delta_lo
        sec
        sbc spn_pos_lo
        sta spn_out_lo
        lda spn_delta_hi
        sbc spn_pos_hi
        sta spn_out_hi
        lda spn_delta_sgn
        sta spn_out_sgn
        rts

_saa_zero:
        lda #0
        sta spn_out_lo
        sta spn_out_hi
        sta spn_out_sgn
        rts


;---------------------------------------------------------------------------------------
; station_select_blueprint - choose Coriolis vs Dodo by system tech level.
;
; Upstream NWSPS uses a Coriolis station below tech level 10 and a Dodo station
; at tech level 10+. Diso/Lave remain Coriolis; higher-tech systems get Dodo.
;---------------------------------------------------------------------------------------
station_select_blueprint:
        lda current_tech_level
        cmp #10
        bcc _ssb_coriolis
        lda #<dodo_blueprint
        sta station_blueprint_lo
        lda #>dodo_blueprint
        sta station_blueprint_hi
        rts
_ssb_coriolis:
        lda #<station_blueprint
        sta station_blueprint_lo
        lda #>station_blueprint
        sta station_blueprint_hi
        rts


;---------------------------------------------------------------------------------------
; station_maybe_spawn - upstream-shaped station safe-zone trigger.
;
; Elite checks periodically whether the planet is close enough, then spawns
; the station and sets SSPR. Keep that flow: after hyperspace there is no
; station contact until the player approaches the planet lane.
;---------------------------------------------------------------------------------------
station_maybe_spawn:
        lda station_active
        bne _sms_done
        lda planet_active
        beq _sms_done
        lda mcnt
        and #31
        bne _sms_done

        ; As in upstream, test the station candidate point after adding the
        ; planet nose offset. If any axis high byte is >= 192, the candidate is
        ; not yet inside the safe-zone cube.
        jsr station_init_hyperspace
        lda station_x_hi
        cmp #STATION_SAFE_ZONE_POINT_HI
        bcs _sms_reject
        lda station_y_hi
        cmp #STATION_SAFE_ZONE_POINT_HI
        bcs _sms_reject
        lda station_z_hi
        cmp #STATION_SAFE_ZONE_POINT_HI
        bcs _sms_reject

        lda #0
        sta sun_active                  ; original station/sun slot replacement
        lda #SHIP_TYPE_STATION
        sta FRIN+CELESTIAL_STATION_SLOT
        rts

_sms_reject:
        lda #0
        sta station_active
        sta station_safe_zone
        sta station_hostile
        sta station_scan_visible
        sta compass_target_is_station
_sms_done:
        rts


clear_planet_slot:
        ldy #NI-1
        lda #0
_cps_loop:
        sta PLANET_SLOT,y
        dey
        bpl _cps_loop
        rts


clear_station_slot:
        ldy #NI-1
        lda #0
_cssn_loop:
        sta STATION_SLOT,y
        dey
        bpl _cssn_loop
        rts


;---------------------------------------------------------------------------------------
; station_update - update the launch station with the same MVEIT position path
; as ships/planets. The station is behind us in the persistent front frame, so
; z -= speed moves it farther behind as we leave the bay.
;---------------------------------------------------------------------------------------
station_update:
        lda station_active
        bne _su_active
        rts
_su_active:
        ; The station is a reserved FRIN/K% celestial slot, but it does not
        ; yet pass through mveit_advance_one. Mirror the important orient
        ; pieces here: periodic TIDY before rotation, then player-frame
        ; orientation rotation, then the station's own constant spin.
        ; Without this, the position lives in the updated flight frame while
        ; the station axes slowly drift/skew, which shows up as a folded
        ; Coriolis when it recedes.
        lda #<station_nosev
        sta cur_orient_ptr
        sta orient_vec_ptr
        lda #>station_nosev
        sta cur_orient_ptr+1
        sta orient_vec_ptr+1

        .if ENABLE_TIDY != 0
            lda mcnt
            eor #STATION_TIDY_PHASE
            and #TIDY_MASK
            bne _su_skip_tidy
            jsr tidy_ship
        .endif
_su_skip_tidy:

        lda #<station_x_lo
        sta cur_pos_ptr
        lda #>station_x_lo
        sta cur_pos_ptr+1
        jsr mveit_rotate_position_block

        lda station_z_lo
        sta ca_base_lo
        lda station_z_hi
        sta ca_base_hi
        lda station_z_sgn
        sta ca_base_sgn
        lda player_speed
        sta ca_delta_mag
        lda #$80
        sta ca_delta_sgn
        jsr camera_axis_add
        lda ca_out_lo
        sta station_z_lo
        lda ca_out_hi
        sta station_z_hi
        lda ca_out_sgn
        sta station_z_sgn
        jsr station_remove_if_far
        bcc _su_still_near
        rts
_su_still_near:
        jsr station_update_safe_zone

        ; Match MVEIT Step 4 for normal ships: the universe rotates around
        ; the player, so the station's orientation basis must rotate with its
        ; position before we add the station's own spin.
        jsr mveit_rotate_orient_block

        ; Upstream NWSPS gives the station a permanent maximum roll counter.
        ; Our MVS5 wrapper applies a fixed self-rotation step whenever the
        ; counter is non-zero, so divide just the station's self-spin cadence
        ; for manual-docking playability without making player roll twitchier.
        inc station_spin_tick
        lda station_spin_tick
        cmp #STATION_ROLL_TICK_DIV
        bcc _su_after_spin
        lda #0
        sta station_spin_tick

        ; NWSPS gives stations a permanent anti-clockwise roll counter
        ; (INWK+29 = $FF). Our MVS5 wrapper only gates on non-zero magnitude,
        ; but keep $7f here to document the upstream "no damping" shape.
        lda #STATION_ROLL_MAG
        sta mveit_alpha_mag
        lda #STATION_ROLL_SIGN
        sta mveit_alpha_sgn
        lda #0
        sta mveit_beta_mag
        sta mveit_beta_sgn
        jsr mveit_rotate_self_block
_su_after_spin:
        jsr station_update_instruments
        rts


;---------------------------------------------------------------------------------------
; station_update_safe_zone - keep the dashboard S tied to current distance.
;
; Spawning the station and being inside the station safe zone are related but
; not identical. The station can remain visible after the player has left the
; safe-zone cube, so recompute the SSPR-style flag from the same hi-byte cube
; test used to create the station instead of leaving it latched until FAROF.
;---------------------------------------------------------------------------------------
station_update_safe_zone:
        lda station_x_hi
        cmp #STATION_SAFE_ZONE_POINT_HI
        bcs _susz_clear
        lda station_y_hi
        cmp #STATION_SAFE_ZONE_POINT_HI
        bcs _susz_clear
        lda station_z_hi
        cmp #STATION_SAFE_ZONE_POINT_HI
        bcs _susz_clear

        lda #1
        sta station_safe_zone
        rts

_susz_clear:
        lda #0
        sta station_safe_zone
        sta compass_target_is_station
        rts


;---------------------------------------------------------------------------------------
; station_update_instruments - let SSPR-style station state own the compass.
;
; COMPAS points at the planet until SSPR is active, then switches to the
; station. planet_update_instruments always refreshes the planet target first;
; this routine runs afterwards and overwrites it while the station is live.
;---------------------------------------------------------------------------------------
station_update_instruments:
        lda station_safe_zone
        beq _sui_done
        lda station_active
        beq _sui_done

        lda station_x_hi
        sta compass_target_x_hi
        lda station_x_sgn
        sta compass_target_x_sgn
        lda station_y_hi
        sta compass_target_y_hi
        lda station_y_sgn
        sta compass_target_y_sgn
        lda station_z_hi
        sta compass_target_z_hi
        lda station_z_sgn
        sta compass_target_z_sgn
        lda #1
        sta compass_target_is_station
_sui_done:
        rts


;---------------------------------------------------------------------------------------
; station_remove_if_far - clear SSPR/station when it leaves the local bubble.
;
; Upstream calls FAROF for normal ships and removes them when any high byte is
; greater than 224. Removing an SST routes through KS4, which clears SSPR and
; toggles the dashboard S off. We do the same state cleanup here for the
; specialised celestial station slot.
;
; Returns: C=1 if removed, C=0 if still near enough.
;---------------------------------------------------------------------------------------
station_remove_if_far:
        lda station_x_hi
        cmp #STATION_FAROF_HI+1
        bcs _srf_remove
        lda station_y_hi
        cmp #STATION_FAROF_HI+1
        bcs _srf_remove
        lda station_z_hi
        cmp #STATION_FAROF_HI+1
        bcs _srf_remove
        clc
        rts

_srf_remove:
        lda #0
        sta station_active
        sta station_safe_zone
        sta station_hostile
        sta station_scan_visible
        sta compass_target_is_station
        sta FRIN+CELESTIAL_STATION_SLOT
        jsr sun_init_after_station      ; original KS4 replaces the station with the sun
        sec
        rts


;---------------------------------------------------------------------------------------
; planet_update_instruments - feed the classic non-scanner planet instruments.
;
; Upstream Elite does not put planets/suns on the flight scanner (WPSHPS skips
; negative FRIN slots), but COMPAS points at the planet until the station safe
; zone takes over, and ALTIT drives the AL gauge as the player approaches the
; surface. We keep that shape here: copy the planet's current camera-frame
; vector into the shared compass target and derive ALTIT from the same
; squared-distance form as upstream's MAS3/LL5 path. This keeps the AL gauge
; tied to actual range, so pitching/rolling in place does not change altitude.
;---------------------------------------------------------------------------------------
planet_update_instruments:
        lda planet_active
        bne _pui_active
        lda #0
        sta compass_target_is_station
        sta compass_target_x_hi
        sta compass_target_x_sgn
        sta compass_target_y_hi
        sta compass_target_y_sgn
        sta compass_target_z_hi
        sta compass_target_z_sgn
        lda #PLANET_ALT_GAUGE_W
        sta planet_altitude_width
        rts

_pui_active:
        lda #0
        sta compass_target_is_station
        lda planet_x_hi
        sta compass_target_x_hi
        lda planet_x_sgn
        sta compass_target_x_sgn
        lda planet_y_hi
        sta compass_target_y_hi
        lda planet_y_sgn
        sta compass_target_y_sgn
        lda planet_z_hi
        sta compass_target_z_hi
        lda planet_z_sgn
        sta compass_target_z_sgn

        jsr planet_distance_hi
        bcc _pui_have_dist
        lda #PLANET_ALT_GAUGE_W
        bra _pui_store_alt

_pui_have_dist:
        ; Treat the planet radius as the zero-altitude floor. Each high-byte
        ; step above the surface is two dashboard pixels, saturated at the
        ; 50px gauge width.
        sec
        sbc #>PLANET_WORLD_RADIUS
        bcs _pui_above_surface
        lda #0
_pui_above_surface:
        asl
        bcc _pui_check_width
        lda #PLANET_ALT_GAUGE_W
        bra _pui_store_alt
_pui_check_width:
        cmp #PLANET_ALT_GAUGE_W+1
        bcc _pui_store_alt
        lda #PLANET_ALT_GAUGE_W
_pui_store_alt:
        sta planet_altitude_width
        rts


;---------------------------------------------------------------------------------------
; planet_check_impact - C=1 when the player has crossed the planet surface.
;
; This follows the same squared-distance value that feeds the AL gauge above.
; Overflow means the planet is far away, so the player is safe.
;---------------------------------------------------------------------------------------
planet_check_impact:
        lda planet_active
        beq _pci_safe

        jsr planet_distance_hi
        bcs _pci_safe
        cmp #PLANET_IMPACT_RADIUS_HI+1
        bcc _pci_hit
_pci_safe:
        clc
        rts
_pci_hit:
        sec
        rts


;---------------------------------------------------------------------------------------
; planet_distance_hi - A = floor(sqrt(x_hi^2 + y_hi^2 + z_hi^2)).
;
; Original Elite's MAS3 calculates this in the planet's K% slot before LL5
; turns it into ALTIT. Our planet coordinates are already stored as positive
; magnitudes in the *_hi bytes, with signs in separate *_sgn bytes, so the
; signs are irrelevant here.
;
; Do not call elite_squa here: SQUA masks bit 7 because upstream packed sign
; into the byte being squared. Our hi bytes are full 0..255 magnitudes, and
; masking them makes a far hyperspace planet at z_hi >= $80 look dangerously
; close when the player is aimed at it.
;
; Returns C=0 with A = distance high byte, or C=1 with A=$FF if the sum
; overflowed 16 bits, which is safely "far away" for altitude/collision.
;---------------------------------------------------------------------------------------
planet_distance_hi:
        lda planet_x_hi
        jsr planet_square_unsigned_hi
        sta em_R
        lda em_P
        sta em_Q

        lda planet_y_hi
        jsr planet_square_unsigned_hi
        sta planet_tmp_hi
        lda em_Q
        clc
        adc em_P
        sta em_Q
        lda em_R
        adc planet_tmp_hi
        bcs _pdh_overflow
        sta em_R

        lda planet_z_hi
        jsr planet_square_unsigned_hi
        sta planet_tmp_hi
        lda em_Q
        clc
        adc em_P
        sta em_Q
        lda em_R
        adc planet_tmp_hi
        bcs _pdh_overflow
        sta em_R

        jsr elite_ll5
        lda em_Q
        clc
        rts

_pdh_overflow:
        lda #$FF
        sec
        rts


planet_square_unsigned_hi:
        sta MULTINA
        sta MULTINB
        lda #0
        sta MULTINA+1
        sta MULTINA+2
        sta MULTINA+3
        sta MULTINB+1
        sta MULTINB+2
        sta MULTINB+3
        lda MULTOUT
        sta em_P
        lda MULTOUT+1
        clc
        rts


;---------------------------------------------------------------------------------------
; station_check_dock - process station docking/collision at close range.
;
; Upstream ISDK only runs once the station is close (all high bytes clear and
; low bytes under 128), then checks station hostility, the station nose vector,
; the SPS1 planet-vector approach cone, and |roofv_x_hi| so the entrance is
; nearly horizontal. The port keeps that decision shape, but uses a wider
; manual-docking gate so controller granularity and the simplified 16-bit
; local-space model do not make docking feel unfairly sharp:
;
;   * not close enough                    -> C=0, A=0
;   * close, aligned, safe cone, level slot -> C=1, A=STATION_DOCK_RESULT_DOCK
;   * close, failed, speed >= 5             -> C=1, A=STATION_DOCK_RESULT_CRASH
;   * close, failed, speed < 5              -> C=1, A=STATION_DOCK_RESULT_BUMP
;                                              and speed is knocked to 1
;
; The planet cone follows the original SPS1/TAS2/NORM shape: scale the current
; planet vector into an 8-bit signed vector, normalise it on the $60 = 1.0
; scale, then accept if z >= STATION_DOCK_PLANET_MIN. The C64 build
; deliberately omits the sign check, so a negative z byte also passes because
; bit 7 makes it >= the threshold.
;---------------------------------------------------------------------------------------
station_check_dock:
        lda station_active
        beq _scd_no

        ; Original pre-ISDK proximity gate: all high bytes clear and all three
        ; low bytes below 128.
        lda station_x_hi
        ora station_y_hi
        ora station_z_hi
        bne _scd_no
        lda station_x_lo
        bmi _scd_no
        lda station_y_lo
        bmi _scd_no

        lda station_x_lo
        cmp #STATION_DOCK_X_MAX+1
        bcs _scd_no
        lda station_y_lo
        cmp #STATION_DOCK_Y_MAX+1
        bcs _scd_no
        lda station_z_lo
        cmp #STATION_DOCK_Z_MAX+1
        bcs _scd_no

        ; ISDK check 1: a hostile station refuses docking. The normal
        ; failed-docking path below handles the scrape/crash.
        lda station_hostile
        beq _scd_check_nose
        bra _scd_failed_close

_scd_check_nose:
        ; ISDK check 2: original Elite tests the station nose byte directly:
        ; nosev_z_hi must be in the signed high range $D6..$FF. Even though the
        ; general port convention is +z-forward, the Coriolis slot/blueprint
        ; still presents a visually valid entry on this original sign sense.
        lda STATION_SLOT + INWK_NOSEV_Z_HI
        cmp #STATION_DOCK_NOSE_MIN
        bcs _scd_check_cone
        bra _scd_failed_close

_scd_check_cone:
        ; ISDK check 4: SPS1 planet-vector safe cone.
        jsr station_check_planet_cone
        bcs _scd_check_roof
        bra _scd_failed_close

_scd_check_roof:
        ; ISDK check 5: slot roughly horizontal.
        lda STATION_SLOT + INWK_ROOFV_X_HI
        and #$7f
        cmp #STATION_DOCK_ROOF_MIN
        bcs _scd_success
        bra _scd_failed_close

_scd_success:
        lda #STATION_DOCK_RESULT_DOCK
        sec
        rts

_scd_failed_close:
        lda player_speed
        cmp #STATION_DOCK_CRASH_SPEED
        bcs _scd_crash
        lda #1
        sta player_speed
        lda #STATION_DOCK_RESULT_BUMP
        sec
        rts
_scd_crash:
        lda #STATION_DOCK_RESULT_CRASH
        sec
        rts

_scd_no:
        clc
        lda #0
        rts


station_check_planet_cone:
        lda planet_active
        beq _scpc_no

        ; Copy the current 16-bit sign-magnitude planet vector. This port's
        ; coordinates only have 16 magnitude bits, while upstream SPS3 builds a
        ; 16-bit vector from the top two bytes of the original 24-bit position.
        ; From here onward the TAS2/NORM scaling shape is the same.
        lda planet_x_lo
        sta scd_x_lo
        lda planet_x_hi
        sta scd_x_hi
        lda planet_x_sgn
        sta scd_x_sgn

        lda planet_y_lo
        sta scd_y_lo
        lda planet_y_hi
        sta scd_y_hi
        lda planet_y_sgn
        sta scd_y_sgn

        lda planet_z_lo
        sta scd_z_lo
        lda planet_z_hi
        sta scd_z_hi
        lda planet_z_sgn
        sta scd_z_sgn

        lda scd_x_lo
        ora scd_x_hi
        ora scd_y_lo
        ora scd_y_hi
        ora scd_z_lo
        ora scd_z_hi
        beq _scpc_no

        ; TAS2: shift the 16-bit vector left until at least one high byte has
        ; bit 7 set, then use high>>1 as the 8-bit vector magnitude.
_scpc_tas2_loop:
        lda scd_x_hi
        ora scd_y_hi
        ora scd_z_hi
        bmi _scpc_scaled

        asl scd_x_lo
        rol scd_x_hi
        asl scd_y_lo
        rol scd_y_hi
        asl scd_z_lo
        rol scd_z_hi
        bra _scpc_tas2_loop

_scpc_scaled:
        lda scd_x_hi
        lsr
        sta scd_x_comp
        lda scd_y_hi
        lsr
        sta scd_y_comp
        lda scd_z_hi
        lsr
        sta scd_z_comp

        ; NORM: length = sqrt(x^2 + y^2 + z^2), using the same 8-bit square
        ; and LL5 path as upstream. Signs are irrelevant for the length.
        lda scd_x_comp
        jsr elite_squa
        sta em_R
        lda em_P
        sta em_Q

        lda scd_y_comp
        jsr elite_squa
        sta scd_t
        clc
        lda em_P
        adc em_Q
        sta em_Q
        lda scd_t
        adc em_R
        sta em_R

        lda scd_z_comp
        jsr elite_squa
        sta scd_t
        clc
        lda em_P
        adc em_Q
        sta em_Q
        lda scd_t
        adc em_R
        sta em_R

        jsr elite_ll5
        lda em_Q
        beq _scpc_no
        sta scd_divisor

        ; TIS2 for the z component: z_norm = z * 96 / |v|. If the original
        ; z sign is negative, the C64's omitted sign check makes the later
        ; threshold compare pass automatically, so mirror that behaviour.
        lda scd_z_sgn
        bmi _scpc_yes

        lda scd_z_comp
        sta MULTINA
        lda #0
        sta MULTINA+1
        sta MULTINA+2
        sta MULTINA+3
        lda #96
        sta MULTINB
        lda #0
        sta MULTINB+1
        sta MULTINB+2
        sta MULTINB+3

        lda MULTOUT
        sta scd_num_lo
        lda MULTOUT+1
        sta scd_num_hi

        lda scd_num_lo
        sta MULTINA
        lda scd_num_hi
        sta MULTINA+1
        lda #0
        sta MULTINA+2
        sta MULTINA+3
        lda scd_divisor
        sta MULTINB
        lda #0
        sta MULTINB+1
        sta MULTINB+2
        sta MULTINB+3
_scpc_div_wait:
        bit DIVBUSY
        bmi _scpc_div_wait

        lda DIVOUT+5
        ora DIVOUT+6
        ora DIVOUT+7
        bne _scpc_yes
        lda DIVOUT+4
        cmp #STATION_DOCK_PLANET_MIN
        bcc _scpc_no
_scpc_yes:
        sec
        rts
_scpc_no:
        clc
        rts


;---------------------------------------------------------------------------------------
; planet_prepare_star_occlusion - cache this frame's projected planet disc.
;
; Stars are drawn before the planet outline, so the starfield needs a cheap
; "would this star be behind the planet?" test before plotting. This routine
; mirrors render_planet's projection/radius path and stores a screen-space
; bounding box plus radius. The actual star test lives in stars.asm so the
; per-star hot path can start with a couple of fast box checks.
;---------------------------------------------------------------------------------------
planet_prepare_star_occlusion:
        lda #0
        sta planet_occludes_stars

.if PLANET_STAR_OCCLUSION_ENABLED != 0
        lda planet_active
        bne _ppso_active
        rts
_ppso_active:
        lda planet_x_lo
        sta tgt_wx_lo
        lda planet_x_hi
        sta tgt_wx_hi
        lda planet_x_sgn
        sta tgt_wx_sgn
        lda planet_y_lo
        sta tgt_wy_lo
        lda planet_y_hi
        sta tgt_wy_hi
        lda planet_y_sgn
        sta tgt_wy_sgn
        lda planet_z_lo
        sta tgt_wz_lo
        lda planet_z_hi
        sta tgt_wz_hi
        lda planet_z_sgn
        sta tgt_wz_sgn

        lda #<planet_nosev
        sta cur_orient_ptr
        lda #>planet_nosev
        sta cur_orient_ptr+1
        jsr apply_view_to_tgt_and_orient
        jsr compute_target_camera_position
        lda cobra_off_screen
        beq _ppso_project
        rts

_ppso_project:
        jsr planet_project_center
        bcs _ppso_radius
        rts

_ppso_radius:
        jsr planet_compute_screen_radius
        jsr planet_circle_visible_in_viewport
        bcs _ppso_visible
        rts

_ppso_visible:
        jsr planet_build_occlusion_bounds
        lda #1
        sta planet_occludes_stars
.endif
        rts


;---------------------------------------------------------------------------------------
; render_planet - project the planet centre and draw a clipped, distance-scaled
; circle in the flight viewport. Called after stars and before ships.
;---------------------------------------------------------------------------------------
render_planet:
        lda planet_active
        bne _rpl_active
        rts
_rpl_active:
        lda planet_x_lo
        sta tgt_wx_lo
        lda planet_x_hi
        sta tgt_wx_hi
        lda planet_x_sgn
        sta tgt_wx_sgn
        lda planet_y_lo
        sta tgt_wy_lo
        lda planet_y_hi
        sta tgt_wy_hi
        lda planet_y_sgn
        sta tgt_wy_sgn
        lda planet_z_lo
        sta tgt_wz_lo
        lda planet_z_hi
        sta tgt_wz_hi
        lda planet_z_sgn
        sta tgt_wz_sgn

        lda #<planet_nosev
        sta cur_orient_ptr
        lda #>planet_nosev
        sta cur_orient_ptr+1
        jsr apply_view_to_tgt_and_orient
        jsr compute_target_camera_position
        lda cobra_off_screen
        beq _rpl_project
        rts

_rpl_project:
        ; Do not apply the original far-distance planet cutoff here. The C64
        ; planet path uses a wider universe scale; with this first-pass 16-bit
        ; body, the old high-byte cutoff makes the planet pop out abruptly when
        ; it recedes in rear view. Let projection shrink it to PLANET_MIN_RADIUS
        ; and let viewport clipping decide whether it is visible.
        jsr planet_project_center
        bcs _rpl_radius
        rts

_rpl_radius:
        jsr planet_compute_screen_radius

        ; Let the planet limb behave like upstream CIRCLE: the projected
        ; radius may become huge, and normal viewport clipping turns that into
        ; a horizon/limb arc. Avoid screen-space radius cutoffs here; the only
        ; cap below is the original-style one-byte circle radius ceiling.
        jsr planet_circle_visible_in_viewport
        bcs _rpl_visible
        rts
_rpl_visible:

        ; Clip planet pixels to the cockpit viewport. draw_circle plots via
        ; plot_pixel, so the normal bitmap clip gate is enough here.
        lda #1
        sta plot_clip_enabled
        lda #COBRA_VP_TOP
        sta plot_clip_top
        lda #COBRA_VP_BOT
        sta plot_clip_bot
        lda #COBRA_VP_RIGHT_HI
        sta plot_clip_right_hi
        lda #COBRA_VP_RIGHT_LO
        sta plot_clip_right_lo

        lda #PLANET_COLOR
        sta planet_circle_col
        jsr planet_draw_circle_outline

.if PLANET_DETAILS_ENABLED != 0
        jsr planet_draw_details
.endif

        lda #0
        sta plot_clip_enabled
        rts


;---------------------------------------------------------------------------------------
; render_sun - project and draw the local star as a yellow circle.
;---------------------------------------------------------------------------------------
render_sun:
        lda sun_active
        bne _rsun_active
        rts
_rsun_active:
        lda sun_x_lo
        sta tgt_wx_lo
        lda sun_x_hi
        sta tgt_wx_hi
        lda sun_x_sgn
        sta tgt_wx_sgn
        lda sun_y_lo
        sta tgt_wy_lo
        lda sun_y_hi
        sta tgt_wy_hi
        lda sun_y_sgn
        sta tgt_wy_sgn
        lda sun_z_lo
        sta tgt_wz_lo
        lda sun_z_hi
        sta tgt_wz_hi
        lda sun_z_sgn
        sta tgt_wz_sgn

        jsr apply_view_to_tgt_position
        jsr compute_target_camera_position
        lda cobra_off_screen
        beq _rsun_project
        rts

_rsun_project:
        jsr planet_project_center
        bcs _rsun_radius
        rts

_rsun_radius:
        jsr sun_compute_screen_radius
        jsr planet_circle_visible_in_viewport
        bcs _rsun_visible
        rts

_rsun_visible:
        lda #1
        sta plot_clip_enabled
        lda #COBRA_VP_TOP
        sta plot_clip_top
        lda #COBRA_VP_BOT
        sta plot_clip_bot
        lda #COBRA_VP_RIGHT_HI
        sta plot_clip_right_hi
        lda #COBRA_VP_RIGHT_LO
        sta plot_clip_right_lo

        lda #SUN_COLOR
        sta planet_circle_col
        jsr planet_draw_circle_outline

        lda #0
        sta plot_clip_enabled
        rts


planet_compute_screen_radius:
        lda #<PLANET_WORLD_RADIUS
        sta planet_radius_lo
        lda #>PLANET_WORLD_RADIUS
        sta planet_radius_hi
        lda #PLANET_MIN_RADIUS
        sta planet_radius_min
        lda #PLANET_MAX_RADIUS
        sta planet_radius_max
        bra celestial_compute_screen_radius


sun_compute_screen_radius:
        lda #<SUN_WORLD_RADIUS
        sta planet_radius_lo
        lda #>SUN_WORLD_RADIUS
        sta planet_radius_hi
        lda #SUN_MIN_RADIUS
        sta planet_radius_min
        lda #SUN_MAX_RADIUS
        sta planet_radius_max


celestial_compute_screen_radius:
        ; radius = body_world_radius * 256 / z
        lda #0
        sta MULTINA
        sta MULTINA+3
        lda planet_radius_lo
        sta MULTINA+1
        lda planet_radius_hi
        sta MULTINA+2
        lda target_cz_world_lo
        sta MULTINB
        lda target_cz_world_hi
        sta MULTINB+1
        lda #0
        sta MULTINB+2
        sta MULTINB+3
_rpl_div_wait:
        bit DIVBUSY
        bmi _rpl_div_wait
        lda DIVOUT+7
        ora DIVOUT+6
        bne _rpl_radius_max
        lda DIVOUT+5
        bne _rpl_radius_max
        lda DIVOUT+4
        cmp planet_radius_min
        bcs _rpl_radius_min_ok
        lda planet_radius_min
_rpl_radius_min_ok:
        cmp planet_radius_max
        bcc _rpl_radius_store
_rpl_radius_max:
        lda planet_radius_max
_rpl_radius_store:
        sta planet_screen_r
        rts


planet_build_occlusion_bounds:
        ; xrad = r in fixed 40-column bitmap mode.
        lda planet_screen_r
        sta planet_occ_xrad_lo
        lda #0
        sta planet_occ_xrad_hi
        lda planet_screen_x_lo
        sta planet_occ_cx_lo
        lda planet_screen_x_hi
        sta planet_occ_cx_hi
        lda planet_screen_y
        sta planet_occ_cy
        lda planet_screen_y_hi
        sta planet_occ_cy_hi
        lda planet_screen_r
        sta planet_occ_r

        ; left = cx - xrad
        sec
        lda planet_screen_x_lo
        sbc planet_occ_xrad_lo
        sta planet_occ_left_lo
        lda planet_screen_x_hi
        sbc planet_occ_xrad_hi
        sta planet_occ_left_hi

        ; right = cx + xrad
        clc
        lda planet_screen_x_lo
        adc planet_occ_xrad_lo
        sta planet_occ_right_lo
        lda planet_screen_x_hi
        adc planet_occ_xrad_hi
        sta planet_occ_right_hi

        ; top/bottom are only useful to the 8-bit star screen if they land in
        ; 0..199. Saturate off-screen extended centres to keep the hot path
        ; simple and conservative.
        sec
        lda planet_screen_y
        sbc planet_screen_r
        sta planet_tmp_lo
        lda planet_screen_y_hi
        sbc #0
        bmi _pbob_top_zero
        bne _pbob_top_max
        lda planet_tmp_lo
        bra _pbob_store_top
_pbob_top_zero:
        lda #0
        bra _pbob_store_top
_pbob_top_max:
        lda #199
_pbob_store_top:
        sta planet_occ_top

        clc
        lda planet_screen_y
        adc planet_screen_r
        sta planet_tmp_lo
        lda planet_screen_y_hi
        adc #0
        bmi _pbob_bot_zero
        bne _pbob_bot_max
        lda planet_tmp_lo
        bra _pbob_store_bot
_pbob_bot_zero:
        lda #0
        bra _pbob_store_bot
_pbob_bot_max:
        lda #199
_pbob_store_bot:
        sta planet_occ_bot
        rts


;---------------------------------------------------------------------------------------
; planet_project_center - project the planet centre with original-style
; extended screen coordinates.
;
; The normal ship vertex projector clamps Y overflow to 0/255 because vertices
; ultimately feed an 8-bit line drawer. PLANET/PROJ in upstream Elite does not
; do that: it keeps 16-bit projected centre coordinates and lets CHKON/CIRCLE
; clip the huge off-screen circle. A close pitch flyby needs that behaviour or
; the centre clamp makes the limb appear to zoom/bubble back into view.
;
; Returns C=1 on success, C=0 if z is unsafe or the projected centre is outside
; the original +/-1024 extended-screen range.
;---------------------------------------------------------------------------------------
planet_project_center:
        lda target_cz_world_sgn
        bmi _ppc_fail
        lda target_cz_world_hi
        bne _ppc_x
        lda target_cz_world_lo
        cmp #COBRA_NEAR_Z
        bcs _ppc_x
        bra _ppc_fail

_ppc_x:
        lda target_cx_world_lo
        sta ppc_num_lo
        lda target_cx_world_hi
        sta ppc_num_hi
        jsr _ppc_div_axis
        bcc _ppc_fail
        lda target_cx_world_sgn
        bmi _ppc_x_neg
        clc
        lda #<COBRA_CX
        adc ppc_q_lo
        sta planet_screen_x_lo
        lda #>COBRA_CX
        adc ppc_q_hi
        sta planet_screen_x_hi
        bra _ppc_y
_ppc_x_neg:
        sec
        lda #<COBRA_CX
        sbc ppc_q_lo
        sta planet_screen_x_lo
        lda #>COBRA_CX
        sbc ppc_q_hi
        sta planet_screen_x_hi

_ppc_y:
        lda target_cy_world_lo
        sta ppc_num_lo
        lda target_cy_world_hi
        sta ppc_num_hi
        jsr _ppc_div_axis
        bcc _ppc_fail
        lda target_cy_world_sgn
        bmi _ppc_y_neg
        ; positive camera-y projects upward: screen_y = CY - q
        sec
        lda #COBRA_CY
        sbc ppc_q_lo
        sta planet_screen_y
        lda #0
        sbc ppc_q_hi
        sta planet_screen_y_hi
        sec
        rts
_ppc_y_neg:
        ; negative camera-y projects downward: screen_y = CY + q
        clc
        lda #COBRA_CY
        adc ppc_q_lo
        sta planet_screen_y
        lda #0
        adc ppc_q_hi
        sta planet_screen_y_hi
        sec
        rts

_ppc_fail:
        clc
        rts


_ppc_div_axis:
        lda #0
        sta MULTINA
        sta MULTINA+3
        lda ppc_num_lo
        sta MULTINA+1
        lda ppc_num_hi
        sta MULTINA+2
        lda target_cz_world_lo
        sta MULTINB
        lda target_cz_world_hi
        sta MULTINB+1
        lda #0
        sta MULTINB+2
        sta MULTINB+3
_ppc_div_wait:
        bit DIVBUSY
        bmi _ppc_div_wait
        lda DIVOUT+7
        ora DIVOUT+6
        bne _ppc_div_fail
        lda DIVOUT+5
        cmp #4                          ; original PROJ rejects >= 1024
        bcs _ppc_div_fail
        sta ppc_q_hi
        lda DIVOUT+4
        sta ppc_q_lo
        sec
        rts
_ppc_div_fail:
        clc
        rts


;---------------------------------------------------------------------------------------
; planet_draw_circle_outline - midpoint circle for planet limbs with a 16-bit
; projected Y centre. This mirrors draw_circle's point plotting, including the
; 80-column x doubling, but rejects each plotted point unless the computed
; 16-bit y lands on a real screen row.
;---------------------------------------------------------------------------------------
planet_draw_circle_outline:
        lda #0
        sta pco_x
        lda planet_screen_r
        sta pco_y

        sec
        lda #1
        sbc planet_screen_r
        sta pco_d
        lda #0
        sbc #0
        sta pco_d+1

_pco_loop:
        lda pco_x
        cmp pco_y
        beq +
        bcs _pco_done
+
        lda pco_x
        sta pco_xh
        lda #0
        sta pco_xh+1
        lda pco_y
        sta pco_yh
        lda #0
        sta pco_yh+1
        jsr _pco_plot_8

        lda pco_d+1
        bmi _pco_d_neg

        lda pco_x
        sec
        sbc pco_y
        sta pco_tmp
        lda #0
        sbc #0
        sta pco_tmp+1
        asl pco_tmp
        rol pco_tmp+1
        clc
        lda pco_tmp
        adc #5
        sta pco_tmp
        lda pco_tmp+1
        adc #0
        sta pco_tmp+1
        clc
        lda pco_d
        adc pco_tmp
        sta pco_d
        lda pco_d+1
        adc pco_tmp+1
        sta pco_d+1
        dec pco_y
        bra _pco_inc_x

_pco_d_neg:
        lda pco_x
        asl
        sta pco_tmp
        lda #0
        rol
        sta pco_tmp+1
        clc
        lda pco_tmp
        adc #3
        sta pco_tmp
        lda pco_tmp+1
        adc #0
        sta pco_tmp+1
        clc
        lda pco_d
        adc pco_tmp
        sta pco_d
        lda pco_d+1
        adc pco_tmp+1
        sta pco_d+1

_pco_inc_x:
        inc pco_x
        bra _pco_loop

_pco_done:
        rts


_pco_plot_8:
        lda planet_circle_col
        sta plot_col

        ; (cx+xh, cy+y)
        clc
        lda planet_screen_x_lo
        adc pco_xh
        sta pco_px_lo
        lda planet_screen_x_hi
        adc pco_xh+1
        sta pco_px_hi
        lda pco_y
        ldx #0
        jsr _pco_plot_y_plus

        ; (cx-xh, cy+y)
        sec
        lda planet_screen_x_lo
        sbc pco_xh
        sta pco_px_lo
        lda planet_screen_x_hi
        sbc pco_xh+1
        sta pco_px_hi
        lda pco_y
        ldx #0
        jsr _pco_plot_y_plus

        ; (cx+xh, cy-y)
        clc
        lda planet_screen_x_lo
        adc pco_xh
        sta pco_px_lo
        lda planet_screen_x_hi
        adc pco_xh+1
        sta pco_px_hi
        lda pco_y
        ldx #0
        jsr _pco_plot_y_minus

        ; (cx-xh, cy-y)
        sec
        lda planet_screen_x_lo
        sbc pco_xh
        sta pco_px_lo
        lda planet_screen_x_hi
        sbc pco_xh+1
        sta pco_px_hi
        lda pco_y
        ldx #0
        jsr _pco_plot_y_minus

        ; (cx+yh, cy+x)
        clc
        lda planet_screen_x_lo
        adc pco_yh
        sta pco_px_lo
        lda planet_screen_x_hi
        adc pco_yh+1
        sta pco_px_hi
        lda pco_x
        ldx #0
        jsr _pco_plot_y_plus

        ; (cx-yh, cy+x)
        sec
        lda planet_screen_x_lo
        sbc pco_yh
        sta pco_px_lo
        lda planet_screen_x_hi
        sbc pco_yh+1
        sta pco_px_hi
        lda pco_x
        ldx #0
        jsr _pco_plot_y_plus

        ; (cx+yh, cy-x)
        clc
        lda planet_screen_x_lo
        adc pco_yh
        sta pco_px_lo
        lda planet_screen_x_hi
        adc pco_yh+1
        sta pco_px_hi
        lda pco_x
        ldx #0
        jsr _pco_plot_y_minus

        ; (cx-yh, cy-x)
        sec
        lda planet_screen_x_lo
        sbc pco_yh
        sta pco_px_lo
        lda planet_screen_x_hi
        sbc pco_yh+1
        sta pco_px_hi
        lda pco_x
        ldx #0
        jmp _pco_plot_y_minus


_pco_plot_y_plus:
        clc
        adc planet_screen_y
        sta pco_py_lo
        txa
        adc planet_screen_y_hi
        sta pco_py_hi
        bra _pco_plot_if_visible

_pco_plot_y_minus:
        sta pco_tmp
        sec
        lda planet_screen_y
        sbc pco_tmp
        sta pco_py_lo
        lda planet_screen_y_hi
        sbc #0
        sta pco_py_hi

_pco_plot_if_visible:
        lda pco_py_hi
        bne _pco_skip
        lda pco_py_lo
        cmp #200
        bcs _pco_skip
        lda pco_px_lo
        sta plot_x
        lda pco_px_hi
        sta plot_x+1
        lda pco_py_lo
        sta plot_y
        jsr plot_pixel
_pco_skip:
        rts


;---------------------------------------------------------------------------------------
; planet_draw_details - draw the original-style planet orientation details.
;
; The outline circle is allowed to grow into huge viewport-clipped limbs, but
; the meridian/equator lines follow upstream PL9: they are only drawn when the
; planet is small enough to fit completely on screen. That avoids feeding
; off-screen 16-bit endpoints to draw_line and keeps close approaches as clean
; horizon arcs.
;
; We use the same conjugate-vector idea as PLS22. Each great circle is drawn
; from two projected orientation vectors:
;
;   1. nosev + roofv
;   2. nosev + sidev
;
; For each segment, z = u_z*cos + v_z*sin decides whether that point is on the
; near half of the sphere; only near-half line segments are drawn.
;---------------------------------------------------------------------------------------
.if PLANET_DETAILS_ENABLED != 0
planet_draw_details:
        lda planet_screen_r
        cmp #PLANET_DETAIL_MIN_R
        bcs _pdd_min_ok
        rts
_pdd_min_ok:
        cmp #PLANET_DETAIL_MAX_R+1
        bcc _pdd_fit_check
        rts
_pdd_fit_check:
        jsr planet_details_fit_in_viewport
        bcs _pdd_visible
        rts
_pdd_visible:
        jsr compute_effective_orientation

        jsr _pdd_load_nose_u
        jsr _pdd_load_roof_v
        jsr _pde_draw_great_circle

        jsr _pdd_load_nose_u
        jsr _pdd_load_side_v
        jmp _pde_draw_great_circle


_pdd_load_nose_u:
        lda eff_nosev_xmag
        ldx eff_nosev_xsgn
        jsr _pde_scale_axis
        sta pde_ux_mag
        stx pde_ux_sgn

        lda eff_nosev_ymag
        ldx eff_nosev_ysgn
        jsr _pde_scale_axis
        sta pde_uy_mag
        stx pde_uy_sgn

        lda eff_nosev_zmag
        sta pde_uz_mag
        lda eff_nosev_zsgn
        sta pde_uz_sgn
        rts


_pdd_load_roof_v:
        lda eff_roofv_xmag
        ldx eff_roofv_xsgn
        jsr _pde_scale_axis
        sta pde_vx_mag
        stx pde_vx_sgn

        lda eff_roofv_ymag
        ldx eff_roofv_ysgn
        jsr _pde_scale_axis
        sta pde_vy_mag
        stx pde_vy_sgn

        lda eff_roofv_zmag
        sta pde_vz_mag
        lda eff_roofv_zsgn
        sta pde_vz_sgn
        rts


_pdd_load_side_v:
        lda eff_sidev_xmag
        ldx eff_sidev_xsgn
        jsr _pde_scale_axis
        sta pde_vx_mag
        stx pde_vx_sgn

        lda eff_sidev_ymag
        ldx eff_sidev_ysgn
        jsr _pde_scale_axis
        sta pde_vy_mag
        stx pde_vy_sgn

        lda eff_sidev_zmag
        sta pde_vz_mag
        lda eff_sidev_zsgn
        sta pde_vz_sgn
        rts


; Scale one effective-orientation component by the current screen radius.
; The renderer now uses a single 320-pixel/40-column bitmap path, so screen X
; and Y detail components match the same scale as the planet limb.
; Inputs: A=0..255 magnitude, X=sign.
; Outputs: A=screen-pixel magnitude, X=sign.
_pde_scale_axis:
        stx pde_tmp_sgn
        sta MULTINA
        lda #0
        sta MULTINA+1
        sta MULTINA+2
        sta MULTINA+3
        lda planet_screen_r
        sta MULTINB
        lda #0
        sta MULTINB+1
        sta MULTINB+2
        sta MULTINB+3
        lda MULTOUT+1                  ; radius * component / 256
        ldx pde_tmp_sgn
        rts


_pde_draw_great_circle:
        lda #0
        sta pde_angle
        lda #1
        sta pde_first
_pde_loop:
        jsr _pde_calc_point

        lda pde_first
        beq _pde_maybe_line
        lda #0
        sta pde_first
        bra _pde_store_prev

_pde_maybe_line:
        lda pde_prev_visible
        beq _pde_store_prev
        lda pde_curr_visible
        beq _pde_store_prev
        jsr _pde_segment_is_safe
        bcc _pde_store_prev

        lda pde_prev_x_lo
        sta line_x0
        lda pde_prev_x_hi
        sta line_x0+1
        lda pde_prev_y
        sta line_y0
        lda pde_curr_x_lo
        sta line_x1
        lda pde_curr_x_hi
        sta line_x1+1
        lda pde_curr_y
        sta line_y1
        lda #PLANET_COLOR
        sta line_col
        jsr draw_line

_pde_store_prev:
        lda pde_curr_x_lo
        sta pde_prev_x_lo
        lda pde_curr_x_hi
        sta pde_prev_x_hi
        lda pde_curr_y
        sta pde_prev_y
        lda pde_curr_visible
        sta pde_prev_visible

        clc
        lda pde_angle
        adc #PLANET_DETAIL_STEP
        sta pde_angle
        cmp #65
        bcc _pde_loop
        rts


; Reject great-circle segments that jump across the hidden-side split. The
; planet detail points are sampled in small angular steps, so a valid segment is
; always modest; a huge delta is a chord through the sphere, not a surface arc.
_pde_segment_is_safe:
        sec
        lda pde_curr_x_lo
        sbc pde_prev_x_lo
        sta pde_delta_lo
        lda pde_curr_x_hi
        sbc pde_prev_x_hi
        sta pde_delta_hi
        bpl _pdess_abs_x_done

        sec
        lda #0
        sbc pde_delta_lo
        sta pde_delta_lo
        lda #0
        sbc pde_delta_hi
        sta pde_delta_hi
_pdess_abs_x_done:
        lda pde_delta_hi
        bne _pdess_unsafe
        lda pde_delta_lo
        cmp #PLANET_DETAIL_MAX_DX
        bcs _pdess_unsafe

        sec
        lda pde_curr_y
        sbc pde_prev_y
        bpl _pdess_abs_y_done
        eor #$ff
        clc
        adc #1
_pdess_abs_y_done:
        cmp #PLANET_DETAIL_MAX_DY
        bcs _pdess_unsafe
        sec
        rts

_pdess_unsafe:
        clc
        rts


_pde_calc_point:
        lda pde_angle
        asl
        asl
        jsr signed_sin
        sta pde_sin_mag
        stx pde_sin_sgn

        lda pde_angle
        clc
        adc #16
        and #63
        asl
        asl
        jsr signed_sin
        sta pde_cos_mag
        stx pde_cos_sgn

        lda pde_ux_mag
        sta pde_comp_u_mag
        lda pde_ux_sgn
        sta pde_comp_u_sgn
        lda pde_vx_mag
        sta pde_comp_v_mag
        lda pde_vx_sgn
        sta pde_comp_v_sgn
        jsr _pde_calc_component
        jsr _pde_add_x_offset

        lda pde_uy_mag
        sta pde_comp_u_mag
        lda pde_uy_sgn
        sta pde_comp_u_sgn
        lda pde_vy_mag
        sta pde_comp_v_mag
        lda pde_vy_sgn
        sta pde_comp_v_sgn
        jsr _pde_calc_component
        lda pde_comp_sgn
        eor #$80                        ; screen y grows downward
        sta pde_comp_sgn
        jsr _pde_add_y_offset

        lda pde_uz_mag
        sta pde_comp_u_mag
        lda pde_uz_sgn
        sta pde_comp_u_sgn
        lda pde_vz_mag
        sta pde_comp_v_mag
        lda pde_vz_sgn
        sta pde_comp_v_sgn
        jsr _pde_calc_component

        lda pde_comp_mag
        beq _pde_front
        lda pde_comp_sgn
        bmi _pde_front                  ; negative local z is the near half
        lda #0
        sta pde_curr_visible
        rts
_pde_front:
        lda #1
        sta pde_curr_visible
        rts


; component = u*cos(angle) + v*sin(angle), signed magnitude.
_pde_calc_component:
        lda pde_cos_mag
        sta em_Q
        lda pde_comp_u_mag
        jsr elite_fmltu
        sta sa_a_mag
        lda pde_comp_u_sgn
        eor pde_cos_sgn
        sta sa_a_sgn

        lda pde_sin_mag
        sta em_Q
        lda pde_comp_v_mag
        jsr elite_fmltu
        sta sa_b_mag
        lda pde_comp_v_sgn
        eor pde_sin_sgn
        sta sa_b_sgn

        jsr signed_add
        sta pde_comp_mag
        stx pde_comp_sgn
        rts


_pde_add_x_offset:
        lda pde_comp_sgn
        bmi _pde_x_neg
        clc
        lda planet_screen_x_lo
        adc pde_comp_mag
        sta pde_curr_x_lo
        lda planet_screen_x_hi
        adc #0
        sta pde_curr_x_hi
        rts
_pde_x_neg:
        sec
        lda planet_screen_x_lo
        sbc pde_comp_mag
        sta pde_curr_x_lo
        lda planet_screen_x_hi
        sbc #0
        sta pde_curr_x_hi
        rts


_pde_add_y_offset:
        lda pde_comp_sgn
        bmi _pde_y_neg
        clc
        lda planet_screen_y
        adc pde_comp_mag
        sta pde_curr_y
        rts
_pde_y_neg:
        sec
        lda planet_screen_y
        sbc pde_comp_mag
        sta pde_curr_y
        rts
.endif


;---------------------------------------------------------------------------------------
; render_station - draw the launch station through the same PLUT/render path as
; ships. Front view culls it while it is behind us; rear view turns it into an
; in-front object, so it appears large and recedes as expected.
;---------------------------------------------------------------------------------------
render_station:
        lda station_active
        bne _rst_active
        rts
_rst_active:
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

        lda #<station_nosev
        sta cur_orient_ptr
        lda #>station_nosev
        sta cur_orient_ptr+1

        jsr apply_view_to_tgt_and_orient
        jsr compute_target_camera_position
        lda cobra_off_screen
        beq _rst_draw
        rts
_rst_draw:
        ; Hand the station blueprint's bank-1 address to the cache loader;
        ; it DMAs into blueprint_cache and points cur_blueprint_ptr there.
        lda station_blueprint_lo
        sta cb_dma_bp_src
        lda station_blueprint_hi
        sta cb_dma_bp_src+1
        jsr load_blueprint_to_cache
        lda #STATION_COLOR
        sta cb_color
        jmp draw_cobra_at


;---------------------------------------------------------------------------------------
; planet_circle_visible_in_viewport - C=1 if the projected planet circle should
; be drawn, C=0 if it is fully outside the flight viewport or too close/large.
;---------------------------------------------------------------------------------------
planet_circle_visible_in_viewport:
        ; Reject if bottom edge is above the viewport: y + r < top.
        clc
        lda planet_screen_y
        adc planet_screen_r
        sta planet_tmp_lo
        lda planet_screen_y_hi
        adc #0
        sta planet_tmp_hi
        bmi _pcfv_no                    ; bottom is negative, so above view
        bne _pcfv_y_overlaps            ; bottom >= 256, so it overlaps
        lda planet_tmp_lo
        cmp #COBRA_VP_TOP
        bcc _pcfv_no
_pcfv_y_overlaps:

        ; Reject if top edge is below the viewport: y - r >= bottom.
        sec
        lda planet_screen_y
        sbc planet_screen_r
        sta planet_tmp_lo
        lda planet_screen_y_hi
        sbc #0
        sta planet_tmp_hi
        bmi _pcfv_y_ok                  ; negative top still overlaps
        bne _pcfv_no                    ; top >= 256, so below view
        lda planet_tmp_lo
        cmp #COBRA_VP_BOT
        bcs _pcfv_no
_pcfv_y_ok:

        ; xrad = r in fixed 40-column bitmap mode.
        lda planet_screen_r
        sta planet_tmp_lo
        lda #0
        sta planet_tmp_hi

        ; Reject if right edge is left of the viewport: x + xrad < 0.
        clc
        lda planet_screen_x_lo
        adc planet_tmp_lo
        sta planet_tmp_sgn              ; scratch low byte of right edge
        lda planet_screen_x_hi
        adc planet_tmp_hi
        bmi _pcfv_no

        ; Reject if left edge is right of the viewport: x - xrad >= 320.
        sec
        lda planet_screen_x_lo
        sbc planet_tmp_lo
        sta planet_tmp_sgn              ; scratch low byte of left edge
        lda planet_screen_x_hi
        sbc planet_tmp_hi
        bmi _pcfv_yes                   ; negative left still overlaps
        cmp #COBRA_VP_RIGHT_HI
        bcc _pcfv_yes
        bne _pcfv_no
        lda planet_tmp_sgn
        cmp #COBRA_VP_RIGHT_LO
        bcs _pcfv_no
_pcfv_yes:
        sec
        rts
_pcfv_no:
        clc
        rts


;---------------------------------------------------------------------------------------
; planet_details_fit_in_viewport - C=1 if the full planet circle fits inside
; the flight viewport. Detail lines use draw_line, so keep them to the same
; safe case upstream uses after CIRCLE: no off-screen endpoints.
;---------------------------------------------------------------------------------------
.if PLANET_DETAILS_ENABLED != 0
planet_details_fit_in_viewport:
        ; y - r >= top
        sec
        lda planet_screen_y
        sbc planet_screen_r
        sta planet_tmp_lo
        lda planet_screen_y_hi
        sbc #0
        bmi _pdfv_no
        bne _pdfv_no
        lda planet_tmp_lo
        cmp #COBRA_VP_TOP
        bcc _pdfv_no

        ; y + r < bottom
        clc
        lda planet_screen_y
        adc planet_screen_r
        sta planet_tmp_lo
        lda planet_screen_y_hi
        adc #0
        bmi _pdfv_no
        bne _pdfv_no
        lda planet_tmp_lo
        cmp #COBRA_VP_BOT
        bcs _pdfv_no

        ; xrad = r in fixed 40-column bitmap mode.
        lda planet_screen_r
        sta planet_tmp_lo
        lda #0
        sta planet_tmp_hi

        ; x - xrad >= 0
        sec
        lda planet_screen_x_lo
        sbc planet_tmp_lo
        lda planet_screen_x_hi
        sbc planet_tmp_hi
        bmi _pdfv_no

        ; x + xrad < 320
        clc
        lda planet_screen_x_lo
        adc planet_tmp_lo
        sta planet_tmp_sgn
        lda planet_screen_x_hi
        adc planet_tmp_hi
        bmi _pdfv_no
        cmp #COBRA_VP_RIGHT_HI
        bcc _pdfv_yes
        bne _pdfv_no
        lda planet_tmp_sgn
        cmp #COBRA_VP_RIGHT_LO
        bcs _pdfv_no
_pdfv_yes:
        sec
        rts
_pdfv_no:
        clc
        rts
.endif


planet_active:       .byte 0
planet_x_lo          = PLANET_SLOT + INWK_X_LO
planet_x_hi          = PLANET_SLOT + INWK_X_HI
planet_x_sgn         = PLANET_SLOT + INWK_X_SGN
planet_y_lo          = PLANET_SLOT + INWK_Y_LO
planet_y_hi          = PLANET_SLOT + INWK_Y_HI
planet_y_sgn         = PLANET_SLOT + INWK_Y_SGN
planet_z_lo          = PLANET_SLOT + INWK_Z_LO
planet_z_hi          = PLANET_SLOT + INWK_Z_HI
planet_z_sgn         = PLANET_SLOT + INWK_Z_SGN
planet_nosev         = PLANET_SLOT + INWK_NOSEV_X_LO
planet_tmp_lo:       .byte 0
planet_tmp_hi:       .byte 0
planet_tmp_sgn:      .byte 0
planet_screen_x_lo:  .byte 0
planet_screen_x_hi:  .byte 0
planet_screen_y:     .byte 0
planet_screen_y_hi:  .byte 0
planet_screen_r:     .byte 0
planet_circle_col:   .byte PLANET_COLOR
planet_radius_lo:    .byte <PLANET_WORLD_RADIUS
planet_radius_hi:    .byte >PLANET_WORLD_RADIUS
planet_radius_min:   .byte PLANET_MIN_RADIUS
planet_radius_max:   .byte PLANET_MAX_RADIUS
planet_altitude_width: .byte PLANET_ALT_GAUGE_W
planet_occludes_stars: .byte 0
planet_occ_cx_lo:    .byte 0
planet_occ_cx_hi:    .byte 0
planet_occ_cy:       .byte 0
planet_occ_cy_hi:    .byte 0
planet_occ_r:        .byte 0
planet_occ_xrad_lo:  .byte 0
planet_occ_xrad_hi:  .byte 0
planet_occ_left_lo:  .byte 0
planet_occ_left_hi:  .byte 0
planet_occ_right_lo: .byte 0
planet_occ_right_hi: .byte 0
planet_occ_top:      .byte 0
planet_occ_bot:      .byte 0

ppc_num_lo:          .byte 0
ppc_num_hi:          .byte 0
ppc_q_lo:            .byte 0
ppc_q_hi:            .byte 0

pco_x:               .byte 0
pco_y:               .byte 0
pco_d:               .word 0
pco_xh:              .word 0
pco_yh:              .word 0
pco_tmp:             .word 0
pco_px_lo:           .byte 0
pco_px_hi:           .byte 0
pco_py_lo:           .byte 0
pco_py_hi:           .byte 0

.if PLANET_DETAILS_ENABLED != 0
pde_tmp_sgn:         .byte 0
pde_angle:           .byte 0
pde_first:           .byte 0
pde_sin_mag:         .byte 0
pde_sin_sgn:         .byte 0
pde_cos_mag:         .byte 0
pde_cos_sgn:         .byte 0
pde_comp_u_mag:      .byte 0
pde_comp_u_sgn:      .byte 0
pde_comp_v_mag:      .byte 0
pde_comp_v_sgn:      .byte 0
pde_comp_mag:        .byte 0
pde_comp_sgn:        .byte 0
pde_ux_mag:          .byte 0
pde_ux_sgn:          .byte 0
pde_uy_mag:          .byte 0
pde_uy_sgn:          .byte 0
pde_uz_mag:          .byte 0
pde_uz_sgn:          .byte 0
pde_vx_mag:          .byte 0
pde_vx_sgn:          .byte 0
pde_vy_mag:          .byte 0
pde_vy_sgn:          .byte 0
pde_vz_mag:          .byte 0
pde_vz_sgn:          .byte 0
pde_curr_x_lo:       .byte 0
pde_curr_x_hi:       .byte 0
pde_curr_y:          .byte 0
pde_curr_visible:    .byte 0
pde_prev_x_lo:       .byte 0
pde_prev_x_hi:       .byte 0
pde_prev_y:          .byte 0
pde_prev_visible:    .byte 0
pde_delta_lo:        .byte 0
pde_delta_hi:        .byte 0
.endif
planet_saved_alpha_mag: .byte 0
planet_saved_alpha_sgn: .byte 0
planet_saved_beta_mag:  .byte 0
planet_saved_beta_sgn:  .byte 0

sun_active:         .byte 0
sun_x_lo:           .byte 0
sun_x_hi:           .byte 0
sun_x_sgn:          .byte 0
sun_y_lo:           .byte 0
sun_y_hi:           .byte 0
sun_y_sgn:          .byte 0
sun_z_lo:           .byte 0
sun_z_hi:           .byte 0
sun_z_sgn:          .byte 0

station_active:      .byte 0
station_safe_zone:   .byte 0
station_hostile:     .byte 0
station_spin_tick:   .byte 0
station_blueprint_lo:.byte <station_blueprint
station_blueprint_hi:.byte >station_blueprint
station_x_lo         = STATION_SLOT + INWK_X_LO
station_x_hi         = STATION_SLOT + INWK_X_HI
station_x_sgn        = STATION_SLOT + INWK_X_SGN
station_y_lo         = STATION_SLOT + INWK_Y_LO
station_y_hi         = STATION_SLOT + INWK_Y_HI
station_y_sgn        = STATION_SLOT + INWK_Y_SGN
station_z_lo         = STATION_SLOT + INWK_Z_LO
station_z_hi         = STATION_SLOT + INWK_Z_HI
station_z_sgn        = STATION_SLOT + INWK_Z_SGN
station_nosev        = STATION_SLOT + INWK_NOSEV_X_LO
station_scan_x:      .byte 0
station_scan_dot_y:  .byte 0
station_scan_base_y: .byte 0
station_scan_visible: .byte 0
spn_pos_lo:         .byte 0
spn_pos_hi:         .byte 0
spn_pos_sgn:        .byte 0
spn_nose_lo:        .byte 0
spn_nose_hi:        .byte 0
spn_delta_lo:       .byte 0
spn_delta_hi:       .byte 0
spn_delta_sgn:      .byte 0
spn_out_lo:         .byte 0
spn_out_hi:         .byte 0
spn_out_sgn:        .byte 0
scd_x_lo:           .byte 0
scd_x_hi:           .byte 0
scd_x_sgn:          .byte 0
scd_y_lo:           .byte 0
scd_y_hi:           .byte 0
scd_y_sgn:          .byte 0
scd_z_lo:           .byte 0
scd_z_hi:           .byte 0
scd_z_sgn:          .byte 0
scd_x_comp:         .byte 0
scd_y_comp:         .byte 0
scd_z_comp:         .byte 0
scd_t:              .byte 0
scd_divisor:        .byte 0
scd_num_lo:         .byte 0
scd_num_hi:         .byte 0

; Current compass target. Planet owns this normally; the station overwrites it
; while SSPR/safe-zone state is active.
compass_target_x_hi:  .byte 0
compass_target_x_sgn: .byte 0
compass_target_y_hi:  .byte 0
compass_target_y_sgn: .byte 0
compass_target_z_hi:  .byte 0
compass_target_z_sgn: .byte 0
compass_target_is_station: .byte 0
