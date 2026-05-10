;=======================================================================================
; c000_bank.asm - resident code/data mapped under the old ROM window
;
; The MEGA65 can load the main PRG into underlying bank-0 RAM above $C000, but
; the 16-bit CPU view normally sees ROM/I/O there. MAP exposes the 8K
; $C000-$DFFF block long enough to call routines in this bank, then restores the
; normal unmapped view so $D000-$DFFF is I/O again.
;
; Rules for code in the mapped bank:
; - No VIC/CIA/SID/MEGA65 register access while mapped; $D000-$DFFF is RAM.
; - Keep wrappers below $C000. Only the called routines/data live at $C000+.
; - Return through a wrapper that unmaps before normal rendering/input/audio.
; - Good candidates: pure game logic, generators, lookup tables, formatting.
; - Bad candidates: bitmap drawing, sound, keyboard/joystick, raster waits.
;=======================================================================================

;---------------------------------------------------------------------------------------
; c000_map_in / c000_map_out
;
; MAPH bit 6 maps the 8K block $C000-$DFFF. Offset 0 keeps it pointed at the
; underlying bank-0 RAM loaded by the main PRG. This is intentionally paired:
; map in, call pure code, map out before touching any $D000 I/O.
;---------------------------------------------------------------------------------------
c000_map_in:
        lda #$00                        ; MAPL unused
        tax
        tay                             ; MAPH offset low = 0
        ldz #$40                        ; MAPH bit 6: map $C000-$DFFF
        map
        eom
        rts

c000_map_out:
        lda #$00                        ; restore unmapped 16-bit CPU view
        tax
        tay
        ldz #$00
        map
        eom
        rts

;---------------------------------------------------------------------------------------
; c000_call_canary
;
; Startup proof that bytes linked at $C000+ were loaded and can execute when
; mapped. If this works, c000_canary_result becomes $C3.
;---------------------------------------------------------------------------------------
c000_call_canary:
        jsr c000_map_in
        jsr c000_ram_canary
        jsr c000_map_out
        rts

;---------------------------------------------------------------------------------------
; draw_c000_petscii_string
;
; String data may now live in the mapped $C000-$DFFF bank. The text renderer is
; safe to run while mapped because it only writes linear screen/color RAM and
; does not touch VIC/CIA/SID/MEGA65 registers in $D000-$DFFF.
;---------------------------------------------------------------------------------------
draw_c000_petscii_string:
        jsr c000_map_in
        jsr draw_petscii_string
        jsr c000_map_out
        rts

;---------------------------------------------------------------------------------------
; c000_strlen
;
; Return A = length of the null-terminated string at str_ptr. This is needed
; when low-bank code must inspect high-bank string data without leaving
; $C000-$DFFF mapped across keyboard/audio/rendering work.
;---------------------------------------------------------------------------------------
c000_strlen:
        jsr c000_map_in
        lda str_ptr
        sta STR_ZP
        lda str_ptr+1
        sta STR_ZP+1
        ldy #0
_csl_loop:
        lda (STR_ZP),y
        beq _csl_done
        iny
        bne _csl_loop
_csl_done:
        sty c000_string_len
        jsr c000_map_out
        lda c000_string_len
        rts

c000_string_len:
        .byte 0

;=======================================================================================
; Start of mapped resident bank. Keep this after all normal resident code.
;=======================================================================================
        * = $C100

c000_ram_canary:
        lda c000_canary_byte
        eor #$FF
        sta c000_canary_result
        rts

c000_canary_byte:
        .byte $3C

;---------------------------------------------------------------------------------------
; Title/chart static text.
;---------------------------------------------------------------------------------------
elite_banner:      .text "---- E L I T E ----", $00
load_cmdr_text:    .text "Load New Commander (Y/N)?", $00
copyright_text:    .text "(C) D.Braben & I.Bell 1985", $00
cobra_header:      .text "Front View", $00
gal_chart_title:   .text "GALACTIC CHART   1", $00
gal_chart_distance_label:.text "Distance:", $00

; Upstream cpl digram table for procedural system names.
gal_name_pairs:
        .text "ALLEXEGEZACEBISOUSESARMAINDIREA?ERATENBERALAVETIEDORQUANTEISRION"

;---------------------------------------------------------------------------------------
; Cockpit / flight static text.
;---------------------------------------------------------------------------------------
fs_lbl: .text "FS", $00
as_lbl: .text "AS", $00
fu_lbl: .text "FU", $00
ct_lbl: .text "CT", $00
lt_lbl: .text "LT", $00
al_lbl: .text "AL", $00
sp_lbl: .text "SP", $00
rl_lbl: .text "RL", $00
dc_lbl: .text "DC", $00
e1_lbl: .text "1", $00
e2_lbl: .text "2", $00
e3_lbl: .text "3", $00
e4_lbl: .text "4", $00
elite_dash_lbl: .text "ELITE", $00

front_view_text:     .text "Front View", $00
right_view_text:     .text "Right View", $00
rear_view_text:      .text "Rear View ", $00
left_view_text:      .text "Left View ", $00
death_game_over_text:.text "GAME OVER", $00

hyperspace_label_text:
        .text "HYPERSPACE -", $00
hyperspace_count_blank_text:
        .text "   ", $00
hyperspace_blank_text:
        .text "                                     ", $00

;---------------------------------------------------------------------------------------
; Commander/status static text pool. Live commander/system fields stay in low RAM.
;---------------------------------------------------------------------------------------
status_title_prefix:       .text "COMMANDER ", $00
status_colon_text:         .text ":", $00
status_present_label:      .text "Present System", $00
status_hyper_label:        .text "Hyperspace System", $00
status_condition_label:    .text "Condition", $00
status_fuel_label:         .text "Fuel:", $00
status_light_years_suffix: .text " Light Years", $00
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

equip_front_pulse_text:    .text "Front Pulse Laser", $00

;---------------------------------------------------------------------------------------
; Docked-screen static text pool.
;
; Pointer tables that low-bank code indexes stay in the low bank; the strings
; themselves live here and are read through draw_c000_petscii_string.
;---------------------------------------------------------------------------------------
local_chart_title: .text "SHORT RANGE CHART", $00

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

;---------------------------------------------------------------------------------------
; Original C64 title music data. The low-bank title player fetches this while the
; $C000-$DFFF RAM window is mapped, then immediately unmaps before touching SID.
;---------------------------------------------------------------------------------------
title_theme_musicstart:
        .binary "../temp_c64_elite/1-source-files/music/gma/C.THEME.bin"
