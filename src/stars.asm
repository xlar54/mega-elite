;=======================================================================================
; stars.asm - Elite-faithful screen-space star field for the cockpit viewport.
;
; Direct port of the BBC/C64 Elite STARS1 algorithm (front view), with the
; commentary cribbed from Mark Moxon's annotated source. The eight steps are:
;
;   1. Q = 64 * speed / z_hi              -- expansion factor (closer = bigger)
;   2. z = z - speed * 64                  -- approach (or recede if reverse)
;   3. y = y + |y_hi| * Q                  -- perspective: y grows in magnitude
;   4. x = x + |x_hi| * Q                  --              x grows in magnitude
;   5. y = y + alpha * x / 256             -- roll shear (around screen centre)
;   6. x = x - alpha * y / 256
;   7. (x = x + 2 * (beta*y/256)^2          -- parabolic pitch correction; we
;                                              skip this for now)
;   8. y = y - beta * 256                  -- linear pitch shift on y_hi
;
; Then bounds check: |x_hi| or |y_hi| >= 120 OR z_hi < 16 -> respawn far.
;
; Stars stored as 16-bit signed (x_hi, x_lo), (y_hi, y_lo) in 2's complement,
; plus 16-bit unsigned z. The low bytes give sub-pixel precision so small alpha
; produces visible motion -- with 8-bit storage the multiply rounds to zero.
;=======================================================================================

NUM_STARS       = 64
STAR_CX         = 160
STAR_CY         = 70
STAR_VIEW_TOP   = 16
STAR_VIEW_BOT   = 136
STAR_LIMIT      = 120                   ; |x_hi| or |y_hi| past this -> respawn
STAR_Z_KILL     = 16                    ; z_hi below this -> respawn far
STAR_Z_RESPAWN  = 144                   ; respawn z_hi at least this deep
; Forward star scroll multiplier: dz = player_speed * STAR_SPEED_SCALE per
; frame (and the same scale appears in the perspective Q = scale*speed/sz_hi).
; Lower values slow down the streaming star field at high throttle.
STAR_SPEED_SCALE = 64
; ASR shift count for cb_pitch_rate -> per-frame star parallax shift. Higher
; means stars shift less per pitch unit. With 16-bit cb_pitch_rate at MAX
; 6560, ldy #8 gives ~25 px/frame at top pitch.
STAR_PITCH_SHIFT = 8


;---------------------------------------------------------------------------------------
; init_stars - randomise all 64 stars. Deterministic from seed $A5.
;---------------------------------------------------------------------------------------
init_stars:
        lda #$A5
        sta st_seed
        ldx #0
_is_loop:
        stx st_idx
        jsr stars_respawn               ; populate this slot

        ldx st_idx
        inx
        cpx #NUM_STARS
        beq _is_done
        jmp _is_loop
_is_done:
        rts


;---------------------------------------------------------------------------------------
; stars_advance - 8-bit Galois LFSR (poly $11D), period 255.
;---------------------------------------------------------------------------------------
stars_advance:
        lda st_seed
        asl
        bcc _sa_no_eor
        eor #$1D
_sa_no_eor:
        sta st_seed
        rts


;---------------------------------------------------------------------------------------
; stars_respawn - reposition star X with random sx, sy, far sz, random colour.
; Caller must have st_idx set; X is reloaded internally.
;---------------------------------------------------------------------------------------
stars_respawn:
        ; sx_hi = random (limited to a starting range away from centre)
        jsr stars_advance
        ldx st_idx
        sta stars_sx_hi,x
        jsr stars_advance
        ldx st_idx
        sta stars_sx_lo,x

        jsr stars_advance
        ldx st_idx
        sta stars_sy_hi,x
        jsr stars_advance
        ldx st_idx
        sta stars_sy_lo,x

        ; sz_hi = random | $90 (>= 144)
        jsr stars_advance
        ora #STAR_Z_RESPAWN
        ldx st_idx
        sta stars_z_hi,x
        jsr stars_advance
        ldx st_idx
        sta stars_z_lo,x

        ; colour: ~75% white, ~25% mid-grey
        jsr stars_advance
        and #$03
        cmp #1
        bcc _sr_grey
        lda #$01
        bne _sr_set
