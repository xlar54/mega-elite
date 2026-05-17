;=======================================================================================
; OVLEQUIP screen: Equip Ship.
;
; Split out from OVLTRADE so the market/buy/sell overlay no longer sits against
; the top of the overlay window. Leaving Equip Ship jumps through the resident
; show_inventory_screen wrapper, which reloads OVLTRADE before drawing Inventory.
;=======================================================================================

;---------------------------------------------------------------------------------------
; Key 3: Equip Ship
;---------------------------------------------------------------------------------------
draw_equip_screen:
        jsr draw_docked_frame
        DRAWSTR equip_title, 2, 13, $01
        jsr equip_compute_max_item

        DRAWSTR equip_row_1,  4,  4, $01
        jsr equip_draw_fuel_price
        lda equip_max_item
        cmp #2
        bcc _des_prompt
        DRAWSTR equip_row_2,  5,  4, $01
        lda equip_max_item
        cmp #3
        bcc _des_prompt
        DRAWSTR equip_row_3,  6,  4, $01
        lda equip_max_item
        cmp #4
        bcc _des_prompt
        DRAWSTR equip_row_4,  7,  4, $01
        lda equip_max_item
        cmp #5
        bcc _des_prompt
        DRAWSTR equip_row_5,  8,  4, $01
        lda equip_max_item
        cmp #6
        bcc _des_prompt
        DRAWSTR equip_row_6,  9,  4, $01
        lda equip_max_item
        cmp #7
        bcc _des_prompt
        DRAWSTR equip_row_7, 10,  4, $01
_des_prompt:
        DRAWSTR equip_prompt, 20,  3, $01
        jsr equip_read_item
        bcc _des_exit
        jsr equip_buy_selected
        jmp draw_equip_screen
_des_exit:
        jmp show_inventory_screen


equip_compute_max_item:
        lda current_tech_level
        clc
        adc #3                          ; upstream EQSHP: tech + 3 items available.
        cmp #7
        bcc _ecmi_store
        lda #7
_ecmi_store:
        sta equip_max_item
        rts


equip_draw_fuel_price:
        lda #1
        sta equip_selected_item
        jsr equip_get_price
        lda equip_price_lo
        sta equip_tenths_lo
        lda equip_price_hi
        sta equip_tenths_hi
        lda #4
        sta equip_price_row
        lda equip_price_hi
        bne _edfp_two_digits
        lda equip_price_lo
        cmp #100
        bcs _edfp_two_digits
        lda #30
        bra _edfp_draw
_edfp_two_digits:
        lda #29
_edfp_draw:
        sta equip_price_col
        jmp equip_draw_tenths


equip_read_item:
        jsr equip_wait_key
        cmp #$0d
        beq _eri_cancel
        cmp #' '
        beq _eri_cancel
        cmp #$14                        ; MEGA65 INS/DEL leaves Equip Ship.
        beq _eri_cancel
        cmp #'1'
        bcc _eri_bad
        cmp #('7' + 1)
        bcs _eri_bad
        sec
        sbc #'0'
        sta equip_selected_item
        cmp equip_max_item
        bcc _eri_ok
        beq _eri_ok
_eri_bad:
        lda #<equip_prompt
        sta equip_error_ptr
        lda #>equip_prompt
        sta equip_error_ptr+1
        jsr equip_show_error
        jmp draw_equip_screen
_eri_ok:
        sec
        rts
_eri_cancel:
        clc
        rts


equip_buy_selected:
        jsr equip_check_present
        bcs _ebs_present
        jsr equip_get_price
        jsr equip_cash_can_pay
        bcc _ebs_cash
        jsr equip_subtract_price
        jsr equip_apply_selected
        jsr equip_show_cash
        jmp equip_delay_cash
_ebs_cash:
        lda #<trade_cash_error
        sta equip_error_ptr
        lda #>trade_cash_error
        sta equip_error_ptr+1
        jmp equip_show_error
_ebs_present:
        jmp equip_show_present


