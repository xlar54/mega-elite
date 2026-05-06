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
