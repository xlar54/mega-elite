;=======================================================================================
; OVLTRADE string pool.
;
; Strings referenced by trade/equip overlays. status_light_years_suffix is
; duplicated here because the inventory fuel line uses it; it also exists in
; nav_strings.asm for chart-distance, but the PRGs are linked separately so the
; duplicate label is harmless.
;=======================================================================================

.if TRADE_STRINGS_TRADE != 0

;---------------------------------------------------------------------------------------
; Market / commodity strings (keys 1, 2, 7).
;---------------------------------------------------------------------------------------
market_title_prefix:    .text "Lave", $00
market_title_suffix:    .text " MARKET PRICES", $00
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

;---------------------------------------------------------------------------------------
; Inventory.
;---------------------------------------------------------------------------------------
inventory_title:     .text "INVENTORY", $00
inv_fuel_label:      .text "Fuel:", $00
status_light_years_suffix: .text " Light Years", $00

;---------------------------------------------------------------------------------------
; Buy / Sell prompts.
;---------------------------------------------------------------------------------------
buy_prompt_prefix:   .text "Quantity Of ", $00

sell_title:          .text "SELL CARGO", $00
sell_no_cargo:       .text "No Cargo", $00
sell_prompt_prefix:  .text "Sell ", $00
trade_blank_line:    .text "                                  ", $00
trade_quantity_error:.text "Quantity?", $00
trade_cargo_error:   .text "Cargo?", $00

.endif

.if TRADE_STRINGS_COMMON != 0

;---------------------------------------------------------------------------------------
; Cash/status snippets shared by trade and equip.
;---------------------------------------------------------------------------------------
inv_cash_label:      .text "Cash:", $00
data_cr_suffix:      .text " Cr", $00
trade_cash_error:    .text "Cash?", $00

.endif

.if TRADE_STRINGS_EQUIP != 0

;---------------------------------------------------------------------------------------
; Equip Ship (key 3).
;---------------------------------------------------------------------------------------
equip_title:         .text "EQUIP SHIP", $00
equip_row_1:         .text "1 Fuel                    0.0", $00
equip_row_2:         .text "2 Missile                30.0", $00
equip_row_3:         .text "3 Large Cargo Bay       400.0", $00
equip_row_4:         .text "4 E.C.M.System          600.0", $00
equip_row_5:         .text "5 Extra Pulse Lasers    400.0", $00
equip_row_6:         .text "6 Extra Beam Lasers    1000.0", $00
equip_row_7:         .text "7 Fuel Scoops           525.0", $00
equip_prompt:        .text "Item?", $00
equip_present_suffix:.text " Present", $00
equip_name_fuel:     .text "Fuel", $00
equip_name_missile:  .text "Missile", $00
equip_name_cargo:    .text "Large Cargo Bay", $00
equip_name_ecm:      .text "E.C.M.System", $00
equip_name_pulse:    .text "Extra Pulse Lasers", $00
equip_name_beam:     .text "Extra Beam Lasers", $00
equip_name_scoops:   .text "Fuel Scoops", $00

.endif
