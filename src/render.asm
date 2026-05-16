;=======================================================================================
; render.asm - 3D wireframe renderer (rotation, projection, face cull, edge clip).
;
; Single-pass rasteriser modelled on Elite's LL9, simplified for one ship at
; a time:
;
;   1. set_orientation_from_yaw / compute_effective_orientation prepare the
;      effective per-axis orientation (eff_*) for the ship being drawn.
;   2. compute_target_camera_position derives the ship's centre in camera
;      coordinates from its world-space position and the player's view.
;   3. setup_blueprint_state caches per-ship vertex/edge/face counts and table
;      pointers from the active blueprint header.
;   4. draw_cobra_at walks vertices through rotate_vertex_combined +
;      project_rotated to fill vertex_screen_*, runs compute_face_visibility,
;      then walks edges -- prepare_clipped_edge_line clips off-screen endpoints
;      to the near plane via clip_endpoint_to_near + project_clipped_endpoint.
;
; State here is the per-frame scratch that's rebuilt every render call. The
; per-ship persistent state (cb_a_/cb_b_*, eff_*, cur_*, target_*, tgt_*)
; lives in cobra.asm for now and is referenced cross-file -- nothing here is
; ZP-cheap-scoped except the routines' own local _foo labels.
;=======================================================================================

;---------------------------------------------------------------------------------------
; set_orientation_from_yaw - fill the 18-byte orientation block at
; cur_orient_ptr with the nosev/roofv/sidev triple corresponding to a pure
; yaw rotation around world Y axis. Used at setup time (and any time we
; want to reset a ship's facing from a single angle).
;
; Inputs:  cur_orient_ptr -> destination 18-byte block
;          A = yaw angle (0..255 = 0..2pi)
;
; Output vectors, upstream Elite 16-bit signed-magnitude (6 bytes each:
; x_lo, x_hi, y_lo, y_hi, z_lo, z_hi), $6000 = +1.0 / $E000 = -1.0:
;   nosev = ( sin(y),   0,    cos(y))      (yaw=0 -> nose at +z = forward)
;   roofv = ( 0,      $6000,  0      )
;   sidev = ( cos(y),   0,   -sin(y))
;
; Nose convention: yaw=0 puts nosev at +z (forward / away from camera).
; This DEVIATES from upstream Elite's ZINF, which uses -z (nose toward
; camera). We picked +z because the renderer was originally built around
; that convention; flipping would require re-doing the projection +
; face-cull sign discipline. zinf in inwk.asm matches this convention so
; the two orient writers agree.
;
; smooth_signed_sin returns A = magnitude (0..255) and X = sign byte (bit
; 7 set if negative). We rescale magnitude to the Elite $6000 scale by
; multiplying by 96 (ORIENT_ONE_HI), giving a 16-bit product whose lo+hi
; bytes go straight into the orient slots. For an exact unit value
; (sin=$FF), the result is $5FA0 instead of $6000 -- a 0.4% rounding
; shortfall that TIDY's NORM step is designed to absorb.
;---------------------------------------------------------------------------------------
set_orientation_from_yaw:
        pha
        jsr smooth_signed_sin           ; A = mag (0..255), X = sgn byte
        sta _sof_sin_mag
        stx _sof_sin_sgn
        pla
        clc
        adc #64                         ; cos(y) = sin(y + pi/2)
        jsr smooth_signed_sin
        sta _sof_cos_mag
        stx _sof_cos_sgn

        ; --- nosev = (sin, 0, cos) ---
        ldy #0
        lda _sof_sin_sgn
        sta _sof_pack_sgn
        lda _sof_sin_mag
        jsr _sof_pack_axis              ; nosev_x_lo / _hi at offsets 0/1
        ; nosev_y = (0, 0)
        lda #0
        sta (cur_orient_ptr),y
        iny
        sta (cur_orient_ptr),y
        iny
        lda _sof_cos_sgn
        sta _sof_pack_sgn
        lda _sof_cos_mag
        jsr _sof_pack_axis              ; nosev_z at offsets 4/5

        ; --- roofv = (0, $6000, 0) ---
        lda #0
        sta (cur_orient_ptr),y          ; roofv_x_lo
        iny
        sta (cur_orient_ptr),y          ; roofv_x_hi
        iny
        sta (cur_orient_ptr),y          ; roofv_y_lo
        iny
        lda #ORIENT_ONE_HI              ; +1.0
        sta (cur_orient_ptr),y          ; roofv_y_hi
        iny
        lda #0
        sta (cur_orient_ptr),y          ; roofv_z_lo
        iny
        sta (cur_orient_ptr),y          ; roofv_z_hi
        iny

        ; --- sidev = (cos, 0, -sin) ---
        lda _sof_cos_sgn
        sta _sof_pack_sgn
        lda _sof_cos_mag
        jsr _sof_pack_axis              ; sidev_x
        ; sidev_y = (0, 0)
        lda #0
        sta (cur_orient_ptr),y
        iny
        sta (cur_orient_ptr),y
        iny
        lda _sof_sin_sgn
        eor #$80                        ; -sin sign
        sta _sof_pack_sgn
        lda _sof_sin_mag
        jsr _sof_pack_axis              ; sidev_z
        rts


;---------------------------------------------------------------------------------------
; _sof_pack_axis - convert (mag in A, sign in _sof_pack_sgn) to a 16-bit
; Elite $6000-scale (lo, hi) pair, write at (cur_orient_ptr),y and ,y+1,
; advance Y to Y+2.
;---------------------------------------------------------------------------------------
_sof_pack_axis:
        sta MULTINA                     ; A * 96 via HW multiplier
        lda #0
        sta MULTINA+1
        sta MULTINA+2
        sta MULTINA+3
        lda #ORIENT_ONE_HI              ; 96 = $60
        sta MULTINB
        lda #0
        sta MULTINB+1
        sta MULTINB+2
        sta MULTINB+3
        lda MULTOUT                     ; lo byte of mag*96
        sta (cur_orient_ptr),y
        iny
        lda MULTOUT+1                   ; hi byte (max 95.6 = $5F for mag=255)
        and #$7F                        ; ensure sign bit clear (always is)
        ora _sof_pack_sgn               ; restore sign
        sta (cur_orient_ptr),y
        iny
        rts

_sof_sin_mag:  .byte 0
_sof_sin_sgn:  .byte 0
_sof_cos_mag:  .byte 0
_sof_cos_sgn:  .byte 0
_sof_pack_sgn: .byte 0


;---------------------------------------------------------------------------------------
; compute_effective_orientation - unpack the active ship's 16-bit orient
; block into the eff_*_mag/_sgn 8-bit per-component scratch consumed by
; rotate_loaded_vector_combined.
;
; The orient block is upstream Elite shape: 18 bytes, three 6-byte vectors,
; each component a (lo, hi) pair where bit 7 of hi is the sign and bits
; 0..6 of hi (plus the lo byte) are the 15-bit magnitude. ORIENT_ONE_HI =
; $60 represents +1.0.
;
; The renderer's matrix-vector multiply (elite_fmltu) takes 8-bit
; magnitudes in the historic 0..255 range. Storage is on the upstream
; Elite $6000 = 1.0 scale (15-bit magnitude across (lo, hi & $7F)), so
; each (lo, hi) pair is rescaled up to 0..255 via _ceo_unpack_axis (HW
; 16-bit divide, full_mag / 96, clamped at $FF). The lo byte is folded
; into the magnitude per upstream LL21 -- crucial for MVS4 rotations
; whose per-frame change lives in lo until ~3 frames overflow into hi.
; This keeps world geometry / Z constants / blueprint vertex magnitudes
; on their historic scale while storage matches Elite's full precision.
;
; Inputs:  cur_orient_ptr -> 18-byte orient block
; Outputs: eff_nosev_*, eff_roofv_*, eff_sidev_* (mag + sgn per component)
;---------------------------------------------------------------------------------------
compute_effective_orientation:
        ; --- nosev (offsets 1, 3, 5 are the hi bytes) ---
        ldy #1
        jsr _ceo_unpack_axis
        sta eff_nosev_xmag
        lda ceo_sgn
        sta eff_nosev_xsgn

        ldy #3
        jsr _ceo_unpack_axis
        sta eff_nosev_ymag
        lda ceo_sgn
        sta eff_nosev_ysgn

        ldy #5
        jsr _ceo_unpack_axis
        sta eff_nosev_zmag
        lda ceo_sgn
        sta eff_nosev_zsgn

        ; --- roofv (vector base +6; hi bytes at +7, +9, +11) ---
        ldy #7
        jsr _ceo_unpack_axis
        sta eff_roofv_xmag
        lda ceo_sgn
        sta eff_roofv_xsgn

        ldy #9
        jsr _ceo_unpack_axis
        sta eff_roofv_ymag
        lda ceo_sgn
        sta eff_roofv_ysgn

        ldy #11
        jsr _ceo_unpack_axis
        sta eff_roofv_zmag
        lda ceo_sgn
        sta eff_roofv_zsgn

        ; --- sidev (vector base +12; hi bytes at +13, +15, +17) ---
        ldy #13
        jsr _ceo_unpack_axis
        sta eff_sidev_xmag
        lda ceo_sgn
        sta eff_sidev_xsgn

        ldy #15
        jsr _ceo_unpack_axis
        sta eff_sidev_ymag
        lda ceo_sgn
        sta eff_sidev_ysgn

        ldy #17
        jsr _ceo_unpack_axis
        sta eff_sidev_zmag
        lda ceo_sgn
        sta eff_sidev_zsgn
        rts


;---------------------------------------------------------------------------------------
; _ceo_unpack_axis - read one orient (lo, hi) pair and produce a rescaled
; 8-bit magnitude (0..255) plus sign byte (bit 7 of hi).
;
; Folds the lo byte into the magnitude before rescaling. This matches
; upstream Elite's LL21 (elite-source.asm:37926), which does
; `asl lo / rol hi` to incorporate the top bit of lo into the magnitude
; before LL28's 256/Q divide. Without this, MVS4 rotations whose per-
; frame contribution lives in the lo byte (rate=1 only adds 96 raw per
; frame, sub-hi for the first ~3 frames) are invisible to the renderer
; -- the ship appears static, then "jumps" when lo finally overflows
; into hi. With the lo byte folded in, motion is smooth.
;
; Implemented as a 16-bit divide: numerator = (|hi| << 8) | lo (full
; 15-bit magnitude on the $6000 = 1.0 scale), divisor = 96. Result is
; 0..256, clamped to 0..255.
;
; Inputs:  Y = hi-byte offset within orient block (lo byte at Y-1)
;          cur_orient_ptr -> orient block
; Outputs: A = rescaled magnitude (0..255, where $FF = 1.0)
;          ceo_sgn = sign byte (bit 7 only)
;---------------------------------------------------------------------------------------
_ceo_unpack_axis:
        lda (cur_orient_ptr),y          ; hi byte
        sta ceo_hi
        and #$80
        sta ceo_sgn
        dey
        lda (cur_orient_ptr),y          ; lo byte
        sta MULTINA                     ; numerator low = lo
        iny
        lda ceo_hi
        and #$7F                        ; hi mag bits (0..96)
        sta MULTINA+1                   ; numerator high = |hi|
        lda #0
        sta MULTINA+2
        sta MULTINA+3
        lda #96                         ; divisor = 96 ($60 = 1.0 -> output $100, clamp $FF)
        sta MULTINB
        lda #0
        sta MULTINB+1
        sta MULTINB+2
        sta MULTINB+3
