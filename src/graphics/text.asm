;=======================================================================================
; Minimal PETSCII text drawing for the Mega Elite 40-column bitmap screen.
;
; The original graphics library also carried custom-character editing,
; text-mode clears, and 80-column support. The game only needs PETSCII text
; labels on top of the FCM bitmap screen, so keep just that.
;=======================================================================================

;=======================================================================================
; draw_petscii - Draw a PETSCII/ASCII character at screen position with color.
; Input:  A = PETSCII/ASCII code
;         X = row (0-24)
;         Y = column (0-39)
;         Z = foreground color (0-15)
; Destroys: A, Z, PTR
;=======================================================================================
draw_petscii:
        sta _dp_char
        sty _dp_col
        stx _dp_row
        tza
        sta _dp_color

        lda _dp_char
        cmp #$40
        bcc _dp_have_code       ; $00-$3F unchanged

        beq _dp_at              ; $40 '@' -> $00

        cmp #$5B
        bcc _dp_lower_alpha     ; $41-$5A -> screen codes 1..26

        cmp #$60
        bcc _dp_brackets        ; $5B-$5F -> $1B-$1F

        cmp #$C1
        bcc _dp_have_code       ; $60-$C0 leave as-is

        cmp #$DB
        bcc _dp_upper_alpha     ; $C1-$DA -> screen codes 65..90

        jmp _dp_have_code       ; $DB-$FF leave as-is

_dp_at:
        lda #$00
        sta _dp_char
        jmp _dp_have_code

_dp_lower_alpha:
        sec
        sbc #$40
        sta _dp_char
        jmp _dp_have_code

_dp_upper_alpha:
        sec
        sbc #$80
        sta _dp_char
        jmp _dp_have_code

_dp_brackets:
        sec
        sbc #$40
        sta _dp_char

_dp_have_code:
        ; offset = row * 80 + col * 2 (40-column mode, two screen bytes/cell)
        lda _dp_row
        sta _dp_lo
        lda #0
        sta _dp_hi

        ; row * 16
        asl _dp_lo
        rol _dp_hi
        asl _dp_lo
        rol _dp_hi
        asl _dp_lo
        rol _dp_hi
        asl _dp_lo
        rol _dp_hi
        lda _dp_lo
        sta _dp_tmp
        lda _dp_hi
        sta _dp_tmp+1

        ; row * 64
        asl _dp_lo
        rol _dp_hi
        asl _dp_lo
        rol _dp_hi

        ; row * 80
        clc
        lda _dp_lo
        adc _dp_tmp
        sta _dp_lo
        lda _dp_hi
        adc _dp_tmp+1
        sta _dp_hi

        ; + col * 2
        lda _dp_col
        asl
        clc
        adc _dp_lo
        sta _dp_lo
        bcc +
        inc _dp_hi
+
        ; PTR = SCREEN_RAM + offset
        clc
        lda #<SCREEN_RAM
        adc _dp_lo
        sta PTR
        lda #>SCREEN_RAM
        adc _dp_hi
        sta PTR+1
        lda #`SCREEN_RAM
        adc #0
        sta PTR+2
        lda #0
        sta PTR+3

        ldz #0
        lda _dp_char
        sta [PTR],z
        inz
        lda #$00
        sta [PTR],z

        ; PTR = color RAM linear base + offset
        lda _dp_lo
        sta PTR
        lda _dp_hi
        sta PTR+1
        lda #$F8
        sta PTR+2
        lda #$0F
        sta PTR+3

        ldz #0
        lda #$00
        sta [PTR],z
        inz
        lda _dp_color
        sta [PTR],z
        rts

_dp_char:   .byte 0
_dp_col:    .byte 0
_dp_row:    .byte 0
_dp_lo:     .byte 0
_dp_hi:     .byte 0
_dp_tmp:    .word 0
_dp_color:  .byte 0

;=======================================================================================
; draw_petscii_string - Draw a null-terminated string at screen position.
; Input:  str_ptr   = 16-bit pointer to null-terminated string (bank 0)
;         str_row   = starting row (0-24)
;         str_col   = starting column (0-39)
;         str_color = foreground color (0-15)
; Destroys: A, X, Y, Z, PTR
;=======================================================================================
str_ptr:    .word 0
str_row:    .byte 0
str_col:    .byte 0
str_color:  .byte 0

STR_ZP = $FA                    ; 2-byte zero page pointer (not PTR at $FC)

draw_petscii_string:
        lda str_ptr
        sta STR_ZP
        lda str_ptr+1
        sta STR_ZP+1

        lda str_col
        sta _ds_cur_col
        lda str_row
        sta _ds_cur_row
        lda #0
        sta _ds_index

_ds_loop:
        ldy _ds_index
        lda (STR_ZP),y
        beq _ds_done
        sta _ds_char

        ldx _ds_cur_row
        ldy _ds_cur_col
        lda str_color
        sta _ds_save_color
        ldz _ds_save_color
        lda _ds_char
        jsr draw_petscii

        inc _ds_index
        inc _ds_cur_col
        lda _ds_cur_col
        cmp #40
        bcc _ds_loop

        lda #0
        sta _ds_cur_col
        inc _ds_cur_row
        lda _ds_cur_row
        cmp #25
        bcc _ds_loop

_ds_done:
        rts

_ds_cur_col:    .byte 0
_ds_cur_row:    .byte 0
_ds_index:      .byte 0
_ds_char:       .byte 0
_ds_save_color: .byte 0