_sr_grey:
        lda #$0c
_sr_set:
        ldx st_idx
        sta stars_col,x
        rts


;---------------------------------------------------------------------------------------
; update_and_plot_stars - per-frame star pipeline (Elite STARS1).
;---------------------------------------------------------------------------------------
update_and_plot_stars:
        ldx #0
_us_loop:
        stx st_idx

        ; ============== Step 1: Q = 64 * speed / sz_hi ==============
        ; Skip everything if speed = 0 (no expansion, no z advance, but still
        ; do roll/pitch and plot).
        lda player_speed
        beq _us_q_zero
        bmi _us_q_neg                   ; reverse: skip expansion, do |speed| z-advance

        ; Q = (speed * STAR_SPEED_SCALE) / sz_hi
        sta MULTINA
        lda #STAR_SPEED_SCALE
        sta MULTINB
        lda #0
        sta MULTINA+1
        sta MULTINA+2
        sta MULTINA+3
        sta MULTINB+1
        sta MULTINB+2
        sta MULTINB+3

        ; The multiplier is combinatorial -- writes to MULTINA re-trigger the
        ; product on every byte. So we MUST capture MULTOUT (= speed*64) into
        ; scratch BEFORE touching MULTINA, otherwise sta MULTINA <- MULTOUT[0]
        ; changes MULTINA and the next read of MULTOUT[1] sees the new product
        ; (speed*64*64), polluting the divisor.
        lda MULTOUT
        sta us_num_lo
        lda MULTOUT+1
        sta us_num_hi

        lda us_num_lo
        sta MULTINA
        lda us_num_hi
        sta MULTINA+1
        lda #0
        sta MULTINA+2
        sta MULTINA+3

        ldx st_idx
        lda stars_z_hi,x
        bne _us_q_zok                   ; sz_hi > 0, divide
        ; sz_hi == 0: avoid /0 by treating Q as max
        lda #STAR_SPEED_SCALE
        sta us_q
        jmp _us_q_done
_us_q_zok:
        sta MULTINB
        lda #0
        sta MULTINB+1
        sta MULTINB+2
        sta MULTINB+3
_us_q_wait:
        bit DIVBUSY
        bmi _us_q_wait
        lda DIVOUT+4                    ; Q = 64*speed/sz_hi exactly per Elite.
        sta us_q                        ; No OR #1 floor: at low speed, far stars
                                        ; have Q=0 and stay static -- only close
                                        ; ones drift, giving a soft ramp.
        jmp _us_q_done

_us_q_zero:
        lda #0
        sta us_q
        jmp _us_q_done
_us_q_neg:
        lda #0                          ; reverse: no expansion (we still let z increase)
        sta us_q
_us_q_done:

        ; ============== Step 2: sz = sz - speed * 64 ==============
        ; (For reverse speed, this adds. For zero speed, no change.)
        ldx st_idx
        lda player_speed
        beq _us_z_done
        bmi _us_z_speed_neg

        ; positive: dz = speed * STAR_SPEED_SCALE; sz -= dz
        sta MULTINA
        lda #STAR_SPEED_SCALE
        sta MULTINB
        lda #0
        sta MULTINA+1
        sta MULTINA+2
        sta MULTINA+3
        sta MULTINB+1
        sta MULTINB+2
        sta MULTINB+3
        ; MULTOUT = speed*64
        sec
        lda stars_z_lo,x
        sbc MULTOUT
        sta stars_z_lo,x
        lda stars_z_hi,x
        sbc MULTOUT+1
        sta stars_z_hi,x
        jmp _us_z_done

