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
;     rotate_pos_pair_inplace : Minsky-form 16-bit rotation of two position
;       axes (lo, hi, sgn triples). Used by mveit_advance_one's player
;       view-rotation step.
;     mvs5                   : upstream Elite MVS5 -- rotate one orient
;       component pair (e.g. roofv_x/nosev_x) by a fixed 1/16 rad with
;       (1-1/512) damping, 16-bit precision. Used for ship self-rotation.
;     mvs4                   : upstream Elite MVS4 -- apply player alpha
;       and beta to one orient vector via three elite_mad calls each.
;       Used for camera-frame rotation of every ship's orient block.
;
; Higher-level physics (compute_ship_velocity, mveit_advance, tidy_ship,
; etc.) live below the primitives.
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
; pos_add_scaled_axis - add a scaled source axis into a destination axis:
;
;   dst = dst + (src * theta / 256)
;
; with an optional sign flip on the product. This is the primitive MVEIT Part 5
; uses for the original interleaved location rotation:
;
;   y = y - alpha*x
;   z = z + beta*y
;   y = y - beta*z
;   x = x + alpha*y
;
; Inputs:
;   pos_a_ptr -> dst axis (lo, hi, sgn)
;   pos_b_ptr -> src axis (lo, hi, sgn)
;   rot_theta_mag / rot_theta_sgn
;   pos_delta_flip = 0 or $80
;---------------------------------------------------------------------------------------
pos_add_scaled_axis:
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
        sta _pasa_delta_lo
        lda MULTOUT+2
        sta _pasa_delta_hi

        ldy #2
        lda (pos_b_ptr),y
        eor rot_theta_sgn
        eor pos_delta_flip
        and #$80
        sta _pasa_delta_sgn

        ldy #0
        lda (pos_a_ptr),y
        sta sma_a_lo
        iny
        lda (pos_a_ptr),y
        sta sma_a_hi
        ldy #2
        lda (pos_a_ptr),y
        sta sma_a_sgn
        lda _pasa_delta_lo
        sta sma_b_lo
        lda _pasa_delta_hi
        sta sma_b_hi
        lda _pasa_delta_sgn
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
        rts

_pasa_delta_lo:  .byte 0
_pasa_delta_hi:  .byte 0
_pasa_delta_sgn: .byte 0
pos_delta_flip:  .byte 0


;---------------------------------------------------------------------------------------
; mveit_rotate_position_block - original Elite MVEIT Part 5 location rotation.
;
; cur_pos_ptr points at the 9-byte position block:
;   +0..2 = x, +3..5 = y, +6..8 = z
;
; This deliberately does NOT use rotate_pos_pair_inplace twice. The original
; interleaves roll and pitch and delays the final x update until after pitch has
; changed y. Updating x during a separate roll pass changes the path whenever
; alpha and beta are both non-zero.
;---------------------------------------------------------------------------------------
mveit_rotate_position_block:
        ; y = y - alpha*x
        lda mveit_alpha_mag
        beq _mrpb_after_alpha_y
        sta rot_theta_mag
        lda mveit_alpha_sgn
        sta rot_theta_sgn
        lda #$80
        sta pos_delta_flip
        clc
        lda cur_pos_ptr
        adc #3
        sta pos_a_ptr
        lda cur_pos_ptr+1
        adc #0
        sta pos_a_ptr+1
        lda cur_pos_ptr
        sta pos_b_ptr
        lda cur_pos_ptr+1
        sta pos_b_ptr+1
        jsr pos_add_scaled_axis
_mrpb_after_alpha_y:

        lda mveit_beta_mag
        beq _mrpb_after_beta
        sta rot_theta_mag
        lda mveit_beta_sgn
        sta rot_theta_sgn

        ; z = z + beta*y
        lda #0
        sta pos_delta_flip
        clc
        lda cur_pos_ptr
        adc #6
        sta pos_a_ptr
        lda cur_pos_ptr+1
        adc #0
        sta pos_a_ptr+1
        clc
        lda cur_pos_ptr
        adc #3
        sta pos_b_ptr
        lda cur_pos_ptr+1
        adc #0
        sta pos_b_ptr+1
        jsr pos_add_scaled_axis

        ; y = y - beta*z
        lda #$80
        sta pos_delta_flip
        clc
        lda cur_pos_ptr
        adc #3
        sta pos_a_ptr
        lda cur_pos_ptr+1
        adc #0
        sta pos_a_ptr+1
        clc
        lda cur_pos_ptr
        adc #6
        sta pos_b_ptr
        lda cur_pos_ptr+1
        adc #0
        sta pos_b_ptr+1
        jsr pos_add_scaled_axis
_mrpb_after_beta:

        ; x = x + alpha*y
        lda mveit_alpha_mag
        beq _mrpb_done
        sta rot_theta_mag
        lda mveit_alpha_sgn
        sta rot_theta_sgn
        lda #0
        sta pos_delta_flip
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
        jsr pos_add_scaled_axis
