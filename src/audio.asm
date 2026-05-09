;=======================================================================================
; audio.asm - SID-based sound effects, modelled on the C64 Elite NOISE pipeline.
;
; The original game keeps three voices on the primary SID busy with one sound
; effect each. NOISE picks the lowest-priority voice when a new effect is
; triggered, programs that voice's frequency / waveform / ADSR straight from
; parallel SFX tables, and a per-frame update routine ticks each active voice
; until its SOCNT counter expires (clearing the gate bit at that point).
;
; This port keeps the same shape and the same byte values for the five sound
; effects we currently use:
;
;   Index   Name      When
;   -----   --------  --------------------------------------
;     0     sfxplas   Pulse lasers fired by us (SPACE)
;     1     sfxelas   We were hit by a laser  (placeholder)
;     2     sfxhit    Other ship is exploding (cobra death)
;     3     sfxexpl   We died / collision     (placeholder)
;     4     sfxhyp1   Hyperspace drive engaged
;
; Sounds 5..15 from the upstream tables are stubbed out (frequency 0,
; counter 0) so audio_play with a higher index is a no-op rather than a
; crash. Add the upstream rows here as we wire more events.
;=======================================================================================

NUM_SFX         = 5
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
; SFX parameter tables (subset of upstream Elite). Same byte values, just
; truncated to NUM_SFX rows. Add more entries as we wire new events.
;---------------------------------------------------------------------------------------

SFXPR:
        .byte 114                       ; 0 sfxplas
        .byte 112                       ; 1 sfxelas
        .byte 116                       ; 2 sfxhit
        .byte 119                       ; 3 sfxexpl
        .byte 240                       ; 4 sfxhyp1

SFXCNT:
        .byte 3                         ; 0 sfxplas (upstream 20, ~1/4)
        .byte 14                        ; 1 sfxelas
        .byte 12                        ; 2 sfxhit
        .byte 80                        ; 3 sfxexpl
        .byte 128                       ; 4 sfxhyp1

SFXFQ:
        .byte 16                        ; 0 sfxplas (upstream 69, ~2 octaves down)
        .byte 72                        ; 1 sfxelas
        .byte 208                       ; 2 sfxhit
        .byte 81                        ; 3 sfxexpl
        .byte 128                       ; 4 sfxhyp1

SFXCR:
        .byte %01000001                 ; 0 sfxplas (pulse + gate)
        .byte %00010001                 ; 1 sfxelas (triangle + gate)
        .byte %10000001                 ; 2 sfxhit  (noise + gate)
        .byte %10000001                 ; 3 sfxexpl (noise + gate)
        .byte %01000001                 ; 4 sfxhyp1 (pulse + gate)

SFXATK:
        .byte $01                       ; 0 sfxplas
        .byte $09                       ; 1 sfxelas
        .byte $20                       ; 2 sfxhit
        .byte $08                       ; 3 sfxexpl
        .byte $18                       ; 4 sfxhyp1

SFXSUS:
        .byte $D3                       ; 0 sfxplas (sustain D, release 3
                                        ;   = ~72ms fade after gate clears)
        .byte $F1                       ; 1 sfxelas
        .byte $E5                       ; 2 sfxhit
        .byte $FB                       ; 3 sfxexpl
        .byte $D8                       ; 4 sfxhyp1

SFXFRCH:
        .byte 254                       ; 0 sfxplas (-2 per frame: pitch drop)
        .byte 254                       ; 1 sfxelas (-2)
        .byte 243                       ; 2 sfxhit  (-13: fast drop, thump)
        .byte 255                       ; 3 sfxexpl (-1)
        .byte 68                        ; 4 sfxhyp1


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
; Title-screen music. This is a compact title-only SID sequencer: it owns all
; three voices during load_commander_screen and is explicitly stopped before
; the docked/full-game side starts, so it never competes with the flight SFX
; or engine drone.
;
; The original C64 Elite title tune is stored in C.THEME.bin and played by
; Dave Dunn's nibble-command music engine. Porting that full player is a
; larger job; this gives us the correct title-screen behaviour hook now and
; keeps the call sites shaped so the exact upstream player can replace it.
;---------------------------------------------------------------------------------------
title_music_start:
        jsr audio_init                  ; clear SFX/engine voices first

        ; Voice 1: triangle melody.
        lda #$08
        sta SID+$05
        lda #$A6
        sta SID+$06

        ; Voice 2: pulse bass.
        lda #$00
        sta SID+$09
        lda #$08
        sta SID+$0A                     ; 50% pulse width
        lda #$08
        sta SID+$0C
        lda #$84
        sta SID+$0D

        ; Voice 3: quiet saw harmony.
        lda #$08
        sta SID+$13
        lda #$43
        sta SID+$14

        lda #0
        sta title_music_idx
        sta title_music_timer
        lda #1
        sta title_music_active
        jmp title_music_next


