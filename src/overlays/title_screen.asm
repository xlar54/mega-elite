;=======================================================================================
; Title / attract screen body.
;
; Lives in the OVLTITLE overlay. ovl_title.asm builds the overlay PRG entry
; (a JMP that runs the banner DRAWSTRs and then drops into load_commander_screen)
; and includes this file. The body keeps its own scratch state (lcs_*) and
; owns the title_music_* player locally and reads resident mveit / render /
; cockpit helpers through the imported main.lbl labels.
;=======================================================================================

;---------------------------------------------------------------------------------------
; load_commander_screen - attract loop. Caller has already drawn the cockpit
; chrome + ELITE banner + "Load New Commander (Y/N)?" prompt. This routine
; centres a tumbling Cobra in the viewport and waits for Y. Returns when Y
; is pressed; STOP also exits.
;---------------------------------------------------------------------------------------
; Attract-screen final distance, matching Elite TITLE's ldy #210 + final z_hi=1:
;   z = 1 * 256 + 210 = 466. The title overlay starts much farther out,
;   zooms quickly to this distance, then begins the tumble.
LCS_Z_DIST       = 466
LCS_Z_START_DIST = 4096
LCS_ZOOM_STEP    = 96

load_commander_screen:
        lda #0
        sta title_load_requested
        lda #1
        sta lcs_zoom_active
        lda #<LCS_Z_START_DIST
        sta lcs_zoom_lo
        lda #>LCS_Z_START_DIST
        sta lcs_zoom_hi

        ; --- Cobra A: centred, identity orientation; zoom first, then tumble ---
        lda #0
        sta cb_a_wx_lo
        sta cb_a_wx_hi
        sta cb_a_wx_sgn
        sta cb_a_wy_lo
        sta cb_a_wy_hi
        sta cb_a_wy_sgn
        sta cb_a_z_sgn
        lda #<LCS_Z_START_DIST
        sta cb_a_zdist
        lda #>LCS_Z_START_DIST
        sta cb_a_zdist+1

        lda #<cb_a_nosev
        sta cur_orient_ptr
        lda #>cb_a_nosev
        sta cur_orient_ptr+1
        lda #0
        jsr set_orientation_from_yaw

        lda #0
        sta cb_a_speed
        ; Original TITLE uses permanent roll/pitch counters ($7f) and runs
        ; the normal MVEIT ship-rotation path for the attract Cobra.
        lda #$7F
        sta cb_a_self_alpha
        sta cb_a_self_beta

        lda #<cobra_blueprint
        sta cb_a_blueprint_ptr
        lda #>cobra_blueprint
        sta cb_a_blueprint_ptr+1

        ; --- Cobra B: parked far away with no motion or self-rotation, never
        ;     drawn during attract.
        lda #0
        sta cb_b_wx_lo
        sta cb_b_wx_hi
        sta cb_b_wx_sgn
        sta cb_b_wy_lo
        sta cb_b_wy_hi
        sta cb_b_wy_sgn
        sta cb_b_z_sgn
        lda #<COBRA_Z_MAX
        sta cb_b_zdist
        lda #>COBRA_Z_MAX
        sta cb_b_zdist+1

        lda #<cb_b_nosev
        sta cur_orient_ptr
        lda #>cb_b_nosev
        sta cur_orient_ptr+1
        lda #0
        jsr set_orientation_from_yaw

        lda #0
        sta cb_b_speed
        sta cb_b_self_alpha
        sta cb_b_self_beta

        ; --- Player: stationary, no rotation, no fire/death state ---
        lda #0
        sta player_speed
        sta cb_roll_rate
        sta cb_pitch_rate
        sta cb_pitch_rate_hi
        sta cb_current_view
        sta cb_fire_cd
        sta cb_fire_flash
        sta cb_death_flash

        lda #COBRA_HP_MAX
        sta cb_hp
        lda #COBRA_COLOR
        sta cb_color

        lda #`CHAR_DATA_ALT
        sta bitmap_draw_bank

        ; Drain any keys queued before we got here.
        lda #0
        sta $D610
        sta $D610
        sta $D610
        jsr title_music_start

_lcs_loop:
        ; -------- STOP key (row 7 col 7) -> bail out --------
        lda #$7F
        sta $DC00
        lda $DC01
        and #$80
        beq lcs_done
        lda #$FF
        sta $DC00                       ; release keyboard rows before reading $D610

        ; -------- $D610 buffer: Y/N exits the attract loop, others ignored --
        ; Process AT MOST ONE buffered key per frame, same drain-cap rule the
        ; in-game loop uses. A repeated key (or any key the firmware keeps
        ; pushing into the buffer) was previously able to spin _lcs_drain
        ; forever and never reach _lcs_render.
        lda $D610
        beq _lcs_render
        sta cb_tmp
        lda #0
        sta $D610
        lda cb_tmp
        cmp #$D9                        ; shifted Y (64tass PETSCII form)
        beq lcs_yes
        cmp #$59                        ; ASCII uppercase Y
        beq lcs_yes
        cmp #$79                        ; ASCII lowercase y from $D610
        beq lcs_yes
        cmp #$CE                        ; shifted N (64tass PETSCII form)
        beq lcs_no
        cmp #$4E                        ; ASCII uppercase N
        beq lcs_no
        cmp #$6E                        ; ASCII lowercase n from $D610
        beq lcs_no
        ; ignore everything else -- fall through to render this frame

