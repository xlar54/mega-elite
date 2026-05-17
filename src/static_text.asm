;=======================================================================================
; Resident static text pool.
;
; Holds every fixed UI string that the resident game references. Strings that
; are exclusively consumed by an overlay module live in the overlay's own
; source (see src/overlays/ovl_dock_strings.asm for the docked-screen pool).
;=======================================================================================

;---------------------------------------------------------------------------------------
; strlen_at_str_ptr - return A = length of the null-terminated string at str_ptr.
;---------------------------------------------------------------------------------------
strlen_at_str_ptr:
        lda str_ptr
        sta STR_ZP
        lda str_ptr+1
        sta STR_ZP+1
        ldy #0
_slap_loop:
        lda (STR_ZP),y
        beq _slap_done
        iny
        bne _slap_loop
_slap_done:
        tya
        rts

;---------------------------------------------------------------------------------------
; Title strings (elite_banner, load_cmdr_text, copyright_text) live in the
; OVLTITLE overlay -- they're only drawn from inside the title attract loop.
;---------------------------------------------------------------------------------------

;---------------------------------------------------------------------------------------
; Cockpit / flight HUD labels.
;---------------------------------------------------------------------------------------
fs_lbl: .text "FS", $00
as_lbl: .text "AS", $00
fu_lbl: .text "FU", $00
ct_lbl: .text "CT", $00
lt_lbl: .text "LT", $00
al_lbl: .text "AL", $00
missile_arrow_lbl: .text "=>", $00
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
cobra_header        = front_view_text       ; old alias, same bytes
death_game_over_text:.text "GAME OVER", $00

hyperspace_label_text:
        .text "HYPERSPACE -", $00
hyperspace_count_blank_text:
        .text "   ", $00
hyperspace_blank_text:
        .fill 36, $20                  ; columns 3-38, keep col 39 border intact
        .byte $00
energy_low_text:    .text "ENERGY LOW", $00
missile_jammed_text:.text "MISSILE JAMMED", $00
ecm_system_text:    .text "ECM SYSTEM", $00
incoming_missile_text:.text "INCOMING MISSILE", $00
fuel_scoops_on_text:.text "FUEL SCOOPS ON", $00
cargo_scooped_text:.text "CARGO SCOOPED", $00
cargo_bay_full_text:.text "CARGO BAY FULL", $00
energy_low_blank_text:
        .fill 18, $20
        .byte $00

;---------------------------------------------------------------------------------------
; Procedural system-name digram table (upstream `cpl` pairs). Read by
; galaxy.asm's name builder (resident, runs at boot + hyperspace).
;---------------------------------------------------------------------------------------
gal_name_pairs:
        .text "ALLEXEGEZACEBISOUSESARMAINDIREA?ERATENBERALAVETIEDORQUANTEISRION"

;---------------------------------------------------------------------------------------
; Docked-screen strings (chart titles, status, data, market, inventory,
; buy/sell, equip) all live in the OVLDOCK overlay; see
; src/overlays/ovl_dock_strings.asm.
;---------------------------------------------------------------------------------------
