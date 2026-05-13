;=======================================================================================
; OVLTRADE screens: Market Prices, Inventory, Buy Cargo, Sell Cargo, Equip Ship.
;
; Keys 7, 9, 1, 2, 3. Market generates the price/availability cache for the
; current system, inventory lists fuel + cash + cargo, buy and sell drive the
; trade UI and economy math, equip is still a static price list. Shared frame
; and u16-decimal helpers come from dock_helpers.asm included in the overlay.
;=======================================================================================


MARKET_ITEM_COUNT = 17
MARKET_TONNE_ITEM_COUNT = 13

;---------------------------------------------------------------------------------------
; Key 7: Market Prices
;---------------------------------------------------------------------------------------
draw_market_screen:
        jsr market_generate_cache
        jsr draw_docked_frame
        DRAWSTR market_title_prefix, 2, 7, $01
        DRAWSTR current_system_name, 2, 7, $01
        DRAWSTR market_title_suffix, 2, 12, $01
        jsr market_draw_headers

        lda #0
        sta market_draw_index
        lda #7
        sta market_draw_row
_dms_loop:
        jsr market_draw_one_row
        inc market_draw_index
        inc market_draw_row
        lda market_draw_index
        cmp #MARKET_ITEM_COUNT
        bcc _dms_loop
        rts

market_draw_headers:
        DRAWSTR market_header_product,  5,  3, $01
        DRAWSTR market_header_unit,     5, 14, $01
        DRAWSTR market_header_unit,     4, 19, $01
        DRAWSTR market_header_price,    5, 19, $01
        DRAWSTR market_header_quantity, 4, 25, $01
        DRAWSTR market_header_for_sale, 5, 25, $01
        rts

market_generate_cache:
        lda current_system_index
        cmp market_cached_system
        bne _mgc_regen
        rts

_mgc_regen:
        sta market_cached_system

        lda current_system_seed+1
        eor current_system_seed+3
        eor current_system_seed+5
        sta market_random

        lda #0
        sta market_gen_index
        sta market_gen_offset

_mgc_loop:
        ldx market_gen_offset
        lda market_table+1,x
        sta market_factor_unit
        and #$1f
        sta em_Q
        lda current_economy
        sta em_P
        jsr elite_multu
        lda em_P
        sta market_econ_factor

        ldx market_gen_offset
        lda market_random
        and market_table+3,x
        sta market_rand_masked
        clc
        adc market_table,x
        sta market_base_plus_rand

        lda market_factor_unit
        bmi _mgc_price_negative
        lda market_base_plus_rand
        clc
        adc market_econ_factor
        jmp _mgc_store_price
_mgc_price_negative:
        lda market_base_plus_rand
        sec
        sbc market_econ_factor

_mgc_store_price:
        sta market_price_raw
        lda #0
        sta market_price_hi_tmp
        lda market_price_raw
        asl a
        rol market_price_hi_tmp
        asl a
        rol market_price_hi_tmp
        ldy market_gen_index
        sta market_price_lo,y
        lda market_price_hi_tmp
        sta market_price_hi,y

        ldx market_gen_offset
        lda market_rand_masked
        clc
        adc market_table+2,x
        sta market_avail_raw

        lda market_factor_unit
        bmi _mgc_avail_negative
        lda market_avail_raw
        sec
        sbc market_econ_factor
        jmp _mgc_clip_avail
_mgc_avail_negative:
        lda market_avail_raw
        clc
        adc market_econ_factor

_mgc_clip_avail:
        bpl +
        lda #0
+
        and #$3f
        ldy market_gen_index
        sta market_availability,y

        inc market_gen_index
        lda market_gen_offset
        clc
        adc #4
        sta market_gen_offset
        cmp #(MARKET_ITEM_COUNT * 4)
        bcc _mgc_loop
        rts