_ceo_up_wait:
        bit DIVBUSY
        bmi _ceo_up_wait
        lda DIVOUT+5                    ; quotient hi
        bne _ceo_up_clamp               ; overflows 8 bits ($60 scale -> $100)
        lda DIVOUT+4
        rts
_ceo_up_clamp:
        lda #$FF
        rts


;---------------------------------------------------------------------------------------
; unscale_orient_mag - 8-bit rescale: hi-byte mag (0..96) -> 0..255 scale.
; Used by compute_ship_velocity, which works from the hi byte alone (per-
; frame velocity precision is dominated by the speed * mag product, not
; sub-hi orient precision -- the lo byte fold matters most for direct
; visual orientation, which compute_effective_orientation handles via
; _ceo_unpack_axis above).
;
; Inputs:  A = magnitude on $60 scale (0..96)
; Outputs: A = magnitude on $FF scale (0..255, clamped at $FF)
;---------------------------------------------------------------------------------------
unscale_orient_mag:
        sta MULTINA+1                   ; A << 8 = A * 256 (numerator)
        lda #0
        sta MULTINA
        sta MULTINA+2
        sta MULTINA+3
        lda #96                         ; divisor = 96
        sta MULTINB
        lda #0
        sta MULTINB+1
        sta MULTINB+2
        sta MULTINB+3
_uom_wait:
        bit DIVBUSY
        bmi _uom_wait
        lda DIVOUT+5                    ; quotient hi
        bne _uom_clamp                  ; quotient overflows 8 bits
        lda DIVOUT+4
        rts
_uom_clamp:
        lda #$FF
        rts


ceo_hi:  .byte 0
ceo_sgn: .byte 0


;---------------------------------------------------------------------------------------
; rotate_vertex_combined / rotate_loaded_vector_combined - apply the active
; ship's effective orientation matrix (camera-rotated nosev/roofv/sidev) to
; either a blueprint vertex (rotate_vertex_combined loads from cb_vptr) or a
; pre-loaded vector in rv_*+cb_sign (rotate_loaded_vector_combined skips the
; load).
;
; Matrix-vector multiply: r = vx*sidev + vy*roofv + vz*nosev (each in camera frame).
;   rx_axis = vx*eff_sidev_x + vy*eff_roofv_x + vz*eff_nosev_x
;   ry_axis = vx*eff_sidev_y + vy*eff_roofv_y + vz*eff_nosev_y
;   rz_axis = vx*eff_sidev_z + vy*eff_roofv_z + vz*eff_nosev_z
;
; Caller must have run compute_effective_orientation this frame so the eff_*
; vectors describe the ship's orientation in current camera frame.
;
; Inputs (loaded variant): cb_vptr -> 4-byte vertex prefix (xmag, ymag, zmag, sign byte)
; Inputs (both): eff_nosev_*, eff_roofv_*, eff_sidev_* (mag + sgn per component)
; Outputs: rx_mag/sgn, ry_mag/sgn, rz_mag/sgn (camera-frame rotated vector)
;---------------------------------------------------------------------------------------
rotate_vertex_combined:
        ldy #0
        lda (cb_vptr),y
        sta rv_xmag
        iny
        lda (cb_vptr),y
        sta rv_ymag
        iny
        lda (cb_vptr),y
        sta rv_zmag
        iny
        lda (cb_vptr),y
        sta cb_sign

rotate_loaded_vector_combined:
        ; --- rx_axis = vx*eff_sidev_x + vy*eff_roofv_x + vz*eff_nosev_x ---

        ; p1 = vx * eff_sidev_x
        lda eff_sidev_xmag
        sta em_Q
        lda rv_xmag
        jsr elite_fmltu
        sta sa_a_mag
        lda cb_sign                     ; sgn_x in bit 7
        eor eff_sidev_xsgn
        and #$80
        sta sa_a_sgn

        ; p2 = vy * eff_roofv_x
        lda eff_roofv_xmag
        sta em_Q
        lda rv_ymag
        jsr elite_fmltu
        sta sa_b_mag
        lda cb_sign                     ; sgn_y bit 6 -> bit 7
        and #$40
        asl
        eor eff_roofv_xsgn
        and #$80
        sta sa_b_sgn

        jsr signed_add
        sta sa_a_mag
        stx sa_a_sgn

        ; p3 = vz * eff_nosev_x
        lda eff_nosev_xmag
        sta em_Q
        lda rv_zmag
        jsr elite_fmltu
        sta sa_b_mag
        lda cb_sign                     ; sgn_z bit 5 -> bit 7
        and #$20
        asl
        asl
        eor eff_nosev_xsgn
        and #$80
        sta sa_b_sgn

        jsr signed_add
        sta rx_mag
        stx rx_sgn

        ; --- ry_axis = vx*eff_sidev_y + vy*eff_roofv_y + vz*eff_nosev_y ---

        ; p1 = vx * eff_sidev_y
        lda eff_sidev_ymag
        sta em_Q
        lda rv_xmag
        jsr elite_fmltu
        sta sa_a_mag
        lda cb_sign
        eor eff_sidev_ysgn
        and #$80
        sta sa_a_sgn

        ; p2 = vy * eff_roofv_y
        lda eff_roofv_ymag
        sta em_Q
        lda rv_ymag
        jsr elite_fmltu
        sta sa_b_mag
        lda cb_sign
        and #$40
        asl
        eor eff_roofv_ysgn
        and #$80
        sta sa_b_sgn

        jsr signed_add
        sta sa_a_mag
        stx sa_a_sgn

        ; p3 = vz * eff_nosev_y
        lda eff_nosev_ymag
        sta em_Q
        lda rv_zmag
        jsr elite_fmltu
        sta sa_b_mag
        lda cb_sign
        and #$20
        asl
        asl
        eor eff_nosev_ysgn
        and #$80
        sta sa_b_sgn

        jsr signed_add
        sta ry_mag
        stx ry_sgn

        ; --- rz_axis = vx*eff_sidev_z + vy*eff_roofv_z + vz*eff_nosev_z ---

        ; p1 = vx * eff_sidev_z
        lda eff_sidev_zmag
        sta em_Q
        lda rv_xmag
        jsr elite_fmltu
        sta sa_a_mag
        lda cb_sign
        eor eff_sidev_zsgn
        and #$80
        sta sa_a_sgn

        ; p2 = vy * eff_roofv_z
        lda eff_roofv_zmag
        sta em_Q
        lda rv_ymag
        jsr elite_fmltu
        sta sa_b_mag
        lda cb_sign
        and #$40
        asl
        eor eff_roofv_zsgn
        and #$80
        sta sa_b_sgn

        jsr signed_add
        sta sa_a_mag
        stx sa_a_sgn

        ; p3 = vz * eff_nosev_z
        lda eff_nosev_zmag
        sta em_Q
        lda rv_zmag
        jsr elite_fmltu
        sta sa_b_mag
        lda cb_sign
        and #$20
        asl
        asl
        eor eff_nosev_zsgn
        and #$80
        sta sa_b_sgn

        jsr signed_add
        sta rz_mag
        stx rz_sgn
        rts


rv_xmag: .byte 0
rv_ymag: .byte 0
rv_zmag: .byte 0


;---------------------------------------------------------------------------------------
; project_rotated - given rx_*/ry_*/rz_* (sign-magnitude rotated local coords),
; add the camera-space target centre and perspective-project to screen.
;
; Camera-space centre = (0, target_cy_world, target_cz_world). The line drawer
; uses a plot-time viewport clip while the Cobra is being drawn. Camera-space
; x/y/z are stored for every vertex so edges with one unsafe endpoint can be
; clipped to COBRA_NEAR_Z instead of being dropped completely.
;---------------------------------------------------------------------------------------
project_rotated:
        ; --- camera-space z = target_cz_world + rz ---
        lda target_cz_world_lo
        sta ca_base_lo
        lda target_cz_world_hi
        sta ca_base_hi
        lda target_cz_world_sgn
        sta ca_base_sgn
        lda rz_mag
        sta ca_delta_mag
        lda rz_sgn
        sta ca_delta_sgn
        jsr camera_axis_add

        ldx cb_idx
        lda ca_out_lo
        sta vertex_cam_z_lo,x
        lda ca_out_hi
        sta vertex_cam_z_hi,x
        lda ca_out_sgn
        sta vertex_cam_z_sgn,x

        lda ca_out_lo
        sta cb_wz
        lda ca_out_hi
        sta cb_wz+1

        ; --- camera-space x = target_cx_world + rx ---
        lda target_cx_world_lo
        sta ca_base_lo
        lda target_cx_world_hi
        sta ca_base_hi
        lda target_cx_world_sgn
        sta ca_base_sgn
        lda rx_mag
        sta ca_delta_mag
        lda rx_sgn
        sta ca_delta_sgn
        jsr camera_axis_add

        ; Stash the camera-space x sign so the screen-x branch below knows
        ; which side of the screen this vertex falls on (camera_axis_add output
        ; will be clobbered by the screen_y axis-add later).
        lda ca_out_sgn
        sta _pr_cx_sgn
        ldx cb_idx
        lda ca_out_lo
        sta vertex_cam_x_lo,x
        lda ca_out_hi
        sta vertex_cam_x_hi,x
        lda ca_out_sgn
        sta vertex_cam_x_sgn,x

        ; --- camera-space y = target_cy_world + ry ---
        lda target_cy_world_lo
        sta ca_base_lo
        lda target_cy_world_hi
        sta ca_base_hi
        lda target_cy_world_sgn
        sta ca_base_sgn
        lda ry_mag
        sta ca_delta_mag
        lda ry_sgn
        sta ca_delta_sgn
        jsr camera_axis_add

        ldx cb_idx
        lda ca_out_lo
        sta vertex_cam_y_lo,x
        lda ca_out_hi
        sta vertex_cam_y_hi,x
        lda ca_out_sgn
        sta vertex_cam_y_sgn,x

        ; Unsafe/near-plane vertices keep their camera-space coordinates for
        ; edge clipping, but skip perspective division here.
        lda vertex_cam_z_sgn,x
        bmi _pr_invalid                 ; behind camera
        lda vertex_cam_z_hi,x
        bne _pr_zok
        lda vertex_cam_z_lo,x
        cmp #COBRA_NEAR_Z
        bcc _pr_invalid
_pr_zok:
        lda vertex_cam_z_lo,x
        sta cb_wz
        lda vertex_cam_z_hi,x
        sta cb_wz+1

        ; --- screen_x = (cx_world * 256) / wz ---
        lda #0
        sta MULTINA
        sta MULTINA+3
        lda vertex_cam_x_lo,x
        sta MULTINA+1
        lda vertex_cam_x_hi,x
        sta MULTINA+2
        lda cb_wz
        sta MULTINB
        lda cb_wz+1
        sta MULTINB+1
        lda #0
        sta MULTINB+2
        sta MULTINB+3