equip_check_present:
        lda equip_selected_item
        cmp #2
        bne _ecp_cargo
        lda commander_missiles
        cmp #4
        bcs _ecp_yes
        clc
        rts
_ecp_cargo:
        cmp #3
        bne _ecp_ecm
        lda commander_cargo_capacity
        cmp #COMMANDER_CARGO_LARGE_CAPACITY
        bcs _ecp_yes
        clc
        rts
_ecp_ecm:
        cmp #4
        bne _ecp_pulse
        lda commander_equipment_flags
        and #EQUIP_ECM
        bne _ecp_yes
        clc
        rts
_ecp_pulse:
        cmp #5
        bne _ecp_beam
        lda commander_equipment_flags
        and #EQUIP_EXTRA_PULSE
        bne _ecp_yes
        clc
        rts
_ecp_beam:
        cmp #6
        bne _ecp_scoops
        lda commander_equipment_flags
        and #EQUIP_EXTRA_BEAM
        bne _ecp_yes
        clc
        rts
_ecp_scoops:
        cmp #7
        bne _ecp_no
        lda commander_equipment_flags
        and #EQUIP_FUEL_SCOOPS
        bne _ecp_yes
_ecp_no:
        clc
        rts
_ecp_yes:
        sec
        rts


equip_get_price:
        lda equip_selected_item
        cmp #1
        bne _egp_table
        lda #70
        sec
        sbc commander_fuel_tenths
        bcs _egp_fuel_ok
        lda #0
_egp_fuel_ok:
        asl a                           ; fuel costs 2.0 Cr per light year.
        sta equip_price_lo
        lda #0
        rol a
        sta equip_price_hi
        rts
_egp_table:
        sec
        sbc #2
        asl a
        tax
        lda equip_price_table,x
        sta equip_price_lo
        lda equip_price_table+1,x
        sta equip_price_hi
        rts


equip_cash_can_pay:
        lda commander_cash_tenths+1
        cmp equip_price_hi
        bcc _eccp_no
        bne _eccp_yes
        lda commander_cash_tenths
        cmp equip_price_lo
        bcc _eccp_no
_eccp_yes:
        sec
        rts
_eccp_no:
        clc
        rts


equip_subtract_price:
        lda commander_cash_tenths
        sec
        sbc equip_price_lo
        sta commander_cash_tenths
        lda commander_cash_tenths+1
        sbc equip_price_hi
        sta commander_cash_tenths+1
        rts


equip_apply_selected:
        lda equip_selected_item
        cmp #1
        bne _eas_missile
        lda #70
        sta commander_fuel_tenths
        rts
_eas_missile:
        cmp #2
        bne _eas_cargo
        inc commander_missiles
        rts
_eas_cargo:
        cmp #3
        bne _eas_ecm
        lda #COMMANDER_CARGO_LARGE_CAPACITY
        sta commander_cargo_capacity
        lda commander_equipment_flags
        ora #EQUIP_LARGE_CARGO
        sta commander_equipment_flags
        rts
_eas_ecm:
        cmp #4
        bne _eas_pulse
        lda commander_equipment_flags
        ora #EQUIP_ECM
        sta commander_equipment_flags
        rts
_eas_pulse:
        cmp #5
        bne _eas_beam
        lda commander_equipment_flags
        ora #EQUIP_EXTRA_PULSE
        sta commander_equipment_flags
        rts
_eas_beam:
        cmp #6
        bne _eas_scoops
        lda commander_equipment_flags
        ora #EQUIP_EXTRA_BEAM
        sta commander_equipment_flags
        rts
_eas_scoops:
        lda commander_equipment_flags
        ora #EQUIP_FUEL_SCOOPS
        sta commander_equipment_flags
        rts


equip_show_error:
        lda #1
        jsr audio_play
        lda equip_error_ptr
        sta str_ptr
        lda equip_error_ptr+1
        sta str_ptr+1
        lda #21
        sta str_row
        lda #3
        sta str_col
        lda #$01
        sta str_color
        jsr draw_petscii_string
        jmp equip_delay_error


