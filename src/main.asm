;=======================================================================================
; MEGA-ELITE - native MEGA65 port informed by C64 Elite
;
; Original Elite by Ian Bell and David Braben, (C) 1985.
; C64 source from https://github.com/markmoxon/elite-source-code-commodore-64
;
; Strategy: rather than literally translate the C64 source (which is intimately
; wedded to VIC-II / SID / KERNAL / multicolour bitmap mode and the 64K memory
; map), this is a fresh native MEGA65 build that cherry-picks the durable parts
; of the original -- math routines, ship blueprints, token tables, game logic --
; and pairs them with native MEGA65 platform code (FCM graphics from m65-fcm,
; VIC-IV registers, MEGA65 audio, MEGA65 input).
;
; The converted upstream source under src/generated/ and the per-section
; binaries under target/ are reference assets we mine from on a "first need
; it, port it" basis. They are produced by tools/regenerate_reference.bat,
; which is run on demand, NOT every build.
;
; Build with 64tass via build.bat.
;=======================================================================================

        .cpu "45gs02"

;=======================================================================================
; VIC-IV / MEGA65 hardware constants (used by the m65-fcm graphics library)
;=======================================================================================
BORDERCOL               = $D020
BACKCOL                 = $D021
VIC4_KEY                = $D02F
VIC3_CTRL               = $D031
VIC_TBDRPOS             = $D048
VIC_BBDRPOS             = $D049
VIC4_CTRL               = $D054
VIC4_LINESTPLSB         = $D058
VIC4_LINESTPMSB         = $D059
VIC_SDBDRWD             = $D05C
VIC4_SCRNPTRLSB         = $D060
VIC4_SCRNPTRMSB         = $D061
VIC4_SCRBPTRBNK         = $D062
VIC4_COLPTRLSB          = $D064
VIC4_COLPTRMSB          = $D065
VIC4_TEXTXPOS           = $D04C
VIC4_TEXTYPOS           = $D04E
VIC4_CHRCOUNT           = $D05E
VIC4_DISPROWS           = $D07B

MULTINA                 = $D770
MULTINB                 = $D774
MULTOUT                 = $D778
DIVOUT                  = $D768
DIVBUSY                 = $D70F

SCREEN_RAM              = $10000
SCREEN_RAM_ALT          = $12000
CHAR_DATA               = $40000
CHAR_DATA_ALT           = $50000
CHAR_CODE_BASE          = $1000
CHAR_CODE_BASE_ALT      = $1400
PTR                     = $FC

MODE_BASIC              = 0
MODE_TEXT40             = 1
MODE_TEXT80             = 2
MODE_BITMAP40           = 3
MODE_BITMAP80           = 4
MODE_NCM40              = 5
MODE_NCM80              = 6

;---------------------------------------------------------------------------------------
; DRAWSTR <label>, <row>, <col>, <color> -- shorthand for a draw_petscii_string call.
;---------------------------------------------------------------------------------------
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

;=======================================================================================
; BASIC stub - SYS 8210 ($2012)
;=======================================================================================
        * = $2001

        .word (+), 2025
        .byte $fe, $02, $30                     ; BANK 0
        .byte ':'
        .byte $9e                               ; SYS
        .text "8210"
        .byte 0
+       .word 0

        * = $2012

;=======================================================================================
; main entry. Currently shows a launchpad title screen and waits for SPACE.
; Future milestones replace this body with actual game-loop code.
;=======================================================================================
main_entry:
        cld

        ; MEGA65 boots in C64-compat mode at 3.5MHz; switch to native 40MHz so the
        ; rotation/projection math actually keeps up with a 320x200 frame.
        lda #65
        sta $00

        lda #$00
        sta BORDERCOL
        sta BACKCOL

        lda #MODE_BITMAP40
        jsr set_screen_mode

        jsr draw_title_screen
        jsr WAIT_SPACEBAR

        ; Second screen: rotating-line demo, exercises FMLTU2 + SNE + draw_line.
        ; init_bitmap resets screen RAM to per-position bitmap char codes; without
        ; this, font codes left over from the title-screen text keep pointing at
        ; font glyphs that survive the bitmap-data wipe.
        jsr init_bitmap
        lda #$00
        jsr clear_bitmap                        ; wipe bitmap to black
        DRAWSTR anim_header,   2,  4, $0d
        DRAWSTR anim_prompt,  24,  5, $07
        jsr animate_rotate

        ; Third screen: Cobra in cockpit. The bitmap clear happens per frame
        ; inside animate_cobra; text labels (header, prompt, gauge labels) live
        ; in screen RAM and survive that, so we render them once here.
        lda #$00
        sta BORDERCOL
        lda #$00
        sta BACKCOL
        jsr init_bitmap
        lda #$00
        jsr clear_bitmap
        DRAWSTR cobra_header,  1, 15, $0d
        DRAWSTR cockpit_prompt, 24,  0, $07
        jsr dashboard_setup_labels
        jsr draw_dashboard                      ; one-time bitmap render of bars/scanner
        jsr cockpit_double_buffer_setup         ; clone screen+bitmap into the hidden page
        jsr init_stars                          ; populate static star backdrop
        sei                                     ; cockpit owns KERNAL/BASIC zero-page scratch
        jsr animate_cobra
        cli

        lda #MODE_BASIC
        jsr set_screen_mode
        rts