market_draw_one_row:
        ldx market_draw_index
        lda market_name_lo,x
        sta str_ptr
        lda market_name_hi,x
        sta str_ptr+1
        lda market_draw_row
        sta str_row
        lda #3
        sta str_col
        lda #$01
        sta str_color
        jsr draw_petscii_string

        ldx market_draw_index
        txa
        asl a
        asl a
        tax
        lda market_table+1,x
        sta market_factor_unit

        lda market_draw_row
        sta market_unit_row
        lda #16
        sta market_unit_col
        jsr market_draw_unit_at_col

        ldx market_draw_index
        lda market_price_lo,x
        sta market_tenths_lo
        lda market_price_hi,x
        sta market_tenths_hi
        lda market_draw_row
        sta market_price_row
        jsr market_draw_price_tenths

        ldx market_draw_index
        lda market_availability,x
        bne _mdor_quantity
        lda #'-'
        ldx market_draw_row
        ldy #27
        ldz #$01
        jmp draw_petscii

_mdor_quantity:
        sta data_u16_value_lo
        lda #0
        sta data_u16_value_hi
        lda market_draw_row
        sta data_u16_row
        lda #26
        sta data_u16_col
        jsr data_draw_u16_decimal

        lda market_draw_row
        sta market_unit_row
        lda data_u16_col
        sta market_unit_col
        jmp market_draw_unit_at_col

market_draw_unit_at_col:
        lda market_factor_unit
        and #$60
        beq _mduc_tonnes
        cmp #$20
        beq _mduc_kilos

        lda #'g'
        ldx market_unit_row
        ldy market_unit_col
        ldz #$01
        jmp draw_petscii

_mduc_kilos:
        lda #'k'
        ldx market_unit_row
        ldy market_unit_col
        ldz #$01
        jsr draw_petscii
        lda #'g'
        ldx market_unit_row
        ldy market_unit_col
        iny
        ldz #$01
        jmp draw_petscii

_mduc_tonnes:
        lda #'t'
        ldx market_unit_row
        ldy market_unit_col
       ldz #$01
        jmp draw_petscii

market_draw_price_tenths:
        ; Align the tenths digit under the C in PRICE. 3.6 starts one
        ; column later than 20.0, while 100.0 starts one column earlier.
        lda market_tenths_hi
        cmp #3
        bcc _mdpt_under_1000
        bne _mdpt_three_digits
        lda market_tenths_lo
        cmp #232                        ; 1000 tenths = 100.0
        bcs _mdpt_three_digits
_mdpt_under_1000:
        lda market_tenths_hi
        bne _mdpt_two_digits
        lda market_tenths_lo
        cmp #100                        ; 100 tenths = 10.0
        bcs _mdpt_two_digits
        lda #20
        sta market_price_col
        jmp market_draw_tenths
_mdpt_two_digits:
        lda #19
        sta market_price_col
        jmp market_draw_tenths
_mdpt_three_digits:
        lda #18
        sta market_price_col
        jmp market_draw_tenths

market_draw_tenths:
        lda #0
        sta market_integer_lo
        sta market_integer_hi

_mdt_div_loop:
        lda market_tenths_lo
        sec
        sbc #10
        sta market_tenths_tmp_lo
        lda market_tenths_hi
        sbc #0
        bcc _mdt_have_digits
        sta market_tenths_hi
        lda market_tenths_tmp_lo
        sta market_tenths_lo
        inc market_integer_lo
        bne _mdt_div_loop
        inc market_integer_hi
        jmp _mdt_div_loop

_mdt_have_digits:
        lda market_integer_lo
        sta data_u16_value_lo
        lda market_integer_hi
        sta data_u16_value_hi
        lda market_price_row
        sta data_u16_row
        lda market_price_col
        sta data_u16_col
        jsr data_draw_u16_decimal

        lda #'.'
        ldx market_price_row
        ldy data_u16_col
        ldz #$01
        jsr draw_petscii
        inc data_u16_col

        lda market_tenths_lo
        clc
        adc #'0'
        ldx market_price_row
        ldy data_u16_col
        ldz #$01
        jmp draw_petscii

;---------------------------------------------------------------------------------------
; Key 9: Inventory
;---------------------------------------------------------------------------------------
draw_inventory_screen:
        jsr draw_docked_frame
        DRAWSTR inventory_title, 2, 14, $01
        DRAWSTR inv_fuel_label,  5,  3, $01
        jsr draw_inventory_fuel
        DRAWSTR inv_cash_label,  6,  3, $01
        jsr draw_inventory_cash
        jsr draw_inventory_cargo
        rts

draw_inventory_fuel:
        lda commander_fuel_tenths
        ldx #0
