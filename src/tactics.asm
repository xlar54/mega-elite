;=======================================================================================
; tactics.asm - per-ship AI.
;
; Simplified port of Elite TACTICS. The original game has seven parts covering
; aggression vs. evasion, escape pods, missile launching, energy management,
; and aim-and-fire; this file now carries the chase-and-fire slice plus
; upstream-shaped energy recharge, roll-jink evasion, and enemy missile launch.
;
; Per tactics pass:
;
;   1. Build a desired steering vector from high-byte camera-frame position.
;      Aggressive ships usually turn toward the camera, but close ships and
;      failed aggression rolls turn away, as in the original TACTICS Part 7.
;   2. compute_effective_orientation copies the ship's nosev/roofv/sidev
;      into the eff_* scratch.
;   3. dot_roofv = roofv . v (signed 8x8 sum). Elite gives the pitch counter
;      the opposite sign to this dot product.
;   4. dot_sidev = sidev . v. Elite derives roll sign from side-dot sign XOR
;      the pitch-counter sign, then flips it.
;   5. self_beta/self_alpha get small original-style burst counters. The next
;      mveit_advance pass applies them so the ship's orient rotates toward
;      the ship over repeated TACTICS passes.
;
; Single routine, parameterised by ship index in X via a small per-ship
; pointer LUT (ship_orient_*, ship_pos_*, ship_self_*). Adding a third
; ship is just adding a row to each LUT -- no algorithm change.
;
; Clobbers eff_* (same scratch the renderer uses); that's safe because
; draw_cobra_at re-loads eff_* via compute_effective_orientation per ship,
; so the per-frame order is "tactics writes eff_*, mveit moves the ship,
; render rebuilds eff_* from scratch".
;=======================================================================================

TACTICS_PITCH_BURST = 3
TACTICS_PITCH_THRESHOLD = 2
TACTICS_ROLL_BURST = 3
TACTICS_ROLL_THRESHOLD = 2
TACTICS_ROLL_LOCK_MAG = 16
TACTICS_ACCEL_TOWARD = 3
TACTICS_ACCEL_TURN = $ff                ; signed -1
TACTICS_ACCEL_ATTACK_MIN = 22           ; upstream CNT2: accelerate when well aligned
TACTICS_ACCEL_BRAKE_MIN = 18            ; upstream TA9: don't brake while way off-vector
TACTICS_ROLL_JINK_CUTOFF = 250          ; upstream 2.3% random evasive roll
TACTICS_ROLL_JINK_BASE = 104
TACTICS_MISSILE_COUNT_MASK = $07
TACTICS_MISSILE_LAUNCH_MASK = $1f       ; upstream DORND & 31 against missile count
TACTICS_ENEMY_MISSILE_AI = $fe          ; AI on, hostile bit set, target field ignored
TACTICS_ENEMY_MISSILE_SPEED = 32

;---------------------------------------------------------------------------------------
; tactics_update - chase AI for one ship.
;
; Inputs:  X = ship slot index (0 = cobra A, 1 = cobra B)
; Outputs: cb_X_self_alpha / cb_X_self_beta written to burst | sign,
;          unless the corresponding dot product is zero (in which case the
;          counter is left alone).
;---------------------------------------------------------------------------------------
tactics_update:
        ; Stage per-ship pointers from the LUTs.
        lda ship_orient_lo,x
        sta cur_orient_ptr
        lda ship_orient_hi,x
        sta cur_orient_ptr+1
        lda ship_pos_lo,x
        sta cur_pos_ptr
        lda ship_pos_hi,x
        sta cur_pos_ptr+1
        lda ship_self_lo,x
        sta cur_self_ptr
        lda ship_self_hi,x
        sta cur_self_ptr+1

        lda FRIN,x
        cmp #SHIP_TYPE_MISSILE
        bne _tu_not_missile
        jmp missile_tactics_update
_tu_not_missile:
        ldx ac_xsav
        lda ship_death_timer,x
        beq _tu_live_ship
        jmp _tu_no_fire
