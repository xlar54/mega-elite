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
;     mvs5                   : upstream Elite MVS5 -- rotate one orient pair
;       (e.g. roofv_x/nosev_x) by a fixed 1/16 rad with (1-1/512) damping,
;       16-bit precision. Operates on lo+hi pairs; replaces the 8-bit
;       rotate_orient_*_inplace primitives once the orient widening
;       refactor is complete.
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


;---------------------------------------------------------------------------------------
; mvs5 - rotate one orient component pair by a fixed 1/16 rad with damping.
;
; Direct port of upstream Elite's MVS5: rotates two 16-bit signed-magnitude
; values in place using Minsky form, with a (1 - 1/512) multiplier on each
; that provides the orthonormalisation back-pressure (TIDY then catches the
; residual error every 16 frames).
;
;   if direction positive (mvs5_dir bit 7 clear):
;     X_new = X * (1 - 1/512) + Y / 16
;     Y_new = Y * (1 - 1/512) - X_new / 16
;   if direction negative (mvs5_dir bit 7 set):
;     X_new = X * (1 - 1/512) - Y / 16
;     Y_new = Y * (1 - 1/512) + X_new / 16
;
; The rotation magnitude is FIXED at 1/16 rad (~3.6 degrees). To achieve a
; non-trivial angular rate, call mvs5 once per frame for as many frames as
; the rate counter (INWK+29 / +30 magnitude) permits. This is what makes
; the upstream "duration counter with damping" model possible -- each
; counter unit is one mvs5 step.
;
; Inputs:  mvs5_x_ptr -> base of first orient vector  (e.g. roofv_x_lo)
;          mvs5_y_ptr -> base of second orient vector (e.g. nosev_x_lo)
;          Y          = byte offset of the component pair within the vector
;                       (0 = x, 2 = y, 4 = z, when mvs5_*_ptr points at vec_x_lo)
;          mvs5_dir   = direction byte (sign in bit 7)
;
; Outputs: both pairs at offsets Y..Y+1 mutated in place.
; Clobbers: A, X, em_P/Q/R/S/T/T1/U. Y is preserved.
;
; No consumers yet -- this is the standalone primitive. Wiring it into
; mveit_rotate_orient_block / mveit_rotate_self_block (replacing the 8-bit
; rotate_orient_*_inplace pair) is the next step in the orient-widening
; refactor.
;---------------------------------------------------------------------------------------
mvs5:
        sty mvs5_y_off                  ; stash component offset

        ; --- Step 1: (em_S em_R) = X * (1 - 1/512) = X - |X|/512
        iny                             ; X_hi at offset Y+1
        lda (mvs5_x_ptr),y
        and #$7F
        lsr
        sta em_T                        ; T = |X_hi|/2  (= |X|/512, ignoring lo/512)

        dey                             ; back to X_lo offset
        lda (mvs5_x_ptr),y
        sec
        sbc em_T                        ; lo - T (lo of |X|/512)
        sta em_R                        ; R = new lo

        iny
        lda (mvs5_x_ptr),y
        sbc #0                          ; propagate borrow into hi (sign untouched)
        sta em_S                        ; S = new hi

        ; --- Step 2: (A em_P) = Y/16, signed by Y's sign and direction
        ldy mvs5_y_off
        lda (mvs5_y_ptr),y
        sta em_P                        ; P = Y_lo
        iny
        lda (mvs5_y_ptr),y
        sta mvs5_tmp                    ; cache Y_hi
        and #$80
        sta em_T                        ; T = sign(Y_hi)
        lda mvs5_tmp
        and #$7F                        ; A = |Y_hi|

        lsr                             ; (A P) = (A P) / 16
        ror em_P
        lsr
        ror em_P
        lsr
        ror em_P
        lsr
        ror em_P

        ora em_T                        ; restore Y's sign
        eor mvs5_dir                    ; flip if direction negative
        jsr elite_add                   ; (A X) = (A em_P) + (em_S em_R) = X_new

        ; Store X_new back at offsets mvs5_y_off..+1
        sta mvs5_tmp                    ; A = X_new hi
        ldy mvs5_y_off
        txa                             ; X = X_new lo
        sta (mvs5_x_ptr),y
        iny
        lda mvs5_tmp
        sta (mvs5_x_ptr),y

        ; --- Step 3: (em_S em_R) = Y * (1 - 1/512)
        ldy mvs5_y_off
        iny
        lda (mvs5_y_ptr),y
        and #$7F
        lsr
        sta em_T                        ; T = |Y_hi|/2

        dey
        lda (mvs5_y_ptr),y
        sec
        sbc em_T
        sta em_R                        ; R = new lo

        iny
        lda (mvs5_y_ptr),y
        sbc #0
        sta em_S                        ; S = new hi

        ; --- Step 4: (A em_P) = -X_new/16, signed (the leading minus sign
        ;     in the y_new formula means we EOR with $80 in addition to dir).
        ldy mvs5_y_off
        lda (mvs5_x_ptr),y
        sta em_P                        ; P = X_new_lo
        iny
        lda (mvs5_x_ptr),y
        sta mvs5_tmp                    ; cache X_new_hi
        and #$80
        sta em_T                        ; T = sign(X_new)
        lda mvs5_tmp
        and #$7F                        ; A = |X_new_hi|

        lsr
        ror em_P
        lsr
        ror em_P
        lsr
        ror em_P
        lsr
        ror em_P

        ora em_T                        ; restore X_new sign
        eor mvs5_dir
        eor #$80                        ; the leading minus in the y formula
        jsr elite_add                   ; (A X) = Y_new

        ; Store Y_new back at offsets mvs5_y_off..+1
        sta mvs5_tmp
        ldy mvs5_y_off
        txa
        sta (mvs5_y_ptr),y
        iny
        lda mvs5_tmp
        sta (mvs5_y_ptr),y

        ldy mvs5_y_off                  ; restore Y to caller's expectation
        rts

