;=======================================================================================
; Docked screens: first-pass pages for the original key layout.
;
; These are intentionally screen-first. The interaction and economy math will
; replace the static rows incrementally, but wiring each docked key to a proper
; full-screen page keeps the game flow close to upstream TT102/BAY.
;=======================================================================================

DOCK_LEFT      = 18
DOCK_RIGHT     = 301
DOCK_TOP       = 11
DOCK_BOTTOM    = 188
DOCK_HEADER_Y  = 31
MARKET_ITEM_COUNT = 17
MARKET_TONNE_ITEM_COUNT = 13
LOCAL_CHART_CX = 104
LOCAL_CHART_CY = 90
LOCAL_CHART_SYSTEM_X_RANGE = 20
LOCAL_CHART_SYSTEM_Y_RANGE = 38
LOCAL_CHART_CURSOR_X_POS = 38
LOCAL_CHART_CURSOR_X_NEG = 230
LOCAL_CHART_CURSOR_Y_POS = 38
LOCAL_CHART_CURSOR_Y_NEG = 220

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

;---------------------------------------------------------------------------------------
; Key 5: Short Range Chart
;---------------------------------------------------------------------------------------
draw_local_chart:
        jsr draw_docked_frame
        DRAWSTR local_chart_title, 2, 8, $01

        ; Upstream TT126: the local chart fuel circle is fixed at (104,90),
        ; radius = fuel in tenths of a light year, with 16-pixel crosshairs.
        lda #LOCAL_CHART_CX
        sta gal_chart_cx
        lda #0
        sta gal_chart_cx+1
        lda #LOCAL_CHART_CY
        sta gal_chart_cy
        lda commander_fuel_tenths
        sta gal_chart_radius
        jsr gal_chart_draw_fuel_circle

        lda #16
        sta gal_chart_cross_size
        jsr gal_chart_draw_cross

        jsr local_chart_draw_systems
        jsr local_chart_draw_cursor
        rts

local_chart_draw_cursor:
        ; Upstream TT105: draw the selected-system crosshair only when its
        ; galactic QQ9/QQ10 position is inside the local chart window. Do not
        ; clamp it to screen margins; outside the local window it is invisible.
        lda chart_cursor_x
        sec
        sbc current_system_x
        cmp #LOCAL_CHART_CURSOR_X_POS
        bcc _lcd_x_visible
        cmp #LOCAL_CHART_CURSOR_X_NEG
        bcc _lcd_hidden
_lcd_x_visible:
        asl a
        asl a
        clc
        adc #LOCAL_CHART_CX
        sta gal_chart_cx
        lda #0
        sta gal_chart_cx+1

        lda chart_cursor_y
        sec
        sbc current_system_y
        cmp #LOCAL_CHART_CURSOR_Y_POS
        bcc _lcd_y_visible
        cmp #LOCAL_CHART_CURSOR_Y_NEG
        bcc _lcd_hidden
_lcd_y_visible:
        asl a
        clc
        adc #LOCAL_CHART_CY
        sta gal_chart_cy

        lda #8
        sta gal_chart_cross_size
        jmp local_chart_draw_cross
_lcd_hidden:
        rts

local_chart_draw_systems:
        lda #0
        ldx #24
_lcds_clear_rows:
        sta local_label_rows,x
        dex
        bpl _lcds_clear_rows

        jsr galaxy_copy_seed0_to_selected
        lda #0
        sta local_chart_counter

_lcds_loop:
        jsr local_chart_consider_system
        jsr galaxy_twist4_selected
        inc local_chart_counter
        bne _lcds_loop
        rts

local_chart_consider_system:
        lda gal_selected_seed+3
        sec
        sbc current_system_x
        sta local_dx
        bcs _lccs_x_abs_ready
        eor #$FF
        clc
        adc #1
