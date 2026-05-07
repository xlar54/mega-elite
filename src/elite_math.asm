;=======================================================================================
; elite_math.asm - native MEGA65 implementations of Elite's core math primitives.
;
; The C64 originals are pure 6502 shift-and-add / shift-and-subtract loops
; (MULT3, MULTU, DVID4 in elite-source.asm). On the MEGA65 we have the 32x32
; hardware multiplier / divider at $D770-$D77F, so these are re-implemented
; using the hardware. Calling-convention-compatible with the originals --
; same input / output zero-page slots, same sign-magnitude conventions --
; so any cherry-picked Elite code that calls them works unmodified.
;
;   $D770-$D773  MULTINA (32-bit operand A, low->high)
;   $D774-$D777  MULTINB (32-bit operand B)
;   $D778-$D77F  MULTOUT (64-bit product)
;   $D768-$D76B  DIVOUT  fractional part (remainder * 2^32 / divisor)
;   $D76C-$D76F  DIVOUT  whole part      (integer quotient)
;   $D70F bit 7  DIVBUSY (divider not yet settled while set)
;
; Multiplier is combinatorial -- result is valid the same instruction it's read.
; Divider takes a few cycles; we poll DIVBUSY before reading the quotient.
;=======================================================================================

;---------------------------------------------------------------------------------------
; Cherry-picked ZP slots, matching the original Elite layout where it matters
; for callers that read these directly. P, Q and R are real Elite labels;
; em_K(0..3) is our 32-bit accumulator that maps to Elite's K(3 2 1 0).
;---------------------------------------------------------------------------------------
em_P            = $90           ; em_P+1 also used; together they're a 16-bit slot
em_Q            = $92           ; multiplicand / divisor
em_R            = $93           ; sign-bearing high byte of (A P+1 P) on entry to MULT3
em_T            = $94           ; scratch (sign holder for arctan, etc.)
em_S            = $95           ; scratch dividend low byte for elite_ll5 sqrt
em_T1           = $96           ; scratch -- elite_add saves the original A here
em_U            = $97           ; scratch -- elite_add stores |S| / intermediate negation
em_K            = $A0           ; em_K, em_K+1, em_K+2, em_K+3 -- 32-bit signed result
em_x            = $A4           ; MAS3 inputs (x_hi, y_hi, z_hi)
em_y            = $A5
em_z            = $A6

;=======================================================================================
; elite_multu - (A em_P) = em_P * em_Q  (unsigned 8x8 -> 16-bit)
;
; Inputs : em_P, em_Q   (zero page)
; Outputs: A = high byte of product, em_P = low byte of product
; Source : C64 Elite MULTU/MU11 (shift-and-add unrolled). Re-implemented here
;          in 18 instructions via the MEGA65 HW multiplier.
;=======================================================================================
elite_multu:
        lda em_P
        sta MULTINA
        lda #0
        sta MULTINA+1
        sta MULTINA+2
        sta MULTINA+3

        lda em_Q
        sta MULTINB
        lda #0
        sta MULTINB+1
        sta MULTINB+2
        sta MULTINB+3

        lda MULTOUT
        sta em_P                        ; low byte
        lda MULTOUT+1                   ; high byte returned in A
        rts

