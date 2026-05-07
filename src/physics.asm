;=======================================================================================
; physics.asm - sign-magnitude math, small-angle rotation primitives, MVEIT,
; and TIDY orthonormalization. The "physics layer" between the elite_math.asm
; HW-multiplier wrappers and the higher-level render / tactics / cockpit code.
;
; Contents (will grow as more pieces move out of cobra.asm):
;
;   --- Math primitives ---
;     signed_sin           : 8-bit signed-mag sin(angle / 4) lookup
;     smooth_signed_sin    : same with linear interpolation between SNE entries
;     signed_add           : 8-bit + 8-bit signed-mag add (no saturation)
;     signed_add_sat       : same, saturating to 255 instead of wrapping
;     sm16_add             : 16-bit + 16-bit signed-mag add
;     camera_axis_add      : 16-bit signed-mag base + 8-bit signed-mag delta
;
;   --- Rotation primitives ---
;     rotate_pos_pair_inplace : Minsky-form 16-bit rotation of two axes
;     rotate_orient_xy_inplace / rotate_orient_yz_inplace : packed 8-bit
;       rotation of two components of a 4-byte orient vector
;     rotate_8bit_pair       : shared back-end for the orient_*_inplace pair
;
; Higher-level physics (compute_ship_velocity, mveit_advance, tidy_ship,
; etc.) will move here in subsequent commits.
;=======================================================================================


;---------------------------------------------------------------------------------------
; signed_sin(angle in A) - return (mag in A, sign byte in X) for sin(angle) where
; angle is 0..255 representing 0..2pi (8-bit so we get 4x finer rate granularity
; than the SNE table itself; the lookup divides by 4).
;
; SNE has 32 entries spanning 0..pi (always positive |sin|). For full 2pi we map:
;   0..127   -> positive half: mag = SNE[A>>2], sign = +
;   128..255 -> negative half: mag = SNE[(A-128)>>2], sign = -
;---------------------------------------------------------------------------------------
signed_sin:
        cmp #128
        bcs _ss_neg
        lsr
        lsr
        tax
        lda sne_table,x
        ldx #$00
        rts
_ss_neg:
        sec
        sbc #128
        lsr
        lsr
        tax
        lda sne_table,x
        ldx #$80
        rts


;---------------------------------------------------------------------------------------
; smooth_signed_sin(angle in A) - same contract as signed_sin (A=mag, X=sgn) but
; linearly interpolates between SNE entries so sin changes by ~3-6 per angle
; step instead of stepping by 12-25 every 4 angles. Used by
; set_orientation_from_yaw to seed each ship's initial orientation block.
;
; interpolation: i = (a' & 31), frac = (a' & 3) where a' is the angle reduced
; to [0,127]; result = SNE[i] + frac * (SNE[i+1] - SNE[i]) / 4. SNE[32] is
; treated as 0 (sin(pi) = 0) so the curve closes cleanly.
;
; Uses the hardware multiplier; safe to call between any project_rotated
; invocations because each routine writes all MULTINA/MULTINB bytes before
; reading MULTOUT.
;---------------------------------------------------------------------------------------
smooth_signed_sin:
        cmp #128
        bcs _smss_neg
        sta _smss_a
        lda #$00
        sta _smss_sgn
        bra _smss_main
_smss_neg:
        sec
        sbc #128
        sta _smss_a
        lda #$80
        sta _smss_sgn
_smss_main:
        ; i = a >> 2, frac = a & 3
        lda _smss_a
        lsr
        lsr
        tax
        lda sne_table,x
        sta _smss_base
        inx
        cpx #32
        bcs _smss_next_zero
        lda sne_table,x
        bra _smss_diff
_smss_next_zero:
        lda #0                          ; SNE[32] = sin(pi) = 0
_smss_diff:
        sec
        sbc _smss_base                  ; A = next - base (signed 8-bit)
        sta _smss_delta

        lda _smss_a
        and #$03
        sta _smss_frac
        beq _smss_no_corr               ; frac=0 -> base unchanged

        bit _smss_delta
        bmi _smss_neg_delta

        ; Positive delta: correction = (delta * frac) / 4, add to base.
        lda _smss_delta
        sta MULTINA
        lda #0
        sta MULTINA+1
        sta MULTINA+2
        sta MULTINA+3
        lda _smss_frac
        sta MULTINB
        lda #0
        sta MULTINB+1
        sta MULTINB+2
        sta MULTINB+3
        lda MULTOUT
        lsr
        lsr
        clc
        adc _smss_base
        bra _smss_done

_smss_neg_delta:
        ; |delta| = -delta; correction = (|delta| * frac) / 4, subtract from base.
        sec
        lda #0
        sbc _smss_delta
        sta MULTINA
        lda #0
        sta MULTINA+1
        sta MULTINA+2
        sta MULTINA+3
        lda _smss_frac
        sta MULTINB
        lda #0
        sta MULTINB+1
        sta MULTINB+2
        sta MULTINB+3
        lda MULTOUT
        lsr
        lsr
        sta _smss_corr
        sec
        lda _smss_base
        sbc _smss_corr
        bra _smss_done

_smss_no_corr:
        lda _smss_base

_smss_done:
        ldx _smss_sgn
        rts

_smss_a:    .byte 0
_smss_sgn:  .byte 0
_smss_base: .byte 0
_smss_delta:.byte 0
_smss_frac: .byte 0
_smss_corr: .byte 0



;---------------------------------------------------------------------------------------
; signed_add - adds (sa_a_mag, sa_a_sgn) + (sa_b_mag, sa_b_sgn). Sign-magnitude:
; sgn byte has bit7 = 1 means negative. Returns (A=mag, X=sgn).
;
; Same-sign case: mag = a+b, sign = a's. Different-sign case: subtract the smaller
; mag from the bigger and inherit that one's sign. For our use both inputs are
; products (FMLTU output) capped at 127 each, so a+b fits in 8 bits unsigned.
;---------------------------------------------------------------------------------------
signed_add:
        lda sa_a_sgn
        eor sa_b_sgn
        and #$80
        beq _sa_same

        ; different signs: subtract magnitudes
        lda sa_a_mag
        cmp sa_b_mag
        bcs _sa_a_bigger
        lda sa_b_mag
        sec
        sbc sa_a_mag
        ldx sa_b_sgn
        rts
_sa_a_bigger:
        sec
        sbc sa_b_mag
        ldx sa_a_sgn
        rts

_sa_same:
        clc
        lda sa_a_mag
        adc sa_b_mag
        ldx sa_a_sgn
        rts


