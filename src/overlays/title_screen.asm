;=======================================================================================
; Title / attract screen body.
;
; Lives in the OVLTITLE overlay. ovl_title.asm builds the overlay PRG entry
; (a JMP that runs the banner DRAWSTRs and then drops into load_commander_screen)
; and includes this file. The body keeps its own scratch state (lcs_*) and
; reads resident routines (title_music_*, mveit / render / cockpit helpers)
; through the imported main.lbl labels.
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

; Title-screen tumble fractions added to two absolute angle counters every
; frame. Keeping the angles absolute (instead of accumulating MVS4 deltas)
; means the basis never drifts.
LCS_TITLE_YAW_FRAC_STEP   = 176         ; 0.688 angle units/frame ~= 48 deg/sec
LCS_TITLE_PITCH_FRAC_STEP = 132         ; 0.516 angle units/frame ~= 36 deg/sec

load_commander_screen:
        ; Reset title-loop tumble angles so every re-entry starts from the
        ; same pose.
        lda #0
        sta lcs_yaw_angle
        sta lcs_yaw_frac
        sta lcs_pitch_angle
        sta lcs_pitch_frac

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
        ; Title-screen tumble: cb_a_self_alpha/beta (the MVS5 fixed-step
        ; counters) are unused in the attract loop -- it drives rotation
        ; via MVS4 with a small alpha/beta below. Set to 0 so they don't
        ; accidentally compose if the loop later changes shape.
        lda #0
        sta cb_a_self_alpha
        sta cb_a_self_beta

        lda #<cobra_blueprint
        sta cb_a_blueprint_ptr
        lda #>cobra_blueprint
        sta cb_a_blueprint_ptr+1

        ; --- Cobra B: parked far away with no motion or self-rotation, never
        ;     drawn during attract. mveit_advance still touches it harmlessly.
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
        beq lcs_done
        cmp #$59                        ; ASCII uppercase Y
        beq lcs_done
        cmp #$79                        ; ASCII lowercase y from $D610
        beq lcs_done
        cmp #$CE                        ; shifted N (64tass PETSCII form)
        beq lcs_done
        cmp #$4E                        ; ASCII uppercase N
        beq lcs_done
        cmp #$6E                        ; ASCII lowercase n from $D610
        beq lcs_done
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

        ; The title Cobra is not a live MVEIT object. Keep it head-on during
        ; the incoming zoom, then rebuild its orientation from absolute angles
        ; every frame so the attract loop can run forever without matrix drift.
        lda lcs_zoom_active
        bne _lcs_orientation_ready
        jsr lcs_advance_title_angles
        lda #<cb_a_nosev
        sta cur_orient_ptr
        lda #>cb_a_nosev
        sta cur_orient_ptr+1
        jsr lcs_set_orientation_from_angles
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
; lcs_advance_title_angles / lcs_set_orientation_from_angles
;
; The attract-screen Cobra is deliberately not a live MVEIT object: we pin its
; centre at a fixed z each frame and only need a pleasant title tumble. Earlier
; builds accumulated MVS4 rotations without TIDY, which eventually let the basis
; drift into a sheared matrix and the ship collapsed into long diagonal lines.
;
; Instead, keep two absolute angle counters and rebuild an orthonormal yaw+pitch
; basis every frame:
;   nosev = ( sin(yaw)*cos(pitch),  sin(pitch),  cos(yaw)*cos(pitch) )
;   roofv = (-sin(yaw)*sin(pitch),  cos(pitch), -cos(yaw)*sin(pitch) )
;   sidev = ( cos(yaw),             0,          -sin(yaw) )
;
; The resulting vectors are written in the same $6000-scale 16-bit
; signed-magnitude layout as normal ship orientation blocks, so the renderer
; remains unchanged.
;---------------------------------------------------------------------------------------
lcs_advance_title_angles:
        lda lcs_yaw_frac
        clc
        adc #LCS_TITLE_YAW_FRAC_STEP
        sta lcs_yaw_frac
        bcc lcs_ata_pitch
        inc lcs_yaw_angle
lcs_ata_pitch:
        lda lcs_pitch_frac
        clc
        adc #LCS_TITLE_PITCH_FRAC_STEP
        sta lcs_pitch_frac
        bcc lcs_ata_done
        inc lcs_pitch_angle
lcs_ata_done:
        rts