;---------------------------------------------------------------------------------------
; animate_rotate - bounce a green line between horizontal and vertical, around
; centre (160,150), driven by sin/cos lookups via elite_fmltu2.
;
; Quadrant handling: SNE only stores |sin|, so the offsets we get back are
; always non-negative. We sweep the angle index 0..31 (representing 0..pi) and
; use the symmetric line endpoints (cx +/- cos*r, cy +/- sin*r), which gives
; the line a clean 90-deg sweep that loops cleanly. A full 2-pi rotation would
; need quadrant-aware sign tracking; this version is the smaller "we can
; compose primitives" demo.
;---------------------------------------------------------------------------------------
ANIM_CX = 160
ANIM_CY = 150
ANIM_R  = 25

animate_rotate:
        lda #0
        sta anim_angle
_anim_loop:
        ; SPACE -> stop
        jsr $FFE4
        cmp #' '
        beq _anim_done

        ; sin*r via FMLTU2 (K = ANIM_R, A = angle index)
        lda #ANIM_R
        sta em_K
        lda anim_angle
        jsr elite_fmltu2
        sta anim_sin

        ; cos*r = sin((angle + pi/2)*r). pi/2 in our 32-entry-per-pi table is 16.
        lda #ANIM_R
        sta em_K
        lda anim_angle
        clc
        adc #16
        jsr elite_fmltu2
        sta anim_cos

        ; line endpoints: (cx +/- cos, cy +/- sin)
        lda anim_cos
        clc
        adc #ANIM_CX
        sta line_x0
        lda #0
        adc #0
        sta line_x0+1

        lda anim_sin
        clc
        adc #ANIM_CY
        sta line_y0

        sec
        lda #ANIM_CX
        sbc anim_cos
        sta line_x1
        lda #0
        sbc #0
        sta line_x1+1

        sec
        lda #ANIM_CY
        sbc anim_sin
        sta line_y1

        ; draw in green
        lda #$0d
        sta line_col
        jsr draw_line

        jsr animate_delay

        ; erase by re-drawing same line in black
        lda #$00
        sta line_col
        jsr draw_line

        inc anim_angle
        lda anim_angle
        and #$1F                                ; wrap at 32
        sta anim_angle

        jmp _anim_loop

_anim_done:
        rts

animate_delay:
        ldx #80
_ad_outer:
        ldy #0
_ad_inner:
        iny
        bne _ad_inner
        dex
        bne _ad_outer
        rts

;---------------------------------------------------------------------------------------
; wait_vblank - busy-wait for the next off-screen period. Polls $D011 bit 7
; (raster line bit 8): if we are already past line 255, first wait for visible
; scanout to resume, then wait for the next raster >= 256. Returning at the
; start of the off-screen/bottom period gives the renderer time to update the
; bitmap before the next visible scan reaches the cockpit viewport.
;---------------------------------------------------------------------------------------
wait_vblank:
        bit $D011
        bmi wait_vblank
_wv2:
        bit $D011
        bpl _wv2
        rts

anim_angle:     .byte 0
anim_sin:       .byte 0
anim_cos:       .byte 0

