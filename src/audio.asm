;=======================================================================================
; audio.asm - SID-based sound effects, modelled on the C64 Elite NOISE pipeline.
;
; The original game keeps three voices on the primary SID busy with one sound
; effect each. NOISE picks the lowest-priority voice when a new effect is
; triggered, programs that voice's frequency / waveform / ADSR straight from
; parallel SFX tables, and a per-frame update routine ticks each active voice
; until its SOCNT counter expires (clearing the gate bit at that point).
;
; This port keeps the same shape and the same byte values for the sound
; effects we currently use:
;
;   Index   Name      When
;   -----   --------  --------------------------------------
;     0     sfxplas   Pulse lasers fired by us (SPACE)
;     1     sfxelas   We were hit by a laser  (placeholder)
;     2     sfxhit    Other ship is exploding (cobra death)
;     3     sfxexpl   We died / collision     (placeholder)
;     4     sfxhyp1   Hyperspace whoosh
;     5     warning   Short dashboard/message beep
;
; Sounds 6..15 from the upstream tables are stubbed out (frequency 0,
; counter 0) so audio_play with a higher index is a no-op rather than a
; crash. Add the upstream rows here as we wire more events.
;=======================================================================================

NUM_SFX         = 6
NUM_VOICES      = 3
SID_VOICE_STEP  = 7                     ; bytes between voice register blocks


;---------------------------------------------------------------------------------------
; audio_init - clear all three voice register blocks, raise the master
; volume so subsequent gates are audible, and reset the per-voice runtime
; state. Safe to call multiple times.
;---------------------------------------------------------------------------------------
audio_init:
        ldx #$00
_ai_clear_loop:
        lda #0
        sta SID,x
        inx
        cpx #$19                        ; covers all 3 voices + filter + volume
        bne _ai_clear_loop

        lda #$0F                        ; max master volume, no filter
        sta SID+$18

        ldx #NUM_VOICES-1
        lda #0
_ai_state_loop:
        sta so_count,x
        sta so_flag,x
        sta so_pr,x
        sta so_frch,x
        sta so_freq_hi,x
        sta so_cr,x
        dex
        bpl _ai_state_loop
        rts


;---------------------------------------------------------------------------------------
; audio_play - kick a sound effect on the lowest-priority voice. Mirrors a
; simplified NOISE: skip the "is this sfx already playing" check, just pick
; the voice with the smallest so_pr and reprogram it.
;
; Inputs:  A = sound effect index (0..NUM_SFX-1)
; Clobbers: A, X, Y
;---------------------------------------------------------------------------------------
audio_play:
        cmp #NUM_SFX
        bcs _ap_done                    ; out of range -> ignore
        sta audio_idx

        ; --- Pick voice with lower so_pr (voices 0..1 only).
        ; Voice 2 is reserved for engine_update's drone, so the SFX picker
        ; mustn't grab it.
        ldx #0
        lda so_pr+0
        cmp so_pr+1
        bcc _ap_have_voice
        ldx #1
_ap_have_voice:
        ; X = chosen voice index 0..2
        ; Compute per-voice SID register base in Y = X*7 (SEVENS table).
        lda audio_voice_base,x
        sta audio_base
        stx audio_voice

        ldy audio_idx                   ; Y = sfx index for table lookups

        ; --- Frequency low = 0; high from SFXFQ ---
        ldx audio_base
        lda #0
        sta SID+$00,x
        lda SFXFQ,y
        sta SID+$01,x

        ; --- Pulse width: hi byte tracks PULSEW which oscillates between
        ;     2 and 6 each frame (audio_update_frame flips bit 2). Hi=2
        ;     -> $200/$FFF = 12.5% duty, hi=6 -> 37.5%. Narrow pulses give
        ;     the original "zawww" the sharp edge it has on a real C64.
        ;     Other waveforms (noise, triangle) ignore this register.
        lda #$00
        sta SID+$02,x
        lda PULSEW
        sta SID+$03,x

        ; --- Attack / decay, sustain / release ---
        lda SFXATK,y
        sta SID+$05,x
        lda SFXSUS,y
        sta SID+$06,x

        ; --- Voice control register (bit 0 = gate, bits 4..7 = waveform) ---
        ; The SFXCR values already include gate=1, so writing them starts
        ; the attack-decay-sustain cycle.
        lda SFXCR,y
        sta SID+$04,x
        ldx audio_voice
        sta so_cr,x

        ; --- Cache runtime state for this voice ---
        lda SFXCNT,y
        sta so_count,x
        lda SFXPR,y
        sta so_pr,x
        lda SFXFRCH,y
        sta so_frch,x
        lda SFXFQ,y
        sta so_freq_hi,x
        lda audio_idx
        clc
        adc #1                          ; matches Elite's "sfx index + 1"
        ora #$80                        ; bit 7 set = new sound, skip first tick
        sta so_flag,x

