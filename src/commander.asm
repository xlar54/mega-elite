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

RATING_HARMLESS        = 0
RATING_MOSTLY_HARMLESS = 1
RATING_POOR            = 2
RATING_AVERAGE         = 3
RATING_ABOVE_AVERAGE   = 4
RATING_COMPETENT       = 5
RATING_DANGEROUS       = 6
RATING_DEADLY          = 7
RATING_ELITE           = 8

EQUIP_FRONT_PULSE  = %00000001
EQUIP_LARGE_CARGO  = %00000010
EQUIP_ECM          = %00000100
EQUIP_EXTRA_PULSE  = %00001000
EQUIP_EXTRA_BEAM   = %00010000
EQUIP_FUEL_SCOOPS  = %00100000

SYSTEM_NAME_BYTES = 12
COMMANDER_CARGO_SLOTS = 17
COMMANDER_CARGO_DEFAULT_CAPACITY = 20
COMMANDER_CARGO_LARGE_CAPACITY = 35
COMMANDER_NAME_MAX = 16

commander_default_name:    .text "JAMESON", $00
commander_name:            .text "JAMESON", $00
                           .fill COMMANDER_NAME_MAX-7, 0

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
; Cursor step in galactic units per move. Galactic chart and local chart
; set these on view entry so the same galaxy_cursor_* primitives drive both.
chart_cursor_step_x:       .byte 4
chart_cursor_step_y:       .byte 8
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
commander_cargo_capacity:   .byte COMMANDER_CARGO_DEFAULT_CAPACITY ; Cobra Mk III hold capacity in tonnes
commander_cargo:            .fill COMMANDER_CARGO_SLOTS, 0
commander_missiles:         .byte 3
commander_legal_record:     .byte 0       ; FIST-style hidden legal byte
commander_legal_status:    .byte LEGAL_CLEAN
commander_rating:          .byte RATING_HARMLESS
commander_kill_count:      .word 0
commander_equipment_flags: .byte EQUIP_FRONT_PULSE
commander_save_count:      .byte $80
title_load_requested:      .byte 0

; Note: the status_* / condition_* / legal_* / rating_* string bodies plus
; their pointer tables (condition_text_lo/hi etc.) live inside status_screen.asm
; under the STATUS_SCREEN_CODE guard, so they only assemble when an overlay
; that wants to draw the status page sets STATUS_SCREEN_CODE = 1. Resident is
; currently stubbing the status page; OVLDOCK has STATUS_SCREEN_CODE = 0.

status_fuel_remainder:     .byte 0