_us_z_speed_neg:
        ; negative: |speed| * STAR_SPEED_SCALE added to sz
        eor #$FF
        clc
        adc #1
        sta MULTINA
        lda #STAR_SPEED_SCALE
        sta MULTINB
        lda #0
        sta MULTINA+1
        sta MULTINA+2
        sta MULTINA+3
        sta MULTINB+1
        sta MULTINB+2
        sta MULTINB+3
        clc
        lda stars_z_lo,x
        adc MULTOUT
        sta stars_z_lo,x
        lda stars_z_hi,x
        adc MULTOUT+1
        sta stars_z_hi,x
_us_z_done:

        ; ============== Step 3: y = y + |y_hi| * Q ==============
        ; (perspective expansion in y; magnitude grows in same direction as y_hi)
        ldx st_idx
        lda stars_sy_hi,x
        bpl _us_yhi_pos
        eor #$FF
        clc
        adc #1
_us_yhi_pos:
        sta us_abs                      ; |y_hi|
        sta MULTINA
        lda us_q
        sta MULTINB
        lda #0
        sta MULTINA+1
        sta MULTINA+2
        sta MULTINA+3
        sta MULTINB+1
        sta MULTINB+2
        sta MULTINB+3
        ; MULTOUT = |y_hi| * Q (16-bit unsigned, max ~127*64 = 8128)
        ; If y_hi >= 0: sy += MULTOUT (16-bit add).
        ; If y_hi <  0: sy -= MULTOUT.
        ldx st_idx
        lda stars_sy_hi,x
        bmi _us_y_exp_neg
        clc
        lda stars_sy_lo,x
        adc MULTOUT
        sta stars_sy_lo,x
        lda stars_sy_hi,x
        adc MULTOUT+1
        sta stars_sy_hi,x
        jmp _us_y_exp_done
_us_y_exp_neg:
        sec
        lda stars_sy_lo,x
        sbc MULTOUT
        sta stars_sy_lo,x
        lda stars_sy_hi,x
        sbc MULTOUT+1
        sta stars_sy_hi,x
_us_y_exp_done:

        ; ============== Step 4: x = x + |x_hi| * Q ==============
        ldx st_idx
        lda stars_sx_hi,x
        bpl _us_xhi_pos
        eor #$FF
        clc
        adc #1
_us_xhi_pos:
        sta MULTINA
        lda us_q
        sta MULTINB
        lda #0
        sta MULTINA+1
        sta MULTINA+2
        sta MULTINA+3
        sta MULTINB+1
        sta MULTINB+2
        sta MULTINB+3
        ldx st_idx
        lda stars_sx_hi,x
        bmi _us_x_exp_neg
        clc
        lda stars_sx_lo,x
        adc MULTOUT
        sta stars_sx_lo,x
        lda stars_sx_hi,x
        adc MULTOUT+1
        sta stars_sx_hi,x
        jmp _us_x_exp_done
_us_x_exp_neg:
        sec
        lda stars_sx_lo,x
        sbc MULTOUT
        sta stars_sx_lo,x
        lda stars_sx_hi,x
        sbc MULTOUT+1
        sta stars_sx_hi,x
_us_x_exp_done:

        ; ============== Step 5: y = y + alpha * x_hi   (16-bit add) ==============
        ; alpha = cb_roll_rate (signed). Computes (alpha * x_hi) as 16-bit
        ; signed (= |alpha|*|x_hi| with sign XOR), adds to (sy_lo, sy_hi).
        lda cb_roll_rate
        beq _us_after_roll

        ; |alpha|, |x_hi|, sign tracking. Scale alpha by 4 so the roll term
        ; competes with the perspective expansion term (Q*x_hi) at high speed.
        bpl _us_alpha_pos5
        eor #$FF
        clc
        adc #1
_us_alpha_pos5:
        asl
        asl
        sta MULTINA
        ldx st_idx
        lda stars_sx_hi,x
        bpl _us_xhi_pos5
        eor #$FF
        clc
        adc #1
