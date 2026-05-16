;=======================================================================================
; Status screen overlay body.
;
; Kept separate from flight_loop.asm so OVLDOCK can own the whole docked/status
; display family while the flight kernel remains resident.
;=======================================================================================

;---------------------------------------------------------------------------------------
; draw_status_screen - Status Mode screen, laid out after the original
; Commander page. Field values come from commander.asm so later market,
; equipment, hyperspace, save/load, and legal-status code update state rather
; than patching screen literals.
;---------------------------------------------------------------------------------------

STATUS_LEFT      = 18
STATUS_RIGHT     = 301
STATUS_TOP       = 11                  ; extra title padding; PETSCII rows are 8px
STATUS_BOTTOM    = 188
STATUS_HEADER_Y  = 33

draw_status_screen:
        lda #0
        sta cb_visible_page
        sta cb_draw_page
        lda #`CHAR_DATA
        sta bitmap_draw_bank
        jsr init_bitmap                 ; erase cockpit/status text cells
        lda #0
        jsr clear_bitmap

        DD_HLINE STATUS_LEFT, STATUS_RIGHT, STATUS_TOP, DASH_FRAME_COL
        DD_HLINE STATUS_LEFT, STATUS_RIGHT, STATUS_HEADER_Y, DASH_FRAME_COL
        DD_HLINE STATUS_LEFT, STATUS_RIGHT, STATUS_BOTTOM, DASH_FRAME_COL
        DD_VLINE STATUS_LEFT, STATUS_TOP, STATUS_BOTTOM, DASH_FRAME_COL
        DD_VLINE STATUS_RIGHT, STATUS_TOP, STATUS_BOTTOM, DASH_FRAME_COL

        DRAWSTR status_title_prefix,    2, 12, $01
        DRAWSTR commander_name,         2, 22, $01
        DRAWSTR status_present_label,   5,  4, $01
        DRAWSTR status_colon_text,      5, 27, $01
        DRAWSTR current_system_name,    5, 28, $01
        DRAWSTR status_hyper_label,     6,  4, $01
        DRAWSTR status_colon_text,      6, 27, $01
        DRAWSTR hyperspace_system_name, 6, 28, $01
        DRAWSTR status_condition_label, 7,  4, $01
        DRAWSTR status_colon_text,      7, 27, $01
        jsr draw_status_condition
        DRAWSTR status_fuel_label,      8,  4, $01
        jsr draw_status_fuel
        DRAWSTR status_cash_label,      9,  4, $01
        jsr draw_status_cash
        DRAWSTR status_legal_label,    10,  4, $01
        jsr draw_status_legal
        DRAWSTR status_rating_label,   11,  4, $01
        jsr draw_status_rating
        DRAWSTR status_equipment_text, 13,  4, $01
        jsr draw_status_equipment
        rts

draw_status_condition:
        ldx commander_condition
        cpx #4
        bcc +
        ldx #COND_DOCKED
+
        lda condition_text_lo,x
        sta str_ptr
        lda condition_text_hi,x
        sta str_ptr+1
        lda #7
        sta str_row
        lda #28
        sta str_col
        lda condition_color,x
        sta str_color
        sta status_condition_color
        jsr draw_petscii_string

        lda #'*'
        ldx #7
        ldy #35
        ldz status_condition_color
        jmp draw_petscii

draw_status_fuel:
        lda commander_fuel_tenths
        ldx #0
_dsf_tens_loop:
        cmp #10
        bcc _dsf_have_digits
        sec
        sbc #10
        inx
        jmp _dsf_tens_loop
_dsf_have_digits:
        sta status_fuel_remainder
        txa
        clc
        adc #$30
        ldx #8
        ldy #9
        ldz #$01
        jsr draw_petscii

        lda #$2e                        ; '.'
        ldx #8
        ldy #10
        ldz #$01
        jsr draw_petscii

        lda status_fuel_remainder
        clc
        adc #$30
        ldx #8
        ldy #11
        ldz #$01
        jsr draw_petscii

        DRAWSTR status_light_years_suffix, 8, 12, $01
        rts

; Self-contained cash formatter for OVLSTAT. Prints commander_cash_tenths
; (16-bit value in tenths-of-credit) as "DDDD.D Cr" at row 9 col 13. The
; overlay shares its window with OVLDOCK so the market_draw_tenths helper
; isn't reachable from here; we extract the digits ourselves.
draw_status_cash:
        ; --- Divide commander_cash_tenths by 10 ---
        ; quot = 0; while value >= 10: value -= 10; quot++
        ; Leaves value (0..9) = remainder, quot = integer credits.
        lda commander_cash_tenths
        sta status_cash_val_lo
        lda commander_cash_tenths+1
        sta status_cash_val_hi
        lda #0
        sta status_cash_int_lo
        sta status_cash_int_hi
