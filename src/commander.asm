;=======================================================================================
; Commander / system state
;
; This is the small, named-state front door for upstream Elite's commander
; bytes (QQ14 fuel, QQ20/21 system seeds, cash, legal status, rating, equipment
; bits, etc.). The first pass only contains the default Jameson-at-Lave values
; used by the Status screen. Keeping the fields here lets future chart, market,
; equipment, save/load, and hyperspace ports read one source of truth instead
; of scraping literal screen strings.
;=======================================================================================

COND_DOCKED        = 0
COND_GREEN         = 1
COND_YELLOW        = 2
COND_RED           = 3

LEGAL_CLEAN        = 0
LEGAL_OFFENDER     = 1
LEGAL_FUGITIVE     = 2

RATING_HARMLESS    = 0

EQUIP_FRONT_PULSE  = %00000001

SYSTEM_NAME_BYTES = 12
COMMANDER_CARGO_SLOTS = 17

commander_name:            .text "JAMESON", $00

current_system_name:       .fill SYSTEM_NAME_BYTES, 0
hyperspace_system_name:    .fill SYSTEM_NAME_BYTES, 0

current_system_seed:       .fill 6, 0
hyperspace_system_seed:    .fill 6, 0

; Lave's starting coordinates from upstream's QQ0/QQ1 defaults.
current_system_x:          .byte 20
current_system_y:          .byte 173
hyperspace_system_x:       .byte 20
hyperspace_system_y:       .byte 173
chart_cursor_x:            .byte 20
chart_cursor_y:            .byte 173
hyperspace_distance_lo:    .byte 0
hyperspace_distance_hi:    .byte 0
current_galaxy:            .byte 0
current_system_index:      .byte 7       ; Lave in galaxy 0
hyperspace_system_index:   .byte 7

current_economy:           .byte 0
current_government:        .byte 0
current_tech_level:        .byte 0
current_population:        .byte 0
current_productivity_lo:   .byte 0
current_productivity_hi:   .byte 0
current_radius_lo:         .byte 0
current_radius_hi:         .byte 0

hyperspace_economy:        .byte 0
hyperspace_government:     .byte 0
hyperspace_tech_level:     .byte 0
hyperspace_population:     .byte 0
hyperspace_productivity_lo:.byte 0
hyperspace_productivity_hi:.byte 0
hyperspace_radius_lo:      .byte 0
hyperspace_radius_hi:      .byte 0

commander_condition:       .byte COND_DOCKED
commander_fuel_tenths:     .byte 70      ; QQ14: 70 = 7.0 light years
commander_cash_tenths:     .word 1000    ; 100.0 Cr; stored as credits * 10
commander_cargo_capacity:   .byte 20      ; Cobra Mk III default hold capacity in tonnes
commander_cargo:            .fill COMMANDER_CARGO_SLOTS, 0
commander_legal_status:    .byte LEGAL_CLEAN
commander_rating:          .byte RATING_HARMLESS
commander_equipment_flags: .byte EQUIP_FRONT_PULSE

condition_text_lo:         .byte <condition_docked_text, <condition_green_text
                           .byte <condition_yellow_text, <condition_red_text
condition_text_hi:         .byte >condition_docked_text, >condition_green_text
                           .byte >condition_yellow_text, >condition_red_text

legal_text_lo:             .byte <legal_clean_text, <legal_offender_text, <legal_fugitive_text
legal_text_hi:             .byte >legal_clean_text, >legal_offender_text, >legal_fugitive_text

rating_text_lo:            .byte <rating_harmless_text
rating_text_hi:            .byte >rating_harmless_text

status_fuel_remainder:     .byte 0
