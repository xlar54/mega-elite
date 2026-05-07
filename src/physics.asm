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
        ;
        ; mveit_advance_one clobbers X (uses it for LUT lookups, calls
        ; into TIDY/MVS4/MVS5 that don't preserve X), so save the loop
        ; slot to mva_xsav before the JSR and restore before the INX --
        ; matches upstream's STX XSAV / LDX XSAV pattern around MAL1.
        ldx #0
_mva_loop:
        lda FRIN,x
        beq _mva_done
        cpx #0
        bne _mva_advance
        lda cb_death_flash
        bne _mva_skip                   ; freeze slot 0 mid-flash (X still has slot)
_mva_advance:
        stx mva_xsav
        jsr mveit_advance_one
        ldx mva_xsav
_mva_skip:
        inx
        bra _mva_loop
_mva_done:
        rts


mva_xsav:         .byte 0           ; FRIN-loop slot save across mveit_advance_one


; Per-slot TIDY schedule (upstream Elite MCNT EOR XSAV). With $0F, each
; slot is tidied every 16 frames, but the XOR with the slot index in
; mveit_advance_one staggers them: slot 0 fires at mcnt=0,16,32,...;
; slot 1 fires at mcnt=1,17,33,...; slot N at mcnt=N,N+16,N+32,... .
; Performance isn't the motivation on MEGA65, but the cadence still
; matters: tidy_ship clears the orient lo bytes, so running it every
; frame would discard the lo-byte precision MVS4/MVS5 was accumulating.
TIDY_MASK = $0F

mcnt:             .byte 0           ; free-running per-frame counter




;---------------------------------------------------------------------------------------
; tidy_ship - Elite-style TIDY: orthonormalize the ship's 18-byte orient
; block via Gram-Schmidt + cross product. Called periodically by
; mveit_advance_one (staggered by slot via mcnt EOR XSAV) to undo the
; magnitude and orthogonality drift introduced by MVS4/MVS5's small-angle
; rotation approximation.
;
; Operates on the HIGH BYTES, matching the upstream TIDY shape. After the
; new hi bytes are written we zero the lo bytes (matching upstream's TIL1
; loop): the rescaled hi byte's "implicit lo" isn't related to whatever
; MVS4/MVS5 left in the lo slot, so the (lo, new_hi) pair would represent
; an inconsistent magnitude if we kept the old lo. Subsequent MVS4/MVS5
; calls rebuild lo-byte precision over the next 16 frames until the next
; TIDY pass.
;
; Algorithm:
;   1. NORM(nosev_hi)            -- rescale nosev to unit on the $60 scale
;   2. dot = (roofv . nosev) / 96 -- full 16-bit precision for the dot,
;                                    /96 to land back on $60 scale (8-bit
;                                    signed-mag). Per-axis subtraction is
;                                    (dot * nosev_axis) / 96, also at $60
;                                    scale -- both /96 steps are critical;
;                                    using /256 instead under-counts the
;                                    correction by 38% per multiply.
;      roofv -= projection         -- per axis
;   3. NORM(roofv_hi)            -- rescale the now-perpendicular roofv
;   4. sidev = roofv x nosev     -- cross product, each element / 96 to
;                                   land back on $60 scale. (NOT
;                                   nosev x roofv -- this port uses
;                                   nose = +z forward, the opposite
;                                   handedness of upstream Elite's -z
;                                   nose convention; the operand order
;                                   needs to flip to match.)
;   5. Clear orient lo bytes     -- _tidy_clear_lo_bytes
;
; Inputs:  cur_orient_ptr -> 18-byte orient block (nosev at +0, roofv at +6,
;          sidev at +12; each vector laid out x_lo, x_hi, y_lo, y_hi, z_lo, z_hi)
; Outputs: orient block orthonormalised in place (lo bytes zeroed).
;---------------------------------------------------------------------------------------
tidy_ship:
        ; --- 1. NORM(nosev hi bytes) ---
        ldy #1                          ; vec_x_hi offset = 1, +2, +4 = y, z
        jsr _tidy_norm_axis_hi

        ; --- 2. roofv -= (roofv . nosev) * nosev (hi bytes) ---
        jsr _tidy_perp_roofv

        ; --- 3. NORM(roofv hi bytes) ---
        ldy #7
        jsr _tidy_norm_axis_hi

        ; --- 4. sidev = roofv x nosev, each / 96 ---
        ; HANDEDNESS: this port uses nose = +z forward (set_orientation_from_yaw
        ; and zinf both produce identity nosev = (0, 0, +1)). With that
        ; convention sidev should equal +x for the identity case, so the
        ; cross product is roofv x nosev:
        ;     sidev_x = ry*nz - rz*ny    (= +1 for identity)
        ;     sidev_y = rz*nx - rx*nz
        ;     sidev_z = rx*ny - ry*nx
        ; Upstream Elite uses nosev = -z (nose toward camera) and runs the
        ; cross the OTHER way (nosev x roofv); when the nose convention
        ; flipped, this routine kept producing nosev x roofv = -sidev,
        ; flipping the side basis on every TIDY pass. Caught by review.

        ; sidev_x = ry*nz - rz*ny  (B=ry@9, C=nz@5, D=rz@11, E=ny@3)
        ldy #9                          ; roofv_y_hi
        lda (cur_orient_ptr),y
        sta tidy_b
        ldy #5                          ; nosev_z_hi
        lda (cur_orient_ptr),y
        sta tidy_c
        ldy #11                         ; roofv_z_hi
        lda (cur_orient_ptr),y
        sta tidy_d
        ldy #3                          ; nosev_y_hi
        lda (cur_orient_ptr),y
        sta tidy_e
        jsr _tidy_cross_div96
        ldy #13                         ; sidev_x_hi
        sta (cur_orient_ptr),y

        ; sidev_y = rz*nx - rx*nz  (B=rz@11, C=nx@1, D=rx@7, E=nz@5)
        ldy #11
        lda (cur_orient_ptr),y
        sta tidy_b
        ldy #1
        lda (cur_orient_ptr),y
        sta tidy_c
        ldy #7
        lda (cur_orient_ptr),y
        sta tidy_d
        ldy #5
        lda (cur_orient_ptr),y
        sta tidy_e
        jsr _tidy_cross_div96
        ldy #15                         ; sidev_y_hi
        sta (cur_orient_ptr),y

        ; sidev_z = rx*ny - ry*nx  (B=rx@7, C=ny@3, D=ry@9, E=nx@1)
        ldy #7
        lda (cur_orient_ptr),y
        sta tidy_b
        ldy #3
        lda (cur_orient_ptr),y
        sta tidy_c
        ldy #9
        lda (cur_orient_ptr),y
        sta tidy_d
        ldy #1
        lda (cur_orient_ptr),y
        sta tidy_e
        jsr _tidy_cross_div96
        ldy #17                         ; sidev_z_hi
        sta (cur_orient_ptr),y

        ; --- 5. Clear orient lo bytes (matches upstream TIDY's TIL1) ---
        jmp _tidy_clear_lo_bytes        ; tail call


;---------------------------------------------------------------------------------------
; _tidy_norm_axis_hi - normalize the hi bytes of one orient vector to unit
; length on the $60 scale.
;
; Inputs:  Y = byte offset of vec_x_hi within the orient block (1, 7, or 13)
;          cur_orient_ptr -> orient block
; Effect:  Reads three signed-mag 8-bit hi bytes at offsets Y, Y+2, Y+4.
;          Computes |v| via squa + ll5. Divides each component by |v| with
;          $60 = 1.0 scale via elite_tis2. Writes back to the same offsets.
;          If |v| = 0 the vector is left untouched (degenerate case bail).
;---------------------------------------------------------------------------------------
_tidy_norm_axis_hi:
        sty tidy_y_save
        lda (cur_orient_ptr),y
        sta tidy_x_byte
        iny
        iny
        lda (cur_orient_ptr),y
        sta tidy_y_byte
        iny
        iny
        lda (cur_orient_ptr),y
        sta tidy_z_byte

        ; (em_R em_Q) = x*x  (squared magnitudes; sign doesn't matter)
        lda tidy_x_byte
        and #$7F
        jsr elite_squa                  ; (A em_P) = |x|*|x|
        sta em_R
        lda em_P
        sta em_Q

        ; Add y*y to (em_R em_Q)
        lda tidy_y_byte
        and #$7F
        jsr elite_squa
        sta tidy_t                      ; T = high byte of y^2
        clc
        lda em_P
        adc em_Q
        sta em_Q
        lda tidy_t
        adc em_R
        sta em_R

        ; Add z*z
        lda tidy_z_byte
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

        ; em_Q = sqrt((em_R em_Q)) = |v|
        jsr elite_ll5

        ; If |v| = 0, bail (vector is zero).
        lda em_Q
        beq _tna_done

        ; Divide each component by Q with 96 scale (signs preserved).
        lda tidy_x_byte
        jsr elite_tis2
        sta tidy_x_byte

        lda tidy_y_byte
        jsr elite_tis2
        sta tidy_y_byte

        lda tidy_z_byte
        jsr elite_tis2
        sta tidy_z_byte

        ; Write back at offsets Y, Y+2, Y+4
        ldy tidy_y_save
        lda tidy_x_byte
        sta (cur_orient_ptr),y
        iny
        iny
        lda tidy_y_byte
        sta (cur_orient_ptr),y
        iny
        iny
        lda tidy_z_byte
        sta (cur_orient_ptr),y
_tna_done:
        rts


;---------------------------------------------------------------------------------------
; _tidy_perp_roofv - subtract the parallel-to-nosev component out of roofv
; (Gram-Schmidt step). After this, roofv . nosev ~ 0 (orthogonal).
;
;   dot = nosev_x*roofv_x + nosev_y*roofv_y + nosev_z*roofv_z
;         (signed-mag 8-bit dot product on the hi bytes)
;   for axis in x/y/z:
;       roofv_axis -= dot * nosev_axis / 256
;       (i.e. subtract the projected component on each axis)
;
; Inputs:  cur_orient_ptr -> orient block (nosev at +0, roofv at +6)
; Outputs: roofv hi bytes mutated in place
;---------------------------------------------------------------------------------------
_tidy_perp_roofv:
        ; --- Compute dot = (nosev . roofv) at 16-bit precision, then /96 ---
        ; Each hi-byte product is signed 16-bit ($60*$60 = $2400 max). The
        ; sum across three axes stays in signed 16-bit range. Dividing by
        ; 96 puts the result back on the $60 = 1.0 scale as 8-bit signed-mag.
        ;
        ; The naive "high byte of product" approach used /256 scaling, which
        ; under-counts by 96/256 = 37.5% per multiply -- the dot ends up at
        ; 38% of its true value, and the per-axis subtraction at 38% again,
        ; so each TIDY pass removes only 14% of the parallel component.

        ; Term 1: nosev_x * roofv_x  -> (em_S em_R)
        ldy #1
        lda (cur_orient_ptr),y
        sta em_Q
        ldy #7
        lda (cur_orient_ptr),y
        jsr elite_mult1                 ; (A em_P) = signed 16-bit product
        sta em_S
        lda em_P
        sta em_R

        ; Term 2: nosev_y * roofv_y, MAD-add into (S R)
        ldy #3
        lda (cur_orient_ptr),y
        sta em_Q
        ldy #9
        lda (cur_orient_ptr),y
        jsr elite_mad                   ; (A X) = Q*A + (S R)
        sta em_S
        stx em_R

        ; Term 3: nosev_z * roofv_z, MAD-add -- result is the full 16-bit dot
        ldy #5
        lda (cur_orient_ptr),y
        sta em_Q
        ldy #11
        lda (cur_orient_ptr),y
        jsr elite_mad                   ; (A X) = signed 16-bit dot

        ; Divide by 96 -> 8-bit signed-mag dot on $60 scale.
        jsr _tidy_div16_by_96
        sta tidy_dot                    ; combined sign+mag byte

        ; --- For each axis: roofv_axis -= (dot * nosev_axis) / 96 ---
        ldy #1                          ; nosev_x_hi
        ldx #7                          ; roofv_x_hi
        jsr _tidy_perp_one_axis
        ldy #3
        ldx #9
        jsr _tidy_perp_one_axis
        ldy #5
        ldx #11
        jsr _tidy_perp_one_axis
        rts


;---------------------------------------------------------------------------------------
; _tidy_perp_one_axis - subtract (tidy_dot * nosev_axis) / 96 from
; roofv_axis (Gram-Schmidt projection step at proper $60-scale precision).
;
; Inputs:  Y = nosev axis hi-byte offset (1/3/5)
;          X = roofv axis hi-byte offset (7/9/11)
;          tidy_dot = 8-bit signed-mag dot product on $60 scale
;          cur_orient_ptr -> orient block
; Outputs: (cur_orient_ptr),x mutated in place
;---------------------------------------------------------------------------------------
_tidy_perp_one_axis:
        stx tidy_x_save                 ; save roofv axis offset
        ; (A em_P) = tidy_dot * nosev_axis (signed 16-bit)
        lda (cur_orient_ptr),y          ; nosev_axis hi byte
        sta em_Q
        lda tidy_dot
        jsr elite_mult1                 ; (A em_P) = signed product

        ; Stage (A em_P) for the divider: hi+sign in A, lo in X.
        ldx em_P
        jsr _tidy_div16_by_96           ; A = subtrahend (signed-mag 8-bit)

        ; sa_b = -subtrahend (so we add the negation = subtraction)
        sta sa_b_mag
        and #$80
        eor #$80                        ; flip sign
        sta sa_b_sgn
        lda sa_b_mag
        and #$7F
        sta sa_b_mag

        ; sa_a = roofv_axis hi byte
        ldx tidy_x_save
        txa
        tay
        lda (cur_orient_ptr),y
        sta sa_a_mag
        and #$80
        sta sa_a_sgn
        lda sa_a_mag
        and #$7F
        sta sa_a_mag

        jsr signed_add                  ; A = mag, X = sign byte
        sta tidy_t
        txa
        and #$80
        ora tidy_t
        ldy tidy_x_save
        sta (cur_orient_ptr),y
        rts


;---------------------------------------------------------------------------------------
; _tidy_div16_by_96 - divide a signed-mag 16-bit value by 96, return 8-bit
; signed-mag (clamped to magnitude $7F if the quotient would overflow).
;
; Inputs:  A = sign + |hi|  (sign in bit 7, magnitude bits 0..6)
;          X = lo byte (magnitude)
; Output:  A = 8-bit signed-mag quotient
;---------------------------------------------------------------------------------------
_tidy_div16_by_96:
        sta tidy_t                      ; stash sign + |hi|
        txa
        sta MULTINA                     ; numerator lo
        lda tidy_t
        and #$7F
        sta MULTINA+1                   ; numerator hi (|hi| only)
        lda #0
        sta MULTINA+2
        sta MULTINA+3
        lda #96
        sta MULTINB
        lda #0
        sta MULTINB+1
        sta MULTINB+2
        sta MULTINB+3
_td96_wait:
        bit DIVBUSY
        bmi _td96_wait

        lda DIVOUT+5
        bne _td96_clamp                 ; quotient overflows 8 bits
        lda DIVOUT+4
        cmp #$80
        bcs _td96_clamp                 ; would set sign bit unintentionally
        sta tidy_t1
        lda tidy_t
        and #$80
        ora tidy_t1
        rts
_td96_clamp:
        lda tidy_t
        and #$80
        ora #$7F
        rts


;---------------------------------------------------------------------------------------
; _tidy_cross_div96 - compute (B*C - D*E) / 96, signed-mag 8-bit result.
; Used to build sidev components from the cross product nosev x roofv.
;
; Inputs:  tidy_b, tidy_c, tidy_d, tidy_e (signed-mag 8-bit each)
; Output:  A = (B*C - D*E) / 96, signed-mag 8-bit
;---------------------------------------------------------------------------------------
_tidy_cross_div96:
        ; (em_S em_R) = B * C
        lda tidy_b
        sta em_Q
        lda tidy_c
        jsr elite_mult1                 ; (A em_P) = signed B*C
        sta em_S
        lda em_P
        sta em_R

        ; (A X) = -D * E + (S R) = B*C - D*E
        lda tidy_d
        sta em_Q
        lda tidy_e
        eor #$80                        ; -E
        jsr elite_mad                   ; (A X) = -D*E + (S R) = B*C - D*E
        jmp _tidy_div16_by_96           ; tail call: divide by 96 -> A = result


;---------------------------------------------------------------------------------------
; _tidy_clear_lo_bytes - zero the orient block's nine lo bytes after TIDY,
; matching upstream TIDY's TIL1 step. The lo bytes carry MVS4/MVS5's
; accumulated rotation precision relative to the OLD hi bytes; after NORM
; rescales hi, the (lo, new_hi) pair would represent a value off by the
; rescale factor's truncation. Zeroing lo means the orient is exactly on
; the $60 = 1.0 scale just after TIDY; subsequent MVS4/MVS5 rebuild lo-
; byte precision over the next 16 frames.
;
; Lo bytes are at offsets 0, 2, 4 (nosev), 6, 8, 10 (roofv), 12, 14, 16
; (sidev) within the 18-byte orient block.
;---------------------------------------------------------------------------------------
_tidy_clear_lo_bytes:
        lda #0
        ldy #16
_tcl_loop:
        sta (cur_orient_ptr),y
        dey
        dey
        bpl _tcl_loop
        rts


tidy_x_byte:    .byte 0
tidy_y_byte:    .byte 0
tidy_z_byte:    .byte 0
tidy_t:         .byte 0
tidy_t1:        .byte 0
tidy_y_save:    .byte 0
tidy_x_save:    .byte 0
tidy_dot:       .byte 0           ; combined sign-mag dot byte
tidy_b:         .byte 0
tidy_c:         .byte 0
tidy_d:         .byte 0
tidy_e:         .byte 0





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
        ; In-game TIDY bypassed for the same reason as title (commit 42354b4):
        ; tidy_ship's NORM step uses hi-byte-only magnitudes -- ignoring the
        ; lo byte's contribution. With the renderer now folding lo bytes
        ; (commit 4af1590), NORM's rescaled hi byte produces a visibly
        ; different rendered orient than the pre-TIDY (lo+hi) value, so TIDY
        ; snaps the ship every 16 frames. MVS5's (1-1/512) per-step damping
        ; alone keeps magnitudes bounded over typical ship lifetimes (tens
        ; of seconds, before respawn resets the orient via
        ; set_orientation_from_yaw); long-term the orient slowly shrinks,
        ; making the ship appear progressively smaller, but that's a much
        ; better artifact than the snap.
        ;
        ; Proper fix (deferred): rewrite tidy_ship to use 16-bit values for
        ; the magnitude computation (squa each 15-bit component, sum 32-bit,
        ; sqrt to 16-bit |v|, scale each component by $6000/|v|). Preserves
        ; lo-byte precision through the normalisation.
        ;lda mcnt
        ;eor mvad_slot
        ;and #TIDY_MASK
        ;bne _mvad_skip_tidy
        ;jsr tidy_ship
;_mvad_skip_tidy:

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