_dsc_div10:
        sec
        lda status_cash_val_lo
        sbc #10
        sta status_cash_tmp
        lda status_cash_val_hi
        sbc #0
        bcc _dsc_div_done               ; underflow -> stop
        sta status_cash_val_hi
        lda status_cash_tmp
        sta status_cash_val_lo
        inc status_cash_int_lo
        bne _dsc_div10
        inc status_cash_int_hi
        bra _dsc_div10
_dsc_div_done:
        lda status_cash_val_lo          ; remainder 0..9
        sta status_cash_rem

        ; --- Extract thousands digit ---
        lda #0
        sta status_cash_digit
_dsc_thou:
        sec
        lda status_cash_int_lo
        sbc #<1000
        sta status_cash_tmp
        lda status_cash_int_hi
        sbc #>1000
        bcc _dsc_thou_done
        sta status_cash_int_hi
        lda status_cash_tmp
        sta status_cash_int_lo
        inc status_cash_digit
        bra _dsc_thou
_dsc_thou_done:
        lda status_cash_digit
        sta status_cash_d0

        ; --- Hundreds ---
        lda #0
        sta status_cash_digit
_dsc_hund:
        sec
        lda status_cash_int_lo
        sbc #100
        sta status_cash_tmp
        lda status_cash_int_hi
        sbc #0
        bcc _dsc_hund_done
        sta status_cash_int_hi
        lda status_cash_tmp
        sta status_cash_int_lo
        inc status_cash_digit
        bra _dsc_hund
_dsc_hund_done:
        lda status_cash_digit
        sta status_cash_d1

        ; --- Tens ---
        lda #0
        sta status_cash_digit
_dsc_tens:
        lda status_cash_int_lo
        sec
        sbc #10
        bcc _dsc_tens_done
        sta status_cash_int_lo
        inc status_cash_digit
        bra _dsc_tens
_dsc_tens_done:
        lda status_cash_digit
        sta status_cash_d2

        ; --- Units = whatever's left in int_lo (0..9) ---
        lda status_cash_int_lo
        sta status_cash_d3

        ; --- Print the four digits at row 9, cols 13..16 (no zero suppress;
        ; "0100.0 Cr" for the Jameson default) ---
        lda status_cash_d0
        clc
        adc #'0'
        ldx #9
        ldy #13
        ldz #$01
        jsr draw_petscii

        lda status_cash_d1
        clc
        adc #'0'
        ldx #9
        ldy #14
        ldz #$01
        jsr draw_petscii

        lda status_cash_d2
        clc
        adc #'0'
        ldx #9
        ldy #15
        ldz #$01
        jsr draw_petscii

        lda status_cash_d3
        clc
        adc #'0'
        ldx #9
        ldy #16
        ldz #$01
        jsr draw_petscii

        ; '.', remainder digit, ' Cr'
        lda #'.'
        ldx #9
        ldy #17
        ldz #$01
        jsr draw_petscii

        lda status_cash_rem
        clc
        adc #'0'
        ldx #9
        ldy #18
        ldz #$01
        jsr draw_petscii

        lda #' '
        ldx #9
        ldy #19
        ldz #$01
        jsr draw_petscii

        lda #'C'
        ldx #9
        ldy #20
        ldz #$01
        jsr draw_petscii

        lda #'r'
        ldx #9
        ldy #21
        ldz #$01
        jmp draw_petscii

draw_status_legal:
        ldx commander_legal_status
        cpx #3
        bcc +
        ldx #LEGAL_CLEAN
+
        lda legal_text_lo,x
        sta str_ptr
        lda legal_text_hi,x
        sta str_ptr+1
        lda #10
        sta str_row
        lda #18
        sta str_col
        lda #$01
        sta str_color
        jmp draw_petscii_string

draw_status_rating:
        ldx commander_rating
        cpx #RATING_ELITE+1
        bcc +
        ldx #RATING_HARMLESS
+
        lda rating_text_lo,x
        sta str_ptr
        lda rating_text_hi,x
        sta str_ptr+1
        lda #11
        sta str_row
        lda #12
        sta str_col
        lda #$01
        sta str_color
        jmp draw_petscii_string

draw_status_equipment:
        lda #14
        sta status_equipment_row

        lda commander_equipment_flags
        and #EQUIP_FRONT_PULSE
        beq _dse_cargo
        lda #<equip_front_pulse_text
        sta str_ptr
        lda #>equip_front_pulse_text
        sta str_ptr+1
        jsr draw_status_equipment_line
_dse_cargo:
        lda commander_equipment_flags
        and #EQUIP_LARGE_CARGO
        beq _dse_ecm
        lda #<equip_large_cargo_text
        sta str_ptr
        lda #>equip_large_cargo_text
        sta str_ptr+1
        jsr draw_status_equipment_line
_dse_ecm:
        lda commander_equipment_flags
        and #EQUIP_ECM
        beq _dse_pulse
        lda #<equip_ecm_text
        sta str_ptr
        lda #>equip_ecm_text
        sta str_ptr+1
        jsr draw_status_equipment_line