mvs5_dir:    .byte 0
mvs5_y_off:  .byte 0
mvs5_tmp:    .byte 0


;---------------------------------------------------------------------------------------
; mvs4 - apply player alpha and beta to one orient vector.
;
; Direct port of upstream Elite's MVS4. Rotates the 6-byte orient vector at
; mvs4_ptr through the player's roll (mveit_alpha) and pitch (mveit_beta)
; using the small-angle approximation in Minsky form, exactly as upstream:
;
;   alpha (roll, in xy plane):
;       vec_y -= alpha * vec_x_hi
;       vec_x += alpha * vec_y_hi    (vec_y_hi is the just-updated value)
;
;   beta  (pitch, in yz plane):
;       vec_y -= beta  * vec_z_hi
;       vec_z += beta  * vec_y_hi    (vec_y_hi is the just-updated value)
;
; Each operation is one elite_mad call: A = -vec_*_hi or vec_*_hi, em_Q =
; alpha or beta, (em_S em_R) = the addend vec, output (A X) = new vec.
;
; Inputs:  mvs4_ptr -> base of orient vector (6 bytes: x_lo, x_hi, y_lo,
;                       y_hi, z_lo, z_hi)
;          mveit_alpha = player roll  (combined sign-mag byte; 0 = no roll)
;          mveit_beta  = player pitch (combined sign-mag byte; 0 = no pitch)
;
; Outputs: vector mutated in place.
; Clobbers: A, X, Y, em_P, em_Q, em_R, em_S, em_T, em_T1, em_U, mvs4_tmp.
;---------------------------------------------------------------------------------------
mvs4:
        ; --- Apply alpha (roll, xy plane) ---
        lda mveit_alpha
        sta em_Q

        ; vec_y -= alpha * vec_x_hi  (i.e. (S R) = vec_y; A = -vec_x_hi)
        ldy #2
        lda (mvs4_ptr),y                ; vec_y_lo
        sta em_R
        iny
        lda (mvs4_ptr),y                ; vec_y_hi
        sta em_S
        ldy #1
        lda (mvs4_ptr),y                ; vec_x_hi
        eor #$80                        ; -vec_x_hi
        jsr elite_mad                   ; (A X) = Q*A + (S R) = -alpha*vec_x_hi + vec_y
        sta mvs4_tmp
        ldy #2
        txa
        sta (mvs4_ptr),y                ; vec_y_lo (lo of result)
        iny
        lda mvs4_tmp
        sta (mvs4_ptr),y                ; vec_y_hi (hi of result)

        ; vec_x += alpha * vec_y_hi  (using the just-updated vec_y_hi)
        ldy #0
        lda (mvs4_ptr),y                ; vec_x_lo
        sta em_R
        iny
        lda (mvs4_ptr),y                ; vec_x_hi
        sta em_S
        ldy #3
        lda (mvs4_ptr),y                ; vec_y_hi (just updated)
        jsr elite_mad                   ; (A X) = alpha*vec_y_hi + vec_x
        sta mvs4_tmp
        ldy #0
        txa
        sta (mvs4_ptr),y                ; vec_x_lo
        iny
        lda mvs4_tmp
        sta (mvs4_ptr),y                ; vec_x_hi

        ; --- Apply beta (pitch, yz plane) ---
        lda mveit_beta
        sta em_Q

        ; vec_y -= beta * vec_z_hi
        ldy #2
        lda (mvs4_ptr),y                ; vec_y_lo
        sta em_R
        iny
        lda (mvs4_ptr),y                ; vec_y_hi
        sta em_S
        ldy #5
        lda (mvs4_ptr),y                ; vec_z_hi
        eor #$80                        ; -vec_z_hi
        jsr elite_mad
        sta mvs4_tmp
        ldy #2
        txa
        sta (mvs4_ptr),y                ; vec_y_lo
        iny
        lda mvs4_tmp
        sta (mvs4_ptr),y                ; vec_y_hi

        ; vec_z += beta * vec_y_hi
        ldy #4
        lda (mvs4_ptr),y                ; vec_z_lo
        sta em_R
        iny
        lda (mvs4_ptr),y                ; vec_z_hi
        sta em_S
        ldy #3
        lda (mvs4_ptr),y                ; vec_y_hi (just updated)
        jsr elite_mad
        sta mvs4_tmp
        ldy #4
        txa
        sta (mvs4_ptr),y                ; vec_z_lo
        iny
        lda mvs4_tmp
        sta (mvs4_ptr),y                ; vec_z_hi
        rts

