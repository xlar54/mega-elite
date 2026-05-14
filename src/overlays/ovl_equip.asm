;=======================================================================================
; OVLEQUIP - equipment overlay (key 3).
;
; Shares the overlay window at OVL_WINDOW_BASE. ensure_ovlequip_loaded DMAs this
; overlay's Attic slot into the window before show_equip_screen tail-calls the
; entry table.
;=======================================================================================

        .include "ovl_common.asm"
        .include "../../target/ovl_equip_imports.lbl"

        * = OVL_WINDOW_BASE

ovl_equip_entry:
        jmp draw_equip_screen           ; OVLEQUIP_EP_EQUIP = 0

        .include "equip_screens.asm"
        .include "dock_helpers.asm"
TRADE_STRINGS_COMMON = 1
TRADE_STRINGS_TRADE  = 0
TRADE_STRINGS_EQUIP  = 1
        .include "trade_strings.asm"

        .cerror * > OVL_WINDOW_BASE + OVL_WINDOW_SIZE, "OVLEQUIP overflows OVL_WINDOW. Move code or split further."