_dse_pulse:
        lda commander_equipment_flags
        and #EQUIP_EXTRA_PULSE
        beq _dse_beam
        lda #<equip_extra_pulse_text
        sta str_ptr
        lda #>equip_extra_pulse_text
        sta str_ptr+1
        jsr draw_status_equipment_line
_dse_beam:
        lda commander_equipment_flags
        and #EQUIP_EXTRA_BEAM
        beq _dse_scoops
        lda #<equip_extra_beam_text
        sta str_ptr
        lda #>equip_extra_beam_text
        sta str_ptr+1
        jsr draw_status_equipment_line
_dse_scoops:
        lda commander_equipment_flags
        and #EQUIP_FUEL_SCOOPS
        beq _dse_done
        lda #<equip_fuel_scoops_text
        sta str_ptr
        lda #>equip_fuel_scoops_text
        sta str_ptr+1
        jsr draw_status_equipment_line
_dse_done:
        rts

draw_status_equipment_line:
        lda status_equipment_row
        sta str_row
        lda #11
        sta str_col
        lda #$01
        sta str_color
        jsr draw_petscii_string
        inc status_equipment_row
        rts

;---------------------------------------------------------------------------------------
; Strings and pointer tables consumed only by the status page. They sit
; AFTER the code under the STATUS_SCREEN_CODE guard so they only assemble
; into the overlay that actually wants to draw the status page.
;---------------------------------------------------------------------------------------
status_title_prefix:       .text "COMMANDER ", $00
status_colon_text:         .text ":", $00
status_present_label:      .text "Present System", $00
status_hyper_label:        .text "Hyperspace System", $00
status_condition_label:    .text "Condition", $00
status_fuel_label:         .text "Fuel:", $00
status_cash_label:         .text "Cash:     ", $00
status_legal_label:        .text "Legal Status: ", $00
status_rating_label:       .text "Rating: ", $00
status_equipment_text:     .text "EQUIPMENT:", $00

condition_docked_text:     .text "Docked", $00
condition_green_text:      .text "Green", $00
condition_yellow_text:     .text "Yellow", $00
condition_red_text:        .text "Red", $00

legal_clean_text:          .text "Clean", $00
legal_offender_text:       .text "Offender", $00
legal_fugitive_text:       .text "Fugitive", $00

rating_harmless_text:      .text "Harmless", $00
rating_mostly_text:        .text "Mostly Harmless", $00
rating_poor_text:          .text "Poor", $00
rating_average_text:       .text "Average", $00
rating_above_text:         .text "Above Average", $00
rating_competent_text:     .text "Competent", $00
rating_dangerous_text:     .text "Dangerous", $00
rating_deadly_text:        .text "Deadly", $00
rating_elite_text:         .text "Elite", $00

equip_front_pulse_text:    .text "Front Pulse Laser", $00
equip_large_cargo_text:    .text "Large Cargo Bay", $00
equip_ecm_text:            .text "E.C.M.System", $00
equip_extra_pulse_text:    .text "Extra Pulse Lasers", $00
equip_extra_beam_text:     .text "Extra Beam Lasers", $00
equip_fuel_scoops_text:    .text "Fuel Scoops", $00

; Duplicated from OVLDOCK because the status overlay shares the OVLDOCK
; window and can't reach OVLDOCK's copy.
status_light_years_suffix: .text " Light Years", $00

condition_text_lo:         .byte <condition_docked_text, <condition_green_text
                           .byte <condition_yellow_text, <condition_red_text
condition_text_hi:         .byte >condition_docked_text, >condition_green_text
                           .byte >condition_yellow_text, >condition_red_text
condition_color:           .byte $01, $0d, $07, $02

legal_text_lo:             .byte <legal_clean_text, <legal_offender_text, <legal_fugitive_text
legal_text_hi:             .byte >legal_clean_text, >legal_offender_text, >legal_fugitive_text

rating_text_lo:            .byte <rating_harmless_text, <rating_mostly_text
                           .byte <rating_poor_text, <rating_average_text
                           .byte <rating_above_text, <rating_competent_text
                           .byte <rating_dangerous_text, <rating_deadly_text
                           .byte <rating_elite_text
rating_text_hi:            .byte >rating_harmless_text, >rating_mostly_text
                           .byte >rating_poor_text, >rating_average_text
                           .byte >rating_above_text, >rating_competent_text
                           .byte >rating_dangerous_text, >rating_deadly_text
                           .byte >rating_elite_text

; Scratch storage for draw_status_cash.
status_cash_val_lo:        .byte 0
status_cash_val_hi:        .byte 0
status_cash_int_lo:        .byte 0
status_cash_int_hi:        .byte 0
status_cash_tmp:           .byte 0
status_cash_rem:           .byte 0
status_cash_digit:         .byte 0
status_cash_d0:            .byte 0
status_cash_d1:            .byte 0
status_cash_d2:            .byte 0
status_cash_d3:            .byte 0
status_equipment_row:      .byte 0
status_condition_color:    .byte 0