_tu_live_ship:

        ; Upstream MVEIT only calls TACTICS for ships whose AI byte has bit 7
        ; set, but Part 3 can clear the aggression bits while leaving bit 7
        ; alive. Keep friendly/passive traffic from chasing the player unless
        ; combat code or spawn code explicitly wakes it up.
        ldy #INWK_AI
        lda (cur_pos_ptr),y
        bmi _tu_ai_on
        jmp _tu_no_fire

_tu_ai_on:
        and #ENCOUNTER_AGGRESSIVE_AI
        bne _tu_maybe_safe_zone_pirate
        jmp _tu_no_fire

_tu_maybe_safe_zone_pirate:
        ; Original TACTICS Part 3 pacifies hostile pirates in station space:
        ; once SSPR is set, a pirate loses the aggression bits in byte #32 and
        ; stops attacking. Vipers and bounty hunters do not take this path.
        lda station_safe_zone
        beq _tu_active_ai
        ldy #INWK_NEWB
        lda (cur_pos_ptr),y
        and #ENCOUNTER_HOSTILE_PIRATE_NEWB
        cmp #ENCOUNTER_HOSTILE_PIRATE_NEWB
        bne _tu_active_ai
        ldy #INWK_AI
        lda (cur_pos_ptr),y
        and #ENCOUNTER_PACIFIED_AI_MASK
        sta (cur_pos_ptr),y
        jmp _tu_no_fire

_tu_active_ai:
        jsr tactics_recharge_energy
        jsr tactics_update_energy_flags
        jsr tactics_random_roll_jink
        jsr compute_effective_orientation

        ; --- v = -ship_pos (hi-byte magnitudes; flip the sign bit per axis).
        ;     Position block layout: +0..2 = wx_lo/hi/sgn, +3..5 = wy, +6..7
        ;     = zdist (16-bit mag), +8 = z_sgn.
        ldy #1                          ; wx_hi
        lda (cur_pos_ptr),y
        sta tac_vx_mag
        iny                             ; wx_sgn
        lda (cur_pos_ptr),y
        eor #$80
        and #$80
        sta tac_vx_sgn

        ldy #4                          ; wy_hi
        lda (cur_pos_ptr),y
        sta tac_vy_mag
        iny                             ; wy_sgn
        lda (cur_pos_ptr),y
        eor #$80
        and #$80
        sta tac_vy_sgn

        ldy #7                          ; zdist hi
        lda (cur_pos_ptr),y
        sta tac_vz_mag
        iny                             ; z_sgn
        lda (cur_pos_ptr),y
        eor #$80
        and #$80
        sta tac_vz_sgn

        ; Original TACTICS Part 7 does not always chase. Very close ships
        ; head away for another pass; otherwise an aggression/random test
        ; decides whether this tactics pass steers toward or away from the
        ; player. We built v = -ship_pos above, so "away" just flips all signs.
        lda #0
        sta tac_fly_away
        ldy #INWK_Z_HI
        lda (cur_pos_ptr),y
        cmp #3
        bcs _tu_aggression_roll
        ldy #INWK_X_HI
        lda (cur_pos_ptr),y
        ldy #INWK_Y_HI
        ora (cur_pos_ptr),y
        and #$fe
        beq _tu_set_fly_away

_tu_aggression_roll:
        jsr encounter_random
        ora #$80
        ldy #INWK_AI
        cmp (cur_pos_ptr),y
        bcc _tu_vector_ready

_tu_set_fly_away:
        lda #1
        sta tac_fly_away
        lda tac_vx_sgn
        eor #$80
        sta tac_vx_sgn
        lda tac_vy_sgn
        eor #$80
        sta tac_vy_sgn
        lda tac_vz_sgn
        eor #$80
        sta tac_vz_sgn

