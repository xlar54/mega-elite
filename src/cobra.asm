;=======================================================================================
; cobra.asm - Cobra Mk III rotating wireframe with back-face culling.
;
; Cherry-picks the Cobra Mk III blueprint from SHIPS.bin (offset 2243, 392 bytes
; -- 20-byte header + 28 vertices + 38 edges + 13 faces) and renders it as a
; rotating wireframe.
;
; Pipeline (per frame, per target ship):
;   1. Look up camera pitch/roll trig once, and per-ship yaw trig per target.
;   2. compute_face_visibility: rotate each face normal into camera space and
;      cull it by normal dot target-centre.
;   3. For each of 28 vertices: rotate_vertex_combined, then project_rotated.
;   4. For each of 38 edges: skip unless at least one of its two adjacent faces
;      is visible. Otherwise draw_line between the projected endpoints.
;
; Sign-magnitude arithmetic throughout, matching Elite's vertex format:
;   vertex bytes [0..2] = |x|, |y|, |z|; byte [3] = sign byte (bit7=sgn_x,
;   bit6=sgn_y, bit5=sgn_z, bits4..0=visibility distance).
;=======================================================================================

; ZP slots (after elite_math which ends at $A6)
cb_vptr       = $A8                     ; ptr to current vertex/face (2 bytes)
cb_eptr       = $AA                     ; ptr to current edge (2 bytes)
cb_wz         = $AC                     ; world_z = Z_DIST + signed rz (2 bytes)
cb_sign       = $AE                     ; sign byte from current vertex/face
cb_idx        = $AF                     ; loop counter

cb_sin_mag    = $B0                     ; sin(camera roll): 0..255 magnitude
cb_sin_sgn    = $B1                     ; sin(camera roll): 0 or $80 sign byte
cb_cos_mag    = $B2
cb_cos_sgn    = $B3
cb_angle      = $B4                     ; camera roll angle, 0..255 = 0..2pi

; Pitch trig + the four pitch/yaw composite products that the rotate matrix
; needs. Composites get computed once per frame (precompute_composites) and
; reused across all 28 vertices and 13 face normals.
cb_psin_mag   = $C0
cb_psin_sgn   = $C1
cb_pcos_mag   = $C2
cb_pcos_sgn   = $C3
cb_pangle     = $C4                     ; pitch angle 0..63

cb_sp_sy_mag  = $C5                     ; sin_p * sin_y / 256
cb_sp_sy_sgn  = $C6
cb_sp_cy_mag  = $C7                     ; sin_p * cos_y / 256
cb_sp_cy_sgn  = $C8
cb_cp_sy_mag  = $C9                     ; cos_p * sin_y / 256
cb_cp_sy_sgn  = $CA
cb_cp_cy_mag  = $CB                     ; cos_p * cos_y / 256
cb_cp_cy_sgn  = $CC

cb_zdist      = $CD                     ; Cobra A world-relative z (16-bit)
cb_zangle     = $CF                     ; angle driving the Z sweep, 0..63

; ZP pointer to the active ship's orientation block (12 bytes, packed).
; Read by compute_effective_orientation and set_orientation_from_yaw, both
; via (cur_orient_ptr),y -- so it must live in zero page.
cur_orient_ptr = $D0                    ; word

; ZP pointers used by the small-angle rotation primitives. rotate_pos_pair_inplace
; rotates two 16-bit signed-magnitude axes (3 bytes each) referenced via
; (pos_a_ptr),y and (pos_b_ptr),y. orient_vec_ptr addresses a 4-byte packed
; orientation vector for the orient-rotation helpers.
pos_a_ptr      = $D2                    ; word
pos_b_ptr      = $D4                    ; word
orient_vec_ptr = $D6                    ; word

; Per-vertex rotated coords (sign-magnitude). rx_mag/rz_mag can reach ~156 for
; the Cobra (sqrt(128^2 + 90^2)), so 8-bit unsigned magnitude is enough.
rx_mag        = $B5
rx_sgn        = $B6
ry_mag        = $B7
ry_sgn        = $B8
rz_mag        = $B9
rz_sgn        = $BA

; signed_add scratch (input/output)
sa_a_mag      = $BB
sa_a_sgn      = $BC
sa_b_mag      = $BD
sa_b_sgn      = $BE

cb_tmp        = $BF