_dif_tens_loop:
        cmp #10
        bcc _dif_have_digits
        sec
        sbc #10
        inx
        jmp _dif_tens_loop
_dif_have_digits:
        sta inventory_fuel_remainder
        txa
        clc
        adc #'0'
        ldx #5
        ldy #8
        ldz #$01
        jsr draw_petscii

        lda #'.'
        ldx #5
        ldy #9
        ldz #$01
        jsr draw_petscii

        lda inventory_fuel_remainder
        clc
        adc #'0'
        ldx #5
        ldy #10
        ldz #$01
        jsr draw_petscii

        DRAWSTR status_light_years_suffix, 5, 11, $01
        rts

draw_inventory_cash:
        lda commander_cash_tenths
        sta market_tenths_lo
        lda commander_cash_tenths+1
        sta market_tenths_hi
        lda #6
        sta market_price_row
        lda #13
        sta market_price_col
        jsr market_draw_tenths

        lda #<data_cr_suffix
        sta str_ptr
        lda #>data_cr_suffix
        sta str_ptr+1
        lda #6
        sta str_row
        lda data_u16_col
        clc
        adc #1
        sta str_col
        lda #$01
        sta str_color
        jmp draw_petscii_string

draw_inventory_cargo:
        lda #0
        sta inventory_cargo_index
        lda #8
        sta inventory_cargo_row
_dic_loop:
        ldx inventory_cargo_index
        lda commander_cargo,x
        beq _dic_next
        jsr draw_inventory_cargo_row
        inc inventory_cargo_row
        lda inventory_cargo_row
        cmp #23
        bcs _dic_done
_dic_next:
        inc inventory_cargo_index
        lda inventory_cargo_index
        cmp #MARKET_ITEM_COUNT
        bcc _dic_loop
_dic_done:
        rts

draw_inventory_cargo_row:
        ldx inventory_cargo_index
        lda market_name_lo,x
        sta str_ptr
        lda market_name_hi,x
        sta str_ptr+1
        lda inventory_cargo_row
        sta str_row
        lda #3
        sta str_col
        lda #$01
        sta str_color
        jsr draw_petscii_string

        ldx inventory_cargo_index
        lda commander_cargo,x
        sta data_u16_value_lo
        lda #0
        sta data_u16_value_hi
        lda inventory_cargo_row
        sta data_u16_row
        lda #25
        sta data_u16_col
        jsr data_draw_u16_decimal

        ldx inventory_cargo_index
        txa
        asl a
        asl a
        tax
        lda market_table+1,x
        sta market_factor_unit
        lda inventory_cargo_row
        sta market_unit_row
        lda data_u16_col
        sta market_unit_col
        jmp market_draw_unit_at_col

;---------------------------------------------------------------------------------------
; Key 1: Buy Cargo
;---------------------------------------------------------------------------------------
draw_buy_screen:
        jsr market_generate_cache
        jsr trade_flush_key
        jsr trade_draw_buy_frame
        lda #0
        sta trade_item_index
        sta trade_abort_buy
        lda #6
        sta trade_buy_row
_dbs_loop:
        lda trade_item_index
        cmp #MARKET_ITEM_COUNT
        bcs _dbs_done
        lda trade_buy_row
        cmp #20
        bcc _dbs_draw_item
        jsr trade_draw_buy_frame
        lda #6
        sta trade_buy_row
_dbs_draw_item:
        jsr trade_draw_buy_item
        ldx trade_item_index
        lda market_availability,x
        beq _dbs_clear_next
        jsr trade_draw_buy_prompt
        lda #0
        sta trade_quantity_mode
        jsr trade_read_quantity
        lda trade_abort_buy
        bne _dbs_done
        bcc _dbs_clear_next
        lda trade_quantity
        beq _dbs_show_cash
        jsr trade_buy_quantity
_dbs_show_cash:
        jsr trade_show_buy_cash
        jsr trade_delay_cash
_dbs_clear_next:
        jsr trade_clear_buy_footer
        inc trade_buy_row
_dbs_next:
        inc trade_item_index
        jmp _dbs_loop
_dbs_done:
        jmp draw_inventory_screen