;---------------------------------------------------------------------------------------
; draw_title_screen - launchpad: frame, ELITE title, credits, prompt.
;---------------------------------------------------------------------------------------
draw_title_screen:
        ; Outline frame around the play area, ~38 chars wide.
        lda #<8
        sta rect_x
        lda #>8
        sta rect_x+1
        lda #8
        sta rect_y
        lda #<304
        sta rect_w
        lda #>304
        sta rect_w+1
        lda #184
        sta rect_h
        lda #$0e                                ; light blue
        sta rect_col
        lda #0
        sta rect_grad
        clc                                     ; clear=outline, set=filled
        jsr draw_rect

        DRAWSTR title_text,    3, 13, $01       ; "E  L  I  T  E", white
        DRAWSTR subtitle_text, 5, 13, $05       ; "MEGA65 EDITION", green
        DRAWSTR credit1_text,  8,  2, $0c       ; grey
        DRAWSTR credit2_text, 10,  4, $0c

        ; --- Cherry-pick #1: MULTU (HW) 100 * 50 = $1388 ------------------------------
        DRAWSTR multu_label,  13,  4, $03       ; "ELITE MULTU 100 X 50 = $"
        lda #100
        sta em_P
        lda #50
        sta em_Q
        jsr elite_multu                         ; A:em_P = product
        sta result_hi
        lda #13
        sta str_row
        lda #28
        sta str_col
        lda #$03
        sta str_color
        lda result_hi
        jsr print_hex_byte
        lda #13
        sta str_row
        lda #30
        sta str_col
        lda #$03
        sta str_color
        lda em_P
        jsr print_hex_byte

        ; --- Cherry-pick #4: MULT3 (HW) -100 * 30 = -3000 = $80000BB8 (sign-mag) ------
        DRAWSTR mult3_label,  14,  4, $03       ; "ELITE MULT3 -100*30 = $"
        ; (A P+1 P) = sign-magnitude 24-bit value -100. So A=$80, P+1=0, P=100.
        ; Q = sign-magnitude 30. Result expected: K = $80, $00, $0B, $B8 (sign + 3000).
        lda #100
        sta em_P
        lda #0
        sta em_P+1
        lda #30
        sta em_Q
        lda #$80                                ; sign bit set + magnitude 0 high byte
        jsr elite_mult3                         ; result in em_K(3..0)

        ; render K+3, K+2, K+1, K+0 as hex
        lda #14
        sta str_row
        lda #28
        sta str_col
        lda #$03
        sta str_color
        lda em_K+3
        jsr print_hex_byte
        lda #14
        sta str_row
        lda #30
        sta str_col
        lda #$03
        sta str_color
        lda em_K+2
        jsr print_hex_byte
        lda #14
        sta str_row
        lda #32
        sta str_col
        lda #$03
        sta str_color
        lda em_K+1
        jsr print_hex_byte
        lda #14
        sta str_row
        lda #34
        sta str_col
        lda #$03
        sta str_color
        lda em_K
        jsr print_hex_byte

        ; --- Cherry-pick #5: DVID4 (HW) 200 / 7 -> $1C $92 ----------------------------
        DRAWSTR dvid4_label,  15,  4, $03       ; "ELITE DVID4 200/7 = $"
        lda #7
        sta em_Q
        lda #200
        jsr elite_dvid4
        sta result_hi
        lda #15
        sta str_row
        lda #25
        sta str_col
        lda #$03
        sta str_color
        lda em_P
        jsr print_hex_byte
        lda #15
        sta str_row
        lda #29
        sta str_col
        lda #$03
        sta str_color
        lda result_hi
        jsr print_hex_byte

        ; --- Cherry-pick #6: FMLTU (HW) 150 * 100 / 256 = $3A -------------------------
        DRAWSTR fmltu_label,  16,  4, $03       ; "ELITE FMLTU 150*100/256 = $"
        lda #100
        sta em_Q
        lda #150
        jsr elite_fmltu                         ; A = 150*100/256
        pha
        lda #16
        sta str_row
        lda #31
        sta str_col
        lda #$03
        sta str_color
        pla
        jsr print_hex_byte

        ; --- Cherry-pick #7: FMLTU2 (HW) K=80, sin(8) = 80*sin(pi/4) ~= $38 -----------
        DRAWSTR fmltu2_label, 17,  4, $03       ; "ELITE FMLTU2 80*SIN(8) = $"
        lda #80
        sta em_K
        lda #8                                  ; angle index (sin table position)
        jsr elite_fmltu2                        ; A = K * sin(A)
        pha
        lda #17
        sta str_row
        lda #30
        sta str_col
        lda #$03
        sta str_color
        pla
        jsr print_hex_byte

        ; --- Cherry-pick #8: SQUA (HW) 100 * 100 = 10000 = $2710 ----------------------
        DRAWSTR squa_label,   18,  4, $03       ; "ELITE SQUA 100 SQUARED = $"
        lda #100
        jsr elite_squa                          ; A = high byte ($27), em_P = low ($10)
        pha
        lda #18
        sta str_row
        lda #30
        sta str_col
        lda #$03
        sta str_color
        pla
        jsr print_hex_byte                      ; high byte
        lda #18
        sta str_row
        lda #32
        sta str_col
        lda #$03
        sta str_color
        lda em_P
        jsr print_hex_byte                      ; low byte

        ; --- Cherry-pick #9: MAS3 (HW) x=y=z=100 -> sum of high(squares) = $75 --------
        DRAWSTR mas3_label,   19,  4, $03       ; "ELITE MAS3 100,100,100 = $"
        lda #100
        sta em_x
        sta em_y
        sta em_z
        jsr elite_mas3
        pha
        lda #19
        sta str_row
        lda #30
        sta str_col
        lda #$03
        sta str_color
        pla
        jsr print_hex_byte

        ; --- Cherry-pick #10: ARCTAN (HW + ACT) arctan(50/100) ~= 26.6deg -> $13 ------
        DRAWSTR arctan_label, 20,  4, $03       ; "ELITE ARCTAN 50/100 = $"
        lda #50
        sta em_P
        lda #100
        sta em_Q
        jsr elite_arctan
        pha
        lda #20
        sta str_row
        lda #27
        sta str_col
        lda #$03
        sta str_color
        pla
        jsr print_hex_byte

        ; (The earlier draw_sine_curve demo is still defined below; we just don't
        ; call it in this build to keep screen space for the math demos.)

        DRAWSTR prompt_text,  22,  5, $07       ; "PRESS SPACE TO RETURN TO BASIC"
        rts