title_music_stop:
        lda #0
        sta title_music_active
        sta title_music_timer
        sta SID+$04                     ; voice 1 off
        sta SID+$0B                     ; voice 2 off
        sta SID+$12                     ; voice 3 off
        sta engine_active               ; title used voice 3, so engine must re-arm
        rts


title_music_update:
        lda title_music_active
        beq _tmu_done
        lda title_music_timer
        beq title_music_next
        dec title_music_timer
        bne _tmu_done
        jmp title_music_next
_tmu_done:
        rts


title_music_next:
        ldx title_music_idx
        lda title_music_dur,x
        cmp #$ff
        bne _tmn_have_step
        lda #0
        sta title_music_idx
        tax
        lda title_music_dur,x

_tmn_have_step:
        sta title_music_timer

        ; Voice 1 melody.
        lda #%00010000                  ; triangle, gate off before retrigger
        sta SID+$04
        lda title_music_v1_lo,x
        sta SID+$00
        lda title_music_v1_hi,x
        beq _tmn_v1_rest
        sta SID+$01
        lda #%00010001                  ; triangle + gate
        sta SID+$04
        bra _tmn_voice2
_tmn_v1_rest:
        lda #0
        sta SID+$04

_tmn_voice2:
        ; Voice 2 bass.
        lda #%01000000                  ; pulse, gate off before retrigger
        sta SID+$0B
        lda title_music_v2_lo,x
        sta SID+$07
        lda title_music_v2_hi,x
        beq _tmn_v2_rest
        sta SID+$08
        lda #%01000001                  ; pulse + gate
        sta SID+$0B
        bra _tmn_voice3
_tmn_v2_rest:
        lda #0
        sta SID+$0B

_tmn_voice3:
        ; Voice 3 harmony.
        lda #%00100000                  ; saw, gate off before retrigger
        sta SID+$12
        lda title_music_v3_lo,x
        sta SID+$0E
        lda title_music_v3_hi,x
        beq _tmn_v3_rest
        sta SID+$0F
        lda #%00100001                  ; saw + gate
        sta SID+$12
        bra _tmn_advance
_tmn_v3_rest:
        lda #0
        sta SID+$12

_tmn_advance:
        inc title_music_idx
        rts


; SID frequency words are PAL-C64 values (985248 Hz clock), low byte first.
; A short looped title motif; replace with C.THEME.bin + upstream player when
; we port the full music engine.
title_music_dur:
        .byte 12, 12, 12, 18, 6, 12, 12, 12
        .byte 12, 18, 6, 12, 12, 12, 24, 12
        .byte $ff

title_music_v1_lo:
        .byte $ED, $13, $CE, $DA, $11, $CE, $13, $ED
        .byte $3B, $45, $11, $76, $DA, $11, $CE, $13
title_music_v1_hi:
        .byte $15, $1A, $22, $2B, $27, $22, $1A, $15
        .byte $17, $1D, $27, $2E, $2B, $27, $22, $1A

title_music_v2_lo:
        .byte $B4, $B4, $B4, $B4, $85, $85, $85, $85
        .byte $CF, $CF, $CF, $CF, $85, $85, $85, $85
title_music_v2_hi:
        .byte $08, $08, $08, $08, $06, $06, $06, $06
        .byte $05, $05, $05, $05, $06, $06, $06, $06

title_music_v3_lo:
        .byte $67, $67, $67, $67, $0A, $0A, $0A, $0A
        .byte $9D, $9D, $9D, $9D, $0A, $0A, $0A, $0A
title_music_v3_hi:
        .byte $11, $11, $11, $11, $0D, $0D, $0D, $0D
        .byte $0B, $0B, $0B, $0B, $0D, $0D, $0D, $0D

title_music_active: .byte 0
title_music_timer:  .byte 0
title_music_idx:    .byte 0

; X * 7 lookup: byte offset of voice X's register block.
audio_voice_base: .byte 0, 7, 14

so_count:       .byte 0, 0, 0           ; frames remaining for each voice
so_flag:        .byte 0, 0, 0           ; bit 7 = new, bits 0..5 = sfx idx + 1
so_pr:          .byte 0, 0, 0           ; current priority (decays)
so_frch:        .byte 0, 0, 0           ; signed per-frame freq drift
so_freq_hi:     .byte 0, 0, 0           ; running frequency-hi byte
so_cr:          .byte 0, 0, 0           ; control register value (for gate-off)