;---------------------------------------------------------------------------------------
; Key 2: Sell Cargo
;---------------------------------------------------------------------------------------
draw_sell_screen:
        jsr market_generate_cache
        jsr trade_flush_key
        lda #0
        sta trade_item_index
        sta trade_seen_cargo
        sta trade_abort_buy
_dss_loop:
        lda trade_item_index
        cmp #MARKET_ITEM_COUNT
        bcs _dss_done
        ldx trade_item_index
        lda commander_cargo,x
        beq _dss_next
        inc trade_seen_cargo
        jsr trade_draw_sell_item
        lda #1
        sta trade_quantity_mode
        jsr trade_read_quantity
        lda trade_abort_buy
        bne _dss_inventory
        bcc _dss_next
        lda trade_quantity
        beq _dss_show_cash
        jsr trade_sell_quantity
_dss_show_cash:
        jsr trade_show_buy_cash
        jsr trade_delay_cash
_dss_next:
        inc trade_item_index
        jmp _dss_loop
_dss_done:
        lda trade_seen_cargo
        bne _dss_inventory
        jsr draw_docked_frame
        DRAWSTR sell_title, 2, 13, $01
        DRAWSTR sell_no_cargo, 8,  3, $01
        jsr trade_wait_key
_dss_inventory:
        jmp draw_inventory_screen

trade_draw_buy_frame:
        jsr draw_docked_box
        DRAWSTR market_header_product,  4,  3, $01
        DRAWSTR market_header_unit,     4, 14, $01
        DRAWSTR market_header_unit,     3, 19, $01
        DRAWSTR market_header_price,    4, 19, $01
        DRAWSTR market_header_quantity, 3, 25, $01
        DRAWSTR market_header_for_sale, 4, 25, $01
        rts

trade_draw_buy_item:
        lda trade_item_index
        sta market_draw_index
        lda trade_buy_row
        sta market_draw_row
        jmp market_draw_one_row

trade_draw_sell_item:
        jsr draw_docked_frame
        DRAWSTR sell_title, 2, 13, $01
        lda trade_item_index
        sta inventory_cargo_index
        lda #6
        sta inventory_cargo_row
        jsr draw_inventory_cargo_row
        jmp trade_draw_sell_prompt

trade_draw_buy_prompt:
        DRAWSTR buy_prompt_prefix, 20, 3, $01
        jsr trade_draw_item_name_at_prompt
        lda #'/'
        ldx #20
        ldy trade_prompt_unit_col
        ldz #$01
        jsr draw_petscii
        jsr trade_load_item_unit
        lda #20
        sta market_unit_row
        lda trade_prompt_unit_col
        inc a
        sta market_unit_col
        jsr market_draw_unit_at_col
        lda #'?'
        ldx #20
        ldy trade_prompt_unit_col
        iny
        iny
        iny
        iny
        ldz #$01
        jsr draw_petscii
        lda #3
        sta trade_prompt_input_col
        rts

trade_draw_sell_prompt:
        DRAWSTR sell_prompt_prefix, 20, 3, $01
        jsr trade_draw_item_name_at_sell_prompt
        lda #'/'
        ldx #20
        ldy trade_prompt_unit_col
        ldz #$01
        jsr draw_petscii
        jsr trade_load_item_unit
        lda #20
        sta market_unit_row
        lda trade_prompt_unit_col
        inc a
        sta market_unit_col
        jsr market_draw_unit_at_col
        lda #'?'
        ldx #20
        ldy trade_prompt_unit_col
        iny
        iny
        iny
        iny
        ldz #$01
        jsr draw_petscii
        lda #3
        sta trade_prompt_input_col
        rts

trade_draw_item_name_at_prompt:
        ldx trade_item_index
        lda market_name_lo,x
        sta str_ptr
        lda market_name_hi,x
        sta str_ptr+1
        lda #20
        sta str_row
        lda #15
        sta str_col
        lda #$01
        sta str_color
        jsr draw_petscii_string
        jsr strlen_at_str_ptr
        clc
        adc #15
        sta trade_prompt_unit_col
        rts

trade_draw_item_name_at_sell_prompt:
        ldx trade_item_index
        lda market_name_lo,x
        sta str_ptr
        lda market_name_hi,x
        sta str_ptr+1
        lda #20
        sta str_row
        lda #8
        sta str_col
        lda #$01
        sta str_color
        jsr draw_petscii_string
        jsr strlen_at_str_ptr
        clc
        adc #8
        sta trade_prompt_unit_col
        rts