;---------------------------------------------------------------------------------------
; draw_sine_curve - render Elite's 32-byte SNE sine table as a connected curve.
;
; SNE is the precomputed table elite-data.asm builds with
;     .byte int(256 * abs(sin((I / 64) * 2 * PI)) + 0.5)
; for I in 0..31. We sliced the bytes straight from upstream LODATA.bin
; (byte-verified). This routine connects the 32 sample points with 31 line
; segments via m65-fcm draw_line, so the half-sine shape is unmistakable.
;
; Layout: x = 32 + i*8 (so the 32 samples span $20-$10F across the screen),
;         y = 180 - SNE[i]/4 (max amplitude ~64 px above baseline).
;---------------------------------------------------------------------------------------
draw_sine_curve:
        ldx #0
_dsc_loop:
        ; --- compute point i -> (line_x0, line_y0) ---
        ; x = 32 + i*8. i is 0..31 so i*8 still fits in 8 bits, but the
        ; final +32 can carry (e.g. i=28 -> x=256). Propagate the carry
        ; into the high byte instead of writing 0 there.
        txa
        asl
        asl
        asl
        clc
        adc #32
        sta line_x0
        lda #0
        adc #0                                  ; carry-in -> high byte
        sta line_x0+1

        lda sne_table,x
        lsr
        lsr
        sta _dsc_ytmp
        lda #180
        sec
        sbc _dsc_ytmp
        sta line_y0

        ; --- advance to point i+1 -> (line_x1, line_y1) ---
        inx

        txa
        asl
        asl
        asl
        clc
        adc #32
        sta line_x1
        lda #0
        adc #0                                  ; carry-in -> high byte
        sta line_x1+1

        lda sne_table,x
        lsr
        lsr
        sta _dsc_ytmp
        lda #180
        sec
        sbc _dsc_ytmp
        sta line_y1

        lda #$0d                                ; light green
        sta line_col

        phx
        jsr draw_line
        plx

        cpx #31                                 ; 31 segments connect the 32 samples
        bne _dsc_loop
        rts

_dsc_ytmp:      .byte 0

;---------------------------------------------------------------------------------------
; print_hex_byte - render A as two hex digits via draw_petscii_string at the
; current str_row / str_col / str_color. Caller sets row/col/color first.
;---------------------------------------------------------------------------------------
hex_buf:        .byte 0, 0, 0                   ; "Xx" + null
result_hi:      .byte 0                         ; scratch for math result high bytes

print_hex_byte:
        pha
        lsr
        lsr
        lsr
        lsr
        jsr _nibble_to_char
        sta hex_buf
        pla
        and #$0F
        jsr _nibble_to_char
        sta hex_buf+1
        lda #<hex_buf
        sta str_ptr
        lda #>hex_buf
        sta str_ptr+1
        jmp draw_petscii_string