equip_show_present:
        lda #1
        jsr audio_play
        jsr equip_load_name_ptr
        lda #21
        sta str_row
        lda #3
        sta str_col
        lda #$01
        sta str_color
        jsr draw_petscii_string
        jsr strlen_at_str_ptr
        clc
        adc #3
        sta str_col
        lda #<equip_present_suffix
        sta str_ptr
        lda #>equip_present_suffix
        sta str_ptr+1
        lda #21
        sta str_row
        lda #$01
        sta str_color
        jsr draw_petscii_string
        jmp equip_delay_error


equip_show_cash:
        DRAWSTR inv_cash_label, 21, 4, $01
        lda commander_cash_tenths
        sta equip_tenths_lo
        lda commander_cash_tenths+1
        sta equip_tenths_hi
        lda #21
        sta equip_price_row
        lda #12
        sta equip_price_col
        jsr equip_draw_tenths

        lda #<data_cr_suffix
        sta str_ptr
        lda #>data_cr_suffix
        sta str_ptr+1
        lda #21
        sta str_row
        lda data_u16_col
        clc
        adc #1
        sta str_col
        lda #$01
        sta str_color
        jmp draw_petscii_string


equip_draw_tenths:
        lda #0
        sta data_u16_value_lo
        sta data_u16_value_hi

_edt_div_loop:
        lda equip_tenths_lo
        sec
        sbc #10
        sta equip_tenths_tmp_lo
        lda equip_tenths_hi
        sbc #0
        bcc _edt_have_digits
        sta equip_tenths_hi
        lda equip_tenths_tmp_lo
        sta equip_tenths_lo
        inc data_u16_value_lo
        bne _edt_div_loop
        inc data_u16_value_hi
        bra _edt_div_loop

_edt_have_digits:
        lda equip_price_row
        sta data_u16_row
        lda equip_price_col
        sta data_u16_col
        jsr data_draw_u16_decimal

        lda #'.'
        ldx equip_price_row
        ldy data_u16_col
        ldz #$01
        jsr draw_petscii
        inc data_u16_col

        lda equip_tenths_lo
        clc
        adc #'0'
        ldx equip_price_row
        ldy data_u16_col
        ldz #$01
        jmp draw_petscii


equip_wait_key:
        jsr wait_vblank
        lda $d610
        beq equip_wait_key
        sta equip_key
        lda #0
        sta $d610
        lda equip_key
        rts


equip_delay_cash:
        lda #75
        sta equip_delay
_edc_loop:
        jsr wait_vblank
        dec equip_delay
        bne _edc_loop
        rts


equip_delay_error:
        lda #35
        sta equip_delay
_ede_loop:
        jsr wait_vblank
        jsr audio_update_frame
        dec equip_delay
        bne _ede_loop
        rts


equip_load_name_ptr:
        lda equip_selected_item
        sec
        sbc #1
        asl a
        tax
        lda equip_name_table,x
        sta str_ptr
        lda equip_name_table+1,x
        sta str_ptr+1
        rts


;---------------------------------------------------------------------------------------
; Equip state.
;---------------------------------------------------------------------------------------
equip_price_table:
        .word 300                       ; 2 Missile
        .word 4000                      ; 3 Large Cargo Bay
        .word 6000                      ; 4 E.C.M. System
        .word 4000                      ; 5 Extra Pulse Lasers
        .word 10000                     ; 6 Extra Beam Lasers
        .word 5250                      ; 7 Fuel Scoops

equip_name_table:
        .word equip_name_fuel
        .word equip_name_missile
        .word equip_name_cargo
        .word equip_name_ecm
        .word equip_name_pulse
        .word equip_name_beam
        .word equip_name_scoops

equip_max_item:        .byte 0
equip_selected_item:   .byte 0
equip_price_lo:        .byte 0
equip_price_hi:        .byte 0
equip_tenths_lo:       .byte 0
equip_tenths_hi:       .byte 0
equip_tenths_tmp_lo:   .byte 0
equip_price_row:       .byte 0
equip_price_col:       .byte 0
equip_key:             .byte 0
equip_delay:           .byte 0
equip_error_ptr:       .word 0