lcs_set_orientation_from_angles:
        lda lcs_yaw_angle
        jsr smooth_signed_sin
        sta lcs_sin_y_mag
        stx lcs_sin_y_sgn
        lda lcs_yaw_angle
        clc
        adc #64                         ; cos(yaw) = sin(yaw + pi/2)
        jsr smooth_signed_sin
        sta lcs_cos_y_mag
        stx lcs_cos_y_sgn

        lda lcs_pitch_angle
        jsr smooth_signed_sin
        sta lcs_sin_p_mag
        stx lcs_sin_p_sgn
        lda lcs_pitch_angle
        clc
        adc #64                         ; cos(pitch) = sin(pitch + pi/2)
        jsr smooth_signed_sin
        sta lcs_cos_p_mag
        stx lcs_cos_p_sgn

        ldy #0

        ; --- nosev = (sinY*cosP, sinP, cosY*cosP) ---
        lda lcs_sin_y_sgn
        eor lcs_cos_p_sgn
        sta lcs_pack_sgn
        lda lcs_sin_y_mag
        sta lcs_mul_a
        lda lcs_cos_p_mag
        sta lcs_mul_b
        jsr lcs_mul_trig_mags
        jsr lcs_pack_axis

        lda lcs_sin_p_sgn
        sta lcs_pack_sgn
        lda lcs_sin_p_mag
        jsr lcs_pack_axis

        lda lcs_cos_y_sgn
        eor lcs_cos_p_sgn
        sta lcs_pack_sgn
        lda lcs_cos_y_mag
        sta lcs_mul_a
        lda lcs_cos_p_mag
        sta lcs_mul_b
        jsr lcs_mul_trig_mags
        jsr lcs_pack_axis

        ; --- roofv = (-sinY*sinP, cosP, -cosY*sinP) ---
        lda lcs_sin_y_sgn
        eor lcs_sin_p_sgn
        eor #$80
        sta lcs_pack_sgn
        lda lcs_sin_y_mag
        sta lcs_mul_a
        lda lcs_sin_p_mag
        sta lcs_mul_b
        jsr lcs_mul_trig_mags
        jsr lcs_pack_axis

        lda lcs_cos_p_sgn
        sta lcs_pack_sgn
        lda lcs_cos_p_mag
        jsr lcs_pack_axis

        lda lcs_cos_y_sgn
        eor lcs_sin_p_sgn
        eor #$80
        sta lcs_pack_sgn
        lda lcs_cos_y_mag
        sta lcs_mul_a
        lda lcs_sin_p_mag
        sta lcs_mul_b
        jsr lcs_mul_trig_mags
        jsr lcs_pack_axis

        ; --- sidev = (cosY, 0, -sinY) ---
        lda lcs_cos_y_sgn
        sta lcs_pack_sgn
        lda lcs_cos_y_mag
        jsr lcs_pack_axis

        jsr lcs_pack_zero

        lda lcs_sin_y_sgn
        eor #$80
        sta lcs_pack_sgn
        lda lcs_sin_y_mag
        jsr lcs_pack_axis
        rts


; Multiply two 0..255 trig magnitudes and return the /256 product in A.
lcs_mul_trig_mags:
        lda lcs_mul_a
        sta MULTINA
        lda #0
        sta MULTINA+1
        sta MULTINA+2
        sta MULTINA+3
        lda lcs_mul_b
        sta MULTINB
        lda #0
        sta MULTINB+1
        sta MULTINB+2
        sta MULTINB+3
        lda MULTOUT+1
        rts


; Convert magnitude A + sign lcs_pack_sgn into a $6000-scale orient component.
lcs_pack_axis:
        sta MULTINA
        lda #0
        sta MULTINA+1
        sta MULTINA+2
        sta MULTINA+3
        lda #ORIENT_ONE_HI
        sta MULTINB
        lda #0
        sta MULTINB+1
        sta MULTINB+2
        sta MULTINB+3
        lda MULTOUT
        sta (cur_orient_ptr),y
        iny
        lda MULTOUT+1
        and #$7F
        ora lcs_pack_sgn
        sta (cur_orient_ptr),y
        iny
        rts


lcs_pack_zero:
        lda #0
        sta (cur_orient_ptr),y
        iny
        sta (cur_orient_ptr),y
        iny
        rts


;---------------------------------------------------------------------------------------
; Title-screen strings + scratch state. All overlay-local.
;---------------------------------------------------------------------------------------
elite_banner:        .text "---- E L I T E ----", $00
load_cmdr_text:      .text "Load New Commander (Y/N)?", $00
copyright_text:      .text "(C) D.Braben & I.Bell 1985", $00

lcs_yaw_angle:       .byte 0
lcs_yaw_frac:        .byte 0
lcs_pitch_angle:     .byte 0
lcs_pitch_frac:      .byte 0
lcs_zoom_active:     .byte 0
lcs_zoom_lo:         .byte 0
lcs_zoom_hi:         .byte 0
lcs_sin_y_mag:       .byte 0
lcs_sin_y_sgn:       .byte 0
lcs_cos_y_mag:       .byte 0
lcs_cos_y_sgn:       .byte 0
lcs_sin_p_mag:       .byte 0
lcs_sin_p_sgn:       .byte 0
lcs_cos_p_mag:       .byte 0
lcs_cos_p_sgn:       .byte 0
lcs_mul_a:           .byte 0
lcs_mul_b:           .byte 0
lcs_pack_sgn:        .byte 0