_ap_done:
        rts


;---------------------------------------------------------------------------------------
; audio_update_frame - once per frame, tick every active voice. For each:
;
;   * If the new-sound bit (so_flag bit 7) is still set, clear it and skip
;     decrementing so the freshly-armed effect plays for its full duration.
;   * Otherwise decrement so_count. When it reaches zero, clear the gate
;     bit so SID enters the release cycle and zero the voice's runtime
;     state.
;   * Apply so_frch to the voice's frequency-hi register. The drift gives
;     pulse lasers their classic descending pitch and explosions their
;     thump.
;---------------------------------------------------------------------------------------
audio_update_frame:
        ; Flip bit 2 of PULSEW so the pulse-laser timbre alternates between
        ; 12.5% and 37.5% duty cycle each frame. Matches Elite's per-frame
        ; SOUL3 fall-through.
        lda PULSEW
        eor #%00000100
        sta PULSEW

        ldx #NUM_VOICES-1
_au_voice_loop:
        lda so_flag,x
        beq _au_next                    ; voice idle

        bmi _au_clear_new                ; new-sound bit set -> first tick

        ; --- Tick the active voice ---
        lda so_pr,x
        beq _au_skip_pr_dec
        dec so_pr,x
_au_skip_pr_dec:

        dec so_count,x
        bne _au_apply_frch

        ; Counter expired -> clear gate bit.
        lda audio_voice_base,x
        sta audio_base
        ldy audio_base
        lda so_cr,x
        and #%11111110                  ; gate off, leave waveform/control alone
        sta SID+$04,y
        lda #0
        sta so_flag,x
        sta so_pr,x
        beq _au_next

_au_apply_frch:
        ; Apply per-frame frequency drift.
        lda audio_voice_base,x
        sta audio_base
        ldy audio_base
        clc
        lda so_freq_hi,x
        adc so_frch,x                   ; SFXFRCH is signed (0xFE = -2 etc.)
        sta so_freq_hi,x
        sta SID+$01,y
        bra _au_next

_au_clear_new:
        ; First update after audio_play -- clear the new-sound bit so the
        ; next frame starts ticking the counter.
        lda so_flag,x
        and #$7F
        sta so_flag,x
_au_next:
        dex
        bpl _au_voice_loop
        rts


;---------------------------------------------------------------------------------------
; audio_stop_sfx - stop any SFX voice currently playing the requested effect.
;
; Inputs:  A = sound effect index (0..NUM_SFX-1)
; Clobbers: A, X, Y
;
; The engine drone owns voice 2, so only voices 0 and 1 are searched here.
;---------------------------------------------------------------------------------------
audio_stop_sfx:
        cmp #NUM_SFX
        bcs _asfx_done
        clc
        adc #1                          ; runtime stores "sfx index + 1"
        sta audio_idx

        ldx #1
_asfx_loop:
        lda so_flag,x
        and #$7f
        cmp audio_idx
        bne _asfx_next

        lda audio_voice_base,x
        tay
        lda so_cr,x
        and #%11111110                  ; gate off, leave waveform/control alone
        sta SID+$04,y

        lda #0
        sta so_count,x
        sta so_flag,x
        sta so_pr,x
        sta so_frch,x
        sta so_freq_hi,x
        sta so_cr,x

_asfx_next:
        dex
        bpl _asfx_loop
