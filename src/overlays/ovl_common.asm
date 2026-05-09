;=======================================================================================
; Shared source helpers for disk overlays.
;=======================================================================================

        .cpu "45gs02"

        ; Built after the resident image.  The label file gives overlays exact
        ; addresses for resident routines/state without a hand-maintained ABI.
        .include "../../target/main.lbl"

DRAWSTR .macro label, row, col, color
        lda #<\label
        sta str_ptr
        lda #>\label
        sta str_ptr+1
        lda #\row
        sta str_row
        lda #\col
        sta str_col
        lda #\color
        sta str_color
        jsr draw_petscii_string
.endm

DD_HLINE .macro x0, x1, y, color
        lda #<\x0
        sta line_x0
        lda #>\x0
        sta line_x0+1
        lda #\y
        sta line_y0
        lda #<\x1
        sta line_x1
        lda #>\x1
        sta line_x1+1
        lda #\y
        sta line_y1
        lda #\color
        sta line_col
        jsr draw_line
.endm

DD_VLINE .macro x, y0, y1, color
        lda #<\x
        sta line_x0
        lda #>\x
        sta line_x0+1
        lda #\y0
        sta line_y0
        lda #<\x
        sta line_x1
        lda #>\x
        sta line_x1+1
        lda #\y1
        sta line_y1
        lda #\color
        sta line_col
        jsr draw_line
.endm
