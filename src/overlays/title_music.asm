;=======================================================================================
; Title-screen music. Dave Dunn's original Elite background-music interpreter,
; trimmed to the title-screen use case.
;
; This lives inside OVLTITLE rather than resident RAM. The packed music data
; remains in chip-RAM bank 1 at TITLE_MUSIC_ADDR; the player reads it via
; 32-bit indirect addressing through a 4-byte ZP pointer (45GS02 `lda [zp],z`).
;=======================================================================================

TITLE_MUSIC_ZP        = $F4             ; 4-byte ZP pointer at $F4-$F7
TITLE_MUSIC_INIT_LO   = <(TITLE_MUSIC_ADDR - 1)
TITLE_MUSIC_INIT_HI   = >(TITLE_MUSIC_ADDR - 1)
TITLE_MUSIC_BANK_BYTE = TITLE_MUSIC_BANK
TITLE_MUSIC_MB_BYTE   = $00             ; megabyte 0

title_music_start:
        jsr audio_init                  ; clear SFX/engine voice state first
        lda #0
        sta title_music_bd_buff
        sta title_music_counter
        sta title_music_vibrato2
        sta title_music_vibrato3
        sta title_music_vibrato2_phase
        sta title_music_vibrato3_phase

        ldx #$18
_tms_clear:
        sta SID,x
        dex
        bne _tms_clear                  ; match upstream: clear SID+$01..+$18

        ; Point the 4-byte ZP pointer just before TITLE_MUSIC_ADDR;
        ; title_music_fetch_byte pre-increments before each read so the first
        ; byte fetched is the first byte of the packed theme.
        lda #TITLE_MUSIC_INIT_LO
        sta TITLE_MUSIC_ZP
        lda #TITLE_MUSIC_INIT_HI
        sta TITLE_MUSIC_ZP+1
        lda #TITLE_MUSIC_BANK_BYTE
        sta TITLE_MUSIC_ZP+2
        lda #TITLE_MUSIC_MB_BYTE
        sta TITLE_MUSIC_ZP+3

        lda #%00001111
        sta SID+$18
        lda #1
        sta title_music_active
        rts


title_music_stop:
        lda #0
        sta title_music_active
        sta title_music_counter
        ldx #$18
_tms_off_loop:
        sta SID,x
        dex
        bpl _tms_off_loop
        sta engine_active               ; title used voice 3, so engine must re-arm
        rts


title_music_update:
        lda title_music_active
        beq _tmu_done
        jsr title_music_irq
        jsr title_music_irq             ; title theme at 2x speed
_tmu_done:
        rts


title_music_irq:
        ldy #0
        cpy title_music_counter
        beq title_music_skip1
        dec title_music_counter
        jmp title_music_vibrato_tick

title_music_skip1:
        lda title_music_bd_buff
        cmp #$10
        bcs title_music_label2
        tax
        bne title_music_label
        jsr title_music_fetch_byte
        sta title_music_bd_buff

title_music_label2:
        and #$0f
        tax

title_music_label:
        lda title_music_bd_buff
        lsr a
        lsr a
        lsr a
        lsr a
        sta title_music_bd_buff

        lda title_music_jmp_lo-1,x
        sta title_music_jmp+1
        lda title_music_jmp_hi-1,x
        sta title_music_jmp+2

title_music_jmp:
        jmp title_music_skip1

title_music_ro1:
        jsr title_music_fetch_voice1_freq
        jsr title_music_voice1_gate
        jmp title_music_skip1

title_music_ro2:
        jsr title_music_fetch_voice2_freq
        jsr title_music_voice2_gate
        jmp title_music_skip1

title_music_ro3:
        jsr title_music_fetch_voice3_freq
        jsr title_music_voice3_gate
        jmp title_music_skip1

title_music_ro4:
        jsr title_music_fetch_voice1_freq
        jsr title_music_fetch_voice2_freq
        jsr title_music_voice1_gate
        jsr title_music_voice2_gate
        jmp title_music_skip1

title_music_ro5:
        jsr title_music_fetch_voice1_freq
        jsr title_music_fetch_voice2_freq
        jsr title_music_fetch_voice3_freq
        jsr title_music_voice1_gate
        jsr title_music_voice2_gate
        jsr title_music_voice3_gate
        jmp title_music_skip1

title_music_ro6:
        inc title_music_value0
        jmp title_music_skip1

title_music_ro15:
        lda title_music_bd_buff
        sec
        rol a
        asl a
        asl a
        asl a
        sta title_music_bd_buff

title_music_ro8:
        lda title_music_value4
        sta title_music_counter
        jmp title_music_irq

title_music_ro7:
        jsr title_music_fetch_byte
        sta SID+$05
        jsr title_music_fetch_byte
        sta SID+$0c
        jsr title_music_fetch_byte
        sta SID+$13
        jsr title_music_fetch_byte
        sta SID+$06
        jsr title_music_fetch_byte
        sta SID+$0d
        jsr title_music_fetch_byte
        sta SID+$14
        jmp title_music_skip1

title_music_ro9:
        lda #0
        sta title_music_bd_buff
        lda #TITLE_MUSIC_INIT_LO
        sta TITLE_MUSIC_ZP
        lda #TITLE_MUSIC_INIT_HI
        sta TITLE_MUSIC_ZP+1
        jmp title_music_skip1

title_music_ro10:
        jsr title_music_fetch_byte
        sta SID+$02
        jsr title_music_fetch_byte
        sta SID+$03
        jsr title_music_fetch_byte
        sta SID+$09
        jsr title_music_fetch_byte
        sta SID+$0a
        jsr title_music_fetch_byte
        sta SID+$10
        jsr title_music_fetch_byte
        sta SID+$11
        jmp title_music_skip1