_tu_vector_ready:
        ; --- ROOFV . v -> drives pitch.
        lda eff_roofv_xmag
        sta em_Q
        lda tac_vx_mag
        jsr elite_fmltu
        sta sa_a_mag
        lda eff_roofv_xsgn
        eor tac_vx_sgn
        and #$80
        sta sa_a_sgn

        lda eff_roofv_ymag
        sta em_Q
        lda tac_vy_mag
        jsr elite_fmltu
        sta sa_b_mag
        lda eff_roofv_ysgn
        eor tac_vy_sgn
        and #$80
        sta sa_b_sgn

        jsr signed_add
        sta sa_a_mag
        stx sa_a_sgn

        lda eff_roofv_zmag
        sta em_Q
        lda tac_vz_mag
        jsr elite_fmltu
        sta sa_b_mag
        lda eff_roofv_zsgn
        eor tac_vz_sgn
        and #$80
        sta sa_b_sgn

        jsr signed_add
        ; A = magnitude, X = sign byte. Original TACTICS stores the opposite
        ; sign from roofv . XX15 in INWK+30 before thresholding; the roll sign
        ; logic below depends on that sign even when the pitch magnitude is
        ; below threshold.
        sta tac_pitch_err
        txa
        eor #$80
        and #$80
        sta tac_pitch_sgn
        ldy #1                                  ; upstream TA11 stores sign-only first
        sta (cur_self_ptr),y                    ; INWK+30 shape: bit7=sgn, mag=0
        lda tac_pitch_err
        cmp #TACTICS_PITCH_THRESHOLD
        bcc _tu_pitch_done
        lda tac_pitch_sgn
        ora #TACTICS_PITCH_BURST                ; INWK+30-shape: bit7=sgn, 0..6=mag
        sta (cur_self_ptr),y
