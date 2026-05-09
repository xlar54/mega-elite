;=======================================================================================
; OVLDOCK - docked/status screen overlay
;=======================================================================================

        .include "ovl_common.asm"

        * = OVERLAY_BASE

overlay_entry:
        lda overlay_entry_id
        cmp #DOCKED_ENTRY_STATUS
        beq _od_status
        cmp #DOCKED_ENTRY_LOCAL
        beq _od_local
        cmp #DOCKED_ENTRY_DATA
        beq _od_data
        cmp #DOCKED_ENTRY_MARKET
        beq _od_market
        cmp #DOCKED_ENTRY_INV
        beq _od_inventory
        cmp #DOCKED_ENTRY_BUY
        beq _od_buy
        cmp #DOCKED_ENTRY_SELL
        beq _od_sell
        cmp #DOCKED_ENTRY_EQUIP
        beq _od_equip
        rts

_od_status:
        jmp draw_status_screen
_od_local:
        jmp draw_local_chart
_od_data:
        jmp draw_system_data_screen
_od_market:
        jmp draw_market_screen
_od_inventory:
        jmp draw_inventory_screen
_od_buy:
        jmp draw_buy_screen
_od_sell:
        jmp draw_sell_screen
_od_equip:
        jmp draw_equip_screen

        .include "../status_screen.asm"
        .include "../docked_screens.asm"