_us_xhi_pos5:
        sta MULTINB
        lda #0
        sta MULTINA+1
        sta MULTINA+2
        sta MULTINA+3
        sta MULTINB+1
        sta MULTINB+2
        sta MULTINB+3
        ; MULTOUT = |alpha| * |x_hi|

        ; Sign of product = sign(alpha) XOR sign(x_hi)
        lda cb_roll_rate
        eor stars_sx_hi,x
        and #$80
        bne _us_roll_y_neg

        ; positive: sy += (MULTOUT_lo, MULTOUT_hi)
        clc
        lda stars_sy_lo,x
        adc MULTOUT
        sta stars_sy_lo,x
        lda stars_sy_hi,x
        adc MULTOUT+1
        sta stars_sy_hi,x
        jmp _us_roll_x

_us_roll_y_neg:
        sec
        lda stars_sy_lo,x
        sbc MULTOUT
        sta stars_sy_lo,x
        lda stars_sy_hi,x
        sbc MULTOUT+1
        sta stars_sy_hi,x

_us_roll_x:
        ; ============== Step 6: x = x - alpha * y_hi   (16-bit sub) ==============
        lda cb_roll_rate
        bpl _us_alpha_pos6
        eor #$FF
        clc
        adc #1
_us_alpha_pos6:
        asl
        asl
        sta MULTINA
        ldx st_idx
        lda stars_sy_hi,x
        bpl _us_yhi_pos6
        eor #$FF
        clc
        adc #1
_us_yhi_pos6:
        sta MULTINB
        lda #0
        sta MULTINA+1
        sta MULTINA+2
        sta MULTINA+3
        sta MULTINB+1
        sta MULTINB+2
        sta MULTINB+3
        ; MULTOUT = |alpha| * |y_hi|

        lda cb_roll_rate
        eor stars_sy_hi,x
        and #$80
        bne _us_roll_x_pos

        ; product is positive: x -= MULTOUT (because of the leading minus)
        sec
        lda stars_sx_lo,x
        sbc MULTOUT
        sta stars_sx_lo,x
        lda stars_sx_hi,x
        sbc MULTOUT+1
        sta stars_sx_hi,x
        jmp _us_after_roll

_us_roll_x_pos:
        ; product is negative: x -= (-product) = x + product
        clc
        lda stars_sx_lo,x
        adc MULTOUT
        sta stars_sx_lo,x
        lda stars_sx_hi,x
        adc MULTOUT+1
        sta stars_sx_hi,x

_us_after_roll:

        ; ============== Step 8: y_hi -= beta (linear pitch shift) ==============
        ; beta is cb_pitch_rate scaled to per-frame pixel units. cb_pitch_rate
        ; is now 16-bit signed (low byte cb_pitch_rate, high byte
        ; cb_pitch_rate_hi) capping at +-1024; we shift the 16-bit value right
        ; 5 times (signed) to get a per-frame pixel shift in the +-32 range,
        ; matching the cobra's on-screen translation rate. Without scaling the
        ; stars would zip across at 40x the cobra's apparent speed.
        ldx st_idx
        lda cb_pitch_rate_hi
        sta _us_pitch_scaled+1
        lda cb_pitch_rate
        sta _us_pitch_scaled
        ldy #STAR_PITCH_SHIFT
_us_pitch_shift:
        lda _us_pitch_scaled+1
        asr                             ; signed shift, bit 7 preserved
        sta _us_pitch_scaled+1
        ror _us_pitch_scaled            ; carry from asr feeds into lo bit 7
        dey
        bne _us_pitch_shift
        lda _us_pitch_scaled            ; 8-bit signed result
        beq _us_after_pitch
        bmi _us_pitch_neg

        sec
        lda stars_sy_hi,x
        sbc _us_pitch_scaled
        sta stars_sy_hi,x
        jmp _us_after_pitch