trade_load_item_unit:
        ldx trade_item_index
        txa
        asl a
        asl a
        tax
        lda market_table+1,x
        sta market_factor_unit
        rts

trade_flush_key:
        lda #0
        sta $d610
        rts

trade_wait_key:
        jsr wait_vblank
        lda $d610
        beq trade_wait_key
        sta trade_key
        lda #0
        sta $d610
        lda trade_key
        rts

trade_read_quantity:
        lda #0
        sta trade_quantity
        sta trade_input_len
        sta trade_digit_buffer
        sta trade_digit_buffer+1
        lda trade_prompt_input_col
        sta trade_input_col
_trq_loop:
        jsr trade_wait_key
        cmp #$0d                        ; RETURN accepts the typed quantity.
        beq _trq_accept
        cmp #' '                         ; SPACE skips the current commodity.
        beq _trq_skip
        cmp #$14                        ; MEGA65 INS/DEL exits buy mode.
        beq _trq_abort
        cmp #'0'
        bcc _trq_loop
        cmp #('9' + 1)
        bcs _trq_loop
        ldx trade_input_len
        cpx #2                          ; enough for the 20t default bay.
        bcs _trq_loop
        sec
        sbc #'0'
        sta trade_candidate_digit
        lda trade_quantity_mode
        beq _trq_validate_buy
        jsr trade_validate_sell_candidate
        jmp _trq_validated
_trq_validate_buy:
        jsr trade_validate_candidate_quantity
_trq_validated:
        bcc _trq_bad_quantity
        lda trade_candidate_digit
        ldx trade_input_len
        sta trade_digit_buffer,x
        clc
        adc #'0'
        ldx #21
        ldy trade_input_col
        ldz #$04
        jsr draw_petscii
        inc trade_input_col
        inc trade_input_len
        jmp _trq_loop
_trq_bad_quantity:
        jsr trade_show_input_error
        jmp _trq_loop
_trq_accept:
        lda trade_input_len
        beq _trq_skip
        lda trade_digit_buffer
        sta trade_quantity
        lda trade_input_len
        cmp #1
        beq _trq_have_quantity
        lda trade_digit_buffer
        asl a
        sta trade_quantity              ; first digit * 2
        asl a
        asl a                           ; first digit * 8
        clc
        adc trade_quantity              ; first digit * 10
        clc
        adc trade_digit_buffer+1
        sta trade_quantity
_trq_have_quantity:
        sec
        rts
_trq_skip:
        clc
        rts
_trq_abort:
        lda #1
        sta trade_abort_buy
        clc
        rts

trade_validate_candidate_quantity:
        lda trade_candidate_digit
        sta trade_candidate_quantity
        lda trade_input_len
        beq _tvcq_compare
        lda trade_digit_buffer
        asl a
        sta trade_candidate_quantity     ; first digit * 2
        asl a
        asl a                            ; first digit * 8
        clc
        adc trade_candidate_quantity     ; first digit * 10
        clc
        adc trade_candidate_digit
        sta trade_candidate_quantity
_tvcq_compare:
        ldx trade_item_index
        lda market_availability,x
        cmp trade_candidate_quantity
        bcc _tvcq_bad_quantity
        jsr trade_candidate_fits_cargo
        bcc _tvcq_bad_cargo
        jsr trade_candidate_fits_cash
        bcc _tvcq_bad_cash
        sec
        rts
_tvcq_bad_quantity:
        lda #<trade_quantity_error
        sta trade_error_ptr
        lda #>trade_quantity_error
        sta trade_error_ptr+1
        clc
        rts
_tvcq_bad_cargo:
        lda #<trade_cargo_error
        sta trade_error_ptr
        lda #>trade_cargo_error
        sta trade_error_ptr+1
        clc
        rts
_tvcq_bad_cash:
        lda #<trade_cash_error
        sta trade_error_ptr
        lda #>trade_cash_error
        sta trade_error_ptr+1
        clc
        rts