_tu_pitch_done:

        ; --- SIDEV . v -> drives roll.
        lda eff_sidev_xmag
        sta em_Q
        lda tac_vx_mag
        jsr elite_fmltu
        sta sa_a_mag
        lda eff_sidev_xsgn
        eor tac_vx_sgn
        and #$80
        sta sa_a_sgn

        lda eff_sidev_ymag
        sta em_Q
        lda tac_vy_mag
        jsr elite_fmltu
        sta sa_b_mag
        lda eff_sidev_ysgn
        eor tac_vy_sgn
        and #$80
        sta sa_b_sgn

        jsr signed_add
        sta sa_a_mag
        stx sa_a_sgn

        lda eff_sidev_zmag
        sta em_Q
        lda tac_vz_mag
        jsr elite_fmltu
        sta sa_b_mag
        lda eff_sidev_zsgn
        eor tac_vz_sgn
        and #$80
        sta sa_b_sgn

        jsr signed_add
        sta tac_roll_err
        stx tac_roll_sgn

        ; Original TACTICS only skips roll reseeding when the existing roll
        ; counter is already large (ASL INWK+29, CMP #32). Our normal AI burst
        ; is small, so this usually allows a fresh sign decision every tick.
        ldy #0
        lda (cur_self_ptr),y
        and #$7f
        cmp #TACTICS_ROLL_LOCK_MAG
        bcs _tu_roll_done

        lda tac_roll_sgn
        eor tac_pitch_sgn
        and #$80
        eor #$80
        sta tac_roll_sgn
        sta (cur_self_ptr),y                    ; upstream TA12 sign-only, mag=0
        lda tac_roll_err
        cmp #TACTICS_ROLL_THRESHOLD
        bcc _tu_roll_done

        lda tac_roll_sgn
        ora #TACTICS_ROLL_BURST                 ; INWK+29-shape
        sta (cur_self_ptr),y
_tu_roll_done:

        ; --- NOSEV . v -> facing alignment for laser fire.
        ; Positive means the ship's nose is pointing toward the player. The
        ; side/roof errors above are compared to this forward component using
        ; an approximate tan(30 degrees) limit: forward/2 + forward/16.
        lda eff_nosev_xmag
        sta em_Q
        lda tac_vx_mag
        jsr elite_fmltu
        sta sa_a_mag
        lda eff_nosev_xsgn
        eor tac_vx_sgn
        and #$80
        sta sa_a_sgn

        lda eff_nosev_ymag
        sta em_Q
        lda tac_vy_mag
        jsr elite_fmltu
        sta sa_b_mag
        lda eff_nosev_ysgn
        eor tac_vy_sgn
        and #$80
        sta sa_b_sgn

        jsr signed_add
        sta sa_a_mag
        stx sa_a_sgn

        lda eff_nosev_zmag
        sta em_Q
        lda tac_vz_mag
        jsr elite_fmltu
        sta sa_b_mag
        lda eff_nosev_zsgn
        eor tac_vz_sgn
        and #$80
        sta sa_b_sgn

        jsr signed_add
        sta tac_nose_align
        stx tac_nose_sgn
        txa
        ldx tac_fly_away
        beq _tu_fire_sgn_ready
        eor #$80
_tu_fire_sgn_ready:
        sta tac_fire_nose_sgn

        ; Exact centreline fly-bys can put the target directly behind the
        ; hostile: nose dot is strongly negative, but roof/side dot products
        ; are both near zero, so no pitch or roll gets seeded and the ship can
        ; brake to speed 0. Nudge beta in a stable per-slot direction to break
        ; that 180-degree deadlock, then the normal dot-product steering takes
        ; over on later frames.
        jsr tactics_break_turn_deadlock

        ; Original TACTICS writes INWK+28 acceleration here. MVEIT applies it
        ; to speed, so hostile ships slow while turning and speed up once the
        ; nose is lined up for an attack pass.
        jsr tactics_update_acceleration

        ;-------------------------------------------------------------------
        ; Hostile-ship laser fire. Only ships flagged hostile via NEWB bit 2
        ; shoot, only inside the original high-byte range cube, and only when
        ; the ship's nose is within roughly 30 degrees of the player.
        ; Front-half shots drain FS; rear-half shots drain AS. Once inside the
        ; aim cone, an individual shot can still miss; hits are the only shots
        ; allowed to land in the bottom-centre +/-20px band.
        ;-------------------------------------------------------------------
        ldy #INWK_NEWB
        lda (cur_pos_ptr),y
        and #ENCOUNTER_HOSTILE_NEWB
        beq _tu_no_fire

        ; Original TACTICS Part 5 is only reached once the ship's energy has
        ; fallen to half or less: low-energy ships may launch a missile before
        ; trying the laser path.
        lda tac_low_energy
        beq _tu_skip_missile_launch
        jsr tactics_try_launch_missile
        bcs _tu_no_fire
_tu_skip_missile_launch:

        ; Original TACTICS Part 6 also checks the blueprint weapon byte. Ships
        ; with no laser power can still chase and launch missiles, but do not
        ; paint damage lines at the player.
        ldx ac_xsav
        lda ship_laser_power,x
        beq _tu_no_fire

        ; Original TACTICS Part 6 gates enemy laser checks with:
        ; (x_hi | y_hi | z_hi) & %11100000 == 0. It is a cube-shaped
        ; high-byte range check, not a true distance calculation.
        ldy #INWK_X_HI
        lda (cur_pos_ptr),y
        ldy #INWK_Y_HI
        ora (cur_pos_ptr),y
        ldy #INWK_Z_HI
        ora (cur_pos_ptr),y
        and #ENEMY_FIRE_RANGE_MASK
        bne _tu_no_fire

        lda mcnt
        eor ac_xsav
        and #ENEMY_FIRE_RATE_MASK
        bne _tu_no_fire                         ; not a fire frame this tick

        lda tac_fire_nose_sgn
        bmi _tu_no_fire                         ; not facing the player
        lda tac_nose_align
        beq _tu_no_fire
        lsr
        sta tac_aim_limit
        lda tac_nose_align
        lsr
        lsr
        lsr
        lsr
        clc
        adc tac_aim_limit
        sta tac_aim_limit                       ; ~= forward * tan(30deg)

        lda tac_pitch_err
        cmp tac_aim_limit
        bcs _tu_no_fire
        lda tac_roll_err
        cmp tac_aim_limit
        bcs _tu_no_fire

        ; Inside the aim cone, but individual shots can still miss.
        jsr encounter_random
        and #$03
        bne _tu_fire_hit

        ; Visible miss: keep it away from the centre-hit band and from the
        ; viewport corners. Even though the laser is visible, no damage lands.
        lda #0
        sta tac_fire_hit
        jsr encounter_random
        and #$01
        bne _tu_fire_miss_right
        jsr encounter_random
        and #$1f
        clc
        adc #ENEMY_FIRE_MISS_LEFT_X_BASE
        bra _tu_store_fire_x
_tu_fire_miss_right:
        jsr encounter_random
        and #$1f
        clc
        adc #ENEMY_FIRE_MISS_RIGHT_X_BASE
        bra _tu_store_fire_x

_tu_fire_hit:
        ; Real hit: bottom centre +/-20 px. Bias is acceptable here; the
        ; important rule is that damage only comes from this centre band.
        lda #1
        sta tac_fire_hit
        jsr encounter_random
        and #$3f
        cmp #41
        bcc _tu_hit_x_range_ok
        sbc #41
_tu_hit_x_range_ok:
        clc
        adc #ENEMY_FIRE_HIT_X_BASE

_tu_store_fire_x:
        sta tac_fire_x
        ; Light the visible laser line on this slot for a few frames. ac_xsav
        ; was set by the tactics-loop caller in animate_cobra before this
        ; jsr nest, so it still holds the slot index even though tactics_update
        ; itself has clobbered X.
        ldx ac_xsav
        lda #ENEMY_FIRE_VIS_FRAMES
        sta ship_fire_visible,x
        lda tac_fire_x
        sta ship_fire_x_lo,x

        ; Miss paths stop here after drawing the laser.
        lda tac_fire_hit
        beq _tu_no_fire

        ; player_apply_laser_hit applies ENEMY_FIRE_DAMAGE to the appropriate
        ; fore/aft shield, spilling into the energy banks, and sets
        ; enemy_kill_pending for the main loop to consume on the next
        ; iteration if energy is exhausted.
        ldy #INWK_Z_SGN
        lda (cur_pos_ptr),y
        and #$80
        sta enemy_laser_rear_hit
        jsr player_apply_laser_hit
_tu_no_fire:
        rts


;---------------------------------------------------------------------------------------
; tactics_break_turn_deadlock - seed a pitch turn for the exact 180-degree case.
;
; This catches a port-specific pathological case caused by spawning Vipers
; straight out of the Coriolis mouth on the player's centreline. With the player
; directly behind the ship, roofv/sidev errors are too small to choose a turn,
; but the ship is definitely facing away. The original's random/aggression path
; tends to avoid such perfectly symmetric setup; this gives our deterministic
; station launch the same escape route.
;---------------------------------------------------------------------------------------
tactics_break_turn_deadlock:
        ldy #INWK_NEWB
        lda (cur_pos_ptr),y
        and #ENCOUNTER_HOSTILE_NEWB
        beq _tbtd_done

        lda tac_nose_sgn
        bpl _tbtd_done
        lda tac_nose_align
        cmp #TACTICS_ACCEL_BRAKE_MIN
        bcc _tbtd_done
        lda tac_pitch_err
        cmp #TACTICS_PITCH_THRESHOLD
        bcs _tbtd_done
        lda tac_roll_err
        cmp #TACTICS_ROLL_THRESHOLD
        bcs _tbtd_done

        ldy #1                                  ; beta
        lda (cur_self_ptr),y
        and #$7f
        bne _tbtd_done

        ; Alternate the initial pitch direction by slot/frame so multiple cops
        ; do not peel off in the exact same curve.
        lda mcnt
        eor ac_xsav
        and #$80
        ora #TACTICS_PITCH_BURST
        ldy #1
        sta (cur_self_ptr),y
_tbtd_done:
        rts


;---------------------------------------------------------------------------------------
; tactics_update_acceleration - original-style acceleration decision.
;
; Hostiles accelerate using the original TA6/TA9 shape:
;   * nose aligned with target and >= CNT2 -> +3 attack acceleration
;   * nose only slightly off/away and >= 18 -> -1 braking turn
;   * nose way off-vector (<18) -> no acceleration change
;
; That last case matters: if we brake while the ship is still far from its
; turn vector, it can bleed down to speed 0 after a fly-by and appear frozen.
;---------------------------------------------------------------------------------------
tactics_update_acceleration:
        ldy #INWK_NEWB
        lda (cur_pos_ptr),y
        and #ENCOUNTER_HOSTILE_NEWB
        beq _tua_clear

        lda tac_nose_sgn
        bmi _tua_maybe_brake
        lda tac_nose_align
        cmp #TACTICS_ACCEL_ATTACK_MIN
        bcc _tua_maybe_brake

        lda #TACTICS_ACCEL_TOWARD
        sta tac_accel_value
        bra _tua_store

_tua_maybe_brake:
        lda tac_nose_align
        cmp #TACTICS_ACCEL_BRAKE_MIN
        bcc _tua_clear
        lda #TACTICS_ACCEL_TURN
        sta tac_accel_value
        bra _tua_store

_tua_clear:
        lda #0
        sta tac_accel_value

_tua_store:
        ldy #INWK_ACCEL
        lda tac_accel_value
        sta (cur_pos_ptr),y
        rts


;---------------------------------------------------------------------------------------
; tactics_recharge_energy / tactics_update_energy_flags
;
; Upstream TACTICS Part 2 recharges byte #35 by one until it reaches the
; blueprint maximum. Part 4 then uses the max-energy byte to decide whether
; the ship is healthy enough to go straight to lasers or low enough to consider
; missile launch first. We cache blueprint max energy per slot at spawn time,
; so this stays resident and bank-1-free.
;---------------------------------------------------------------------------------------
tactics_recharge_energy:
        ldx ac_xsav
        lda ship_energy_max,x
        beq _tre_done
        sta tac_energy_max
        ldy #INWK_ENERGY
        lda (cur_pos_ptr),y
        cmp tac_energy_max
        bcs _tre_done
        clc
        adc #1
        sta (cur_pos_ptr),y
_tre_done:
        rts


tactics_update_energy_flags:
        lda #0
        sta tac_low_energy

        ldx ac_xsav
        lda ship_energy_max,x
        beq _tuef_done
        sta tac_energy_max

        ldy #INWK_ENERGY
        lda (cur_pos_ptr),y
        sta tac_current_energy

        lda tac_energy_max
        lsr a
        cmp tac_current_energy
        bcc _tuef_done                  ; current > max/2: healthy laser path

        lda #1
        sta tac_low_energy              ; current <= max/2: may try missiles
_tuef_done:
        rts


;---------------------------------------------------------------------------------------
; tactics_random_roll_jink - upstream TACTICS Part 4 evasive roll.
;
; Roughly 2.3% of tactics passes seed a noticeably large roll counter. Because
; the normal roll steering refuses to overwrite a large active roll, this gives
; ships occasional breaks from perfectly smooth pursuit without changing the
; main Part 7 vector math.
;---------------------------------------------------------------------------------------
tactics_random_roll_jink:
        jsr encounter_random
        cmp #TACTICS_ROLL_JINK_CUTOFF
        bcc _trrj_done
        jsr encounter_random
        ora #TACTICS_ROLL_JINK_BASE
        ldy #0
        sta (cur_self_ptr),y
_trrj_done:
        rts


;---------------------------------------------------------------------------------------
; tactics_try_launch_missile - upstream-shaped enemy missile launch.
;
; TACTICS Part 5 checks INWK+31 bits 0..2, rolls DORND & 31 against that
; count, skips while ECM is active, then spawns a hostile missile child from
; the current ship. Return C=1 if a missile was launched, C=0 otherwise.
;---------------------------------------------------------------------------------------
tactics_try_launch_missile:
        ldy #INWK_EXPL
        lda (cur_pos_ptr),y
        and #TACTICS_MISSILE_COUNT_MASK
        beq _ttlm_no_launch
        sta tac_missile_count

        lda ecm_timer
        bne _ttlm_no_launch

        jsr encounter_random
        and #TACTICS_MISSILE_LAUNCH_MASK
        cmp tac_missile_count
        bcs _ttlm_no_launch

        lda cur_pos_ptr
        sta pos_a_ptr
        lda cur_pos_ptr+1
        sta pos_a_ptr+1
        lda cur_orient_ptr
        sta pos_b_ptr
        lda cur_orient_ptr+1
        sta pos_b_ptr+1

        jsr find_free_ship_slot
        bcc _ttlm_no_launch
        stx tac_missile_slot

        ; Consume one of the parent ship's blueprint-backed missiles. The
        ; low three bits are the count; this path only runs when they are
        ; non-zero, so subtracting one preserves any upper metadata bits.
        ldy #INWK_EXPL
        lda (pos_a_ptr),y
        sec
        sbc #1
        sta (pos_a_ptr),y

        ldx tac_missile_slot
        lda #SHIP_TYPE_MISSILE
        jsr spawn_ship

        ; Like SFS1, the missile starts from the parent ship's current camera
        ; position and orientation. Its own missile tactics will home it onto
        ; the player on subsequent frames.
        ldx tac_missile_slot
        lda ship_pos_lo,x
        sta cur_pos_ptr
        lda ship_pos_hi,x
        sta cur_pos_ptr+1
        ldy #INWK_Z_SGN
_ttlm_copy_pos:
        lda (pos_a_ptr),y
        sta (cur_pos_ptr),y
        dey
        bpl _ttlm_copy_pos

        ldy #INWK_SPEED
        lda #TACTICS_ENEMY_MISSILE_SPEED
        sta (cur_pos_ptr),y
        ldy #INWK_ACCEL
        lda #0
        sta (cur_pos_ptr),y
        ldy #INWK_EXPL
        sta (cur_pos_ptr),y
        ldy #INWK_AI
        lda #TACTICS_ENEMY_MISSILE_AI
        sta (cur_pos_ptr),y

        lda ship_self_lo,x
        sta cur_self_ptr
        lda ship_self_hi,x
        sta cur_self_ptr+1
        ldy #1
        lda #0
_ttlm_clear_self:
        sta (cur_self_ptr),y
        dey
        bpl _ttlm_clear_self

        lda ship_orient_lo,x
        sta cur_orient_ptr
        lda ship_orient_hi,x
        sta cur_orient_ptr+1
        ldy #17
_ttlm_copy_orient:
        lda (pos_b_ptr),y
        sta (cur_orient_ptr),y
        dey
        bpl _ttlm_copy_orient

        jsr flight_message_show_incoming_missile
        lda #4
        jsr audio_play
        sec
        rts

_ttlm_no_launch:
        clc
        rts


;---------------------------------------------------------------------------------------
; Per-axis -ship_pos scratch. Reused across every per-frame invocation of
; tactics_update (each invocation overwrites it before any reads); only
; live for the duration of a single call.
;---------------------------------------------------------------------------------------
tac_vx_mag: .byte 0
tac_vx_sgn: .byte 0
tac_vy_mag: .byte 0
tac_vy_sgn: .byte 0
tac_vz_mag: .byte 0
tac_vz_sgn: .byte 0
tac_pitch_err:.byte 0
tac_pitch_sgn:.byte 0
tac_roll_err: .byte 0
tac_nose_align:.byte 0
tac_nose_sgn:  .byte 0
tac_aim_limit: .byte 0
tac_fire_x:    .byte 0
tac_fire_hit:  .byte 0
tac_roll_sgn:  .byte 0
tac_accel_value:.byte 0
tac_fly_away:  .byte 0
tac_fire_nose_sgn:.byte 0
tac_missile_count:.byte 0
tac_missile_slot:.byte 0
tac_energy_max:.byte 0
tac_current_energy:.byte 0
tac_low_energy:.byte 0
