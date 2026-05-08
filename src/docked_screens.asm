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
        DRAWSTR data_economy,       5,  3, $01
        DRAWSTR data_government,    7,  3, $01
        DRAWSTR data_tech,          9,  3, $01
        DRAWSTR data_population,   11,  3, $01
        DRAWSTR data_species,      13,  3, $01
        DRAWSTR data_productivity, 15,  3, $01
        DRAWSTR data_radius,       17,  3, $01
        DRAWSTR data_desc_1,       19,  3, $01
        DRAWSTR data_desc_2,       20,  3, $01
        DRAWSTR data_desc_3,       21,  3, $01
        rts

;---------------------------------------------------------------------------------------
; Key 7: Market Prices
;---------------------------------------------------------------------------------------
draw_market_screen:
        jsr draw_docked_frame
        DRAWSTR market_title_prefix, 2, 7, $01
        DRAWSTR current_system_name, 2, 7, $01
        DRAWSTR market_title_suffix, 2, 12, $01
        DRAWSTR market_header_1,     4, 3, $01
        DRAWSTR market_header_2,     5, 3, $01
        DRAWSTR market_row_food,     7, 3, $01
        DRAWSTR market_row_textiles, 8, 3, $01
        DRAWSTR market_row_radio,    9, 3, $01
        DRAWSTR market_row_slaves,  10, 3, $01
        DRAWSTR market_row_liquor,  11, 3, $01
        DRAWSTR market_row_lux,     12, 3, $01
        DRAWSTR market_row_narc,    13, 3, $01
        DRAWSTR market_row_comp,    14, 3, $01
        DRAWSTR market_row_mach,    15, 3, $01
        DRAWSTR market_row_alloys,  16, 3, $01
        DRAWSTR market_row_fire,    17, 3, $01
        DRAWSTR market_row_furs,    18, 3, $01
        DRAWSTR market_row_mineral, 19, 3, $01
        DRAWSTR market_row_gold,    20, 3, $01
        DRAWSTR market_row_plat,    21, 3, $01
        DRAWSTR market_row_gems,    22, 3, $01
        DRAWSTR market_row_alien,   23, 3, $01
        rts

;---------------------------------------------------------------------------------------
; Key 9: Inventory
;---------------------------------------------------------------------------------------
draw_inventory_screen:
        jsr draw_docked_frame
        DRAWSTR inventory_title, 2, 14, $01
        DRAWSTR inv_fuel,        5,  3, $01
        DRAWSTR inv_cash,        6,  3, $01
        rts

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

data_title_prefix: .text "DATA ON ", $00
data_economy:      .text "Economy:Rich Agricultural", $00
data_government:   .text "Government:Dictatorship", $00
data_tech:         .text "Tech.Level:  5", $00
data_population:   .text "Population:2.5 Billion", $00
data_species:      .text "(Human Colonials)", $00
data_productivity: .text "Gross Productivity: 7000 M CR", $00
data_radius:       .text "Average Radius: 4116 km", $00
data_desc_1:       .text "Lave is most  famous  for  its", $00
data_desc_2:       .text "vast  rain  forests  and  the", $00
data_desc_3:       .text "Lavian tree grub.", $00

market_title_prefix: .text "Lave", $00
market_title_suffix: .text " MARKET PRICES", $00
market_header_1:     .text "PRODUCT      UNIT  UNIT   QUANTITY", $00
market_header_2:     .text "                  PRICE  FOR SALE", $00
market_row_food:     .text "Food          t     3.6     16t", $00
market_row_textiles: .text "Textiles      t     6.0     15t", $00
market_row_radio:    .text "Radioactives  t    20.0     17t", $00
market_row_slaves:   .text "Slaves        t     6.0      -", $00
market_row_liquor:   .text "Liquor/Wines  t    23.2      3t", $00
market_row_lux:      .text "Luxuries      t    94.4     28t", $00
market_row_narc:     .text "Narcotics     t    49.6     14t", $00
market_row_comp:     .text "Computers     t    89.6      -", $00
market_row_mach:     .text "Machinery     t    58.8      -", $00
market_row_alloys:   .text "Alloys        t    33.2     10t", $00
market_row_fire:     .text "Firearms      t    75.6      -", $00
market_row_furs:     .text "Furs          t    52.4     17t", $00
market_row_mineral:  .text "Minerals      t    10.8     58t", $00
market_row_gold:     .text "Gold         kg    36.8      7kg", $00
market_row_plat:     .text "Platinum     kg    64.4      9kg", $00
market_row_gems:     .text "Gem-Stones    g    16.0      8g", $00
market_row_alien:    .text "Alien Items   t    51.2      -", $00

inventory_title:     .text "INVENTORY", $00
inv_fuel:            .text "Fuel:7.0 Light Years", $00
inv_cash:            .text "Cash:     100.0 Cr", $00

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
