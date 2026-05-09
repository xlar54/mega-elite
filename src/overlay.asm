;=======================================================================================
; overlay.asm - disk-loaded overlay manager
;
; The resident game must stay below the MEGA65 ROM window at $C000.  To keep
; adding original-Elite screens without bloating the always-resident image, we
; reserve a fixed RAM window and load screen modules into it from the D81.
;
; First implementation deliberately loads directly from disk.  The MEGA65 SD
; path is fast enough for docked/menu/chart screens, and this avoids an attic
; RAM cache until we have evidence that we need one.  If we later decide to
; cache overlays in attic RAM, this file remains the right abstraction point:
; overlay_ensure_loaded can swap its KERNAL LOAD path for a DMA copy without
; changing callers.
;
; Important: resident code must end below OVERLAY_BASE.  The docked/status
; screens are the first live cutover: callers keep tiny resident show_* wrappers
; while OVLDOCK owns the bulky screen bodies in this window.
;=======================================================================================

OVERLAY_BASE       = $A000
OVERLAY_LIMIT      = $C000
OVERLAY_SIZE       = OVERLAY_LIMIT - OVERLAY_BASE

OVERLAY_NONE       = $FF
OVERLAY_OK         = 0
OVERLAY_ERR_BAD_ID = 1

; Disk filenames.  Keep them short and uppercase so they are easy to inspect in
; c1541 and on the MEGA65 freezer/disk tools.
OVERLAY_TEST       = 0
OVERLAY_DOCKED     = 1
OVERLAY_CHARTS     = 2
OVERLAY_HYPER      = 3
OVERLAY_DEATH      = 4
OVERLAY_TITLE      = 5
OVERLAY_COUNT      = 6

OVERLAY_DEVICE     = 8
OVERLAY_NAME_BUF   = $0200
OVERLAY_NAME_ZP    = $FA

KERNAL_READST      = $FFB7
KERNAL_SETLFS      = $FFBA
KERNAL_SETNAM      = $FFBD
KERNAL_LOAD        = $FFD5


;---------------------------------------------------------------------------------------
; overlay_ensure_loaded
;
; Input:  A = overlay id (OVERLAY_*)
; Output: C clear = requested overlay is present at OVERLAY_BASE
;         C set   = load failed or bad id; overlay_status has the failure code
; Clobbers: A, X, Y
;
; The overlay files are normal PRG files.  We still set secondary address 1 and
; pass OVERLAY_BASE in X/Y to KERNAL LOAD so every module lands in the fixed
; window even if its embedded PRG load address is wrong.
;---------------------------------------------------------------------------------------
overlay_ensure_loaded:
        sta overlay_requested_id
        cmp overlay_loaded_id
        bne _oel_load
        lda #OVERLAY_OK
        sta overlay_status
        clc
        rts

_oel_load:
        cmp #OVERLAY_COUNT
        bcc _oel_id_ok
        lda #OVERLAY_ERR_BAD_ID
        sta overlay_status
        sec
        rts

_oel_id_ok:
        tax
        lda overlay_name_len_lut,x
        sta overlay_name_len
        lda overlay_name_lo_lut,x
        sta overlay_name_ptr
        lda overlay_name_hi_lut,x
        sta overlay_name_ptr+1

        lda overlay_name_ptr
        sta OVERLAY_NAME_ZP
        lda overlay_name_ptr+1
        sta OVERLAY_NAME_ZP+1

        ; KERNAL LOAD runs inside ROM's own mapping.  Passing it a filename
        ; pointer in the resident $4000-$7FFF region can make ROM read the same
        ; 16-bit address through its mapped bank instead of ours.  Stage the
        ; short filename in low C64 RAM first, which ROM keeps visible.
        ldy #0
_oel_copy_name:
        cpy overlay_name_len
        beq _oel_name_ready
        lda (OVERLAY_NAME_ZP),y
        sta OVERLAY_NAME_BUF,y
        iny
        bra _oel_copy_name

_oel_name_ready:
        lda overlay_name_len
        ldx #<OVERLAY_NAME_BUF
        ldy #>OVERLAY_NAME_BUF
        jsr KERNAL_SETNAM

        lda #1
        ldx #OVERLAY_DEVICE
        ldy #1                          ; load to X/Y address, not file address
        jsr KERNAL_SETLFS

        lda #0                          ; LOAD, not VERIFY
        ldx #<OVERLAY_BASE
        ldy #>OVERLAY_BASE
        jsr KERNAL_LOAD
        bcc _oel_loaded

        jsr KERNAL_READST
        sta overlay_status
        lda #OVERLAY_NONE
        sta overlay_loaded_id
        sec
        rts

_oel_loaded:
        lda #OVERLAY_OK
        sta overlay_status
        lda overlay_requested_id
        sta overlay_loaded_id
        clc
        rts


;---------------------------------------------------------------------------------------
; overlay_call
;
; Input:  A = overlay id
; Output: If load succeeds, tail-calls OVERLAY_BASE.  The overlay routine's RTS
;         returns directly to overlay_call's caller.
;         If load fails, returns with C set and overlay_status set.
;---------------------------------------------------------------------------------------
overlay_call:
        jsr overlay_ensure_loaded
        bcs _oc_fail
        jmp OVERLAY_BASE
_oc_fail:
        rts


;---------------------------------------------------------------------------------------
; overlay_invalidate
;
; Mark the window as unknown.  Use after any future resident operation that
; deliberately writes into OVERLAY_BASE..OVERLAY_LIMIT-1.
;---------------------------------------------------------------------------------------
overlay_invalidate:
        lda #OVERLAY_NONE
        sta overlay_loaded_id
        rts


overlay_name_lo_lut:
        .byte <overlay_name_test
        .byte <overlay_name_docked
        .byte <overlay_name_charts
        .byte <overlay_name_hyper
        .byte <overlay_name_death
        .byte <overlay_name_title

overlay_name_hi_lut:
        .byte >overlay_name_test
        .byte >overlay_name_docked
        .byte >overlay_name_charts
        .byte >overlay_name_hyper
        .byte >overlay_name_death
        .byte >overlay_name_title

overlay_name_len_lut:
        .byte overlay_name_test_end   - overlay_name_test
        .byte overlay_name_docked_end - overlay_name_docked
        .byte overlay_name_charts_end - overlay_name_charts
        .byte overlay_name_hyper_end  - overlay_name_hyper
        .byte overlay_name_death_end  - overlay_name_death
        .byte overlay_name_title_end  - overlay_name_title

overlay_name_test:   .text "OVLTEST"
overlay_name_test_end:
overlay_name_docked: .text "OVLDOCK"
overlay_name_docked_end:
overlay_name_charts: .text "OVLCHRT"
overlay_name_charts_end:
overlay_name_hyper:  .text "OVLHYP"
overlay_name_hyper_end:
overlay_name_death:  .text "OVLDETH"
overlay_name_death_end:
overlay_name_title:  .text "OVLTITL"
overlay_name_title_end:

overlay_loaded_id:    .byte OVERLAY_NONE
overlay_requested_id: .byte OVERLAY_NONE
overlay_entry_id:     .byte 0
overlay_status:       .byte OVERLAY_OK
overlay_name_ptr:     .word 0
overlay_name_len:     .byte 0