_pr_xwait:
        bit DIVBUSY
        bmi _pr_xwait
        lda DIVOUT+5
        beq _pr_xq_ok
        bit _pr_cx_sgn
        bmi _pr_xoverflow_neg
        lda #0
        sta _pr_xlo
        lda #2
        sta _pr_xhi
        jmp _pr_xdone
_pr_xoverflow_neg:
        lda #0
        sta _pr_xlo
        lda #$FF
        sta _pr_xhi
        jmp _pr_xdone
_pr_xq_ok:
        lda DIVOUT+4
        bit _pr_cx_sgn
        bmi _pr_xneg
        clc
        adc #<COBRA_CX
        sta _pr_xlo
        lda #>COBRA_CX
        adc #0
        sta _pr_xhi
        jmp _pr_xdone
_pr_xneg:
        sta cb_tmp
        sec
        lda #<COBRA_CX
        sbc cb_tmp
        sta _pr_xlo
        lda #>COBRA_CX
        sbc #0
        sta _pr_xhi
_pr_xdone:

        ; --- screen_y ---
        ldx cb_idx
        lda #0
        sta MULTINA
        sta MULTINA+3
        lda vertex_cam_y_lo,x
        sta MULTINA+1
        lda vertex_cam_y_hi,x
        sta MULTINA+2
        lda cb_wz
        sta MULTINB
        lda cb_wz+1
        sta MULTINB+1
        lda #0
        sta MULTINB+2
        sta MULTINB+3
_pr_ywait:
        bit DIVBUSY
        bmi _pr_ywait
        lda DIVOUT+4
        sta _pr_ylo
        lda DIVOUT+5
        sta _pr_yhi
        bit vertex_cam_y_sgn,x
        bmi _pr_yneg
        ; positive camera-y -> screen_y = CY - q
        sec
        lda #COBRA_CY
        sbc _pr_ylo
        sta _pr_ylo
        lda #0
        sbc _pr_yhi
        sta _pr_yhi
        jmp _pr_ystore
_pr_yneg:
        ; negative camera-y -> screen_y = CY + q
        clc
        lda #COBRA_CY
        adc _pr_ylo
        sta _pr_ylo
        lda #0
        adc _pr_yhi
        sta _pr_yhi
_pr_ystore:
        ldx cb_idx
        lda _pr_ylo
        sta vertex_screen_y,x
        lda _pr_yhi
        sta vertex_screen_y_hi,x
        lda _pr_xlo
        sta vertex_screen_x_lo,x
        lda _pr_xhi
        sta vertex_screen_x_hi,x
        lda #1
        sta vertex_screen_valid,x
        rts

_pr_invalid:
        ldx cb_idx
        lda #0
        sta vertex_screen_x_lo,x
        lda #2
        sta vertex_screen_x_hi,x
        lda #255
        sta vertex_screen_y,x
        lda #0
        sta vertex_screen_y_hi,x
        lda #0
        sta vertex_screen_valid,x
        rts

_pr_xlo:    .byte 0
_pr_xhi:    .byte 0
_pr_cx_sgn: .byte 0
_pr_ylo:    .byte 0
_pr_yhi:    .byte 0


;---------------------------------------------------------------------------------------
; compute_face_visibility - for each face, rotate the face normal into camera
; space and test it against the active target centre vector. Store
; face_visible[i] = 1 (visible) or 0 (back-facing).
;
; Face layout (4 bytes): sign_byte, |nx|, |ny|, |nz|.
; Original Elite does not test the normal against the centre alone. It tests
; n dot (target + n), with target reduced to the same rough scale as the face
; normal (LL9 parts 5/6). That face-plane offset barely matters for small,
; distant ships, but it is essential for the large close-up Coriolis; using the
; centre alone leaks rear/internal edges through the hull.
;---------------------------------------------------------------------------------------
compute_face_visibility:
        ; Reduce the target-centre vector to 7-bit-ish magnitudes. We can't
        ; just pick "use hi if any hi != 0, else use lo" -- that destroys the
        ; x:y:z ratio for mid/far ships and makes the dot-product sign noisy.
        ;
        ; Mirror Elite's LL90 trick instead: right-shift all three components
        ; together until every high byte is zero, then shift once more if the
        ; remaining low-byte magnitudes use bit 7. The later dot product uses
        ; full 16-bit products, so this keeps the signed sum from overflowing
        ; while preserving the target-centre direction.
        lda target_cx_world_lo
        sta _cf_cxmag
        lda target_cx_world_hi
        sta _cf_cxhi
        lda target_cy_world_lo
        sta _cf_cymag
        lda target_cy_world_hi
        sta _cf_cyhi
        lda target_cz_world_lo
        sta _cf_czmag
        lda target_cz_world_hi
        sta _cf_czhi
        ldy #18                         ; blueprint normal-scale factor
        lda (cur_blueprint_ptr),y
        sta _cf_shift_count
_cf_scale_loop:
        lda _cf_cxhi
        ora _cf_cyhi
        ora _cf_czhi
        beq _cf_scale_done
        inc _cf_shift_count
        lsr _cf_cxhi
        ror _cf_cxmag
        lsr _cf_cyhi
        ror _cf_cymag
        lsr _cf_czhi
        ror _cf_czmag
        bra _cf_scale_loop
_cf_scale_done:
        lda target_cx_world_sgn
        sta _cf_cxsgn
        lda target_cy_world_sgn
        sta _cf_cysgn
        lda target_cz_world_sgn
        sta _cf_czsgn
        ; Original LL9's XX4: z distance reduced to 0..31 for blueprint
        ; visibility thresholds. Reuse _cf_czhi after the scale loop.
        lda target_cz_world_hi
        cmp #16
        bcs _cf_dist_far
        lda target_cz_world_lo
        asl
        lda target_cz_world_hi
        rol
        bra _cf_dist_store
_cf_dist_far:
        lda #31
_cf_dist_store:
        sta render_dist_reduced

        ldx #0
_cf_loop:
        stx cb_idx

        txa
        asl
        asl
        clc
        adc cur_faces_lo
        sta cb_vptr
        lda cur_faces_hi
        adc #0
        sta cb_vptr+1

        ldy #0
        lda (cb_vptr),y
        sta cb_sign
        and #$1F
        cmp render_dist_reduced
        bcc _cf_visible                 ; beyond face threshold -> always show
        ldy #1
        lda (cb_vptr),y
        sta rv_xmag                    ; nx
        ldy #2
        lda (cb_vptr),y
        sta rv_ymag                    ; ny
        ldy #3
        lda (cb_vptr),y
        sta rv_zmag                    ; nz

        ; Rotate the normal by the same ship-yaw and camera pitch/roll matrix
        ; used for vertices.
        jsr rotate_loaded_vector_combined

        ; Elite only adds the face-plane offset while the target is close
        ; enough for that offset to matter. Once the coordinate reduction gets
        ; large (XX17 >= 4 in LL9), it falls back to a centre-only normal dot
        ; so the scaled normal does not collapse to zero for distant objects.
        lda _cf_shift_count
        cmp #4
        bcs _cf_center_dot

        ; Scale the rotated normal by the same power-of-two reduction applied
        ; to the target centre. This mirrors LL92 and keeps the face-plane
        ; offset in the same units as _cf_c*mag.
        ldx _cf_shift_count
        beq _cf_normal_scaled
_cf_normal_shift:
        lsr rx_mag
        lsr ry_mag
        lsr rz_mag
        dex
        bne _cf_normal_shift
_cf_normal_scaled:

        ; dot = n dot (target + n). Each term is:
        ;   high_byte(abs(target_axis + normal_axis) * abs(normal_axis))
        ; with sign taken from the two sign-magnitude inputs. Use saturating
        ; signed adds for the three 8-bit terms so a close station cannot wrap
        ; the magnitude and flip visibility.
        lda _cf_cxmag
        sta _cf_tmag
        lda _cf_cxsgn
        sta _cf_tsgn
        lda rx_mag
        sta _cf_nmag
        lda rx_sgn
        sta _cf_nsgn
        jsr _cf_face_term
        lda _cf_term_mag
        sta sa_a_mag
        lda _cf_term_sgn
        sta sa_a_sgn

        lda _cf_cymag
        sta _cf_tmag
        lda _cf_cysgn
        sta _cf_tsgn
        lda ry_mag
        sta _cf_nmag
        lda ry_sgn
        sta _cf_nsgn
        jsr _cf_face_term
        lda _cf_term_mag
        sta sa_b_mag
        lda _cf_term_sgn
        sta sa_b_sgn
        jsr signed_add_sat
        sta sa_a_mag
        stx sa_a_sgn

        lda _cf_czmag
        sta _cf_tmag
        lda _cf_czsgn
        sta _cf_tsgn
        lda rz_mag
        sta _cf_nmag
        lda rz_sgn
        sta _cf_nsgn
        jsr _cf_face_term
        lda _cf_term_mag
        sta sa_b_mag
        lda _cf_term_sgn
        sta sa_b_sgn
        jsr signed_add_sat
        bra _cf_dot_ready

_cf_center_dot:
        ; Far-object path: dot = n dot target, with no face-plane offset.
        lda _cf_cxmag
        sta _cf_tmag
        lda _cf_cxsgn
        sta _cf_tsgn
        lda rx_mag
        sta _cf_nmag
        lda rx_sgn
        sta _cf_nsgn
        jsr _cf_center_term
        lda _cf_term_mag
        sta sa_a_mag
        lda _cf_term_sgn
        sta sa_a_sgn

        lda _cf_cymag
        sta _cf_tmag
        lda _cf_cysgn
        sta _cf_tsgn
        lda ry_mag
        sta _cf_nmag
        lda ry_sgn
        sta _cf_nsgn
        jsr _cf_center_term
        lda _cf_term_mag
        sta sa_b_mag
        lda _cf_term_sgn
        sta sa_b_sgn
        jsr signed_add_sat
        sta sa_a_mag
        stx sa_a_sgn

        lda _cf_czmag
        sta _cf_tmag
        lda _cf_czsgn
        sta _cf_tsgn
        lda rz_mag
        sta _cf_nmag
        lda rz_sgn
        sta _cf_nsgn
        jsr _cf_center_term
        lda _cf_term_mag
        sta sa_b_mag
        lda _cf_term_sgn
        sta sa_b_sgn
        jsr signed_add_sat

_cf_dot_ready:
        ; Strict dot < 0 = visible. The mag = 0 (perpendicular) case must
        ; be back-facing, NOT visible: a centred ship has cx = cy = 0, so
        ; whenever a face normal's rotated z-component crosses zero (engine
        ; face during side-view rotation, etc) the dot is exactly 0 -- and
        ; sm16_add's sign output for a 0 magnitude is path-dependent and
        ; effectively undefined. An earlier "grazing == visible" rule was
        ; chosen to keep silhouette detail edges from blinking out at the
        ; transition frame, but it also bleeds back-facing faces (engines)
        ; through the body whenever they pass through perpendicular --
        ; which the user sees as "looking through the ship".
        cmp #0
        beq _cf_back                    ; mag 0 = grazing = back-facing
        txa
        bmi _cf_visible                 ; dot < 0 -> normal toward camera
        bra _cf_back                    ; dot >= 0 -> back-facing
