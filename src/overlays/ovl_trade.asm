;=======================================================================================
; OVLTRADE - trade overlay (market + inventory + buy + sell + equip).
;
; Shares the overlay window at OVL_WINDOW_BASE. ensure_ovltrade_loaded DMAs this
; overlay's Attic slot into the window before the show_* tail-calls. The 5-entry
; JMP table at the top of the overlay is the only address resident dispatch
; code knows; entry offsets are defined in screen_routes.asm as OVLTRADE_EP_*.
;=======================================================================================

        .include "ovl_common.asm"
        .include "../../target/ovl_trade_imports.lbl"

        * = OVL_WINDOW_BASE

ovl_trade_entry:
        jmp draw_market_screen          ; OVLTRADE_EP_MARKET    = 0
        jmp draw_inventory_screen       ; OVLTRADE_EP_INVENTORY = 3
        jmp draw_buy_screen             ; OVLTRADE_EP_BUY       = 6
        jmp draw_sell_screen            ; OVLTRADE_EP_SELL      = 9
        jmp draw_equip_screen           ; OVLTRADE_EP_EQUIP     = 12

        .include "trade_screens.asm"
        .include "dock_helpers.asm"
        .include "trade_strings.asm"

        .cerror * > OVL_WINDOW_BASE + OVL_WINDOW_SIZE, "OVLTRADE overflows OVL_WINDOW ($A600..$BFFF). Move code or split further."