;---------------------------------------------------------------------------------------
; signed_add_sat - 8-bit sign-magnitude add with magnitude saturation at 255
; instead of wrapping. Used by the per-frame orientation-vector rotation, where
; the 8-bit packed storage cannot grow beyond 255 without losing the value's
; sign (since the high bit isn't reserved). Different-sign case can never
; overflow (it's a subtraction); only same-sign needs the clamp.
;
; Inputs:  sa_a_mag, sa_a_sgn, sa_b_mag, sa_b_sgn
; Outputs: A = mag (clamped 0..255), X = sign byte
;---------------------------------------------------------------------------------------
signed_add_sat:
        lda sa_a_sgn
        eor sa_b_sgn
        and #$80
        beq _sas_same

        ; Different signs: subtract smaller magnitude from larger (no overflow).
        lda sa_a_mag
        cmp sa_b_mag
        bcs _sas_a_bigger
        lda sa_b_mag
        sec
        sbc sa_a_mag
        ldx sa_b_sgn
        rts
_sas_a_bigger:
        sec
        sbc sa_b_mag
        ldx sa_a_sgn
        rts

_sas_same:
        clc
        lda sa_a_mag
        adc sa_b_mag
        bcc _sas_no_overflow
        lda #255                        ; saturate
_sas_no_overflow:
        ldx sa_a_sgn
        rts


;---------------------------------------------------------------------------------------
; sm16_add - 16-bit + 16-bit sign-magnitude add. Used by the camera roll
; transform in compute_target_camera_position, which combines two 16-bit
; signed products (cr*cx +/- sr*cy etc.).
;
; Inputs:  sma_a_lo/hi/sgn, sma_b_lo/hi/sgn
; Outputs: sma_out_lo/hi/sgn
;---------------------------------------------------------------------------------------
sm16_add:
        lda sma_a_sgn
        eor sma_b_sgn
        and #$80
        beq _sm16_same

        ; Different signs: pick the larger |.| and subtract the smaller.
        lda sma_a_hi
        cmp sma_b_hi
        bcc _sm16_b_bigger              ; a_hi < b_hi
        bne _sm16_a_bigger               ; a_hi > b_hi
        lda sma_a_lo
        cmp sma_b_lo
        bcc _sm16_b_bigger              ; a_lo < b_lo (a_hi == b_hi)
        ; else |a| >= |b|: result = a - b, sign = a's
_sm16_a_bigger:
        sec
        lda sma_a_lo
        sbc sma_b_lo
        sta sma_out_lo
        lda sma_a_hi
        sbc sma_b_hi
        sta sma_out_hi
        lda sma_a_sgn
        sta sma_out_sgn
        rts
_sm16_b_bigger:
        sec
        lda sma_b_lo
        sbc sma_a_lo
        sta sma_out_lo
        lda sma_b_hi
        sbc sma_a_hi
        sta sma_out_hi
        lda sma_b_sgn
        sta sma_out_sgn
        rts

_sm16_same:
        clc
        lda sma_a_lo
        adc sma_b_lo
        sta sma_out_lo
        lda sma_a_hi
        adc sma_b_hi
        sta sma_out_hi
        lda sma_a_sgn
        sta sma_out_sgn
        rts


;---------------------------------------------------------------------------------------
; camera_axis_add - add a 16-bit sign-magnitude camera-space centre axis to an
; 8-bit sign-magnitude rotated vertex axis.
;
; Inputs:  ca_base_lo/hi/sgn, ca_delta_mag/sgn
; Outputs: ca_out_lo/hi/sgn
;---------------------------------------------------------------------------------------
camera_axis_add:
        lda ca_base_sgn
        eor ca_delta_sgn
        and #$80
        beq _caa_same

        ; Different signs: subtract the smaller magnitude from the larger.
        lda ca_base_hi
        bne _caa_base_bigger            ; any high byte beats 8-bit delta
        lda ca_base_lo
        cmp ca_delta_mag
        bcs _caa_base_bigger

        sec
        lda ca_delta_mag
        sbc ca_base_lo
        sta ca_out_lo
        lda #0
        sta ca_out_hi
        lda ca_delta_sgn
        sta ca_out_sgn
        rts

_caa_base_bigger:
        sec
        lda ca_base_lo
        sbc ca_delta_mag
        sta ca_out_lo
        lda ca_base_hi
        sbc #0
        sta ca_out_hi
        lda ca_base_sgn
        sta ca_out_sgn
        rts

_caa_same:
        clc
        lda ca_base_lo
        adc ca_delta_mag
        sta ca_out_lo
        lda ca_base_hi
        adc #0
        sta ca_out_hi
        lda ca_base_sgn
        sta ca_out_sgn
        rts


;---------------------------------------------------------------------------------------
; rotate_pos_pair_inplace - small-angle rotation of two 16-bit signed-magnitude
; axes by an 8-bit signed angle (theta), Minsky form:
;
;   step 1: new_a = a - b * theta / 256       (uses OLD b)
;   step 2: new_b = b + new_a * theta / 256   (uses just-updated a)
;
; This matches Elite's MVEIT Part 5 sequence (elite-source.asm:41212), which
; interleaves alpha and beta rotations using the latest value at each step.
; The Minsky reordering -- apply delta_a before computing delta_b -- is
; area-preserving to second order in theta, so position magnitudes don't
; drift the way standard linearized rotation (compute both deltas from old
; values, then apply) does. Reduces the cleanup work TIDY has to do later.
;
; Inputs:  pos_a_ptr -> 3 bytes (lo, hi, sgn) for axis a
;          pos_b_ptr -> 3 bytes (lo, hi, sgn) for axis b
;          rot_theta_mag, rot_theta_sgn (8-bit signed-magnitude)
; Outputs: pos_a_ptr's and pos_b_ptr's bytes mutated in place.
;---------------------------------------------------------------------------------------
rotate_pos_pair_inplace:
        ; --- delta_a = -b * theta / 256 (16-bit signed-mag, sign flipped, OLD b) ---
        ldy #0
        lda (pos_b_ptr),y
        sta MULTINA
        iny
        lda (pos_b_ptr),y
        sta MULTINA+1
        lda #0
        sta MULTINA+2
        sta MULTINA+3
        lda rot_theta_mag
        sta MULTINB
        lda #0
        sta MULTINB+1
        sta MULTINB+2
        sta MULTINB+3
        lda MULTOUT+1
        sta _rp_delta_a_lo
        lda MULTOUT+2
        sta _rp_delta_a_hi
        ldy #2
        lda (pos_b_ptr),y
        eor rot_theta_sgn
        eor #$80                        ; flip for the leading minus on delta_a
        and #$80
        sta _rp_delta_a_sgn

        ; --- a = a + delta_a (sm16_add) -- apply NOW so step 2 sees new a ---
        ldy #0
        lda (pos_a_ptr),y
        sta sma_a_lo
        iny
        lda (pos_a_ptr),y
        sta sma_a_hi
        ldy #2
        lda (pos_a_ptr),y
        sta sma_a_sgn
        lda _rp_delta_a_lo
        sta sma_b_lo
        lda _rp_delta_a_hi
        sta sma_b_hi
        lda _rp_delta_a_sgn
        sta sma_b_sgn
        jsr sm16_add
        ldy #0
        lda sma_out_lo
        sta (pos_a_ptr),y
        iny
        lda sma_out_hi
        sta (pos_a_ptr),y
        ldy #2
        lda sma_out_sgn
        sta (pos_a_ptr),y

        ; --- delta_b = +a_NEW * theta / 256 (Minsky: uses just-updated a) ---
        ldy #0
        lda (pos_a_ptr),y
        sta MULTINA
        iny
        lda (pos_a_ptr),y
        sta MULTINA+1
        lda #0
        sta MULTINA+2
        sta MULTINA+3
        lda rot_theta_mag
        sta MULTINB
        lda #0
        sta MULTINB+1
        sta MULTINB+2
        sta MULTINB+3
        lda MULTOUT+1
        sta _rp_delta_b_lo
        lda MULTOUT+2
        sta _rp_delta_b_hi
        ldy #2
        lda (pos_a_ptr),y
        eor rot_theta_sgn
        and #$80
        sta _rp_delta_b_sgn

        ; --- b = b + delta_b (sm16_add) ---
        ldy #0
        lda (pos_b_ptr),y
        sta sma_a_lo
        iny
        lda (pos_b_ptr),y
        sta sma_a_hi
        ldy #2
        lda (pos_b_ptr),y
        sta sma_a_sgn
        lda _rp_delta_b_lo
        sta sma_b_lo
        lda _rp_delta_b_hi
        sta sma_b_hi
        lda _rp_delta_b_sgn
        sta sma_b_sgn
        jsr sm16_add
        ldy #0
        lda sma_out_lo
        sta (pos_b_ptr),y
        iny
        lda sma_out_hi
        sta (pos_b_ptr),y
        ldy #2
        lda sma_out_sgn
        sta (pos_b_ptr),y
        rts

; Per-axis Minsky-form deltas. Cheap labels (leading `_`) are scoped by
; 64tass to the most recent non-cheap parent, so they have to live in
; rotate_pos_pair_inplace's scope -- i.e. before the next non-cheap
; label below.
_rp_delta_a_lo:  .byte 0
_rp_delta_a_hi:  .byte 0
_rp_delta_a_sgn: .byte 0
_rp_delta_b_lo:  .byte 0
_rp_delta_b_hi:  .byte 0
_rp_delta_b_sgn: .byte 0


;---------------------------------------------------------------------------------------
; rotate_orient_xy_inplace / rotate_orient_yz_inplace - small-angle rotation
; of an 8-bit packed orientation vector (4 bytes: xmag, ymag, zmag, sign byte
; with bit7=sgn_x, bit6=sgn_y, bit5=sgn_z) by an 8-bit signed angle.
;
; XY variant rotates components x and y around the z axis (preserves z).
; YZ variant rotates components y and z around the x axis (preserves x).
;
; Magnitudes saturate at 255 via signed_add_sat. With the player rate caps in
; place this only triggers in pathological cases; small numerical drift is
; tolerated for V1 (Elite proper periodically renormalizes; we can add that
; later if it becomes visible).
;
; Inputs:  orient_vec_ptr -> 4-byte packed orientation vector
;          rot_theta_mag, rot_theta_sgn (8-bit signed-magnitude)
; Outputs: vector mutated in place.
;---------------------------------------------------------------------------------------
rotate_orient_xy_inplace:
        ; Unpack x and y components into rot8_*
        ldy #0
        lda (orient_vec_ptr),y
        sta rot8_a_mag                  ; x mag
        iny
        lda (orient_vec_ptr),y
        sta rot8_b_mag                  ; y mag
        ldy #3
        lda (orient_vec_ptr),y
        sta ro_packed_orig             ; preserve packed sign byte
        and #$80
        sta rot8_a_sgn                  ; x sign (bit 7)
        lda ro_packed_orig
        and #$40
        asl                             ; bit 6 -> bit 7
        sta rot8_b_sgn                  ; y sign

        jsr rotate_8bit_pair

        ; Write back x, y mags
        ldy #0
        lda rot8_a_mag
        sta (orient_vec_ptr),y
        iny
        lda rot8_b_mag
        sta (orient_vec_ptr),y

        ; Repack sign byte: new x bit 7, new y bit 7 -> bit 6, preserve bit 5 (z)
        lda ro_packed_orig
        and #$20                        ; preserve bit 5
        sta ro_repack_tmp
        lda rot8_a_sgn
        and #$80
        ora ro_repack_tmp
        sta ro_repack_tmp
        lda rot8_b_sgn
        and #$80
        lsr                             ; bit 7 -> bit 6
        ora ro_repack_tmp
        ldy #3
        sta (orient_vec_ptr),y
        rts


rotate_orient_yz_inplace:
        ; Unpack y and z components into rot8_*
        ldy #1
        lda (orient_vec_ptr),y
        sta rot8_a_mag                  ; y mag
        iny
        lda (orient_vec_ptr),y
        sta rot8_b_mag                  ; z mag
        ldy #3
        lda (orient_vec_ptr),y
        sta ro_packed_orig
        and #$40
        asl                             ; bit 6 -> bit 7 = y sign
        sta rot8_a_sgn
        lda ro_packed_orig
        and #$20
        asl
        asl                             ; bit 5 -> bit 7 = z sign
        sta rot8_b_sgn

        jsr rotate_8bit_pair

        ; Write back y, z mags
        ldy #1
        lda rot8_a_mag
        sta (orient_vec_ptr),y
        iny
        lda rot8_b_mag
        sta (orient_vec_ptr),y

        ; Repack sign byte: preserve bit 7 (x), new y -> bit 6, new z -> bit 5
        lda ro_packed_orig
        and #$80                        ; preserve bit 7 (x sign)
        sta ro_repack_tmp
        lda rot8_a_sgn
        and #$80
        lsr                             ; bit 7 -> bit 6 (y)
        ora ro_repack_tmp
        sta ro_repack_tmp
        lda rot8_b_sgn
        and #$80
        lsr
        lsr                             ; bit 7 -> bit 5 (z)
        ora ro_repack_tmp
        ldy #3
        sta (orient_vec_ptr),y
        rts


;---------------------------------------------------------------------------------------
; rotate_8bit_pair - common back-end for the orient_*_inplace helpers above.
; Rotates two 8-bit signed-magnitude scalars by an 8-bit signed angle:
;
;   new_a = a + b * theta / 256
;   new_b = b - a * theta / 256
;
; Inputs/Outputs: rot8_a_mag/sgn, rot8_b_mag/sgn (mutated in place)
; Inputs:         rot_theta_mag, rot_theta_sgn (read only)
;
; Uses signed_add_sat so growing magnitudes clamp at 255 instead of wrapping.
;---------------------------------------------------------------------------------------
rotate_8bit_pair:
        ; Minsky form: apply delta_a immediately so the delta_b computation
        ; reads the just-updated a. No need to stash the original a.
        ;
        ;   step 1: new_a = a - b * theta / 256       (uses OLD b)
        ;   step 2: new_b = b + new_a * theta / 256   (uses NEW a)

        ; delta_a = -b * theta / 256 (sign flipped for the leading minus)
        lda rot8_b_mag
        sta em_Q
        lda rot_theta_mag
        jsr elite_fmltu
        sta _r8_delta_a_mag
        lda rot8_b_sgn
        eor rot_theta_sgn
        eor #$80
        and #$80
        sta _r8_delta_a_sgn

        ; new_a = a + delta_a (saturating); applies delta_a NOW
        lda rot8_a_mag
        sta sa_a_mag
        lda rot8_a_sgn
        sta sa_a_sgn
        lda _r8_delta_a_mag
        sta sa_b_mag
        lda _r8_delta_a_sgn
        sta sa_b_sgn
        jsr signed_add_sat
        sta rot8_a_mag
        stx rot8_a_sgn

        ; delta_b = +a_NEW * theta / 256 (Minsky: uses just-updated a)
        lda rot8_a_mag
        sta em_Q
        lda rot_theta_mag
        jsr elite_fmltu
        sta _r8_delta_b_mag
        lda rot8_a_sgn
        eor rot_theta_sgn
        and #$80
        sta _r8_delta_b_sgn

        ; new_b = b + delta_b (saturating)
        lda rot8_b_mag
        sta sa_a_mag
        lda rot8_b_sgn
        sta sa_a_sgn
        lda _r8_delta_b_mag
        sta sa_b_mag
        lda _r8_delta_b_sgn
        sta sa_b_sgn
        jsr signed_add_sat
        sta rot8_b_mag
        stx rot8_b_sgn
        rts

; rotate_8bit_pair / rotate_orient_*_inplace per-step deltas. Live in
; rotate_8bit_pair's scope (cheap labels) so the routine can address them.
_r8_delta_a_mag:   .byte 0
_r8_delta_a_sgn:   .byte 0
_r8_delta_b_mag:   .byte 0
_r8_delta_b_sgn:   .byte 0


;---------------------------------------------------------------------------------------
; State / scratch backing the routines above. signed_add / signed_add_sat
; consume sa_a_*/sa_b_* which already live in zero page (declared in
; cobra.asm next to the other ZP scratch blocks).
;---------------------------------------------------------------------------------------

; sm16_add operands + result.
sma_a_lo:   .byte 0
sma_a_hi:   .byte 0
sma_a_sgn:  .byte 0
sma_b_lo:   .byte 0
sma_b_hi:   .byte 0
sma_b_sgn:  .byte 0
sma_out_lo: .byte 0
sma_out_hi: .byte 0
sma_out_sgn:.byte 0

; camera_axis_add operands + result.
ca_base_lo:   .byte 0
ca_base_hi:   .byte 0
ca_base_sgn:  .byte 0
ca_delta_mag: .byte 0
ca_delta_sgn: .byte 0
ca_out_lo:    .byte 0
ca_out_hi:    .byte 0
ca_out_sgn:   .byte 0

; Shared theta input for rotate_pos_pair_inplace and rotate_8bit_pair.
rot_theta_mag:   .byte 0
rot_theta_sgn:   .byte 0

; rotate_orient_*_inplace + rotate_8bit_pair scratch (mags / signs / packed).
rot8_a_mag:        .byte 0
rot8_a_sgn:        .byte 0
rot8_b_mag:        .byte 0
rot8_b_sgn:        .byte 0
ro_packed_orig:   .byte 0
ro_repack_tmp:    .byte 0


;=======================================================================================
; Higher-level physics: per-frame ship motion (compute_ship_velocity, mveit_advance
; + advance_a/b), orthonormalisation (project_roofv_perp_nosev, NORM, tidy_ship,
; mveit_rotate_*_block, rotate_self_pair_*), and the legacy compute_zdist sweep.
; All move out of cobra.asm intact -- mechanical relocation, no logic changes.
;=======================================================================================
;---------------------------------------------------------------------------------------
; compute_ship_velocity - given a ship's orientation block (via cur_orient_ptr)
; and a forward speed in A, compute the ship's per-frame world-space velocity
; vector and store in ship_d[xyz]_mag/sgn:
;
;   ship_dx = nosev_x * speed / 256, sign = sgn_x of nosev
;   ship_dy = nosev_y * speed / 256, sign = sgn_y of nosev
;   ship_dz = nosev_z * speed / 256, sign = sgn_z of nosev
;
; mveit_advance applies this delta directly to the ship's camera-frame
; (wx, wy, z) at the start of each per-frame physics pass -- "ship moves
; along its own nose" -- before applying player view rotation and
; player_speed.
;
; Inputs:  cur_orient_ptr -> 12-byte orientation block (nosev at offset 0..3)
;          A = forward speed (0..255)
; Outputs: ship_d[xyz]_mag/sgn (zeroed if speed = 0)
;---------------------------------------------------------------------------------------
compute_ship_velocity:
        sta _csv_speed
        bne _csv_compute
        sta ship_dx_mag
        sta ship_dx_sgn
        sta ship_dy_mag
        sta ship_dy_sgn
        sta ship_dz_mag
        sta ship_dz_sgn
        rts

_csv_compute:
        ; Match Elite's /64 effective scaling for ship-own speed (MVEIT Part
        ; 3, elite-source.asm:41095): pre-shift speed *= 4 so the FMLTU /256
        ; below ends up giving nosev * speed / 64. Caps at 64*4 = 256 max
        ; before fmltu so 8-bit fits as long as speed <= 64 (Elite ships top
        ; out at ~40, so we have headroom).
        asl _csv_speed
        asl _csv_speed

        ; ship_dx = nosev_xmag * (speed*4) / 256 = nosev_xmag * speed / 64
        ; Sign from nosev sign-byte bit 7.
        ldy #0
        lda (cur_orient_ptr),y
        sta em_Q
        lda _csv_speed
        jsr elite_fmltu
        sta ship_dx_mag
        ldy #3
        lda (cur_orient_ptr),y
        and #$80
        sta ship_dx_sgn

        ; ship_dy = nosev_ymag * speed / 256, sign from bit 6 -> bit 7
        ldy #1
        lda (cur_orient_ptr),y
        sta em_Q
        lda _csv_speed
        jsr elite_fmltu
        sta ship_dy_mag
        ldy #3
        lda (cur_orient_ptr),y
        and #$40
        asl
        sta ship_dy_sgn

        ; ship_dz = nosev_zmag * speed / 256, sign from bit 5 -> bit 7
        ldy #2
        lda (cur_orient_ptr),y
        sta em_Q
        lda _csv_speed
        jsr elite_fmltu
        sta ship_dz_mag
        ldy #3
        lda (cur_orient_ptr),y
        and #$20
        asl
        asl
        sta ship_dz_sgn
        rts

_csv_speed:    .byte 0
ship_dx_mag:   .byte 0
ship_dx_sgn:   .byte 0
ship_dy_mag:   .byte 0
ship_dy_sgn:   .byte 0
ship_dz_mag:   .byte 0
ship_dz_sgn:   .byte 0




;---------------------------------------------------------------------------------------
; mveit_advance - Elite-style per-frame physics for every ship. Each frame
; the ship's camera-frame position and orientation are mutated in place:
;
;   1. position += own_nosev * own_speed     (ship's own forward velocity)
;   2. position rotated by player roll alpha (xy plane, small angle)
;   3. position rotated by player pitch beta (yz plane)
;   4. position.z -= player_speed             (universe streams toward us)
;   5. orientation vectors rotated by alpha and beta
;
; alpha = cb_roll_rate (8-bit two's complement -> sign-mag).
; beta  = cb_pitch_rate_hi (high byte of the 16-bit pitch rate accumulator).
;
; After this routine, ship positions and orientation vectors live in the
; player's current camera frame, so render-time camera transforms become
; identity passes.
;---------------------------------------------------------------------------------------
mveit_advance:
        ; Convert player roll rate to sign-magnitude
        lda cb_roll_rate
        bpl _mva_alpha_pos
        sec
        lda #0
        sbc cb_roll_rate
        sta mveit_alpha_mag
        lda #$80
        sta mveit_alpha_sgn
        bra _mva_alpha_done
_mva_alpha_pos:
        sta mveit_alpha_mag
        lda #0
        sta mveit_alpha_sgn
_mva_alpha_done:

        ; Convert player pitch rate (high byte) to sign-magnitude
        lda cb_pitch_rate_hi
        bpl _mva_beta_pos
        sec
        lda #0
        sbc cb_pitch_rate_hi
        sta mveit_beta_mag
        lda #$80
        sta mveit_beta_sgn
        bra _mva_beta_done
_mva_beta_pos:
        sta mveit_beta_mag
        lda #0
        sta mveit_beta_sgn
_mva_beta_done:

        ; B always advances (no death-flash freeze for the wingman)
        jsr mveit_advance_b

        ; A advances unless its death flash is active
        lda cb_death_flash
        bne _mva_after_advance
        jsr mveit_advance_a
_mva_after_advance:

        ; Periodic TIDY -- every TIDY_PERIOD frames, restore sidev = roofv x nosev
        ; for both ships to keep the orientation matrix from drifting out of
        ; orthogonality due to the small-angle rotation approximation.
        inc tidy_tick
        lda tidy_tick
        cmp #TIDY_PERIOD
        bcc _mva_done
        lda #0
        sta tidy_tick

        lda #<cb_a_nosev
        sta cur_orient_ptr
        lda #>cb_a_nosev
        sta cur_orient_ptr+1
        jsr tidy_ship

        lda #<cb_b_nosev
        sta cur_orient_ptr
        lda #>cb_b_nosev
        sta cur_orient_ptr+1
        jsr tidy_ship
_mva_done:
        rts


TIDY_PERIOD = 16

tidy_tick:        .byte 0


;---------------------------------------------------------------------------------------
; project_roofv_perp_nosev - subtract the parallel-to-nosev component out of
; roofv, leaving only the perpendicular component. Gram-Schmidt step 2:
;
;   dot = roofv . nosev = nx*rx + ny*ry + nz*rz   (8-bit signed-mag scalar)
;   roofv -= dot * nosev                           (per-component)
;
; Caller must have already normalized nosev (so |nosev| ~ 1) for this to
; produce a sensible perpendicular roofv. After this call roofv is
; perpendicular to nosev but no longer unit length; tidy_ship's NORM(roofv)
; restores the magnitude.
;
; Inputs:  cur_orient_ptr -> 12-byte orientation block (nosev at +0..+3,
;          roofv at +4..+7)
; Outputs: roofv (offset 4..7) mutated in place.
;---------------------------------------------------------------------------------------
project_roofv_perp_nosev:
        ; Unpack nosev components and signs
        ldy #0
        lda (cur_orient_ptr),y
        sta proj_nx
        iny
        lda (cur_orient_ptr),y
        sta proj_ny
        iny
        lda (cur_orient_ptr),y
        sta proj_nz
        iny
        lda (cur_orient_ptr),y
        sta proj_packed
        and #$80
        sta proj_nx_sgn
        lda proj_packed
        and #$40
        asl
        sta proj_ny_sgn
        lda proj_packed
        and #$20
        asl
        asl
        sta proj_nz_sgn

        ; Unpack roofv components and signs
        ldy #4
        lda (cur_orient_ptr),y
        sta proj_rx
        iny
        lda (cur_orient_ptr),y
        sta proj_ry
        iny
        lda (cur_orient_ptr),y
        sta proj_rz
        iny
        lda (cur_orient_ptr),y
        sta proj_packed
        and #$80
        sta proj_rx_sgn
        lda proj_packed
        and #$40
        asl
        sta proj_ry_sgn
        lda proj_packed
        and #$20
        asl
        asl
        sta proj_rz_sgn

        ; --- dot = nx*rx + ny*ry + nz*rz (signed-mag 8-bit) ---
        lda proj_nx
        sta em_Q
        lda proj_rx
        jsr elite_fmltu
        sta sa_a_mag
        lda proj_nx_sgn
        eor proj_rx_sgn
        and #$80
        sta sa_a_sgn

        lda proj_ny
        sta em_Q
        lda proj_ry
        jsr elite_fmltu
        sta sa_b_mag
        lda proj_ny_sgn
        eor proj_ry_sgn
        and #$80
        sta sa_b_sgn

        jsr signed_add
        sta sa_a_mag
        stx sa_a_sgn

        lda proj_nz
        sta em_Q
        lda proj_rz
        jsr elite_fmltu
        sta sa_b_mag
        lda proj_nz_sgn
        eor proj_rz_sgn
        and #$80
        sta sa_b_sgn

        jsr signed_add
        sta proj_dot_mag
        stx proj_dot_sgn

        ; --- new_rx = rx - dot * nx (signed_add with negated delta) ---
        lda proj_dot_mag
        sta em_Q
        lda proj_nx
        jsr elite_fmltu
        sta sa_b_mag
        lda proj_dot_sgn
        eor proj_nx_sgn
        eor #$80                        ; flip for the leading minus on -dot*nx
        and #$80
        sta sa_b_sgn
        lda proj_rx
        sta sa_a_mag
        lda proj_rx_sgn
        sta sa_a_sgn
        jsr signed_add
        sta proj_rx
        stx proj_rx_sgn

        ; --- new_ry = ry - dot * ny ---
        lda proj_dot_mag
        sta em_Q
        lda proj_ny
        jsr elite_fmltu
        sta sa_b_mag
        lda proj_dot_sgn
        eor proj_ny_sgn
        eor #$80
        and #$80
        sta sa_b_sgn
        lda proj_ry
        sta sa_a_mag
        lda proj_ry_sgn
        sta sa_a_sgn
        jsr signed_add
        sta proj_ry
        stx proj_ry_sgn

        ; --- new_rz = rz - dot * nz ---
        lda proj_dot_mag
        sta em_Q
        lda proj_nz
        jsr elite_fmltu
        sta sa_b_mag
        lda proj_dot_sgn
        eor proj_nz_sgn
        eor #$80
        and #$80
        sta sa_b_sgn
        lda proj_rz
        sta sa_a_mag
        lda proj_rz_sgn
        sta sa_a_sgn
        jsr signed_add
        sta proj_rz
        stx proj_rz_sgn

        ; --- Write back to roofv (offset 4..7), repacking signs ---
        ldy #4
        lda proj_rx
        sta (cur_orient_ptr),y
        iny
        lda proj_ry
        sta (cur_orient_ptr),y
        iny
        lda proj_rz
        sta (cur_orient_ptr),y
        iny

        lda proj_rx_sgn
        and #$80
        sta proj_packed
        lda proj_ry_sgn
        and #$80
        lsr                             ; bit 7 -> bit 6
        ora proj_packed
        sta proj_packed
        lda proj_rz_sgn
        and #$80
        lsr
        lsr                             ; bit 7 -> bit 5
        ora proj_packed
        sta (cur_orient_ptr),y
        rts


proj_nx:        .byte 0
proj_ny:        .byte 0
proj_nz:        .byte 0
proj_nx_sgn:    .byte 0
proj_ny_sgn:    .byte 0
proj_nz_sgn:    .byte 0
proj_rx:        .byte 0
proj_ry:        .byte 0
proj_rz:        .byte 0
proj_rx_sgn:    .byte 0
proj_ry_sgn:    .byte 0
proj_rz_sgn:    .byte 0
proj_dot_mag:   .byte 0
proj_dot_sgn:   .byte 0
proj_packed:    .byte 0


;---------------------------------------------------------------------------------------
; tidy_ship - Elite-style TIDY: orthonormalize the ship's three orientation
; vectors via Gram-Schmidt + cross product, called periodically by
; mveit_advance to undo magnitude / orthogonality drift introduced by the
; small-angle linearized rotation primitive.
;
; Full Gram-Schmidt orthonormalization, matching Elite TIDY's intent:
;   1. NORM(nosev)            -- rescale nosev to unit length
;   2. roofv -= (roofv . nosev) * nosev  -- project roofv perpendicular to nosev
;   3. NORM(roofv)            -- rescale the now-perpendicular roofv to unit length
;   4. sidev = roofv x nosev  -- cross product gives orthonormal sidev
;
; Cross product math (step 4). The code below computes nosev x roofv first,
; then flips all three signs when storing, yielding sidev = roofv x nosev:
;   raw_x = nosev_y * roofv_z - nosev_z * roofv_y
;   raw_y = nosev_z * roofv_x - nosev_x * roofv_z
;   raw_z = nosev_x * roofv_y - nosev_y * roofv_x
;
; Inputs:  cur_orient_ptr -> 12-byte orientation block
; Outputs: all three orientation vectors orthonormalized in place.
;---------------------------------------------------------------------------------------
tidy_ship:
        ; --- 1. NORM(nosev) ---
        lda #0
        jsr normalize_orient_axis_inplace
        ; --- 2. project roofv perpendicular to nosev ---
        jsr project_roofv_perp_nosev
        ; --- 3. NORM(roofv) ---
        lda #4
        jsr normalize_orient_axis_inplace
        ; --- 4. sidev = nosev x roofv (falls through into the existing code) ---
        ; --- Unpack nosev (offset 0..3) ---
        ldy #0
        lda (cur_orient_ptr),y
        sta tidy_nx
        iny
        lda (cur_orient_ptr),y
        sta tidy_ny
        iny
        lda (cur_orient_ptr),y
        sta tidy_nz
        iny
        lda (cur_orient_ptr),y
        sta tidy_packed
        and #$80
        sta tidy_nx_sgn
        lda tidy_packed
        and #$40
        asl
        sta tidy_ny_sgn
        lda tidy_packed
        and #$20
        asl
        asl
        sta tidy_nz_sgn

        ; --- Unpack roofv (offset 4..7) ---
        ldy #4
        lda (cur_orient_ptr),y
        sta tidy_rx
        iny
        lda (cur_orient_ptr),y
        sta tidy_ry
        iny
        lda (cur_orient_ptr),y
        sta tidy_rz
        iny
        lda (cur_orient_ptr),y
        sta tidy_packed
        and #$80
        sta tidy_rx_sgn
        lda tidy_packed
        and #$40
        asl
        sta tidy_ry_sgn
        lda tidy_packed
        and #$20
        asl
        asl
        sta tidy_rz_sgn

        ; --- sidev_x = ny*rz - nz*ry ---
        lda tidy_ny
        sta em_Q
        lda tidy_rz
        jsr elite_fmltu
        sta sa_a_mag
        lda tidy_ny_sgn
        eor tidy_rz_sgn
        and #$80
        sta sa_a_sgn

        lda tidy_nz
        sta em_Q
        lda tidy_ry
        jsr elite_fmltu
        sta sa_b_mag
        lda tidy_nz_sgn
        eor tidy_ry_sgn
        eor #$80                        ; flip for the leading minus
        and #$80
        sta sa_b_sgn

        jsr signed_add_sat
        sta tidy_sx
        stx tidy_sx_sgn

        ; --- sidev_y = nz*rx - nx*rz ---
        lda tidy_nz
        sta em_Q
        lda tidy_rx
        jsr elite_fmltu
        sta sa_a_mag
        lda tidy_nz_sgn
        eor tidy_rx_sgn
        and #$80
        sta sa_a_sgn

        lda tidy_nx
        sta em_Q
        lda tidy_rz
        jsr elite_fmltu
        sta sa_b_mag
        lda tidy_nx_sgn
        eor tidy_rz_sgn
        eor #$80
        and #$80
        sta sa_b_sgn

        jsr signed_add_sat
        sta tidy_sy
        stx tidy_sy_sgn

        ; --- sidev_z = nx*ry - ny*rx ---
        lda tidy_nx
        sta em_Q
        lda tidy_ry
        jsr elite_fmltu
        sta sa_a_mag
        lda tidy_nx_sgn
        eor tidy_ry_sgn
        and #$80
        sta sa_a_sgn

        lda tidy_ny
        sta em_Q
        lda tidy_rx
        jsr elite_fmltu
        sta sa_b_mag
        lda tidy_ny_sgn
        eor tidy_rx_sgn
        eor #$80
        and #$80
        sta sa_b_sgn

        jsr signed_add_sat
        sta tidy_sz
        stx tidy_sz_sgn

        ; --- Write sidev (offset 8..11), repacking signs ---
        ; The block above computed sidev = nosev x roofv, but our convention
        ; (matching set_orientation_from_yaw) is sidev = roofv x nosev, the
        ; opposite sign. Without this flip TIDY would mirror sidev every
        ; frame, oscillating the orient handedness and progressively breaking
        ; the rotation primitives (which read sidev to rotate ship-local +x).
        ldy #8
        lda tidy_sx
        sta (cur_orient_ptr),y
        iny
        lda tidy_sy
        sta (cur_orient_ptr),y
        iny
        lda tidy_sz
        sta (cur_orient_ptr),y
        iny

        lda tidy_sx_sgn
        eor #$80                        ; flip handedness: roofv x nosev
        and #$80
        sta tidy_packed
        lda tidy_sy_sgn
        eor #$80
        and #$80
        lsr                             ; bit 7 -> bit 6
        ora tidy_packed
        sta tidy_packed
        lda tidy_sz_sgn
        eor #$80
        and #$80
        lsr
        lsr                             ; bit 7 -> bit 5
        ora tidy_packed
        sta (cur_orient_ptr),y
        rts


tidy_nx:        .byte 0
tidy_ny:        .byte 0
tidy_nz:        .byte 0
tidy_nx_sgn:    .byte 0
tidy_ny_sgn:    .byte 0
tidy_nz_sgn:    .byte 0
tidy_rx:        .byte 0
tidy_ry:        .byte 0
tidy_rz:        .byte 0
tidy_rx_sgn:    .byte 0
tidy_ry_sgn:    .byte 0
tidy_rz_sgn:    .byte 0
tidy_sx:        .byte 0
tidy_sx_sgn:    .byte 0
tidy_sy:        .byte 0
tidy_sy_sgn:    .byte 0
tidy_sz:        .byte 0
tidy_sz_sgn:    .byte 0
tidy_packed:    .byte 0


;---------------------------------------------------------------------------------------
; normalize_orient_axis_inplace - rescale one of a ship's orientation vectors
; to unit length (so |v| ~ 255). Compensates for magnitude drift introduced
; by the small-angle rotation linearization in mveit_advance.
;
; Math:
;   sum = (x*x + y*y + z*z) / 256          (sum of squares via FMLTU)
;   |v| = sqrt(sum) * 16 (approximately, in our 0..255 unit-length convention)
;   new_a = a * 16 / sqrt(sum)             for each component a
;
; The HW divider returns the integer quotient at DIVOUT+4 (low byte) and
; DIVOUT+5 (high byte). For a heavily shrunk vector the quotient may overflow
; 8 bits, in which case we clamp the magnitude to 255.
;
; Inputs:  cur_orient_ptr -> 12-byte orientation block
;          A = byte offset of the axis to normalize (0=nosev, 4=roofv,
;          8=sidev). Sign byte at offset+3 is preserved.
; Outputs: that axis's three magnitude bytes mutated in place
;---------------------------------------------------------------------------------------
normalize_orient_axis_inplace:
        sta norm_offset
        tay
        lda (cur_orient_ptr),y
        sta norm_x
        iny
        lda (cur_orient_ptr),y
        sta norm_y
        iny
        lda (cur_orient_ptr),y
        sta norm_z

        ; sum_lo = x*x/256, then accumulate y*y/256 and z*z/256 with carry
        ; into sum_hi to keep the 16-bit total.
        lda norm_x
        sta em_Q
        jsr elite_fmltu                 ; A = x*x/256
        sta norm_sum_lo
        lda #0
        sta norm_sum_hi

        lda norm_y
        sta em_Q
        jsr elite_fmltu
        clc
        adc norm_sum_lo
        sta norm_sum_lo
        bcc _norm_no_y_carry
        inc norm_sum_hi
_norm_no_y_carry:

        lda norm_z
        sta em_Q
        jsr elite_fmltu
        clc
        adc norm_sum_lo
        sta norm_sum_lo
        bcc _norm_no_z_carry
        inc norm_sum_hi
_norm_no_z_carry:

        ; em_Q = sqrt(sum_hi:sum_lo)
        lda norm_sum_lo
        sta em_Q
        lda norm_sum_hi
        sta em_R
        jsr elite_ll5

        ; Skip if |v| = 0 (degenerate axis -- leave magnitudes alone).
        lda em_Q
        bne _norm_div_setup
        rts

_norm_div_setup:
        ; Set the divider's denominator to sqrt(sum). Each axis only updates
        ; MULTINA (the numerator), so the divisor stays put across all three
        ; divides.
        sta MULTINB
        lda #0
        sta MULTINB+1
        sta MULTINB+2
        sta MULTINB+3

        lda norm_x
        jsr _norm_divide
        sta norm_x

        lda norm_y
        jsr _norm_divide
        sta norm_y

        lda norm_z
        jsr _norm_divide
        sta norm_z

        ; Write back the three normalized magnitudes
        ldy norm_offset
        lda norm_x
        sta (cur_orient_ptr),y
        iny
        lda norm_y
        sta (cur_orient_ptr),y
        iny
        lda norm_z
        sta (cur_orient_ptr),y
        rts


_norm_divide:
        ; Input: A = component magnitude (0..255). Divisor preset in MULTINB.
        ; Output: A = component * 16 / divisor, clamped to 255 on overflow.
        sta norm_num_lo
        lda #0
        sta norm_num_hi

        ; Numerator = A << 4 (in (norm_num_lo, norm_num_hi))
        asl norm_num_lo
        rol norm_num_hi
        asl norm_num_lo
        rol norm_num_hi
        asl norm_num_lo
        rol norm_num_hi
        asl norm_num_lo
        rol norm_num_hi

        lda norm_num_lo
        sta MULTINA
        lda norm_num_hi
        sta MULTINA+1
        lda #0
        sta MULTINA+2
        sta MULTINA+3

_norm_div_wait:
        bit DIVBUSY
        bmi _norm_div_wait

        lda DIVOUT+5                    ; high byte of integer quotient
        beq _norm_div_ok
        lda #255                        ; overflow -> saturate magnitude
        rts
_norm_div_ok:
        lda DIVOUT+4
        rts


norm_offset:    .byte 0
norm_x:         .byte 0
norm_y:         .byte 0
norm_z:         .byte 0
norm_sum_lo:    .byte 0
norm_sum_hi:    .byte 0
norm_num_lo:    .byte 0
norm_num_hi:    .byte 0


;---------------------------------------------------------------------------------------
; mveit_rotate_orient_block - rotates a 12-byte ship orientation block (3
; vectors: nosev, roofv, sidev) by the current frame's alpha (xy) and beta
; (yz). Caller sets orient_vec_ptr to the START of the block; the routine
; advances through all three vectors.
;---------------------------------------------------------------------------------------
mveit_rotate_orient_block:
        ; nosev (offset 0)
        jsr _mvob_rotate_one_vector

        ; roofv (offset 4)
        clc
        lda orient_vec_ptr
        adc #4
        sta orient_vec_ptr
        bcc _mvob_skip_a
        inc orient_vec_ptr+1
_mvob_skip_a:
        jsr _mvob_rotate_one_vector

        ; sidev (offset 8 from base = +4 from roofv)
        clc
        lda orient_vec_ptr
        adc #4
        sta orient_vec_ptr
        bcc _mvob_skip_b
        inc orient_vec_ptr+1
_mvob_skip_b:
        jsr _mvob_rotate_one_vector
        rts

_mvob_rotate_one_vector:
        ; xy by alpha
        lda mveit_alpha_mag
        sta rot_theta_mag
        lda mveit_alpha_sgn
        sta rot_theta_sgn
        jsr rotate_orient_xy_inplace
        ; yz by beta
        lda mveit_beta_mag
        sta rot_theta_mag
        lda mveit_beta_sgn
        sta rot_theta_sgn
        jsr rotate_orient_yz_inplace
        rts


;---------------------------------------------------------------------------------------
; mveit_rotate_self_block - rotate a ship around its own axes, matching Elite's
; MVS5 title/ship-spin path rather than the camera-frame MVS4 path above.
;
; Inputs: cur_orient_ptr -> 12-byte orientation block
;         mveit_beta_*   -> self pitch  (mix roofv with nosev)
;         mveit_alpha_*  -> self roll   (mix roofv with sidev)
;
; The shared rotate_8bit_pair helper has the opposite positive sign convention
; to Elite's MVS5 formulas, so the sign is flipped before each set of pairs.
;---------------------------------------------------------------------------------------
mveit_rotate_self_block:
        ; --- self pitch: rotate (roofv_i, nosev_i) for x/y/z ---
        lda mveit_beta_mag
        beq _mrs_after_pitch
        sta rot_theta_mag
        lda mveit_beta_sgn
        eor #$80
        sta rot_theta_sgn
        lda #4                          ; first vector = roofv
        sta self_a_base
        lda #0                          ; second vector = nosev
        sta self_b_base
        jsr rotate_self_pair_x
        jsr rotate_self_pair_y
        jsr rotate_self_pair_z

_mrs_after_pitch:
        ; --- self roll: rotate (roofv_i, sidev_i) for x/y/z ---
        lda mveit_alpha_mag
        beq _mrs_done
        sta rot_theta_mag
        lda mveit_alpha_sgn
        eor #$80
        sta rot_theta_sgn
        lda #4                          ; first vector = roofv
        sta self_a_base
        lda #8                          ; second vector = sidev
        sta self_b_base
        jsr rotate_self_pair_x
        jsr rotate_self_pair_y
        jsr rotate_self_pair_z
_mrs_done:
        rts


rotate_self_pair_x:
        ; Load first vector's x component.
        lda self_a_base
        tay
        lda (cur_orient_ptr),y
        sta rot8_a_mag
        lda self_a_base
        clc
        adc #3
        tay
        lda (cur_orient_ptr),y
        and #$80
        sta rot8_a_sgn

        ; Load second vector's x component.
        lda self_b_base
        tay
        lda (cur_orient_ptr),y
        sta rot8_b_mag
        lda self_b_base
        clc
        adc #3
        tay
        lda (cur_orient_ptr),y
        and #$80
        sta rot8_b_sgn

        jsr rotate_8bit_pair

        ; Store first vector's x component and sign bit.
        lda self_a_base
        tay
        lda rot8_a_mag
        sta (cur_orient_ptr),y
        lda self_a_base
        clc
        adc #3
        tay
        lda (cur_orient_ptr),y
        and #$7F
        sta self_sign_tmp
        lda rot8_a_sgn
        and #$80
        ora self_sign_tmp
        sta (cur_orient_ptr),y

        ; Store second vector's x component and sign bit.
        lda self_b_base
        tay
        lda rot8_b_mag
        sta (cur_orient_ptr),y
        lda self_b_base
        clc
        adc #3
        tay
        lda (cur_orient_ptr),y
        and #$7F
        sta self_sign_tmp
        lda rot8_b_sgn
        and #$80
        ora self_sign_tmp
        sta (cur_orient_ptr),y
        rts


rotate_self_pair_y:
        ; Load first vector's y component.
        lda self_a_base
        clc
        adc #1
        tay
        lda (cur_orient_ptr),y
        sta rot8_a_mag
        lda self_a_base
        clc
        adc #3
        tay
        lda (cur_orient_ptr),y
        and #$40
        asl
        sta rot8_a_sgn

        ; Load second vector's y component.
        lda self_b_base
        clc
        adc #1
        tay
        lda (cur_orient_ptr),y
        sta rot8_b_mag
        lda self_b_base
        clc
        adc #3
        tay
        lda (cur_orient_ptr),y
        and #$40
        asl
        sta rot8_b_sgn

        jsr rotate_8bit_pair

        ; Store first vector's y component and sign bit.
        lda self_a_base
        clc
        adc #1
        tay
        lda rot8_a_mag
        sta (cur_orient_ptr),y
        lda self_a_base
        clc
        adc #3
        tay
        lda (cur_orient_ptr),y
        and #$BF
        sta self_sign_tmp
        lda rot8_a_sgn
        and #$80
        lsr
        ora self_sign_tmp
        sta (cur_orient_ptr),y

        ; Store second vector's y component and sign bit.
        lda self_b_base
        clc
        adc #1
        tay
        lda rot8_b_mag
        sta (cur_orient_ptr),y
        lda self_b_base
        clc
        adc #3
        tay
        lda (cur_orient_ptr),y
        and #$BF
        sta self_sign_tmp
        lda rot8_b_sgn
        and #$80
        lsr
        ora self_sign_tmp
        sta (cur_orient_ptr),y
        rts


rotate_self_pair_z:
        ; Load first vector's z component.
        lda self_a_base
        clc
        adc #2
        tay
        lda (cur_orient_ptr),y
        sta rot8_a_mag
        lda self_a_base
        clc
        adc #3
        tay
        lda (cur_orient_ptr),y
        and #$20
        asl
        asl
        sta rot8_a_sgn

        ; Load second vector's z component.
        lda self_b_base
        clc
        adc #2
        tay
        lda (cur_orient_ptr),y
        sta rot8_b_mag
        lda self_b_base
        clc
        adc #3
        tay
        lda (cur_orient_ptr),y
        and #$20
        asl
        asl
        sta rot8_b_sgn

        jsr rotate_8bit_pair

        ; Store first vector's z component and sign bit.
        lda self_a_base
        clc
        adc #2
        tay
        lda rot8_a_mag
        sta (cur_orient_ptr),y
        lda self_a_base
        clc
        adc #3
        tay
        lda (cur_orient_ptr),y
        and #$DF
        sta self_sign_tmp
        lda rot8_a_sgn
        and #$80
        lsr
        lsr
        ora self_sign_tmp
        sta (cur_orient_ptr),y

        ; Store second vector's z component and sign bit.
        lda self_b_base
        clc
        adc #2
        tay
        lda rot8_b_mag
        sta (cur_orient_ptr),y
        lda self_b_base
        clc
        adc #3
        tay
        lda (cur_orient_ptr),y
        and #$DF
        sta self_sign_tmp
        lda rot8_b_sgn
        and #$80
        lsr
        lsr
        ora self_sign_tmp
        sta (cur_orient_ptr),y
        rts


self_a_base:    .byte 0
self_b_base:    .byte 0
self_sign_tmp:  .byte 0


;---------------------------------------------------------------------------------------
; switch_view - Elite F1/F3/F5/F7 view change. A = target view (0=front,
; 1=right, 2=rear, 3=left). Computes delta = (target - cb_current_view) & 3
; CW steps and applies them; updates cb_current_view. No-op when delta == 0.
;
; Each CW step rotates every ship's position and orientation by 90deg around
; world Y so that what was on the right now lies in front. Mapping per step:
;   position:    (x, y, z) -> (-z, y,  x)
;   orient vec:  (vx,vy,vz) -> (-vz,vy, vx)
;
; Note V1: a ship that ends up behind the camera (negative z) after the
; rotation will be respawned by mveit_advance_*'s motion_z_valid_or_clamp on
; the next frame -- intentional placeholder rather than wrap-around.
;---------------------------------------------------------------------------------------
switch_view:
        sec
        sbc cb_current_view
        and #3
        beq _sv_done                    ; already in this view
        sta sv_steps
        lda cb_current_view
        clc
        adc sv_steps
        and #3
        sta cb_current_view
_sv_loop:
        jsr rotate_all_ships_90cw_step
        dec sv_steps
        bne _sv_loop
_sv_done:
        rts

sv_steps:        .byte 0


;---------------------------------------------------------------------------------------
; rotate_all_ships_90cw_step - apply one 90deg "right" step to every ship's
; position and orientation. Position rotates (x,y,z)->(-z,y,x); orientation
; vectors rotate the same way. Y component is unchanged throughout.
;---------------------------------------------------------------------------------------
rotate_all_ships_90cw_step:
        ; --- Cobra A position ---
        ;   tmp_x = wx; wx_lo = zdist_lo; wx_hi = zdist_hi; wx_sgn = z_sgn ^ $80
        ;   zdist_lo = tmp_x_lo; zdist_hi = tmp_x_hi; z_sgn = tmp_x_sgn
        ldx cb_a_wx_lo
        ldy cb_a_wx_hi
        lda cb_a_wx_sgn
        sta sv_tmp_sgn

        lda cb_a_zdist
        sta cb_a_wx_lo
        lda cb_a_zdist+1
        sta cb_a_wx_hi
        lda cb_a_z_sgn
        eor #$80
        sta cb_a_wx_sgn

        stx cb_a_zdist
        sty cb_a_zdist+1
        lda sv_tmp_sgn
        sta cb_a_z_sgn

        ; --- Cobra B position ---
        ldx cb_b_wx_lo
        ldy cb_b_wx_hi
        lda cb_b_wx_sgn
        sta sv_tmp_sgn

        lda cb_b_zdist
        sta cb_b_wx_lo
        lda cb_b_zdist+1
        sta cb_b_wx_hi
        lda cb_b_z_sgn
        eor #$80
        sta cb_b_wx_sgn

        stx cb_b_zdist
        sty cb_b_zdist+1
        lda sv_tmp_sgn
        sta cb_b_z_sgn

        ; --- Cobra A orientation ---
        lda #<cb_a_nosev
        sta orient_vec_ptr
        lda #>cb_a_nosev
        sta orient_vec_ptr+1
        jsr rotate_orient_block_90cw_step

        ; --- Cobra B orientation ---
        lda #<cb_b_nosev
        sta orient_vec_ptr
        lda #>cb_b_nosev
        sta orient_vec_ptr+1
        jsr rotate_orient_block_90cw_step
        rts

sv_tmp_sgn:      .byte 0


;---------------------------------------------------------------------------------------
; rotate_orient_block_90cw_step - rotate the 12-byte orient block at
; orient_vec_ptr (nosev, roofv, sidev) by one CW step around world Y.
; Each 4-byte vector (xmag, ymag, zmag, sgn_byte where bit7=sx, bit6=sy,
; bit5=sz) becomes:
;   new xmag = old zmag      new sgn_x (bit7) = NOT old sgn_z (bit5)
;   new ymag = old ymag      new sgn_y (bit6) = old sgn_y (bit6)
;   new zmag = old xmag      new sgn_z (bit5) = old sgn_x (bit7)
;---------------------------------------------------------------------------------------
rotate_orient_block_90cw_step:
        jsr _rob_rotate_one_vector      ; nosev
        clc
        lda orient_vec_ptr
        adc #4
        sta orient_vec_ptr
        bcc _rob_skip_a
        inc orient_vec_ptr+1
_rob_skip_a:
        jsr _rob_rotate_one_vector      ; roofv
        clc
        lda orient_vec_ptr
        adc #4
        sta orient_vec_ptr
        bcc _rob_skip_b
        inc orient_vec_ptr+1
_rob_skip_b:
        jsr _rob_rotate_one_vector      ; sidev
        rts

_rob_rotate_one_vector:
        ; Swap xmag <-> zmag (offsets 0 and 2).
        ldy #0
        lda (orient_vec_ptr),y
        pha
        ldy #2
        lda (orient_vec_ptr),y
        ldy #0
        sta (orient_vec_ptr),y
        pla
        ldy #2
        sta (orient_vec_ptr),y

        ; Recompute sgn byte: bit7 = NOT old bit5, bit6 = old bit6,
        ; bit5 = old bit7. Other bits cleared (vis distance is encoded
        ; into vertex sign bytes, not orient ones, so 0 is fine).
        ldy #3
        lda (orient_vec_ptr),y          ; old sgn byte
        sta sv_tmp_sgn                  ; cache it once

        ; new bit5 = old bit7 (sgn_x -> sgn_z): isolate, shift right 2.
        and #$80
        lsr
        lsr
        sta cb_tmp                      ; bit 5 set if old bit7 set

        ; preserve bit 6 (sgn_y)
        lda sv_tmp_sgn
        and #$40
        ora cb_tmp
        sta cb_tmp

        ; new bit7 = NOT old bit5: isolate bit5, shift left 2 to bit7,
        ; flip with EOR #$80 (after shift, 0 -> 80, 80 -> 00).
        lda sv_tmp_sgn
        and #$20
        asl
        asl
        eor #$80
        ora cb_tmp

        ldy #3
        sta (orient_vec_ptr),y
        rts


;---------------------------------------------------------------------------------------
; mveit_advance_a - per-ship MVEIT physics for cobra A. cb_a_zdist + cb_a_z_sgn
; together form the ship's z component (stored split because cb_a_zdist used to
; be ZP-only and unsigned; the sign byte was added for the MVEIT pitch
; rotation to track behind-camera state). z_temp_* is a contiguous scratch
; copy used while feeding the rotation primitive.
;---------------------------------------------------------------------------------------
mveit_advance_a:
        ; --- Step 1: position += nosev * own_speed -----------------------------
        lda #<cb_a_nosev
        sta cur_orient_ptr
        lda #>cb_a_nosev
        sta cur_orient_ptr+1
        lda cb_a_speed
        jsr compute_ship_velocity      ; ship_d* = nosev * speed

        lda cb_a_wx_lo
        sta ca_base_lo
        lda cb_a_wx_hi
        sta ca_base_hi
        lda cb_a_wx_sgn
        sta ca_base_sgn
        lda ship_dx_mag
        sta ca_delta_mag
        lda ship_dx_sgn
        sta ca_delta_sgn
        jsr camera_axis_add
        lda ca_out_lo
        sta cb_a_wx_lo
        lda ca_out_hi
        sta cb_a_wx_hi
        lda ca_out_sgn
        sta cb_a_wx_sgn

        lda cb_a_wy_lo
        sta ca_base_lo
        lda cb_a_wy_hi
        sta ca_base_hi
        lda cb_a_wy_sgn
        sta ca_base_sgn
        lda ship_dy_mag
        sta ca_delta_mag
        lda ship_dy_sgn
        sta ca_delta_sgn
        jsr camera_axis_add
        lda ca_out_lo
        sta cb_a_wy_lo
        lda ca_out_hi
        sta cb_a_wy_hi
        lda ca_out_sgn
        sta cb_a_wy_sgn

        lda cb_a_zdist
        sta ca_base_lo
        lda cb_a_zdist+1
        sta ca_base_hi
        lda cb_a_z_sgn
        sta ca_base_sgn
        lda ship_dz_mag
        sta ca_delta_mag
        lda ship_dz_sgn
        sta ca_delta_sgn
        jsr camera_axis_add
        lda ca_out_lo
        sta cb_a_zdist
        lda ca_out_hi
        sta cb_a_zdist+1
        lda ca_out_sgn
        sta cb_a_z_sgn

        ; --- Step 2a: rotate position by alpha (xy plane) ----------------------
        lda mveit_alpha_mag
        sta rot_theta_mag
        lda mveit_alpha_sgn
        sta rot_theta_sgn
        lda #<cb_a_wx_lo
        sta pos_a_ptr
        lda #>cb_a_wx_lo
        sta pos_a_ptr+1
        lda #<cb_a_wy_lo
        sta pos_b_ptr
        lda #>cb_a_wy_lo
        sta pos_b_ptr+1
        jsr rotate_pos_pair_inplace

        ; --- Step 2b: rotate position by beta (yz plane), via z_temp ----------
        lda cb_a_zdist
        sta z_temp_lo
        lda cb_a_zdist+1
        sta z_temp_hi
        lda cb_a_z_sgn
        sta z_temp_sgn

        lda mveit_beta_mag
        sta rot_theta_mag
        lda mveit_beta_sgn
        sta rot_theta_sgn
        lda #<cb_a_wy_lo
        sta pos_a_ptr
        lda #>cb_a_wy_lo
        sta pos_a_ptr+1
        lda #<z_temp_lo
        sta pos_b_ptr
        lda #>z_temp_lo
        sta pos_b_ptr+1
        jsr rotate_pos_pair_inplace

        lda z_temp_lo
        sta cb_a_zdist
        lda z_temp_hi
        sta cb_a_zdist+1
        lda z_temp_sgn
        sta cb_a_z_sgn

        ; --- Step 3: z -= player_speed (with respawn / clamp checks) -----------
        ; Behind-camera ships keep whatever position the rotation in Step 2
        ; gave them -- their orientation still tumbles, but no speed-based z
        ; update applies. Step 2's pitch rotation will eventually bring them
        ; back to positive z if the player keeps pitching, so the compass
        ; dot can wrap around the ring instead of teleporting back to centre.
        lda cb_a_z_sgn
        bmi _mva_a_orient

        sec
        lda cb_a_zdist
        sbc player_speed
        sta cb_a_zdist
        lda cb_a_zdist+1
        sbc #0
        sta cb_a_zdist+1
        bcc _mva_a_respawn              ; underflow -> ship flew through us

        ; The previous COBRA_Z_MIN close-pass respawn used to fire here, but
        ; rotation in Step 2 naturally pulls z through small values as the
        ; ship orbits behind the player. Tripping a respawn there teleports
        ; the cobra back to Z_MAX before the compass dot can wrap, so the
        ; check is gone now -- only a real "flew through" underflow above
        ; or the Z_MAX clamp below intervene.
        lda cb_a_zdist+1
        cmp #>COBRA_Z_MAX
        bcc _mva_a_orient
        bne _mva_a_clamp_max
        lda cb_a_zdist
        cmp #<COBRA_Z_MAX
        bcc _mva_a_orient
_mva_a_clamp_max:
        lda #<COBRA_Z_MAX
        sta cb_a_zdist
        lda #>COBRA_Z_MAX
        sta cb_a_zdist+1
        bra _mva_a_orient

_mva_a_respawn:
        jsr respawn_cobra_a
        ; Don't bother rotating orientation -- respawn reset us to identity-ish
        rts

_mva_a_orient:
        ; --- Step 4: rotate orientation vectors by player alpha and beta ------
        lda #<cb_a_nosev
        sta orient_vec_ptr
        lda #>cb_a_nosev
        sta orient_vec_ptr+1
        jsr mveit_rotate_orient_block

        ; --- Step 5: ship A's own self-rotation (its own alpha/beta) ----------
        ; Save player rates so they're still in mveit_alpha/beta for the next
        ; ship's player rotation, then swap in A's self rates and rotate again.
        ; cb_a_self_alpha/beta are Elite INWK+29/+30-shape sign-magnitude bytes
        ; (bit 7 = sign, bits 0..6 = magnitude); split into mveit_*'s
        ; (mag, sgn) pair before calling mveit_rotate_self_block, which still
        ; expects the split form.
        lda cb_a_self_alpha
        ora cb_a_self_beta
        and #$7F
        beq _mva_a_no_self              ; both magnitudes zero -> skip

        lda mveit_alpha_mag
        pha
        lda mveit_alpha_sgn
        pha
        lda mveit_beta_mag
        pha
        lda mveit_beta_sgn
        pha

        lda cb_a_self_alpha
        and #$7F
        sta mveit_alpha_mag
        lda cb_a_self_alpha
        and #$80
        sta mveit_alpha_sgn
        lda cb_a_self_beta
        and #$7F
        sta mveit_beta_mag
        lda cb_a_self_beta
        and #$80
        sta mveit_beta_sgn

        lda #<cb_a_nosev
        sta cur_orient_ptr
        lda #>cb_a_nosev
        sta cur_orient_ptr+1
        jsr mveit_rotate_self_block

        pla
        sta mveit_beta_sgn
        pla
        sta mveit_beta_mag
        pla
        sta mveit_alpha_sgn
        pla
        sta mveit_alpha_mag
_mva_a_no_self:
        rts


;---------------------------------------------------------------------------------------
; mveit_advance_b - same shape as mveit_advance_a, but on cobra B's storage.
;---------------------------------------------------------------------------------------
mveit_advance_b:
        ; --- Step 1: position += nosev * own_speed -----------------------------
        lda #<cb_b_nosev
        sta cur_orient_ptr
        lda #>cb_b_nosev
        sta cur_orient_ptr+1
        lda cb_b_speed
        jsr compute_ship_velocity

        lda cb_b_wx_lo
        sta ca_base_lo
        lda cb_b_wx_hi
        sta ca_base_hi
        lda cb_b_wx_sgn
        sta ca_base_sgn
        lda ship_dx_mag
        sta ca_delta_mag
        lda ship_dx_sgn
        sta ca_delta_sgn
        jsr camera_axis_add
        lda ca_out_lo
        sta cb_b_wx_lo
        lda ca_out_hi
        sta cb_b_wx_hi
        lda ca_out_sgn
        sta cb_b_wx_sgn

        lda cb_b_wy_lo
        sta ca_base_lo
        lda cb_b_wy_hi
        sta ca_base_hi
        lda cb_b_wy_sgn
        sta ca_base_sgn
        lda ship_dy_mag
        sta ca_delta_mag
        lda ship_dy_sgn
        sta ca_delta_sgn
        jsr camera_axis_add
        lda ca_out_lo
        sta cb_b_wy_lo
        lda ca_out_hi
        sta cb_b_wy_hi
        lda ca_out_sgn
        sta cb_b_wy_sgn

        lda cb_b_zdist
        sta ca_base_lo
        lda cb_b_zdist+1
        sta ca_base_hi
        lda cb_b_z_sgn
        sta ca_base_sgn
        lda ship_dz_mag
        sta ca_delta_mag
        lda ship_dz_sgn
        sta ca_delta_sgn
        jsr camera_axis_add
        lda ca_out_lo
        sta cb_b_zdist
        lda ca_out_hi
        sta cb_b_zdist+1
        lda ca_out_sgn
        sta cb_b_z_sgn

        ; --- Step 2a: rotate position by alpha (xy plane) ----------------------
        lda mveit_alpha_mag
        sta rot_theta_mag
        lda mveit_alpha_sgn
        sta rot_theta_sgn
        lda #<cb_b_wx_lo
        sta pos_a_ptr
        lda #>cb_b_wx_lo
        sta pos_a_ptr+1
        lda #<cb_b_wy_lo
        sta pos_b_ptr
        lda #>cb_b_wy_lo
        sta pos_b_ptr+1
        jsr rotate_pos_pair_inplace

        ; --- Step 2b: rotate position by beta (yz plane) ----------------------
        lda cb_b_zdist
        sta z_temp_lo
        lda cb_b_zdist+1
        sta z_temp_hi
        lda cb_b_z_sgn
        sta z_temp_sgn

        lda mveit_beta_mag
        sta rot_theta_mag
        lda mveit_beta_sgn
        sta rot_theta_sgn
        lda #<cb_b_wy_lo
        sta pos_a_ptr
        lda #>cb_b_wy_lo
        sta pos_a_ptr+1
        lda #<z_temp_lo
        sta pos_b_ptr
        lda #>z_temp_lo
        sta pos_b_ptr+1
        jsr rotate_pos_pair_inplace

        lda z_temp_lo
        sta cb_b_zdist
        lda z_temp_hi
        sta cb_b_zdist+1
        lda z_temp_sgn
        sta cb_b_z_sgn

        ; --- Step 3: z -= player_speed -----------------------------------------
        ; Mirror mveit_advance_a: behind-camera ships keep their rotated
        ; position so the compass can show their direction continuously
        ; instead of triggering a respawn back to the front.
        lda cb_b_z_sgn
        bmi _mvb_orient

        sec
        lda cb_b_zdist
        sbc player_speed
        sta cb_b_zdist
        lda cb_b_zdist+1
        sbc #0
        sta cb_b_zdist+1
        bcc _mvb_respawn                ; underflow -> ship flew through us

        ; COBRA_Z_MIN close-pass respawn dropped here too -- see the comment
        ; in mveit_advance_a. Rotation in Step 2 pulls z through small
        ; values as the ship rotates behind the player, and tripping a
        ; respawn there breaks the compass wrap.
        lda cb_b_zdist+1
        cmp #>COBRA_Z_MAX
        bcc _mvb_orient
        bne _mvb_clamp_max
        lda cb_b_zdist
        cmp #<COBRA_Z_MAX
        bcc _mvb_orient
_mvb_clamp_max:
        lda #<COBRA_Z_MAX
        sta cb_b_zdist
        lda #>COBRA_Z_MAX
        sta cb_b_zdist+1
        bra _mvb_orient

_mvb_respawn:
        jsr respawn_cobra_b
        rts

_mvb_orient:
        lda #<cb_b_nosev
        sta orient_vec_ptr
        lda #>cb_b_nosev
        sta orient_vec_ptr+1
        jsr mveit_rotate_orient_block

        ; Ship B's own self-rotation. Combined Elite-style INWK+29/+30 byte
        ; (bit 7 = sign, bits 0..6 = magnitude); split before invoking
        ; mveit_rotate_self_block, which still consumes the (mag, sgn) pair.
        lda cb_b_self_alpha
        ora cb_b_self_beta
        and #$7F
        beq _mvb_no_self

        lda mveit_alpha_mag
        pha
        lda mveit_alpha_sgn
        pha
        lda mveit_beta_mag
        pha
        lda mveit_beta_sgn
        pha

        lda cb_b_self_alpha
        and #$7F
        sta mveit_alpha_mag
        lda cb_b_self_alpha
        and #$80
        sta mveit_alpha_sgn
        lda cb_b_self_beta
        and #$7F
        sta mveit_beta_mag
        lda cb_b_self_beta
        and #$80
        sta mveit_beta_sgn

        lda #<cb_b_nosev
        sta cur_orient_ptr
        lda #>cb_b_nosev
        sta cur_orient_ptr+1
        jsr mveit_rotate_self_block

        pla
        sta mveit_beta_sgn
        pla
        sta mveit_beta_mag
        pla
        sta mveit_alpha_sgn
        pla
        sta mveit_alpha_mag
_mvb_no_self:
        rts


mveit_alpha_mag:  .byte 0
mveit_alpha_sgn:  .byte 0
mveit_beta_mag:   .byte 0
mveit_beta_sgn:   .byte 0
z_temp_lo:        .byte 0
z_temp_hi:        .byte 0
z_temp_sgn:       .byte 0


;---------------------------------------------------------------------------------------
; compute_zdist - cb_a_zdist = Z_MID + signed_amplitude(zangle), where the amplitude
; is Z_AMP * sin(zangle) / 256. Uses signed_sin to get sin's sign+magnitude, then
; FMLTU to scale magnitude by Z_AMP, then adds/subtracts from Z_MID with 16-bit
; arithmetic so the ship swings cleanly between Z_MID-Z_AMP and Z_MID+Z_AMP.
;---------------------------------------------------------------------------------------
compute_zdist:
        lda cb_zangle
        jsr signed_sin                  ; A = mag, X = sign byte
        sta _cz_mag
        stx _cz_sgn

        lda #COBRA_Z_AMP
        sta em_Q
        lda _cz_mag
        jsr elite_fmltu                 ; A = mag * Z_AMP / 256
        sta _cz_mag

        bit _cz_sgn
        bmi _cz_neg
        clc
        lda #<COBRA_Z_MID
        adc _cz_mag
        sta cb_a_zdist
        lda #>COBRA_Z_MID
        adc #0
        sta cb_a_zdist+1
        rts
_cz_neg:
        sec
        lda #<COBRA_Z_MID
        sbc _cz_mag
        sta cb_a_zdist
        lda #>COBRA_Z_MID
        sbc #0
        sta cb_a_zdist+1
        rts

_cz_mag: .byte 0
_cz_sgn: .byte 0
