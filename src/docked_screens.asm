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

draw_docked_frame:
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
        DD_HLINE DOCK_LEFT, DOCK_RIGHT, DOCK_HEADER_Y, DASH_FRAME_COL
        rts

;---------------------------------------------------------------------------------------
; Key 5: Short Range Chart
;---------------------------------------------------------------------------------------
draw_local_chart:
        jsr draw_docked_frame
        DRAWSTR local_chart_title, 2, 8, $01

        ; First-pass local chart matching the Lave neighbourhood reference.
        ; The fuel circle is drawn at a fixed high-power chart centre, as in
        ; upstream TT126.
        lda #104
        sta gal_chart_cx
        lda #0
        sta gal_chart_cx+1
        lda #92
        sta gal_chart_cy
        lda commander_fuel_tenths
        sta gal_chart_radius
        jsr gal_chart_draw_fuel_circle

        lda #16
        sta gal_chart_cross_size
        jsr gal_chart_draw_cross

        DRAWSTR local_lave,     10, 15, $01
        DRAWSTR local_diso,     11, 10, $01
        DRAWSTR local_leesti,   13, 11, $01
        DRAWSTR local_riedquat, 12,  5, $01
        DRAWSTR local_orerve,   16, 11, $01
        DRAWSTR local_uszaa,     6,  6, $01
        DRAWSTR local_orvere,    4,  8, $01
        DRAWSTR local_reorte,    6, 15, $01
        DRAWSTR local_zaonce,   14, 24, $01
        DRAWSTR local_tionisla, 15, 27, $01

        lda #$01
        sta plot_col
        jsr local_plot_points
        rts

local_plot_points:
        ; Small plus/dot markers near the labels.
        lda #58
        sta plot_x
        lda #0
        sta plot_x+1
        lda #42
        sta plot_y
        jsr local_plot_big

        lda #86
        sta plot_x
        lda #0
        sta plot_x+1
        lda #97
        sta plot_y
        jsr local_plot_big

        lda #94
        sta plot_x
        lda #0
        sta plot_x+1
        lda #124
        sta plot_y
        jsr local_plot_plus

        lda #180
        sta plot_x
        lda #0
        sta plot_x+1
        lda #125
        sta plot_y
        jsr local_plot_plus

        lda #203
        sta plot_x
        lda #0
        sta plot_x+1
        lda #140
        sta plot_y
        jmp local_plot_big

local_plot_big:
        jsr plot_pixel
        inc plot_x
        jsr plot_pixel
        inc plot_y
        jsr plot_pixel
        dec plot_x
        jmp plot_pixel

local_plot_plus:
        jsr plot_pixel
        inc plot_x
        jsr plot_pixel
        dec plot_x
        dec plot_x
        jsr plot_pixel
        inc plot_x
        inc plot_y
        jsr plot_pixel
        dec plot_y
        dec plot_y
        jmp plot_pixel

;---------------------------------------------------------------------------------------
; Key 6: System Data
;---------------------------------------------------------------------------------------
draw_system_data_screen:
        jsr draw_docked_frame
        DRAWSTR data_title_prefix, 2, 11, $01
        DRAWSTR current_system_name, 2, 19, $01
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
        DRAWSTR data_desc_1,       19,  3, $01
        DRAWSTR data_desc_2,       20,  3, $01
        DRAWSTR data_desc_3,       21,  3, $01
        rts

draw_data_economy:
        ldx current_economy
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
        ldx current_government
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
        lda current_tech_level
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
        lda current_population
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
        lda current_system_seed+4
        bmi _dds_alien
        DRAWSTR data_species_human, 13, 3, $01
        rts
_dds_alien:
        DRAWSTR data_species_alien, 13, 3, $01
        rts

draw_data_productivity:
        lda current_productivity_lo
        sta data_u16_value_lo
        lda current_productivity_hi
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
        lda current_radius_lo
        sta data_u16_value_lo
        lda current_radius_hi
        sta data_u16_value_hi
        lda #17
        sta data_u16_row
        lda #20
        sta data_u16_col
        jsr data_draw_u16_decimal
        lda #<data_km_suffix
        ldx #>data_km_suffix
        jmp data_draw_suffix_at_cursor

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
        DRAWSTR market_header_1,     4, 3, $01
        DRAWSTR market_header_2,     5, 3, $01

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
        lda #18
        sta market_price_col
        jsr market_draw_tenths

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
        jsr draw_docked_frame
        DRAWSTR market_header_1,  3, 3, $01
        DRAWSTR market_header_2,  4, 3, $01
        DRAWSTR buy_row_food,     6, 3, $01
        DRAWSTR buy_prompt_food, 20, 3, $01
        rts

;---------------------------------------------------------------------------------------
; Key 2: Sell Cargo
;---------------------------------------------------------------------------------------
draw_sell_screen:
        jsr draw_docked_frame
        DRAWSTR sell_title, 2, 13, $01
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
local_lave:        .text "Lave", $00
local_diso:        .text "Diso", $00
local_leesti:      .text "Leesti", $00
local_riedquat:    .text "Riedquat", $00
local_orerve:      .text "Orerve", $00
local_uszaa:       .text "Uszaa", $00
local_orvere:      .text "Orvere", $00
local_reorte:      .text "Reorte", $00
local_zaonce:      .text "Zaonce", $00
local_tionisla:    .text "Tionisla", $00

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
market_header_1:     .text "PRODUCT      UNIT  UNIT   QUANTITY", $00
market_header_2:     .text "                  PRICE  FOR SALE", $00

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

buy_row_food:        .text "Food          t     3.6     16t", $00
buy_prompt_food:     .text "Quantity Of Food/t ?", $00

sell_title:          .text "SELL CARGO", $00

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