title_music_ro11:
        jmp title_music_ro9

title_music_ro12:
        jsr title_music_fetch_byte
        sta title_music_value4
        jmp title_music_skip1

title_music_ro13:
        jsr title_music_fetch_byte
        sta title_music_value1
        jsr title_music_fetch_byte
        sta title_music_value2
        jsr title_music_fetch_byte
        sta title_music_value3
        jmp title_music_skip1

title_music_ro14:
        jsr title_music_fetch_byte
        sta SID+$18
        jsr title_music_fetch_byte
        sta SID+$17
        jsr title_music_fetch_byte
        sta SID+$16
        jmp title_music_skip1

title_music_voice1_gate:
        lda title_music_value1
        sty SID+$04
        sta SID+$04
        rts

title_music_voice2_gate:
        lda title_music_value2
        sty SID+$0b
        sta SID+$0b
        rts

title_music_voice3_gate:
        lda title_music_value3
        sty SID+$12
        sta SID+$12
        rts

title_music_fetch_byte:
        inc TITLE_MUSIC_ZP
        bne _tmfb_have_ptr
        inc TITLE_MUSIC_ZP+1
_tmfb_have_ptr:
        ldz #0
        lda [TITLE_MUSIC_ZP],z
        rts

title_music_fetch_voice1_freq:
        jsr title_music_fetch_byte
        sta SID+$01
        jsr title_music_fetch_byte
        sta SID+$00
        rts

title_music_fetch_voice2_freq:
        jsr title_music_fetch_byte
        sta SID+$08
        sta title_music_voice2lo1
        sta title_music_voice2lo2
        jsr title_music_fetch_byte
        sta SID+$07
        sta title_music_voice2hi1
        sta title_music_voice2hi2
        clc
        cld
        lda #32
        adc title_music_voice2hi2
        sta title_music_voice2hi2
        bcc _tmfv2_done
        inc title_music_voice2lo2
_tmfv2_done:
        rts

title_music_fetch_voice3_freq:
        jsr title_music_fetch_byte
        sta SID+$0F
        sta title_music_voice3lo1
        sta title_music_voice3lo2
        jsr title_music_fetch_byte
        sta SID+$0e
        sta title_music_voice3hi1
        sta title_music_voice3hi2
        clc
        cld
        lda #37
        adc title_music_voice3hi2
        sta title_music_voice3hi2
        bcc _tmfv3_done
        inc title_music_voice3lo2
_tmfv3_done:
        rts

title_music_vibrato_tick:
        inc title_music_vibrato3
        lda #5
        cmp title_music_vibrato3
        bne _tmv_check_v2
        lda #0
        sta title_music_vibrato3
        lda title_music_vibrato3_phase
        eor #1
        sta title_music_vibrato3_phase
        bne _tmv_v3_high
        lda title_music_voice3lo1
        sta SID+$0f
        lda title_music_voice3hi1
        sta SID+$0e
        bra _tmv_check_v2
_tmv_v3_high:
        lda title_music_voice3lo2
        sta SID+$0f
        lda title_music_voice3hi2
        sta SID+$0e

_tmv_check_v2:
        inc title_music_vibrato2
        lda #4
        cmp title_music_vibrato2
        bne title_music_rest_cleanup
        lda #0
        sta title_music_vibrato2
        lda title_music_vibrato2_phase
        eor #1
        sta title_music_vibrato2_phase
        bne _tmv_v2_high
        lda title_music_voice2lo1
        sta SID+$08
        lda title_music_voice2hi1
        sta SID+$07
        bra title_music_rest_cleanup
_tmv_v2_high:
        lda title_music_voice2lo2
        sta SID+$08
        lda title_music_voice2hi2
        sta SID+$07

title_music_rest_cleanup:
        ldx title_music_counter
        cpx #0
        bne title_music_exit

        ldx title_music_value1
        dex
        stx SID+$04
        ldx title_music_value2
        dex
        stx SID+$0b
        ldx title_music_value3
        dex
        stx SID+$12

title_music_exit:
        rts

title_music_jmp_lo:
        .byte <title_music_ro1, <title_music_ro2, <title_music_ro3
        .byte <title_music_ro4, <title_music_ro5, <title_music_ro6
        .byte <title_music_ro7, <title_music_ro8, <title_music_ro9
        .byte <title_music_ro10, <title_music_ro11, <title_music_ro12
        .byte <title_music_ro13, <title_music_ro14, <title_music_ro15
title_music_jmp_hi:
        .byte >title_music_ro1, >title_music_ro2, >title_music_ro3
        .byte >title_music_ro4, >title_music_ro5, >title_music_ro6
        .byte >title_music_ro7, >title_music_ro8, >title_music_ro9
        .byte >title_music_ro10, >title_music_ro11, >title_music_ro12
        .byte >title_music_ro13, >title_music_ro14, >title_music_ro15

title_music_active:    .byte 0
title_music_counter:   .byte 0
title_music_vibrato2:  .byte 0
title_music_vibrato3:  .byte 0
title_music_vibrato2_phase:.byte 0
title_music_vibrato3_phase:.byte 0
title_music_voice2lo1: .byte 0
title_music_voice2hi1: .byte 0
title_music_voice2lo2: .byte 0
title_music_voice2hi2: .byte 0
title_music_voice3lo1: .byte 0
title_music_voice3hi1: .byte 0
title_music_voice3lo2: .byte 0
title_music_voice3hi2: .byte 0
title_music_bd_buff:   .byte 0
title_music_value0:    .byte 0
title_music_value1:    .byte 0
title_music_value2:    .byte 0
title_music_value3:    .byte 0
title_music_value4:    .byte 0