; --- tunables ---
; The ship's z-distance is animated between Z_MID +/- Z_AMP. The lower bound
; matters: at rotated_z = -156 (Cobra's diagonal extent in the xz-plane),
; min_world_z = (Z_MID - Z_AMP) - 156 must stay large enough that projected
; deltas stay on-screen. With MID=700, AMP=192, min_world_z = 700-192-156 =
; 352, so max delta = 156*256/352 = 113. Screen_x stays within 47..273.
COBRA_Z_MID     = 850
COBRA_Z_AMP     = 200                   ; amplitude in world units (peak sin*amp/256)
COBRA_CX        = 160
COBRA_CY        = 70                    ; raised fore-view centre
COBRA_COLOR     = $0d                   ; light green
COBRA_NUM_VERTS = 28
COBRA_NUM_EDGES = 38
COBRA_NUM_FACES = 13

; Camera near plane. We do not clip wireframe edges against the near plane yet,
; so skip the target while its centre is too close to z=0 for safe perspective
; divides. Normal viewport clipping handles top/bottom/side visibility.
COBRA_NEAR_Z    = 32

; Diagnostic: leave the bitmap viewport uncleared between frames. This should
; make any successfully plotted ship pixels accumulate/trail on screen.
COBRA_DEBUG_NO_VIEW_CLEAR = 0

; Diagnostic: draw only the rear-face detail edges (cockpit/window and engines)
; in a contrasting colour. Edges 23..37 are the detail range in the Cobra data.
COBRA_DEBUG_DETAIL_EDGES_ONLY = 0
COBRA_DEBUG_DETAIL_EDGES_FIRST = 0
COBRA_DEBUG_DETAIL_EDGES_WHITE = 0
COBRA_DEBUG_DETAIL_COLOR = $01


;---------------------------------------------------------------------------------------
; signed_sin(angle in A) - return (mag in A, sign byte in X) for sin(angle) where
; angle is 0..255 representing 0..2pi (8-bit so we get 4x finer rate granularity
; than the SNE table itself; the lookup divides by 4).
;
; SNE has 32 entries spanning 0..pi (always positive |sin|). For full 2pi we map:
;   0..127   -> positive half: mag = SNE[A>>2], sign = +
;   128..255 -> negative half: mag = SNE[(A-128)>>2], sign = -
;---------------------------------------------------------------------------------------
signed_sin:
        cmp #128
        bcs _ss_neg
        lsr
        lsr
        tax
        lda sne_table,x
        ldx #$00
        rts
_ss_neg:
        sec
        sbc #128
        lsr
        lsr
        tax
        lda sne_table,x
        ldx #$80
        rts


;---------------------------------------------------------------------------------------
; smooth_signed_sin(angle in A) - same contract as signed_sin (A=mag, X=sgn) but
; linearly interpolates between SNE entries so sin changes by ~3-6 per angle
; step instead of stepping by 12-25 every 4 angles. Used by compute_view_trig
; for the pitch (and roll) trig snapshot, which makes the cobra translate as a
; smooth slide instead of in 4-frame quanta.
;
; interpolation: i = (a' & 31), frac = (a' & 3) where a' is the angle reduced
; to [0,127]; result = SNE[i] + frac * (SNE[i+1] - SNE[i]) / 4. SNE[32] is
; treated as 0 (sin(pi) = 0) so the curve closes cleanly.
;
; Uses the hardware multiplier; safe to call between any precompute_composites
; / project_rotated invocations because each routine writes all MULTINA/MULTINB
; bytes before reading MULTOUT.
;---------------------------------------------------------------------------------------
smooth_signed_sin:
        cmp #128
        bcs _smss_neg
        sta _smss_a
        lda #$00
        sta _smss_sgn
        bra _smss_main
_smss_neg:
        sec
        sbc #128
        sta _smss_a
        lda #$80
        sta _smss_sgn
_smss_main:
        ; i = a >> 2, frac = a & 3
        lda _smss_a
        lsr
        lsr
        tax
        lda sne_table,x
        sta _smss_base
        inx
        cpx #32
        bcs _smss_next_zero
        lda sne_table,x
        bra _smss_diff
_smss_next_zero:
        lda #0                          ; SNE[32] = sin(pi) = 0
_smss_diff:
        sec
        sbc _smss_base                  ; A = next - base (signed 8-bit)
        sta _smss_delta

        lda _smss_a
        and #$03
        sta _smss_frac
        beq _smss_no_corr               ; frac=0 -> base unchanged

        bit _smss_delta
        bmi _smss_neg_delta

        ; Positive delta: correction = (delta * frac) / 4, add to base.
        lda _smss_delta
        sta MULTINA
        lda #0
        sta MULTINA+1
        sta MULTINA+2
        sta MULTINA+3
        lda _smss_frac
        sta MULTINB
        lda #0
        sta MULTINB+1
        sta MULTINB+2
        sta MULTINB+3
        lda MULTOUT
        lsr
        lsr
        clc
        adc _smss_base
        bra _smss_done

_smss_neg_delta:
        ; |delta| = -delta; correction = (|delta| * frac) / 4, subtract from base.
        sec
        lda #0
        sbc _smss_delta
        sta MULTINA
        lda #0
        sta MULTINA+1
        sta MULTINA+2
        sta MULTINA+3
        lda _smss_frac
        sta MULTINB
        lda #0
        sta MULTINB+1
        sta MULTINB+2
        sta MULTINB+3
        lda MULTOUT
        lsr
        lsr
        sta _smss_corr
        sec
        lda _smss_base
        sbc _smss_corr
        bra _smss_done

_smss_no_corr:
        lda _smss_base

_smss_done:
        ldx _smss_sgn
        rts

_smss_a:    .byte 0
_smss_sgn:  .byte 0
_smss_base: .byte 0
_smss_delta:.byte 0
_smss_frac: .byte 0
_smss_corr: .byte 0


;---------------------------------------------------------------------------------------
; smooth_signed_sin_16(angle high in A, low byte read from cb_pangle_lo) - same
; (mag, sgn) contract as signed_sin/smooth_signed_sin, but uses the full 16-bit
; angle accumulator for sub-cb_pangle precision. Where smooth_signed_sin gives
; a step of ~6 every 4 angle units (one SNE entry / 4 sub-steps), this gives a
; step of ~6/256 of an SNE entry per cb_pangle_lo unit -- truly per-frame
; smooth motion when cb_pangle ticks slowly via the 16-bit pitch accumulator.
;
; frac_within_sne_pair = ((angle_int & 3) << 6) | (cb_pangle_lo >> 2)  -> 0..255
; interpolated = SNE[i] + (SNE[i+1] - SNE[i]) * frac / 256
;---------------------------------------------------------------------------------------
smooth_signed_sin_16:
        cmp #128
        bcs _smss16_neg
        sta _smss16_int
        lda #$00
        sta _smss16_sgn
        bra _smss16_main
_smss16_neg:
        sec
        sbc #128
        sta _smss16_int
        lda #$80
        sta _smss16_sgn
_smss16_main:
        ; i = int >> 2
        lda _smss16_int
        lsr
        lsr
        tax
        lda sne_table,x
        sta _smss16_base
        inx
        cpx #32
        bcs _smss16_next_zero
        lda sne_table,x
        bra _smss16_diff
_smss16_next_zero:
        lda #0                          ; SNE[32] = sin(pi) = 0
_smss16_diff:
        sec
        sbc _smss16_base
        sta _smss16_delta

        ; frac_within_sne_pair = ((int & 3) << 6) | (cb_pangle_lo >> 2)
        lda _smss16_int
        and #$03
        asl
        asl
        asl
        asl
        asl
        asl                             ; (int & 3) << 6 -> 0, 64, 128, 192
        sta _smss16_frac
        lda cb_pangle_lo
        lsr
        lsr                             ; cb_pangle_lo >> 2 -> 0..63
        clc
        adc _smss16_frac
        sta _smss16_frac

        bit _smss16_delta
        bmi _smss16_neg_delta

        ; Positive delta: corr = (delta * frac) / 256 (high byte of 16-bit prod)
        lda _smss16_delta
        sta MULTINA
        lda #0
        sta MULTINA+1
        sta MULTINA+2
        sta MULTINA+3
        lda _smss16_frac
        sta MULTINB
        lda #0
        sta MULTINB+1
        sta MULTINB+2
        sta MULTINB+3
        lda MULTOUT+1
        clc
        adc _smss16_base
        bra _smss16_done

_smss16_neg_delta:
        sec
        lda #0
        sbc _smss16_delta
        sta MULTINA
        lda #0
        sta MULTINA+1
        sta MULTINA+2
        sta MULTINA+3
        lda _smss16_frac
        sta MULTINB
        lda #0
        sta MULTINB+1
        sta MULTINB+2
        sta MULTINB+3
        lda MULTOUT+1
        sta _smss16_corr
        sec
        lda _smss16_base
        sbc _smss16_corr

_smss16_done:
        ldx _smss16_sgn
        rts

_smss16_int:    .byte 0
_smss16_sgn:    .byte 0
_smss16_base:   .byte 0
_smss16_delta:  .byte 0
_smss16_frac:   .byte 0
_smss16_corr:   .byte 0


;---------------------------------------------------------------------------------------
; signed_add - adds (sa_a_mag, sa_a_sgn) + (sa_b_mag, sa_b_sgn). Sign-magnitude:
; sgn byte has bit7 = 1 means negative. Returns (A=mag, X=sgn).
;
; Same-sign case: mag = a+b, sign = a's. Different-sign case: subtract the smaller
; mag from the bigger and inherit that one's sign. For our use both inputs are
; products (FMLTU output) capped at 127 each, so a+b fits in 8 bits unsigned.
;---------------------------------------------------------------------------------------
signed_add:
        lda sa_a_sgn
        eor sa_b_sgn
        and #$80
        beq _sa_same

        ; different signs: subtract magnitudes
        lda sa_a_mag
        cmp sa_b_mag
        bcs _sa_a_bigger
        lda sa_b_mag
        sec
        sbc sa_a_mag
        ldx sa_b_sgn
        rts
_sa_a_bigger:
        sec
        sbc sa_b_mag
        ldx sa_a_sgn
        rts

_sa_same:
        clc
        lda sa_a_mag
        adc sa_b_mag
        ldx sa_a_sgn
        rts


;---------------------------------------------------------------------------------------
; precompute_composites - once per frame: compute the four pitch/yaw composite
; products (sp_sy, sp_cy, cp_sy, cp_cy). Each is a sign-magnitude multiply via
; FMLTU on magnitudes, XOR on sign bytes. Used by rotate_vertex_combined and
; compute_face_visibility for the rotated x and z components.
;---------------------------------------------------------------------------------------
precompute_composites:
        lda cb_sin_mag                  ; sp_sy = sin_p * sin_y
        sta em_Q
        lda cb_psin_mag
        jsr elite_fmltu
        sta cb_sp_sy_mag
        lda cb_psin_sgn
        eor cb_sin_sgn
        and #$80
        sta cb_sp_sy_sgn

        lda cb_cos_mag                  ; sp_cy = sin_p * cos_y
        sta em_Q
        lda cb_psin_mag
        jsr elite_fmltu
        sta cb_sp_cy_mag
        lda cb_psin_sgn
        eor cb_cos_sgn
        and #$80
        sta cb_sp_cy_sgn

        lda cb_sin_mag                  ; cp_sy = cos_p * sin_y
        sta em_Q
        lda cb_pcos_mag
        jsr elite_fmltu
        sta cb_cp_sy_mag
        lda cb_pcos_sgn
        eor cb_sin_sgn
        and #$80
        sta cb_cp_sy_sgn

        lda cb_cos_mag                  ; cp_cy = cos_p * cos_y
        sta em_Q
        lda cb_pcos_mag
        jsr elite_fmltu
        sta cb_cp_cy_mag
        lda cb_pcos_sgn
        eor cb_cos_sgn
        and #$80
        sta cb_cp_cy_sgn
        rts


;---------------------------------------------------------------------------------------
; set_orientation_from_yaw - fill the 12-byte orientation block at
; cur_orient_ptr with the nosev/roofv/sidev triple corresponding to a pure yaw
; rotation around world Y axis. Used at setup time (and any time we want to
; reset a ship's facing from a single angle).
;
; Inputs:  cur_orient_ptr -> destination 12-byte block
;          A = yaw angle (0..255 = 0..2pi)
;
; Output vectors (each 4 bytes: xmag, ymag, zmag, packed sign byte):
;   nosev = ( sin(y),   0,    cos(y))
;   roofv = ( 0,      127,    0      )
;   sidev = ( cos(y),   0,   -sin(y))
;
; |sin| and |cos| from smooth_signed_sin are 0..255 (SNE table peaks at $FF),
; so "1.0" in this representation is 255 -- that's what we use for roofv's
; identity Y. Sign packing matches cobra blueprint format: bit7=sgn_x,
; bit6=sgn_y, bit5=sgn_z.
;---------------------------------------------------------------------------------------
set_orientation_from_yaw:
        pha
        jsr smooth_signed_sin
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
        lda _sof_sin_mag
        sta (cur_orient_ptr),y
        iny
        lda #0
        sta (cur_orient_ptr),y          ; nosev_ymag = 0
        iny
        lda _sof_cos_mag
        sta (cur_orient_ptr),y
        iny
        ; sign byte: bit7 = sgn_x (sin sign), bit5 = sgn_z (cos sign)
        lda _sof_sin_sgn
        and #$80
        sta cb_tmp
        lda _sof_cos_sgn
        and #$80
        lsr
        lsr                             ; bit 7 -> bit 5
        ora cb_tmp
        sta (cur_orient_ptr),y

        ; --- roofv = (0, 255, 0) ---
        iny                             ; y=4
        lda #0
        sta (cur_orient_ptr),y          ; roofv_xmag
        iny
        lda #255
        sta (cur_orient_ptr),y          ; roofv_ymag (1.0 in SNE-255 units)
        iny
        lda #0
        sta (cur_orient_ptr),y          ; roofv_zmag
        iny
        lda #0
        sta (cur_orient_ptr),y          ; roofv sign byte (all positive)

        ; --- sidev = (cos, 0, -sin) ---
        iny                             ; y=8
        lda _sof_cos_mag
        sta (cur_orient_ptr),y          ; sidev_xmag = |cos|
        iny
        lda #0
        sta (cur_orient_ptr),y          ; sidev_ymag = 0
        iny
        lda _sof_sin_mag
        sta (cur_orient_ptr),y          ; sidev_zmag = |sin|
        iny
        ; sign byte: bit7 = sgn_x (cos sign), bit5 = NOT sgn_z (negated sin)
        lda _sof_cos_sgn
        and #$80
        sta cb_tmp
        lda _sof_sin_sgn
        eor #$80                        ; -sin sign
        and #$80
        lsr
        lsr                             ; bit 7 -> bit 5
        ora cb_tmp
        sta (cur_orient_ptr),y
        rts

_sof_sin_mag: .byte 0
_sof_sin_sgn: .byte 0
_sof_cos_mag: .byte 0
_sof_cos_sgn: .byte 0


;---------------------------------------------------------------------------------------
; compute_effective_orientation - rotate the active ship's orientation vectors
; (nosev, roofv, sidev) by the camera's R_pitch * R_roll matrix, populating
; eff_nosev_*, eff_roofv_*, eff_sidev_*. Reuses camera_rotate_loaded_vector
; for each of the three vectors.
;
; Cost: 3 * (8 multiplies + 6 signed_adds) = 24 multiplies + 18 adds per ship.
; The per-vertex rotate_loaded_vector_combined then multiplies just by the
; pre-baked eff_* values (no further camera math), so 28 vertices share that
; per-ship setup cost.
;
; Inputs:  cur_orient_ptr -> 12-byte block (nosev, roofv, sidev)
;          cb_sin/cos, cb_psin/pcos, and pitch*roll composites (set up by
;          compute_view_trig)
; Outputs: eff_nosev_*, eff_roofv_*, eff_sidev_*
;---------------------------------------------------------------------------------------
compute_effective_orientation:
        ; --- nosev (offset 0) ---
        ldy #0
        lda (cur_orient_ptr),y
        sta rv_xmag
        iny
        lda (cur_orient_ptr),y
        sta rv_ymag
        iny
        lda (cur_orient_ptr),y
        sta rv_zmag
        iny
        lda (cur_orient_ptr),y
        sta cb_sign

        jsr camera_rotate_loaded_vector

        lda rx_mag
        sta eff_nosev_xmag
        lda rx_sgn
        sta eff_nosev_xsgn
        lda ry_mag
        sta eff_nosev_ymag
        lda ry_sgn
        sta eff_nosev_ysgn
        lda rz_mag
        sta eff_nosev_zmag
        lda rz_sgn
        sta eff_nosev_zsgn

        ; --- roofv (offset 4) ---
        ldy #4
        lda (cur_orient_ptr),y
        sta rv_xmag
        iny
        lda (cur_orient_ptr),y
        sta rv_ymag
        iny
        lda (cur_orient_ptr),y
        sta rv_zmag
        iny
        lda (cur_orient_ptr),y
        sta cb_sign

        jsr camera_rotate_loaded_vector

        lda rx_mag
        sta eff_roofv_xmag
        lda rx_sgn
        sta eff_roofv_xsgn
        lda ry_mag
        sta eff_roofv_ymag
        lda ry_sgn
        sta eff_roofv_ysgn
        lda rz_mag
        sta eff_roofv_zmag
        lda rz_sgn
        sta eff_roofv_zsgn

        ; --- sidev (offset 8) ---
        ldy #8
        lda (cur_orient_ptr),y
        sta rv_xmag
        iny
        lda (cur_orient_ptr),y
        sta rv_ymag
        iny
        lda (cur_orient_ptr),y
        sta rv_zmag
        iny
        lda (cur_orient_ptr),y
        sta cb_sign

        jsr camera_rotate_loaded_vector

        lda rx_mag
        sta eff_sidev_xmag
        lda rx_sgn
        sta eff_sidev_xsgn
        lda ry_mag
        sta eff_sidev_ymag
        lda ry_sgn
        sta eff_sidev_ysgn
        lda rz_mag
        sta eff_sidev_zmag
        lda rz_sgn
        sta eff_sidev_zsgn
        rts


;---------------------------------------------------------------------------------------
; rotate_vertex_combined - apply ship yaw, then rotate the ship into cockpit
; camera space: roll first, then pitch in cockpit vertical. With this convention
; a target straight ahead still moves up/down when pitching after a 90-degree
; roll, matching the cockpit/starfield behaviour.
;
;   v''_x =  vx*cr      - vy*sr
;   v''_y =  vx*(cp*sr) + vy*(cp*cr) - vz*sp
;   v''_z =  vx*(sp*sr) + vy*(sp*cr) + vz*cp
;
; All eight scalar multiplies use sign-magnitude FMLTU; signs are XORed bit 7s
; with the appropriate vertex axis sign (extracted from cb_sign byte: bit7=sgn_x,
; bit6=sgn_y, bit5=sgn_z). One signed_add sums x, two sum y, and two sum z.
;
; Inputs (globals): cb_vptr, cb_sin_*, cb_cos_*, cb_psin_*, cb_pcos_*, plus the
;                   four composites cb_*p*y_*. Caller must have called
;                   precompute_composites this frame.
; Outputs: rx_mag/sgn, ry_mag/sgn, rz_mag/sgn, cb_sign (raw vertex sign byte).
;---------------------------------------------------------------------------------------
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


;---------------------------------------------------------------------------------------
; camera_rotate_loaded_vector - apply the camera's R_pitch * R_roll matrix to
; the pre-loaded sign-magnitude vector (rv_xmag/ymag/zmag, cb_sign), writing
; rx/ry/rz_mag/sgn. This is the per-frame "rotate the world by the player's
; view" math; it operates on a single vector and is called three times per
; ship by compute_effective_orientation (once each for nosev, roofv, sidev).
;
; Math (matches rotate_vertex_combined's prior R_pitch * R_roll formulation):
;   v''_x = vx*cr - vy*sr
;   v''_y = vx*(cp*sr) + vy*(cp*cr) - vz*sp
;   v''_z = vx*(sp*sr) + vy*(sp*cr) + vz*cp
;
; Inputs:  rv_xmag/ymag/zmag, cb_sign (packed sign byte)
;          cb_sin/cos, cb_psin/pcos, and the four pitch*roll composites
; Outputs: rx_mag/sgn, ry_mag/sgn, rz_mag/sgn
;---------------------------------------------------------------------------------------
camera_rotate_loaded_vector:
        ; --- v''_x = vx*cr - vy*sr ---

        ; p1 = vx * cos_r
        lda cb_cos_mag
        sta em_Q
        lda rv_xmag
        jsr elite_fmltu
        sta sa_a_mag
        lda cb_sign                     ; sgn_x bit 7
        eor cb_cos_sgn
        and #$80
        sta sa_a_sgn

        ; p2 = -vy * sin_r
        lda cb_sin_mag
        sta em_Q
        lda rv_ymag
        jsr elite_fmltu
        sta sa_b_mag
        lda cb_sign                     ; sgn_y bit 6 -> bit 7
        and #$40
        asl
        eor cb_sin_sgn
        eor #$80                        ; flip for the leading minus
        and #$80
        sta sa_b_sgn

        jsr signed_add
        sta rx_mag
        stx rx_sgn

        ; --- v''_y = vx*(cp*sr) + vy*(cp*cr) - vz*sp ---

        ; p1 = vx * (cp*sr)
        lda cb_cp_sy_mag
        sta em_Q
        lda rv_xmag
        jsr elite_fmltu
        sta sa_a_mag
        lda cb_sign
        eor cb_cp_sy_sgn
        and #$80
        sta sa_a_sgn

        ; p2 = vy * (cp*cr)
        lda cb_cp_cy_mag
        sta em_Q
        lda rv_ymag
        jsr elite_fmltu
        sta sa_b_mag
        lda cb_sign
        and #$40
        asl
        eor cb_cp_cy_sgn
        and #$80
        sta sa_b_sgn

        jsr signed_add
        sta sa_a_mag
        stx sa_a_sgn

        ; p3 = -vz * sin_p
        lda cb_psin_mag
        sta em_Q
        lda rv_zmag
        jsr elite_fmltu
        sta sa_b_mag
        lda cb_sign
        and #$20
        asl
        asl
        eor cb_psin_sgn
        eor #$80                        ; flip for the leading minus
        and #$80
        sta sa_b_sgn

        jsr signed_add
        sta ry_mag
        stx ry_sgn

        ; --- v''_z = vx*(sp*sr) + vy*(sp*cr) + vz*cp ---

        ; p1 = vx * (sp*sr)
        lda cb_sp_sy_mag
        sta em_Q
        lda rv_xmag
        jsr elite_fmltu
        sta sa_a_mag
        lda cb_sign
        eor cb_sp_sy_sgn
        and #$80
        sta sa_a_sgn

        ; p2 = vy * (sp*cr)
        lda cb_sp_cy_mag
        sta em_Q
        lda rv_ymag
        jsr elite_fmltu
        sta sa_b_mag
        lda cb_sign
        and #$40
        asl
        eor cb_sp_cy_sgn
        and #$80
        sta sa_b_sgn

        jsr signed_add
        sta sa_a_mag
        stx sa_a_sgn

        ; p3 = vz * cos_p
        lda cb_pcos_mag
        sta em_Q
        lda rv_zmag
        jsr elite_fmltu
        sta sa_b_mag
        lda cb_sign
        and #$20
        asl
        asl
        eor cb_pcos_sgn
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
; camera_axis_add - add a 16-bit sign-magnitude camera-space centre axis to an
; 8-bit sign-magnitude rotated vertex axis.
;
; Inputs:  ca_base_lo/hi/sgn, ca_delta_mag/sgn
; Outputs: ca_out_lo/hi/sgn
;---------------------------------------------------------------------------------------
camera_axis_add:
        lda ca_base_sgn
        eor ca_delta_sgn
        and #$80
        beq _caa_same

        ; Different signs: subtract the smaller magnitude from the larger.
        lda ca_base_hi
        bne _caa_base_bigger            ; any high byte beats 8-bit delta
        lda ca_base_lo
        cmp ca_delta_mag
        bcs _caa_base_bigger

        sec
        lda ca_delta_mag
        sbc ca_base_lo
        sta ca_out_lo
        lda #0
        sta ca_out_hi
        lda ca_delta_sgn
        sta ca_out_sgn
        rts

_caa_base_bigger:
        sec
        lda ca_base_lo
        sbc ca_delta_mag
        sta ca_out_lo
        lda ca_base_hi
        sbc #0
        sta ca_out_hi
        lda ca_base_sgn
        sta ca_out_sgn
        rts

_caa_same:
        clc
        lda ca_base_lo
        adc ca_delta_mag
        sta ca_out_lo
        lda ca_base_hi
        adc #0
        sta ca_out_hi
        lda ca_base_sgn
        sta ca_out_sgn
        rts

ca_base_lo:   .byte 0
ca_base_hi:   .byte 0
ca_base_sgn:  .byte 0
ca_delta_mag: .byte 0
ca_delta_sgn: .byte 0
ca_out_lo:    .byte 0
ca_out_hi:    .byte 0
ca_out_sgn:   .byte 0


;---------------------------------------------------------------------------------------
; sm16_add - 16-bit + 16-bit sign-magnitude add. Used by the camera roll
; transform in compute_target_camera_position, which combines two 16-bit
; signed products (cr*cx +/- sr*cy etc.).
;
; Inputs:  sma_a_lo/hi/sgn, sma_b_lo/hi/sgn
; Outputs: sma_out_lo/hi/sgn
;---------------------------------------------------------------------------------------
sm16_add:
        lda sma_a_sgn
        eor sma_b_sgn
        and #$80
        beq _sm16_same

        ; Different signs: pick the larger |.| and subtract the smaller.
        lda sma_a_hi
        cmp sma_b_hi
        bcc _sm16_b_bigger              ; a_hi < b_hi
        bne _sm16_a_bigger               ; a_hi > b_hi
        lda sma_a_lo
        cmp sma_b_lo
        bcc _sm16_b_bigger              ; a_lo < b_lo (a_hi == b_hi)
        ; else |a| >= |b|: result = a - b, sign = a's
_sm16_a_bigger:
        sec
        lda sma_a_lo
        sbc sma_b_lo
        sta sma_out_lo
        lda sma_a_hi
        sbc sma_b_hi
        sta sma_out_hi
        lda sma_a_sgn
        sta sma_out_sgn
        rts
_sm16_b_bigger:
        sec
        lda sma_b_lo
        sbc sma_a_lo
        sta sma_out_lo
        lda sma_b_hi
        sbc sma_a_hi
        sta sma_out_hi
        lda sma_b_sgn
        sta sma_out_sgn
        rts

_sm16_same:
        clc
        lda sma_a_lo
        adc sma_b_lo
        sta sma_out_lo
        lda sma_a_hi
        adc sma_b_hi
        sta sma_out_hi
        lda sma_a_sgn
        sta sma_out_sgn
        rts

sma_a_lo:   .byte 0
sma_a_hi:   .byte 0
sma_a_sgn:  .byte 0
sma_b_lo:   .byte 0
sma_b_hi:   .byte 0
sma_b_sgn:  .byte 0
sma_out_lo: .byte 0
sma_out_hi: .byte 0
sma_out_sgn:.byte 0


;---------------------------------------------------------------------------------------
; signed_add_sat - 8-bit sign-magnitude add with magnitude saturation at 255
; instead of wrapping. Used by the per-frame orientation-vector rotation, where
; the 8-bit packed storage cannot grow beyond 255 without losing the value's
; sign (since the high bit isn't reserved). Different-sign case can never
; overflow (it's a subtraction); only same-sign needs the clamp.
;
; Inputs:  sa_a_mag, sa_a_sgn, sa_b_mag, sa_b_sgn
; Outputs: A = mag (clamped 0..255), X = sign byte
;---------------------------------------------------------------------------------------
signed_add_sat:
        lda sa_a_sgn
        eor sa_b_sgn
        and #$80
        beq _sas_same

        ; Different signs: subtract smaller magnitude from larger (no overflow).
        lda sa_a_mag
        cmp sa_b_mag
        bcs _sas_a_bigger
        lda sa_b_mag
        sec
        sbc sa_a_mag
        ldx sa_b_sgn
        rts
_sas_a_bigger:
        sec
        sbc sa_b_mag
        ldx sa_a_sgn
        rts

_sas_same:
        clc
        lda sa_a_mag
        adc sa_b_mag
        bcc _sas_no_overflow
        lda #255                        ; saturate
_sas_no_overflow:
        ldx sa_a_sgn
        rts


;---------------------------------------------------------------------------------------
; rotate_pos_pair_inplace - small-angle rotation of two 16-bit signed-magnitude
; axes by an 8-bit signed angle (theta). Linearized rotation:
;
;   new_a = a + b * theta / 256
;   new_b = b - a * theta / 256
;
; Used to rotate ship positions by the player's per-frame alpha (roll) and
; beta (pitch). Reads/writes through ZP pointers so it can target any pair
; of 3-byte (lo, hi, sgn) signed-magnitude values.
;
; Inputs:  pos_a_ptr -> 3 bytes (lo, hi, sgn) for axis a
;          pos_b_ptr -> 3 bytes (lo, hi, sgn) for axis b
;          rot_theta_mag, rot_theta_sgn (8-bit signed-magnitude)
; Outputs: pos_a_ptr's and pos_b_ptr's bytes mutated in place.
;---------------------------------------------------------------------------------------
rotate_pos_pair_inplace:
        ; --- delta_a = b * theta / 256 (16-bit signed-mag) ---
        ldy #0
        lda (pos_b_ptr),y
        sta MULTINA
        iny
        lda (pos_b_ptr),y
        sta MULTINA+1
        lda #0
        sta MULTINA+2
        sta MULTINA+3
        lda rot_theta_mag
        sta MULTINB
        lda #0
        sta MULTINB+1
        sta MULTINB+2
        sta MULTINB+3
        lda MULTOUT+1
        sta _rp_delta_a_lo
        lda MULTOUT+2
        sta _rp_delta_a_hi
        ldy #2
        lda (pos_b_ptr),y
        eor rot_theta_sgn
        and #$80
        sta _rp_delta_a_sgn

        ; --- delta_b = -a * theta / 256 (16-bit signed-mag) ---
        ldy #0
        lda (pos_a_ptr),y
        sta MULTINA
        iny
        lda (pos_a_ptr),y
        sta MULTINA+1
        lda #0
        sta MULTINA+2
        sta MULTINA+3
        lda rot_theta_mag
        sta MULTINB
        lda #0
        sta MULTINB+1
        sta MULTINB+2
        sta MULTINB+3
        lda MULTOUT+1
        sta _rp_delta_b_lo
        lda MULTOUT+2
        sta _rp_delta_b_hi
        ldy #2
        lda (pos_a_ptr),y
        eor rot_theta_sgn
        eor #$80                        ; flip for the leading minus
        and #$80
        sta _rp_delta_b_sgn

        ; --- a = a + delta_a (sm16_add) ---
        ldy #0
        lda (pos_a_ptr),y
        sta sma_a_lo
        iny
        lda (pos_a_ptr),y
        sta sma_a_hi
        ldy #2
        lda (pos_a_ptr),y
        sta sma_a_sgn
        lda _rp_delta_a_lo
        sta sma_b_lo
        lda _rp_delta_a_hi
        sta sma_b_hi
        lda _rp_delta_a_sgn
        sta sma_b_sgn
        jsr sm16_add
        ldy #0
        lda sma_out_lo
        sta (pos_a_ptr),y
        iny
        lda sma_out_hi
        sta (pos_a_ptr),y
        ldy #2
        lda sma_out_sgn
        sta (pos_a_ptr),y

        ; --- b = b + delta_b (sm16_add) ---
        ldy #0
        lda (pos_b_ptr),y
        sta sma_a_lo
        iny
        lda (pos_b_ptr),y
        sta sma_a_hi
        ldy #2
        lda (pos_b_ptr),y
        sta sma_a_sgn
        lda _rp_delta_b_lo
        sta sma_b_lo
        lda _rp_delta_b_hi
        sta sma_b_hi
        lda _rp_delta_b_sgn
        sta sma_b_sgn
        jsr sm16_add
        ldy #0
        lda sma_out_lo
        sta (pos_b_ptr),y
        iny
        lda sma_out_hi
        sta (pos_b_ptr),y
        ldy #2
        lda sma_out_sgn
        sta (pos_b_ptr),y
        rts

rot_theta_mag:   .byte 0
rot_theta_sgn:   .byte 0
_rp_delta_a_lo:  .byte 0
_rp_delta_a_hi:  .byte 0
_rp_delta_a_sgn: .byte 0
_rp_delta_b_lo:  .byte 0
_rp_delta_b_hi:  .byte 0
_rp_delta_b_sgn: .byte 0


;---------------------------------------------------------------------------------------
; rotate_orient_xy_inplace / rotate_orient_yz_inplace - small-angle rotation
; of an 8-bit packed orientation vector (4 bytes: xmag, ymag, zmag, sign byte
; with bit7=sgn_x, bit6=sgn_y, bit5=sgn_z) by an 8-bit signed angle.
;
; XY variant rotates components x and y around the z axis (preserves z).
; YZ variant rotates components y and z around the x axis (preserves x).
;
; Magnitudes saturate at 255 via signed_add_sat. With the player rate caps in
; place this only triggers in pathological cases; small numerical drift is
; tolerated for V1 (Elite proper periodically renormalizes; we can add that
; later if it becomes visible).
;
; Inputs:  orient_vec_ptr -> 4-byte packed orientation vector
;          rot_theta_mag, rot_theta_sgn (8-bit signed-magnitude)
; Outputs: vector mutated in place.
;---------------------------------------------------------------------------------------
rotate_orient_xy_inplace:
        ; Unpack x and y components into rot8_*
        ldy #0
        lda (orient_vec_ptr),y
        sta rot8_a_mag                  ; x mag
        iny
        lda (orient_vec_ptr),y
        sta rot8_b_mag                  ; y mag
        ldy #3
        lda (orient_vec_ptr),y
        sta ro_packed_orig             ; preserve packed sign byte
        and #$80
        sta rot8_a_sgn                  ; x sign (bit 7)
        lda ro_packed_orig
        and #$40
        asl                             ; bit 6 -> bit 7
        sta rot8_b_sgn                  ; y sign

        jsr rotate_8bit_pair

        ; Write back x, y mags
        ldy #0
        lda rot8_a_mag
        sta (orient_vec_ptr),y
        iny
        lda rot8_b_mag
        sta (orient_vec_ptr),y

        ; Repack sign byte: new x bit 7, new y bit 7 -> bit 6, preserve bit 5 (z)
        lda ro_packed_orig
        and #$20                        ; preserve bit 5
        sta ro_repack_tmp
        lda rot8_a_sgn
        and #$80
        ora ro_repack_tmp
        sta ro_repack_tmp
        lda rot8_b_sgn
        and #$80
        lsr                             ; bit 7 -> bit 6
        ora ro_repack_tmp
        ldy #3
        sta (orient_vec_ptr),y
        rts


rotate_orient_yz_inplace:
        ; Unpack y and z components into rot8_*
        ldy #1
        lda (orient_vec_ptr),y
        sta rot8_a_mag                  ; y mag
        iny
        lda (orient_vec_ptr),y
        sta rot8_b_mag                  ; z mag
        ldy #3
        lda (orient_vec_ptr),y
        sta ro_packed_orig
        and #$40
        asl                             ; bit 6 -> bit 7 = y sign
        sta rot8_a_sgn
        lda ro_packed_orig
        and #$20
        asl
        asl                             ; bit 5 -> bit 7 = z sign
        sta rot8_b_sgn

        jsr rotate_8bit_pair

        ; Write back y, z mags
        ldy #1
        lda rot8_a_mag
        sta (orient_vec_ptr),y
        iny
        lda rot8_b_mag
        sta (orient_vec_ptr),y

        ; Repack sign byte: preserve bit 7 (x), new y -> bit 6, new z -> bit 5
        lda ro_packed_orig
        and #$80                        ; preserve bit 7 (x sign)
        sta ro_repack_tmp
        lda rot8_a_sgn
        and #$80
        lsr                             ; bit 7 -> bit 6 (y)
        ora ro_repack_tmp
        sta ro_repack_tmp
        lda rot8_b_sgn
        and #$80
        lsr
        lsr                             ; bit 7 -> bit 5 (z)
        ora ro_repack_tmp
        ldy #3
        sta (orient_vec_ptr),y
        rts


;---------------------------------------------------------------------------------------
; rotate_8bit_pair - common back-end for the orient_*_inplace helpers above.
; Rotates two 8-bit signed-magnitude scalars by an 8-bit signed angle:
;
;   new_a = a + b * theta / 256
;   new_b = b - a * theta / 256
;
; Inputs/Outputs: rot8_a_mag/sgn, rot8_b_mag/sgn (mutated in place)
; Inputs:         rot_theta_mag, rot_theta_sgn (read only)
;
; Uses signed_add_sat so growing magnitudes clamp at 255 instead of wrapping.
;---------------------------------------------------------------------------------------
rotate_8bit_pair:
        ; Stash old a (delta_b needs the original a).
        lda rot8_a_mag
        sta _r8_a_mag_orig
        lda rot8_a_sgn
        sta _r8_a_sgn_orig

        ; delta_a = b * theta / 256, sign = b_sgn ^ theta_sgn
        lda rot8_b_mag
        sta em_Q
        lda rot_theta_mag
        jsr elite_fmltu
        sta _r8_delta_a_mag
        lda rot8_b_sgn
        eor rot_theta_sgn
        and #$80
        sta _r8_delta_a_sgn

        ; delta_b = -a * theta / 256, sign = a_sgn ^ theta_sgn ^ #$80
        lda _r8_a_mag_orig
        sta em_Q
        lda rot_theta_mag
        jsr elite_fmltu
        sta _r8_delta_b_mag
        lda _r8_a_sgn_orig
        eor rot_theta_sgn
        eor #$80                        ; flip for the leading minus
        and #$80
        sta _r8_delta_b_sgn

        ; new_a = a + delta_a (saturating)
        lda rot8_a_mag
        sta sa_a_mag
        lda rot8_a_sgn
        sta sa_a_sgn
        lda _r8_delta_a_mag
        sta sa_b_mag
        lda _r8_delta_a_sgn
        sta sa_b_sgn
        jsr signed_add_sat
        sta rot8_a_mag
        stx rot8_a_sgn

        ; new_b = b + delta_b (saturating)
        lda rot8_b_mag
        sta sa_a_mag
        lda rot8_b_sgn
        sta sa_a_sgn
        lda _r8_delta_b_mag
        sta sa_b_mag
        lda _r8_delta_b_sgn
        sta sa_b_sgn
        jsr signed_add_sat
        sta rot8_b_mag
        stx rot8_b_sgn
        rts


rot8_a_mag:        .byte 0
rot8_a_sgn:        .byte 0
rot8_b_mag:        .byte 0
rot8_b_sgn:        .byte 0
_r8_a_mag_orig:    .byte 0
_r8_a_sgn_orig:    .byte 0
_r8_delta_a_mag:   .byte 0
_r8_delta_a_sgn:   .byte 0
_r8_delta_b_mag:   .byte 0
_r8_delta_b_sgn:   .byte 0
ro_packed_orig:   .byte 0
ro_repack_tmp:    .byte 0


;---------------------------------------------------------------------------------------
; project_rotated - given rx_*/ry_*/rz_* (sign-magnitude rotated local coords),
; add the camera-space target centre and perspective-project to screen.
;
; Camera-space centre = (0, target_cy_world, target_cz_world). The line drawer
; uses a plot-time viewport clip while the Cobra is being drawn. Unsafe/near-plane
; vertices are marked invalid so we still skip geometry that would need z-clipping.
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

        lda ca_out_sgn
        bmi _pr_invalid                 ; behind camera
        lda ca_out_hi
        bne _pr_zok
        lda ca_out_lo
        cmp #COBRA_NEAR_Z
        bcc _pr_invalid
_pr_zok:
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

        ; --- screen_x = (cx_world * 256) / wz ---
        lda #0
        sta MULTINA
        sta MULTINA+3
        lda ca_out_lo
        sta MULTINA+1
        lda ca_out_hi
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

        ; --- screen_y ---
        lda #0
        sta MULTINA
        sta MULTINA+3
        lda ca_out_lo
        sta MULTINA+1
        lda ca_out_hi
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
        lda DIVOUT+5
        beq _pr_yq_ok
        bit ca_out_sgn
        bmi _pr_yoverflow_down
        lda #0                          ; above viewport
        jmp _pr_ystore
_pr_yoverflow_down:
        lda #255                        ; below viewport
        jmp _pr_ystore
_pr_yq_ok:
        lda DIVOUT+4
        sta cb_tmp
        bit ca_out_sgn
        bmi _pr_yneg
        ; positive camera-y -> screen_y = CY - q
        sec
        lda #COBRA_CY
        sbc cb_tmp
        bcs _pr_ystore
        lda #0
        jmp _pr_ystore
_pr_yneg:
        ; negative camera-y -> screen_y = CY + q
        clc
        lda #COBRA_CY
        adc cb_tmp
        bcc _pr_ystore
        lda #255
_pr_ystore:
        ldx cb_idx
        sta vertex_screen_y,x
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
        sta vertex_screen_valid,x
        rts

_pr_xlo:    .byte 0
_pr_xhi:    .byte 0
_pr_cx_sgn: .byte 0


;---------------------------------------------------------------------------------------
; compute_face_visibility - for each of 13 faces, rotate the face normal into
; camera space and test it against the active target centre vector. Store
; face_visible[i] = 1 (visible) or 0 (back-facing).
;
; Face layout (4 bytes): sign_byte, |nx|, |ny|, |nz|.
; A face is visible if normal dot target_centre <= 0. For a centred ship this
; collapses to the old rotated_nz <= 0 rule; for off-axis ships it also accounts
; for the target's screen-side position.
;---------------------------------------------------------------------------------------
compute_face_visibility:
        ; Scale the target centre down to a common 8-bit magnitude for the dot
        ; product. If any component needs a high byte, use all high bytes so the
        ; x/y/z ratios stay coherent; otherwise use all low bytes for close-in
        ; small values.
        lda target_cx_world_hi
        ora target_cy_world_hi
        ora target_cz_world_hi
        beq _cf_use_lo
        lda target_cx_world_hi
        sta _cf_cxmag
        lda target_cy_world_hi
        sta _cf_cymag
        lda target_cz_world_hi
        sta _cf_czmag
        bra _cf_scale_done
_cf_use_lo:
        lda target_cx_world_lo
        sta _cf_cxmag
        lda target_cy_world_lo
        sta _cf_cymag
        lda target_cz_world_lo
        sta _cf_czmag
_cf_scale_done:
        lda target_cx_world_sgn
        sta _cf_cxsgn
        lda target_cy_world_sgn
        sta _cf_cysgn
        lda target_cz_world_sgn
        sta _cf_czsgn

        ldx #0
_cf_loop:
        stx cb_idx

        txa
        asl
        asl
        clc
        adc #<cobra_faces
        sta cb_vptr
        lda #>cobra_faces
        adc #0
        sta cb_vptr+1

        ldy #0
        lda (cb_vptr),y
        sta cb_sign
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

        ; dot = nx*cx + ny*cy + nz*cz. Products are scaled by /256, but all
        ; terms use the same scale so the sign of the sum is preserved enough
        ; for culling.
        lda _cf_cxmag
        sta em_Q
        lda rx_mag
        jsr elite_fmltu
        sta sa_a_mag
        lda rx_sgn
        eor _cf_cxsgn
        and #$80
        sta sa_a_sgn

        lda _cf_cymag
        sta em_Q
        lda ry_mag
        jsr elite_fmltu
        sta sa_b_mag
        lda ry_sgn
        eor _cf_cysgn
        and #$80
        sta sa_b_sgn

        jsr signed_add
        sta sa_a_mag
        stx sa_a_sgn

        lda _cf_czmag
        sta em_Q
        lda rz_mag
        jsr elite_fmltu
        sta sa_b_mag
        lda rz_sgn
        eor _cf_czsgn
        and #$80
        sta sa_b_sgn

        jsr signed_add                  ; A = |dot|, X = sign byte
        ; Grazing angle counts as visible; without this, silhouette/detail
        ; edges blink out at exactly perpendicular views.
        cmp #0
        beq _cf_visible
        txa
        and #$80
        beq _cf_back                    ; positive sign -> back-facing
_cf_visible:
        lda #1
        bne _cf_store
_cf_back:
        lda #0
_cf_store:
        ldx cb_idx
        sta face_visible,x

        inx
        cpx #COBRA_NUM_FACES
        bne _cf_loop
        rts

_cf_cxmag: .byte 0
_cf_cymag: .byte 0
_cf_czmag: .byte 0
_cf_cxsgn: .byte 0
_cf_cysgn: .byte 0
_cf_czsgn: .byte 0



;---------------------------------------------------------------------------------------
; draw_cobra_at - render the Cobra at the yaw angle stored in cb_angle.
; Caller must have a clean bitmap (and any text labels already rendered).
;---------------------------------------------------------------------------------------
;---------------------------------------------------------------------------------------
; compute_view_trig - populate cb_sin/cos, cb_psin/pcos, and the four pitch/yaw
; composite products. Called once per frame from animate_cobra so the star field
; (pitch only) and every cobra rendered this frame share one trig snapshot.
;
; This routine no longer computes any per-target camera-space position -- the
; star field doesn't need one and each cobra needs its own. Call
; compute_target_camera_position once per cobra to fill in target_c[xyz]_world.
;---------------------------------------------------------------------------------------
compute_view_trig:
        lda cb_angle
        jsr smooth_signed_sin
        sta cb_sin_mag
        stx cb_sin_sgn

        lda cb_angle
        clc
        adc #64                         ; cos(t) = sin(t + pi/2); pi/2 = 64 in 8-bit angle
        jsr smooth_signed_sin
        sta cb_cos_mag
        stx cb_cos_sgn

        lda cb_pangle
        jsr smooth_signed_sin_16        ; reads cb_pangle_lo for sub-frame smooth
        sta cb_psin_mag
        stx cb_psin_sgn

        lda cb_pangle
        clc
        adc #64
        jsr smooth_signed_sin_16
        sta cb_pcos_mag
        stx cb_pcos_sgn

        jsr precompute_composites
        rts


;---------------------------------------------------------------------------------------
; compute_target_camera_position - transform the world-space target position
; in (tgt_wx_*, tgt_wy_*, tgt_wz_*) into camera-space target_c[xyz]_world.
; This delegates to the roll-then-pitch camera transform below. A target straight
; ahead has cx=0 regardless of roll; pitch moves it through cockpit Y.
;
;---------------------------------------------------------------------------------------
compute_target_camera_position:
        jmp compute_target_camera_position_roll_pitch

.if 0
        lda #0
        sta cobra_off_screen

        ; cx = wx*cr - wy*(cp*sr) + wz*(sp*sr)
        lda tgt_wx_lo
        sta MULTINA
        lda tgt_wx_hi
        sta MULTINA+1
        lda #0
        sta MULTINA+2
        sta MULTINA+3
        lda cb_cos_mag
        sta MULTINB
        lda #0
        sta MULTINB+1
        sta MULTINB+2
        sta MULTINB+3
        lda MULTOUT+1
        sta sma_a_lo
        lda MULTOUT+2
        sta sma_a_hi
        lda tgt_wx_sgn
        eor cb_cos_sgn
        and #$80
        sta sma_a_sgn

        lda tgt_wy_lo
        sta MULTINA
        lda tgt_wy_hi
        sta MULTINA+1
        lda #0
        sta MULTINA+2
        sta MULTINA+3
        lda cb_cp_sy_mag
        sta MULTINB
        lda #0
        sta MULTINB+1
        sta MULTINB+2
        sta MULTINB+3
        lda MULTOUT+1
        sta sma_b_lo
        lda MULTOUT+2
        sta sma_b_hi
        lda tgt_wy_sgn
        eor cb_cp_sy_sgn
        eor #$80
        sta sma_b_sgn
        jsr sm16_add
        lda sma_out_lo
        sta sma_a_lo
        lda sma_out_hi
        sta sma_a_hi
        lda sma_out_sgn
        sta sma_a_sgn

        lda tgt_wz_lo
        sta MULTINA
        lda tgt_wz_hi
        sta MULTINA+1
        lda #0
        sta MULTINA+2
        sta MULTINA+3
        lda cb_sp_sy_mag
        sta MULTINB
        lda #0
        sta MULTINB+1
        sta MULTINB+2
        sta MULTINB+3
        lda MULTOUT+1
        sta sma_b_lo
        lda MULTOUT+2
        sta sma_b_hi
        lda cb_sp_sy_sgn
        sta sma_b_sgn
        jsr sm16_add
        lda sma_out_lo
        sta target_cx_world_lo
        lda sma_out_hi
        sta target_cx_world_hi
        lda sma_out_sgn
        sta target_cx_world_sgn

        ; cy = wx*sr + wy*(cp*cr) - wz*(sp*cr)
        lda tgt_wx_lo
        sta MULTINA
        lda tgt_wx_hi
        sta MULTINA+1
        lda #0
        sta MULTINA+2
        sta MULTINA+3
        lda cb_sin_mag
        sta MULTINB
        lda #0
        sta MULTINB+1
        sta MULTINB+2
        sta MULTINB+3
        lda MULTOUT+1
        sta sma_a_lo
        lda MULTOUT+2
        sta sma_a_hi
        lda tgt_wx_sgn
        eor cb_sin_sgn
        and #$80
        sta sma_a_sgn

        lda tgt_wy_lo
        sta MULTINA
        lda tgt_wy_hi
        sta MULTINA+1
        lda #0
        sta MULTINA+2
        sta MULTINA+3
        lda cb_cp_cy_mag
        sta MULTINB
        lda #0
        sta MULTINB+1
        sta MULTINB+2
        sta MULTINB+3
        lda MULTOUT+1
        sta sma_b_lo
        lda MULTOUT+2
        sta sma_b_hi
        lda tgt_wy_sgn
        eor cb_cp_cy_sgn
        and #$80
        sta sma_b_sgn
        jsr sm16_add
        lda sma_out_lo
        sta sma_a_lo
        lda sma_out_hi
        sta sma_a_hi
        lda sma_out_sgn
        sta sma_a_sgn

        lda tgt_wz_lo
        sta MULTINA
        lda tgt_wz_hi
        sta MULTINA+1
        lda #0
        sta MULTINA+2
        sta MULTINA+3
        lda cb_sp_cy_mag
        sta MULTINB
        lda #0
        sta MULTINB+1
        sta MULTINB+2
        sta MULTINB+3
        lda MULTOUT+1
        sta sma_b_lo
        lda MULTOUT+2
        sta sma_b_hi
        lda cb_sp_cy_sgn
        eor #$80
        sta sma_b_sgn
        jsr sm16_add
        lda sma_out_lo
        sta target_cy_world_lo
        lda sma_out_hi
        sta target_cy_world_hi
        lda sma_out_sgn
        sta target_cy_world_sgn

        ; cz = wy*sp + wz*cp
        lda tgt_wy_lo
        sta MULTINA
        lda tgt_wy_hi
        sta MULTINA+1
        lda #0
        sta MULTINA+2
        sta MULTINA+3
        lda cb_psin_mag
        sta MULTINB
        lda #0
        sta MULTINB+1
        sta MULTINB+2
        sta MULTINB+3
        lda MULTOUT+1
        sta sma_a_lo
        lda MULTOUT+2
        sta sma_a_hi
        lda tgt_wy_sgn
        eor cb_psin_sgn
        and #$80
        sta sma_a_sgn

        lda tgt_wz_lo
        sta MULTINA
        lda tgt_wz_hi
        sta MULTINA+1
        lda #0
        sta MULTINA+2
        sta MULTINA+3
        lda cb_pcos_mag
        sta MULTINB
        lda #0
        sta MULTINB+1
        sta MULTINB+2
        sta MULTINB+3
        lda MULTOUT+1
        sta sma_b_lo
        lda MULTOUT+2
        sta sma_b_hi
        lda cb_pcos_sgn
        sta sma_b_sgn
        jsr sm16_add
        lda sma_out_lo
        sta target_cz_world_lo
        lda sma_out_hi
        sta target_cz_world_hi
        lda sma_out_sgn
        sta target_cz_world_sgn
        bmi _ctcp_new_offscreen

        lda target_cz_world_hi
        bne _ctcp_new_done
        lda target_cz_world_lo
        cmp #COBRA_NEAR_Z
        bcs _ctcp_new_done
_ctcp_new_offscreen:
        lda #1
        sta cobra_off_screen
_ctcp_new_done:
        rts


.endif
;---------------------------------------------------------------------------------------
; Roll-then-pitch transform.
;---------------------------------------------------------------------------------------
; compute_target_camera_position - transform the world-space target position
; in (tgt_wx_*, tgt_wy_*, tgt_wz_*) into camera-space target_c[xyz]_world, applying the
; player's roll followed by pitch (matching rotate_vertex_combined and the
; starfield's "roll first, pitch in cockpit space" behaviour). Caller must have called
; compute_view_trig this frame so cb_sin/cos and cb_psin/pcos are valid.
;
; Roll step:
;   cx_r = wx*cr - wy*sr
;   cy_r = wx*sr + wy*cr
; Pitch step:
;   cx_final = cx_r
;   cy_final = cy_r*cos(pitch) - wz*sin(pitch)
;   cz_final = cy_r*sin(pitch) + wz*cos(pitch)
;
; Sets cobra_off_screen = 1 if the resulting cz is behind the camera or closer
; than COBRA_NEAR_Z. Caller checks this to decide whether to render.
;
; Inputs:  tgt_wx_lo/hi/sgn, tgt_wy_lo/hi/sgn, tgt_wz_lo/hi  (wz non-negative)
; Outputs: target_c[xyz]_world_lo/hi/sgn, cobra_off_screen
;---------------------------------------------------------------------------------------
compute_target_camera_position_roll_pitch:
        lda #0
        sta cobra_off_screen

        ; ===== Roll step: rotate the world x/y offset into cockpit axes ========

        ; cx_r = wx*cr - wy*sr
        lda tgt_wx_lo
        sta MULTINA
        lda tgt_wx_hi
        sta MULTINA+1
        lda #0
        sta MULTINA+2
        sta MULTINA+3
        lda cb_cos_mag
        sta MULTINB
        lda #0
        sta MULTINB+1
        sta MULTINB+2
        sta MULTINB+3
        lda MULTOUT+1
        sta sma_a_lo
        lda MULTOUT+2
        sta sma_a_hi
        lda tgt_wx_sgn
        eor cb_cos_sgn
        and #$80
        sta sma_a_sgn

        lda tgt_wy_lo
        sta MULTINA
        lda tgt_wy_hi
        sta MULTINA+1
        lda #0
        sta MULTINA+2
        sta MULTINA+3
        lda cb_sin_mag
        sta MULTINB
        lda #0
        sta MULTINB+1
        sta MULTINB+2
        sta MULTINB+3
        lda MULTOUT+1
        sta sma_b_lo
        lda MULTOUT+2
        sta sma_b_hi
        lda tgt_wy_sgn
        eor cb_sin_sgn
        eor #$80                        ; -wy*sin(roll)
        sta sma_b_sgn

        jsr sm16_add
        lda sma_out_lo
        sta roll_cx_lo
        lda sma_out_hi
        sta roll_cx_hi
        lda sma_out_sgn
        sta roll_cx_sgn

        ; cy_r = wx*sr + wy*cr
        lda tgt_wx_lo
        sta MULTINA
        lda tgt_wx_hi
        sta MULTINA+1
        lda #0
        sta MULTINA+2
        sta MULTINA+3
        lda cb_sin_mag
        sta MULTINB
        lda #0
        sta MULTINB+1
        sta MULTINB+2
        sta MULTINB+3
        lda MULTOUT+1
        sta sma_a_lo
        lda MULTOUT+2
        sta sma_a_hi
        lda tgt_wx_sgn
        eor cb_sin_sgn
        and #$80
        sta sma_a_sgn

        lda tgt_wy_lo
        sta MULTINA
        lda tgt_wy_hi
        sta MULTINA+1
        lda #0
        sta MULTINA+2
        sta MULTINA+3
        lda cb_cos_mag
        sta MULTINB
        lda #0
        sta MULTINB+1
        sta MULTINB+2
        sta MULTINB+3
        lda MULTOUT+1
        sta sma_b_lo
        lda MULTOUT+2
        sta sma_b_hi
        lda tgt_wy_sgn
        eor cb_cos_sgn
        and #$80
        sta sma_b_sgn

        jsr sm16_add
        lda sma_out_lo
        sta roll_cy_lo
        lda sma_out_hi
        sta roll_cy_hi
        lda sma_out_sgn
        sta roll_cy_sgn

        ; x is unaffected by the pitch step.
        lda roll_cx_lo
        sta target_cx_world_lo
        lda roll_cx_hi
        sta target_cx_world_hi
        lda roll_cx_sgn
        sta target_cx_world_sgn

        ; ===== Pitch step: rotate the cockpit y/z offset =======================
        ; cy_final = roll_cy*cos(pitch)/256 - wz*sin(pitch)/256
        lda roll_cy_lo
        sta MULTINA
        lda roll_cy_hi
        sta MULTINA+1
        lda #0
        sta MULTINA+2
        sta MULTINA+3
        lda cb_pcos_mag
        sta MULTINB
        lda #0
        sta MULTINB+1
        sta MULTINB+2
        sta MULTINB+3
        lda MULTOUT+1
        sta sma_a_lo
        lda MULTOUT+2
        sta sma_a_hi
        lda roll_cy_sgn
        eor cb_pcos_sgn
        and #$80
        sta sma_a_sgn

        lda tgt_wz_lo
        sta MULTINA
        lda tgt_wz_hi
        sta MULTINA+1
        lda #0
        sta MULTINA+2
        sta MULTINA+3
        lda cb_psin_mag
        sta MULTINB
        lda #0
        sta MULTINB+1
        sta MULTINB+2
        sta MULTINB+3
        lda MULTOUT+1
        sta sma_b_lo
        lda MULTOUT+2
        sta sma_b_hi
        lda cb_psin_sgn
        eor #$80                        ; -wz*sin(pitch), with wz positive
        sta sma_b_sgn

        jsr sm16_add
        lda sma_out_lo
        sta target_cy_world_lo
        lda sma_out_hi
        sta target_cy_world_hi
        lda sma_out_sgn
        sta target_cy_world_sgn

        ; cz_final = roll_cy*sin(pitch)/256 + wz*cos(pitch)/256
        lda roll_cy_lo
        sta MULTINA
        lda roll_cy_hi
        sta MULTINA+1
        lda #0
        sta MULTINA+2
        sta MULTINA+3
        lda cb_psin_mag
        sta MULTINB
        lda #0
        sta MULTINB+1
        sta MULTINB+2
        sta MULTINB+3
        lda MULTOUT+1
        sta sma_a_lo
        lda MULTOUT+2
        sta sma_a_hi
        lda roll_cy_sgn
        eor cb_psin_sgn
        and #$80
        sta sma_a_sgn

        lda tgt_wz_lo
        sta MULTINA
        lda tgt_wz_hi
        sta MULTINA+1
        lda #0
        sta MULTINA+2
        sta MULTINA+3
        lda cb_pcos_mag
        sta MULTINB
        lda #0
        sta MULTINB+1
        sta MULTINB+2
        sta MULTINB+3
        lda MULTOUT+1
        sta sma_b_lo
        lda MULTOUT+2
        sta sma_b_hi
        lda cb_pcos_sgn
        sta sma_b_sgn

        jsr sm16_add
        lda sma_out_lo
        sta target_cz_world_lo
        lda sma_out_hi
        sta target_cz_world_hi
        lda sma_out_sgn
        sta target_cz_world_sgn
        bmi _ctcp_offscreen             ; centre is behind the camera

        lda target_cz_world_hi
        bne _ctcp_done
        lda target_cz_world_lo
        cmp #COBRA_NEAR_Z
        bcs _ctcp_done
_ctcp_offscreen:
        lda #1
        sta cobra_off_screen
_ctcp_done:
        rts

roll_cx_lo:  .byte 0
roll_cx_hi:  .byte 0
roll_cx_sgn: .byte 0
roll_cy_lo:  .byte 0
roll_cy_hi:  .byte 0
roll_cy_sgn: .byte 0


;---------------------------------------------------------------------------------------
; draw_cobra_at - render the active cobra using the current per-frame camera
; trig, per-ship yaw trig, and target_c[xyz]_world centre.
;---------------------------------------------------------------------------------------
draw_cobra_at:
        ; Render-gate: skip the whole pipeline if compute_target_camera_position
        ; flagged this target as off-screen or too close to the near plane.
        lda cobra_off_screen
        beq _dca_render_on
        rts
_dca_render_on:
        ; Bake the active ship's orientation into camera frame once per frame.
        ; All vertex and face-normal multiplies below pull from eff_*.
        jsr compute_effective_orientation
        jsr compute_face_visibility

        ; --- rotate + project all 28 vertices ---
        ldx #0
_dc_vloop:
        stx cb_idx

        ; cb_vptr = cobra_vertices + idx*6
        txa
        asl
        sta cobra_tmp
        asl
        clc
        adc cobra_tmp
        clc
        adc #<cobra_vertices
        sta cb_vptr
        lda #>cobra_vertices
        adc #0
        sta cb_vptr+1

        jsr rotate_vertex_combined
        jsr project_rotated

        ldx cb_idx
        inx
        cpx #COBRA_NUM_VERTS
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
        adc #<cobra_edges
        sta cb_eptr
        lda #>cobra_edges
        adc #0
        sta cb_eptr+1

        ; edge[1] = face1 | (face2 << 4). Skip if both faces are back-facing.
        ldy #1
        lda (cb_eptr),y
        and #$0F
        tax
        lda face_visible,x
        bne _dc_draw
        ldy #1
        lda (cb_eptr),y
        lsr
        lsr
        lsr
        lsr
        tax
        lda face_visible,x
        beq _dc_skip

_dc_draw:
        ldy #2
        lda (cb_eptr),y
        lsr
        lsr
        tax

        ; Skip only unsafe vertices (behind/too near camera). Viewport clipping
        ; happens per pixel in plot_pixel while plot_clip_enabled is set, so
        ; partial silhouettes can slide through the cockpit window edges.
        lda vertex_screen_valid,x
        beq _dc_skip

        lda vertex_screen_x_lo,x
        sta line_x0
        lda vertex_screen_x_hi,x
        sta line_x0+1
        lda vertex_screen_y,x
        sta line_y0

        ldy #3
        lda (cb_eptr),y
        lsr
        lsr
        tax

        lda vertex_screen_valid,x
        beq _dc_skip

        lda vertex_screen_x_lo,x
        sta line_x1
        lda vertex_screen_x_hi,x
        sta line_x1+1
        lda vertex_screen_y,x
        sta line_y1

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
        cpx #COBRA_NUM_EDGES
        bne _dc_eloop
        lda #0
        sta plot_clip_enabled
        rts


;---------------------------------------------------------------------------------------
; animate_cobra - clear+redraw loop, incrementing yaw each frame. SPACE exits.
; clear_bitmap wipes pixel data without disturbing the screen-RAM char codes that
; hold the title/prompt text, so labels stay put while the ship spins underneath.
;---------------------------------------------------------------------------------------
; Real Elite stores ALP1/ALP2 (roll rate) and BET1/BET2 (pitch rate) -- the
; <,>/S,X keys nudge the rate, the rate is applied to the angle every frame,
; and to stop you have to press the opposite key. We do the same: each tap
; bumps the rate by 1 (capped at +/-RATE_MAX), and animate_cobra advances
; cb_angle/cb_pangle by the rate every frame.
RATE_MAX        = 8                     ; max alpha/beta -- enough so roll stays
RATE_MIN        = $F8                   ; visible against perspective expansion at top speed

; Throttle model: A increments player_speed (capped at MAX_SPEED), Z decrements
; (capped at MIN_SPEED). Each frame, target positions move opposite the current
; camera-forward vector, so after pitching/rolling the flight path follows the
; ship's nose instead of staying pinned to old world-Z.
SPEED_MAX       = 40                    ; matches Elite DELTA's 1..40 range
SPEED_MIN       = 0                     ; (Elite has 1, we allow 0 for full stop)
; Z_MIN must keep the cobra fully on-screen. Worst case rotated extent is sqrt
; (128^2 + 90^2) ~= 156 in xz and 94 in y. With Z_MIN=600 -> world_z >= 444 ->
; max delta_x = 156*256/444 = 90 (ship width 180), max delta_y = 54 (height
; 108). Fits inside viewport with margin.
COBRA_Z_MIN     = 250                   ; close-pass distance: ship fills viewport
COBRA_Z_MAX     = 5000                  ; spawn far enough to start as a tiny dot
COBRA_VP_TOP    = 16                    ; viewport bounds for edge clipping
COBRA_VP_BOT    = 136
COBRA_VP_RIGHT_HI = 1                   ; x < 320 = (hi=1 AND lo<64) OR hi=0
COBRA_VP_RIGHT_LO = 64


; Cobra B (the wingman): a second target ship at a right-forward offset, used
; mainly as a fixed reference for the radar. It has its own world-space position
; and moves by the same camera-forward vector as A, just no HP / hit detection.
; Order matters in _ac_render: B is drawn first so
; target_c[xyz]_world ends the frame holding A's data, which is what
; check_laser_hit and the death-flash logic expect.
COBRA_B_WX_LO   = <800
COBRA_B_WX_HI   = >800
COBRA_B_WX_SGN  = $00                   ; positive = to the right of the player
COBRA_B_INIT_Z  = 3500                  ; starting world-z for cobra B


; Pulse laser: SPACE held + cooldown == 0 fires both laser lines for a couple of
; frames. The hit test follows Elite's HITCH: a shot connects when the line of
; fire passes through the cobra's bounding sphere -- i.e. when the cobra's
; apparent (x_lo, y_lo) in camera-frame coords satisfies
; (x_lo^2 + y_lo^2) <= COBRA_TGT_AREA, with x_hi and y_hi both zero. The target
; area constant lives in the cobra's blueprint at offset +1..+2 ($41 $23 -> 9025
; -> bounding radius ~95). Cobra has cb_hp shots before the death flash renders
; it red for DEATH_FLASH_FRAMES, then respawns at COBRA_Z_MAX with full HP.
COBRA_TGT_AREA_LO  = $41
COBRA_TGT_AREA_HI  = $23
COBRA_HP_MAX       = 8
FIRE_COOLDOWN      = 8
FIRE_FLASH_FRAMES  = 2
DEATH_FLASH_FRAMES = 6
LASER_COLOR        = $02                ; red
COBRA_DEATH_COLOR  = $02                ; red, used while HP-flash is active

; Laser endpoints. Bottom corners of the viewport up to the crosshair centre.
LASER_L_X       = 0
LASER_R_X       = 319
LASER_BOTTOM_Y  = COBRA_VP_BOT - 1      ; just inside the viewport
LASER_TIP_X     = COBRA_CX
LASER_TIP_Y     = COBRA_CY


; Pitch is integrated through a 16-bit fractional accumulator (cb_pangle is the
; high byte, cb_pangle_lo is the low byte). cb_pitch_rate is *also* 16-bit
; (cb_pitch_rate low + cb_pitch_rate_hi), and gets added to the full accumulator
; each frame -- so the per-frame angular step is always smooth, and tap-vs-hold
; gives a real ramp instead of the binary on/off you get with a single-step-cap
; rate.
;
; PITCH_RATE_MAX picks the top angular velocity at full ramp:
;   max_angles_per_sec = MAX/256 * 50fps = MAX * 0.195
;   max_pixels_per_frame ~= MAX/41
; INC is the per-tap acceleration/deceleration step, including the first tap
; from rest. That keeps startup easing symmetrical with the nice gradual
; slowdown from opposite-direction input.
; MAX/INC are deliberately modest so both visible and off-screen pitch motion
; stays gradual. Halving INC/MAX halves the step-1 pitch speed and the held-key
; top speed together.
PITCH_RATE_MAX       = 3280
PITCH_RATE_MIN       = -3280
PITCH_RATE_INC       = 128
; Deadzone: when |cb_pitch_rate| < this, snap to 0 before integrating into the
; pitch accumulator. Without it, decelerating with the opposite key can leave a
; tiny residual rate (the stars' /256 shift rounds it to 0 so they look stopped,
; but the cobra's fractional accumulator keeps advancing and the target slides).
; Keep this equal to INC so the first pitch step survives the snap-to-zero test.
PITCH_RATE_DEADZONE  = 128


; Throttle tick divider: A/Z keys nudge speed once every SPEED_TICK_DIV frames
; while held. With 50fps and DIV=4, that's 12.5 speed changes/sec, so going
; from 0 to SPEED_MAX=40 takes about 3.2 sec while holding A.
SPEED_TICK_DIV  = 4

animate_cobra:
        ; Park the ship in a level orientation at the mid-distance, speed 0,
        ; rotation rates 0.
        lda #0
        sta cb_angle
        sta cb_pangle
        sta player_speed
        sta cb_roll_rate
        sta cb_pitch_rate
        sta cb_pitch_rate_hi
        sta ac_speed_tick
        sta ac_kbd_row7
        sta cb_visible_page
        sta cb_pangle_lo
        sta cb_fire_cd
        sta cb_fire_flash
        sta cb_death_flash

        lda #COBRA_HP_MAX
        sta cb_hp
        lda #COBRA_COLOR
        sta cb_color

        lda #`CHAR_DATA_ALT
        sta bitmap_draw_bank

        ; Spawn the target ship far ahead so the player has something to chase.
        jsr respawn_cobra_a

        ; Cobra B starts mid-distance so it's visible right away off to the
        ; right while A is far. Uses the same throttle-driven physics as A.
        lda #COBRA_B_WX_LO
        sta cb_b_wx_lo
        lda #COBRA_B_WX_HI
        sta cb_b_wx_hi
        lda #COBRA_B_WX_SGN
        sta cb_b_wx_sgn
        lda #0
        sta cb_b_wy_lo
        sta cb_b_wy_hi
        sta cb_b_wy_sgn
        lda #<COBRA_B_INIT_Z
        sta cb_b_zdist
        lda #>COBRA_B_INIT_Z
        sta cb_b_zdist+1

        ; Seed each ship's orientation matrix once. After this MVEIT mutates
        ; the orientation vectors in place every frame using the player's
        ; alpha/beta deltas (and any per-ship rotation rates we add later).
        lda #<cb_a_nosev
        sta cur_orient_ptr
        lda #>cb_a_nosev
        sta cur_orient_ptr+1
        lda #0                          ; A faces the player
        jsr set_orientation_from_yaw

        lda #<cb_b_nosev
        sta cur_orient_ptr
        lda #>cb_b_nosev
        sta cur_orient_ptr+1
        lda #32                         ; B starts at ~45deg yaw
        jsr set_orientation_from_yaw

        ; Per-ship forward speed. Cobra A is stationary (the player chases it,
        ; matching Elite's idle-target convention). Cobra B drifts gently along
        ; its own nosev so per-ship velocity is visible without dominating play.
        lda #0
        sta cb_a_speed
        lda #4
        sta cb_b_speed

        ; Drain any stale keys queued from the previous screens.
        lda #0
        sta $D610
        sta $D610
        sta $D610

_ac_loop:
        jsr wait_vblank                 ; frame-lock to ~50 Hz

        ; -------- Matrix scan for A/Z (held detection, Elite-style) --------
        ; A and Z both live on row 1: A=col 2, Z=col 4.
        lda #$FD                        ; %11111101 -- select row 1 (PA bit 1 low)
        sta $DC00
        lda $DC01                       ; cleared bits = pressed columns
        sta ac_kbd_row1

        ; -------- Matrix scan for SPACE / RUN-STOP (row 7) --------
        ; SPACE = col 4, RUN/STOP = col 7. Cleared bits = pressed.
        lda #$7F                        ; %01111111 -- select row 7
        sta $DC00
        lda $DC01
        sta ac_kbd_row7
        and #$80                        ; bit 7 = STOP column
        beq _ac_done                    ; STOP held -> exit cockpit

        inc ac_speed_tick
        lda ac_speed_tick
        cmp #SPEED_TICK_DIV
        bcc _ac_after_throttle
        lda #0
        sta ac_speed_tick

        ; A held? bit 2 clear means pressed.
        lda ac_kbd_row1
        and #$04
        bne _ac_check_z
        lda player_speed
        cmp #SPEED_MAX
        beq _ac_check_z
        clc
        adc #1
        sta player_speed
_ac_check_z:
        lda ac_kbd_row1
        and #$10                        ; bit 4 = Z col
        bne _ac_after_throttle
        lda player_speed
        beq _ac_after_throttle
        sec
        sbc #1
        sta player_speed
_ac_after_throttle:

        ; -------- Pulse-laser cooldowns + death flash bookkeeping --------
        lda cb_fire_cd
        beq _ac_tick_flash
        dec cb_fire_cd
_ac_tick_flash:
        lda cb_fire_flash
        beq _ac_tick_death
        dec cb_fire_flash
_ac_tick_death:
        ; Death flash: render in red for DEATH_FLASH_FRAMES frames, then respawn
        ; the cobra fresh on the transition to zero. While flashing we skip the
        ; fire detection and the speed advance so the carcass freezes in place.
        lda cb_death_flash
        beq _ac_check_fire
        dec cb_death_flash
        bne _ac_drain                   ; still flashing -- skip fire/speed
        ; Just transitioned 1 -> 0: respawn the cobra fresh.
        jsr respawn_cobra_a
        lda #COBRA_HP_MAX
        sta cb_hp
        bra _ac_drain                   ; no fire on the same frame as respawn

_ac_check_fire:
        ; SPACE held + cooldown ready -> fire one shot.
        lda ac_kbd_row7
        and #$10                        ; col 4 = SPACE
        bne _ac_drain                   ; SPACE not held
        lda cb_fire_cd
        bne _ac_drain                   ; still cooling

        ; Arm cooldown + visible-flash.
        lda #FIRE_COOLDOWN
        sta cb_fire_cd
        lda #FIRE_FLASH_FRAMES
        sta cb_fire_flash

        ; Hit if the line of fire passes through the cobra's bounding sphere.
        ; check_laser_hit returns C set when the cobra's projected centre is
        ; within sqrt(COBRA_TGT_AREA) world-units of the crosshair.
        jsr check_laser_hit
        bcc _ac_drain                   ; missed -> drop into key drain

_ac_fire_hit:
        dec cb_hp
        bne _ac_drain
        ; HP just hit zero -- start the death flash.
        lda #DEATH_FLASH_FRAMES
        sta cb_death_flash

        ; -------- $D610 buffer for the other keys --------
        ; A/Z and SPACE/STOP events from the buffer are ignored -- those live on
        ; the matrix-scan path above. Everything else (S/X/,/.) gets dispatched.
_ac_drain:
        lda $D610
        beq _ac_render
        sta ac_key
        lda #0
        sta $D610
        lda ac_key

        ; Skip A/Z (already handled by matrix scan)
        cmp #'A'
        beq _ac_drain
        cmp #'a'
        beq _ac_drain
        cmp #'Z'
        beq _ac_drain
        cmp #'z'
        beq _ac_drain
        ; Skip the PETSCII-shifted forms 64tass uses too
        cmp #$C1                        ; PETSCII 'A'
        beq _ac_drain
        cmp #$DA                        ; PETSCII 'Z'
        beq _ac_drain

        ; Drain SPACE without acting -- matrix scan owns it now (fire key).
        cmp #' '
        beq _ac_drain

        cmp #','
        beq _ac_yaw_left
        cmp #'<'
        beq _ac_yaw_left
        cmp #'.'
        beq _ac_yaw_right
        cmp #'>'
        beq _ac_yaw_right

        and #$5F                        ; case-fold for letters
        cmp #$53                        ; 'S'
        beq _ac_pitch_up
        cmp #$58                        ; 'X'
        beq _ac_pitch_dn
        jmp _ac_drain                   ; unrecognised key -- check next buffered

_ac_yaw_left:                           ; (now: roll left -- decrements roll rate)
        lda cb_roll_rate
        cmp #RATE_MIN
        beq _ac_render
        sec
        sbc #1
        sta cb_roll_rate
        jmp _ac_render
_ac_yaw_right:                          ; roll right
        lda cb_roll_rate
        cmp #RATE_MAX
        beq _ac_render
        clc
        adc #1
        sta cb_roll_rate
        jmp _ac_render
_ac_pitch_up:
        ; rate -= INC (16-bit signed). First tap uses the same step as the rest
        ; of the ramp so pitch starts as gradually as it stops.
        sec
        lda cb_pitch_rate
        sbc #<PITCH_RATE_INC
        sta cb_pitch_rate
        lda cb_pitch_rate_hi
        sbc #>PITCH_RATE_INC
        sta cb_pitch_rate_hi
        ; Clamp to MIN: if (rate - MIN) < 0, rate < MIN -> reset to MIN.
        sec
        lda cb_pitch_rate
        sbc #<PITCH_RATE_MIN
        lda cb_pitch_rate_hi
        sbc #>PITCH_RATE_MIN
        bpl _ac_pitch_up_done
        lda #<PITCH_RATE_MIN
        sta cb_pitch_rate
        lda #>PITCH_RATE_MIN
        sta cb_pitch_rate_hi
_ac_pitch_up_done:
        jmp _ac_render
_ac_pitch_dn:
        ; rate += INC (16-bit signed). First tap uses the same step as the rest
        ; of the ramp so pitch starts as gradually as it stops.
        clc
        lda cb_pitch_rate
        adc #<PITCH_RATE_INC
        sta cb_pitch_rate
        lda cb_pitch_rate_hi
        adc #>PITCH_RATE_INC
        sta cb_pitch_rate_hi
        ; Clamp to MAX: if (MAX - rate) < 0, rate > MAX -> reset to MAX.
        sec
        lda #<PITCH_RATE_MAX
        sbc cb_pitch_rate
        lda #>PITCH_RATE_MAX
        sbc cb_pitch_rate_hi
        bpl _ac_pitch_dn_done
        lda #<PITCH_RATE_MAX
        sta cb_pitch_rate
        lda #>PITCH_RATE_MAX
        sta cb_pitch_rate_hi
_ac_pitch_dn_done:
        jmp _ac_render

_ac_render:
        ; Pitch deadzone: if |cb_pitch_rate| < PITCH_RATE_DEADZONE, snap to 0.
        ; Stops the cobra drifting from a tiny residual rate that the stars'
        ; coarser scaling already rounds away to 0.
        ; Range check: rate >= DEADZONE OR rate <= -DEADZONE -> outside, keep.
        sec
        lda cb_pitch_rate
        sbc #<PITCH_RATE_DEADZONE
        lda cb_pitch_rate_hi
        sbc #>PITCH_RATE_DEADZONE
        bpl _ac_pitch_dz_done           ; rate >= DEADZONE
        clc
        lda cb_pitch_rate
        adc #<PITCH_RATE_DEADZONE
        sta cb_tmp
        lda cb_pitch_rate_hi
        adc #>PITCH_RATE_DEADZONE
        bmi _ac_pitch_dz_done           ; rate <= -DEADZONE
        ora cb_tmp
        beq _ac_pitch_dz_done           ; rate == -DEADZONE
        ; Inside (-DEADZONE, +DEADZONE): snap to 0.
        lda #0
        sta cb_pitch_rate
        sta cb_pitch_rate_hi
_ac_pitch_dz_done:

        ; Elite-style MVEIT physics: in-place mutation of every ship's
        ; (camera-frame) position and orientation by the player's per-frame
        ; alpha (cb_roll_rate) and beta (cb_pitch_rate_hi). No more world-frame
        ; vs camera-frame split, no more accumulated cb_pangle/cb_angle.
        jsr compute_view_trig           ; produces cb_sin/cos still used by stars
        jsr mveit_advance
_ac_after_speed:
        jsr cockpit_select_back_buffer

.if COBRA_DEBUG_NO_VIEW_CLEAR = 0
        lda #$00
        jsr clear_bitmap_viewport       ; partial clear so dashboard pixels survive
.endif
        jsr update_and_plot_stars       ; star field first

        ; --- Cobra B (wingman): world-anchored, full x/y/z position. Drawn
        ;     first so target_c* ends the frame holding A's data for hit tests.
        lda #COBRA_COLOR
        sta cb_color
        lda #<cb_b_nosev
        sta cur_orient_ptr
        lda #>cb_b_nosev
        sta cur_orient_ptr+1
        lda cb_b_wx_lo
        sta tgt_wx_lo
        lda cb_b_wx_hi
        sta tgt_wx_hi
        lda cb_b_wx_sgn
        sta tgt_wx_sgn
        lda cb_b_wy_lo
        sta tgt_wy_lo
        lda cb_b_wy_hi
        sta tgt_wy_hi
        lda cb_b_wy_sgn
        sta tgt_wy_sgn
        lda cb_b_zdist
        sta tgt_wz_lo
        lda cb_b_zdist+1
        sta tgt_wz_hi
        jsr compute_target_camera_position
        ; Snapshot camera-frame position for the radar (compute_target_camera_position
        ; clobbers target_c* on the next call).
        lda target_cx_world_hi
        sta cb_b_cam_x_hi
        lda target_cx_world_sgn
        sta cb_b_cam_x_sgn
        lda target_cy_world_hi
        sta cb_b_cam_y_hi
        lda target_cy_world_sgn
        sta cb_b_cam_y_sgn
        lda target_cz_world_hi
        sta cb_b_cam_z_hi
        lda target_cz_world_sgn
        sta cb_b_cam_z_sgn
        jsr draw_cobra_at

        ; --- Cobra A (the chase target): full x/y/z world-relative position.
        ;     Last so target_c[xyz]_world stays valid for laser hit testing.
        lda cb_death_flash
        beq _ac_a_normal_color
        lda #COBRA_DEATH_COLOR
        bra _ac_a_store_color
_ac_a_normal_color:
        lda #COBRA_COLOR
_ac_a_store_color:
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
        lda cb_zdist
        sta tgt_wz_lo
        lda cb_zdist+1
        sta tgt_wz_hi
        jsr compute_target_camera_position
        ; Snapshot camera-frame position for the radar.
        lda target_cx_world_hi
        sta cb_a_cam_x_hi
        lda target_cx_world_sgn
        sta cb_a_cam_x_sgn
        lda target_cy_world_hi
        sta cb_a_cam_y_hi
        lda target_cy_world_sgn
        sta cb_a_cam_y_sgn
        lda target_cz_world_hi
        sta cb_a_cam_z_hi
        lda target_cz_world_sgn
        sta cb_a_cam_z_sgn
        jsr draw_cobra_at

        jsr draw_lasers                 ; pulse-laser overlay (no-op unless flashing)
        jsr draw_cockpit_border         ; viewport clear erases the upper rim
        jsr redraw_sp_bar               ; live throttle gauge
        jsr scanner_update              ; radar dots+sticks for both cobras
        jsr wait_vblank
        jsr cockpit_flip_buffers
        jmp _ac_loop

_ac_done:
        rts


;---------------------------------------------------------------------------------------
; check_laser_hit - return C=1 if the cobra's centre is inside the laser's
; line-of-fire bounding sphere this frame, C=0 otherwise. Mirrors Elite's HITCH
; algorithm: target_cx_hi != 0 OR target_cy_hi != 0 -> miss; else compare
; (target_cx_lo^2 + target_cy_lo^2) vs the cobra's targetable_area constant.
;
; For pitch-only camera (V1), target_cx is always zero, so this reduces to
; testing target_cy_lo^2 against COBRA_TGT_AREA. Adding camera roll/yaw later
; composes target_cx and the full sum-of-squares form takes over naturally.
;---------------------------------------------------------------------------------------
check_laser_hit:
        lda cobra_off_screen
        bne _hit_miss

        ; Off-axis miss: high byte of either world offset non-zero -> too far
        ; from the line of fire to bother squaring. Both axes matter now that
        ; camera roll mixes cx and cy in compute_target_camera_position.
        lda target_cx_world_hi
        bne _hit_miss
        lda target_cy_world_hi
        bne _hit_miss

        ; cy^2 -> hit_sq_*
        lda target_cy_world_lo
        sta MULTINA
        sta MULTINB
        lda #0
        sta MULTINA+1
        sta MULTINA+2
        sta MULTINA+3
        sta MULTINB+1
        sta MULTINB+2
        sta MULTINB+3
        lda MULTOUT
        sta hit_sq_lo
        lda MULTOUT+1
        sta hit_sq_hi

        ; cx^2 + cy^2 -> hit_sq_*
        lda target_cx_world_lo
        sta MULTINA
        sta MULTINB
        lda #0
        sta MULTINA+1
        sta MULTINA+2
        sta MULTINA+3
        sta MULTINB+1
        sta MULTINB+2
        sta MULTINB+3
        clc
        lda MULTOUT
        adc hit_sq_lo
        sta hit_sq_lo
        lda MULTOUT+1
        adc hit_sq_hi
        sta hit_sq_hi
        bcs _hit_miss                   ; sum overflowed 16 bits -> way off-axis

        ; Compare 16-bit squared distance vs targetable_area.
        lda hit_sq_hi
        cmp #COBRA_TGT_AREA_HI
        bcc _hit_yes
        bne _hit_miss
        lda hit_sq_lo
        cmp #COBRA_TGT_AREA_LO
        bcc _hit_yes
_hit_miss:
        clc
        rts
_hit_yes:
        sec
        rts

hit_sq_lo: .byte 0
hit_sq_hi: .byte 0


;---------------------------------------------------------------------------------------
; draw_lasers - if cb_fire_flash > 0, overlay two red laser lines from the
; bottom corners of the viewport up to the crosshair centre. No-op otherwise.
; Drawn after the cobra so the lasers visually cross over the ship body.
;---------------------------------------------------------------------------------------
draw_lasers:
        lda cb_fire_flash
        beq _dl_done

        ; Left laser: (LASER_L_X, LASER_BOTTOM_Y) -> (LASER_TIP_X, LASER_TIP_Y)
        lda #<LASER_L_X
        sta line_x0
        lda #>LASER_L_X
        sta line_x0+1
        lda #LASER_BOTTOM_Y
        sta line_y0
        lda #<LASER_TIP_X
        sta line_x1
        lda #>LASER_TIP_X
        sta line_x1+1
        lda #LASER_TIP_Y
        sta line_y1
        lda #LASER_COLOR
        sta line_col
        jsr draw_line

        ; Right laser: (LASER_R_X, LASER_BOTTOM_Y) -> (LASER_TIP_X, LASER_TIP_Y)
        lda #<LASER_R_X
        sta line_x0
        lda #>LASER_R_X
        sta line_x0+1
        lda #LASER_BOTTOM_Y
        sta line_y0
        lda #<LASER_TIP_X
        sta line_x1
        lda #>LASER_TIP_X
        sta line_x1+1
        lda #LASER_TIP_Y
        sta line_y1
        lda #LASER_COLOR
        sta line_col
        jsr draw_line
_dl_done:
        rts


;---------------------------------------------------------------------------------------
; compute_motion_delta - compute this frame's world-space object delta from the
; current camera-forward vector. Since objects are stored relative to the player,
; moving the player forward means each object position gets:
;   obj -= speed * forward
;
; With the roll-then-pitch camera convention:
;   forward_x = sin(pitch) * sin(roll)
;   forward_y = sin(pitch) * cos(roll)
;   forward_z = cos(pitch)
;---------------------------------------------------------------------------------------
compute_motion_delta:
        lda #0
        sta motion_dx_mag
        sta motion_dx_sgn
        sta motion_dy_mag
        sta motion_dy_sgn
        sta motion_dz_mag
        sta motion_dz_sgn

        lda player_speed
        beq _cmd_done
        sta em_Q
        lda cb_sp_sy_mag                ; speed * sin_pitch * sin_roll / 256
        jsr elite_fmltu
        sta motion_dx_mag
        lda cb_sp_sy_sgn
        eor #$80                        ; obj -= forward_x
        sta motion_dx_sgn

        lda player_speed
        sta em_Q
        lda cb_sp_cy_mag                ; speed * sin_pitch * cos_roll / 256
        jsr elite_fmltu
        sta motion_dy_mag
        lda cb_sp_cy_sgn
        eor #$80                        ; obj -= forward_y
        sta motion_dy_sgn

        lda player_speed
        sta em_Q
        lda cb_pcos_mag                 ; speed * cos_pitch / 256
        jsr elite_fmltu
        sta motion_dz_mag
        lda cb_pcos_sgn
        eor #$80                        ; obj -= forward_z
        sta motion_dz_sgn
_cmd_done:
        rts


;---------------------------------------------------------------------------------------
; compute_ship_velocity - given a ship's orientation block (via cur_orient_ptr)
; and a forward speed in A, compute the ship's per-frame world-space velocity
; vector and store in ship_d[xyz]_mag/sgn:
;
;   ship_dx = nosev_x * speed / 256, sign = sgn_x of nosev
;   ship_dy = nosev_y * speed / 256, sign = sgn_y of nosev
;   ship_dz = nosev_z * speed / 256, sign = sgn_z of nosev
;
; This is the symmetric counterpart of compute_motion_delta: that one builds
; the player's "obj relative to player" delta, this one builds the ship's
; "I'm moving along my own nose" delta. apply_speed_to_cobra* sums them.
;
; Inputs:  cur_orient_ptr -> 12-byte orientation block (nosev at offset 0..3)
;          A = forward speed (0..255)
; Outputs: ship_d[xyz]_mag/sgn (zeroed if speed = 0)
;---------------------------------------------------------------------------------------
compute_ship_velocity:
        sta _csv_speed
        bne _csv_compute
        sta ship_dx_mag
        sta ship_dx_sgn
        sta ship_dy_mag
        sta ship_dy_sgn
        sta ship_dz_mag
        sta ship_dz_sgn
        rts

_csv_compute:
        ; ship_dx = nosev_xmag * speed / 256, sign from nosev sign-byte bit 7
        ldy #0
        lda (cur_orient_ptr),y
        sta em_Q
        lda _csv_speed
        jsr elite_fmltu
        sta ship_dx_mag
        ldy #3
        lda (cur_orient_ptr),y
        and #$80
        sta ship_dx_sgn

        ; ship_dy = nosev_ymag * speed / 256, sign from bit 6 -> bit 7
        ldy #1
        lda (cur_orient_ptr),y
        sta em_Q
        lda _csv_speed
        jsr elite_fmltu
        sta ship_dy_mag
        ldy #3
        lda (cur_orient_ptr),y
        and #$40
        asl
        sta ship_dy_sgn

        ; ship_dz = nosev_zmag * speed / 256, sign from bit 5 -> bit 7
        ldy #2
        lda (cur_orient_ptr),y
        sta em_Q
        lda _csv_speed
        jsr elite_fmltu
        sta ship_dz_mag
        ldy #3
        lda (cur_orient_ptr),y
        and #$20
        asl
        asl
        sta ship_dz_sgn
        rts

_csv_speed:    .byte 0
ship_dx_mag:   .byte 0
ship_dx_sgn:   .byte 0
ship_dy_mag:   .byte 0
ship_dy_sgn:   .byte 0
ship_dz_mag:   .byte 0
ship_dz_sgn:   .byte 0
total_dx_mag:  .byte 0
total_dx_sgn:  .byte 0
total_dy_mag:  .byte 0
total_dy_sgn:  .byte 0
total_dz_mag:  .byte 0
total_dz_sgn:  .byte 0


;---------------------------------------------------------------------------------------
; sum_motion_and_ship_deltas - combine motion_d* (player-induced) + ship_d*
; (ship's own forward velocity) into total_d* per axis. 8-bit signed-magnitude
; add per axis. Each magnitude is small (< 50 in normal play) so the sum
; safely fits in 8-bit signed-magnitude.
;---------------------------------------------------------------------------------------
sum_motion_and_ship_deltas:
        lda motion_dx_mag
        sta sa_a_mag
        lda motion_dx_sgn
        sta sa_a_sgn
        lda ship_dx_mag
        sta sa_b_mag
        lda ship_dx_sgn
        sta sa_b_sgn
        jsr signed_add
        sta total_dx_mag
        stx total_dx_sgn

        lda motion_dy_mag
        sta sa_a_mag
        lda motion_dy_sgn
        sta sa_a_sgn
        lda ship_dy_mag
        sta sa_b_mag
        lda ship_dy_sgn
        sta sa_b_sgn
        jsr signed_add
        sta total_dy_mag
        stx total_dy_sgn

        lda motion_dz_mag
        sta sa_a_mag
        lda motion_dz_sgn
        sta sa_a_sgn
        lda ship_dz_mag
        sta sa_b_mag
        lda ship_dz_sgn
        sta sa_b_sgn
        jsr signed_add
        sta total_dz_mag
        stx total_dz_sgn
        rts


;---------------------------------------------------------------------------------------
; apply_speed_to_cobra / apply_speed_to_cobra_b - advance each target's full
; world-relative position using the combined player-motion + ship-velocity
; delta. If a target crosses the near z-plane, respawn it far ahead.
;---------------------------------------------------------------------------------------
apply_speed_to_cobra:
        lda player_speed
        ora cb_a_speed
        beq _astc_done                  ; nothing moving in either frame

        lda #<cb_a_nosev
        sta cur_orient_ptr
        lda #>cb_a_nosev
        sta cur_orient_ptr+1
        lda cb_a_speed
        jsr compute_ship_velocity
        jsr sum_motion_and_ship_deltas

        lda cb_a_wx_lo
        sta ca_base_lo
        lda cb_a_wx_hi
        sta ca_base_hi
        lda cb_a_wx_sgn
        sta ca_base_sgn
        lda total_dx_mag
        sta ca_delta_mag
        lda total_dx_sgn
        sta ca_delta_sgn
        jsr camera_axis_add
        lda ca_out_lo
        sta cb_a_wx_lo
        lda ca_out_hi
        sta cb_a_wx_hi
        lda ca_out_sgn
        sta cb_a_wx_sgn

        lda cb_a_wy_lo
        sta ca_base_lo
        lda cb_a_wy_hi
        sta ca_base_hi
        lda cb_a_wy_sgn
        sta ca_base_sgn
        lda total_dy_mag
        sta ca_delta_mag
        lda total_dy_sgn
        sta ca_delta_sgn
        jsr camera_axis_add
        lda ca_out_lo
        sta cb_a_wy_lo
        lda ca_out_hi
        sta cb_a_wy_hi
        lda ca_out_sgn
        sta cb_a_wy_sgn

        lda cb_zdist
        sta ca_base_lo
        lda cb_zdist+1
        sta ca_base_hi
        lda #0
        sta ca_base_sgn
        lda total_dz_mag
        sta ca_delta_mag
        lda total_dz_sgn
        sta ca_delta_sgn
        jsr camera_axis_add
        jsr motion_z_valid_or_clamp
        bcc _astc_respawn
        lda ca_out_lo
        sta cb_zdist
        lda ca_out_hi
        sta cb_zdist+1
_astc_done:
        rts
_astc_respawn:
        jmp respawn_cobra_a

apply_speed_to_cobra_b:
        lda player_speed
        ora cb_b_speed
        beq _astb_done

        lda #<cb_b_nosev
        sta cur_orient_ptr
        lda #>cb_b_nosev
        sta cur_orient_ptr+1
        lda cb_b_speed
        jsr compute_ship_velocity
        jsr sum_motion_and_ship_deltas

        lda cb_b_wx_lo
        sta ca_base_lo
        lda cb_b_wx_hi
        sta ca_base_hi
        lda cb_b_wx_sgn
        sta ca_base_sgn
        lda total_dx_mag
        sta ca_delta_mag
        lda total_dx_sgn
        sta ca_delta_sgn
        jsr camera_axis_add
        lda ca_out_lo
        sta cb_b_wx_lo
        lda ca_out_hi
        sta cb_b_wx_hi
        lda ca_out_sgn
        sta cb_b_wx_sgn

        lda cb_b_wy_lo
        sta ca_base_lo
        lda cb_b_wy_hi
        sta ca_base_hi
        lda cb_b_wy_sgn
        sta ca_base_sgn
        lda total_dy_mag
        sta ca_delta_mag
        lda total_dy_sgn
        sta ca_delta_sgn
        jsr camera_axis_add
        lda ca_out_lo
        sta cb_b_wy_lo
        lda ca_out_hi
        sta cb_b_wy_hi
        lda ca_out_sgn
        sta cb_b_wy_sgn

        lda cb_b_zdist
        sta ca_base_lo
        lda cb_b_zdist+1
        sta ca_base_hi
        lda #0
        sta ca_base_sgn
        lda total_dz_mag
        sta ca_delta_mag
        lda total_dz_sgn
        sta ca_delta_sgn
        jsr camera_axis_add
        jsr motion_z_valid_or_clamp
        bcc _astb_respawn
        lda ca_out_lo
        sta cb_b_zdist
        lda ca_out_hi
        sta cb_b_zdist+1
_astb_done:
        rts
_astb_respawn:
        jmp respawn_cobra_b


;---------------------------------------------------------------------------------------
; mveit_advance - Elite-style per-frame physics for every ship. Replaces the
; "build a world-frame motion delta and add it to each ship" model with
; in-place camera-relative mutation:
;
;   1. position += own_nosev * own_speed     (ship's own forward velocity)
;   2. position rotated by player roll alpha (xy plane, small angle)
;   3. position rotated by player pitch beta (yz plane)
;   4. position.z -= player_speed             (universe streams toward us)
;   5. orientation vectors rotated by alpha and beta
;
; alpha = cb_roll_rate (8-bit two's complement -> sign-mag).
; beta  = cb_pitch_rate_hi (high byte of the 16-bit pitch rate accumulator).
;
; After this routine, ship positions and orientation vectors live in the
; player's current camera frame, so render-time camera transforms become
; identity passes.
;---------------------------------------------------------------------------------------
mveit_advance:
        ; Convert player roll rate to sign-magnitude
        lda cb_roll_rate
        bpl _mva_alpha_pos
        sec
        lda #0
        sbc cb_roll_rate
        sta mveit_alpha_mag
        lda #$80
        sta mveit_alpha_sgn
        bra _mva_alpha_done
_mva_alpha_pos:
        sta mveit_alpha_mag
        lda #0
        sta mveit_alpha_sgn
_mva_alpha_done:

        ; Convert player pitch rate (high byte) to sign-magnitude
        lda cb_pitch_rate_hi
        bpl _mva_beta_pos
        sec
        lda #0
        sbc cb_pitch_rate_hi
        sta mveit_beta_mag
        lda #$80
        sta mveit_beta_sgn
        bra _mva_beta_done
_mva_beta_pos:
        sta mveit_beta_mag
        lda #0
        sta mveit_beta_sgn
_mva_beta_done:

        ; B always advances (no death-flash freeze for the wingman)
        jsr mveit_advance_b

        ; A advances unless its death flash is active
        lda cb_death_flash
        bne _mva_done
        jsr mveit_advance_a
_mva_done:
        rts


;---------------------------------------------------------------------------------------
; mveit_rotate_orient_block - rotates a 12-byte ship orientation block (3
; vectors: nosev, roofv, sidev) by the current frame's alpha (xy) and beta
; (yz). Caller sets orient_vec_ptr to the START of the block; the routine
; advances through all three vectors.
;---------------------------------------------------------------------------------------
mveit_rotate_orient_block:
        ; nosev (offset 0)
        jsr _mvob_rotate_one_vector

        ; roofv (offset 4)
        clc
        lda orient_vec_ptr
        adc #4
        sta orient_vec_ptr
        bcc _mvob_skip_a
        inc orient_vec_ptr+1
_mvob_skip_a:
        jsr _mvob_rotate_one_vector

        ; sidev (offset 8 from base = +4 from roofv)
        clc
        lda orient_vec_ptr
        adc #4
        sta orient_vec_ptr
        bcc _mvob_skip_b
        inc orient_vec_ptr+1
_mvob_skip_b:
        jsr _mvob_rotate_one_vector
        rts

_mvob_rotate_one_vector:
        ; xy by alpha
        lda mveit_alpha_mag
        sta rot_theta_mag
        lda mveit_alpha_sgn
        sta rot_theta_sgn
        jsr rotate_orient_xy_inplace
        ; yz by beta
        lda mveit_beta_mag
        sta rot_theta_mag
        lda mveit_beta_sgn
        sta rot_theta_sgn
        jsr rotate_orient_yz_inplace
        rts


;---------------------------------------------------------------------------------------
; mveit_advance_a - per-ship MVEIT physics for cobra A. cb_zdist + cb_a_z_sgn
; together form the ship's z component (stored split because cb_zdist used to
; be ZP-only and unsigned; the sign byte was added for the MVEIT pitch
; rotation to track behind-camera state). z_temp_* is a contiguous scratch
; copy used while feeding the rotation primitive.
;---------------------------------------------------------------------------------------
mveit_advance_a:
        ; --- Step 1: position += nosev * own_speed -----------------------------
        lda #<cb_a_nosev
        sta cur_orient_ptr
        lda #>cb_a_nosev
        sta cur_orient_ptr+1
        lda cb_a_speed
        jsr compute_ship_velocity      ; ship_d* = nosev * speed

        lda cb_a_wx_lo
        sta ca_base_lo
        lda cb_a_wx_hi
        sta ca_base_hi
        lda cb_a_wx_sgn
        sta ca_base_sgn
        lda ship_dx_mag
        sta ca_delta_mag
        lda ship_dx_sgn
        sta ca_delta_sgn
        jsr camera_axis_add
        lda ca_out_lo
        sta cb_a_wx_lo
        lda ca_out_hi
        sta cb_a_wx_hi
        lda ca_out_sgn
        sta cb_a_wx_sgn

        lda cb_a_wy_lo
        sta ca_base_lo
        lda cb_a_wy_hi
        sta ca_base_hi
        lda cb_a_wy_sgn
        sta ca_base_sgn
        lda ship_dy_mag
        sta ca_delta_mag
        lda ship_dy_sgn
        sta ca_delta_sgn
        jsr camera_axis_add
        lda ca_out_lo
        sta cb_a_wy_lo
        lda ca_out_hi
        sta cb_a_wy_hi
        lda ca_out_sgn
        sta cb_a_wy_sgn

        lda cb_zdist
        sta ca_base_lo
        lda cb_zdist+1
        sta ca_base_hi
        lda cb_a_z_sgn
        sta ca_base_sgn
        lda ship_dz_mag
        sta ca_delta_mag
        lda ship_dz_sgn
        sta ca_delta_sgn
        jsr camera_axis_add
        lda ca_out_lo
        sta cb_zdist
        lda ca_out_hi
        sta cb_zdist+1
        lda ca_out_sgn
        sta cb_a_z_sgn

        ; --- Step 2a: rotate position by alpha (xy plane) ----------------------
        lda mveit_alpha_mag
        sta rot_theta_mag
        lda mveit_alpha_sgn
        sta rot_theta_sgn
        lda #<cb_a_wx_lo
        sta pos_a_ptr
        lda #>cb_a_wx_lo
        sta pos_a_ptr+1
        lda #<cb_a_wy_lo
        sta pos_b_ptr
        lda #>cb_a_wy_lo
        sta pos_b_ptr+1
        jsr rotate_pos_pair_inplace

        ; --- Step 2b: rotate position by beta (yz plane), via z_temp ----------
        lda cb_zdist
        sta z_temp_lo
        lda cb_zdist+1
        sta z_temp_hi
        lda cb_a_z_sgn
        sta z_temp_sgn

        lda mveit_beta_mag
        sta rot_theta_mag
        lda mveit_beta_sgn
        sta rot_theta_sgn
        lda #<cb_a_wy_lo
        sta pos_a_ptr
        lda #>cb_a_wy_lo
        sta pos_a_ptr+1
        lda #<z_temp_lo
        sta pos_b_ptr
        lda #>z_temp_lo
        sta pos_b_ptr+1
        jsr rotate_pos_pair_inplace

        lda z_temp_lo
        sta cb_zdist
        lda z_temp_hi
        sta cb_zdist+1
        lda z_temp_sgn
        sta cb_a_z_sgn

        ; --- Step 3: z -= player_speed (with respawn / clamp checks) -----------
        lda cb_a_z_sgn
        bmi _mva_a_respawn              ; ship behind camera -> respawn

        sec
        lda cb_zdist
        sbc player_speed
        sta cb_zdist
        lda cb_zdist+1
        sbc #0
        sta cb_zdist+1
        bcc _mva_a_respawn              ; underflow -> ship past us

        lda cb_zdist+1
        cmp #>COBRA_Z_MIN
        bcc _mva_a_respawn
        bne _mva_a_z_check_max
        lda cb_zdist
        cmp #<COBRA_Z_MIN
        bcc _mva_a_respawn
_mva_a_z_check_max:
        lda cb_zdist+1
        cmp #>COBRA_Z_MAX
        bcc _mva_a_orient
        bne _mva_a_clamp_max
        lda cb_zdist
        cmp #<COBRA_Z_MAX
        bcc _mva_a_orient
_mva_a_clamp_max:
        lda #<COBRA_Z_MAX
        sta cb_zdist
        lda #>COBRA_Z_MAX
        sta cb_zdist+1
        bra _mva_a_orient

_mva_a_respawn:
        jsr respawn_cobra_a
        ; Don't bother rotating orientation -- respawn reset us to identity-ish
        rts

_mva_a_orient:
        ; --- Step 4: rotate orientation vectors by alpha and beta -------------
        lda #<cb_a_nosev
        sta orient_vec_ptr
        lda #>cb_a_nosev
        sta orient_vec_ptr+1
        jmp mveit_rotate_orient_block   ; tail call


;---------------------------------------------------------------------------------------
; mveit_advance_b - same shape as mveit_advance_a, but on cobra B's storage.
;---------------------------------------------------------------------------------------
mveit_advance_b:
        ; --- Step 1: position += nosev * own_speed -----------------------------
        lda #<cb_b_nosev
        sta cur_orient_ptr
        lda #>cb_b_nosev
        sta cur_orient_ptr+1
        lda cb_b_speed
        jsr compute_ship_velocity

        lda cb_b_wx_lo
        sta ca_base_lo
        lda cb_b_wx_hi
        sta ca_base_hi
        lda cb_b_wx_sgn
        sta ca_base_sgn
        lda ship_dx_mag
        sta ca_delta_mag
        lda ship_dx_sgn
        sta ca_delta_sgn
        jsr camera_axis_add
        lda ca_out_lo
        sta cb_b_wx_lo
        lda ca_out_hi
        sta cb_b_wx_hi
        lda ca_out_sgn
        sta cb_b_wx_sgn

        lda cb_b_wy_lo
        sta ca_base_lo
        lda cb_b_wy_hi
        sta ca_base_hi
        lda cb_b_wy_sgn
        sta ca_base_sgn
        lda ship_dy_mag
        sta ca_delta_mag
        lda ship_dy_sgn
        sta ca_delta_sgn
        jsr camera_axis_add
        lda ca_out_lo
        sta cb_b_wy_lo
        lda ca_out_hi
        sta cb_b_wy_hi
        lda ca_out_sgn
        sta cb_b_wy_sgn

        lda cb_b_zdist
        sta ca_base_lo
        lda cb_b_zdist+1
        sta ca_base_hi
        lda cb_b_z_sgn
        sta ca_base_sgn
        lda ship_dz_mag
        sta ca_delta_mag
        lda ship_dz_sgn
        sta ca_delta_sgn
        jsr camera_axis_add
        lda ca_out_lo
        sta cb_b_zdist
        lda ca_out_hi
        sta cb_b_zdist+1
        lda ca_out_sgn
        sta cb_b_z_sgn

        ; --- Step 2a: rotate position by alpha (xy plane) ----------------------
        lda mveit_alpha_mag
        sta rot_theta_mag
        lda mveit_alpha_sgn
        sta rot_theta_sgn
        lda #<cb_b_wx_lo
        sta pos_a_ptr
        lda #>cb_b_wx_lo
        sta pos_a_ptr+1
        lda #<cb_b_wy_lo
        sta pos_b_ptr
        lda #>cb_b_wy_lo
        sta pos_b_ptr+1
        jsr rotate_pos_pair_inplace

        ; --- Step 2b: rotate position by beta (yz plane) ----------------------
        lda cb_b_zdist
        sta z_temp_lo
        lda cb_b_zdist+1
        sta z_temp_hi
        lda cb_b_z_sgn
        sta z_temp_sgn

        lda mveit_beta_mag
        sta rot_theta_mag
        lda mveit_beta_sgn
        sta rot_theta_sgn
        lda #<cb_b_wy_lo
        sta pos_a_ptr
        lda #>cb_b_wy_lo
        sta pos_a_ptr+1
        lda #<z_temp_lo
        sta pos_b_ptr
        lda #>z_temp_lo
        sta pos_b_ptr+1
        jsr rotate_pos_pair_inplace

        lda z_temp_lo
        sta cb_b_zdist
        lda z_temp_hi
        sta cb_b_zdist+1
        lda z_temp_sgn
        sta cb_b_z_sgn

        ; --- Step 3: z -= player_speed -----------------------------------------
        lda cb_b_z_sgn
        bmi _mvb_respawn

        sec
        lda cb_b_zdist
        sbc player_speed
        sta cb_b_zdist
        lda cb_b_zdist+1
        sbc #0
        sta cb_b_zdist+1
        bcc _mvb_respawn

        lda cb_b_zdist+1
        cmp #>COBRA_Z_MIN
        bcc _mvb_respawn
        bne _mvb_z_check_max
        lda cb_b_zdist
        cmp #<COBRA_Z_MIN
        bcc _mvb_respawn
_mvb_z_check_max:
        lda cb_b_zdist+1
        cmp #>COBRA_Z_MAX
        bcc _mvb_orient
        bne _mvb_clamp_max
        lda cb_b_zdist
        cmp #<COBRA_Z_MAX
        bcc _mvb_orient
_mvb_clamp_max:
        lda #<COBRA_Z_MAX
        sta cb_b_zdist
        lda #>COBRA_Z_MAX
        sta cb_b_zdist+1
        bra _mvb_orient

_mvb_respawn:
        jsr respawn_cobra_b
        rts

_mvb_orient:
        lda #<cb_b_nosev
        sta orient_vec_ptr
        lda #>cb_b_nosev
        sta orient_vec_ptr+1
        jmp mveit_rotate_orient_block   ; tail call


mveit_alpha_mag:  .byte 0
mveit_alpha_sgn:  .byte 0
mveit_beta_mag:   .byte 0
mveit_beta_sgn:   .byte 0
z_temp_lo:        .byte 0
z_temp_hi:        .byte 0
z_temp_sgn:       .byte 0


motion_z_valid_or_clamp:
        lda ca_out_sgn
        bmi _mz_bad
        lda ca_out_hi
        cmp #>COBRA_Z_MIN
        bcc _mz_bad
        bne _mz_check_max
        lda ca_out_lo
        cmp #<COBRA_Z_MIN
        bcc _mz_bad
_mz_check_max:
        lda ca_out_hi
        cmp #>COBRA_Z_MAX
        bcc _mz_ok
        bne _mz_clamp
        lda ca_out_lo
        cmp #<COBRA_Z_MAX
        bcc _mz_ok
_mz_clamp:
        lda #<COBRA_Z_MAX
        sta ca_out_lo
        lda #>COBRA_Z_MAX
        sta ca_out_hi
        lda #0
        sta ca_out_sgn
_mz_ok:
        sec
        rts
_mz_bad:
        clc
        rts

respawn_cobra_a:
        lda #0
        sta cb_a_wx_lo
        sta cb_a_wx_hi
        sta cb_a_wx_sgn
        sta cb_a_wy_lo
        sta cb_a_wy_hi
        sta cb_a_wy_sgn
        sta cb_a_z_sgn                  ; z is positive after respawn (in front)
        lda #<COBRA_Z_MAX
        sta cb_zdist
        lda #>COBRA_Z_MAX
        sta cb_zdist+1
        ; Reset orientation to identity (nose pointing at player)
        lda #<cb_a_nosev
        sta cur_orient_ptr
        lda #>cb_a_nosev
        sta cur_orient_ptr+1
        lda #0
        jsr set_orientation_from_yaw
        rts

respawn_cobra_b:
        lda #COBRA_B_WX_LO
        sta cb_b_wx_lo
        lda #COBRA_B_WX_HI
        sta cb_b_wx_hi
        lda #COBRA_B_WX_SGN
        sta cb_b_wx_sgn
        lda #0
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
        lda #32
        jsr set_orientation_from_yaw
        rts

motion_dx_mag: .byte 0
motion_dx_sgn: .byte 0
motion_dy_mag: .byte 0
motion_dy_sgn: .byte 0
motion_dz_mag: .byte 0
motion_dz_sgn: .byte 0


;---------------------------------------------------------------------------------------
; redraw_sp_bar - keep the dashboard's SP gauge in sync with player_speed.
; The dashboard pixels survive the partial clear, so we have to actively erase
; the bar before drawing the new width. Two filled rects: black at max width,
; then green at the current width.
;---------------------------------------------------------------------------------------
redraw_sp_bar:
        lda bitmap_draw_bank
        pha
        lda #`CHAR_DATA
        sta bitmap_draw_bank

        ; Erase: black filled rect at max width
        lda #<DASH_RBAR_X
        sta rect_x
        lda #>DASH_RBAR_X
        sta rect_x+1
        lda #DASH_BAR_Y0
        sta rect_y
        lda #SPEED_MAX
        sta rect_w
        lda #$00
        sta rect_w+1
        lda #DASH_BAR_H
        sta rect_h
        lda #$00                        ; black
        sta rect_col
        lda #$00
        sta rect_grad
        sec                             ; filled
        jsr draw_rect

        ; Draw fill: green rect, width = player_speed
        lda player_speed
        sta rect_w
        lda #$00
        sta rect_w+1
        lda #DASH_BAR_COL
        sta rect_col
        sec
        jsr draw_rect
        pla
        sta bitmap_draw_bank
        rts


;---------------------------------------------------------------------------------------
; cockpit_double_buffer_setup - clone the one-time bitmap contents to page 1.
;
; The screen map stays permanently at SCREEN_RAM. Page flipping retargets only
; the first 17 rows' bitmap screen-code high bytes between CHAR_DATA ($1000)
; and CHAR_DATA_ALT ($1400), so PETSCII labels and dashboard rows never move.
;---------------------------------------------------------------------------------------
cockpit_double_buffer_setup:
        ; Copy the initial bitmap contents to page 1.
        lda #$00
        sta $D707
        .byte $80, $00
        .byte $81, $00
        .byte $00
        .byte $00                       ; copy
        .word 64000
        .word $0000                     ; source addr = CHAR_DATA low 16
        .byte `CHAR_DATA
        .word $0000                     ; dest addr = CHAR_DATA_ALT low 16
        .byte `CHAR_DATA_ALT
        .byte $00
        .word $0000
        rts


;---------------------------------------------------------------------------------------
; cockpit_select_back_buffer / cockpit_flip_buffers
; Draw into the page that is not currently visible, then flip the VIC screen
; pointer to the completed page during the next off-screen period.
;---------------------------------------------------------------------------------------
cockpit_select_back_buffer:
        lda cb_visible_page
        eor #1
        sta cb_draw_page
        beq _csbb_page0
        lda #`CHAR_DATA_ALT
        sta bitmap_draw_bank
        rts
_csbb_page0:
        lda #`CHAR_DATA
        sta bitmap_draw_bank
        rts

cockpit_flip_buffers:
        lda cb_draw_page
        sta cb_visible_page
        jsr cockpit_retarget_view
        rts

cockpit_retarget_view:
        lda #<(SCREEN_RAM + 1)
        sta PTR
        lda #>(SCREEN_RAM + 1)
        sta PTR+1
        lda #`SCREEN_RAM
        sta PTR+2
        lda #0
        sta PTR+3
        lda #<(17*40)
        sta cdb_count
        lda #>(17*40)
        sta cdb_count+1

_crv_loop:
        ldz #0
        lda [PTR],z
        cmp #>CHAR_CODE_BASE
        bcc _crv_next                  ; PETSCII/text cell, not a bitmap cell
        and #$03
        ldx cb_visible_page
        beq _crv_page0
        ora #>CHAR_CODE_BASE_ALT
        bra _crv_store
_crv_page0:
        ora #>CHAR_CODE_BASE
_crv_store:
        sta [PTR],z

_crv_next:
        clc
        lda PTR
        adc #2
        sta PTR
        lda PTR+1
        adc #0
        sta PTR+1
        lda PTR+2
        adc #0
        sta PTR+2

        lda cdb_count
        bne _crv_dec
        dec cdb_count+1
_crv_dec:
        dec cdb_count
        lda cdb_count
        ora cdb_count+1
        bne _crv_loop
        rts


ac_key:              .byte 0
cb_roll_rate:        .byte 0
; cb_pitch_rate is 16-bit signed (cb_pitch_rate = low byte, cb_pitch_rate_hi =
; high/sign-extension byte). Wider than 8-bit so the ramp can keep climbing
; past +-127 -- top cap is +-1024.
cb_pitch_rate:       .byte 0
cb_pitch_rate_hi:    .byte 0
ac_kbd_row1:         .byte 0
ac_kbd_row7:         .byte 0
ac_speed_tick:       .byte 0
; Low byte of the 16-bit pitch accumulator. cb_pangle (zero page) is the high
; byte. Each frame the 16-bit cb_pitch_rate is added to (cb_pangle, cb_pangle_lo)
; so cb_pangle (used by trig) ticks smoothly only when this byte overflows.
cb_pangle_lo:        .byte 0
cb_visible_page:     .byte 0
cb_draw_page:        .byte 1
cdb_count:           .word 0
cb_fire_cd:          .byte 0
cb_fire_flash:       .byte 0
cb_death_flash:      .byte 0
cb_hp:               .byte COBRA_HP_MAX
cb_color:            .byte COBRA_COLOR
; Cobra A world-relative position. Z stays in the original cb_zdist zero-page
; slot because projection code already treats that as the primary target depth.
cb_a_wx_lo:          .byte 0
cb_a_wx_hi:          .byte 0
cb_a_wx_sgn:         .byte 0
cb_a_wy_lo:          .byte 0
cb_a_wy_hi:          .byte 0
cb_a_wy_sgn:         .byte 0
; Z sign byte for cobra A. cb_zdist (ZP) holds the 16-bit magnitude; this byte
; tracks the sign so MVEIT pitch rotation can move ships to negative-z (which
; we then catch in mveit_advance_a as "ship behind camera -> respawn").
cb_a_z_sgn:          .byte 0
; Camera-space target centre after applying player pitch to a world-relative
; target position (tgt_w*). target_c[xy]_world also drive the line-of-fire hit
; test on whichever target was rendered last this frame.
target_cx_world_lo:  .byte 0
target_cx_world_hi:  .byte 0
target_cx_world_sgn: .byte 0
target_cy_world_lo:  .byte 0
target_cy_world_hi:  .byte 0
target_cy_world_sgn: .byte 0
target_cz_world_lo:  .byte 0
target_cz_world_hi:  .byte 0
target_cz_world_sgn: .byte 0
; World-space target position scratch -- caller fills these before invoking
; compute_target_camera_position to drive the camera-frame transform.
tgt_wx_lo:           .byte 0
tgt_wx_hi:           .byte 0
tgt_wx_sgn:          .byte 0
tgt_wy_lo:           .byte 0
tgt_wy_hi:           .byte 0
tgt_wy_sgn:          .byte 0
tgt_wz_lo:           .byte 0
tgt_wz_hi:           .byte 0
; Cobra B world-relative position.
cb_b_wx_lo:          .byte 0
cb_b_wx_hi:          .byte 0
cb_b_wx_sgn:         .byte 0
cb_b_wy_lo:          .byte 0
cb_b_wy_hi:          .byte 0
cb_b_wy_sgn:         .byte 0
cb_b_zdist:          .word 0
cb_b_z_sgn:          .byte 0

; Per-ship world-frame orientation matrix (Elite-style 3 orthonormal vectors).
; Each ship carries:
;   nosev = ship-local +Z (nose) direction in world frame
;   roofv = ship-local +Y (top)  direction in world frame
;   sidev = ship-local +X (right) direction in world frame
; Stored in packed sign-byte format (matches blueprint vertex layout): four
; bytes per vector -- xmag, ymag, zmag, sign_byte where bit7=sgn_x,
; bit6=sgn_y, bit5=sgn_z. Set via set_orientation_from_yaw or by hand.
;
; cur_orient_ptr (zero page, declared at top of file) addresses the active
; ship's 12-byte block (nosev first, then roofv at +4, then sidev at +8).
; compute_effective_orientation reads through this pointer and bakes camera
; rotation into the eff_* scratch below.

cb_a_nosev:          .fill 4, 0
cb_a_roofv:          .fill 4, 0
cb_a_sidev:          .fill 4, 0

cb_b_nosev:          .fill 4, 0
cb_b_roofv:          .fill 4, 0
cb_b_sidev:          .fill 4, 0

; Per-ship forward speed (8-bit unsigned). Each frame, ship.position +=
; ship.nosev * ship.speed (in world frame), giving each cobra independent
; motion along its own facing. See compute_ship_velocity.
cb_a_speed:          .byte 0
cb_b_speed:          .byte 0

; (Old cb_*_yaw_angle/rate state was removed -- per-ship rotation rates now
; live as direct mutations of nosev/roofv/sidev in MVEIT, matching Elite.)

; Per-ship camera-space position high bytes + signs, snapshotted right after
; each compute_target_camera_position call in _ac_render. The radar reads
; these so dots rotate with the player's view, matching Elite's SCAN which
; consumes camera-frame INWK rather than world-frame coordinates.
cb_a_cam_x_hi:       .byte 0
cb_a_cam_x_sgn:      .byte 0
cb_a_cam_y_hi:       .byte 0
cb_a_cam_y_sgn:      .byte 0
cb_a_cam_z_hi:       .byte 0
cb_a_cam_z_sgn:      .byte 0
cb_b_cam_x_hi:       .byte 0
cb_b_cam_x_sgn:      .byte 0
cb_b_cam_y_hi:       .byte 0
cb_b_cam_y_sgn:      .byte 0
cb_b_cam_z_hi:       .byte 0
cb_b_cam_z_sgn:      .byte 0

; Effective orientation = R_camera * ship_orientation. Computed once per ship
; per frame (compute_effective_orientation) and read 9 times per vertex inside
; rotate_loaded_vector_combined. Unpacked sign-magnitude per component so the
; per-vertex matrix multiply doesn't need bit-shuffling on every read.
eff_nosev_xmag:      .byte 0
eff_nosev_xsgn:      .byte 0
eff_nosev_ymag:      .byte 0
eff_nosev_ysgn:      .byte 0
eff_nosev_zmag:      .byte 0
eff_nosev_zsgn:      .byte 0
eff_roofv_xmag:      .byte 0
eff_roofv_xsgn:      .byte 0
eff_roofv_ymag:      .byte 0
eff_roofv_ysgn:      .byte 0
eff_roofv_zmag:      .byte 0
eff_roofv_zsgn:      .byte 0
eff_sidev_xmag:      .byte 0
eff_sidev_xsgn:      .byte 0
eff_sidev_ymag:      .byte 0
eff_sidev_ysgn:      .byte 0
eff_sidev_zmag:      .byte 0
eff_sidev_zsgn:      .byte 0
; Render-gate flag. compute_target_camera_position sets this when the target
; centre is behind the camera or too close to the near plane for unclipped line
; rendering. draw_cobra_at bails out at the top when this is non-zero.
cobra_off_screen:    .byte 0


;---------------------------------------------------------------------------------------
; compute_zdist - cb_zdist = Z_MID + signed_amplitude(zangle), where the amplitude
; is Z_AMP * sin(zangle) / 256. Uses signed_sin to get sin's sign+magnitude, then
; FMLTU to scale magnitude by Z_AMP, then adds/subtracts from Z_MID with 16-bit
; arithmetic so the ship swings cleanly between Z_MID-Z_AMP and Z_MID+Z_AMP.
;---------------------------------------------------------------------------------------
compute_zdist:
        lda cb_zangle
        jsr signed_sin                  ; A = mag, X = sign byte
        sta _cz_mag
        stx _cz_sgn

        lda #COBRA_Z_AMP
        sta em_Q
        lda _cz_mag
        jsr elite_fmltu                 ; A = mag * Z_AMP / 256
        sta _cz_mag

        bit _cz_sgn
        bmi _cz_neg
        clc
        lda #<COBRA_Z_MID
        adc _cz_mag
        sta cb_zdist
        lda #>COBRA_Z_MID
        adc #0
        sta cb_zdist+1
        rts
_cz_neg:
        sec
        lda #<COBRA_Z_MID
        sbc _cz_mag
        sta cb_zdist
        lda #>COBRA_Z_MID
        sbc #0
        sta cb_zdist+1
        rts

_cz_mag: .byte 0
_cz_sgn: .byte 0


;---------------------------------------------------------------------------------------
; clear_bitmap_viewport - DMA-fill only the upper 17 char rows of the bitmap
; ($40000..$40000+43519). Char rows 17..24 hold the dashboard, which we leave
; untouched so its pixels persist across frames and don't flicker.
;
; Modeled on m65-fcm clear_bitmap; the only delta is the byte count (43520 vs
; 64000) and the operation is 40-col only.
;---------------------------------------------------------------------------------------
clear_bitmap_viewport:
        sta _cbv_val
        lda bitmap_draw_bank
        sta _cbv_dest_bank
        lda #$00
        sta $D707
        .byte $80, $00                  ; source MB = $00
        .byte $81, $00                  ; dest MB = $00
        .byte $00                       ; end of options
        .byte $03                       ; fill
        .word 17*40*64                  ; 43520 bytes = 17 char rows
_cbv_val:
        .byte $00, $00                  ; fill value (self-modified above)
        .byte $00                       ; src bank
        .word $0000                     ; src addr
_cbv_dest_bank:
        .byte $04                       ; dest bank ($40000 or hidden page)
        .byte $00                       ; cmd high
        .word $0000                     ; modulo
        rts


;=======================================================================================
; Dashboard / cockpit HUD
;
; Layout (320x200, 40-col bitmap):
;   y =   0..  16   title text region (rendered once via DRAWSTR in main)
;   y =  18..138    viewport (the rotating Cobra lives here, CY=82)
;   y = 140..198    instrument panel
;       x = 0..78   left gauges:  FS, AS, FU, CT, LT, AL
;       x = 80..238 scanner area
;       x = 240..319 right gauges: SP, RL, DC, E1, E2, E3
;
; Labels live in screen RAM (set up once by dashboard_setup_labels) so they survive
; clear_bitmap. Bars / scanner / frame lines are pixel data and get repainted every
; frame inside animate_cobra after the ship is drawn.
;=======================================================================================

; Macros for the frame lines. Each line is one draw_line call with the four
; line_x0/y0/x1/y1 + line_col stores spelled out.
DD_HLINE .macro x0, x1, y, color
        lda #<\x0
        sta line_x0
        lda #>\x0
        sta line_x0+1
        lda #\y
        sta line_y0
        lda #<\x1
        sta line_x1
        lda #>\x1
        sta line_x1+1
        lda #\y
        sta line_y1
        lda #\color
        sta line_col
        jsr draw_line
.endm

DD_VLINE .macro x, y0, y1, color
        lda #<\x
        sta line_x0
        lda #>\x
        sta line_x0+1
        lda #\y0
        sta line_y0
        lda #<\x
        sta line_x1
        lda #>\x
        sta line_x1+1
        lda #\y1
        sta line_y1
        lda #\color
        sta line_col
        jsr draw_line
.endm


DASH_TOP        = 140
DASH_BOTTOM     = 198
DASH_LDIV       = 80                    ; x of left/centre divider
DASH_RDIV       = 240                   ; x of centre/right divider
DASH_FRAME_COL  = $0e                   ; light blue
DASH_BAR_COL    = $0d                   ; light green
DASH_SCAN_COL   = $0e
COCKPIT_BORDER_COL = $07                ; yellow, matching the C64 cockpit rim

; Bars: 6 per panel, 8px spacing starting at y=146. Each bar 4px tall.
DASH_BAR_Y0     = 146
DASH_BAR_DY     = 8
DASH_BAR_H      = 4
; Bars start AFTER the 2-char column-31/32 (right) and column-1/2 (left)
; labels. Pixels under font-glyph chars don't display the bitmap, so a bar
; that overlaps the label cols looks invisible until it grows past them.
DASH_LBAR_X     = 24                    ; col 3 -- past the 2-char left label
DASH_RBAR_X     = 264                   ; col 33 -- past the 2-char right label


;---------------------------------------------------------------------------------------
; dashboard_setup_labels - call once, before animate_cobra. Walks dash_label_table
; (4 bytes per entry: ptr_lo, ptr_hi, row, col) and renders each via
; draw_petscii_string. Labels go into screen RAM so they outlive clear_bitmap.
;---------------------------------------------------------------------------------------
dashboard_setup_labels:
        ldx #0
_dsl_loop:
        lda dash_label_table,x
        sta str_ptr
        lda dash_label_table+1,x
        sta str_ptr+1
        lda dash_label_table+2,x
        sta str_row
        lda dash_label_table+3,x
        sta str_col
        lda #DASH_FRAME_COL
        sta str_color
        stx _dsl_idx
        jsr draw_petscii_string
        ldx _dsl_idx
        txa
        clc
        adc #4
        tax
        cpx #4*12                       ; 12 labels x 4 bytes
        bne _dsl_loop
        rts

_dsl_idx: .byte 0


;---------------------------------------------------------------------------------------
; draw_dashboard - paint the entire instrument panel onto bitmap. Called every frame
; from animate_cobra, after draw_cobra_at, so bars overdraw any ship pixels that
; bled into the panel area.
;---------------------------------------------------------------------------------------
draw_dashboard:
        jsr draw_cockpit_border
        jsr _dd_frame
        jsr _dd_bars_left
        jsr _dd_bars_right
        jsr draw_scanner_background
        rts


_dd_frame:
        ; --- top separator y = DASH_TOP ---
        DD_HLINE 0, 319, DASH_TOP, DASH_FRAME_COL
        ; --- bottom edge y = DASH_BOTTOM ---
        DD_HLINE 0, 319, DASH_BOTTOM, DASH_FRAME_COL
        ; --- left/centre divider ---
        DD_VLINE DASH_LDIV, DASH_TOP, DASH_BOTTOM, DASH_FRAME_COL
        ; --- centre/right divider ---
        DD_VLINE DASH_RDIV, DASH_TOP, DASH_BOTTOM, DASH_FRAME_COL
        rts


_dd_bars_left:
        ldx #0
_ddl_loop:
        stx dd_idx
        ; rect_y = DASH_BAR_Y0 + idx*DASH_BAR_DY
        txa
        asl
        asl
        asl                             ; *8 = DASH_BAR_DY
        clc
        adc #DASH_BAR_Y0
        sta rect_y

        lda #DASH_LBAR_X
        sta rect_x
        lda #0
        sta rect_x+1

        lda dash_left_levels,x
        sta rect_w
        lda #0
        sta rect_w+1

        lda #DASH_BAR_H
        sta rect_h
        lda #DASH_BAR_COL
        sta rect_col
        lda #0
        sta rect_grad
        sec                             ; filled rect
        jsr draw_rect

        ldx dd_idx
        inx
        cpx #6
        bne _ddl_loop
        rts


_dd_bars_right:
        ldx #0
_ddr_loop:
        stx dd_idx
        txa
        asl
        asl
        asl
        clc
        adc #DASH_BAR_Y0
        sta rect_y

        lda #<DASH_RBAR_X
        sta rect_x
        lda #>DASH_RBAR_X
        sta rect_x+1

        lda dash_right_levels,x
        sta rect_w
        lda #0
        sta rect_w+1

        lda #DASH_BAR_H
        sta rect_h
        lda #DASH_BAR_COL
        sta rect_col
        lda #0
        sta rect_grad
        sec
        jsr draw_rect

        ldx dd_idx
        inx
        cpx #6
        bne _ddr_loop
        rts


draw_scanner_background:
        ; Elite-style radar: outer ellipse representing the equatorial plane
        ; from above + a smaller inner ellipse for closer range, plus a single
        ; vertical centre line marking the front-back axis. Dots and sticks
        ; sit inside the ellipse, with the stick base on the ellipse's "horizon".
        ;
        ; Outer ellipse: cx=160, cy=170, rx=66, ry=24 (fits inside scanner box
        ; at x=90..230, y=144..196 with a 4/2px margin).
        lda #<160
        sta elip_cx
        lda #>160
        sta elip_cx+1
        lda #170
        sta elip_cy
        lda #66
        sta elip_rx
        lda #24
        sta elip_ry
        lda #DASH_SCAN_COL
        sta elip_col
        lda #0
        sta elip_grad
        clc
        jsr draw_ellipse

        ; Inner ellipse: half-size, marks the close-range threshold.
        lda #<160
        sta elip_cx
        lda #>160
        sta elip_cx+1
        lda #170
        sta elip_cy
        lda #33
        sta elip_rx
        lda #12
        sta elip_ry
        lda #DASH_SCAN_COL
        sta elip_col
        lda #0
        sta elip_grad
        clc
        jsr draw_ellipse

        ; Vertical front-back axis line.
        DD_VLINE 160, 148, 192, DASH_SCAN_COL
        rts

dd_idx: .byte 0


;---------------------------------------------------------------------------------------
; Scanner / radar
;
; Each frame, plot every visible ship as a vertical "stick + dot" on the
; scanner. Mirrors Elite's SCAN routine, retargeted to our 140x52 scanner
; centred at (160, 170):
;
;   x_dot   = 160 + signed_x_hi              (signed_x_hi = world_x_hi with sign byte)
;   base_y  = 170 - z_hi/4                   (z is always positive in our setup)
;   stick_h = -signed_y_hi / 2               (above player -> stick goes up)
;   dot_y   = clamp(base_y + stick_h, SCAN_TOP, SCAN_BOTTOM)
;
; A ship is rejected from the scanner if any of |x_hi|, |y_hi|, |z_hi| >= 64
; (matches Elite's bit-6/7-set test). To keep the dashboard from accumulating
; stale dots, we remember each ship's last drawn position and erase it before
; drawing this frame's. After undraws, the crosshair is re-stroked because
; undrawing might have nicked it where last frame's stick crossed.
;
; The scanner draws on CHAR_DATA bank (the dashboard is shared between both
; double-buffer pages -- see cockpit_retarget_view, which only flips rows
; 0..16). bitmap_draw_bank is saved and restored by scanner_update.
;---------------------------------------------------------------------------------------

SCAN_X_CENTER   = 160
SCAN_Y_CENTER   = 170
SCAN_TOP        = 148
SCAN_BOTTOM     = 192
SCAN_FOE_COLOR  = $02                   ; red, matching the death-flash colour


;---------------------------------------------------------------------------------------
; scanner_update - update both cobras' radar dots+sticks once per frame.
; Called from _ac_render after redraw_sp_bar; reads cb_*_wx_*, cb_*_wy_*,
; and cb_zdist / cb_b_zdist for current world positions.
;---------------------------------------------------------------------------------------
scanner_update:
        lda bitmap_draw_bank
        pha
        lda #`CHAR_DATA
        sta bitmap_draw_bank

        ; Disable per-pixel viewport clipping; the scanner sits below it.
        lda #0
        sta plot_clip_enabled

        ; --- Erase last frame's positions (cobra A then B) ---
        lda cb_a_scan_visible
        beq _su_undraw_b
        lda cb_a_scan_x
        sta sc_dot_x
        lda cb_a_scan_dot_y
        sta sc_dot_y
        lda cb_a_scan_base_y
        sta sc_base_y
        lda #0                          ; black -- erase
        sta sc_color
        jsr scanner_draw_stick
_su_undraw_b:
        lda cb_b_scan_visible
        beq _su_redraw_crosshair
        lda cb_b_scan_x
        sta sc_dot_x
        lda cb_b_scan_dot_y
        sta sc_dot_y
        lda cb_b_scan_base_y
        sta sc_base_y
        lda #0
        sta sc_color
        jsr scanner_draw_stick

_su_redraw_crosshair:
        ; Repair the scanner outline + axis line where last frame's sticks may
        ; have nicked them. draw_scanner_background redraws both ellipses + the vertical
        ; line in roughly ~500 plot_pixel calls, which is cheap enough to do
        ; every frame and avoids any per-stick column-saving bookkeeping.
        jsr draw_scanner_background

        ; --- Cobra A ---
        ; Use the camera-frame snapshot from this frame's render so radar
        ; dots rotate with the player's view (matches Elite's SCAN consuming
        ; INWK after MVEIT applied camera rotation).
        lda cb_a_cam_x_hi
        sta sc_x_hi
        lda cb_a_cam_x_sgn
        sta sc_x_sgn
        lda cb_a_cam_y_hi
        sta sc_y_hi
        lda cb_a_cam_y_sgn
        sta sc_y_sgn
        lda cb_a_cam_z_hi
        sta sc_z_hi
        lda cb_a_cam_z_sgn
        bmi _su_a_save_invisible        ; behind camera -> off radar
        jsr scanner_compute_dot_pos
        lda sc_visible
        beq _su_a_save_invisible
        lda #SCAN_FOE_COLOR
        sta sc_color
        jsr scanner_draw_stick
        lda sc_dot_x
        sta cb_a_scan_x
        lda sc_dot_y
        sta cb_a_scan_dot_y
        lda sc_base_y
        sta cb_a_scan_base_y
        lda #1
        sta cb_a_scan_visible
        bra _su_b
_su_a_save_invisible:
        lda #0
        sta cb_a_scan_visible

_su_b:
        lda cb_b_cam_x_hi
        sta sc_x_hi
        lda cb_b_cam_x_sgn
        sta sc_x_sgn
        lda cb_b_cam_y_hi
        sta sc_y_hi
        lda cb_b_cam_y_sgn
        sta sc_y_sgn
        lda cb_b_cam_z_hi
        sta sc_z_hi
        lda cb_b_cam_z_sgn
        bmi _su_b_save_invisible
        jsr scanner_compute_dot_pos
        lda sc_visible
        beq _su_b_save_invisible
        lda #SCAN_FOE_COLOR
        sta sc_color
        jsr scanner_draw_stick
        lda sc_dot_x
        sta cb_b_scan_x
        lda sc_dot_y
        sta cb_b_scan_dot_y
        lda sc_base_y
        sta cb_b_scan_base_y
        lda #1
        sta cb_b_scan_visible
        bra _su_done
_su_b_save_invisible:
        lda #0
        sta cb_b_scan_visible

_su_done:
        pla
        sta bitmap_draw_bank
        rts


;---------------------------------------------------------------------------------------
; scanner_compute_dot_pos - given a ship's high-byte world position (sc_x_hi,
; sc_x_sgn, sc_y_hi, sc_y_sgn, sc_z_hi), produce screen coordinates for the
; radar dot and stick base. Sets sc_visible = 1 if the ship fits inside the
; scanner range, else 0. Z is treated as always positive (our position update
; respawns ships that cross to negative z, so off-screen-behind never happens).
;---------------------------------------------------------------------------------------
scanner_compute_dot_pos:
        ; Reject if any |hi| has bit 6 or 7 set (>= 64).
        lda sc_x_hi
        ora sc_y_hi
        ora sc_z_hi
        and #$C0
        beq _scdp_in_range
        lda #0
        sta sc_visible
        rts
_scdp_in_range:

        ; x_dot = SCAN_X_CENTER +/- |x_hi|
        bit sc_x_sgn
        bmi _scdp_x_neg
        clc
        lda #SCAN_X_CENTER
        adc sc_x_hi
        bra _scdp_x_set
_scdp_x_neg:
        sec
        lda #SCAN_X_CENTER
        sbc sc_x_hi
_scdp_x_set:
        sta sc_dot_x

        ; base_y = SCAN_Y_CENTER - z_hi/4 (z_hi is unsigned in [0,63])
        lda sc_z_hi
        lsr
        lsr
        sta cb_tmp
        sec
        lda #SCAN_Y_CENTER
        sbc cb_tmp
        sta sc_base_y

        ; stick_h_mag = |y_hi|/2; sign is FLIPPED from sc_y_sgn (so positive
        ; world y gives a negative stick that drives the dot upward on screen).
        lda sc_y_hi
        lsr
        sta cb_tmp                      ; |stick_h|

        bit sc_y_sgn
        bpl _scdp_dot_up                ; y_sgn positive -> dot goes UP
        ; y_sgn negative (ship below player) -> dot goes DOWN (base_y + |stick|)
        clc
        lda sc_base_y
        adc cb_tmp
        bra _scdp_dot_clamp
_scdp_dot_up:
        sec
        lda sc_base_y
        sbc cb_tmp

_scdp_dot_clamp:
        ; Clamp to [SCAN_TOP+1, SCAN_BOTTOM] so the 2x2 dot's upward extension
        ; (sc_dot_y - 1) stays at SCAN_TOP or below -- never bleeds onto the
        ; dashboard frame above the scanner.
        cmp #SCAN_TOP+1
        bcs _scdp_check_max
        lda #SCAN_TOP+1
_scdp_check_max:
        cmp #SCAN_BOTTOM+1
        bcc _scdp_dot_set
        lda #SCAN_BOTTOM
_scdp_dot_set:
        sta sc_dot_y
        lda #1
        sta sc_visible
        rts


;---------------------------------------------------------------------------------------
; scanner_draw_stick - draw a vertical line from sc_base_y to sc_dot_y at
; column sc_dot_x, plus a 2x2 "double-height" dot at the (sc_dot_x, sc_dot_y)
; endpoint, all in sc_color. The dot extends up-right from the endpoint so
; both extension pixels stay inside the scanner box.
; Pass sc_color = 0 to erase.
;---------------------------------------------------------------------------------------
scanner_draw_stick:
        ; --- vertical stick (line from base_y to dot_y) ---
        lda sc_dot_x
        sta line_x0
        sta line_x1
        lda #0
        sta line_x0+1
        sta line_x1+1
        lda sc_dot_y
        sta line_y0
        lda sc_base_y
        sta line_y1
        lda sc_color
        sta line_col
        jsr draw_line

        ; --- 2x2 dot extension (3 extra pixels around (sc_dot_x, sc_dot_y)) ---
        ; Pixel: (sc_dot_x + 1, sc_dot_y)
        lda sc_dot_x
        clc
        adc #1
        sta plot_x
        lda #0
        sta plot_x+1
        lda sc_dot_y
        sta plot_y
        lda sc_color
        sta plot_col
        jsr plot_pixel

        ; Pixel: (sc_dot_x, sc_dot_y - 1)
        lda sc_dot_x
        sta plot_x
        lda #0
        sta plot_x+1
        lda sc_dot_y
        sec
        sbc #1
        sta plot_y
        lda sc_color
        sta plot_col
        jsr plot_pixel

        ; Pixel: (sc_dot_x + 1, sc_dot_y - 1)
        lda sc_dot_x
        clc
        adc #1
        sta plot_x
        lda #0
        sta plot_x+1
        lda sc_dot_y
        sec
        sbc #1
        sta plot_y
        lda sc_color
        sta plot_col
        jmp plot_pixel


sc_x_hi:    .byte 0
sc_x_sgn:   .byte 0
sc_y_hi:    .byte 0
sc_y_sgn:   .byte 0
sc_z_hi:    .byte 0
sc_dot_x:   .byte 0
sc_dot_y:   .byte 0
sc_base_y:  .byte 0
sc_visible: .byte 0
sc_color:   .byte 0

cb_a_scan_x:        .byte 0
cb_a_scan_dot_y:    .byte 0
cb_a_scan_base_y:   .byte 0
cb_a_scan_visible:  .byte 0
cb_b_scan_x:        .byte 0
cb_b_scan_dot_y:    .byte 0
cb_b_scan_base_y:   .byte 0
cb_b_scan_visible:  .byte 0


;---------------------------------------------------------------------------------------
; draw_cockpit_border - draw the classic yellow rim on the current bitmap page.
; The upper view is double-buffered and cleared every frame, so animate_cobra calls
; this once per frame after the ship/stars have been rendered.
;---------------------------------------------------------------------------------------
draw_cockpit_border:
        DD_HLINE 0, 319, 0, COCKPIT_BORDER_COL
        DD_HLINE 0, 319, 199, COCKPIT_BORDER_COL
        DD_VLINE 0, 0, 199, COCKPIT_BORDER_COL
        DD_VLINE 319, 0, 199, COCKPIT_BORDER_COL
        rts


; Static gauge fill levels (px width 0..56). FS/AS healthy, FU mid, CT/LT cool,
; AL mid; SP cruising, RL/DC near zero, E1..E3 mostly full.
dash_left_levels:   .byte 50, 50, 36, 12,  8, 30      ; FS AS FU CT LT AL
dash_right_levels:  .byte 38, 28, 24, 50, 48, 44      ; SP RL DC E1 E2 E3


; Label strings (PETSCII, terminated 0). Two-char codes mirroring C64 Elite gauges.
fs_lbl: .text "FS", $00
as_lbl: .text "AS", $00
fu_lbl: .text "FU", $00
ct_lbl: .text "CT", $00
lt_lbl: .text "LT", $00
al_lbl: .text "AL", $00
sp_lbl: .text "SP", $00
rl_lbl: .text "RL", $00
dc_lbl: .text "DC", $00
e1_lbl: .text "E1", $00
e2_lbl: .text "E2", $00
e3_lbl: .text "E3", $00

dash_label_table:
        ; left column at col 1 (x=8)
        .word fs_lbl
        .byte 18, 1
        .word as_lbl
        .byte 19, 1
        .word fu_lbl
        .byte 20, 1
        .word ct_lbl
        .byte 21, 1
        .word lt_lbl
        .byte 22, 1
        .word al_lbl
        .byte 23, 1
        ; right column at col 31 (x=248)
        .word sp_lbl
        .byte 18, 31
        .word rl_lbl
        .byte 19, 31
        .word dc_lbl
        .byte 20, 31
        .word e1_lbl
        .byte 21, 31
        .word e2_lbl
        .byte 22, 31
        .word e3_lbl
        .byte 23, 31


;---------------------------------------------------------------------------------------
; draw_cobra - static front-on view (yaw=0). Kept as a thin wrapper so existing
; call sites and any future "show me the Cobra still" demos still work.
;---------------------------------------------------------------------------------------
draw_cobra:
        lda #0
        sta cb_angle
        sta cb_pangle
        sta cb_pangle_lo
        ; Static-view distance: park the ship at the mid value.
        lda #<COBRA_Z_MID
        sta cb_zdist
        lda #>COBRA_Z_MID
        sta cb_zdist+1
        jsr compute_view_trig
        ; Identity-yaw orientation (nose pointing at the player).
        lda #<cb_a_nosev
        sta cur_orient_ptr
        lda #>cb_a_nosev
        sta cur_orient_ptr+1
        lda #0
        jsr set_orientation_from_yaw
        lda #0
        sta tgt_wx_lo
        sta tgt_wx_hi
        sta tgt_wx_sgn
        sta tgt_wy_lo
        sta tgt_wy_hi
        sta tgt_wy_sgn
        lda cb_zdist
        sta tgt_wz_lo
        lda cb_zdist+1
        sta tgt_wz_hi
        jsr compute_target_camera_position
        lda #COBRA_COLOR
        sta cb_color
        jmp draw_cobra_at


cobra_tmp:  .byte 0

vertex_screen_x_lo:  .fill 28, 0
vertex_screen_x_hi:  .fill 28, 0
vertex_screen_y:     .fill 28, 0
vertex_screen_valid: .fill 28, 0
face_visible:        .fill 13, 0


;---------------------------------------------------------------------------------------
; Cobra Mk III blueprint (392 bytes from SHIPS.bin offset 2243).
;   bytes   0..19   header
;   bytes  20..187  28 vertices x 6 bytes = 168 bytes
;   bytes 188..339  38 edges    x 4 bytes = 152 bytes
;   bytes 340..391  13 faces    x 4 bytes =  52 bytes
;---------------------------------------------------------------------------------------
cobra_blueprint:
        .binary "../target/SHIPS.bin", 2243, 392

cobra_vertices = cobra_blueprint + 20
cobra_edges    = cobra_blueprint + 188
cobra_faces    = cobra_blueprint + 340
