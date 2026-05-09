;=======================================================================================
; draw_ellipse - Draw an ellipse outline
; Input: elip_cx (16-bit), elip_cy (8-bit), elip_rx (8-bit), elip_ry (8-bit)
;        elip_col (8-bit)
; Outline: 128 parametric line segments via sine table
;=======================================================================================
elip_cx:    .word 0
elip_cy:    .byte 0
elip_rx:    .byte 0
elip_ry:    .byte 0
elip_col:   .byte 0

draw_ellipse:
        jsr _el_draw_outline
        rts


;---------------------------------------------------------------------------------------
; _el_draw_outline - 128 parametric line segments (unchanged)
;---------------------------------------------------------------------------------------
_el_draw_outline:
        lda elip_col
        sta line_col

        ; Compute first point at angle 0
        lda #0
        sta _el_angle
        jsr _el_compute_point

        lda _el_px
        sta _el_first_x
        lda _el_px+1
        sta _el_first_x+1
        lda _el_py
        sta _el_first_y

        lda _el_px
        sta _el_prev_x
        lda _el_px+1
        sta _el_prev_x+1
        lda _el_py
        sta _el_prev_y

        lda #2
        sta _el_angle

_el_ol_loop:
        jsr _el_compute_point

        lda _el_prev_x
        sta line_x0
        lda _el_prev_x+1
        sta line_x0+1
        lda _el_prev_y
        sta line_y0
        lda _el_px
        sta line_x1
        lda _el_px+1
        sta line_x1+1
        lda _el_py
        sta line_y1
        jsr draw_line

        lda _el_px
        sta _el_prev_x
        lda _el_px+1
        sta _el_prev_x+1
        lda _el_py
        sta _el_prev_y

        clc
        lda _el_angle
        adc #2
        sta _el_angle
        bne _el_ol_loop

        ; Close loop
        lda _el_prev_x
        sta line_x0
        lda _el_prev_x+1
        sta line_x0+1
        lda _el_prev_y
        sta line_y0
        lda _el_first_x
        sta line_x1
        lda _el_first_x+1
        sta line_x1+1
        lda _el_first_y
        sta line_y1
        jsr draw_line
        rts


;---------------------------------------------------------------------------------------
; _el_compute_point (unchanged)
;---------------------------------------------------------------------------------------
_el_compute_point:
        clc
        lda _el_angle
        adc #64
        jsr _el_get_sin

        ldx elip_rx
        jsr _el_mul8x8_hw

        lda _el_mul_result+1
        sta _el_offset
        lda #0
        sta _el_offset+1
        lda _el_sin_neg
        bne _el_cp_x_sub

        clc
        lda elip_cx
        adc _el_offset
        sta _el_px
        lda elip_cx+1
        adc _el_offset+1
        sta _el_px+1
        jmp _el_cp_do_y

_el_cp_x_sub:
        sec
        lda elip_cx
        sbc _el_offset
        sta _el_px
        lda elip_cx+1
        sbc _el_offset+1
        sta _el_px+1
        bpl _el_cp_do_y
        lda #0
        sta _el_px
        sta _el_px+1

_el_cp_do_y:
        lda _el_angle
        jsr _el_get_sin

        ldx elip_ry
        jsr _el_mul8x8_hw

        lda _el_sin_neg
        bne _el_cp_y_sub

        clc
        lda elip_cy
        adc _el_mul_result+1
        bcs _el_cp_y_clamp_hi
        cmp #200
        bcc _el_cp_y_store
_el_cp_y_clamp_hi:
        lda #199
        jmp _el_cp_y_store

_el_cp_y_sub:
        sec
        lda elip_cy
        sbc _el_mul_result+1
        bcs _el_cp_y_store
        lda #0

_el_cp_y_store:
        sta _el_py
        rts


;---------------------------------------------------------------------------------------
; _el_get_sin (unchanged)
;---------------------------------------------------------------------------------------
_el_get_sin:
        sta _el_sin_angle
        lda #0
        sta _el_sin_neg

        lda _el_sin_angle
        cmp #128
        bcc _el_sin_pos_half

        lda #$FF
        sta _el_sin_neg
        lda _el_sin_angle
        and #$7F
        sta _el_sin_angle

_el_sin_pos_half:
        lda _el_sin_angle
        cmp #64
        bcc _el_sin_q1

        lda #128
        sec
        sbc _el_sin_angle
        tax
        lda _el_sin_table,x
        rts

_el_sin_q1:
        tax
        lda _el_sin_table,x
        rts


;---- hardware accelerated
_el_mul8x8_hw:
        ; Input: A = multiplicand, X = multiplier
        sta MULTINA
        lda #0
        sta MULTINA+1
        sta MULTINA+2
        sta MULTINA+3
        
        stx MULTINB
        lda #0
        sta MULTINB+1
        sta MULTINB+2
        sta MULTINB+3
        
        ; No wait needed - multiplier is instant!
        ; (MULBUSY never sets according to docs)
        
        lda MULTOUT               ; Result low byte
        sta _el_mul_result
        lda MULTOUT+1               ; Result high byte
        sta _el_mul_result+1
        rts

;---------------------------------------------------------------------------------------
; Sine table (unchanged)
;---------------------------------------------------------------------------------------
_el_sin_table:
        .byte   0,   6,  13,  19,  25,  31,  37,  44
        .byte  50,  56,  62,  68,  74,  80,  86,  92
        .byte  98, 103, 109, 115, 120, 126, 131, 136
        .byte 142, 147, 152, 157, 162, 167, 171, 176
        .byte 180, 185, 189, 193, 197, 201, 205, 208
        .byte 212, 215, 219, 222, 225, 228, 231, 233
        .byte 236, 238, 240, 242, 244, 246, 247, 249
        .byte 250, 251, 252, 253, 254, 254, 255, 255
        .byte 255

;---------------------------------------------------------------------------------------
; Working variables
;---------------------------------------------------------------------------------------
_el_angle:      .byte 0
_el_sin_angle:  .byte 0
_el_sin_neg:    .byte 0
_el_offset:     .word 0
_el_px:         .word 0
_el_py:         .byte 0
_el_prev_x:     .word 0
_el_prev_y:     .byte 0
_el_first_x:    .word 0
_el_first_y:    .byte 0
_el_mul_result: .word 0