_cf_visible:
        lda #1
        bne _cf_store
_cf_back:
        lda #0
_cf_store:
        ldx cb_idx
        sta face_visible,x

        inx
        cpx cur_num_faces
        bne _cf_loop
        rts

_cf_face_term:
        lda _cf_tmag
        sta sma_a_lo
        lda #0
        sta sma_a_hi
        lda _cf_tsgn
        sta sma_a_sgn
        lda _cf_nmag
        sta sma_b_lo
        lda #0
        sta sma_b_hi
        lda _cf_nsgn
        sta sma_b_sgn
        jsr sm16_add                    ; target_axis + normal_axis

        lda sma_out_lo
        sta MULTINA
        lda sma_out_hi
        sta MULTINA+1
        lda #0
        sta MULTINA+2
        sta MULTINA+3
        lda _cf_nmag
        sta MULTINB
        lda #0
        sta MULTINB+1
        sta MULTINB+2
        sta MULTINB+3
        lda MULTOUT+1                   ; /256, matching Elite's FMLTU terms
        sta _cf_term_mag
        lda sma_out_sgn
        eor _cf_nsgn
        and #$80
        sta _cf_term_sgn
        rts

_cf_center_term:
        lda _cf_tmag
        sta MULTINA
        lda #0
        sta MULTINA+1
        sta MULTINA+2
        sta MULTINA+3
        lda _cf_nmag
        sta MULTINB
        lda #0
        sta MULTINB+1
        sta MULTINB+2
        sta MULTINB+3
        lda MULTOUT+1                   ; /256, matching Elite's FMLTU terms
        sta _cf_term_mag
        lda _cf_tsgn
        eor _cf_nsgn
        and #$80
        sta _cf_term_sgn
        rts

_cf_cxmag: .byte 0
_cf_cymag: .byte 0
_cf_czmag: .byte 0
_cf_cxhi:  .byte 0                      ; high bytes used during the LL90-style
_cf_cyhi:  .byte 0                      ; right-shift loop that reduces the
_cf_czhi:  .byte 0                      ; target centre to 8-bit magnitudes
_cf_cxsgn: .byte 0
_cf_cysgn: .byte 0
_cf_czsgn: .byte 0
_cf_shift_count: .byte 0
_cf_tmag: .byte 0
_cf_tsgn: .byte 0
_cf_nmag: .byte 0
_cf_nsgn: .byte 0
_cf_term_mag: .byte 0
_cf_term_sgn: .byte 0




;---------------------------------------------------------------------------------------
; compute_target_camera_position - copy world-space tgt_w* into camera-space
; target_c[xyz]_world. Under MVEIT, tgt_w* values come from cb_*_w*/cb_*_zdist
; that are *already* in camera frame (mveit_advance mutates them in place each
; frame), so no rotation is needed at render time. We just propagate the bytes
; and do the off-screen check on z.
;
; Inputs:  tgt_wx_lo/hi/sgn, tgt_wy_lo/hi/sgn, tgt_wz_lo/hi (caller supplies cz_sgn
;          via tgt_*sgn in the rare cases sg means anything; for in-front ships
;          z is positive so cz_sgn = 0).
; Outputs: target_c[xyz]_world_lo/hi/sgn, cobra_off_screen
;---------------------------------------------------------------------------------------
compute_target_camera_position:
        lda tgt_wx_lo
        sta target_cx_world_lo
        lda tgt_wx_hi
        sta target_cx_world_hi
        lda tgt_wx_sgn
        sta target_cx_world_sgn

        lda tgt_wy_lo
        sta target_cy_world_lo
        lda tgt_wy_hi
        sta target_cy_world_hi
        lda tgt_wy_sgn
        sta target_cy_world_sgn

        lda tgt_wz_lo
        sta target_cz_world_lo
        lda tgt_wz_hi
        sta target_cz_world_hi
        lda tgt_wz_sgn
        sta target_cz_world_sgn

        lda #0
        sta cobra_off_screen

        ; Off-screen flag is for the laser hit test: only ships in front of
        ; us at safe distance count. Behind ships (z_sgn=$80) and front
        ; ships closer than COBRA_NEAR_Z both fail.
        lda target_cz_world_sgn
        bmi _ctcp_off
        lda target_cz_world_hi
        bne _ctcp_done
        lda target_cz_world_lo
        cmp #COBRA_NEAR_Z
        bcs _ctcp_done
_ctcp_off:
        lda #1
        sta cobra_off_screen
_ctcp_done:
        rts


;---------------------------------------------------------------------------------------
; setup_blueprint_state - parse the active blueprint's header into the
; cur_vertices/edges/faces address + count fields used by the render loops.
;
; Blueprint header layout (matches SHIPS.bin format):
;   byte  3 = edge data offset (low)
;   byte  4 = face data offset (low)
;   byte  8 = number of vertices * 6
;   byte  9 = number of edges
;   byte 12 = number of faces * 4
;   byte 16 = edge data offset (high)
;   byte 17 = face data offset (high)
;
; Vertices always start at header offset 20.
;
; Inputs:  cur_blueprint_ptr -> blueprint header
; Outputs: cur_vertices_lo/hi, cur_edges_lo/hi, cur_faces_lo/hi (addresses)
;          cur_num_verts, cur_num_edges, cur_num_faces (counts)
;---------------------------------------------------------------------------------------
setup_blueprint_state:
        ; vertices = blueprint + 20
        clc
        lda cur_blueprint_ptr
        adc #20
        sta cur_vertices_lo
        lda cur_blueprint_ptr+1
        adc #0
        sta cur_vertices_hi

        ; edges = blueprint + (header[3] | header[16] << 8)
        ldy #3
        lda (cur_blueprint_ptr),y
        sta cur_edges_lo
        ldy #16
        lda (cur_blueprint_ptr),y
        sta cur_edges_hi
        clc
        lda cur_edges_lo
        adc cur_blueprint_ptr
        sta cur_edges_lo
        lda cur_edges_hi
        adc cur_blueprint_ptr+1
        sta cur_edges_hi

        ; faces = blueprint + (header[4] | header[17] << 8)
        ldy #4
        lda (cur_blueprint_ptr),y
        sta cur_faces_lo
        ldy #17
        lda (cur_blueprint_ptr),y
        sta cur_faces_hi
        clc
        lda cur_faces_lo
        adc cur_blueprint_ptr
        sta cur_faces_lo
        lda cur_faces_hi
        adc cur_blueprint_ptr+1
        sta cur_faces_hi

        ; num_verts = header[8] / 6 (iterative subtract-6 loop)
        ldy #8
        lda (cur_blueprint_ptr),y
        ldx #0
_sbs_div6_loop:
        sec
        sbc #6
        bcc _sbs_div6_done
        inx
        bcs _sbs_div6_loop              ; sbc didn't underflow -> C still set
_sbs_div6_done:
        stx cur_num_verts

        ; num_edges = header[9]  (already a count)
        ldy #9
        lda (cur_blueprint_ptr),y
        sta cur_num_edges

        ; num_faces = header[12] / 4  (lsr lsr -- faces are 4 bytes each)
        ldy #12
        lda (cur_blueprint_ptr),y
        lsr
        lsr
        sta cur_num_faces
        rts


;---------------------------------------------------------------------------------------
; draw_cobra_at - render the active ship using the current per-frame camera
; trig, the active ship's orientation, target_c[xyz]_world centre, and the
; blueprint pointed to by cur_blueprint_ptr (set by the caller).
;---------------------------------------------------------------------------------------
draw_cobra_at:
        ; Render-gate: skip the whole pipeline if compute_target_camera_position
        ; flagged this target as off-screen or too close to the near plane.
        lda cobra_off_screen
        beq _dca_render_on
        rts
_dca_render_on:
        ; Parse the active blueprint header into per-render scratch (vertex,
        ; edge, face pointers + counts).
        jsr setup_blueprint_state
        lda #1
        sta face_visible+15             ; original XX2+15 always visible sentinel
        ; Bake the active ship's orientation into camera frame once per frame.
        ; All vertex and face-normal multiplies below pull from eff_*.
        jsr compute_effective_orientation
        jsr compute_face_visibility

        ; --- rotate + project all the ship's vertices ---
        ldx #0
_dc_vloop:
        stx cb_idx

        ; cb_vptr = cur_vertices + idx*6
        txa
        asl
        sta cobra_tmp
        asl
        clc
        adc cobra_tmp
        clc
        adc cur_vertices_lo
        sta cb_vptr
        lda cur_vertices_hi
        adc #0
        sta cb_vptr+1

        jsr vertex_faces_visible
        beq _dc_vskip
        jsr rotate_vertex_combined
        jsr project_rotated
        bra _dc_vnext

_dc_vskip:
        jsr clear_projected_vertex

_dc_vnext:
        ldx cb_idx
        inx
        cpx cur_num_verts
        bne _dc_vloop

        ; --- walk 38 edges, drawing the visible ones ---
        lda #1
        sta plot_clip_enabled
        lda #COBRA_VP_TOP
        sta plot_clip_top
        lda #COBRA_VP_BOT
        sta plot_clip_bot
        lda #COBRA_VP_RIGHT_HI
        sta plot_clip_right_hi
        lda #COBRA_VP_RIGHT_LO
        sta plot_clip_right_lo

        ldx #0
_dc_eloop:
        stx cb_idx

.if COBRA_DEBUG_DETAIL_EDGES_FIRST != 0
        txa
        cmp #15                         ; first pass through edges 23..37
        bcc _dc_map_detail_edge
        sec
        sbc #15                         ; then edges 0..22
        bra _dc_map_done
_dc_map_detail_edge:
        clc
        adc #23
_dc_map_done:
        sta cobra_tmp                   ; actual edge index this iteration
        tax
.else
        stx cobra_tmp
.endif

.if COBRA_DEBUG_DETAIL_EDGES_ONLY != 0
        cpx #23
        bcc _dc_skip
.endif

        txa
        asl
        asl
        clc
        adc cur_edges_lo
        sta cb_eptr
        lda cur_edges_hi
        adc #0
        sta cb_eptr+1

        ; edge[0] = visibility distance. If the reduced distance is larger,
        ; original LL9 skips the edge before consulting adjacent faces.
        ldy #0
        lda (cb_eptr),y
        cmp render_dist_reduced
        bcc _dc_skip

        ; edge[1] = face1 | (face2 << 4). Skip if both faces are back-facing.
        ; For the station, be stricter around sentinel face 15: a single-face
        ; edge must have its real adjacent face visible. Otherwise close,
        ; edge-on station passes can leave vertical near-plane artefacts.
        ldy #1
        lda (cb_eptr),y
        sta dc_faces
        and #$0F
        sta dc_face_a
        lda dc_faces
        lsr
        lsr
        lsr
        lsr
        sta dc_face_b

        lda render_station_strict
        beq _dc_normal_face_check
        ldx dc_face_a
        cpx #15
        beq _dc_strict_check_b
        lda face_visible,x
        bne _dc_draw
