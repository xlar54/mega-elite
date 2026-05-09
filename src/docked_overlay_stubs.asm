;=======================================================================================
; Resident wrappers for docked-screen overlays.
;
; Callers inside the flight loop use these show_* labels.  The real screen
; bodies live in OVLDOCK at OVERLAY_BASE and dispatch on overlay_entry_id.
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
        lda #DOCKED_ENTRY_STATUS
        bra show_docked_overlay

show_local_chart:
        lda #DOCKED_ENTRY_LOCAL
        bra show_docked_overlay

show_system_data_screen:
        lda #DOCKED_ENTRY_DATA
        bra show_docked_overlay

show_market_screen:
        lda #DOCKED_ENTRY_MARKET
        bra show_docked_overlay

show_inventory_screen:
        lda #DOCKED_ENTRY_INV
        bra show_docked_overlay

show_buy_screen:
        lda #DOCKED_ENTRY_BUY
        bra show_docked_overlay

show_sell_screen:
        lda #DOCKED_ENTRY_SELL
        bra show_docked_overlay

show_equip_screen:
        lda #DOCKED_ENTRY_EQUIP

show_docked_overlay:
        sta overlay_entry_id
        lda #OVERLAY_DOCKED
        jmp overlay_call
