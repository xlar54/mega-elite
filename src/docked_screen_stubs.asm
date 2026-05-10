;=======================================================================================
; Resident wrappers for docked screens.
;
; Callers inside the flight loop use these show_* labels.  The screen bodies
; are linked into the resident program and use the mapped $C000 bank for
; static text/data.
;=======================================================================================

DOCKED_ENTRY_STATUS = 0
DOCKED_ENTRY_LOCAL  = 1
DOCKED_ENTRY_DATA   = 2
DOCKED_ENTRY_MARKET = 3
DOCKED_ENTRY_INV    = 4
DOCKED_ENTRY_BUY    = 5
DOCKED_ENTRY_SELL   = 6
DOCKED_ENTRY_EQUIP  = 7

show_status_screen:
        jmp draw_status_screen

show_local_chart:
        jmp draw_local_chart

show_system_data_screen:
        jmp draw_system_data_screen

show_market_screen:
        jmp draw_market_screen

show_inventory_screen:
        jmp draw_inventory_screen

show_buy_screen:
        jmp draw_buy_screen

show_sell_screen:
        jmp draw_sell_screen

show_equip_screen:
        jmp draw_equip_screen