_us_pitch_neg:
        ; |beta| -> add to y_hi
        eor #$FF
        clc
        adc #1
        clc
        adc stars_sy_hi,x
        sta stars_sy_hi,x
_us_after_pitch:

        ; ============== Bounds check + respawn ==============
        ldx st_idx
        ; |sx_hi| >= 120 ?
        lda stars_sx_hi,x
        bpl _us_xhi_test_pos
        eor #$FF
        clc
        adc #1
_us_xhi_test_pos:
        cmp #STAR_LIMIT
        bcs _us_kill

        ; |sy_hi| >= 120 ?
        lda stars_sy_hi,x
        bpl _us_yhi_test_pos
        eor #$FF
        clc
        adc #1
_us_yhi_test_pos:
        cmp #STAR_LIMIT
        bcs _us_kill

        ; sz_hi < 16 ?
        lda stars_z_hi,x
        cmp #STAR_Z_KILL
        bcs _us_alive

_us_kill:
        jsr stars_respawn               ; sets sx, sy, sz, colour fresh
        ldx st_idx

_us_alive:

        ; ============== Plot at (CX + sx_hi, CY - sy_hi) ==============
        ; Compute screen_x.
        lda stars_sx_hi,x
        bpl _us_plot_xpos
        ; negative: plot_x = CX - |sx_hi|
        eor #$FF
        clc
        adc #1
        sta us_abs
        sec
        lda #<STAR_CX
        sbc us_abs
        sta plot_x
        lda #>STAR_CX
        sbc #0
        sta plot_x+1
        jmp _us_plot_xdone
_us_plot_xpos:
        clc
        adc #<STAR_CX
        sta plot_x
        lda #>STAR_CX
        adc #0
        sta plot_x+1
_us_plot_xdone:

        ; Compute screen_y. Convention: positive sy_hi = "up" so screen_y = CY - sy_hi.
        lda stars_sy_hi,x
        bpl _us_plot_ypos
        ; sy_hi negative: plot_y = CY + |sy_hi|
        eor #$FF
        clc
        adc #1
        clc
        adc #STAR_CY
        sta plot_y
        jmp _us_plot_ydone
_us_plot_ypos:
        sta us_abs
        sec
        lda #STAR_CY
        sbc us_abs
        sta plot_y
_us_plot_ydone:

        ; Bounds check on actual screen coords (also covers stars that
        ; respawned out of viewport).
        lda plot_y
        cmp #STAR_VIEW_TOP
        bcc _us_skip
        cmp #STAR_VIEW_BOT
        bcs _us_skip
        lda plot_x+1
        cmp #2
        bcs _us_skip
        cmp #1
        bcc _us_plot_ok
        lda plot_x
        cmp #64
        bcs _us_skip
_us_plot_ok:
        lda stars_col,x
        sta plot_col
        jsr plot_pixel

_us_skip:
        ldx st_idx
        inx
        cpx #NUM_STARS
        beq _us_done
        jmp _us_loop
_us_done:
        rts


;---------------------------------------------------------------------------------------
; State (absolute memory; ZP $D0/$D1 collides with KERNAL CRSW/PNT).
;---------------------------------------------------------------------------------------
st_seed:        .byte 0
st_idx:         .byte 0
player_speed:   .byte 0
us_q:           .byte 0
us_abs:         .byte 0
us_num_lo:      .byte 0
us_num_hi:      .byte 0
_us_pitch_scaled: .word 0

; 16-bit signed (sx, sy) and 16-bit unsigned sz, plus colour.
stars_sx_lo:    .fill NUM_STARS, 0
stars_sx_hi:    .fill NUM_STARS, 0
stars_sy_lo:    .fill NUM_STARS, 0
stars_sy_hi:    .fill NUM_STARS, 0
stars_z_lo:     .fill NUM_STARS, 0
stars_z_hi:     .fill NUM_STARS, 0
stars_col:      .fill NUM_STARS, 0