mvs4_tmp: .byte 0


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

        ; nosev is now 16-bit: hi bytes at offsets 1 (x), 3 (y), 5 (z),
        ; bit 7 of each hi = sign. Velocity uses just the hi byte (mag bits
        ; 0..6) -- the lo byte's precision matters only for orient
        ; integration, not per-frame velocity.
        ldy #1
        lda (cur_orient_ptr),y          ; nosev_x_hi
        sta _csv_tmp
        and #$7F
        sta em_Q
        lda _csv_speed
        jsr elite_fmltu
        sta ship_dx_mag
        lda _csv_tmp
        and #$80
        sta ship_dx_sgn

        ldy #3
        lda (cur_orient_ptr),y          ; nosev_y_hi
        sta _csv_tmp
        and #$7F
        sta em_Q
        lda _csv_speed
        jsr elite_fmltu
        sta ship_dy_mag
        lda _csv_tmp
        and #$80
        sta ship_dy_sgn

        ldy #5
        lda (cur_orient_ptr),y          ; nosev_z_hi
        sta _csv_tmp
        and #$7F
        sta em_Q
        lda _csv_speed
        jsr elite_fmltu
        sta ship_dz_mag
        lda _csv_tmp
        and #$80
        sta ship_dz_sgn
        rts

_csv_speed:    .byte 0
_csv_tmp:      .byte 0                   ; cached hi byte for sign extraction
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

        ; Tick the main-loop counter once per frame. Used inside
        ; mveit_advance_one to stagger per-ship TIDY across frames so the
        ; cost of orthonormalising the orientation matrices spreads evenly
        ; instead of all ships piling onto the same frame.
        inc mcnt

        ; Walk FRIN, advancing every active ship. Slot 0 (the player's
        ; current target) is frozen while its death flash is active so
        ; the explosion ring doesn't drift mid-explosion.
        ldx #0
_mva_loop:
        lda FRIN,x
        beq _mva_done
        cpx #0
        bne _mva_advance
        lda cb_death_flash
        bne _mva_skip                   ; freeze slot 0 mid-flash
_mva_advance:
        jsr mveit_advance_one
_mva_skip:
        inx
        bra _mva_loop
_mva_done:
        rts


; Bit mask for the per-ship TIDY schedule. With $0F, each ship is tidied
; every 16 frames, but the XOR with the slot index in mveit_advance_one
; staggers them: slot 0 fires at mcnt = 0, 16, 32, ...; slot 1 fires at
; mcnt = 1, 17, 33, ...; slot N fires at mcnt = N, N+16, N+32, .... So
; the per-frame cost is at most ceil(NSHIPS/16) tidy passes, regardless
; of how many ships are alive.
TIDY_MASK = $0F