_dc_strict_check_b:
        ldx dc_face_b
        cpx #15
        beq _dc_skip
        lda face_visible,x
        beq _dc_skip
        bra _dc_draw

_dc_normal_face_check:
        ldx dc_face_a
        lda face_visible,x
        bne _dc_draw
        ldx dc_face_b
        lda face_visible,x
        beq _dc_skip

_dc_draw:
        ldy #2
        lda (cb_eptr),y
        lsr
        lsr
        sta edge_v0_idx

        ldy #3
        lda (cb_eptr),y
        lsr
        lsr
        sta edge_v1_idx

        ldx edge_v0_idx
        lda vertex_face_visible,x
        beq _dc_skip
        ldx edge_v1_idx
        lda vertex_face_visible,x
        beq _dc_skip

        jsr prepare_clipped_edge_line
        beq _dc_skip

.if COBRA_DEBUG_DETAIL_EDGES_WHITE != 0
        lda cobra_tmp
        cmp #23
        bcc _dc_normal_col
        lda #COBRA_DEBUG_DETAIL_COLOR
        bra _dc_col_done
_dc_normal_col:
.endif
        lda cb_color
.if COBRA_DEBUG_DETAIL_EDGES_WHITE != 0
_dc_col_done:
.endif
        sta line_col
        jsr draw_line

_dc_skip:
        ldx cb_idx
        inx
        cpx cur_num_edges
        bne _dc_eloop
        lda #0
        sta plot_clip_enabled
        rts


vertex_faces_visible:
        ldx cb_idx
        lda #0
        sta vertex_face_visible,x

        ; Original LL9 skips a vertex before projection unless its own
        ; visibility threshold is in range and at least one of the four faces
        ; referenced by the vertex is currently visible.
        ldy #3
        lda (cb_vptr),y
        and #$1F
        cmp render_dist_reduced
        bcc _vfv_no

        ldy #4
        lda (cb_vptr),y
        sta vf_faces
        and #$0F
        tax
        lda face_visible,x
        bne _vfv_yes
        lda vf_faces
        lsr
        lsr
        lsr
        lsr
        tax
        lda face_visible,x
        bne _vfv_yes

        ldy #5
        lda (cb_vptr),y
        sta vf_faces
        and #$0F
        tax
        lda face_visible,x
        bne _vfv_yes
        lda vf_faces
        lsr
        lsr
        lsr
        lsr
        tax
        lda face_visible,x
        beq _vfv_no

_vfv_yes:
        ldx cb_idx
        lda #1
        sta vertex_face_visible,x
        rts

_vfv_no:
        lda #0
        rts


clear_projected_vertex:
        ldx cb_idx
        lda #0
        sta vertex_screen_x_lo,x
        lda #2
        sta vertex_screen_x_hi,x
        lda #255
        sta vertex_screen_y,x
        lda #0
        sta vertex_screen_y_hi,x
        sta vertex_screen_valid,x
        sta vertex_cam_x_lo,x
        sta vertex_cam_x_hi,x
        sta vertex_cam_x_sgn,x
        sta vertex_cam_y_lo,x
        sta vertex_cam_y_hi,x
        sta vertex_cam_y_sgn,x
        sta vertex_cam_z_lo,x
        sta vertex_cam_z_hi,x
        sta vertex_cam_z_sgn,x
        rts


;---------------------------------------------------------------------------------------
; prepare_clipped_edge_line - load an edge's two projected endpoints into the
; global line_x*/line_y* slots. If exactly one endpoint is behind/too near the
; camera, replace that endpoint with the true camera-space intersection at
; COBRA_NEAR_Z before projecting. Returns A=1 to draw, A=0 to skip.
;
; Inputs:  edge_v0_idx, edge_v1_idx
; Outputs: line_x0/y0, line_x1/y1
;---------------------------------------------------------------------------------------
prepare_clipped_edge_line:
        ldx edge_v0_idx
        lda vertex_screen_valid,x
        sta edge_v0_valid
        ldx edge_v1_idx
        lda vertex_screen_valid,x
        sta edge_v1_valid

        lda edge_v0_valid
        ora edge_v1_valid
        beq _pec_skip                   ; both endpoints are behind/too near

        lda render_station_strict
        beq _pec_allow_near_clip
        lda edge_v0_valid
        and edge_v1_valid
        beq _pec_skip                   ; station edges pop at the near plane
_pec_allow_near_clip:

        lda edge_v0_valid
        beq _pec_clip_v0
        lda edge_v1_valid
        beq _pec_clip_v1

        ; Both endpoints are safe: copy their projected coordinates directly.
        ldx edge_v0_idx
        lda vertex_screen_x_lo,x
        sta line_x0
        lda vertex_screen_x_hi,x
        sta line_x0+1
        lda vertex_screen_y,x
        sta cply_y0_lo
        lda vertex_screen_y_hi,x
        sta cply_y0_hi

        ldx edge_v1_idx
        lda vertex_screen_x_lo,x
        sta line_x1
        lda vertex_screen_x_hi,x
        sta line_x1+1
        lda vertex_screen_y,x
        sta cply_y1_lo
        lda vertex_screen_y_hi,x
        sta cply_y1_hi
        jmp clip_projected_line_y

_pec_clip_v0:
        lda edge_v1_idx
        sta clip_valid_idx
        lda edge_v0_idx
        sta clip_invalid_idx
        jsr clip_endpoint_to_near
        beq _pec_skip

        lda clip_screen_x_lo
        sta line_x0
        lda clip_screen_x_hi
        sta line_x0+1
        lda clip_screen_y
        sta cply_y0_lo
        lda clip_screen_y_hi
        sta cply_y0_hi

        ldx edge_v1_idx
        lda vertex_screen_x_lo,x
        sta line_x1
        lda vertex_screen_x_hi,x
        sta line_x1+1
        lda vertex_screen_y,x
        sta cply_y1_lo
        lda vertex_screen_y_hi,x
        sta cply_y1_hi
        jmp clip_projected_line_y

_pec_clip_v1:
        ldx edge_v0_idx
        lda vertex_screen_x_lo,x
        sta line_x0
        lda vertex_screen_x_hi,x
        sta line_x0+1
        lda vertex_screen_y,x
        sta cply_y0_lo
        lda vertex_screen_y_hi,x
        sta cply_y0_hi

        lda edge_v0_idx
        sta clip_valid_idx
        lda edge_v1_idx
        sta clip_invalid_idx
        jsr clip_endpoint_to_near
        beq _pec_skip

        lda clip_screen_x_lo
        sta line_x1
        lda clip_screen_x_hi
        sta line_x1+1
        lda clip_screen_y
        sta cply_y1_lo
        lda clip_screen_y_hi
        sta cply_y1_hi
        jmp clip_projected_line_y

_pec_skip:
        lda #0
        rts


;---------------------------------------------------------------------------------------
; clip_projected_line_y - clip a projected edge against the flight viewport's
; top/bottom before Bresenham sees byte-sized Y endpoints.
;
; The original LL145 line clipper works with off-screen endpoints. Our earlier
; renderer collapsed projected Y to 0/255 and relied on plot-time clipping,
; which pulls close, tall shapes inward. A Coriolis face at diamond rotation
; exposes that immediately: the top/bottom diamond points are off-screen, so
; clamping them rather than intersecting the viewport makes the station look
; wider than it should. Keep X as the existing signed 16-bit screen coordinate,
; clip only Y here, and let plot_pixel continue to reject horizontal overflow.
;
; Inputs:  line_x0/line_x1, cply_y0_lo/hi, cply_y1_lo/hi
; Outputs: line_x0/line_x1 possibly adjusted, line_y0/line_y1 byte endpoints
; Returns: A=1 draw, A=0 skip
;---------------------------------------------------------------------------------------
clip_projected_line_y:
        jsr cply_y0_is_above
        bcc _cply_y0_not_above
        jsr cply_y1_is_above
        bcs _cply_skip
        lda #COBRA_VP_TOP
        jsr cply_clip_y0
        beq _cply_skip
        bra _cply_check_y1

_cply_y0_not_above:
        jsr cply_y0_is_below
        bcc _cply_check_y1
        jsr cply_y1_is_below
        bcs _cply_skip
        lda #COBRA_VP_BOT-1
        jsr cply_clip_y0
        beq _cply_skip

_cply_check_y1:
        jsr cply_y1_is_above
        bcc _cply_y1_not_above
        lda #COBRA_VP_TOP
        jsr cply_clip_y1
        beq _cply_skip
        bra _cply_store

_cply_y1_not_above:
        jsr cply_y1_is_below
        bcc _cply_store
        lda #COBRA_VP_BOT-1
        jsr cply_clip_y1
        beq _cply_skip

_cply_store:
        lda cply_y0_lo
        sta line_y0
        lda cply_y1_lo
        sta line_y1
        lda #1
        rts

_cply_skip:
        lda #0
        rts

cply_y0_is_above:
        lda cply_y0_hi
        bmi cply_yes
        bne cply_no
        lda cply_y0_lo
        cmp #COBRA_VP_TOP
        bcc cply_yes
        bra cply_no

cply_y1_is_above:
        lda cply_y1_hi
        bmi cply_yes
        bne cply_no
        lda cply_y1_lo
        cmp #COBRA_VP_TOP
        bcc cply_yes
        bra cply_no

cply_y0_is_below:
        lda cply_y0_hi
        bmi cply_no
        bne cply_yes
        lda cply_y0_lo
        cmp #COBRA_VP_BOT
        bcs cply_yes
        bra cply_no

cply_y1_is_below:
        lda cply_y1_hi
        bmi cply_no
        bne cply_yes
        lda cply_y1_lo
        cmp #COBRA_VP_BOT
        bcs cply_yes
cply_no:
        clc
        rts
cply_yes:
        sec
        rts

cply_clip_y0:
        sta cply_bound
        lda line_x0
        sta cply_ax_lo
        lda line_x0+1
        sta cply_ax_hi
        lda line_x1
        sta cply_bx_lo
        lda line_x1+1
        sta cply_bx_hi
        lda cply_y0_lo
        sta cply_ay_lo
        lda cply_y0_hi
        sta cply_ay_hi
        lda cply_y1_lo
        sta cply_by_lo
        lda cply_y1_hi
        sta cply_by_hi
        jsr cply_clip_endpoint
        beq _cply_clip_y0_fail
        lda cply_out_x_lo
        sta line_x0
        lda cply_out_x_hi
        sta line_x0+1
        lda cply_bound
        sta cply_y0_lo
        lda #0
        sta cply_y0_hi
        lda #1
_cply_clip_y0_fail:
        rts

cply_clip_y1:
        sta cply_bound
        lda line_x1
        sta cply_ax_lo
        lda line_x1+1
        sta cply_ax_hi
        lda line_x0
        sta cply_bx_lo
        lda line_x0+1
        sta cply_bx_hi
        lda cply_y1_lo
        sta cply_ay_lo
        lda cply_y1_hi
        sta cply_ay_hi
        lda cply_y0_lo
        sta cply_by_lo
        lda cply_y0_hi
        sta cply_by_hi
        jsr cply_clip_endpoint
        beq _cply_clip_y1_fail
        lda cply_out_x_lo
        sta line_x1
        lda cply_out_x_hi
        sta line_x1+1
        lda cply_bound
        sta cply_y1_lo
        lda #0
        sta cply_y1_hi
        lda #1
