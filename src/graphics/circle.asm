;=======================================================================================
; Flat circle helper. Gradient fill support from the source graphics library is
; intentionally not linked into the game build.
;=======================================================================================


;=======================================================================================
; draw_circle - Draw circle outline using midpoint algorithm
; Input: circ_cx (16-bit), circ_cy (8-bit), circ_r (8-bit), circ_col (8-bit)
;=======================================================================================
circ_cx:    .word 0
circ_cy:    .byte 0
circ_r:     .byte 0
circ_col:   .byte 0

draw_circle:
        lda #0
        sta _cr_x
        lda circ_r
        beq _cr_done
        sta _cr_y

        sec
        lda #1
        sbc circ_r
        sta _cr_d
        lda #0
        sbc #0
        sta _cr_d+1

_cr_loop:
        lda _cr_x
        cmp _cr_y
        beq +
        bcs _cr_done
+
        ; Compute horizontal offsets
        lda _cr_x
        sta _cr_xh
        lda #0
        sta _cr_xh+1
        lda _cr_y
        sta _cr_yh
        lda #0
        sta _cr_yh+1

        jsr _cr_plot_8

_cr_update:
        lda _cr_d+1
        bmi _cr_d_neg

        lda _cr_x
        sec
        sbc _cr_y
        sta _cr_tmp
        lda #0
        sbc #0
        sta _cr_tmp+1
        asl _cr_tmp
        rol _cr_tmp+1
        clc
        lda _cr_tmp
        adc #5
        sta _cr_tmp
        lda _cr_tmp+1
        adc #0
        sta _cr_tmp+1
        clc
        lda _cr_d
        adc _cr_tmp
        sta _cr_d
        lda _cr_d+1
        adc _cr_tmp+1
        sta _cr_d+1
        dec _cr_y
        jmp _cr_inc_x

_cr_d_neg:
        lda _cr_x
        asl
        sta _cr_tmp
        lda #0
        rol                             ; preserve carry from 2*x for r >= 128
        sta _cr_tmp+1
        clc
        lda _cr_tmp
        adc #3
        sta _cr_tmp
        lda _cr_tmp+1
        adc #0
        sta _cr_tmp+1
        clc
        lda _cr_d
        adc _cr_tmp
        sta _cr_d
        lda _cr_d+1
        adc _cr_tmp+1
        sta _cr_d+1

_cr_inc_x:
        inc _cr_x
        jmp _cr_loop

_cr_done:
        rts

;---------------------------------------------------------------------------------------
; _cr_plot_8 - Plot 8 symmetric points (outline mode, unchanged)
;---------------------------------------------------------------------------------------
_cr_plot_8:
        lda circ_col
        sta plot_col

        ; Point 1: (cx+xh, cy+y)
        clc
        lda circ_cx
        adc _cr_xh
        sta plot_x
        lda circ_cx+1
        adc _cr_xh+1
        sta plot_x+1
        bmi +
        clc
        lda circ_cy
        adc _cr_y
        bcs +
        cmp #200
        bcs +
        sta plot_y
        jsr plot_pixel
+
        ; Point 2: (cx-xh, cy+y)
        sec
        lda circ_cx
        sbc _cr_xh
        sta plot_x
        lda circ_cx+1
        sbc _cr_xh+1
        sta plot_x+1
        bmi +
        clc
        lda circ_cy
        adc _cr_y
        bcs +
        cmp #200
        bcs +
        sta plot_y
        jsr plot_pixel
+
        ; Point 3: (cx+xh, cy-y)
        clc
        lda circ_cx
        adc _cr_xh
        sta plot_x
        lda circ_cx+1
        adc _cr_xh+1
        sta plot_x+1
        bmi +
        sec
        lda circ_cy
        sbc _cr_y
        bcc +
        cmp #200
        bcs +
        sta plot_y
        jsr plot_pixel
+
        ; Point 4: (cx-xh, cy-y)
        sec
        lda circ_cx
        sbc _cr_xh
        sta plot_x
        lda circ_cx+1
        sbc _cr_xh+1
        sta plot_x+1
        bmi +
        sec
        lda circ_cy
        sbc _cr_y
        bcc +
        cmp #200
        bcs +
        sta plot_y
        jsr plot_pixel
+
        ; Point 5: (cx+yh, cy+x)
        clc
        lda circ_cx
        adc _cr_yh
        sta plot_x
        lda circ_cx+1
        adc _cr_yh+1
        sta plot_x+1
        bmi +
        clc
        lda circ_cy
        adc _cr_x
        bcs +
        cmp #200
        bcs +
        sta plot_y
        jsr plot_pixel
+
        ; Point 6: (cx-yh, cy+x)
        sec
        lda circ_cx
        sbc _cr_yh
        sta plot_x
        lda circ_cx+1
        sbc _cr_yh+1
        sta plot_x+1
        bmi +
        clc
        lda circ_cy
        adc _cr_x
        bcs +
        cmp #200
        bcs +
        sta plot_y
        jsr plot_pixel
+
        ; Point 7: (cx+yh, cy-x)
        clc
        lda circ_cx
        adc _cr_yh
        sta plot_x
        lda circ_cx+1
        adc _cr_yh+1
        sta plot_x+1
        bmi +
        sec
        lda circ_cy
        sbc _cr_x
        bcc +
        cmp #200
        bcs +
        sta plot_y
        jsr plot_pixel
+
        ; Point 8: (cx-yh, cy-x)
        sec
        lda circ_cx
        sbc _cr_yh
        sta plot_x
        lda circ_cx+1
        sbc _cr_yh+1
        sta plot_x+1
        bmi +
        sec
        lda circ_cy
        sbc _cr_x
        bcc +
        cmp #200
        bcs +
        sta plot_y
        jsr plot_pixel
+
        rts

;---------------------------------------------------------------------------------------
; Circle working variables
;---------------------------------------------------------------------------------------
_cr_x:      .byte 0
_cr_y:      .byte 0
_cr_d:      .word 0
_cr_tmp:    .word 0
_cr_xh:     .word 0
_cr_yh:     .word 0