_lccs_x_abs_ready:
        cmp #LOCAL_CHART_SYSTEM_X_RANGE
        bcs _lccs_done

        lda gal_selected_seed+1
        sec
        sbc current_system_y
        sta local_dy
        bcs _lccs_y_abs_ready
        eor #$FF
        clc
        adc #1
_lccs_y_abs_ready:
        cmp #LOCAL_CHART_SYSTEM_Y_RANGE
        bcs _lccs_done

        ; Screen position: x = 104 + signed_dx*4, y = 90 + signed_dy*2.
        lda local_dx
        asl a
        asl a
        clc
        adc #LOCAL_CHART_CX
        sta local_screen_x

        lda local_dy
        asl a
        clc
        adc #LOCAL_CHART_CY
        sta local_screen_y

        jsr local_chart_draw_body
        jmp local_chart_maybe_label
_lccs_done:
        rts

local_chart_draw_body:
        lda local_screen_x
        sta circ_cx
        lda #0
        sta circ_cx+1
        lda local_screen_y
        sta circ_cy

        ; Upstream TT23 derives a small body radius from seed bits and carry,
        ; giving visible filled circles of roughly 2-4 pixels. Use two stable
        ; seed bits and clamp the high case to 4.
        lda gal_selected_seed+5
        and #3
        clc
        adc #2
        cmp #5
        bcc +
        lda #4
+
        sta circ_r
        lda #$01
        sta circ_col
        lda #0
        sta circ_grad
        sec
        jmp draw_circle

local_chart_maybe_label:
        lda local_screen_y
        lsr a
        lsr a
        lsr a
        tay
        cpy #3
        bcc _lcml_done
        cpy #25
        bcs _lcml_done

        sty local_label_row
        lda local_label_rows,y
        beq _lcml_use_row

        iny
        cpy #25
        bcs _lcml_try_above_from_bottom
        lda local_label_rows,y
        beq _lcml_use_row

_lcml_try_above_from_bottom:
        ldy local_label_row
        dey
        cpy #3
        bcc _lcml_done
        lda local_label_rows,y
        bne _lcml_done

_lcml_use_row:
        lda #$FF
        sta local_label_rows,y
        sty local_label_row

        lda #<local_chart_name_buf
        sta GAL_NAME_ZP
        lda #>local_chart_name_buf
        sta GAL_NAME_ZP+1
        jsr galaxy_build_selected_name

        lda local_screen_x
        lsr a
        lsr a
        lsr a
        clc
        adc #1
        sta str_col
        lda local_label_row
        sta str_row
        lda #<local_chart_name_buf
        sta str_ptr
        lda #>local_chart_name_buf
        sta str_ptr+1
        lda #$01
        sta str_color
        jmp draw_petscii_string
_lcml_done:
        rts

local_chart_draw_cross:
        ; TT15 on the Short-range Chart uses zero indent and does not clamp to
        ; the long-chart bottom line, so the cursor can reach the full local
        ; chart window.
        sec
        lda gal_chart_cx
        sbc gal_chart_cross_size
        sta line_x0
        lda gal_chart_cx+1
        sbc #0
        sta line_x0+1

        clc
        lda gal_chart_cx
        adc gal_chart_cross_size
        sta line_x1
        lda gal_chart_cx+1
        adc #0
        sta line_x1+1

        lda gal_chart_cy
        sta line_y0
        sta line_y1
        lda #$01
        sta line_col
        jsr draw_line

        lda gal_chart_cx
        sta line_x0
        sta line_x1
        lda gal_chart_cx+1
        sta line_x0+1
        sta line_x1+1

        sec
        lda gal_chart_cy
        sbc gal_chart_cross_size
        bcs +
        lda #0
+
        sta line_y0

        clc
        lda gal_chart_cy
        adc gal_chart_cross_size
        bcc +
        lda #199
+
        cmp #200
        bcc +
        lda #199
+
        sta line_y1
        lda #$01
        sta line_col
        jmp draw_line