_cply_clip_y1_fail:
        rts

cply_clip_endpoint:
        ; num = bound - ay
        sec
        lda cply_bound
        sbc cply_ay_lo
        sta cply_num_lo
        lda #0
        sbc cply_ay_hi
        sta cply_num_hi
        jsr cply_abs_num

        ; den = by - ay
        sec
        lda cply_by_lo
        sbc cply_ay_lo
        sta cply_den_lo
        lda cply_by_hi
        sbc cply_ay_hi
        sta cply_den_hi
        lda cply_den_lo
        ora cply_den_hi
        beq _cply_clip_fail
        jsr cply_abs_den

        ; ratio = abs(num) / abs(den), as an 8.8 fractional byte.
        lda #0
        sta MULTINA
        lda cply_num_lo
        sta MULTINA+1
        lda cply_num_hi
        sta MULTINA+2
        lda #0
        sta MULTINA+3
        lda cply_den_lo
        sta MULTINB
        lda cply_den_hi
        sta MULTINB+1
        lda #0
        sta MULTINB+2
        sta MULTINB+3
_cply_ratio_wait:
        bit DIVBUSY
        bmi _cply_ratio_wait
        lda DIVOUT+5
        beq _cply_ratio_ok
        lda #255
        bra _cply_have_ratio
_cply_ratio_ok:
        lda DIVOUT+4
_cply_have_ratio:
        sta cply_ratio

        ; dx = bx - ax, preserve sign while multiplying magnitude.
        sec
        lda cply_bx_lo
        sbc cply_ax_lo
        sta cply_dx_lo
        lda cply_bx_hi
        sbc cply_ax_hi
        sta cply_dx_hi
        lda #0
        sta cply_dx_sgn
        lda cply_dx_hi
        bpl _cply_dx_abs
        lda #$80
        sta cply_dx_sgn
        sec
        lda #0
        sbc cply_dx_lo
        sta cply_dx_lo
        lda #0
        sbc cply_dx_hi
        sta cply_dx_hi

_cply_dx_abs:
        lda cply_dx_lo
        sta MULTINA
        lda cply_dx_hi
        sta MULTINA+1
        lda #0
        sta MULTINA+2
        sta MULTINA+3
        lda cply_ratio
        sta MULTINB
        lda #0
        sta MULTINB+1
        sta MULTINB+2
        sta MULTINB+3
        lda MULTOUT+1
        sta cply_step_lo
        lda MULTOUT+2
        sta cply_step_hi

        lda cply_dx_sgn
        bmi _cply_sub_step
        clc
        lda cply_ax_lo
        adc cply_step_lo
        sta cply_out_x_lo
        lda cply_ax_hi
        adc cply_step_hi
        sta cply_out_x_hi
        lda #1
        rts

_cply_sub_step:
        sec
        lda cply_ax_lo
        sbc cply_step_lo
        sta cply_out_x_lo
        lda cply_ax_hi
        sbc cply_step_hi
        sta cply_out_x_hi
        lda #1
        rts

_cply_clip_fail:
        lda #0
        rts

cply_abs_num:
        lda cply_num_hi
        bpl _cply_abs_num_done
        sec
        lda #0
        sbc cply_num_lo
        sta cply_num_lo
        lda #0
        sbc cply_num_hi
        sta cply_num_hi
_cply_abs_num_done:
        rts

cply_abs_den:
        lda cply_den_hi
        bpl _cply_abs_den_done
        sec
        lda #0
        sbc cply_den_lo
        sta cply_den_lo
        lda #0
        sbc cply_den_hi
        sta cply_den_hi
_cply_abs_den_done:
        rts


;---------------------------------------------------------------------------------------
; clip_endpoint_to_near - compute the near-plane intersection between one safe
; vertex and one unsafe vertex:
;
;   t = (valid_z - near) / (valid_z - invalid_z)
;   p = valid + (invalid - valid) * t
;
; The ratio is held as 8.8's fractional byte (0..255). X/Y are sign-magnitude
; 16-bit camera-space values. The result is perspective-projected at z=near.
;
; Inputs:  clip_valid_idx, clip_invalid_idx
; Outputs: clip_screen_x_lo/hi, clip_screen_y
; Returns: A=1 on success, A=0 if the edge is degenerate.
;---------------------------------------------------------------------------------------
clip_endpoint_to_near:
        ; numerator = valid_z - COBRA_NEAR_Z
        ldx clip_valid_idx
        sec
        lda vertex_cam_z_lo,x
        sbc #COBRA_NEAR_Z
        sta clip_num_lo
        lda vertex_cam_z_hi,x
        sbc #0
        sta clip_num_hi

        ; denominator = valid_z - invalid_z
        lda vertex_cam_z_lo,x
        sta sma_a_lo
        lda vertex_cam_z_hi,x
        sta sma_a_hi
        lda #0
        sta sma_a_sgn
        ldx clip_invalid_idx
        lda vertex_cam_z_lo,x
        sta sma_b_lo
        lda vertex_cam_z_hi,x
        sta sma_b_hi
        lda vertex_cam_z_sgn,x
        eor #$80
        sta sma_b_sgn
        jsr sm16_add

        lda sma_out_sgn
        bmi _cen_fail
        lda sma_out_lo
        ora sma_out_hi
        beq _cen_fail
        lda sma_out_lo
        sta clip_den_lo
        lda sma_out_hi
        sta clip_den_hi

        ; ratio = ((valid_z - near) << 8) / (valid_z - invalid_z)
        lda #0
        sta MULTINA
        lda clip_num_lo
        sta MULTINA+1
        lda clip_num_hi
        sta MULTINA+2
        lda #0
        sta MULTINA+3
        lda clip_den_lo
        sta MULTINB
        lda clip_den_hi
        sta MULTINB+1
        lda #0
        sta MULTINB+2
        sta MULTINB+3
_cen_ratio_wait:
        bit DIVBUSY
        bmi _cen_ratio_wait
        lda DIVOUT+5
        beq _cen_ratio_low
        lda #255
        bra _cen_ratio_done
_cen_ratio_low:
        lda DIVOUT+4
_cen_ratio_done:
        sta clip_ratio

        jsr clip_axis_x
        jsr clip_axis_y
        jsr project_clipped_endpoint
        lda #1
        rts

_cen_fail:
        lda #0
        rts


clip_axis_x:
        ; delta = invalid_x - valid_x
        ldx clip_invalid_idx
        lda vertex_cam_x_lo,x
        sta sma_a_lo
        lda vertex_cam_x_hi,x
        sta sma_a_hi
        lda vertex_cam_x_sgn,x
        sta sma_a_sgn
        ldx clip_valid_idx
        lda vertex_cam_x_lo,x
        sta sma_b_lo
        lda vertex_cam_x_hi,x
        sta sma_b_hi
        lda vertex_cam_x_sgn,x
        eor #$80
        sta sma_b_sgn
        jsr sm16_add
        lda sma_out_sgn
        sta clip_delta_sgn

        ; scaled_delta = delta * ratio / 256
        lda sma_out_lo
        sta MULTINA
        lda sma_out_hi
        sta MULTINA+1
        lda #0
        sta MULTINA+2
        sta MULTINA+3
        lda clip_ratio
        sta MULTINB
        lda #0
        sta MULTINB+1
        sta MULTINB+2
        sta MULTINB+3
        lda MULTOUT+1
        sta sma_b_lo
        lda MULTOUT+2
        sta sma_b_hi
        lda clip_delta_sgn
        sta sma_b_sgn

        ; clip_x = valid_x + scaled_delta
        ldx clip_valid_idx
        lda vertex_cam_x_lo,x
        sta sma_a_lo
        lda vertex_cam_x_hi,x
        sta sma_a_hi
        lda vertex_cam_x_sgn,x
        sta sma_a_sgn
        jsr sm16_add
        lda sma_out_lo
        sta clip_x_lo
        lda sma_out_hi
        sta clip_x_hi
        lda sma_out_sgn
        sta clip_x_sgn
        rts


clip_axis_y:
        ; delta = invalid_y - valid_y
        ldx clip_invalid_idx
        lda vertex_cam_y_lo,x
        sta sma_a_lo
        lda vertex_cam_y_hi,x
        sta sma_a_hi
        lda vertex_cam_y_sgn,x
        sta sma_a_sgn
        ldx clip_valid_idx
        lda vertex_cam_y_lo,x
        sta sma_b_lo
        lda vertex_cam_y_hi,x
        sta sma_b_hi
        lda vertex_cam_y_sgn,x
        eor #$80
        sta sma_b_sgn
        jsr sm16_add
        lda sma_out_sgn
        sta clip_delta_sgn

        ; scaled_delta = delta * ratio / 256
        lda sma_out_lo
        sta MULTINA
        lda sma_out_hi
        sta MULTINA+1
        lda #0
        sta MULTINA+2
        sta MULTINA+3
        lda clip_ratio
        sta MULTINB
        lda #0
        sta MULTINB+1
        sta MULTINB+2
        sta MULTINB+3
        lda MULTOUT+1
        sta sma_b_lo
        lda MULTOUT+2
        sta sma_b_hi
        lda clip_delta_sgn
        sta sma_b_sgn

        ; clip_y = valid_y + scaled_delta
        ldx clip_valid_idx
        lda vertex_cam_y_lo,x
        sta sma_a_lo
        lda vertex_cam_y_hi,x
        sta sma_a_hi
        lda vertex_cam_y_sgn,x
        sta sma_a_sgn
        jsr sm16_add
        lda sma_out_lo
        sta clip_y_lo
        lda sma_out_hi
        sta clip_y_hi
        lda sma_out_sgn
        sta clip_y_sgn
        rts


project_clipped_endpoint:
        ; screen_x = CX +/- ((clip_x * 256) / COBRA_NEAR_Z)
        lda #0
        sta MULTINA
        lda clip_x_lo
        sta MULTINA+1
        lda clip_x_hi
        sta MULTINA+2
        lda #0
        sta MULTINA+3
        lda #COBRA_NEAR_Z
        sta MULTINB
        lda #0
        sta MULTINB+1
        sta MULTINB+2
        sta MULTINB+3
_pce_xwait:
        bit DIVBUSY
        bmi _pce_xwait
        lda DIVOUT+5
        beq _pce_xq_ok
        bit clip_x_sgn
        bmi _pce_xoverflow_neg
        lda #0
        sta clip_screen_x_lo
        lda #2
        sta clip_screen_x_hi
        bra _pce_xdone
_pce_xoverflow_neg:
        lda #0
        sta clip_screen_x_lo
        lda #$FF
        sta clip_screen_x_hi
        bra _pce_xdone
_pce_xq_ok:
        lda DIVOUT+4
        bit clip_x_sgn
        bmi _pce_xneg
        clc
        adc #<COBRA_CX
        sta clip_screen_x_lo
        lda #>COBRA_CX
        adc #0
        sta clip_screen_x_hi
        bra _pce_xdone