mcnt:             .byte 0           ; free-running per-frame counter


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
        ; STUB. The previous Gram-Schmidt + NORM implementation operated on
        ; the 4-byte packed orient and is incompatible with the 16-bit
        ; orient block this commit introduces. The 16-bit MVS4/MVS5 carry
        ; (1 - 1/512) damping that bounds drift in the short term, but
        ; without TIDY the orient matrices will deorthonormalise over
        ; several minutes of continuous rotation. A 16-bit reimplementation
        ; of TIDY (rewriting project_roofv_perp_nosev and
        ; normalize_orient_axis_inplace for lo+hi pairs) is the next
        ; commit.
        rts

_tidy_legacy_unused:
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
; mveit_rotate_orient_block - rotate the active ship's 18-byte orient block
; through the player's per-frame alpha (roll) and beta (pitch) by calling
; mvs4 once per orient vector (nosev at +0, roofv at +6, sidev at +12).
;
; Inputs: orient_vec_ptr -> 18-byte orient block (nosev base)
;         mveit_alpha_mag/sgn  -> player roll
;         mveit_beta_mag/sgn   -> player pitch
;
; The split mveit_alpha/beta_mag/sgn pair coming in from mveit_advance is
; combined into single Elite-shape sign-magnitude bytes (mveit_alpha and
; mveit_beta) right here, since mvs4 reads the combined form.
;---------------------------------------------------------------------------------------
mveit_rotate_orient_block:
        lda mveit_alpha_mag
        ora mveit_alpha_sgn
        sta mveit_alpha
        lda mveit_beta_mag
        ora mveit_beta_sgn
        sta mveit_beta

        ; mvs4_ptr = orient_vec_ptr (= nosev)
        lda orient_vec_ptr
        sta mvs4_ptr
        lda orient_vec_ptr+1
        sta mvs4_ptr+1
        jsr mvs4

        ; Advance to roofv (+6 from nosev)
        clc
        lda mvs4_ptr
        adc #6
        sta mvs4_ptr
        bcc _mrob_skip_a
        inc mvs4_ptr+1
_mrob_skip_a:
        jsr mvs4

        ; Advance to sidev (+6 from roofv)
        clc
        lda mvs4_ptr
        adc #6
        sta mvs4_ptr
        bcc _mrob_skip_b
        inc mvs4_ptr+1
_mrob_skip_b:
        jsr mvs4
        rts


;---------------------------------------------------------------------------------------
; mveit_rotate_self_block - rotate the ship at cur_orient_ptr around its own
; alpha (roll) and beta (pitch) axes. Implemented via three mvs5 calls per
; rotation -- one per axis component (x, y, z) -- matching upstream MVEIT
; Part 8.
;
; Inputs: cur_orient_ptr -> 18-byte orient block (nosev base)
;         mveit_beta_mag/sgn   -> self pitch (mix roofv with nosev)
;         mveit_alpha_mag/sgn  -> self roll  (mix roofv with sidev)
;---------------------------------------------------------------------------------------
mveit_rotate_self_block:
        lda mveit_alpha_mag
        ora mveit_alpha_sgn
        sta mveit_alpha
        lda mveit_beta_mag
        ora mveit_beta_sgn
        sta mveit_beta

        ; --- self pitch by beta: rotate (roofv, nosev) component pairs ---
        lda mveit_beta
        beq _mrs_after_pitch
        sta mvs5_dir
        ; mvs5_x_ptr = roofv (cur_orient_ptr + 6)
        clc
        lda cur_orient_ptr
        adc #6
        sta mvs5_x_ptr
        lda cur_orient_ptr+1
        adc #0
        sta mvs5_x_ptr+1
        ; mvs5_y_ptr = nosev (cur_orient_ptr + 0)
        lda cur_orient_ptr
        sta mvs5_y_ptr
        lda cur_orient_ptr+1
        sta mvs5_y_ptr+1
        ldy #0
        jsr mvs5
        ldy #2
        jsr mvs5
        ldy #4
        jsr mvs5