;---------------------------------------------------------------------------------------
; Key 6: System Data
;---------------------------------------------------------------------------------------
draw_system_data_screen:
        jsr galaxy_select_hyperspace_nearest_cursor
        jsr draw_docked_frame
        DRAWSTR data_title_prefix, 2, 11, $01
        DRAWSTR hyperspace_system_name, 2, 19, $01
        DRAWSTR data_economy_label,       5,  3, $01
        jsr draw_data_economy
        DRAWSTR data_government_label,    7,  3, $01
        jsr draw_data_government
        DRAWSTR data_tech_label,          9,  3, $01
        jsr draw_data_tech
        DRAWSTR data_population_label,   11,  3, $01
        jsr draw_data_population
        jsr draw_data_species
        DRAWSTR data_productivity_label, 15,  3, $01
        jsr draw_data_productivity
        DRAWSTR data_radius_label,       17,  3, $01
        jsr draw_data_radius
        jmp draw_data_description

draw_data_economy:
        ldx hyperspace_economy
        cpx #8
        bcc +
        ldx #0
+
        lda data_economy_lo,x
        sta str_ptr
        lda data_economy_hi,x
        sta str_ptr+1
        lda #5
        sta str_row
        lda #11
        sta str_col
        lda #$01
        sta str_color
        jmp draw_petscii_string

draw_data_government:
        ldx hyperspace_government
        cpx #8
        bcc +
        ldx #0
+
        lda data_government_lo,x
        sta str_ptr
        lda data_government_hi,x
        sta str_ptr+1
        lda #7
        sta str_row
        lda #14
        sta str_col
        lda #$01
        sta str_color
        jmp draw_petscii_string

draw_data_tech:
        lda hyperspace_tech_level
        clc
        adc #1                         ; Elite stores tech level as 0..14, displays 1..15.
        sta data_u16_value_lo
        lda #0
        sta data_u16_value_hi
        lda #9
        sta data_u16_row
        lda #15
        sta data_u16_col
        jmp data_draw_u16_decimal

draw_data_population:
        lda hyperspace_population
        ldx #0
_ddp_tens:
        cmp #10
        bcc _ddp_have_digits
        sec
        sbc #10
        inx
        jmp _ddp_tens
_ddp_have_digits:
        sta data_pop_remainder
        txa
        clc
        adc #'0'
        ldx #11
        ldy #14
        ldz #$01
        jsr draw_petscii

        lda #'.'
        ldx #11
        ldy #15
        ldz #$01
        jsr draw_petscii

        lda data_pop_remainder
        clc
        adc #'0'
        ldx #11
        ldy #16
        ldz #$01
        jsr draw_petscii

        DRAWSTR data_billion_suffix, 11, 18, $01
        rts

draw_data_species:
        lda hyperspace_system_seed+4
        bmi _dds_alien
        DRAWSTR data_species_human, 13, 3, $01
        rts
_dds_alien:
        DRAWSTR data_species_alien, 13, 3, $01
        rts

draw_data_productivity:
        lda hyperspace_productivity_lo
        sta data_u16_value_lo
        lda hyperspace_productivity_hi
        sta data_u16_value_hi
        lda #15
        sta data_u16_row
        lda #24
        sta data_u16_col
        jsr data_draw_u16_decimal
        lda #<data_m_cr_suffix
        ldx #>data_m_cr_suffix
        jmp data_draw_suffix_at_cursor

draw_data_radius:
        lda hyperspace_radius_lo
        sta data_u16_value_lo
        lda hyperspace_radius_hi
        sta data_u16_value_hi
        lda #17
        sta data_u16_row
        lda #20
        sta data_u16_col
        jsr data_draw_u16_decimal
        lda #<data_km_suffix
        ldx #>data_km_suffix
        jmp data_draw_suffix_at_cursor

draw_data_description:
        lda hyperspace_system_index
        cmp #7                          ; Lave's generated description is still fixed.
        bne _ddd_pending
        DRAWSTR data_desc_1, 19, 3, $01
        DRAWSTR data_desc_2, 20, 3, $01
        DRAWSTR data_desc_3, 21, 3, $01
        rts