;=======================================================================================
; elite_mult3 - K(3 2 1 0) = (A P+1 P) * Q
;               24-bit signed * 8-bit signed -> 32-bit signed (sign-magnitude).
;
; Sign-magnitude convention: bit 7 of the high byte is the sign, bits 0-6 of
; the high byte plus the lower bytes are the unsigned magnitude.
;
; Inputs : A           = high byte of (A P+1 P) (sign-magnitude)
;          em_P+1, em_P = mid + low bytes of (A P+1 P) magnitude
;          em_Q        = signed 8-bit multiplier (sign-magnitude)
; Outputs: em_K(3 2 1 0) = signed 32-bit product
;          em_R          = original A (matches the C64 original's side effect)
;          C flag cleared
;
; The C64 original sign-handles each operand, then runs an unrolled shift-add
; loop. We do the same sign handling but use the HW multiplier on the magnitudes.
;=======================================================================================
elite_mult3:
        sta em_R                        ; preserve original A in R (compat)

        ; Build MULTINA = | (A P+1 P) | as a 32-bit unsigned magnitude.
        lda em_P
        sta MULTINA
        lda em_P+1
        sta MULTINA+1
        lda em_R
        and #$7F                        ; |high byte|
        sta MULTINA+2
        lda #0
        sta MULTINA+3

        ; Build MULTINB = |Q|.
        lda em_Q
        and #$7F
        sta MULTINB
        lda #0
        sta MULTINB+1
        sta MULTINB+2
        sta MULTINB+3

        ; 24x8 -> at most 31 bits, so K+3 bit 7 is free for the sign.
        lda MULTOUT
        sta em_K
        lda MULTOUT+1
        sta em_K+1
        lda MULTOUT+2
        sta em_K+2
        lda MULTOUT+3
        sta em_K+3

        ; Compose the result sign = sign(A) XOR sign(Q), OR'd into K+3 bit 7.
        lda em_R
        eor em_Q
        and #$80
        ora em_K+3
        sta em_K+3

        clc
        rts

;=======================================================================================
; elite_dvid4 - (em_P em_R_remainder) = 256 * A / em_Q
;               8-bit dividend / 8-bit divisor -> 8-bit quotient + 8-bit
;               remainder-as-fraction-of-divisor (Elite convention: 255 = 1.0).
;
; Inputs : A    = dividend
;          em_Q = divisor
; Outputs: em_P = integer quotient (= (A * 256) / em_Q)
;          A     = remainder expressed as a fraction of em_Q where $FF = 1.0
;          C flag cleared
;
; HW divider quirk: it computes (numerator / denominator) as a 64-bit fixed-point
; result -- bytes 0-3 are (remainder * 2^32 / divisor), bytes 4-7 are the whole
; quotient. We feed numerator = A * 256 (zero in low byte, A in high), divisor
; = em_Q. The integer quotient appears at $D76C and the fraction we want for
; Elite's R appears at $D76B (= remainder * 256 / divisor, top byte of frac).
;=======================================================================================
elite_dvid4:
        ; MULTINA = A << 8 -- numerator
        ldx #0
        stx MULTINA
        sta MULTINA+1
        stx MULTINA+2
        stx MULTINA+3

        ; MULTINB = em_Q -- denominator
        lda em_Q
        sta MULTINB
        lda #0
        sta MULTINB+1
        sta MULTINB+2
        sta MULTINB+3

        ; Divider takes a few cycles to settle; poll DIVBUSY.
_dv4_wait:
        bit DIVBUSY
        bmi _dv4_wait

        ; The HW divider returns the integer quotient little-endian at DIVOUT+4..
        ; For our 8/8 -> 16-bit case ($A * 256 / Q fits in 16 bits), the
        ; meaningful bytes are DIVOUT+5 (high) and DIVOUT+4 (low) of the
        ; integer part. Elite's (P R) = 256*A/Q convention puts the high
        ; byte in P and the low byte in R.
        lda DIVOUT+5                    ; high byte of 16-bit quotient = P
        sta em_P
        lda DIVOUT+4                    ; low byte of 16-bit quotient = R
        clc
        rts

;=======================================================================================
; elite_fmltu - A = A * em_Q / 256  (high byte of unsigned 8x8 product).
;
; Inputs : A, em_Q
; Outputs: A = high byte of (A * em_Q); C clear if A was 0 on entry
; Source : C64 Elite FMLTU. The original walks logarithm tables; on MEGA65
;          the HW multiplier produces the same answer in fewer cycles.
;=======================================================================================
elite_fmltu:
        sta MULTINA
        lda #0
        sta MULTINA+1
        sta MULTINA+2
        sta MULTINA+3

        lda em_Q
        sta MULTINB
        lda #0
        sta MULTINB+1
        sta MULTINB+2
        sta MULTINB+3

        lda MULTOUT+1                   ; high byte of 16-bit product
        rts

;=======================================================================================
; elite_fmltu2 - A = em_K * sin(A)
;
; Inputs : A    = angle index 0..31 (only low 5 bits used)
;          em_K = radius
; Outputs: A    = em_K * sin(A) (8-bit truncation of the product / 256)
; Source : C64 Elite FMLTU2 -- masks A, looks up SNE[A], falls into FMLTU.
;          Caller must have provided sne_table at link time (defined in main.asm
;          as a slice of LODATA.bin).
;=======================================================================================
elite_fmltu2:
        and #$1F                        ; A in 0..31
        tax
        lda sne_table,x
        sta em_Q
        lda em_K
        jmp elite_fmltu                 ; tail call: A = K * Q / 256 = K * sin(A)

;=======================================================================================
; elite_squa - (A em_P) = A * A  (signed; bit 7 of A cleared first)
;
; Inputs : A
; Outputs: A = high byte, em_P = low byte. C cleared.
; Source : C64 Elite SQUA + SQUA2 + MU11. Implementation collapsed to a few
;          HW-multiplier writes.
;=======================================================================================
elite_squa:
        and #$7F                        ; clear sign bit (the original masks)
elite_squa2:
        sta MULTINA                     ; |A| -> A
        sta MULTINB                     ; |A| -> B
        lda #0
        sta MULTINA+1
        sta MULTINA+2
        sta MULTINA+3
        sta MULTINB+1
        sta MULTINB+2
        sta MULTINB+3
        lda MULTOUT
        sta em_P
        lda MULTOUT+1                   ; high byte of A * A
        clc
        rts

;=======================================================================================
; elite_mas3 - A = (em_x^2 + em_y^2 + em_z^2) >> 8, saturated to $FF on overflow.
;
; The C64 original reads ship-data bytes from K%+1,Y / K%+4,Y / K%+7,Y. We
; abstract over the storage by taking three 8-bit (sign-magnitude) inputs in
; em_x / em_y / em_z, since cherry-picked code may not have a K% workspace.
;
; Used as a quick rough-distance metric when triangulating between ships.
;
; Inputs : em_x, em_y, em_z (sign-magnitude bytes -- bit 7 ignored)
; Outputs: A = high byte of |x|^2 + |y|^2 + |z|^2, or $FF on byte overflow
;=======================================================================================
elite_mas3:
        ; |x|^2 -> em_R (high byte only)
        lda em_x
        and #$7F
        sta MULTINA
        sta MULTINB
        lda #0
        sta MULTINA+1
        sta MULTINA+2
        sta MULTINA+3
        sta MULTINB+1
        sta MULTINB+2
        sta MULTINB+3
        lda MULTOUT+1
        sta em_R

        ; running total += |y|^2 high byte
        lda em_y
        and #$7F
        sta MULTINA
        sta MULTINB
        lda MULTOUT+1
        clc
        adc em_R
        bcs _mas3_overflow
        sta em_R

        ; running total += |z|^2 high byte
        lda em_z
        and #$7F
        sta MULTINA
        sta MULTINB
        lda MULTOUT+1
        clc
        adc em_R
        bcs _mas3_overflow
        rts

_mas3_overflow:
        lda #$FF
        rts

;=======================================================================================
; elite_arctan - A = arctan(em_P / em_Q), result in 0..128 (= 0..pi radians).
;
; Sign of result follows the sign of P*Q (negative if P and Q have opposite
; sign bits). Quadrant follows the relative magnitudes of P and Q.
;
; We use elite_dvid4 to scale and the ACT table (sliced from LODATA.bin) for
; the small-angle lookup, then apply the quadrant fixups from the C64
; original (AR1 / AR3 / AR4).
;
; Inputs : em_P (sign-magnitude), em_Q (sign-magnitude)
; Outputs: A = angle in 0..128
;=======================================================================================
elite_arctan:
        lda em_P
        eor em_Q                        ; sign of result = sign of P*Q
        sta em_T                        ; stash it (T = sign-bit of result in bit 7)

        lda em_Q
        beq _arctan_right_angle         ; Q = 0 -> arctan = 90 deg = $40

        ; Set Q = |Q| * 2 (clear sign by shifting up; we only use this scaled
        ; value below, so we don't need to undo the shift).
        asl
        sta em_Q

        lda em_P                        ; A = |P| * 2 (clear sign similarly)
        asl

        cmp em_Q
        bcs _arctan_swap                ; |P| >= |Q| -> swap so we stay in first octant

        jsr _arctan_lookup              ; A = arctan(|P|/|Q|) in 0..31
        sec
        jmp _arctan_apply_sign

_arctan_swap:
        ; |P|>=|Q|, so the angle is in the second octant: arctan(|P|/|Q|)
        ; = 64 - arctan(|Q|/|P|). Compute the lookup with arguments swapped
        ; (we need to feed dvid4 with A < em_Q to keep within 8.8).
        ldx em_Q                        ; save current scaled Q
        sta em_Q                        ; em_Q = old |P|*2 (becomes new denominator)
        txa                             ; A = old |Q|*2 (becomes new numerator)
        jsr _arctan_lookup              ; A = arctan(|Q|/|P|)
        sta em_R
        lda #64
        sec
        sbc em_R                        ; A = 64 - arctan(|Q|/|P|)

_arctan_apply_sign:
        ldx em_T
        bmi _arctan_negate              ; if sign(P*Q) negative, return -A
        rts

_arctan_negate:
        ; A = 128 - A, returning the supplementary angle (PI - small angle).
        sta em_R
        sec
        lda #128
        sbc em_R
        rts

_arctan_right_angle:
        lda #63                         ; matches C64 original AR2 (right angle = 63)
        rts

;---------------------------------------------------------------------------------------
; _arctan_lookup - A = arctan(A / em_Q), with both inputs as |x|*2.
; Mirrors C64 Elite ARS1: divide, take top 5 bits of the fractional part as
; a 0..31 index into ACT, return ACT[index].
;---------------------------------------------------------------------------------------
_arctan_lookup:
        ; (em_P, R-as-A) = 256 * A / em_Q via elite_dvid4.
        ; We discard em_P (always 0 here since A < em_Q on entry) and use the
        ; fractional R as the index source.
        jsr elite_dvid4                 ; A = R = (A * 256) mod em_Q -- low byte of (A*256)/Q
        lsr
        lsr
        lsr                             ; A = R/8 -> 0..31 ACT index
        tax
        lda act_table,x
        rts


;=======================================================================================
; elite_ll5 - em_Q = sqrt((em_R em_Q))  (16-bit unsigned input -> 8-bit unsigned output)
;
; Standard shift-and-subtract integer square root, ported from Elite LL5
; (elite-source.asm:37134). Used by tidy_ship to compute |v| for orientation
; vector normalization. Loop-invariant: at each iteration we have
;   (em_R em_Q) = (X em_Q^2) + Y where X is the remainder, em_Q is the
; result-so-far (1 bit per iteration), and Y is the dividend-so-far.
;
; Inputs : (em_R em_Q) = 16-bit value to sqrt.
; Outputs: em_Q = floor(sqrt(input))  (0..255)
; Clobbers: A, X, Y, em_S, em_T
;=======================================================================================
elite_ll5:
        ldy em_R
        lda em_Q
        sta em_S                        ; (Y em_S) = (em_R em_Q) -- working dividend

        ldx #0                          ; X = remainder
        stx em_Q                        ; em_Q = result accumulator

        lda #8                          ; 8 iterations for 8-bit output
        sta em_T

_ll5_loop:
        cpx em_Q                        ; if X < em_Q, skip the trial subtraction
        bcc _ll5_shift
        bne _ll5_subtract               ; if X > em_Q, take the subtraction
        cpy #64                         ; X == em_Q: only subtract if Y >= 64
        bcc _ll5_shift

_ll5_subtract:
        tya
        sbc #64                         ; Y -= 64 (C still set from comparisons above)
        tay
        txa
        sbc em_Q                        ; X -= em_Q
        tax

_ll5_shift:
        rol em_Q                        ; shift result left, catching the carry as the new bit

        asl em_S                        ; shift dividend (Y em_S) left, twice
        tya
        rol
        tay
        txa                             ; shift remainder X left
        rol
        tax

        asl em_S
        tya
        rol
        tay
        txa
        rol
        tax

        dec em_T
        bne _ll5_loop
        rts


;=======================================================================================
; elite_add - Add two 16-bit sign-magnitude numbers.
;
;   (A X) = (A em_P) + (em_S em_R)
;
; Sign-magnitude format: bit 7 of the high byte is the sign, bits 0..6 of
; the high byte plus the low byte form a 15-bit magnitude. Direct port of
; upstream Elite's ADD subroutine -- the canonical primitive used by MVS5
; (orient pair rotation), MAD, TAS3, and any other place that combines
; signed 16-bit values.
;
; Inputs:  A     = first operand high byte (sign in bit 7, mag bits 0..6)
;          em_P  = first operand low  byte (mag bits 0..7)
;          em_S  = second operand high byte
;          em_R  = second operand low  byte
;
; Outputs: A     = result high byte (sign + mag)
;          X     = result low  byte
;
; Clobbers: em_T (sign of first arg), em_T1 (saved first arg high byte),
;           em_U (working scratch when signs differ).
;=======================================================================================
elite_add:
        sta em_T1                       ; stash A
        and #$80
        sta em_T                        ; T = sign of first arg

        eor em_S
        bmi _add_diff_signs             ; signs differ -> subtract magnitudes

        ; Same signs: add magnitudes, keep sign.
        lda em_R
        clc
        adc em_P
        tax                             ; X = lo result
        lda em_S
        adc em_T1                       ; A = hi + S + carry
        ora em_T                        ; restore sign (matches both args)
        rts

_add_diff_signs:
        lda em_S
        and #$7F
        sta em_U                        ; U = |S|

        lda em_P
        sec
        sbc em_R
        tax                             ; X = P - R   (low bytes)

        lda em_T1
        and #$7F
        sbc em_U                        ; A = |first| - |second|

        bcs _add_keep_sign              ; |first| >= |second| -> sign matches first

        ; Underflow: |first| < |second|. Negate (A X) and flip the sign so
        ; the result carries the larger argument's sign (i.e. opposite of
        ; em_T -- which is the sign of em_S).
        sta em_U
        txa
        eor #$FF
        adc #1                          ; C clear from BCC above; +1 = two's complement
        tax
        lda #0
        sbc em_U
        ora #$80                        ; bit 7 set -> EOR below flips it back to !T

_add_keep_sign:
        eor em_T                        ; restore (or invert, in the underflow path)
        rts


;=======================================================================================
; elite_mult1 - signed 8-bit * 8-bit multiply.
;
;   (A em_P) = em_Q * A
;
; Sign-magnitude format on input and output: bit 7 of A is the sign of the
; first operand, bits 0..6 are the magnitude. em_Q has the same shape. The
; 16-bit result has its sign in bit 7 of the output A and the lower 15 bits
; of magnitude split as (A bits 0..6) * 256 + em_P.
;
; Direct port of upstream Elite's MULT1 / MUT1 / MULT3 wrapper used by MAD
; and the orient rotation primitives. We use the MEGA65 32x32 hardware
; multiplier on the magnitudes after extracting the result sign separately,
; so this is faster than the upstream shift-and-add loop.
;
; Inputs:  A    = first signed-mag byte
;          em_Q = second signed-mag byte
; Outputs: A    = high byte of product (sign + bits 0..6 of magnitude)
;          em_P = low byte of product
; Preserves: em_R, em_S (so MAD can reuse them in the trailing ADD step)
; Clobbers:  em_T, em_T1
;=======================================================================================
elite_mult1:
        sta em_T1                       ; stash the original A
        eor em_Q
        and #$80
        sta em_T                        ; T = sign(A) XOR sign(Q) = sign(result)

        lda em_T1
        and #$7F                        ; |A|
        sta MULTINA
        lda #0
        sta MULTINA+1
        sta MULTINA+2
        sta MULTINA+3

        lda em_Q
        and #$7F                        ; |Q|
        sta MULTINB
        lda #0
        sta MULTINB+1
        sta MULTINB+2
        sta MULTINB+3

        lda MULTOUT                     ; lo byte of |A| * |Q|
        sta em_P
        lda MULTOUT+1                   ; hi byte (max $7F * $7F = $3FFF, hi <= $3F)
        ora em_T                        ; restore sign in bit 7
        rts


;=======================================================================================
; elite_mad - multiply-and-add: (A X) = em_Q * A + (em_S em_R)
;
; Direct port of upstream MAD: signed 8x8 multiply followed by signed 16-bit
; add. The orient rotation primitives MVS4 and MVS5 stage their (S R)
; addend, then issue MAD to combine the multiply and add in one call.
;
; Inputs:  A    = first signed-mag byte (typically -vec_*_hi or vec_*_hi)
;          em_Q = signed rotation rate (alpha or beta)
;          em_S = high byte of (S R) addend
;          em_R = low byte of (S R) addend
; Outputs: (A X) = signed-mag 16-bit result; A = hi byte (sign + mag),
;          X = lo byte
; Clobbers: em_P, em_T, em_T1, em_U
;=======================================================================================
elite_mad:
        jsr elite_mult1                 ; (A em_P) = em_Q * A
        jmp elite_add                   ; (A X) = (A em_P) + (em_S em_R) -- tail call


;=======================================================================================
; elite_tis2 - signed division with the result on the upstream Elite $60 scale.
;
;   A = A / em_Q   (rounded toward zero, with 96 representing 1.0)
;
; Direct port of upstream TIS2. Used by NORM and TIDY to rescale orient
; component magnitudes to unit length once the divisor (= |v|, the vector's
; length) has been computed by elite_ll5.
;
; Inputs:  A     = signed-mag dividend (bit 7 sign, bits 0..6 magnitude)
;          em_Q  = positive divisor (must be > 0; caller guarantees)
; Outputs: A     = signed-mag quotient on the $60 = 1.0 scale (clamped to
;                  +/- 96 if |A| >= Q)
; Clobbers: em_T (sign byte), em_T1/em_U (staged numerator / quotient)
;=======================================================================================
elite_tis2:
        sta em_T                        ; stash original A (with sign)
        and #$7F                        ; |A|

        cmp em_Q                        ; |A| >= Q?
        bcs _tis2_clamp

        ; quotient = (|A| * 96) / Q, computed via HW multiplier + divider.
        sta MULTINA                     ; |A|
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

        ; (16-bit |A|*96) / Q. Stage MULTOUT before writing MULTINA:
        ; MEGA65's multiplier result changes as soon as any MULTINA byte is
        ; written, so copying MULTOUT directly into MULTINA byte-by-byte would
        ; corrupt the high byte.
        lda MULTOUT
        sta em_T1
        lda MULTOUT+1
        sta em_U

        lda em_T1
        sta MULTINA
        lda em_U
        sta MULTINA+1
        lda #0
        sta MULTINA+2
        sta MULTINA+3
        lda em_Q
        sta MULTINB
        lda #0
        sta MULTINB+1
        sta MULTINB+2
        sta MULTINB+3

_tis2_wait:
        bit DIVBUSY
        bmi _tis2_wait

        lda DIVOUT+4                    ; integer quotient lo (result <= 96 so fits)
        sta em_T1
        lda em_T
        and #$80
        ora em_T1
        rts

_tis2_clamp:
        ; |A| >= Q means A/Q >= 1. Saturate at +/- 96.
        lda em_T
        and #$80
        ora #96
        rts
