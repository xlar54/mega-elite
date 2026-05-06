;=======================================================================================
; audio.asm - SID-based sound effects, modelled on the C64 Elite NOISE pipeline.
;
; The original game keeps three voices on the primary SID busy with one sound
; effect each. NOISE picks the lowest-priority voice when a new effect is
; triggered, programs that voice's frequency / waveform / ADSR straight from
; parallel SFX tables, and a per-frame update routine ticks each active voice
; until its SOCNT counter expires (clearing the gate bit at that point).
;
; This port keeps the same shape and the same byte values for the four sound
; effects we currently use:
;
;   Index   Name      When
;   -----   --------  --------------------------------------
;     0     sfxplas   Pulse lasers fired by us (SPACE)
;     1     sfxelas   We were hit by a laser  (placeholder)
;     2     sfxhit    Other ship is exploding (cobra death)
;     3     sfxexpl   We died / collision     (placeholder)
;
; Sounds 4..15 from the upstream tables are stubbed out (frequency 0,
; counter 0) so audio_play with a higher index is a no-op rather than a
; crash. Add the upstream rows here as we wire more events.
;=======================================================================================

NUM_SFX         = 4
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

SFXCNT:
        .byte 3                         ; 0 sfxplas (upstream 20, ~1/4)
        .byte 14                        ; 1 sfxelas
        .byte 12                        ; 2 sfxhit
        .byte 80                        ; 3 sfxexpl

SFXFQ:
        .byte 16                        ; 0 sfxplas (upstream 69, ~2 octaves down)
        .byte 72                        ; 1 sfxelas
        .byte 208                       ; 2 sfxhit
        .byte 81                        ; 3 sfxexpl

SFXCR:
        .byte %01000001                 ; 0 sfxplas (pulse + gate)
        .byte %00010001                 ; 1 sfxelas (triangle + gate)
        .byte %10000001                 ; 2 sfxhit  (noise + gate)
        .byte %10000001                 ; 3 sfxexpl (noise + gate)

SFXATK:
        .byte $01                       ; 0 sfxplas
        .byte $09                       ; 1 sfxelas
        .byte $20                       ; 2 sfxhit
        .byte $08                       ; 3 sfxexpl

SFXSUS:
        .byte $D3                       ; 0 sfxplas (sustain D, release 3
                                        ;   = ~72ms fade after gate clears)
        .byte $F1                       ; 1 sfxelas
        .byte $E5                       ; 2 sfxhit
        .byte $FB                       ; 3 sfxexpl

SFXFRCH:
        .byte 254                       ; 0 sfxplas (-2 per frame: pitch drop)
        .byte 254                       ; 1 sfxelas (-2)
        .byte 243                       ; 2 sfxhit  (-13: fast drop, thump)
        .byte 255                       ; 3 sfxexpl (-1)


;---------------------------------------------------------------------------------------
; Per-voice runtime state.
;---------------------------------------------------------------------------------------
audio_idx:      .byte 0
audio_voice:    .byte 0
audio_base:     .byte 0
PULSEW:         .byte 2                 ; flips between 2 and 6 each frame
engine_active:  .byte 0                 ; 1 once the engine voice is gated on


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
; Engine drone frequency (16-bit). Below freq_hi=1 we have to use the lo
; byte to push the noise clock further down -- $00E0 (224) is a small step
; lower than $0100 (256), grainier but not radically.
ENGINE_FREQ_LO  = $E0
ENGINE_FREQ_HI  = $00

engine_update:
        ; Already running -> nothing to do.
        lda engine_active
        bne _eu_done

        ; First call: program voice 2 then gate it on.
        lda #ENGINE_FREQ_LO
        sta SID+$0E                     ; voice 2 freq lo
        lda #ENGINE_FREQ_HI
        sta SID+$0F                     ; voice 2 freq hi
        lda #$00
        sta SID+$13                     ; attack 0, decay 0
        lda #$40                        ; sustain 4 (~half of 7), release 0
        sta SID+$14
        lda #%10000001                  ; noise + gate
        sta SID+$12
        lda #1
        sta engine_active
_eu_done:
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

; X * 7 lookup: byte offset of voice X's register block.
audio_voice_base: .byte 0, 7, 14

so_count:       .byte 0, 0, 0           ; frames remaining for each voice
so_flag:        .byte 0, 0, 0           ; bit 7 = new, bits 0..5 = sfx idx + 1
so_pr:          .byte 0, 0, 0           ; current priority (decays)
so_frch:        .byte 0, 0, 0           ; signed per-frame freq drift
so_freq_hi:     .byte 0, 0, 0           ; running frequency-hi byte
so_cr:          .byte 0, 0, 0           ; control register value (for gate-off)
