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
; update_and_plot_stars - per-frame star pipeline. Dispatches on cb_current_view
; (0=front, 1=right, 2=rear, 3=left) into one of three upstream-shape motion
; algorithms:
;
;   0 (front)  -- STARS1: stars rush past us, perspective-expand outward,
;                  z decreases.
;   2 (rear)   -- STARS6: stars recede from us, contract toward centre,
;                  z increases. Identical to STARS1 with the sign flipped on
;                  steps 2/3/4 (z step + x/y perspective).
;   1 (right)  -- STARS2: stars slide laterally with x_dir = +. No z change.
;   3 (left)   -- STARS2: stars slide laterally with x_dir = -. No z change.
;
; Front and rear share steps 5/6 (roll / alpha) and step 8 (pitch / beta);
; lateral views integrate roll and pitch differently inside their motion.
; All three views converge on the same bounds-check + respawn + plot tail.
;---------------------------------------------------------------------------------------
update_and_plot_stars:
        ldx #0
_us_loop:
        stx st_idx

        lda cb_current_view
        beq _us_motion_front            ; 0 = front
        cmp #2
        beq _us_motion_rear             ; 2 = rear
        jmp _us_motion_lateral          ; 1 (right) or 3 (left)

_us_motion_front:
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
        jmp _us_alpha_pitch             ; converge with rear into shared roll/pitch