trade_validate_sell_candidate:
        lda trade_candidate_digit
        sta trade_candidate_quantity
        lda trade_input_len
        beq _tvsc_compare
        lda trade_digit_buffer
        asl a
        sta trade_candidate_quantity     ; first digit * 2
        asl a
        asl a                            ; first digit * 8
        clc
        adc trade_candidate_quantity     ; first digit * 10
        clc
        adc trade_candidate_digit
        sta trade_candidate_quantity
_tvsc_compare:
        ldx trade_item_index
        lda commander_cargo,x
        cmp trade_candidate_quantity
        bcc _tvsc_bad_quantity
        sec
        rts
_tvsc_bad_quantity:
        lda #<trade_quantity_error
        sta trade_error_ptr
        lda #>trade_quantity_error
        sta trade_error_ptr+1
        clc
        rts

trade_candidate_fits_cargo:
        ldx trade_item_index
        cpx #MARKET_TONNE_ITEM_COUNT
        bcs _tcfcg_special

        jsr trade_compute_cargo_used
        lda trade_cargo_used
        clc
        adc trade_candidate_quantity
        bcs _tcfcg_no
        cmp commander_cargo_capacity
        beq _tcfcg_yes
        bcc _tcfcg_yes
        bcs _tcfcg_no

_tcfcg_special:
        lda commander_cargo,x
        clc
        adc trade_candidate_quantity
        bcs _tcfcg_no
        cmp #200                        ; Upstream tnpr rejects special cargo at >= 200.
        bcc _tcfcg_yes
_tcfcg_no:
        clc
        rts
_tcfcg_yes:
        sec
        rts

trade_candidate_fits_cash:
        lda #0
        sta trade_candidate_cost_lo
        sta trade_candidate_cost_hi
        lda trade_candidate_quantity
        sta trade_candidate_count
        beq _tcfc_yes
_tcfc_loop:
        ldx trade_item_index
        lda trade_candidate_cost_lo
        clc
        adc market_price_lo,x
        sta trade_candidate_cost_lo
        lda trade_candidate_cost_hi
        adc market_price_hi,x
        sta trade_candidate_cost_hi
        bcs _tcfc_no

        lda commander_cash_tenths+1
        cmp trade_candidate_cost_hi
        bcc _tcfc_no
        bne _tcfc_continue
        lda commander_cash_tenths
        cmp trade_candidate_cost_lo
        bcc _tcfc_no
_tcfc_continue:
        dec trade_candidate_count
        bne _tcfc_loop
_tcfc_yes:
        sec
        rts
_tcfc_no:
        clc
        rts

trade_show_input_error:
        lda #1
        jsr audio_play
        lda trade_error_ptr
        sta str_ptr
        lda trade_error_ptr+1
        sta str_ptr+1
        lda #21
        sta str_row
        lda trade_input_col
        clc
        adc #1
        sta str_col
        lda #$01
        sta str_color
        jsr draw_petscii_string
        jsr trade_delay_error
        DRAWSTR trade_blank_line, 21, 3, $01
        lda #0
        sta trade_quantity
        sta trade_input_len
        sta trade_digit_buffer
        sta trade_digit_buffer+1
        lda trade_prompt_input_col
        sta trade_input_col
        rts

trade_show_buy_cash:
        lda #<inv_cash_label
        sta str_ptr
        lda #>inv_cash_label
        sta str_ptr+1
        lda #21
        sta str_row
        lda trade_input_len
        clc
        adc #4
        sta trade_cash_col
        sta str_col
        lda #$01
        sta str_color
        jsr draw_petscii_string

        lda commander_cash_tenths
        sta market_tenths_lo
        lda commander_cash_tenths+1
        sta market_tenths_hi
        lda #21
        sta market_price_row
        lda trade_cash_col
        clc
        adc #8
        sta market_price_col
        jsr market_draw_tenths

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

trade_clear_buy_footer:
        DRAWSTR trade_blank_line, 20, 3, $01
        DRAWSTR trade_blank_line, 21, 3, $01
        rts

trade_delay_cash:
        lda #75
        sta trade_delay
_tdc_loop:
        jsr wait_vblank
        dec trade_delay
        bne _tdc_loop
        rts

trade_delay_error:
        lda #35
        sta trade_delay
_tde_loop:
        jsr wait_vblank
        jsr audio_update_frame
        dec trade_delay
        bne _tde_loop
        rts