_mrs_after_pitch:
        ; --- self roll by alpha: rotate (roofv, sidev) component pairs ---
        lda mveit_alpha
        beq _mrs_done
        sta mvs5_dir
        ; mvs5_x_ptr = roofv (still pointing at it from above, but recompute
        ; in case _mrs_after_pitch was reached without setting it)
        clc
        lda cur_orient_ptr
        adc #6
        sta mvs5_x_ptr
        lda cur_orient_ptr+1
        adc #0
        sta mvs5_x_ptr+1
        ; mvs5_y_ptr = sidev (cur_orient_ptr + 12)
        clc
        lda cur_orient_ptr
        adc #12
        sta mvs5_y_ptr
        lda cur_orient_ptr+1
        adc #0
        sta mvs5_y_ptr+1
        ldy #0
        jsr mvs5
        ldy #2
        jsr mvs5
        ldy #4
        jsr mvs5
_mrs_done:
        rts


; Combined Elite-shape sign-magnitude rates used by mvs4 / mvs5.
mveit_alpha:    .byte 0
mveit_beta:     .byte 0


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
; rotate_orient_block_90cw_step - rotate the 18-byte orient block at
; orient_vec_ptr (nosev, roofv, sidev) by one CW step around world Y.
;
; In 16-bit orient terms (per 6-byte vector with x_lo/hi, y_lo/hi, z_lo/hi
; at offsets 0/1, 2/3, 4/5):
;   new x = old z          (swap (lo, hi) at offsets 0/1 with 4/5)
;   new y = old y          (unchanged)
;   new z = -old x         (after swap, flip sign bit of new z_hi at offset 5)
;
; Equivalently: copy old z into new x, then negate the sign of new z (which
; now holds old x). One swap + one EOR per vector.
;---------------------------------------------------------------------------------------
rotate_orient_block_90cw_step:
        jsr _rob_rotate_one_vector      ; nosev
        clc
        lda orient_vec_ptr
        adc #6
        sta orient_vec_ptr
        bcc _rob_skip_a
        inc orient_vec_ptr+1
_rob_skip_a:
        jsr _rob_rotate_one_vector      ; roofv
        clc
        lda orient_vec_ptr
        adc #6
        sta orient_vec_ptr
        bcc _rob_skip_b
        inc orient_vec_ptr+1
_rob_skip_b:
        jsr _rob_rotate_one_vector      ; sidev
        rts

_rob_rotate_one_vector:
        ; Swap (x_lo, x_hi) at offsets 0,1 with (z_lo, z_hi) at offsets 4,5.
        ldy #0
        lda (orient_vec_ptr),y
        pha
        ldy #4
        lda (orient_vec_ptr),y
        ldy #0
        sta (orient_vec_ptr),y
        pla
        ldy #4
        sta (orient_vec_ptr),y

        ldy #1
        lda (orient_vec_ptr),y
        pha
        ldy #5
        lda (orient_vec_ptr),y
        ldy #1
        sta (orient_vec_ptr),y
        pla
        ldy #5
        ; new z_hi = old x_hi with sign flipped (since new z = -old x).
        eor #$80
        sta (orient_vec_ptr),y
        rts