_nibble_to_char:
        cmp #10
        bcc _ntc_digit
        clc
        adc #'A' - 10
        rts
_ntc_digit:
        ora #'0'
        rts

;---------------------------------------------------------------------------------------
; WAIT_SPACEBAR - block until the spacebar is pressed (KERNAL GETIN).
;---------------------------------------------------------------------------------------
WAIT_SPACEBAR:
        jsr $FFE4
        cmp #' '
        bne WAIT_SPACEBAR
        rts

;---------------------------------------------------------------------------------------
; Title-screen text strings (PETSCII), null-terminated. All sized to fit inside
; the ~36-char safe area between the frame edges.
;---------------------------------------------------------------------------------------
title_text:        .text "E  L  I  T  E", $00
subtitle_text:     .text "MEGA65 EDITION", $00
credit1_text:      .text "ORIGINAL BY IAN BELL & DAVID BRABEN", $00     ; 35
credit2_text:      .text "C64 SOURCE BY MARK MOXON", $00                ; 24
multu_label:       .text "ELITE MULTU 100 X 50 = $", $00                ; 24
mult3_label:       .text "ELITE MULT3 -100*30 = $", $00                  ; 23
dvid4_label:       .text "ELITE DVID4 200/7 = $", $00                    ; 21
fmltu_label:       .text "ELITE FMLTU 150*100/256 = $", $00              ; 27
fmltu2_label:      .text "ELITE FMLTU2 80*SIN(8) = $", $00               ; 26
squa_label:        .text "ELITE SQUA 100 SQUARED = $", $00              ; 26
mas3_label:        .text "ELITE MAS3 100,100,100 = $", $00                ; 26
arctan_label:      .text "ELITE ARCTAN 50/100 = $", $00                   ; 23
anim_header:       .text "FMLTU2 + SNE -> ROTATING LINE", $00             ; 30
anim_prompt:       .text "PRESS SPACE TO RETURN TO BASIC", $00            ; 30
cobra_header:      .text "Front View", $00                               ; 10
cockpit_prompt:    .text "S X PITCH , . ROLL A Z SPD SP FIRE STOP", $00  ; 39
sne_label:         .text "ELITE SNE SINE TABLE FROM LODATA.BIN", $00    ; 36
prompt_text:       .text "PRESS SPACE TO RETURN TO BASIC", $00          ; 30

;---------------------------------------------------------------------------------------
; SNE - Elite's 32-byte sine lookup table, sliced straight from upstream LODATA.bin.
; LODATA loads at $0700 in the original C64 layout; SNE is at $0AC0, so file offset
; is $0AC0 - $0700 = $03C0 = 960. Length 32. The bytes are
;     int(256 * abs(sin((I / 64) * 2 * PI)) + 0.5)  for I in 0..31.
; FMLTU2 / SIN(A) in the original use this as their ground truth.
;---------------------------------------------------------------------------------------
sne_table:
        .binary "../temp_c64_elite/3-assembled-output/LODATA.bin", 960, 32

;---------------------------------------------------------------------------------------
; ACT - Elite's 32-byte arctangent lookup table, sliced from upstream LODATA.bin.
; Located at $0AE0 in the original C64 layout, immediately after SNE.
; File offset is $0AE0 - $0700 = $03E0 = 992. Length 32. Each entry is the
; angle (scaled to 0..31 = 0..pi/4) for an index t * 32 where t = P/Q.
;---------------------------------------------------------------------------------------
act_table:
        .binary "../temp_c64_elite/3-assembled-output/LODATA.bin", 992, 32

;=======================================================================================
; Cherry-picked Elite routines (pure 6502, run unchanged on 45GS02).
;=======================================================================================
        .include "elite_math.asm"
        .include "cobra.asm"
        .include "stars.asm"

;=======================================================================================
; Graphics library (copied from m65-fcm; do not edit in place - re-sync from upstream).
;=======================================================================================
        .include "graphics/fcm.asm"
        .include "graphics/ncm.asm"
        .include "graphics/ncm_scroll.asm"
        .include "graphics/text.asm"
        .include "graphics/bitmap.asm"
        .include "graphics/gradient.asm"
        .include "graphics/gradfill.asm"
        .include "graphics/rectangle.asm"
        .include "graphics/circle.asm"
        .include "graphics/ellipse.asm"
        .include "graphics/polygon.asm"
        .include "graphics/floodfill.asm"