; Match upstream tnpr: Food through Minerals consume hold tonnage; Gold,
; Platinum, Gem-Stones, and Alien Items each have their own 200-unit cap.
trade_compute_cargo_used:
        lda #0
        sta trade_cargo_used
        ldx #0
_tccu_loop:
        lda trade_cargo_used
        clc
        adc commander_cargo,x
        sta trade_cargo_used
        inx
        cpx #MARKET_TONNE_ITEM_COUNT
        bcc _tccu_loop
        rts

trade_cash_can_pay:
        ldx trade_item_index
        lda commander_cash_tenths+1
        cmp market_price_hi,x
        bcc _tccp_no
        bne _tccp_yes
        lda commander_cash_tenths
        cmp market_price_lo,x
        bcc _tccp_no
_tccp_yes:
        sec
        rts
_tccp_no:
        clc
        rts

trade_subtract_price:
        ldx trade_item_index
        lda commander_cash_tenths
        sec
        sbc market_price_lo,x
        sta commander_cash_tenths
        lda commander_cash_tenths+1
        sbc market_price_hi,x
        sta commander_cash_tenths+1
        rts

trade_add_price:
        ldx trade_item_index
        lda commander_cash_tenths
        clc
        adc market_price_lo,x
        sta commander_cash_tenths
        lda commander_cash_tenths+1
        adc market_price_hi,x
        sta commander_cash_tenths+1
        rts

trade_buy_quantity:
        lda trade_quantity
        beq _tbq_done
_tbq_loop:
        jsr trade_one_unit_fits_cargo
        bcc _tbq_done
        ldx trade_item_index
        lda market_availability,x
        beq _tbq_done
        jsr trade_cash_can_pay
        bcc _tbq_done
        jsr trade_subtract_price
        ldx trade_item_index
        inc commander_cargo,x
        dec market_availability,x
        dec trade_quantity
        bne _tbq_loop
_tbq_done:
        rts

trade_one_unit_fits_cargo:
        ldx trade_item_index
        cpx #MARKET_TONNE_ITEM_COUNT
        bcs _toufc_special

        jsr trade_compute_cargo_used
        lda trade_cargo_used
        cmp commander_cargo_capacity
        bcc _toufc_yes
        clc
        rts

_toufc_special:
        lda commander_cargo,x
        cmp #199                        ; Adding one must still leave the result < 200.
        bcc _toufc_yes
        clc
        rts
_toufc_yes:
        sec
        rts

trade_sell_quantity:
        lda trade_quantity
        beq _tsq_done
_tsq_loop:
        ldx trade_item_index
        lda commander_cargo,x
        beq _tsq_done
        dec commander_cargo,x
        jsr trade_add_price
        ldx trade_item_index
        lda market_availability,x
        cmp #63
        bcs _tsq_skip_avail
        inc market_availability,x
_tsq_skip_avail:
        dec trade_quantity
        bne _tsq_loop
_tsq_done:
        rts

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
        jmp draw_inventory_screen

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
        sta market_tenths_lo
        lda equip_price_hi
        sta market_tenths_hi
        lda #4
        sta market_price_row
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
        sta market_price_col
        jmp market_draw_tenths

equip_read_item:
        jsr trade_wait_key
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
        sta trade_error_ptr
        lda #>equip_prompt
        sta trade_error_ptr+1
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
        lda #0
        sta trade_input_len
        jsr trade_show_buy_cash
        jmp trade_delay_cash
_ebs_cash:
        lda #<trade_cash_error
        sta trade_error_ptr
        lda #>trade_cash_error
        sta trade_error_ptr+1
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
        cmp #35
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
        asl a                            ; fuel costs 2.0 Cr per light year.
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
        lda #35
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
        lda trade_error_ptr
        sta str_ptr
        lda trade_error_ptr+1
        sta str_ptr+1
        lda #21
        sta str_row
        lda #3
        sta str_col
        lda #$01
        sta str_color
        jsr draw_petscii_string
        jmp trade_delay_error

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
        jmp trade_delay_error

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
; TRADE state (market + inventory + buy/sell/equip).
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

equip_max_item:     .byte 0
equip_selected_item:.byte 0
equip_price_lo:     .byte 0
equip_price_hi:     .byte 0

