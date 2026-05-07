;=======================================================================================
; tactics.asm - per-ship AI ("turn toward the player") for cobras A and B.
;
; Simplified port of Elite TACTICS Part 7. The original game has seven parts
; covering aggression vs. evasion, escape pods, missile launching, energy
; management, and aim-and-fire; this is just the part that rotates a ship's
; orientation block so its nose tracks the player. Firing, missiles, and
; damage live in cockpit / combat code that hasn't been written yet.
;
; Each frame, for each ship X:
;
;   1. Build v = -X_pos. Use X's high-byte camera-frame coordinates with the
;      sign byte flipped, so v points from X toward the camera origin.
;   2. compute_effective_orientation copies X's nosev/roofv/sidev into the
;      eff_* scratch.
;   3. dot_roofv = roofv . v (signed 8x8 sum). Sign drives pitch direction:
;      positive  -> player above X in X's frame -> pitch up.
;   4. dot_sidev = sidev . v. Sign drives roll direction.
;   5. self_beta_mag = self_alpha_mag = TACTICS_RATE; signs come from the
;      dot products. The next mveit_advance pass applies them so X's orient
;      rotates toward the player.
;
; Both routines clobber eff_* (same scratch the renderer uses); that's safe
; because draw_cobra_at re-loads eff_* via compute_effective_orientation per
; ship, so the per-frame order is "tactics writes eff_*, mveit moves the
; ship, render rebuilds eff_* from scratch".
;=======================================================================================

TACTICS_RATE = 4

;---------------------------------------------------------------------------------------
; tactics_update_b - chase AI for cobra B.
;---------------------------------------------------------------------------------------
tactics_update_b:
        lda #<cb_b_nosev
        sta cur_orient_ptr
        lda #>cb_b_nosev
        sta cur_orient_ptr+1
        jsr compute_effective_orientation

        ; v = -B_pos (hi-byte magnitudes; flip the sign byte per axis).
        lda cb_b_wx_hi
        sta tac_vx_mag
        lda cb_b_wx_sgn
        eor #$80
        and #$80
        sta tac_vx_sgn

        lda cb_b_wy_hi
        sta tac_vy_mag
        lda cb_b_wy_sgn
        eor #$80
        and #$80
        sta tac_vy_sgn

        lda cb_b_zdist+1
        sta tac_vz_mag
        lda cb_b_z_sgn
        eor #$80
        and #$80
        sta tac_vz_sgn

        ; --- ROOFV . v -> drives pitch. ---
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
        ; pitch counter alone so B doesn't pointlessly oscillate when the
        ; player happens to lie on B's roofv plane.
        cmp #0
        beq _tub_pitch_done
        txa
        and #$80
        ora #TACTICS_RATE                       ; INWK+30-shape: bit7=sgn, 0..6=mag
        sta cb_b_self_beta
_tub_pitch_done:

        ; --- SIDEV . v -> drives roll. ---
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
        beq _tub_roll_done
        txa
        and #$80
        ora #TACTICS_RATE                       ; INWK+29-shape
        sta cb_b_self_alpha
_tub_roll_done:
        rts


;---------------------------------------------------------------------------------------
; tactics_update_a - chase AI for cobra A. Same as _b but reads cobra A's
; state. A's z component lives split across cb_a_zdist (16-bit magnitude) +
; cb_a_z_sgn rather than the contiguous cb_b_zdist + cb_b_z_sgn layout, so
; the v-vector setup differs slightly.
;---------------------------------------------------------------------------------------
tactics_update_a:
        lda #<cb_a_nosev
        sta cur_orient_ptr
        lda #>cb_a_nosev
        sta cur_orient_ptr+1
        jsr compute_effective_orientation

        lda cb_a_wx_hi
        sta tac_vx_mag
        lda cb_a_wx_sgn
        eor #$80
        and #$80
        sta tac_vx_sgn

        lda cb_a_wy_hi
        sta tac_vy_mag
        lda cb_a_wy_sgn
        eor #$80
        and #$80
        sta tac_vy_sgn

        lda cb_a_zdist+1
        sta tac_vz_mag
        lda cb_a_z_sgn
        eor #$80
        and #$80
        sta tac_vz_sgn

        ; --- ROOFV . v -> drives pitch ---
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
        cmp #0
        beq _tua_pitch_done
        txa
        and #$80
        ora #TACTICS_RATE
        sta cb_a_self_beta
_tua_pitch_done:

        ; --- SIDEV . v -> drives roll ---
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
        beq _tua_roll_done
        txa
        and #$80
        ora #TACTICS_RATE
        sta cb_a_self_alpha
_tua_roll_done:
        rts


;---------------------------------------------------------------------------------------
; Per-axis -B_pos scratch shared by both update routines.
;---------------------------------------------------------------------------------------
tac_vx_mag: .byte 0
tac_vx_sgn: .byte 0
tac_vy_mag: .byte 0
tac_vy_sgn: .byte 0
tac_vz_mag: .byte 0
tac_vz_sgn: .byte 0