;---------------------------------------------------------------------------------------
; mveit_advance_one - per-ship MVEIT physics. Single routine, parameterised
; by ship slot index in X (0 = cobra A, 1 = cobra B). Adding more ships is
; just adding rows to the ship_* LUTs in ships.asm.
;
; Steps (matches the upstream MVEIT pipeline order):
;   1. position += nosev * own_speed                  (camera_axis_add per axis)
;   2a. rotate (wx, wy) by player alpha                (rotate_pos_pair_inplace)
;   2b. rotate (wy, zdist) by player beta              (rotate_pos_pair_inplace,
;                                                       via z_temp_* staging)
;   3. z -= player_speed; underflow -> respawn this slot;
;                         overflow -> clamp to COBRA_Z_MAX.
;   4. rotate orient block by player alpha + beta      (mveit_rotate_orient_block)
;   5. ship's own self-rotation                        (mveit_rotate_self_block)
;
; Inputs:  X = ship slot index (preserved across the routine via mvad_slot)
;          mveit_alpha/beta_mag/sgn  -- player rates (set by mveit_advance)
;          ship's per-slot state via the LUTs in ships.asm
;
; The position block is addressed via cur_pos_ptr at offsets:
;   +0..2 = wx_lo, wx_hi, wx_sgn
;   +3..5 = wy_lo, wy_hi, wy_sgn
;   +6..7 = zdist (16-bit magnitude)
;   +8    = z_sgn
;---------------------------------------------------------------------------------------
mveit_advance_one:
        stx mvad_slot

        ; Stage per-ship pointers from the LUTs.
        lda ship_orient_lo,x
        sta cur_orient_ptr
        sta orient_vec_ptr
        lda ship_orient_hi,x
        sta cur_orient_ptr+1
        sta orient_vec_ptr+1
        lda ship_pos_lo,x
        sta cur_pos_ptr
        lda ship_pos_hi,x
        sta cur_pos_ptr+1
        lda ship_self_lo,x
        sta cur_self_ptr
        lda ship_self_hi,x
        sta cur_self_ptr+1
        ; Reuse pos_a_ptr (zero-page) as a scratch indirect-Y target for the
        ; speed dereference; it gets overwritten with the real wx pointer
        ; in Step 2a before rotate_pos_pair_inplace needs it.
        lda ship_speed_lo,x
        sta pos_a_ptr
        lda ship_speed_hi,x
        sta pos_a_ptr+1

        ; --- Step 1: position += nosev * own_speed -----------------------------
        ldy #0
        lda (pos_a_ptr),y               ; A = speed
        jsr compute_ship_velocity       ; ship_d{x,y,z}_* = nosev * speed

        ldy #0                          ; wx at +0..+2
        lda ship_dx_mag
        sta ca_delta_mag
        lda ship_dx_sgn
        sta ca_delta_sgn
        jsr _mvad_apply_axis_delta

        ldy #3                          ; wy at +3..+5
        lda ship_dy_mag
        sta ca_delta_mag
        lda ship_dy_sgn
        sta ca_delta_sgn
        jsr _mvad_apply_axis_delta

        ldy #6                          ; zdist+z_sgn at +6..+8
        lda ship_dz_mag
        sta ca_delta_mag
        lda ship_dz_sgn
        sta ca_delta_sgn
        jsr _mvad_apply_axis_delta

        ; --- Step 2a: rotate (wx, wy) by alpha -----------------------------
        lda mveit_alpha_mag
        sta rot_theta_mag
        lda mveit_alpha_sgn
        sta rot_theta_sgn
        ; pos_a = &wx_lo, pos_b = &wy_lo (offsets 0 and 3 in pos block).
        lda cur_pos_ptr
        sta pos_a_ptr
        lda cur_pos_ptr+1
        sta pos_a_ptr+1
        clc
        lda cur_pos_ptr
        adc #3
        sta pos_b_ptr
        lda cur_pos_ptr+1
        adc #0
        sta pos_b_ptr+1
        jsr rotate_pos_pair_inplace

        ; --- Step 2b: rotate (wy, zdist) by beta, via z_temp staging -------
        ; The rotation primitive expects two contiguous lo/hi/sgn triples;
        ; pos block has wy at +3..+5 and zdist+z_sgn at +6..+8 contiguously,
        ; so we can point pos_a at wy and pos_b at zdist directly.
        lda mveit_beta_mag
        sta rot_theta_mag
        lda mveit_beta_sgn
        sta rot_theta_sgn
        clc
        lda cur_pos_ptr
        adc #3                          ; &wy_lo
        sta pos_a_ptr
        lda cur_pos_ptr+1
        adc #0
        sta pos_a_ptr+1
        clc
        lda cur_pos_ptr
        adc #6                          ; &zdist_lo (followed by zdist_hi, z_sgn)
        sta pos_b_ptr
        lda cur_pos_ptr+1
        adc #0
        sta pos_b_ptr+1
        jsr rotate_pos_pair_inplace

        ; --- Step 3: z -= player_speed; respawn on underflow, clamp on max ---
        ldy #8                          ; z_sgn
        lda (cur_pos_ptr),y
        bmi _mvad_orient                ; behind camera -> skip clamp/respawn

        ldy #6                          ; zdist lo
        sec
        lda (cur_pos_ptr),y
        sbc player_speed
        sta (cur_pos_ptr),y
        iny
        lda (cur_pos_ptr),y
        sbc #0
        sta (cur_pos_ptr),y
        bcc _mvad_respawn               ; underflow -> ship flew through us

        ; Clamp to COBRA_Z_MAX (zdist hi already in A from the SBC above).
        cmp #>COBRA_Z_MAX
        bcc _mvad_orient
        bne _mvad_clamp_max
        ldy #6
        lda (cur_pos_ptr),y
        cmp #<COBRA_Z_MAX
        bcc _mvad_orient