_pce_xneg:
        sta cb_tmp
        sec
        lda #<COBRA_CX
        sbc cb_tmp
        sta clip_screen_x_lo
        lda #>COBRA_CX
        sbc #0
        sta clip_screen_x_hi
_pce_xdone:

        ; screen_y = CY -/+ ((clip_y * 256) / COBRA_NEAR_Z)
        lda #0
        sta MULTINA
        lda clip_y_lo
        sta MULTINA+1
        lda clip_y_hi
        sta MULTINA+2
        lda #0
        sta MULTINA+3
        lda #COBRA_NEAR_Z
        sta MULTINB
        lda #0
        sta MULTINB+1
        sta MULTINB+2
        sta MULTINB+3
_pce_ywait:
        bit DIVBUSY
        bmi _pce_ywait
        lda DIVOUT+4
        sta clip_screen_y
        lda DIVOUT+5
        sta clip_screen_y_hi
        bit clip_y_sgn
        bmi _pce_yneg
        sec
        lda #COBRA_CY
        sbc clip_screen_y
        sta clip_screen_y
        lda #0
        sbc clip_screen_y_hi
        sta clip_screen_y_hi
        bra _pce_ystore
_pce_yneg:
        clc
        lda #COBRA_CY
        adc clip_screen_y
        sta clip_screen_y
        lda #0
        adc clip_screen_y_hi
        sta clip_screen_y_hi
_pce_ystore:
        rts


edge_v0_idx:       .byte 0
edge_v1_idx:       .byte 0
edge_v0_valid:     .byte 0
edge_v1_valid:     .byte 0
clip_valid_idx:    .byte 0
clip_invalid_idx:  .byte 0
clip_num_lo:       .byte 0
clip_num_hi:       .byte 0
clip_den_lo:       .byte 0
clip_den_hi:       .byte 0
clip_ratio:        .byte 0
clip_delta_sgn:    .byte 0
clip_x_lo:         .byte 0
clip_x_hi:         .byte 0
clip_x_sgn:        .byte 0
clip_y_lo:         .byte 0
clip_y_hi:         .byte 0
clip_y_sgn:        .byte 0
clip_screen_x_lo:  .byte 0
clip_screen_x_hi:  .byte 0
clip_screen_y:     .byte 0
clip_screen_y_hi:  .byte 0

cply_y0_lo:        .byte 0
cply_y0_hi:        .byte 0
cply_y1_lo:        .byte 0
cply_y1_hi:        .byte 0
cply_bound:        .byte 0
cply_ax_lo:        .byte 0
cply_ax_hi:        .byte 0
cply_bx_lo:        .byte 0
cply_bx_hi:        .byte 0
cply_ay_lo:        .byte 0
cply_ay_hi:        .byte 0
cply_by_lo:        .byte 0
cply_by_hi:        .byte 0
cply_num_lo:       .byte 0
cply_num_hi:       .byte 0
cply_den_lo:       .byte 0
cply_den_hi:       .byte 0
cply_ratio:        .byte 0
cply_dx_lo:        .byte 0
cply_dx_hi:        .byte 0
cply_dx_sgn:       .byte 0
cply_step_lo:      .byte 0
cply_step_hi:      .byte 0
cply_out_x_lo:     .byte 0
cply_out_x_hi:     .byte 0


cobra_tmp:  .byte 0
dc_faces:   .byte 0
dc_face_a:  .byte 0
dc_face_b:  .byte 0
render_station_strict: .byte 0
vf_faces:   .byte 0

RENDER_MAX_BLUEPRINT_VERTICES = 37      ; Transporter is the largest loaded ship
RENDER_VERTEX_SCRATCH_COUNT   = RENDER_MAX_BLUEPRINT_VERTICES

vertex_screen_x_lo:  .fill RENDER_VERTEX_SCRATCH_COUNT, 0
vertex_screen_x_hi:  .fill RENDER_VERTEX_SCRATCH_COUNT, 0
vertex_screen_y:     .fill RENDER_VERTEX_SCRATCH_COUNT, 0
vertex_screen_y_hi:  .fill RENDER_VERTEX_SCRATCH_COUNT, 0
vertex_screen_valid: .fill RENDER_VERTEX_SCRATCH_COUNT, 0
vertex_face_visible: .fill RENDER_VERTEX_SCRATCH_COUNT, 0

; Camera-space vertices mirror the projected arrays above. They let the edge
; walker do true near-plane clipping when just one endpoint is unsafe.
vertex_cam_x_lo:     .fill RENDER_VERTEX_SCRATCH_COUNT, 0
vertex_cam_x_hi:     .fill RENDER_VERTEX_SCRATCH_COUNT, 0
vertex_cam_x_sgn:    .fill RENDER_VERTEX_SCRATCH_COUNT, 0
vertex_cam_y_lo:     .fill RENDER_VERTEX_SCRATCH_COUNT, 0
vertex_cam_y_hi:     .fill RENDER_VERTEX_SCRATCH_COUNT, 0
vertex_cam_y_sgn:    .fill RENDER_VERTEX_SCRATCH_COUNT, 0
vertex_cam_z_lo:     .fill RENDER_VERTEX_SCRATCH_COUNT, 0
vertex_cam_z_hi:     .fill RENDER_VERTEX_SCRATCH_COUNT, 0
vertex_cam_z_sgn:    .fill RENDER_VERTEX_SCRATCH_COUNT, 0

; Adder uses 15 faces; keep one spare entry so edge face nibbles can never
; index off the end during malformed/intermediate blueprint experiments.
face_visible:        .fill 16, 0


;---------------------------------------------------------------------------------------
; Ship blueprint data now lives in chip-RAM bank 1 starting at $2000. boot_load_overlays
; loads ship_blueprints.prg from disk and DMA-copies its body into bank 1 at boot.
; The labels below are *bank-1 addresses*, not resident pointers; they're stored
; verbatim into cb_*_blueprint_ptr / station_blueprint_lo/hi (16-bit each).
;
; Before each ship/station render, load_blueprint_to_cache DMA-copies 512 bytes
; from the active blueprint's bank-1 address into blueprint_cache; the renderer
; then runs over blueprint_cache via (cur_blueprint_ptr),y as before.
;
; Sizes here are the maximum bytes the renderer might touch through the header
; counts (482 bytes for the Transporter is the current worst case). Future ships
; only need to fit within BLUEPRINT_CACHE_SIZE.
;---------------------------------------------------------------------------------------
missile_blueprint            = $20A5        ; bank 1
station_blueprint            = $21A3        ; bank 1 (Coriolis)
escape_pod_blueprint         = $22BF        ; bank 1
alloy_blueprint              = $2313        ; bank 1
cargo_blueprint              = $2353        ; bank 1
boulder_blueprint            = $23FB        ; bank 1
asteroid_blueprint           = $249D        ; bank 1
splinter_blueprint           = $2573        ; bank 1
shuttle_blueprint            = $25AF        ; bank 1
transporter_blueprint        = $26E1        ; bank 1
cobra_blueprint              = $28C3        ; bank 1 (Cobra Mk III)
python_blueprint             = $2A4B        ; bank 1
boa_blueprint                = $2B3D        ; bank 1
anaconda_blueprint           = $2C33        ; bank 1
rock_hermit_blueprint        = $2D35        ; bank 1
viper_blueprint              = $2E0B        ; bank 1
sidewinder_blueprint         = $2EE5        ; bank 1
mamba_blueprint              = $2F8D        ; bank 1
krait_blueprint              = $30BB        ; bank 1
adder_blueprint              = $31A1        ; bank 1
gecko_blueprint              = $32D1        ; bank 1
cobra_mk1_blueprint          = $3395        ; bank 1
worm_blueprint               = $345B        ; bank 1
cobra_pirate_blueprint       = $350B        ; bank 1
asp_mk2_blueprint            = $3693        ; bank 1
python_pirate_blueprint      = $37BD        ; bank 1
fer_de_lance_blueprint       = $38AF        ; bank 1
moray_blueprint              = $39C9        ; bank 1
thargoid_blueprint           = $3AA1        ; bank 1
thargon_blueprint            = $3BBD        ; bank 1
constrictor_blueprint        = $3C29        ; bank 1
cougar_blueprint             = $3D2B        ; bank 1
dodo_blueprint               = $3E2D        ; bank 1

BLUEPRINT_CACHE_SIZE = $200             ; 512 bytes; largest current blueprint is 482

;---------------------------------------------------------------------------------------
; blueprint_cache - chip-RAM staging where load_blueprint_to_cache deposits the
; active blueprint. Renderer's cur_blueprint_ptr always points here.
;---------------------------------------------------------------------------------------
blueprint_cache:     .fill BLUEPRINT_CACHE_SIZE, 0

;---------------------------------------------------------------------------------------
; load_blueprint_to_cache - DMA copy a ship blueprint from bank 1 into the
; chip-RAM blueprint_cache.
;
; Inputs:  cb_dma_bp_src (16-bit) = bank-1 source address (one of the *_blueprint
;          constants above)
; Side effect: 512 bytes copied to blueprint_cache. cur_blueprint_ptr is left
; pointing at blueprint_cache so the renderer's existing (cur_blueprint_ptr),y
; reads work unchanged.
;
; A always-512-bytes copy slightly over-reads past smaller blueprints into the
; bank-1 bytes of the next stored blueprint. The renderer only reads up to the
; vertex/edge/face counts in the header, so the extra bytes are harmless.
;---------------------------------------------------------------------------------------
load_blueprint_to_cache:
        ; Patch the inline DMA list's src-address word from cb_dma_bp_src.
        lda cb_dma_bp_src
        sta _lbtc_dma_src
        lda cb_dma_bp_src+1
        sta _lbtc_dma_src+1

        ; Point the renderer's cur_blueprint_ptr at the chip-RAM cache so
        ; setup_blueprint_state / vertex parsing read from RAM as before.
        lda #<blueprint_cache
        sta cur_blueprint_ptr
        lda #>blueprint_cache
        sta cur_blueprint_ptr+1

        ; F018B inline DMA list. Bank 1 source, bank 0 cache destination.
        lda #$00
        sta $D707
        .byte $80, $00                  ; src megabyte (chip)
        .byte $81, $00                  ; dst megabyte (chip)
        .byte $00                       ; end-of-options
        .byte $00                       ; command: copy
        .word BLUEPRINT_CACHE_SIZE      ; 512 bytes
_lbtc_dma_src:
        .word $0000                     ; src addr within bank (patched above)
        .byte $01                       ; src bank = bank 1
        .word blueprint_cache           ; dst addr
        .byte $00                       ; dst bank = chip RAM bank 0
        .byte $00                       ; command hi
        .word $0000                     ; modulo

        rts

cb_dma_bp_src:       .word 0            ; 16-bit input to load_blueprint_to_cache


;---------------------------------------------------------------------------------------
; load_slot_blueprint_to_cache - load the blueprint currently assigned to slot X.
;
; ship_blueprint_lo/hi point at the slot's resident pointer variable; that
; variable holds the bank-1 blueprint address consumed by load_blueprint_to_cache.
;---------------------------------------------------------------------------------------
load_slot_blueprint_to_cache:
        lda ship_blueprint_lo,x
        sta cur_self_ptr
        lda ship_blueprint_hi,x
        sta cur_self_ptr+1
        ldy #0
        lda (cur_self_ptr),y
        sta cb_dma_bp_src
        iny
        lda (cur_self_ptr),y
        sta cb_dma_bp_src+1
        jmp load_blueprint_to_cache