_ddd_pending:
        DRAWSTR data_desc_pending, 19, 3, $01
        rts

data_draw_suffix_at_cursor:
        sta str_ptr
        stx str_ptr+1
        lda data_u16_row
        sta str_row
        lda data_u16_col
        sta str_col
        lda #$01
        sta str_color
        jmp draw_petscii_string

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
_dss_loop:
        lda trade_item_index
        cmp #MARKET_ITEM_COUNT
        bcs _dss_done
        ldx trade_item_index
        lda commander_cargo,x
        beq _dss_next
        inc trade_seen_cargo
        jsr trade_draw_sell_item
        jsr trade_wait_key
        and #$5f
        cmp #'Y'
        bne _dss_next
        jsr trade_sell_all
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
        DRAWSTR sell_prompt_suffix, 20, 27, $01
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
        ldy #0
_tdin_len:
        lda (STR_ZP),y
        beq _tdin_have_len
        iny
        jmp _tdin_len
_tdin_have_len:
        tya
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
        jmp draw_petscii_string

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
        jsr trade_validate_candidate_quantity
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

trade_sell_all:
        ldx trade_item_index
        lda commander_cargo,x
        sta trade_quantity
        lda #0
        sta commander_cargo,x
_tsa_loop:
        lda trade_quantity
        beq _tsa_done
        jsr trade_add_price
        ldx trade_item_index
        lda market_availability,x
        cmp #63
        bcs _tsa_skip_avail
        inc market_availability,x
_tsa_skip_avail:
        dec trade_quantity
        jmp _tsa_loop
_tsa_done:
        rts

;---------------------------------------------------------------------------------------
; Key 3: Equip Ship
;---------------------------------------------------------------------------------------
draw_equip_screen:
        jsr draw_docked_frame
        DRAWSTR equip_title, 2, 13, $01
        DRAWSTR equip_row_1,  4,  4, $01
        DRAWSTR equip_row_2,  5,  4, $01
        DRAWSTR equip_row_3,  6,  4, $01
        DRAWSTR equip_row_4,  7,  4, $01
        DRAWSTR equip_row_5,  8,  4, $01
        DRAWSTR equip_row_6,  9,  4, $01
        DRAWSTR equip_row_7, 10,  4, $01
        DRAWSTR equip_prompt, 20,  3, $01
        rts

local_chart_title: .text "SHORT RANGE CHART", $00
local_chart_name_buf: .fill SYSTEM_NAME_BYTES, 0
local_label_rows: .fill 25, 0
local_chart_counter:.byte 0
local_dx:          .byte 0
local_dy:          .byte 0
local_screen_x:    .byte 0
local_screen_y:    .byte 0
local_label_row:   .byte 0

data_title_prefix:       .text "DATA ON ", $00
data_economy_label:      .text "Economy:", $00
data_government_label:   .text "Government:", $00
data_tech_label:         .text "Tech.Level:", $00
data_population_label:   .text "Population:", $00
data_productivity_label: .text "Gross Productivity: ", $00
data_radius_label:       .text "Average Radius: ", $00
data_billion_suffix:     .text "Billion", $00
data_m_cr_suffix:        .text " M CR", $00
data_cr_suffix:          .text " Cr", $00
data_km_suffix:          .text " km", $00
data_species_human:      .text "(Human Colonials)", $00
data_species_alien:      .text "(Alien Species)", $00
data_desc_1:             .text "Lave is most  famous  for  its", $00
data_desc_2:             .text "vast  rain  forests  and  the", $00
data_desc_3:             .text "Lavian tree grub.", $00
data_desc_pending:       .text "Description generation pending.", $00

data_economy_lo:   .byte <data_ec_0, <data_ec_1, <data_ec_2, <data_ec_3
                   .byte <data_ec_4, <data_ec_5, <data_ec_6, <data_ec_7