_mvad_clamp_max:
        ldy #6
        lda #<COBRA_Z_MAX
        sta (cur_pos_ptr),y
        iny
        lda #>COBRA_Z_MAX
        sta (cur_pos_ptr),y
        bra _mvad_orient

_mvad_respawn:
        ldx mvad_slot
        jmp respawn_ship                ; tail call

_mvad_orient:
        ; --- Step 4: rotate orient by player alpha + beta -------------------
        ; orient_vec_ptr was set above to the slot's nosev block.
        jsr mveit_rotate_orient_block

        ; --- Step 5: ship's own self-rotation -------------------------------
        ; cb_X_self_alpha/beta are Elite-shape sign-mag bytes (bit 7 = sign,
        ; bits 0..6 = magnitude) at offsets 0/1 in the ship's self block.
        ;
        ; NOTE: upstream MVEIT Part 8 also DAMPS each counter here (decrement
        ; bits 0..6 unless they're at $7F). We don't apply that yet -- our
        ; mveit_rotate_self_block is rate-based (rotation step is proportional
        ; to magnitude), not fixed-step like Elite's MVS5, so damping the
        ; magnitude here would kill the wingman's slow-tumble init within a
        ; couple of frames. The damping fix is part of the MVS5 port: once
        ; rotation is fixed-step, magnitude becomes a duration counter and
        ; per-frame decrement starts making sense.
        ldy #0
        lda (cur_self_ptr),y
        sta mvad_alpha_byte
        ldy #1
        lda (cur_self_ptr),y
        sta mvad_beta_byte
        lda mvad_alpha_byte
        ora mvad_beta_byte
        and #$7F
        beq _mvad_no_self               ; both magnitudes zero -> done

        ; Save the player's rates so the next ship's player rotation still
        ; sees the right values, then plug in this ship's self rates.
        lda mveit_alpha_mag
        pha
        lda mveit_alpha_sgn
        pha
        lda mveit_beta_mag
        pha
        lda mveit_beta_sgn
        pha

        lda mvad_alpha_byte
        and #$7F
        sta mveit_alpha_mag
        lda mvad_alpha_byte
        and #$80
        sta mveit_alpha_sgn
        lda mvad_beta_byte
        and #$7F
        sta mveit_beta_mag
        lda mvad_beta_byte
        and #$80
        sta mveit_beta_sgn

        ; cur_orient_ptr is already pointing at the slot's nosev.
        jsr mveit_rotate_self_block

        pla
        sta mveit_beta_sgn
        pla
        sta mveit_beta_mag
        pla
        sta mveit_alpha_sgn
        pla
        sta mveit_alpha_mag
_mvad_no_self:
        ; --- Step 6: maybe TIDY this ship's orient (Elite MCNT EOR XSAV) ---
        ; Stagger across frames: ship X is tidied when (mcnt XOR X) & TIDY_MASK
        ; == 0. With TIDY_MASK = $0F, each ship gets one tidy per 16 frames,
        ; spread one slot per frame across the active set.
        lda mcnt
        eor mvad_slot
        and #TIDY_MASK
        bne _mvad_tidy_done
        ; cur_orient_ptr is still pointing at this ship's nosev block.
        jsr tidy_ship
_mvad_tidy_done:
        rts


;---------------------------------------------------------------------------------------
; _mvad_apply_axis_delta - apply a signed delta (ca_delta_mag/sgn) to a
; lo/hi/sgn triple in the position block addressed by cur_pos_ptr at offset
; Y. Internal helper for mveit_advance_one.
;---------------------------------------------------------------------------------------
_mvad_apply_axis_delta:
        sty mvad_axis_y
        lda (cur_pos_ptr),y
        sta ca_base_lo
        iny
        lda (cur_pos_ptr),y
        sta ca_base_hi
        iny
        lda (cur_pos_ptr),y
        sta ca_base_sgn
        jsr camera_axis_add
        ldy mvad_axis_y
        lda ca_out_lo
        sta (cur_pos_ptr),y
        iny
        lda ca_out_hi
        sta (cur_pos_ptr),y
        iny
        lda ca_out_sgn
        sta (cur_pos_ptr),y
        rts


mvad_slot:        .byte 0
mvad_axis_y:      .byte 0
mvad_alpha_byte:  .byte 0
mvad_beta_byte:   .byte 0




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
