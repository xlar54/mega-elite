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
        lda #$01
        sta str_color
        jmp draw_c000_petscii_string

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

draw_status_cash:
        lda commander_cash_tenths
        sta market_tenths_lo
        lda commander_cash_tenths+1
        sta market_tenths_hi
        lda #9
        sta market_price_row
        lda #13
        sta market_price_col
        jsr market_draw_tenths

        lda #<data_cr_suffix
        sta str_ptr
        lda #>data_cr_suffix
        sta str_ptr+1
        lda #9
        sta str_row
        lda data_u16_col
        clc
        adc #1
        sta str_col
        lda #$01
        sta str_color
        jmp draw_c000_petscii_string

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
        jmp draw_c000_petscii_string

draw_status_rating:
        ldx commander_rating
        cpx #1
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
        jmp draw_c000_petscii_string

draw_status_equipment:
        lda commander_equipment_flags
        and #EQUIP_FRONT_PULSE
        beq _dse_done
        DRAWSTR equip_front_pulse_text, 14, 11, $01
_dse_done:
        rts
