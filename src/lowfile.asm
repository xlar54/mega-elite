;=======================================================================================
; lowfile.asm - temporary low-memory KERNAL file I/O service.
;
; This PRG is linked at $1000 so the actual KERNAL call can execute below
; $2000 while staying clear of the LOWGFX window at $1400-$1FFF. LOWFILE
; installs the boot-style MAP and briefly restores the boot $01/$D030 values
; captured at startup around the commander LOAD/SAVE call.
;=======================================================================================

        .cpu "45gs02"

LOWFILE_BASE = $1000
LOWFILE_WINDOW_SIZE = $0400

KERNAL_SETBNK      = $FF6B
KERNAL_SETLFS      = $FFBA
KERNAL_SETNAM      = $FFBD
KERNAL_LOAD        = $FFD5
KERNAL_SAVE        = $FFD8

FILEIO_OP_NONE     = 0
FILEIO_OP_SAVE     = 1
FILEIO_OP_LOAD     = 2

FILEIO_STATUS_OK   = 0
FILEIO_STATUS_ERR  = 1

FILEIO_OP          = $06C0
FILEIO_STATUS      = $06C1
FILEIO_NAME_LEN    = $06C2
FILEIO_BOOT_01     = $06C3
FILEIO_BOOT_D030   = $06C4
FILEIO_SAVE_01     = $06C5
FILEIO_SAVE_D030   = $06C6
FILEIO_NAME_BUFFER = $06D0

FILE_STAGE_ADDR    = $0800
FILE_LOAD_RAW_ADDR = FILE_STAGE_ADDR - 2
FILE_BLOCK_SIZE    = 77

        * = LOWFILE_BASE

lowfile_entry:
        jsr lowfile_install_default_map

        lda $01
        sta FILEIO_SAVE_01
        lda $D030
        sta FILEIO_SAVE_D030
        lda FILEIO_BOOT_01
        sta $01
        lda FILEIO_BOOT_D030
        sta $D030

        cli
        lda #FILEIO_STATUS_ERR
        sta FILEIO_STATUS

        lda FILEIO_OP
        cmp #FILEIO_OP_SAVE
        beq _lf_save
        cmp #FILEIO_OP_LOAD
        beq _lf_load
        bra _lf_done_bad

_lf_save:
        lda #$00
        ldx #$00
        jsr KERNAL_SETBNK
        lda #1
        ldx #8
        ldy #0
        jsr KERNAL_SETLFS
        lda FILEIO_NAME_LEN
        ldx #<FILEIO_NAME_BUFFER
        ldy #>FILEIO_NAME_BUFFER
        jsr KERNAL_SETNAM
        lda #<FILE_STAGE_ADDR
        sta $FD
        lda #>FILE_STAGE_ADDR
        sta $FE
        lda #$FD
        ldx #<(FILE_STAGE_ADDR + FILE_BLOCK_SIZE)
        ldy #>(FILE_STAGE_ADDR + FILE_BLOCK_SIZE)
        jsr KERNAL_SAVE
        bcs _lf_done_bad
        bra _lf_done_ok

_lf_load:
        lda #$00
        ldx #$00
        jsr KERNAL_SETBNK
        lda #0
        ldx #8
        ldy #0
        jsr KERNAL_SETLFS
        lda FILEIO_NAME_LEN
        ldx #<FILEIO_NAME_BUFFER
        ldy #>FILEIO_NAME_BUFFER
        jsr KERNAL_SETNAM
        lda #$40
        ldx #<FILE_LOAD_RAW_ADDR
        ldy #>FILE_LOAD_RAW_ADDR
        jsr KERNAL_LOAD
        bcs _lf_done_bad

_lf_done_ok:
        sei
        lda #FILEIO_STATUS_OK
        sta FILEIO_STATUS
        bra _lf_restore

_lf_done_bad:
        sei
        lda #FILEIO_STATUS_ERR
        sta FILEIO_STATUS

_lf_restore:
        lda FILEIO_SAVE_D030
        sta $D030
        lda FILEIO_SAVE_01
        sta $01
        jsr lowfile_install_runtime_map
        rts


lowfile_install_default_map:
        lda #$00
        ldx #$E3
        ldy #$00
        ldz #$B3
        map
        eom
        rts


lowfile_install_runtime_map:
        lda #$00
        tax
        ldy #$00
        ldz #$83
        map
        eom
        rts


lowfile_end:

        .fill ($1400 - *), 0

LOWFILE_BODY_SIZE = $1400 - LOWFILE_BASE

        .cerror * > $1400, "LOWFILE overflows $1000-$13FF"