;---------------------------------------------------------------------------------------
; render_one_ship - draw a single ship from its slot index, with per-frame
; setup (target world position, blueprint pointer, camera-frame cache for
; the radar) all derived from the ship_* LUTs. Mirrors the per-ship
; collapses already done for tactics, mveit, and respawn.
;
; Inputs:  X = ship slot index (0 = cobra A, 1 = cobra B)
;          cb_color is set by the caller (typically COBRA_COLOR; exploding
;          slots swap to draw_explosion, which ignores cb_color).
;
; Side effects:
;   * stages tgt_w* from the ship's pos block
;   * compute_target_camera_position fills target_c[xyz]_world; the per-ship
;     hi/sgn snapshot is then copied to cb_*_cam_* (used by the radar)
;   * draw_cobra_at on a non-flashing ship; draw_explosion when this slot's
;     per-slot death timer is non-zero
;---------------------------------------------------------------------------------------
render_one_ship:
        stx ros_slot

        ; Orient pointer for the renderer's matrix-vector multiply.
        lda ship_orient_lo,x
        sta cur_orient_ptr
        lda ship_orient_hi,x
        sta cur_orient_ptr+1

        ; Stage tgt_w* from the ship's 8-byte position block. Layout:
        ;   +0..2 = wx, +3..5 = wy, +6..7 = zdist (16-bit), +8 = z_sgn.
        ; Note tgt_wx_lo..tgt_wz_sgn are 9 contiguous bytes in the same
        ; lo/hi/sgn-per-axis shape, with one twist: tgt_w stores wz as
        ; lo,hi,sgn (3 bytes), while the pos block has zdist as lo,hi (2
        ; bytes) then z_sgn (1 byte). Same layout, different field names.
        lda ship_pos_lo,x
        sta cur_pos_ptr
        lda ship_pos_hi,x
        sta cur_pos_ptr+1

        ldy #0
_ros_pos_copy:
        lda (cur_pos_ptr),y
        sta tgt_wx_lo,y
        iny
        cpy #9
        bne _ros_pos_copy

        jsr apply_view_to_tgt_and_orient
        jsr compute_target_camera_position

        ; Snapshot camera-frame (hi, sgn) per axis for the radar. Reuse
        ; cur_self_ptr as a scratch indirect target -- render doesn't need
        ; it for anything else.
        ldx ros_slot
        lda ship_cam_dest_lo,x
        sta cur_self_ptr
        lda ship_cam_dest_hi,x
        sta cur_self_ptr+1

        ldy #0
        lda target_cx_world_hi
        sta (cur_self_ptr),y
        iny
        lda target_cx_world_sgn
        sta (cur_self_ptr),y
        iny
        lda target_cy_world_hi
        sta (cur_self_ptr),y
        iny
        lda target_cy_world_sgn
        sta (cur_self_ptr),y
        iny
        lda target_cz_world_hi
        sta (cur_self_ptr),y
        iny
        lda target_cz_world_sgn
        sta (cur_self_ptr),y

        ; Exploding slots draw a particle ring at their own projected centre.
        ; The timer is kept outside INWK+31 so that byte can carry original
        ; missile/ship metadata.
        ldx ros_slot
        lda ship_death_timer,x
        beq _ros_blueprint
        sta explosion_timer
        jmp draw_explosion

_ros_blueprint:
        ; Set the active blueprint for draw_cobra_at. ship_blueprint_lo/hi
        ; are LUT entries holding the ADDRESS of the per-ship blueprint
        ; storage variable (cb_*_blueprint_ptr). cb_*_blueprint_ptr stores
        ; the *bank-1* address of the blueprint (e.g. $2000 for cobra).
        ; We read that bank-1 address, hand it to load_blueprint_to_cache,
        ; and it DMA-copies the blueprint into the resident blueprint_cache
        ; and sets cur_blueprint_ptr = blueprint_cache for the renderer.
        ldx ros_slot
        jsr load_slot_blueprint_to_cache

        ldx ros_slot
        cpx #CELESTIAL_STATION_SLOT
        bne _ros_non_station
        lda #1
        bra _ros_have_strict
_ros_non_station:
        lda #0
_ros_have_strict:
        sta render_station_strict

        jsr draw_cobra_at
        lda #0
        sta render_station_strict
        lda cobra_off_screen
        bne _ros_done
        ldx ros_slot
        cpx #CELESTIAL_STATION_SLOT
        bne _ros_done
        jsr draw_station_texture
_ros_done:
        rts

ros_slot: .byte 0


;---------------------------------------------------------------------------------------
; draw_station_texture - small rotating docking-face break pattern.
;
; The Coriolis and Dodo blueprints already draw the station outline and docking
; rectangle. This overlays the bay diagonals using the freshly projected bay
; vertices, giving the station the original-style rotating surface cue without
; leaving the generic ship render path.
;---------------------------------------------------------------------------------------
draw_station_texture:
        lda face_visible                ; docking-bay face; skip edge-on/back
        beq _dst_done

        lda FRIN+CELESTIAL_STATION_SLOT
        cmp #SHIP_TYPE_DODO
        beq _dst_dodo
        cmp #SHIP_TYPE_CORIOLIS
        bne _dst_done

        lda #12
        sta dst_face_first
        lda #16
        sta dst_face_end
        jsr station_face_all_in_view
        beq _dst_done

        lda #1
        sta plot_clip_enabled
        lda #COBRA_VP_TOP
        sta plot_clip_top
        lda #COBRA_VP_BOT
        sta plot_clip_bot
        lda #COBRA_VP_RIGHT_HI
        sta plot_clip_right_hi
        lda #COBRA_VP_RIGHT_LO
        sta plot_clip_right_lo

        lda #12
        sta dst_v0
        lda #14
        sta dst_v1
        jsr draw_station_vertex_line
        lda #13
        sta dst_v0
        lda #15
        sta dst_v1
        jsr draw_station_vertex_line
        bra _dst_done

_dst_dodo:
        lda #20
        sta dst_face_first
        lda #24
        sta dst_face_end
        jsr station_face_all_in_view
        beq _dst_done

        lda #1
        sta plot_clip_enabled
        lda #COBRA_VP_TOP
        sta plot_clip_top
        lda #COBRA_VP_BOT
        sta plot_clip_bot
        lda #COBRA_VP_RIGHT_HI
        sta plot_clip_right_hi
        lda #COBRA_VP_RIGHT_LO
        sta plot_clip_right_lo

        lda #20
        sta dst_v0
        lda #23
        sta dst_v1
        jsr draw_station_vertex_line
        lda #21
        sta dst_v0
        lda #22
        sta dst_v1
        jsr draw_station_vertex_line

_dst_done:
        lda #0
        sta plot_clip_enabled
        rts


station_face_all_in_view:
        ldx dst_face_first
_sfaiv_loop:
        lda vertex_screen_valid,x
        beq _sfaiv_no

        lda vertex_screen_y_hi,x
        bne _sfaiv_no
        lda vertex_screen_y,x
        cmp #COBRA_VP_TOP
        bcc _sfaiv_no
        cmp #COBRA_VP_BOT
        bcs _sfaiv_no

        lda vertex_screen_x_hi,x
        beq _sfaiv_x_ok
        cmp #COBRA_VP_RIGHT_HI
        bne _sfaiv_no
        lda vertex_screen_x_lo,x
        cmp #COBRA_VP_RIGHT_LO
        bcs _sfaiv_no
_sfaiv_x_ok:
        inx
        cpx dst_face_end
        bcc _sfaiv_loop
        lda #1
        rts

_sfaiv_no:
        lda #0
        rts


draw_station_vertex_line:
        lda dst_v0
        sta edge_v0_idx
        lda dst_v1
        sta edge_v1_idx
        jsr prepare_clipped_edge_line
        beq _dsvl_done
        lda line_y0
        cmp #COBRA_VP_TOP
        beq _dsvl_done
        cmp #COBRA_VP_BOT-1
        beq _dsvl_done
        lda line_y1
        cmp #COBRA_VP_TOP
        beq _dsvl_done
        cmp #COBRA_VP_BOT-1
        beq _dsvl_done

        lda cb_color
        sta line_col
        jsr draw_line
_dsvl_done:
        rts

dst_v0: .byte 0
dst_v1: .byte 0
dst_face_first: .byte 0
dst_face_end: .byte 0


;---------------------------------------------------------------------------------------
; apply_view_to_tgt_position - apply the active F1/F3/F5/F7 PLUT transform to
; the staged target position only.
;
; Live universe positions stay in the front flight frame, like upstream Elite.
; Right/rear/left views are render-time transforms:
;   right step: (x, y, z) -> (-z, y, x)
; Repeating that step cb_current_view times gives right/rear/left.
;---------------------------------------------------------------------------------------
apply_view_to_tgt_position:
        lda cb_current_view
        beq _avtp_done
        sta rvt_steps
_avtp_loop:
        ; tmp = old x
        lda tgt_wx_lo
        sta rvt_tmp_lo
        lda tgt_wx_hi
        sta rvt_tmp_hi
        lda tgt_wx_sgn
        sta rvt_tmp_sgn

        ; new x = -old z
        lda tgt_wz_lo
        sta tgt_wx_lo
        lda tgt_wz_hi
        sta tgt_wx_hi
        lda tgt_wz_sgn
        eor #$80
        sta tgt_wx_sgn

        ; new z = old x
        lda rvt_tmp_lo
        sta tgt_wz_lo
        lda rvt_tmp_hi
        sta tgt_wz_hi
        lda rvt_tmp_sgn
        sta tgt_wz_sgn

        dec rvt_steps
        bne _avtp_loop
_avtp_done:
        rts


;---------------------------------------------------------------------------------------
; apply_view_to_tgt_and_orient - PLUT-transform both the staged position and
; the active orientation block for rendering. The source slot's orient remains
; untouched; non-front views render through render_view_orient.
;---------------------------------------------------------------------------------------
apply_view_to_tgt_and_orient:
        jsr apply_view_to_tgt_position
        lda cb_current_view
        beq _avto_done

        ; Copy the live 18-byte orient block to the render scratch block.
        ldy #0
_avto_copy:
        lda (cur_orient_ptr),y
        sta render_view_orient,y
        iny
        cpy #18
        bne _avto_copy

        lda cb_current_view
        sta rvt_steps
_avto_loop:
        lda #<render_view_orient
        sta orient_vec_ptr
        lda #>render_view_orient
        sta orient_vec_ptr+1
        jsr rotate_orient_block_90cw_step
        dec rvt_steps
        bne _avto_loop

        lda #<render_view_orient
        sta cur_orient_ptr
        lda #>render_view_orient
        sta cur_orient_ptr+1
_avto_done:
        rts


rvt_steps:          .byte 0
rvt_tmp_lo:         .byte 0
rvt_tmp_hi:         .byte 0
rvt_tmp_sgn:        .byte 0
render_view_orient: .fill 18, 0