market_name_lo: .byte <market_name_food, <market_name_textiles, <market_name_radio
                .byte <market_name_slaves, <market_name_liquor, <market_name_lux
                .byte <market_name_narc, <market_name_comp, <market_name_mach
                .byte <market_name_alloys, <market_name_fire, <market_name_furs
                .byte <market_name_mineral, <market_name_gold, <market_name_plat
                .byte <market_name_gems, <market_name_alien
market_name_hi: .byte >market_name_food, >market_name_textiles, >market_name_radio
                .byte >market_name_slaves, >market_name_liquor, >market_name_lux
                .byte >market_name_narc, >market_name_comp, >market_name_mach
                .byte >market_name_alloys, >market_name_fire, >market_name_furs
                .byte >market_name_mineral, >market_name_gold, >market_name_plat
                .byte >market_name_gems, >market_name_alien

; QQ23-shaped market table: base price, signed factor/unit, base quantity, mask.
; Unit bits match upstream: %00=t, %01=kg, %10=g; bit 7 signs the factor.
market_table:
        .byte 19,  130,   6, %00000001  ; Food
        .byte 20,  129,  10, %00000011  ; Textiles
        .byte 65,  131,   2, %00000111  ; Radioactives
        .byte 40,  133, 226, %00011111  ; Slaves
        .byte 83,  133, 251, %00001111  ; Liquor/Wines
        .byte 196,   8,  54, %00000011  ; Luxuries
        .byte 235,  29,   8, %01111000  ; Narcotics
        .byte 154,  14,  56, %00000011  ; Computers
        .byte 117,   6,  40, %00000111  ; Machinery
        .byte 78,    1,  17, %00011111  ; Alloys
        .byte 124,  13,  29, %00000111  ; Firearms
        .byte 176, 137, 220, %00111111  ; Furs
        .byte 32,  129,  53, %00000011  ; Minerals
        .byte 97,  161,  66, %00000111  ; Gold
        .byte 171, 162,  55, %00011111  ; Platinum
        .byte 45,  193, 250, %00001111  ; Gem-Stones
        .byte 53,   15, 192, %00000111  ; Alien Items

market_cached_system:.byte $ff
market_random:       .byte 0
market_price_lo:     .fill MARKET_ITEM_COUNT, 0
market_price_hi:     .fill MARKET_ITEM_COUNT, 0
market_availability: .fill MARKET_ITEM_COUNT, 0
market_gen_index:    .byte 0
market_gen_offset:   .byte 0
market_draw_index:   .byte 0
market_draw_row:     .byte 0
market_factor_unit:  .byte 0
market_econ_factor:  .byte 0
market_rand_masked:  .byte 0
market_base_plus_rand:.byte 0
market_price_raw:    .byte 0
market_price_hi_tmp: .byte 0
market_avail_raw:    .byte 0
market_unit_row:     .byte 0
market_unit_col:     .byte 0
market_tenths_lo:    .byte 0
market_tenths_hi:    .byte 0
market_tenths_tmp_lo:.byte 0
market_integer_lo:   .byte 0
market_integer_hi:   .byte 0
market_price_row:    .byte 0
market_price_col:    .byte 0
inventory_fuel_remainder:.byte 0
inventory_cargo_index:.byte 0
inventory_cargo_row: .byte 0
trade_item_index:    .byte 0
trade_quantity:      .byte 0
trade_cargo_used:    .byte 0
trade_key:           .byte 0
trade_seen_cargo:    .byte 0
trade_prompt_unit_col:.byte 0
trade_prompt_input_col:.byte 0
trade_input_col:     .byte 0
trade_input_len:     .byte 0
trade_digit_buffer:  .byte 0, 0
trade_abort_buy:     .byte 0
trade_delay:         .byte 0
trade_buy_row:       .byte 0
trade_cash_col:      .byte 0
trade_candidate_digit:.byte 0
trade_candidate_quantity:.byte 0
trade_candidate_count:.byte 0
trade_candidate_cost_lo:.byte 0
trade_candidate_cost_hi:.byte 0
trade_error_ptr:     .word 0
trade_quantity_mode: .byte 0            ; 0 = buy validation, 1 = sell validation.
