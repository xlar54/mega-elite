;=======================================================================================
; Shared docked-screen helpers used by both OVLNAV and OVLTRADE.
;
; Frame + box drawing and a 5-digit u16 decimal formatter. Each overlay includes
; this file so it gets its own resident copy in the overlay window. The helpers
; are small enough that duplicating them across two overlays costs less than the
; complexity of carving out a separate resident slot.
;=======================================================================================


DOCK_LEFT      = 18
DOCK_RIGHT     = 301
DOCK_TOP       = 11
DOCK_BOTTOM    = 188
DOCK_HEADER_Y  = 31

draw_docked_frame:
        jsr draw_docked_box
        DD_HLINE DOCK_LEFT, DOCK_RIGHT, DOCK_HEADER_Y, DASH_FRAME_COL
        rts

draw_docked_box:
        lda #0
        sta cb_visible_page
        sta cb_draw_page
        lda #`CHAR_DATA
        sta bitmap_draw_bank
        jsr init_bitmap
        lda #0
        jsr clear_bitmap

        DD_HLINE DOCK_LEFT, DOCK_RIGHT, DOCK_TOP, DASH_FRAME_COL
        DD_HLINE DOCK_LEFT, DOCK_RIGHT, DOCK_BOTTOM, DASH_FRAME_COL
        DD_VLINE DOCK_LEFT, DOCK_TOP, DOCK_BOTTOM, DASH_FRAME_COL
        DD_VLINE DOCK_RIGHT, DOCK_TOP, DOCK_BOTTOM, DASH_FRAME_COL
        rts

data_draw_u16_decimal:
        lda #0
        sta data_u16_started

        lda #<$2710                    ; 10000
        sta data_u16_div_lo
        lda #>$2710
        sta data_u16_div_hi
        lda #0
        sta data_u16_last_place
        jsr data_draw_u16_place

        lda #<$03e8                    ; 1000
        sta data_u16_div_lo
        lda #>$03e8
        sta data_u16_div_hi
        lda #0
        sta data_u16_last_place
        jsr data_draw_u16_place

        lda #<$0064                    ; 100
        sta data_u16_div_lo
        lda #>$0064
        sta data_u16_div_hi
        lda #0
        sta data_u16_last_place
        jsr data_draw_u16_place

        lda #<$000a                    ; 10
        sta data_u16_div_lo
        lda #>$000a
        sta data_u16_div_hi
        lda #0
        sta data_u16_last_place
        jsr data_draw_u16_place

        lda #<$0001                    ; 1
        sta data_u16_div_lo
        lda #>$0001
        sta data_u16_div_hi
        lda #1
        sta data_u16_last_place
        jmp data_draw_u16_place

data_draw_u16_place:
        lda #0
        sta data_u16_digit
_ddup_loop:
        lda data_u16_value_lo
        sec
        sbc data_u16_div_lo
        sta data_u16_tmp_lo
        lda data_u16_value_hi
        sbc data_u16_div_hi
        bcc _ddup_done
        sta data_u16_tmp_hi
        lda data_u16_tmp_lo
        sta data_u16_value_lo
        lda data_u16_tmp_hi
        sta data_u16_value_hi
        inc data_u16_digit
        jmp _ddup_loop
_ddup_done:
        lda data_u16_digit
        bne _ddup_print
        lda data_u16_started
        bne _ddup_print
        lda data_u16_last_place
        beq _ddup_skip
_ddup_print:
        lda #1
        sta data_u16_started
        lda data_u16_digit
        clc
        adc #'0'
        ldx data_u16_row
        ldy data_u16_col
        ldz #$01
        jsr draw_petscii
        inc data_u16_col
_ddup_skip:
        rts


data_u16_value_lo:   .byte 0
data_u16_value_hi:   .byte 0
data_u16_div_lo:     .byte 0
data_u16_div_hi:     .byte 0
data_u16_tmp_lo:     .byte 0
data_u16_tmp_hi:     .byte 0
data_u16_row:        .byte 0
data_u16_col:        .byte 0
data_u16_started:    .byte 0
data_u16_last_place: .byte 0
data_u16_digit:      .byte 0