_lcs_render:
        jsr title_music_update

        ; Re-anchor A at the centre every frame. The full mveit pipeline is
        ; bypassed below, but this keeps cb_a_w* clean in case anything else
        ; touches them between frames. Mirrors Elite TITLE's TLL2 loop, which
        ; forcibly stores 0 into x_lo/y_lo and distaway into z_lo every frame
        ; right before drawing.
        lda #0
        sta cb_a_wx_lo
        sta cb_a_wx_hi
        sta cb_a_wx_sgn
        sta cb_a_wy_lo
        sta cb_a_wy_hi
        sta cb_a_wy_sgn
        sta cb_a_z_sgn
        jsr lcs_update_zoom_distance

        ; Keep the Cobra head-on during the incoming zoom. Once it reaches the
        ; normal title distance, use the same MVEIT self-rotation path that the
        ; original TITLE routine uses for its permanent roll/pitch counters.
        lda lcs_zoom_active
        bne _lcs_orientation_ready
        inc mcnt
        ldx #0
        jsr mveit_advance_one
_lcs_orientation_ready:

        jsr cockpit_select_back_buffer
        lda #$00
        jsr clear_bitmap_viewport
        ; Original title/load screen uses a clean black backdrop; leave the
        ; starfield for the in-game cockpit loop.

        ; Render only Cobra A.
        lda #COBRA_COLOR
        sta cb_color
        lda #<cb_a_nosev
        sta cur_orient_ptr
        lda #>cb_a_nosev
        sta cur_orient_ptr+1
        lda cb_a_wx_lo
        sta tgt_wx_lo
        lda cb_a_wx_hi
        sta tgt_wx_hi
        lda cb_a_wx_sgn
        sta tgt_wx_sgn
        lda cb_a_wy_lo
        sta tgt_wy_lo
        lda cb_a_wy_hi
        sta tgt_wy_hi
        lda cb_a_wy_sgn
        sta tgt_wy_sgn
        lda cb_a_zdist
        sta tgt_wz_lo
        lda cb_a_zdist+1
        sta tgt_wz_hi
        lda cb_a_z_sgn
        sta tgt_wz_sgn
        jsr compute_target_camera_position
        lda cb_a_blueprint_ptr
        sta cb_dma_bp_src
        lda cb_a_blueprint_ptr+1
        sta cb_dma_bp_src+1
        jsr load_blueprint_to_cache
        jsr draw_cobra_at

        jsr draw_cockpit_border
        jsr wait_vblank
        jsr cockpit_flip_buffers
        jmp _lcs_loop

lcs_yes:
        lda #1
        sta title_load_requested
        bra lcs_done

lcs_no:
        stz title_load_requested
lcs_done:
        jsr title_music_stop
        rts


;---------------------------------------------------------------------------------------
; lcs_update_zoom_distance
;
; Pull the title Cobra in from the distance, then pin it at the original
; final title distance for the regular tumble.
;---------------------------------------------------------------------------------------
lcs_update_zoom_distance:
        lda lcs_zoom_active
        bne lcs_uz_zooming

        lda #<LCS_Z_DIST
        sta cb_a_zdist
        lda #>LCS_Z_DIST
        sta cb_a_zdist+1
        rts

lcs_uz_zooming:
        sec
        lda lcs_zoom_lo
        sbc #<LCS_ZOOM_STEP
        sta lcs_zoom_lo
        lda lcs_zoom_hi
        sbc #>LCS_ZOOM_STEP
        sta lcs_zoom_hi

        lda lcs_zoom_hi
        cmp #>LCS_Z_DIST
        bcc lcs_uz_clamp
        bne lcs_uz_store
        lda lcs_zoom_lo
        cmp #<LCS_Z_DIST
        bcc lcs_uz_clamp
        beq lcs_uz_clamp

lcs_uz_store:
        lda lcs_zoom_lo
        sta cb_a_zdist
        lda lcs_zoom_hi
        sta cb_a_zdist+1
        rts

lcs_uz_clamp:
        lda #0
        sta lcs_zoom_active
        lda #<LCS_Z_DIST
        sta lcs_zoom_lo
        sta cb_a_zdist
        lda #>LCS_Z_DIST
        sta lcs_zoom_hi
        sta cb_a_zdist+1
        rts


;---------------------------------------------------------------------------------------
; Title-screen strings + scratch state. All overlay-local.
;---------------------------------------------------------------------------------------
elite_banner:        .text "---- E L I T E ----", $00
load_cmdr_text:      .text "Load New Commander (Y/N)?", $00
copyright_text:      .text "(C) D.Braben & I.Bell 1985", $00

lcs_zoom_active:     .byte 0
lcs_zoom_lo:         .byte 0
lcs_zoom_hi:         .byte 0
