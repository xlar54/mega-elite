;=======================================================================================
; tactics.asm - per-ship AI ("turn toward the player").
;
; Simplified port of Elite TACTICS Part 7. The original game has seven parts
; covering aggression vs. evasion, escape pods, missile launching, energy
; management, and aim-and-fire; this is just the part that rotates a ship's
; orientation block so its nose tracks the player. Firing, missiles, and
; damage live in cockpit / combat code that hasn't been written yet.
;
; Per ship per frame:
;
;   1. Build v = -ship_pos. Use the high-byte camera-frame coordinates with
;      the sign byte flipped, so v points from the ship toward the camera.
;   2. compute_effective_orientation copies the ship's nosev/roofv/sidev
;      into the eff_* scratch.
;   3. dot_roofv = roofv . v (signed 8x8 sum). Sign drives pitch direction:
;      positive -> player above ship in ship's frame -> pitch up.
;   4. dot_sidev = sidev . v. Sign drives roll direction.
;   5. self_beta = self_alpha = TACTICS_RATE | sign-bit. The next
;      mveit_advance pass applies them so the ship's orient rotates
;      toward the player.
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

TACTICS_RATE = 4

;---------------------------------------------------------------------------------------
; tactics_update - chase AI for one ship.
;
; Inputs:  X = ship slot index (0 = cobra A, 1 = cobra B)
; Outputs: cb_X_self_alpha / cb_X_self_beta written to TACTICS_RATE | sign,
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
        ; A = magnitude, X = sign byte. If magnitude is zero, leave the
        ; pitch counter alone so the ship doesn't pointlessly oscillate when
        ; the player happens to lie on its roofv plane.
        cmp #0
        beq _tu_pitch_done
        txa
        and #$80
        ora #TACTICS_RATE                       ; INWK+30-shape: bit7=sgn, 0..6=mag
        ldy #1                                  ; +1 in self block = beta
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
        cmp #0
        beq _tu_roll_done
        txa
        and #$80
        ora #TACTICS_RATE                       ; INWK+29-shape
        ldy #0                                  ; +0 in self block = alpha
        sta (cur_self_ptr),y
_tu_roll_done:
        rts


;---------------------------------------------------------------------------------------
; Per-ship pointer LUTs. Indexed by slot (0 = A, 1 = B). Adding a third
; ship means adding a row to each table; the routine itself doesn't change.
;---------------------------------------------------------------------------------------
ship_orient_lo: .byte <cb_a_nosev,      <cb_b_nosev
ship_orient_hi: .byte >cb_a_nosev,      >cb_b_nosev
ship_pos_lo:    .byte <cb_a_wx_lo,      <cb_b_wx_lo
ship_pos_hi:    .byte >cb_a_wx_lo,      >cb_b_wx_lo
ship_self_lo:   .byte <cb_a_self_alpha, <cb_b_self_alpha
ship_self_hi:   .byte >cb_a_self_alpha, >cb_b_self_alpha


;---------------------------------------------------------------------------------------
; Per-axis -ship_pos scratch. Shared across both invocations of tactics_update
; per frame (caller for ship A overwrites them when calling for ship B); only
; live for the duration of a single tactics_update call.
;---------------------------------------------------------------------------------------
tac_vx_mag: .byte 0
tac_vx_sgn: .byte 0
tac_vy_mag: .byte 0
tac_vy_sgn: .byte 0
tac_vz_mag: .byte 0
tac_vz_sgn: .byte 0