data_economy_hi:   .byte >data_ec_0, >data_ec_1, >data_ec_2, >data_ec_3
                   .byte >data_ec_4, >data_ec_5, >data_ec_6, >data_ec_7
data_government_lo:.byte <data_gov_0, <data_gov_1, <data_gov_2, <data_gov_3
                   .byte <data_gov_4, <data_gov_5, <data_gov_6, <data_gov_7
data_government_hi:.byte >data_gov_0, >data_gov_1, >data_gov_2, >data_gov_3
                   .byte >data_gov_4, >data_gov_5, >data_gov_6, >data_gov_7

data_ec_0:  .text "Rich Industrial", $00
data_ec_1:  .text "Average Industrial", $00
data_ec_2:  .text "Poor Industrial", $00
data_ec_3:  .text "Mainly Industrial", $00
data_ec_4:  .text "Mainly Agricultural", $00
data_ec_5:  .text "Rich Agricultural", $00
data_ec_6:  .text "Average Agricultural", $00
data_ec_7:  .text "Poor Agricultural", $00

data_gov_0: .text "Anarchy", $00
data_gov_1: .text "Feudal", $00
data_gov_2: .text "Multi-Government", $00
data_gov_3: .text "Dictatorship", $00
data_gov_4: .text "Communist", $00
data_gov_5: .text "Confederacy", $00
data_gov_6: .text "Democracy", $00
data_gov_7: .text "Corporate State", $00

market_title_prefix: .text "Lave", $00
market_title_suffix: .text " MARKET PRICES", $00
market_header_product:  .text "PRODUCT", $00
market_header_unit:     .text "UNIT", $00
market_header_price:    .text "PRICE", $00
market_header_quantity: .text "QUANTITY", $00
market_header_for_sale: .text "FOR SALE", $00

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

market_name_food:     .text "Food", $00
market_name_textiles: .text "Textiles", $00
market_name_radio:    .text "Radioactives", $00
market_name_slaves:   .text "Slaves", $00
market_name_liquor:   .text "Liquor/Wines", $00
market_name_lux:      .text "Luxuries", $00
market_name_narc:     .text "Narcotics", $00
market_name_comp:     .text "Computers", $00
market_name_mach:     .text "Machinery", $00
market_name_alloys:   .text "Alloys", $00
market_name_fire:     .text "Firearms", $00
market_name_furs:     .text "Furs", $00
market_name_mineral:  .text "Minerals", $00
market_name_gold:     .text "Gold", $00
market_name_plat:     .text "Platinum", $00
market_name_gems:     .text "Gem-Stones", $00
market_name_alien:    .text "Alien Items", $00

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

inventory_title:     .text "INVENTORY", $00
inv_fuel_label:      .text "Fuel:", $00
inv_cash_label:      .text "Cash:", $00

buy_prompt_prefix:   .text "Quantity Of ", $00

sell_title:          .text "SELL CARGO", $00
sell_no_cargo:       .text "No Cargo", $00
sell_prompt_prefix:  .text "Sell ", $00
sell_prompt_suffix:  .text "? Y/N", $00
trade_blank_line:    .text "                                  ", $00
trade_quantity_error:.text "Quantity?", $00
trade_cargo_error:   .text "Cargo?", $00
trade_cash_error:    .text "Cash?", $00

equip_title:         .text "EQUIP SHIP", $00
equip_row_1:         .text "1 Fuel                    0.0", $00
equip_row_2:         .text "2 Missile                30.0", $00
equip_row_3:         .text "3 Large Cargo Bay       400.0", $00
equip_row_4:         .text "4 E.C.M.System          600.0", $00
equip_row_5:         .text "5 Extra Pulse Lasers    400.0", $00
equip_row_6:         .text "6 Extra Beam Lasers    1000.0", $00
equip_row_7:         .text "7 Fuel Scoops           525.0", $00
equip_prompt:        .text "Item?", $00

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
data_pop_remainder:  .byte 0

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