;---------------------------------------------------------------------------------------
; _us_motion_rear - STARS6: rear-view motion. Identical to STARS1/front except
; the sign on steps 2/3/4 flips: z increases (we're receding), and x/y
; perspective contracts toward the centre instead of expanding outward.
;---------------------------------------------------------------------------------------
_us_motion_rear:
        ; ============== Step 1: Q = 64 * |speed| / sz_hi ==============
        ; Same as front -- Q is a magnitude. Rear view uses positive
        ; player_speed but we always want a positive Q here.
        lda player_speed
        beq _us_rear_q_zero
        bpl _us_rear_q_pos
        ; negative speed in rear view: rare, treat as zero motion
        lda #0
        sta us_q
        jmp _us_rear_q_done

_us_rear_q_pos:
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
        ; Capture MULTOUT before clobbering MULTINA (multiplier is combinatorial).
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
        bne _us_rear_q_zok
        lda #STAR_SPEED_SCALE
        sta us_q
        jmp _us_rear_q_done
_us_rear_q_zok:
        sta MULTINB
        lda #0
        sta MULTINB+1
        sta MULTINB+2
        sta MULTINB+3
_us_rear_q_wait:
        bit DIVBUSY
        bmi _us_rear_q_wait
        lda DIVOUT+4
        sta us_q
        jmp _us_rear_q_done

_us_rear_q_zero:
        lda #0
        sta us_q
_us_rear_q_done:

        ; ============== Step 2 (rear): sz = sz + speed * 64 ==============
        ldx st_idx
        lda player_speed
        beq _us_rear_z_done
        bmi _us_rear_z_done             ; ignore reverse speed in rear view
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
_us_rear_z_done:

        ; ============== Step 3 (rear): y = y - |y_hi| * Q (contraction) ==============
        ldx st_idx
        lda stars_sy_hi,x
        bpl _us_rear_yhi_pos
        eor #$FF
        clc
        adc #1
_us_rear_yhi_pos:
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
        ; If y_hi >= 0: sy -= MULTOUT (contracts toward 0).
        ; If y_hi <  0: sy += MULTOUT (also contracts toward 0).
        ldx st_idx
        lda stars_sy_hi,x
        bmi _us_rear_y_contract_pos
        sec
        lda stars_sy_lo,x
        sbc MULTOUT
        sta stars_sy_lo,x
        lda stars_sy_hi,x
        sbc MULTOUT+1
        sta stars_sy_hi,x
        jmp _us_rear_y_done
_us_rear_y_contract_pos:
        clc
        lda stars_sy_lo,x
        adc MULTOUT
        sta stars_sy_lo,x
        lda stars_sy_hi,x
        adc MULTOUT+1
        sta stars_sy_hi,x
_us_rear_y_done:

        ; ============== Step 4 (rear): x = x - |x_hi| * Q (contraction) ==============
        ldx st_idx
        lda stars_sx_hi,x
        bpl _us_rear_xhi_pos
        eor #$FF
        clc
        adc #1
_us_rear_xhi_pos:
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
        bmi _us_rear_x_contract_pos
        sec
        lda stars_sx_lo,x
        sbc MULTOUT
        sta stars_sx_lo,x
        lda stars_sx_hi,x
        sbc MULTOUT+1
        sta stars_sx_hi,x
        jmp _us_rear_x_done
_us_rear_x_contract_pos:
        clc
        lda stars_sx_lo,x
        adc MULTOUT
        sta stars_sx_lo,x
        lda stars_sx_hi,x
        adc MULTOUT+1
        sta stars_sx_hi,x
_us_rear_x_done:
        ; Fall through to shared alpha/pitch handling.

;---------------------------------------------------------------------------------------
; _us_alpha_pitch - shared roll (steps 5/6) + linear pitch (step 8) for both
; front and rear views. Reads cb_roll_rate (alpha) and cb_pitch_rate.
;---------------------------------------------------------------------------------------
_us_alpha_pitch:
        ; ============== Step 5: y = y + alpha * x_hi   (16-bit add) ==============
        ; alpha = cb_roll_rate (signed). Computes (alpha * x_hi) as 16-bit
        ; signed (= |alpha|*|x_hi| with sign XOR), adds to (sy_lo, sy_hi).
        ;
        ; Rear view uses the opposite roll sign. Upstream STARS6 applies:
        ;   y = y - alpha*x/256
        ;   x = x + alpha*y/256
        ; which is the same shared roll shear with alpha negated.
        lda cb_roll_rate
        ldx cb_current_view
        cpx #2                          ; rear view?
        bne _us_roll_alpha_ready
        eor #$FF
        clc
        adc #1
_us_roll_alpha_ready:
        sta us_alpha_signed
        beq _us_after_roll

        ; |alpha|, |x_hi|, sign tracking.
        lda us_alpha_signed
        bpl _us_alpha_pos5
        eor #$FF
        clc
        adc #1
_us_alpha_pos5:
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
        lda us_alpha_signed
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
        lda us_alpha_signed
        bpl _us_alpha_pos6
        eor #$FF
        clc
        adc #1
_us_alpha_pos6:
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

        lda us_alpha_signed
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

        ; Lateral views (1=right, 3=left) supply their own cross-coupled
        ; pitch inside _us_motion_lateral, so skip the linear y-shift below.
        lda cb_current_view
        beq _us_do_linear_pitch         ; 0 = front
        cmp #2
        beq _us_do_linear_pitch         ; 2 = rear
        jmp _us_bounds_plot             ; 1 / 3 = lateral, skip linear pitch

_us_do_linear_pitch:
        ; ============== Step 8: y_hi -= beta (linear pitch shift) ==============
        ; beta is cb_pitch_rate scaled to per-frame pixel units. cb_pitch_rate
        ; is now 16-bit signed (low byte cb_pitch_rate, high byte
        ; cb_pitch_rate_hi) capping at +-1024; we shift the 16-bit value right
        ; 5 times (signed) to get a per-frame pixel shift in the +-32 range,
        ; matching the cobra's on-screen translation rate. Without scaling the
        ; stars would zip across at 40x the cobra's apparent speed.
        ldx st_idx
        lda cb_pitch_rate_hi
        sta us_pitch_scaled+1
        lda cb_pitch_rate
        sta us_pitch_scaled
        ldy #STAR_PITCH_SHIFT
_us_pitch_shift:
        lda us_pitch_scaled+1
        asr                             ; signed shift, bit 7 preserved
        sta us_pitch_scaled+1
        ror us_pitch_scaled             ; carry from asr feeds into lo bit 7
        dey
        bne _us_pitch_shift
        lda us_pitch_scaled             ; 8-bit signed result
        beq _us_after_pitch
        bmi _us_pitch_neg

        sec
        lda stars_sy_hi,x
        sbc us_pitch_scaled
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
_us_bounds_plot:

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
        bcs _us_kill_x

        ; |sy_hi| >= 120 ?
        lda stars_sy_hi,x
        bpl _us_yhi_test_pos
        eor #$FF
        clc
        adc #1
_us_yhi_test_pos:
        cmp #STAR_LIMIT
        bcs _us_kill_y

        ; sz_hi < 16 ?
        lda stars_z_hi,x
        cmp #STAR_Z_KILL
        bcs _us_alive

_us_kill:
        jsr stars_respawn               ; sets sx, sy, sz, colour fresh
        ldx st_idx
        bra _us_alive

_us_kill_x:
        lda cb_current_view
        beq _us_kill                    ; front: generic respawn
        cmp #2
        beq _us_kill                    ; rear: generic respawn
        jsr stars_respawn_lateral_x     ; side: enter from left/right edge
        ldx st_idx
        bra _us_alive

_us_kill_y:
        lda cb_current_view
        beq _us_kill                    ; front: generic respawn
        cmp #2
        beq _us_kill                    ; rear: generic respawn
        jsr stars_respawn_lateral_y     ; side: enter from top/bottom edge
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
        jsr _star_is_occluded_by_planet
        bcs _us_skip
        ldx st_idx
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
; _star_is_occluded_by_planet - C=1 if the current plot_x/plot_y star lies
; behind the projected planet disc.
;
; The fast path is just a bounding-box reject. Only stars that pass the box
; run the ellipse test that matches planet drawing's 80-column horizontal
; stretch: (dx / 2)^2 + dy^2 <= r^2.
;---------------------------------------------------------------------------------------
_star_is_occluded_by_planet:
        lda planet_occludes_stars
        bne _siob_active
        clc
        rts

_siob_active:
        ; Y bounds first: plot_y must be between top and bottom.
        lda plot_y
        cmp planet_occ_top
        bcc _siob_no
        cmp planet_occ_bot
        beq _siob_y_ok
        bcs _siob_no
_siob_y_ok:

        ; X >= left, unless the left edge is negative.
        lda planet_occ_left_hi
        bmi _siob_left_ok
        lda plot_x+1
        cmp planet_occ_left_hi
        bcc _siob_no
        bne _siob_left_ok
        lda plot_x
        cmp planet_occ_left_lo
        bcc _siob_no
_siob_left_ok:

        ; X <= right. If right is negative, it cannot cover a visible star.
        lda planet_occ_right_hi
        bmi _siob_no
        cmp #2
        bcs _siob_right_ok             ; right >= 512, covers all visible x
        cmp #1
        bcc _siob_right_compare        ; right < 256
        lda planet_occ_right_lo
        cmp #64
        bcs _siob_right_ok             ; right >= 320, covers all visible x
        lda #1
        bra _siob_right_have_hi
_siob_right_compare:
        lda planet_occ_right_hi
_siob_right_have_hi:
        sta siob_cmp_hi
        lda plot_x+1
        cmp siob_cmp_hi
        bcc _siob_right_ok
        bne _siob_no
        lda plot_x
        cmp planet_occ_right_lo
        bcc _siob_right_ok
        beq _siob_right_ok
        bra _siob_no
_siob_right_ok:

        ; dx = abs(plot_x - centre_x), then undo the 80-column x stretch.
        sec
        lda plot_x
        sbc planet_occ_cx_lo
        sta siob_dx_lo
        lda plot_x+1
        sbc planet_occ_cx_hi
        sta siob_dx_hi
        bpl _siob_dx_abs
        sec
        lda #0
        sbc siob_dx_lo
        sta siob_dx_lo
        lda #0
        sbc siob_dx_hi
        sta siob_dx_hi
_siob_dx_abs:
        lda screen_mode
        cmp #80
        bne _siob_dx_ready
        lsr siob_dx_hi
        ror siob_dx_lo
_siob_dx_ready:
        lda siob_dx_hi
        bne _siob_no                   ; normalised dx > 255, outside

        ; dy = abs(plot_y - centre_y). The bounding box keeps this in 0..255
        ; for stars we care about, even when the projected centre is extended.
        sec
        lda plot_y
        sbc planet_occ_cy
        sta siob_dy
        lda #0
        sbc planet_occ_cy_hi
        bpl _siob_dy_abs
        lda siob_dy
        eor #$ff
        clc
        adc #1
        sta siob_dy
_siob_dy_abs:

        ; sum = dx^2 + dy^2
        lda siob_dx_lo
        sta MULTINA
        sta MULTINB
        lda #0
        sta MULTINA+1
        sta MULTINA+2
        sta MULTINA+3
        sta MULTINB+1
        sta MULTINB+2
        sta MULTINB+3
        lda MULTOUT
        sta siob_sum_lo
        lda MULTOUT+1
        sta siob_sum_hi

        lda siob_dy
        sta MULTINA
        sta MULTINB
        lda MULTOUT
        clc
        adc siob_sum_lo
        sta siob_sum_lo
        lda MULTOUT+1
        adc siob_sum_hi
        sta siob_sum_hi
        bcs _siob_no

        ; r^2
        lda planet_occ_r
        sta MULTINA
        sta MULTINB
        lda MULTOUT+1
        cmp siob_sum_hi
        bcc _siob_no
        bne _siob_yes
        lda MULTOUT
        cmp siob_sum_lo
        bcc _siob_no
_siob_yes:
        sec
        rts

_siob_no:
        clc
        rts


;---------------------------------------------------------------------------------------
; _us_motion_lateral - upstream STARS2: side-view motion. Stars slide along
; the x axis at a rate determined by speed and depth; z is unchanged.
;
;   delta_x = 256 * speed / (z_hi / 8)  =  8 * 256 * speed / z_hi
;
; cb_current_view convention: 1 = right view (delta_x positive, stars move
; rightward across screen), 3 = left view (delta_x negative, stars move
; leftward). After the lateral shift, this path applies STARS2's side-view
; pitch and roll terms directly, then jumps to the shared bounds/plot tail.
;---------------------------------------------------------------------------------------
_us_motion_lateral:
        ldx st_idx

        lda player_speed
        beq _us_lat_skip_motion         ; speed=0 -> no lateral shift
        bmi _us_lat_skip_motion         ; reverse: leave still for now

        ; numerator = speed * 256, divisor = z_hi / 8
        sta MULTINA+1
        lda #0
        sta MULTINA
        sta MULTINA+2
        sta MULTINA+3

        lda stars_z_hi,x
        beq _us_lat_skip_motion         ; div by zero guard
        lsr
        lsr
        lsr
        beq _us_lat_skip_motion         ; z_hi/8 rounded to zero -> no motion
        sta MULTINB
        lda #0
        sta MULTINB+1
        sta MULTINB+2
        sta MULTINB+3
_us_lat_div_wait:
        bit DIVBUSY
        bmi _us_lat_div_wait

        ; (DIVOUT+5 DIVOUT+4) = 16-bit unsigned delta_x. Stage to scratch
        ; bytes so we can clamp on overflow without writing to the HW
        ; divider's output registers.
        lda DIVOUT+4
        sta us_dx_lo
        lda DIVOUT+5
        sta us_dx_hi
        lda DIVOUT+6
        ora DIVOUT+7
        beq _us_lat_have_dx
        lda #$FF
        sta us_dx_lo
        sta us_dx_hi
_us_lat_have_dx:

        ldx st_idx
        lda cb_current_view
        cmp #1
        beq _us_lat_add                 ; right view -> sx += delta_x

        ; Left view: sx -= delta_x.
        sec
        lda stars_sx_lo,x
        sbc us_dx_lo
        sta stars_sx_lo,x
        lda stars_sx_hi,x
        sbc us_dx_hi
        sta stars_sx_hi,x
        bra _us_lat_skip_motion

_us_lat_add:
        clc
        lda stars_sx_lo,x
        adc us_dx_lo
        sta stars_sx_lo,x
        lda stars_sx_hi,x
        adc us_dx_hi
        sta stars_sx_hi,x

_us_lat_skip_motion:

        ; ============== STARS2 cross-coupled pitch ==============
        ; In a side view, pitching tilts the world around the X axis seen
        ; from the side -- so a single "y -= beta" linear shift looks wrong:
        ; stars near the horizon visibly fan diagonally rather than just
        ; sliding up/down. Upstream STARS2 implements this with:
        ;
        ;   x_new = x + beta * y_hi
        ;   y_new = y - beta * x_new      (uses the just-updated x)
        ;
        ; beta_scaled is the same signed 8-bit pitch step the front/rear
        ; views use (cb_pitch_rate >> STAR_PITCH_SHIFT, signed). Each
        ; product is computed via the HW unsigned multiplier with sign
        ; tracked separately, then added to the corresponding axis as a
        ; small 8-bit-magnitude shift.
        ;
        ; Falls through into the shared roll step (_us_alpha_pitch); the
        ; view check after roll skips the linear-pitch block for lateral
        ; views since we already pitched here.
        lda cb_pitch_rate_hi
        sta us_pitch_scaled+1
        lda cb_pitch_rate
        sta us_pitch_scaled
        ldy #STAR_PITCH_SHIFT
_us_lat_pitch_shift:
        lda us_pitch_scaled+1
        asr
        sta us_pitch_scaled+1
        ror us_pitch_scaled
        dey
        bne _us_lat_pitch_shift

        lda us_pitch_scaled             ; signed beta_scaled (8-bit)
        beq _us_lat_pitch_done          ; pitch=0 -> nothing to do

        ; Split beta into magnitude + sign byte for HW-mul use.
        bpl _us_lat_beta_pos
        eor #$FF
        clc
        adc #1
        sta us_beta_mag
        lda #$80
        sta us_beta_sgn
        bra _us_lat_beta_split_done
_us_lat_beta_pos:
        sta us_beta_mag
        lda #0
        sta us_beta_sgn
_us_lat_beta_split_done:

        ; ----- x += beta * y_hi (signed 8-bit shift on (sx_lo, sx_hi)) -----
        ldx st_idx
        lda stars_sy_hi,x
        bpl _us_lat_p_yhi_pos
        eor #$FF
        clc
        adc #1
_us_lat_p_yhi_pos:
        sta MULTINA
        lda us_beta_mag
        sta MULTINB
        lda #0
        sta MULTINA+1
        sta MULTINA+2
        sta MULTINA+3
        sta MULTINB+1
        sta MULTINB+2
        sta MULTINB+3
        ; MULTOUT+1:MULTOUT = |beta| * |y_hi| as a 16-bit delta in the
        ; same hi/lo shape as the star coordinate. The low byte is
        ; sub-pixel movement; dropping it makes lateral pitch almost vanish.

        ldx st_idx
        lda us_beta_sgn
        eor stars_sy_hi,x
        and #$80
        bne _us_lat_p_x_neg

        ; product positive -> sx += MULTOUT
        clc
        lda stars_sx_lo,x
        adc MULTOUT
        sta stars_sx_lo,x
        lda stars_sx_hi,x
        adc MULTOUT+1
        sta stars_sx_hi,x
        bra _us_lat_p_x_done
_us_lat_p_x_neg:
        sec
        lda stars_sx_lo,x
        sbc MULTOUT
        sta stars_sx_lo,x
        lda stars_sx_hi,x
        sbc MULTOUT+1
        sta stars_sx_hi,x
_us_lat_p_x_done:

        ; ----- y -= beta * NEW_x_hi (using the just-updated sx_hi) -----
        ldx st_idx
        lda stars_sx_hi,x
        bpl _us_lat_p_xhi_pos
        eor #$FF
        clc
        adc #1
_us_lat_p_xhi_pos:
        sta MULTINA
        lda us_beta_mag
        sta MULTINB
        lda #0
        sta MULTINA+1
        sta MULTINA+2
        sta MULTINA+3
        sta MULTINB+1
        sta MULTINB+2
        sta MULTINB+3
        ; MULTOUT+1:MULTOUT = |beta| * |x_hi| as a 16-bit delta.

        ldx st_idx
        lda us_beta_sgn
        eor stars_sx_hi,x
        and #$80
        ; product sign in N flag. We're computing y -= product:
        ;   product positive -> sy -= MULTOUT
        ;   product negative -> sy += MULTOUT
        bne _us_lat_p_y_pos_overall

        sec
        lda stars_sy_lo,x
        sbc MULTOUT
        sta stars_sy_lo,x
        lda stars_sy_hi,x
        sbc MULTOUT+1
        sta stars_sy_hi,x
        bra _us_lat_pitch_done
_us_lat_p_y_pos_overall:
        clc
        lda stars_sy_lo,x
        adc MULTOUT
        sta stars_sy_lo,x
        lda stars_sy_hi,x
        adc MULTOUT+1
        sta stars_sy_hi,x

_us_lat_pitch_done:

        ; ============== STARS2 side-view roll ==============
        ; Side views use the dominant STARS2 roll term:
        ;
        ;   y = y + alpha*256
        ;
        ; The original also has subtle curvature corrections
        ; (x -= alpha*x*y, y += alpha*y*y), but our first two's-complement
        ; port of those terms wrapped one roll quadrant through the viewport.
        ; Keep the stable term live until we port the correction using the
        ; original sign-magnitude ADD/MAD shape.
        lda cb_roll_rate
        ldx cb_current_view
        cpx #1                          ; right view flips alpha, left does not
        bne _us_lat_roll_alpha_ready
        eor #$FF
        clc
        adc #1
_us_lat_roll_alpha_ready:
        sta us_alpha_signed
        beq _us_lat_roll_done

        ; y += alpha*256. In our hi/lo coordinate shape, that is just adding
        ; signed alpha to sy_hi. Unlike upstream's sign-magnitude ADD helpers,
        ; our star coordinates are two's-complement, so a negative roll can
        ; underflow from -128 to +127 before the bounds test sees it. Clamp on
        ; signed overflow so the kill/respawn path can recycle from the
        ; correct top/bottom edge instead of looking like a swirl.
        ldx st_idx
        clc
        lda stars_sy_hi,x
        adc us_alpha_signed
        sta stars_sy_hi,x
        bvc _us_lat_roll_done
        lda #0
        sta stars_sy_lo,x
        lda us_alpha_signed
        bmi _us_lat_roll_alpha_underflow
        lda #STAR_LIMIT
        sta stars_sy_hi,x
        bra _us_lat_roll_done
_us_lat_roll_alpha_underflow:
        lda #<-STAR_LIMIT
        sta stars_sy_hi,x

_us_lat_roll_done:
        jmp _us_bounds_plot             ; lateral views already did pitch + roll


;---------------------------------------------------------------------------------------
; stars_respawn_lateral_x - side-view x-edge recycle. Original STARS2 brings
; new dust in from the edge opposite the sideways scroll direction instead of
; randomising the whole point. Caller has st_idx set.
;---------------------------------------------------------------------------------------
stars_respawn_lateral_x:
        ldx st_idx

        ; Right view scrolls sx positive, so new dust enters from the left
        ; edge (negative x). Left view scrolls sx negative, so it enters from
        ; the right edge (positive x).
        lda cb_current_view
        cmp #1
        beq _srlx_from_left
        lda #115
        bra _srlx_store_x
_srlx_from_left:
        lda #<-115
_srlx_store_x:
        sta stars_sx_hi,x
        jsr stars_advance
        ldx st_idx
        sta stars_sx_lo,x

        ; Any y along the viewport.
        jsr stars_advance
        ldx st_idx
        sta stars_sy_hi,x
        jsr stars_advance
        ldx st_idx
        sta stars_sy_lo,x
        jmp stars_respawn_lateral_tail


;---------------------------------------------------------------------------------------
; stars_respawn_lateral_y - side-view y-edge recycle. If a star left through
; the top (positive sy -> screen y above centre), replace it at the bottom
; edge (negative sy), and vice versa. This avoids the random "pop anywhere"
; effect that makes one roll direction look unstable.
;---------------------------------------------------------------------------------------
stars_respawn_lateral_y:
        ldx st_idx

        ; Any x along the viewport.
        jsr stars_advance
        ldx st_idx
        sta stars_sx_hi,x
        jsr stars_advance
        ldx st_idx
        sta stars_sx_lo,x

        ; Edge opposite the side that just overflowed.
        lda stars_sy_hi,x
        bmi _srly_from_top              ; negative sy left through bottom
        lda #<-110                      ; positive sy left through top -> bottom
        bra _srly_store_y
_srly_from_top:
        lda #110
_srly_store_y:
        sta stars_sy_hi,x
        jsr stars_advance
        ldx st_idx
        sta stars_sy_lo,x

stars_respawn_lateral_tail:
        ; Random but not-too-close z, plus the same colour distribution as the
        ; generic respawn path.
        jsr stars_advance
        ora #8
        ldx st_idx
        sta stars_z_hi,x
        jsr stars_advance
        ldx st_idx
        sta stars_z_lo,x

        jsr stars_advance
        and #$03
        cmp #1
        bcc _srlt_grey
        lda #$01
        bra _srlt_set
_srlt_grey:
        lda #$0c
_srlt_set:
        ldx st_idx
        sta stars_col,x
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
us_dx_lo:       .byte 0       ; STARS2 lateral-view delta_x scratch (16-bit)
us_dx_hi:       .byte 0
us_beta_mag:    .byte 0       ; STARS2 cross-coupled pitch: |beta_scaled|
us_beta_sgn:    .byte 0       ;                              sign byte (bit 7)
us_alpha_signed:.byte 0       ; Effective roll for this view (rear/right may flip it)
us_pitch_scaled: .word 0
siob_cmp_hi:    .byte 0
siob_dx_lo:     .byte 0
siob_dx_hi:     .byte 0
siob_dy:        .byte 0
siob_sum_lo:    .byte 0
siob_sum_hi:    .byte 0

; 16-bit signed (sx, sy) and 16-bit unsigned sz, plus colour.
stars_sx_lo:    .fill NUM_STARS, 0
stars_sx_hi:    .fill NUM_STARS, 0
stars_sy_lo:    .fill NUM_STARS, 0
stars_sy_hi:    .fill NUM_STARS, 0
stars_z_lo:     .fill NUM_STARS, 0
stars_z_hi:     .fill NUM_STARS, 0
stars_col:      .fill NUM_STARS, 0