_asfx_done:
        rts


;---------------------------------------------------------------------------------------
; SFX parameter tables (subset of upstream Elite). Same byte values, just
; truncated to NUM_SFX rows. Add more entries as we wire new events.
;---------------------------------------------------------------------------------------

SFXPR:
        .byte 114                       ; 0 sfxplas
        .byte 112                       ; 1 sfxelas
        .byte 116                       ; 2 sfxhit
        .byte 119                       ; 3 sfxexpl
        .byte 240                       ; 4 sfxhyp1
        .byte 96                        ; 5 warning

SFXCNT:
        .byte 3                         ; 0 sfxplas (upstream 20, ~1/4)
        .byte 14                        ; 1 sfxelas
        .byte 12                        ; 2 sfxhit
        .byte 80                        ; 3 sfxexpl
        .byte 150                       ; 4 sfxhyp1, about 3 seconds at 50 Hz
        .byte 8                         ; 5 warning

SFXFQ:
        .byte 16                        ; 0 sfxplas (upstream 69, ~2 octaves down)
        .byte 72                        ; 1 sfxelas
        .byte 208                       ; 2 sfxhit
        .byte 81                        ; 3 sfxexpl
        .byte 24                        ; 4 sfxhyp1
        .byte 120                       ; 5 warning

SFXCR:
        .byte %01000001                 ; 0 sfxplas (pulse + gate)
        .byte %00010001                 ; 1 sfxelas (triangle + gate)
        .byte %10000001                 ; 2 sfxhit  (noise + gate)
        .byte %10000001                 ; 3 sfxexpl (noise + gate)
        .byte %10000001                 ; 4 sfxhyp1 (noise + gate)
        .byte %01000001                 ; 5 warning

SFXATK:
        .byte $01                       ; 0 sfxplas
        .byte $09                       ; 1 sfxelas
        .byte $20                       ; 2 sfxhit
        .byte $08                       ; 3 sfxexpl
        .byte $06                       ; 4 sfxhyp1
        .byte $01                       ; 5 warning

SFXSUS:
        .byte $D3                       ; 0 sfxplas (sustain D, release 3
                                        ;   = ~72ms fade after gate clears)
        .byte $F1                       ; 1 sfxelas
        .byte $E5                       ; 2 sfxhit
        .byte $FB                       ; 3 sfxexpl
        .byte $E9                       ; 4 sfxhyp1
        .byte $A1                       ; 5 warning

SFXFRCH:
        .byte 254                       ; 0 sfxplas (-2 per frame: pitch drop)
        .byte 254                       ; 1 sfxelas (-2)
        .byte 243                       ; 2 sfxhit  (-13: fast drop, thump)
        .byte 255                       ; 3 sfxexpl (-1)
        .byte 1                         ; 4 sfxhyp1, rising noise wash
        .byte 0                         ; 5 warning


;---------------------------------------------------------------------------------------
; Per-voice runtime state.
;---------------------------------------------------------------------------------------
audio_idx:      .byte 0
audio_voice:    .byte 0
audio_base:     .byte 0
PULSEW:         .byte 2                 ; flips between 2 and 6 each frame
engine_active:  .byte 0                 ; 1 once the engine voice is gated on
engine_pitch_hi:.byte 0                 ; scratch hi byte for engine_update freq calc


;---------------------------------------------------------------------------------------
; Engine drone on voice 2 of the primary SID.
;
; Voice 2 lives at SID+$0E..SID+$14. The C64 Elite engine is a low,
; constant-pitch noise rumble that doesn't react to throttle, so this is
; just "noise + low frequency, gate on, never touch it again". Voice 2
; is reserved by the SFX voice picker so a laser/explosion can't replace
; it.
;
; engine_update is idempotent: the first call programs ADSR and gates the
; voice on, subsequent calls do nothing. engine_stop drops the gate when
; the cockpit exits so the rumble doesn't bleed into BASIC.
;---------------------------------------------------------------------------------------
; Engine drone frequency. Idle freq word = $00E0. Each pair of throttle
; clicks adds ENGINE_PITCH_STEP to the 16-bit freq, so max speed (40) tops
; out at $00E0 + 20 * $40 = $05E0 -- a clearly audible spool-up over idle
; without crossing into the screechy upper noise range.
ENGINE_FREQ_LO    = $E0
ENGINE_PITCH_STEP = $40