_mrpb_done:
        rts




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

        ; nosev is 16-bit on the $60 = 1.0 storage scale; rescale each hi
        ; byte to the historic 0..255 range via _ceo_unscale before feeding
        ; FMLTU, so per-frame velocity stays in the same world units it
        ; had pre-orient-widening (otherwise velocities would be 38% of
        ; intended, since elite_fmltu's mag * speed / 256 is implicitly
        ; sized to "1.0 = 255").
        ldy #1
        lda (cur_orient_ptr),y          ; nosev_x_hi
        sta _csv_tmp
        and #$7F
        jsr unscale_orient_mag                ; A = mag rescaled to 0..255
        sta em_Q
        lda _csv_speed
        jsr elite_fmltu
        sta ship_dx_mag
        lda _csv_tmp
        and #$80
        sta ship_dx_sgn

        ldy #3
        lda (cur_orient_ptr),y
        sta _csv_tmp
        and #$7F
        jsr unscale_orient_mag
        sta em_Q
        lda _csv_speed
        jsr elite_fmltu
        sta ship_dy_mag
        lda _csv_tmp
        and #$80
        sta ship_dy_sgn

        ldy #5
        lda (cur_orient_ptr),y
        sta _csv_tmp
        and #$7F
        jsr unscale_orient_mag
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
;   4. position.z += -player_speed            (crosses through zero into rear z)
;   5. orientation vectors rotated by alpha and beta
;
; alpha = -cb_roll_rate (8-bit two's complement -> sign-mag). Upstream Elite
; flips JSTX when producing ALPHA: a right roll moves the cockpit gauge right,
; but the outside universe is rotated the opposite way.
; beta  = cb_pitch_rate_hi (high byte of the 16-bit pitch rate accumulator).
;
; After this routine, ship positions and orientation vectors remain in the
; front flight frame. Non-front views are applied later by PLUT-style render
; transforms.
;---------------------------------------------------------------------------------------
mveit_advance:
        ; Convert player roll rate to sign-magnitude ALPHA, with the upstream
        ; sign flip between cockpit control and universe rotation.
        lda cb_roll_rate
        eor #$FF
        clc
        adc #1
        sta mva_alpha_signed
        bpl _mva_alpha_pos
        sec
        lda #0
        sbc mva_alpha_signed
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

        ; Walk FRIN, advancing every active ship. A slot whose INWK+31
        ; explosion timer is non-zero is frozen so its explosion doesn't
        ; drift mid-flash.
        ;
        ; mveit_advance_one clobbers X (uses it for LUT lookups, calls
        ; into TIDY/MVS4/MVS5 that don't preserve X), so save the loop
        ; slot to mva_xsav before the JSR and restore before the INX --
        ; matches upstream's STX XSAV / LDX XSAV pattern around MAL1.
        ldx #0
_mva_loop:
        lda FRIN,x
        beq _mva_done
        bmi _mva_skip_celestial
        stx mva_xsav

        ; Freeze exploding slots generically. The combat path writes the hit
        ; ship's INWK+31 timer, so this applies to any active slot.
        lda ship_expl_lo,x
        sta pos_a_ptr
        lda ship_expl_hi,x
        sta pos_a_ptr+1
        ldy #0
        lda (pos_a_ptr),y
        bne _mva_skip_restore

        ldx mva_xsav
        jsr mveit_advance_one
_mva_skip_restore:
        ldx mva_xsav
_mva_skip_celestial:
        inx
        bra _mva_loop
_mva_done:
        jmp planet_update


mva_xsav:         .byte 0           ; FRIN-loop slot save across mveit_advance_one
mva_alpha_signed: .byte 0           ; effective two's-complement ALPHA after sign flip


; Per-slot TIDY schedule (upstream Elite MCNT EOR XSAV). With $0F, each
; slot is tidied every 16 frames, but the XOR with the slot index in
; mveit_advance_one staggers them: slot 0 fires at mcnt=0,16,32,...;
; slot 1 fires at mcnt=1,17,33,...; slot N at mcnt=N,N+16,N+32,... .
; Performance isn't the motivation on MEGA65, but the staggered cadence
; spreads TIDY's HW-multiplier traffic evenly so no single frame absorbs
; the cost of orthonormalising every ship.
TIDY_MASK = $0F

; Enable Elite's periodic orientation cleanup. TIDY fires on a staggered
; every-16-frame cadence and rebuilds the ship's basis after the small-angle
; MVS4/MVS5 rotations have accumulated drift.
ENABLE_TIDY = 1
TIDY_REBUILD_SIDEV = 1                  ; rebuild sidev as roofv x nosev
TIDY_CLEAR_LO_BYTES = 0                 ; preserve MVS4/MVS5 fractional lows for smooth render
TIDY_PERP_ROOFV = 1                     ; make roofv perpendicular to nosev

mcnt:             .byte 0           ; free-running per-frame counter




;---------------------------------------------------------------------------------------
; tidy_ship - tidy the ship's 18-byte orient block in place.
;
; Full 16-bit-preserving TIDY. The original Elite TIDY fully orthonormalises
; the matrix: normalise nosev, adjust roofv to be perpendicular to nosev,
; normalise roofv, rebuild sidev, then clear orientation lo bytes. This port
; keeps the same shape, but all corrective writes produce valid 16-bit
; signed-magnitude components because the renderer consumes both lo and hi.
;
; Algorithm:
;
;   1. NORM(nosev) -- estimate length from hi bytes, rescale full lo+hi pair.
;   2. Pick the "big" nosev axis and recompute the matching roofv component
;      as a full 16-bit value so roofv . nosev = 0.
;   3. NORM(roofv) -- same as step 1.
;   4. sidev = roofv x nosev, also as full 16-bit values.
;
; Unlike upstream's pure 8-bit TIL1 tail, the default MEGA65 path does not
; clear low bytes. Clearing them is mathematically valid for the original
; renderer, but visible here because _ceo_unpack_axis folds lo bytes into the
; projected orientation.
;
; Inputs:  cur_orient_ptr -> 18-byte orient block (nosev at +0, roofv at +6,
;          sidev at +12; each vector laid out x_lo, x_hi, y_lo, y_hi, z_lo, z_hi)
; Outputs: orient block orthonormalised in place.
;---------------------------------------------------------------------------------------
tidy_ship:
        ; --- Optional Phase 0: zero all orient lo bytes upfront ---
        ; This matches upstream Elite's pure 8-bit TIDY, but it is disabled in
        ; the MEGA65 path because the renderer folds lo bytes into the visible
        ; orientation. Clearing them makes the ship visibly snap.
        .if TIDY_CLEAR_LO_BYTES != 0
            ldy #16
            lda #0
_ts_clear_lo:
            sta (cur_orient_ptr),y
            dey
            dey
            bpl _ts_clear_lo
        .endif

        ; --- Phase 1: NORM nosev, preserving lo-byte precision ---
        lda #0
        sta tidy_base
        jsr _tidy_norm_inplace

        ; --- Phase 2: stable-axis perpendicular for roofv ---
        .if TIDY_PERP_ROOFV != 0
            jsr _tidy_perp_roofv_stable
        .endif

        ; --- Phase 3: NORM roofv, preserving lo-byte precision ---
        lda #6
        sta tidy_base
        jsr _tidy_norm_inplace

        ; --- Phase 4: sidev = roofv x nosev ---
        .if TIDY_REBUILD_SIDEV != 0
            jsr _tidy_cross_to_sidev16
        .endif

        ; --- Optional Phase 5: upstream TIL1-style low-byte clear ---
        .if TIDY_CLEAR_LO_BYTES != 0
            jmp _tidy_clear_orient_lo_bytes ; tail call
        .else
            rts
        .endif


;---------------------------------------------------------------------------------------
; _tidy_clear_orient_lo_bytes - clear all x/y/z low bytes in nosev, roofv,
; and sidev for the active 18-byte orientation block.
;---------------------------------------------------------------------------------------
_tidy_clear_orient_lo_bytes:
        ldy #16
        lda #0
_tcol_loop:
        sta (cur_orient_ptr),y
        dey
        dey
        bpl _tcol_loop
        rts


;---------------------------------------------------------------------------------------
; _tidy_norm_inplace - normalise the 16-bit signed-mag 3-vector at orient
; offset tidy_base (0=nosev, 6=roofv) to unit length on the $6000 scale.
;
; Length is estimated from the hi bytes with upstream Elite's SQUA/LL5 path,
; but each component is rescaled as a full 16-bit value:
;
;   component = component * 96 / length_hi
;
; That preserves MVS4/MVS5's fractional low-byte rotation state instead of
; snapping the orientation to an 8-bit basis every TIDY tick.
;---------------------------------------------------------------------------------------
_tidy_norm_inplace:
        ; --- |v|^2 in (em_R em_Q) ---
        ldy tidy_base
        iny                             ; hi-byte offset of x (1, 7, 13)
        lda (cur_orient_ptr),y
        and #$7F
        jsr elite_squa
        sta em_R
        lda em_P
        sta em_Q

        ldy tidy_base
        iny
        iny
        iny                             ; hi-byte offset of y (3, 9, 15)
        lda (cur_orient_ptr),y
        and #$7F
        jsr elite_squa
        sta tidy_t
        clc
        lda em_P
        adc em_Q
        sta em_Q
        lda tidy_t
        adc em_R
        sta em_R

        ldy tidy_base
        iny
        iny
        iny
        iny
        iny                             ; hi-byte offset of z (5, 11, 17)
        lda (cur_orient_ptr),y
        and #$7F
        jsr elite_squa
        sta tidy_t
        clc
        lda em_P
        adc em_Q
        sta em_Q
        lda tidy_t
        adc em_R
        sta em_R

        ; |v| = sqrt((em_R em_Q)) -> em_Q
        jsr elite_ll5

        lda em_Q
        beq _tnp_done                   ; degenerate, bail
        sta tidy_divisor                ; 8-bit length estimate from hi bytes

        jsr _tidy_load_xyz
        ldy #0
        jsr _tidy_scale_component_by_q8
        ldy #2
        jsr _tidy_scale_component_by_q8
        ldy #4
        jsr _tidy_scale_component_by_q8
        jsr _tidy_store_xyz
_tnp_done:
        rts


;---------------------------------------------------------------------------------------
; _tidy_scale_component_by_q8 - scale tidy_x_lo/hi + Y by 96/tidy_divisor.
; Y selects x/y/z in the contiguous tidy_x_lo scratch block (0/2/4).
;---------------------------------------------------------------------------------------
_tidy_scale_component_by_q8:
        lda tidy_x_hi,y
        and #$80
        sta tidy_acc_sgn

        lda tidy_x_lo,y
        sta MULTINA
        lda tidy_x_hi,y
        and #$7F
        sta MULTINA+1
        lda #0
        sta MULTINA+2
        sta MULTINA+3

        lda #96
        sta MULTINB
        lda #0
        sta MULTINB+1
        sta MULTINB+2
        sta MULTINB+3

        ; Stage the product before feeding it to the divider. MEGA65's
        ; multiplier is combinatorial: writing MULTINA below changes MULTOUT
        ; immediately, so reading MULTOUT byte-by-byte while also writing
        ; MULTINA would corrupt the numerator.
        lda MULTOUT
        sta tidy_q_lo
        lda MULTOUT+1
        sta tidy_q_hi
        lda MULTOUT+2
        sta tidy_t

        lda tidy_q_lo
        sta MULTINA
        lda tidy_q_hi
        sta MULTINA+1
        lda tidy_t
        sta MULTINA+2
        lda #0
        sta MULTINA+3

        lda tidy_divisor
        sta MULTINB
        lda #0
        sta MULTINB+1
        sta MULTINB+2
        sta MULTINB+3
_tscbq_wait:
        bit DIVBUSY
        bmi _tscbq_wait

        lda DIVOUT+6
        ora DIVOUT+7
        bne _tscbq_clamp
        lda DIVOUT+5
        and #$80
        bne _tscbq_clamp
        lda DIVOUT+4
        sta tidy_x_lo,y
        lda DIVOUT+5
        and #$7F
        ora tidy_acc_sgn
        sta tidy_x_hi,y
        rts
_tscbq_clamp:
        lda #$FF
        sta tidy_x_lo,y
        lda #$7F
        ora tidy_acc_sgn
        sta tidy_x_hi,y
        rts


;---------------------------------------------------------------------------------------
; _tidy_scale_one_component - scale tidy_x_lo/hi (or _y_, _z_) by $6000/|v|
; in place. Y selects which component: 0=x, 2=y, 4=z. Sign of input preserved.
;---------------------------------------------------------------------------------------
_tidy_scale_one_component:
        ; Load |comp_lo|, |comp_hi| with sign bit cleared, save sign.
        lda tidy_x_lo,y
        sta MULTINA                     ; numerator_lo of (|c| * $6000) -- need 24-bit
        lda tidy_x_hi,y                 ; |c|_hi + sign
        pha                             ; stash for sign restoration
        and #$7F
        sta MULTINA+1
        lda #0
        sta MULTINA+2
        sta MULTINA+3

        ; B = $6000 (constant)
        lda #$00
        sta MULTINB
        lda #$60
        sta MULTINB+1
        lda #0
        sta MULTINB+2
        sta MULTINB+3

        ; MULTOUT[3:0] = |comp| * $6000 (24-bit value, fits in 32 with leading zeros).
        ; Stage the product before writing MULTINA. MEGA65's multiplier is
        ; combinatorial, so writing MULTINA byte-by-byte while still reading
        ; MULTOUT would corrupt the later numerator bytes.
        lda MULTOUT
        sta tidy_q_lo
        lda MULTOUT+1
        sta tidy_q_hi
        lda MULTOUT+2
        sta tidy_num_hi
        lda MULTOUT+3
        sta tidy_t

        lda tidy_q_lo
        sta MULTINA
        lda tidy_q_hi
        sta MULTINA+1
        lda tidy_num_hi
        sta MULTINA+2
        lda tidy_t
        sta MULTINA+3

        ; Divisor = |v| (16-bit)
        lda tidy_v_lo
        sta MULTINB
        lda tidy_v_hi
        sta MULTINB+1
        lda #0
        sta MULTINB+2
        sta MULTINB+3
_tnp_div_wait:
        bit DIVBUSY
        bmi _tnp_div_wait

        ; INTEGER quotient is at DIVOUT+4..+7 (DIVOUT+0..+3 is the fractional
        ; part). For unit-bounded inputs the integer quotient fits in 16-bit
        ; at DIVOUT+4..+5; clamp if the upper bytes are nonzero (overflow)
        ; or if bit 15 is set (would collide with the sign bit).
        lda DIVOUT+6
        ora DIVOUT+7
        bne _tnp_clamp
        lda DIVOUT+5
        and #$80
        bne _tnp_clamp
        lda DIVOUT+5                    ; new_hi (sign-clear)
        bra _tnp_have_hi_lo
_tnp_clamp:
        lda #$7F                        ; saturate hi -> $7F
        sta tidy_t
        lda #$FF                        ; saturate lo -> $FF
        sta tidy_x_lo,y
        bra _tnp_have_hi
_tnp_have_hi_lo:
        sta tidy_t                      ; new_hi without sign
        lda DIVOUT+4
        sta tidy_x_lo,y                 ; new_lo
_tnp_have_hi:

        ; Restore sign bit on hi byte.
        pla
        and #$80
        ora tidy_t
        sta tidy_x_hi,y
        rts


;---------------------------------------------------------------------------------------
; _tidy_load_xyz - copy 6 bytes from orient[tidy_base .. tidy_base+5] into
; tidy_x_lo, tidy_x_hi, tidy_y_lo, tidy_y_hi, tidy_z_lo, tidy_z_hi.
;
; tidy_x_lo through tidy_z_hi are LAID OUT CONTIGUOUSLY (6 bytes) so that
; _tidy_scale_one_component can address them as tidy_x_lo,y with y = 0/2/4.
;---------------------------------------------------------------------------------------
_tidy_load_xyz:
        ldy tidy_base
        ldx #0
_tlx_loop:
        lda (cur_orient_ptr),y
        sta tidy_x_lo,x
        iny
        inx
        cpx #6
        bne _tlx_loop
        rts

_tidy_store_xyz:
        ldy tidy_base
        ldx #0
_tsx_loop:
        lda tidy_x_lo,x
        sta (cur_orient_ptr),y
        iny
        inx
        cpx #6
        bne _tsx_loop
        rts


;---------------------------------------------------------------------------------------
; _tidy_squa16 - compute |a|^2 where a is a 16-bit signed-mag value.
; Result is 32-bit unsigned magnitude in MULTOUT[3:0].
;
; Inputs:  A = a_lo, X = a_hi (sign in bit 7 of X, mag bits 0..6)
; Output:  MULTOUT[3:0] = |a|^2 (32-bit unsigned)
; Clobbers: MULTINA[0..3], MULTINB[0..3]
;---------------------------------------------------------------------------------------
_tidy_squa16:
        sta MULTINA
        sta MULTINB
        txa
        and #$7F
        sta MULTINA+1
        sta MULTINB+1
        lda #0
        sta MULTINA+2
        sta MULTINA+3
        sta MULTINB+2
        sta MULTINB+3
        rts


;---------------------------------------------------------------------------------------
; _tidy_acc_add_multout - tidy_acc[0..3] += MULTOUT[0..3] (32-bit unsigned).
;---------------------------------------------------------------------------------------
_tidy_acc_add_multout:
        clc
        lda tidy_acc
        adc MULTOUT
        sta tidy_acc
        lda tidy_acc+1
        adc MULTOUT+1
        sta tidy_acc+1
        lda tidy_acc+2
        adc MULTOUT+2
        sta tidy_acc+2
        lda tidy_acc+3
        adc MULTOUT+3
        sta tidy_acc+3
        rts


;---------------------------------------------------------------------------------------
; _tidy_sqrt32 - 32-bit unsigned sqrt via Newton's method. Initial guess is
; $6000 (= 1.0 in our scale), so for unit-ish inputs (|v|^2 near $24000000)
; this converges in a couple of iterations. For inputs far from unit, more
; iterations needed; we do 4 to be safe.
;
; Newton iteration: y_new = (y + x/y) / 2
;
; Input:  tidy_acc[0..3] = 32-bit unsigned x
; Output: tidy_v_lo/hi = 16-bit unsigned sqrt(x)
; Clobbers: A, X, MULTINA, MULTINB, DIVOUT
;---------------------------------------------------------------------------------------
_tidy_sqrt32:
        ; If x = 0, |v| = 0 (caller bails out)
        lda tidy_acc
        ora tidy_acc+1
        ora tidy_acc+2
        ora tidy_acc+3
        bne _ts_init
        sta tidy_v_lo
        sta tidy_v_hi
        rts

_ts_init:
        ; Initial guess y = $6000
        lda #$00
        sta tidy_v_lo
        lda #$60
        sta tidy_v_hi

        ldx #4                          ; 4 iterations
_ts_loop:
        ; q = x / y  (32-bit unsigned / 16-bit unsigned -> 16-bit quotient)
        lda tidy_acc
        sta MULTINA
        lda tidy_acc+1
        sta MULTINA+1
        lda tidy_acc+2
        sta MULTINA+2
        lda tidy_acc+3
        sta MULTINA+3
        lda tidy_v_lo
        sta MULTINB
        lda tidy_v_hi
        sta MULTINB+1
        lda #0
        sta MULTINB+2
        sta MULTINB+3
_ts_div_wait:
        bit DIVBUSY
        bmi _ts_div_wait

        ; y_new = (y + q) / 2. y is 16-bit, q is 16-bit (DIVOUT+4..+5 are the
        ; integer quotient on MEGA65; +0..+3 are fractional bits). Sum could
        ; carry into bit 16, propagate that through the shift.
        ;
        ; If q overflows 16-bit (DIVOUT+6 / +7 nonzero), clamp q to $FFFF
        ; via a local copy so Newton's method stays bounded on huge inputs.
        lda DIVOUT+4
        sta tidy_q_lo
        lda DIVOUT+5
        sta tidy_q_hi
        lda DIVOUT+6
        ora DIVOUT+7
        beq _ts_q_ok
        lda #$FF
        sta tidy_q_lo
        sta tidy_q_hi
_ts_q_ok:
        clc
        lda tidy_v_lo
        adc tidy_q_lo
        sta tidy_v_lo
        lda tidy_v_hi
        adc tidy_q_hi
        ; A = sum_hi, C = carry-out into bit 16
        ror                             ; bit 16 (C) -> bit 7 of A; bit 0 of A -> C
        sta tidy_v_hi
        ror tidy_v_lo

        dex
        bne _ts_loop
        rts


;---------------------------------------------------------------------------------------
; _tidy_perp_roofv_stable - upstream Elite TIS3-style stable-axis perpendicular.
;
; Picks the strongest nosev axis (the one with top 2 magnitude bits set in
; its hi byte; check x first, then y, default to z) and recomputes ONLY the
; corresponding roofv component analytically:
;
;   roofv[S] = -(n[A] * r[A] + n[B] * r[B]) / n[S]
;
; where S is the big axis and A, B are the other two. This guarantees
; roofv . nosev = 0 without requiring the divide to ever use a small
; denominator (n[S] always has |.| >= 1/4 of unit length, since the "big"
; check requires bit 13 or bit 14 of the 15-bit magnitude to be set).
;
; The other two roofv components are KEPT unchanged (preserves any
; small-angle Minsky drift that's still close to perpendicular).
;
; Inputs:  cur_orient_ptr -> orient block (n at +0..+5, r at +6..+11)
; Outputs: orient[6..11] mutated in place (only one of x/y/z hi+lo changed)
;---------------------------------------------------------------------------------------
_tidy_perp_roofv_stable:
        ; --- Default: z is the big axis (recompute roofv_z) ---
        lda #0
        sta tidy_perp_a_idx              ; A axis = x (lo offset 0)
        lda #2
        sta tidy_perp_b_idx              ; B axis = y (lo offset 2)
        lda #4
        sta tidy_perp_s_idx              ; S axis = z (lo offset 4)

        ; Check if nosev_x is big (top 2 mag bits set)
        ldy #1                           ; nosev_x_hi
        lda (cur_orient_ptr),y
        and #%01100000
        beq _tps_check_y
        ; x is big: A=y, B=z, S=x
        lda #2
        sta tidy_perp_a_idx
        lda #4
        sta tidy_perp_b_idx
        lda #0
        sta tidy_perp_s_idx
        bra _tps_compute

_tps_check_y:
        ; Check if nosev_y is big
        ldy #3                           ; nosev_y_hi
        lda (cur_orient_ptr),y
        and #%01100000
        beq _tps_compute                 ; y also small -> z is big (defaults)
        ; y is big: A=x, B=z, S=y
        lda #0
        sta tidy_perp_a_idx
        lda #4
        sta tidy_perp_b_idx
        lda #2
        sta tidy_perp_s_idx

_tps_compute:
        ; Term 1: tidy_acc = n[A] * r[A]  (signed 16x16 -> 32)
        ldy tidy_perp_a_idx
        jsr _tidy_load_a_from_orient    ; tidy_a = n[A]
        lda tidy_perp_a_idx
        clc
        adc #6
        tay
        jsr _tidy_load_b_from_orient    ; tidy_b = r[A]
        jsr _tidy_mul_a_b_to_acc        ; acc = n[A] * r[A]

        ; Term 2: tidy_acc += n[B] * r[B]
        ldy tidy_perp_b_idx
        jsr _tidy_load_a_from_orient    ; tidy_a = n[B]
        lda tidy_perp_b_idx
        clc
        adc #6
        tay
        jsr _tidy_load_b_from_orient    ; tidy_b = r[B]
        jsr _tidy_madd_a_b_to_acc       ; acc = n[A]*r[A] + n[B]*r[B]

        ; Divide by n[S], then negate: r[S] = -acc / n[S].
        ldy tidy_perp_s_idx
        jsr _tidy_load_a_from_orient    ; tidy_a = n[S] divisor
        jsr _tidy_acc_div_smag16        ; tidy_v = acc / n[S]
        lda tidy_acc_sgn
        eor #$80
        sta tidy_acc_sgn

        ; Store result as new r[S] at orient[6 + s_idx].
        lda tidy_perp_s_idx
        clc
        adc #6
        tay
        jmp _tidy_store_v_to_orient_at_y


;---------------------------------------------------------------------------------------
; _tidy_load_n_hi_by_idx / _tidy_load_r_hi_by_idx - load one hi-byte component
; selected by Y = 0/2/4. N lives at orient +1/+3/+5; R at +7/+9/+11.
;---------------------------------------------------------------------------------------
_tidy_load_n_hi_by_idx:
        iny
        lda (cur_orient_ptr),y
        rts

_tidy_load_r_hi_by_idx:
        tya
        clc
        adc #7
        tay
        lda (cur_orient_ptr),y
        rts


;---------------------------------------------------------------------------------------
; _tidy_div_ap_by_divisor - divide a signed-mag 16-bit numerator (A em_P)
; by signed-mag tidy_divisor, returning an 8-bit signed-mag quotient in A.
; This is the MEGA65 equivalent of Elite's DVIDT/TIS1 result shape.
;---------------------------------------------------------------------------------------
_tidy_div_ap_by_divisor:
        sta tidy_num_hi
        eor tidy_divisor
        and #$80
        sta tidy_acc_sgn

        lda em_P
        sta MULTINA
        lda tidy_num_hi
        and #$7F
        sta MULTINA+1
        lda #0
        sta MULTINA+2
        sta MULTINA+3

        lda tidy_divisor
        and #$7F
        beq _tdabd_zero
        sta MULTINB
        lda #0
        sta MULTINB+1
        sta MULTINB+2
        sta MULTINB+3
_tdabd_wait:
        bit DIVBUSY
        bmi _tdabd_wait

        lda DIVOUT+5
        ora DIVOUT+6
        ora DIVOUT+7
        bne _tdabd_clamp
        lda DIVOUT+4
        and #$80
        bne _tdabd_clamp
        lda DIVOUT+4
        beq _tdabd_zero                 ; canonical +0, no negative zero
        ora tidy_acc_sgn
        rts
_tdabd_clamp:
        lda #$7F
        ora tidy_acc_sgn
        rts
_tdabd_zero:
        lda #0
        rts


;---------------------------------------------------------------------------------------
; _tidy_acc_div_smag16 - signed-magnitude divide of 32-bit accumulator by
; 16-bit divisor.
;
; Inputs:  tidy_acc[0..3] = 32-bit unsigned magnitude (numerator)
;          tidy_acc_sgn   = numerator sign (bit 7)
;          tidy_a_lo/hi   = 16-bit unsigned magnitude (divisor)
;          tidy_a_sgn     = divisor sign (bit 7)
; Outputs: tidy_v_lo/hi   = 16-bit unsigned quotient (clamped to $7FFF)
;          tidy_acc_sgn   = result sign = (acc_sgn ^ a_sgn) bit 7
;---------------------------------------------------------------------------------------
_tidy_acc_div_smag16:
        lda tidy_acc
        sta MULTINA
        lda tidy_acc+1
        sta MULTINA+1
        lda tidy_acc+2
        sta MULTINA+2
        lda tidy_acc+3
        sta MULTINA+3
        lda tidy_a_lo
        sta MULTINB
        lda tidy_a_hi
        sta MULTINB+1
        lda #0
        sta MULTINB+2
        sta MULTINB+3
_tads_wait:
        bit DIVBUSY
        bmi _tads_wait

        ; Integer quotient at DIVOUT+4..+7. Clamp to $7FFF on overflow.
        lda DIVOUT+6
        ora DIVOUT+7
        bne _tads_clamp
        lda DIVOUT+5
        and #$80
        bne _tads_clamp
        lda DIVOUT+4
        sta tidy_v_lo
        lda DIVOUT+5
        sta tidy_v_hi
        bra _tads_sign
_tads_clamp:
        lda #$FF
        sta tidy_v_lo
        lda #$7F
        sta tidy_v_hi
_tads_sign:
        lda tidy_acc_sgn
        eor tidy_a_sgn
        and #$80
        sta tidy_acc_sgn
        rts


;---------------------------------------------------------------------------------------
; _tidy_load_a_from_orient - load 16-bit signed-mag into tidy_a from orient[Y..Y+1]
;---------------------------------------------------------------------------------------
_tidy_load_a_from_orient:
_tidy_load_a_from_orient_at_y:
        lda (cur_orient_ptr),y
        sta tidy_a_lo
        iny
        lda (cur_orient_ptr),y
        sta tidy_a_hi
        and #$80
        sta tidy_a_sgn
        lda tidy_a_hi
        and #$7F
        sta tidy_a_hi
        rts


_tidy_load_b_from_orient:
        lda (cur_orient_ptr),y
        sta tidy_b_lo
        iny
        lda (cur_orient_ptr),y
        sta tidy_b_hi
        and #$80
        sta tidy_b_sgn
        lda tidy_b_hi
        and #$7F
        sta tidy_b_hi
        rts


_tidy_store_a_to_orient_at_y:
        lda tidy_a_lo
        sta (cur_orient_ptr),y
        iny
        lda tidy_a_hi
        and #$7F
        ora tidy_a_sgn
        sta (cur_orient_ptr),y
        rts


;---------------------------------------------------------------------------------------
; _tidy_mul_a_b_to_acc - multiply two signed-mag 16-bit values into 32-bit
; signed-mag accumulator (tidy_acc[0..3] = magnitude, tidy_acc_sgn = sign byte).
;
; Inputs:  tidy_a_lo/hi/sgn, tidy_b_lo/hi/sgn (sign byte has sign in bit 7,
;          mag bits cleared to 0; sgn=$80 means negative)
; Output:  tidy_acc[0..3] = |a| * |b| (32-bit unsigned)
;          tidy_acc_sgn   = sign(a) ^ sign(b)  (bit 7 only)
;---------------------------------------------------------------------------------------
_tidy_mul_a_b_to_acc:
        lda tidy_a_lo
        sta MULTINA
        lda tidy_a_hi
        sta MULTINA+1
        lda #0
        sta MULTINA+2
        sta MULTINA+3
        lda tidy_b_lo
        sta MULTINB
        lda tidy_b_hi
        sta MULTINB+1
        lda #0
        sta MULTINB+2
        sta MULTINB+3
        ; Copy MULTOUT[0..3] into tidy_acc.
        ldx #3
_tmul_copy:
        lda MULTOUT,x
        sta tidy_acc,x
        dex
        bpl _tmul_copy
        ; Sign = a_sgn ^ b_sgn.
        lda tidy_a_sgn
        eor tidy_b_sgn
        and #$80
        sta tidy_acc_sgn
        rts


;---------------------------------------------------------------------------------------
; _tidy_madd_a_b_to_acc - tidy_acc += signed_product(a, b).
;
; Same inputs as _tidy_mul_a_b_to_acc. The product is computed via HW mult,
; then ADDED to the existing 32-bit signed-mag accumulator.
;---------------------------------------------------------------------------------------
_tidy_madd_a_b_to_acc:
        lda tidy_a_lo
        sta MULTINA
        lda tidy_a_hi
        sta MULTINA+1
        lda #0
        sta MULTINA+2
        sta MULTINA+3
        lda tidy_b_lo
        sta MULTINB
        lda tidy_b_hi
        sta MULTINB+1
        lda #0
        sta MULTINB+2
        sta MULTINB+3

        ; Sign of new term:
        lda tidy_a_sgn
        eor tidy_b_sgn
        and #$80
        sta tidy_t

        ; If signs match (acc_sgn == new term's sign), add magnitudes.
        ; Otherwise compare magnitudes and subtract smaller from larger.
        cmp tidy_acc_sgn
        beq _tmadd_same

        ; Different signs: |acc| - |term| (or |term| - |acc|).
        ; Compare 32-bit magnitudes.
        lda tidy_acc+3
        cmp MULTOUT+3
        bcc _tmadd_term_bigger
        bne _tmadd_acc_bigger
        lda tidy_acc+2
        cmp MULTOUT+2
        bcc _tmadd_term_bigger
        bne _tmadd_acc_bigger
        lda tidy_acc+1
        cmp MULTOUT+1
        bcc _tmadd_term_bigger
        bne _tmadd_acc_bigger
        lda tidy_acc
        cmp MULTOUT
        bcc _tmadd_term_bigger

_tmadd_acc_bigger:
        ; tidy_acc -= MULTOUT (sign stays as tidy_acc_sgn)
        sec
        lda tidy_acc
        sbc MULTOUT
        sta tidy_acc
        lda tidy_acc+1
        sbc MULTOUT+1
        sta tidy_acc+1
        lda tidy_acc+2
        sbc MULTOUT+2
        sta tidy_acc+2
        lda tidy_acc+3
        sbc MULTOUT+3
        sta tidy_acc+3
        rts

_tmadd_term_bigger:
        ; tidy_acc = MULTOUT - tidy_acc; sign = tidy_t
        sec
        lda MULTOUT
        sbc tidy_acc
        sta tidy_acc
        lda MULTOUT+1
        sbc tidy_acc+1
        sta tidy_acc+1
        lda MULTOUT+2
        sbc tidy_acc+2
        sta tidy_acc+2
        lda MULTOUT+3
        sbc tidy_acc+3
        sta tidy_acc+3
        lda tidy_t
        sta tidy_acc_sgn
        rts

_tmadd_same:
        ; Same signs: just add magnitudes.
        clc
        lda tidy_acc
        adc MULTOUT
        sta tidy_acc
        lda tidy_acc+1
        adc MULTOUT+1
        sta tidy_acc+1
        lda tidy_acc+2
        adc MULTOUT+2
        sta tidy_acc+2
        lda tidy_acc+3
        adc MULTOUT+3
        sta tidy_acc+3
        rts


;---------------------------------------------------------------------------------------
; _tidy_acc_div_6000 - tidy_v = tidy_acc / $6000 (16-bit unsigned quotient).
; Sign byte tidy_acc_sgn is preserved unchanged (caller copies to result if
; building a signed-mag result).
;---------------------------------------------------------------------------------------
_tidy_acc_div_6000:
        lda tidy_acc
        sta MULTINA
        lda tidy_acc+1
        sta MULTINA+1
        lda tidy_acc+2
        sta MULTINA+2
        lda tidy_acc+3
        sta MULTINA+3
        lda #$00
        sta MULTINB
        lda #$60
        sta MULTINB+1
        lda #0
        sta MULTINB+2
        sta MULTINB+3
_tad_wait:
        bit DIVBUSY
        bmi _tad_wait

        ; Integer quotient is at DIVOUT+4..+7 (MEGA65 puts fraction at +0..+3).
        ; Clamp to $7FFF if the upper bytes are nonzero or bit 15 of the
        ; 16-bit quotient is set (would collide with the sign bit).
        lda DIVOUT+6
        ora DIVOUT+7
        bne _tad_clamp
        lda DIVOUT+5
        and #$80
        bne _tad_clamp
        lda DIVOUT+4
        sta tidy_v_lo
        lda DIVOUT+5
        sta tidy_v_hi
        rts
_tad_clamp:
        lda #$FF
        sta tidy_v_lo
        lda #$7F
        sta tidy_v_hi
        rts


;---------------------------------------------------------------------------------------
; _tidy_smag16_add - tidy_a = tidy_a + tidy_b (signed-mag 16-bit add).
;
; tidy_a and tidy_b are stored as separate (lo, hi, sgn) triples where
; hi has its sign bit cleared (mag in 0..$7FFF, sign in sgn byte bit 7).
;
; Output: tidy_a_lo/hi/sgn = a + b
;---------------------------------------------------------------------------------------
_tidy_smag16_add:
        lda tidy_a_sgn
        eor tidy_b_sgn
        and #$80
        beq _tsa_same

        ; Different signs: subtract smaller magnitude from larger.
        lda tidy_a_hi
        cmp tidy_b_hi
        bcc _tsa_b_bigger
        bne _tsa_a_bigger
        lda tidy_a_lo
        cmp tidy_b_lo
        bcc _tsa_b_bigger

_tsa_a_bigger:
        sec
        lda tidy_a_lo
        sbc tidy_b_lo
        sta tidy_a_lo
        lda tidy_a_hi
        sbc tidy_b_hi
        sta tidy_a_hi
        ; sign stays as tidy_a_sgn
        rts

_tsa_b_bigger:
        sec
        lda tidy_b_lo
        sbc tidy_a_lo
        sta tidy_a_lo
        lda tidy_b_hi
        sbc tidy_a_hi
        sta tidy_a_hi
        lda tidy_b_sgn
        sta tidy_a_sgn
        rts

_tsa_same:
        clc
        lda tidy_a_lo
        adc tidy_b_lo
        sta tidy_a_lo
        lda tidy_a_hi
        adc tidy_b_hi
        sta tidy_a_hi
        ; If overflow into bit 15 (sign bit collision), clamp.
        bpl _tsa_done
        lda #$7F
        sta tidy_a_hi
        lda #$FF
        sta tidy_a_lo
_tsa_done:
        rts


;---------------------------------------------------------------------------------------
; _tidy_cross_to_sidev16 - sidev = roofv x nosev. Each component:
;
;   sidev_x = (r.y * n.z - r.z * n.y) / $6000
;   sidev_y = (r.z * n.x - r.x * n.z) / $6000
;   sidev_z = (r.x * n.y - r.y * n.x) / $6000
;
; All multiplications and subtractions are done at 16-bit signed-magnitude
; precision. The final divide by $6000 brings the result back to the $6000 =
; 1.0 orientation scale, preserving a coherent lo byte for the renderer.
;
; Inputs:  cur_orient_ptr -> orient block (n at 0..5, r at 6..11)
; Outputs: orient[12..17] = sidev (lo + hi/sign per component)
;---------------------------------------------------------------------------------------
_tidy_cross_to_sidev16:
        ; --- sidev.x = (r.y * n.z - r.z * n.y) / $6000 ---
        ldy #8                          ; r.y
        jsr _tidy_load_a_from_orient
        ldy #4                          ; n.z
        jsr _tidy_load_b_from_orient
        jsr _tidy_mul_a_b_to_acc        ; acc = r.y * n.z
        ldy #10                         ; r.z
        jsr _tidy_load_a_from_orient
        ldy #2                          ; n.y
        jsr _tidy_load_b_from_orient
        lda tidy_a_sgn
        eor #$80
        sta tidy_a_sgn
        jsr _tidy_madd_a_b_to_acc       ; acc = r.y*n.z - r.z*n.y
        jsr _tidy_acc_div_6000
        ldy #12                         ; sidev.x
        jsr _tidy_store_v_to_orient_at_y

        ; --- sidev.y = (r.z * n.x - r.x * n.z) / $6000 ---
        ldy #10                         ; r.z
        jsr _tidy_load_a_from_orient
        ldy #0                          ; n.x
        jsr _tidy_load_b_from_orient
        jsr _tidy_mul_a_b_to_acc
        ldy #6                          ; r.x
        jsr _tidy_load_a_from_orient
        ldy #4                          ; n.z
        jsr _tidy_load_b_from_orient
        lda tidy_a_sgn
        eor #$80
        sta tidy_a_sgn
        jsr _tidy_madd_a_b_to_acc
        jsr _tidy_acc_div_6000
        ldy #14                         ; sidev.y
        jsr _tidy_store_v_to_orient_at_y

        ; --- sidev.z = (r.x * n.y - r.y * n.x) / $6000 ---
        ldy #6                          ; r.x
        jsr _tidy_load_a_from_orient
        ldy #2                          ; n.y
        jsr _tidy_load_b_from_orient
        jsr _tidy_mul_a_b_to_acc
        ldy #8                          ; r.y
        jsr _tidy_load_a_from_orient
        ldy #0                          ; n.x
        jsr _tidy_load_b_from_orient
        lda tidy_a_sgn
        eor #$80
        sta tidy_a_sgn
        jsr _tidy_madd_a_b_to_acc
        jsr _tidy_acc_div_6000
        ldy #16                         ; sidev.z
        jmp _tidy_store_v_to_orient_at_y


;---------------------------------------------------------------------------------------
; _tidy_store_v_to_orient_at_y - store (tidy_v_lo, tidy_v_hi | tidy_acc_sgn)
; into orient[Y..Y+1].
;---------------------------------------------------------------------------------------
_tidy_store_v_to_orient_at_y:
        lda tidy_v_lo
        sta (cur_orient_ptr),y
        iny
        lda tidy_v_hi
        and #$7F
        ora tidy_acc_sgn
        sta (cur_orient_ptr),y
        rts


; --- Scratch storage for TIDY ---
; Per-vector load/store scratch: 6 bytes contiguous so _tidy_scale_one_component
; can address them as tidy_x_lo,Y with Y = 0/2/4.
tidy_x_lo:       .byte 0
tidy_x_hi:       .byte 0
tidy_y_lo:       .byte 0
tidy_y_hi:       .byte 0
tidy_z_lo:       .byte 0
tidy_z_hi:       .byte 0

; 16-bit signed-mag operands a and b for _tidy_mul_a_b_to_acc.
tidy_a_lo:       .byte 0
tidy_a_hi:       .byte 0       ; magnitude bits 8..14, bit 7 cleared
tidy_a_sgn:      .byte 0       ; sign in bit 7, else 0
tidy_b_lo:       .byte 0
tidy_b_hi:       .byte 0
tidy_b_sgn:      .byte 0

; 32-bit accumulator with sign byte.
tidy_acc:        .fill 4, 0
tidy_acc_sgn:    .byte 0

; 16-bit unsigned magnitude (sqrt result, also used for divide quotient).
tidy_v_lo:       .byte 0
tidy_v_hi:       .byte 0

; 16-bit quotient buffer for Newton's iteration (so we can clamp on overflow
; before adding to the running estimate).
tidy_q_lo:       .byte 0
tidy_q_hi:       .byte 0

; 16-bit signed-mag dot product on $6000 scale (Gram-Schmidt scratch).
tidy_dot_lo:     .byte 0
tidy_dot_hi:     .byte 0
tidy_dot_sgn:    .byte 0

; Scalar scratch.
tidy_base:       .byte 0       ; orient offset of vector being normalised (0/6)
tidy_iter:       .byte 0       ; loop iteration index
tidy_t:          .byte 0       ; general scratch
tidy_num_hi:     .byte 0       ; signed high byte for DVIDT-style divide
tidy_divisor:    .byte 0       ; signed-mag divisor for DVIDT-style divide

; Stable-axis perp scratch: indices of the three axes during perp_roofv.
; A and B are the "small" axes (their roofv components stay unchanged);
; S is the "big" axis whose roofv component is recomputed analytically.
tidy_perp_a_idx: .byte 0
tidy_perp_b_idx: .byte 0
tidy_perp_s_idx: .byte 0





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
        ; --- self pitch by beta: rotate (roofv, nosev) component pairs ---
        ; mvs5_dir must carry ONLY the sign bit (bit 7), NOT the full
        ; mag|sgn byte. MVS5 step 2 does `ora em_T; eor mvs5_dir` to flip
        ; the sign of the rotation term -- if mvs5_dir has any bit other
        ; than bit 7 set, EOR clobbers magnitude bits in the term, producing
        ; a corrupted rotation that visibly distorts the ship after a few
        ; frames (TACTICS_RATE = 4 sets bit 2 in mvs5_dir, so every MVS5
        ; step XORs bit 2 into the rotation magnitude). Upstream Elite's
        ; MVEIT Part 8 explicitly extracts the sign with AND #128 before
        ; calling MVS5 (see elite-source.asm RAT2 setup).
        lda mveit_beta_mag
        beq _mrs_after_pitch
        lda mveit_beta_sgn
        and #$80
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
        lda mveit_alpha_mag
        beq _mrs_done
        lda mveit_alpha_sgn
        and #$80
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




;---------------------------------------------------------------------------------------
; switch_view - Elite F1/F3/F5/F7 view change. A = target view (0=front,
; 1=right, 2=rear, 3=left).
;
; Upstream LOOK1 only changes the active view byte. It does not mutate live
; universe coordinates; per-object PLUT transforms happen later while rendering
; or testing laser hits. Keeping storage in the front flight frame is critical:
; MVEIT can then always apply player speed as z -= DELTA and pitch/roll objects
; smoothly around the cockpit without view-switch side effects.
;---------------------------------------------------------------------------------------
switch_view:
        and #3
        cmp cb_current_view
        beq _sv_done
        and #3
        sta cb_current_view
_sv_done:
        rts

sv_steps:        .byte 0


;---------------------------------------------------------------------------------------
; rotate_all_ships_90cw_step - apply one 90deg "right" step to every ship's
; position and orientation. Position rotates (x,y,z)->(-z,y,x); orientation
; vectors rotate the same way. Y component is unchanged throughout.
;---------------------------------------------------------------------------------------
rotate_all_ships_90cw_step:
        ldx #0
_sv_ship_loop:
        lda FRIN,x
        beq _sv_ship_done
        bmi _sv_ship_skip_celestial
        stx sv_xsav

        ; Stage this slot's position block through the shared LUT. The block
        ; layout is wx at +0..2, wy at +3..5, zdist/z_sgn at +6..8.
        lda ship_pos_lo,x
        sta cur_pos_ptr
        lda ship_pos_hi,x
        sta cur_pos_ptr+1

        ; tmp_x = old wx
        ldy #0
        lda (cur_pos_ptr),y
        sta sv_tmp_lo
        iny
        lda (cur_pos_ptr),y
        sta sv_tmp_hi
        iny
        lda (cur_pos_ptr),y
        sta sv_tmp_sgn

        ; new wx = -old z
        ldy #6
        lda (cur_pos_ptr),y
        ldy #0
        sta (cur_pos_ptr),y
        ldy #7
        lda (cur_pos_ptr),y
        ldy #1
        sta (cur_pos_ptr),y
        ldy #8
        lda (cur_pos_ptr),y
        eor #$80
        ldy #2
        sta (cur_pos_ptr),y

        ; new z = old wx
        ldy #6
        lda sv_tmp_lo
        sta (cur_pos_ptr),y
        iny
        lda sv_tmp_hi
        sta (cur_pos_ptr),y
        iny
        lda sv_tmp_sgn
        sta (cur_pos_ptr),y

        ; Rotate this slot's orientation vectors through the same right-view
        ; axis transform so face culling and projected edges stay coherent.
        ldx sv_xsav
        lda ship_orient_lo,x
        sta orient_vec_ptr
        lda ship_orient_hi,x
        sta orient_vec_ptr+1
        jsr rotate_orient_block_90cw_step

        ldx sv_xsav
_sv_ship_skip_celestial:
        inx
        bra _sv_ship_loop
_sv_ship_done:
        rts

sv_xsav:         .byte 0
sv_tmp_lo:       .byte 0
sv_tmp_hi:       .byte 0
sv_tmp_sgn:      .byte 0


;---------------------------------------------------------------------------------------
; rotate_orient_block_90cw_step - rotate the 18-byte orient block at
; orient_vec_ptr (nosev, roofv, sidev) by one CW step around world Y.
;
; In 16-bit orient terms (per 6-byte vector with x_lo/hi, y_lo/hi, z_lo/hi
; at offsets 0/1, 2/3, 4/5):
;   new x = -old z         (swap (lo, hi) at offsets 0/1 with 4/5)
;   new y = old y          (unchanged)
;   new z = old x
;
; Equivalently: swap x and z, then negate the sign of new x (which now holds
; old z). This matches rotate_all_ships_90cw_step's position transform:
; (x, y, z) -> (-z, y, x).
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
        eor #$80                        ; new x_hi = -old z_hi
        ldy #1
        sta (orient_vec_ptr),y
        pla
        ldy #5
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
;   2b. rotate (zdist, wy) by -player beta             (rotate_pos_pair_inplace)
;   3. z += -player_speed; behind and outside scanner range -> respawn;
;                          front overflow -> clamp to COBRA_Z_MAX.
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

        ; Stage per-ship orient and pos pointers from the LUTs.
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

        ; --- Step 0: maybe TIDY the orient block, staggered per slot ---
        ; Run BEFORE the rotation steps (matches upstream MVEIT order) so
        ; MVS4/MVS5 operate on a freshly orthonormal matrix when TIDY
        ; fires. The mcnt EOR slot phase keeps each slot at every-16-
        ; frames TIDY (slot 0 at mcnt=0,16,32,...; slot 1 at mcnt=1,17,
        ; 33,...). Performance isn't the reason -- correctness is: TIDY
        ; clears the orient lo bytes, so running it every frame would
        ; discard the fractional rotation precision MVS4/MVS5 was
        ; accumulating in those bytes between TIDY passes.
        ;
        .if ENABLE_TIDY != 0
            lda mcnt
            eor mvad_slot
            and #TIDY_MASK
            bne _mvad_skip_tidy
            jsr tidy_ship
        .endif
_mvad_skip_tidy:

        ; Reuse pos_a_ptr (zero-page) as a scratch indirect-Y target for
        ; the speed dereference; it gets overwritten with the real wx
        ; pointer in Step 2a before rotate_pos_pair_inplace needs it.
        ldx mvad_slot                   ; tidy_ship clobbered X (when fired)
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

        ; --- Step 2: rotate location by player alpha/beta ------------------
        ; Match upstream MVEIT Part 5 exactly:
        ;   y = y - alpha*x
        ;   z = z + beta*y
        ;   y = y - beta*z
        ;   x = x + alpha*y
        ; The final x update must see the pitch-adjusted y. Doing this as two
        ; independent pair rotations updates x too early and makes objects arc
        ; around the cockpit differently from Elite.
        jsr mveit_rotate_position_block

        ; --- Step 3: z += -player_speed. MVEIT keeps live positions in the
        ;     front flight frame regardless of the selected F1/F3/F5/F7 view;
        ;     the active view is a render-time PLUT transform, not persistent
        ;     storage. Use the sign-magnitude helper so crossing z=0 becomes
        ;     negative z instead of an immediate respawn. The scanner can then
        ;     show the ship passing into the rear half.
        ldy #6                          ; zdist+z_sgn at +6..+8
        lda (cur_pos_ptr),y
        sta ca_base_lo
        iny
        lda (cur_pos_ptr),y
        sta ca_base_hi
        iny
        lda (cur_pos_ptr),y
        sta ca_base_sgn
        lda player_speed
        sta ca_delta_mag
        lda #$80                        ; subtract player_speed along z
        sta ca_delta_sgn
        jsr camera_axis_add

        ldy #6
        lda ca_out_lo
        sta (cur_pos_ptr),y
        iny
        lda ca_out_hi
        sta (cur_pos_ptr),y
        iny
        lda ca_out_sgn
        sta (cur_pos_ptr),y

        ; Behind-camera ships stay alive while the scanner can place them in
        ; the lower half. Respawn only when they cross the same high-byte
        ; cutoff scanner_compute_dot_pos uses for visibility.
        bmi _mvad_check_rear_range

        ; Front-facing: clamp to COBRA_Z_MAX if own motion sent it too far out.
        lda ca_out_hi
        cmp #>COBRA_Z_MAX
        bcc _mvad_orient
        bne _mvad_clamp_max
        lda ca_out_lo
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

_mvad_check_rear_range:
        lda ca_out_hi
        cmp #SHIP_REAR_RESPAWN_HI
        bcc _mvad_orient

_mvad_respawn:
        ldx mvad_slot
        jmp respawn_ship                ; tail call

_mvad_orient:
        ; --- Step 4: rotate orient by player alpha + beta -------------------
        ; orient_vec_ptr was set above to the slot's nosev block.
        jsr mveit_rotate_orient_block

        ; --- Step 5: ship's own self-rotation, with Part 8 damping ---------
        ; cb_X_self_alpha/beta are Elite-shape sign-mag bytes (bit 7 = sign,
        ; bits 0..6 = magnitude) at offsets 0/1 in the ship's self block.
        ; Now that mveit_rotate_self_block is fixed-step MVS5, the magnitude
        ; bits behave exactly like upstream INWK+29/+30: a frame-count for
        ; how long this rotation continues.
        ;
        ; Order matches upstream MVEIT Part 8: cache the PRE-damp byte
        ; (that's what gates "rotate this frame"), then decrement (mag-1
        ; unless mag == $7F, the no-damping marker), write back to the
        ; slot, and feed the PRE-damp byte to mveit_rotate_self_block. The
        ; damp is a side effect for the NEXT frame; it must not influence
        ; this frame's decision (otherwise a counter of 1 would damp to 0
        ; and skip its final rotation -- losing one MVS5 step per
        ; tactics_update window).
        ldy #0
        lda (cur_self_ptr),y
        sta mvad_alpha_byte             ; PRE-damp alpha
        jsr _mvad_damp_counter          ; A = damped alpha
        ldy #0
        sta (cur_self_ptr),y            ; write damped back for next frame

        ldy #1
        lda (cur_self_ptr),y
        sta mvad_beta_byte              ; PRE-damp beta
        jsr _mvad_damp_counter
        ldy #1
        sta (cur_self_ptr),y

        ; Use the PRE-damp values to gate this frame's rotation.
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
        rts


;---------------------------------------------------------------------------------------
; _mvad_apply_axis_delta - apply a signed delta (ca_delta_mag/sgn) to a
; lo/hi/sgn triple in the position block addressed by cur_pos_ptr at offset
; Y. Internal helper for mveit_advance_one.
;---------------------------------------------------------------------------------------
;---------------------------------------------------------------------------------------
; _mvad_damp_counter - upstream MVEIT Part 8 damping for one INWK+29/+30
; sign-magnitude byte. Decrements bits 0..6 by 1 unless the magnitude is
; either 0 (already off, leave alone) or $7F (the no-damping marker --
; the CMP #$7F sets C, so SBC #0 leaves A unchanged). Sign in bit 7 is
; preserved through the decrement.
;
; Uses the stack to stash the input so it doesn't touch mvad_alpha_byte /
; mvad_beta_byte (the caller writes the damped result into those after
; each call; if the helper used them as scratch it would clobber the
; first damped value during the second call).
;
; Inputs:  A = the counter byte to damp
; Outputs: A = damped counter byte (sign + decremented mag)
; Clobbers: mvad_dc_tmp.
;---------------------------------------------------------------------------------------
_mvad_damp_counter:
        pha                             ; stash input
        and #$7F                        ; magnitude bits
        beq _mvad_dc_noop
        cmp #$7F                        ; sets C iff mag == $7F
        sbc #0                          ; mag - 0 - (1-C); $7F stays, else --
        sta mvad_dc_tmp                 ; new mag
        pla                             ; original input back into A
        and #$80                        ; sign
        ora mvad_dc_tmp
        rts
_mvad_dc_noop:
        pla                             ; restore input unchanged
        rts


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
mvad_dc_tmp:      .byte 0           ; _mvad_damp_counter scratch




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