engine_update:
        ; First call: program voice 2 ADSR + gate.
        lda engine_active
        bne _eu_set_pitch

        lda #$00
        sta SID+$13                     ; attack 0, decay 0
        lda #$40                        ; sustain 4 (~half of 7), release 0
        sta SID+$14
        lda #%10000001                  ; noise + gate
        sta SID+$12
        lda #1
        sta engine_active

_eu_set_pitch:
        ; freq_word = $00E0 + step * $40 where step = player_speed >> 1.
        ; step * 64 = step << 6, computed as 6 asl/rol pairs into a 16-bit
        ; accumulator.
        lda #0
        sta engine_pitch_hi
        lda player_speed
        lsr a                           ; step = 0..20
        asl a
        rol engine_pitch_hi             ; *2
        asl a
        rol engine_pitch_hi             ; *4
        asl a
        rol engine_pitch_hi             ; *8
        asl a
        rol engine_pitch_hi             ; *16
        asl a
        rol engine_pitch_hi             ; *32
        asl a
        rol engine_pitch_hi             ; *64
        clc
        adc #ENGINE_FREQ_LO
        sta SID+$0E                     ; voice 2 freq lo
        lda engine_pitch_hi
        adc #0
        sta SID+$0F                     ; voice 2 freq hi
        rts


engine_stop:
        lda engine_active
        beq _es_done
        lda #%10000000                  ; noise, gate clear
        sta SID+$12
        lda #0
        sta engine_active
_es_done:
        rts


;---------------------------------------------------------------------------------------
; Title-screen music moved to OVLTITLE (src/overlays/title_music.asm). Keep this
; old resident copy disabled for now so the overlay-local player can be diffed
; against the known-good implementation without spending resident RAM.
;---------------------------------------------------------------------------------------
.if 0
;---------------------------------------------------------------------------------------
; Title-screen music. Dave Dunn's original Elite background-music interpreter,
; trimmed to the title-screen use case. The packed music data lives in chip-RAM
; bank 1 at TITLE_MUSIC_ADDR; the player reads it via 32-bit indirect addressing
; through a 4-byte ZP pointer (45GS02 `lda [zp],z`), so the music data stays out
; of chip-RAM bank 0 entirely.
;---------------------------------------------------------------------------------------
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
        lda #TITLE_MUSIC_INIT_LO        ; reset the music pointer back to the
        sta TITLE_MUSIC_ZP              ; predecremented start in bank 1.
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
        inc TITLE_MUSIC_ZP              ; 16-bit pre-increment of the addr
        bne _tmfb_have_ptr              ; portion. Bank/MB bytes stay constant
        inc TITLE_MUSIC_ZP+1            ; (music data sits inside bank 1).
_tmfb_have_ptr:
        ldz #0
        lda [TITLE_MUSIC_ZP],z          ; 45GS02 32-bit indirect: read from
        rts                             ; physical (MB:bank:hi:lo) in $F4-$F7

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
; title_music_ptr_lo/hi and title_music_start_lo/hi removed: the active
; pointer lives in the 4-byte ZP slot at TITLE_MUSIC_ZP, and the start
; position is a constant (TITLE_MUSIC_INIT_LO/HI) so it doesn't need RAM.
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
.endif

; X * 7 lookup: byte offset of voice X's register block.
audio_voice_base: .byte 0, 7, 14

so_count:       .byte 0, 0, 0           ; frames remaining for each voice
so_flag:        .byte 0, 0, 0           ; bit 7 = new, bits 0..5 = sfx idx + 1
so_pr:          .byte 0, 0, 0           ; current priority (decays)
so_frch:        .byte 0, 0, 0           ; signed per-frame freq drift
so_freq_hi:     .byte 0, 0, 0           ; running frequency-hi byte
so_cr:          .byte 0, 0, 0           ; control register value (for gate-off)
