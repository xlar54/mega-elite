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

; ZP slots $B0..$CC freed by the MVEIT refactor (used to be the camera
; pitch/roll trig snapshot + the four pitch*roll composites that the old
; render-time camera transform consumed; that pipeline is gone now).

cb_zdist      = $CD                     ; Cobra A camera-frame z low byte (16-bit, hi at $CE)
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

; ZP pointer to the active ship's blueprint header (used by
; setup_blueprint_state, which parses the header bytes via (cur_blueprint_ptr),y).
cur_blueprint_ptr = $D8                 ; word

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
; Counts vary per ship type; setup_blueprint_state derives them from the
; blueprint header bytes 8 (verts*6), 9 (edges), 12 (faces*4) at render
; time. The Cobra Mk III happens to have 28/38/13.
COBRA_NUM_VERTS = 28
COBRA_NUM_EDGES = 38
COBRA_NUM_FACES = 13

; Camera near plane. Vertices behind/near this plane are marked unsafe during
; projection; the edge walker clips a single unsafe endpoint back onto this
; plane before drawing, so close fly-bys keep their partial silhouettes instead
; of popping whole edges off.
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
; step instead of stepping by 12-25 every 4 angles. Used by
; set_orientation_from_yaw to seed each ship's initial orientation block.
;
; interpolation: i = (a' & 31), frac = (a' & 3) where a' is the angle reduced
; to [0,127]; result = SNE[i] + frac * (SNE[i+1] - SNE[i]) / 4. SNE[32] is
; treated as 0 (sin(pi) = 0) so the curve closes cleanly.
;
; Uses the hardware multiplier; safe to call between any project_rotated
; invocations because each routine writes all MULTINA/MULTINB bytes before
; reading MULTOUT.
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
; compute_effective_orientation - unpack the active ship's orientation block
; into the eff_* per-component scratch (one byte per mag, one per sgn) used
; by the per-vertex matrix multiply in rotate_loaded_vector_combined.
;
; Under MVEIT, ship orientation vectors live directly in camera frame
; (mveit_advance rotates them in place each frame), so this routine no longer
; applies any camera transform -- it just propagates the bytes and unpacks
; the packed sign byte into per-component sign bytes. eff_* and cur_orient_ptr's
; vectors now share magnitudes; only the sign storage shape differs.
;
; Inputs:  cur_orient_ptr -> 12-byte packed orientation block
; Outputs: eff_nosev_*, eff_roofv_*, eff_sidev_* (mag + sgn per component)
;---------------------------------------------------------------------------------------
compute_effective_orientation:
        ; --- nosev (offset 0..3) ---
        ldy #0
        lda (cur_orient_ptr),y
        sta eff_nosev_xmag
        iny
        lda (cur_orient_ptr),y
        sta eff_nosev_ymag
        iny
        lda (cur_orient_ptr),y
        sta eff_nosev_zmag
        iny
        lda (cur_orient_ptr),y
        sta ceo_packed                  ; packed sign byte
        and #$80
        sta eff_nosev_xsgn
        lda ceo_packed
        and #$40
        asl                             ; bit 6 -> bit 7
        sta eff_nosev_ysgn
        lda ceo_packed
        and #$20
        asl
        asl                             ; bit 5 -> bit 7
        sta eff_nosev_zsgn

        ; --- roofv (offset 4..7) ---
        ldy #4
        lda (cur_orient_ptr),y
        sta eff_roofv_xmag
        iny
        lda (cur_orient_ptr),y
        sta eff_roofv_ymag
        iny
        lda (cur_orient_ptr),y
        sta eff_roofv_zmag
        iny
        lda (cur_orient_ptr),y
        sta ceo_packed
        and #$80
        sta eff_roofv_xsgn
        lda ceo_packed
        and #$40
        asl
        sta eff_roofv_ysgn
        lda ceo_packed
        and #$20
        asl
        asl
        sta eff_roofv_zsgn

        ; --- sidev (offset 8..11) ---
        ldy #8
        lda (cur_orient_ptr),y
        sta eff_sidev_xmag
        iny
        lda (cur_orient_ptr),y
        sta eff_sidev_ymag
        iny
        lda (cur_orient_ptr),y
        sta eff_sidev_zmag
        iny
        lda (cur_orient_ptr),y
        sta ceo_packed
        and #$80
        sta eff_sidev_xsgn
        lda ceo_packed
        and #$40
        asl
        sta eff_sidev_ysgn
        lda ceo_packed
        and #$20
        asl
        asl
        sta eff_sidev_zsgn
        rts

ceo_packed: .byte 0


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
; axes by an 8-bit signed angle (theta), Minsky form:
;
;   step 1: new_a = a - b * theta / 256       (uses OLD b)
;   step 2: new_b = b + new_a * theta / 256   (uses just-updated a)
;
; This matches Elite's MVEIT Part 5 sequence (elite-source.asm:41212), which
; interleaves alpha and beta rotations using the latest value at each step.
; The Minsky reordering -- apply delta_a before computing delta_b -- is
; area-preserving to second order in theta, so position magnitudes don't
; drift the way standard linearized rotation (compute both deltas from old
; values, then apply) does. Reduces the cleanup work TIDY has to do later.
;
; Inputs:  pos_a_ptr -> 3 bytes (lo, hi, sgn) for axis a
;          pos_b_ptr -> 3 bytes (lo, hi, sgn) for axis b
;          rot_theta_mag, rot_theta_sgn (8-bit signed-magnitude)
; Outputs: pos_a_ptr's and pos_b_ptr's bytes mutated in place.
;---------------------------------------------------------------------------------------
rotate_pos_pair_inplace:
        ; --- delta_a = -b * theta / 256 (16-bit signed-mag, sign flipped, OLD b) ---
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
        eor #$80                        ; flip for the leading minus on delta_a
        and #$80
        sta _rp_delta_a_sgn

        ; --- a = a + delta_a (sm16_add) -- apply NOW so step 2 sees new a ---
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

        ; --- delta_b = +a_NEW * theta / 256 (Minsky: uses just-updated a) ---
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
        and #$80
        sta _rp_delta_b_sgn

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
        ; Minsky form: apply delta_a immediately so the delta_b computation
        ; reads the just-updated a. No need to stash the original a.
        ;
        ;   step 1: new_a = a - b * theta / 256       (uses OLD b)
        ;   step 2: new_b = b + new_a * theta / 256   (uses NEW a)

        ; delta_a = -b * theta / 256 (sign flipped for the leading minus)
        lda rot8_b_mag
        sta em_Q
        lda rot_theta_mag
        jsr elite_fmltu
        sta _r8_delta_a_mag
        lda rot8_b_sgn
        eor rot_theta_sgn
        eor #$80
        and #$80
        sta _r8_delta_a_sgn

        ; new_a = a + delta_a (saturating); applies delta_a NOW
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

        ; delta_b = +a_NEW * theta / 256 (Minsky: uses just-updated a)
        lda rot8_a_mag
        sta em_Q
        lda rot_theta_mag
        jsr elite_fmltu
        sta _r8_delta_b_mag
        lda rot8_a_sgn
        eor rot_theta_sgn
        and #$80
        sta _r8_delta_b_sgn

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
        lda DIVOUT+5
        beq _pr_yq_ok
        bit vertex_cam_y_sgn,x
        bmi _pr_yoverflow_down
        lda #0                          ; above viewport
        jmp _pr_ystore
_pr_yoverflow_down:
        lda #255                        ; below viewport
        jmp _pr_ystore
_pr_yq_ok:
        lda DIVOUT+4
        sta cb_tmp
        bit vertex_cam_y_sgn,x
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
_cf_scale_loop:
        lda _cf_cxhi
        ora _cf_cyhi
        ora _cf_czhi
        beq _cf_scale_done
        lsr _cf_cxhi
        ror _cf_cxmag
        lsr _cf_cyhi
        ror _cf_cymag
        lsr _cf_czhi
        ror _cf_czmag
        bra _cf_scale_loop
_cf_scale_done:
        lda _cf_cxmag
        ora _cf_cymag
        ora _cf_czmag
        and #$80
        beq _cf_signs
        lsr _cf_cxmag
        lsr _cf_cymag
        lsr _cf_czmag
_cf_signs:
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
        adc cur_faces_lo
        sta cb_vptr
        lda cur_faces_hi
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

        ; dot = nx*cx + ny*cy + nz*cz. Use full 16-bit products here; the
        ; target-centre reduction above keeps the signed 3-term sum in range.
        lda _cf_cxmag
        sta MULTINA
        lda #0
        sta MULTINA+1
        sta MULTINA+2
        sta MULTINA+3
        lda rx_mag
        sta MULTINB
        lda #0
        sta MULTINB+1
        sta MULTINB+2
        sta MULTINB+3
        lda MULTOUT
        sta sma_a_lo
        lda MULTOUT+1
        sta sma_a_hi
        lda rx_sgn
        eor _cf_cxsgn
        and #$80
        sta sma_a_sgn

        lda _cf_cymag
        sta MULTINA
        lda #0
        sta MULTINA+1
        sta MULTINA+2
        sta MULTINA+3
        lda ry_mag
        sta MULTINB
        lda #0
        sta MULTINB+1
        sta MULTINB+2
        sta MULTINB+3
        lda MULTOUT
        sta sma_b_lo
        lda MULTOUT+1
        sta sma_b_hi
        lda ry_sgn
        eor _cf_cysgn
        and #$80
        sta sma_b_sgn

        jsr sm16_add
        lda sma_out_lo
        sta sma_a_lo
        lda sma_out_hi
        sta sma_a_hi
        lda sma_out_sgn
        sta sma_a_sgn

        lda _cf_czmag
        sta MULTINA
        lda #0
        sta MULTINA+1
        sta MULTINA+2
        sta MULTINA+3
        lda rz_mag
        sta MULTINB
        lda #0
        sta MULTINB+1
        sta MULTINB+2
        sta MULTINB+3
        lda MULTOUT
        sta sma_b_lo
        lda MULTOUT+1
        sta sma_b_hi
        lda rz_sgn
        eor _cf_czsgn
        and #$80
        sta sma_b_sgn

        jsr sm16_add
        ; Grazing angle counts as visible; without this, silhouette/detail
        ; edges blink out at exactly perpendicular views.
        lda sma_out_lo
        ora sma_out_hi
        beq _cf_visible
        lda sma_out_sgn
        bmi _cf_visible
        bra _cf_back                    ; positive sign -> back-facing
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

_cf_cxmag: .byte 0
_cf_cymag: .byte 0
_cf_czmag: .byte 0
_cf_cxhi:  .byte 0                      ; high bytes used during the LL90-style
_cf_cyhi:  .byte 0                      ; right-shift loop that reduces the
_cf_czhi:  .byte 0                      ; target centre to 8-bit magnitudes
_cf_cxsgn: .byte 0
_cf_cysgn: .byte 0
_cf_czsgn: .byte 0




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

        jsr rotate_vertex_combined
        jsr project_rotated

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
        sta edge_v0_idx

        ldy #3
        lda (cb_eptr),y
        lsr
        lsr
        sta edge_v1_idx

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
        sta line_y0

        ldx edge_v1_idx
        lda vertex_screen_x_lo,x
        sta line_x1
        lda vertex_screen_x_hi,x
        sta line_x1+1
        lda vertex_screen_y,x
        sta line_y1
        lda #1
        rts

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
        sta line_y0

        ldx edge_v1_idx
        lda vertex_screen_x_lo,x
        sta line_x1
        lda vertex_screen_x_hi,x
        sta line_x1+1
        lda vertex_screen_y,x
        sta line_y1
        lda #1
        rts

_pec_clip_v1:
        ldx edge_v0_idx
        lda vertex_screen_x_lo,x
        sta line_x0
        lda vertex_screen_x_hi,x
        sta line_x0+1
        lda vertex_screen_y,x
        sta line_y0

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
        sta line_y1
        lda #1
        rts

_pec_skip:
        lda #0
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
        lda DIVOUT+5
        beq _pce_yq_ok
        bit clip_y_sgn
        bmi _pce_yoverflow_down
        lda #0
        sta clip_screen_y
        rts
_pce_yoverflow_down:
        lda #255
        sta clip_screen_y
        rts
_pce_yq_ok:
        lda DIVOUT+4
        sta cb_tmp
        bit clip_y_sgn
        bmi _pce_yneg
        sec
        lda #COBRA_CY
        sbc cb_tmp
        bcs _pce_ystore
        lda #0
        bra _pce_ystore
_pce_yneg:
        clc
        lda #COBRA_CY
        adc cb_tmp
        bcc _pce_ystore
        lda #255
_pce_ystore:
        sta clip_screen_y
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


;---------------------------------------------------------------------------------------
; animate_cobra - clear+redraw loop, incrementing yaw each frame. SPACE exits.
; clear_bitmap wipes pixel data without disturbing the screen-RAM char codes that
; hold the title/prompt text, so labels stay put while the ship spins underneath.
;---------------------------------------------------------------------------------------
; Roll rate (alpha) and pitch rate (beta) follow Elite's ALPHA/BETA model:
; each frame the rate value is applied directly as a small-angle rotation to
; every ship's position and orientation vectors (mveit_advance). Tapping
; <,>/S,X nudges the rate by INC; the rate persists until the player taps
; the opposite direction. cb_pitch_rate is 16-bit so we can ramp through a
; wider range than ALPHA's 8-bit ALP1/ALP2.
RATE_MAX        = 8                     ; max alpha (per-frame roll, signed)
RATE_MIN        = $F8                   ; -8 in 2's complement
ROLL_TICK_DIV   = 2                     ; frames per roll acceleration/deceleration step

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

; Cobra A spawn offsets. Mirrors B to the left so tactics_update_a has
; non-zero geometry to work with from frame 1 -- without an off-centre
; start the dot products of A's orient vs (-A_pos) all collapse to zero
; and A never picks up any AI rotation.
COBRA_A_WX_LO   = <800
COBRA_A_WX_HI   = >800
COBRA_A_WX_SGN  = $80                   ; bit 7 = negative -> left of player
COBRA_A_INIT_YAW = 224                  ; ~315 deg, mirror of B's 32 deg yaw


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
DEATH_FLASH_FRAMES = 30                 ; ~0.6 sec for the expanding particle ring
LASER_COLOR        = $02                ; red
COBRA_DEATH_COLOR  = $02                ; red, used while HP-flash is active

; Laser endpoints. Elite draws each pulse laser as a paired beam that starts
; inboard of the viewport corners and converges near the crosshair.
LASER_L_OUT_X   = 38
LASER_L_IN_X    = 58
LASER_R_IN_X    = 261
LASER_R_OUT_X   = 281
LASER_BOTTOM_Y  = COBRA_VP_BOT - 1      ; just inside the viewport
LASER_L_OUT_TIP_X = COBRA_CX
LASER_L_IN_TIP_X  = COBRA_CX
LASER_R_IN_TIP_X  = COBRA_CX
LASER_R_OUT_TIP_X = COBRA_CX
LASER_TIP_Y     = COBRA_CY


; cb_pitch_rate is 16-bit signed (low + hi), capped at +/- PITCH_RATE_MAX.
; Holding S/X nudges the rate by INC; releasing both lets it return to zero.
; mveit_advance reads the high byte
; (cb_pitch_rate_hi) as beta -- the per-frame small-angle pitch applied to
; every ship. The 16-bit width gives sub-degree precision while ramping
; the rate up so tap-vs-hold has a real ramp instead of binary on/off.
;
; PITCH_RATE_MAX picks the top angular velocity at full ramp:
;   max_pitch_units_per_frame = MAX/256 ~= 12 at MAX=3280
;   per_frame_angle = beta/256 of a radian ~= 2.7deg max
; INC is the per-tap acceleration/deceleration step, including the first tap
; from rest. That keeps startup easing symmetrical with the nice gradual
; slowdown from opposite-direction input.
PITCH_RATE_MAX       = 3280
PITCH_RATE_MIN       = -3280
PITCH_RATE_INC       = 128
PITCH_TICK_DIV       = 1
; Deadzone: when |cb_pitch_rate| < this, snap to 0. Without it, decelerating
; with the opposite key can leave a tiny residual rate that keeps the world
; slowly drifting after the player has stopped tapping. Keep this equal to
; INC so the first pitch step survives the snap-to-zero test.
PITCH_RATE_DEADZONE  = 128


; Throttle tick divider: A/Z keys nudge speed once every SPEED_TICK_DIV frames
; while held. With 50fps and DIV=4, that's 12.5 speed changes/sec, so going
; from 0 to SPEED_MAX=40 takes about 3.2 sec while holding A.
SPEED_TICK_DIV  = 4

animate_cobra:
        ; Park the ship in a level orientation at the mid-distance, speed 0,
        ; rotation rates 0.
        lda #0
        sta player_speed
        sta cb_roll_rate
        sta cb_pitch_rate
        sta cb_pitch_rate_hi
        sta ac_speed_tick
        sta ac_kbd_row7
        sta ac_kbd_row2
        sta ac_kbd_row5
        sta cb_visible_page
        sta ac_roll_tick
        sta ac_pitch_tick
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

        ; Per-ship forward speed (Elite-equivalent INWK+27 range, ~0..40).
        ; Both cobras drift along their own nosev now that tactics_update_*
        ; turns them toward the player every frame. The /64 scaling in
        ; compute_ship_velocity makes 1 unit a small per-frame nudge -- for
        ; reference, a Cobra Mk III at full Elite speed = 28.
        lda #2
        sta cb_a_speed
        lda #2
        sta cb_b_speed

        ; Per-ship self-rotation: A is static, B has a gentle roll + pitch
        ; that combined produces a slow tumble while drifting forward.
        lda #0
        sta cb_a_self_alpha_mag
        sta cb_a_self_alpha_sgn
        sta cb_a_self_beta_mag
        sta cb_a_self_beta_sgn
        lda #2
        sta cb_b_self_alpha_mag
        lda #0
        sta cb_b_self_alpha_sgn
        lda #1
        sta cb_b_self_beta_mag
        lda #0
        sta cb_b_self_beta_sgn

        ; Per-ship blueprint pick. A flies a Cobra Mk III; B flies a Sidewinder
        ; for visual variety -- different vertex/edge/face counts derived from
        ; the blueprint header at render time by setup_blueprint_state.
        lda #<cobra_blueprint
        sta cb_a_blueprint_ptr
        lda #>cobra_blueprint
        sta cb_a_blueprint_ptr+1
        lda #<sidewinder_blueprint
        sta cb_b_blueprint_ptr
        lda #>sidewinder_blueprint
        sta cb_b_blueprint_ptr+1

        ; Always start in the front view (F1) regardless of where the
        ; previous run left things.
        lda #0
        sta cb_current_view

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

        ; -------- Matrix scan for X (pitch up / pull up) --------
        ; X lives on row 2, col 7. Cleared bits = pressed.
        lda #$FB                        ; %11111011 -- select row 2
        sta $DC00
        lda $DC01
        sta ac_kbd_row2

        ; -------- Matrix scan for SPACE / RUN-STOP (row 7) --------
        ; SPACE = col 4, RUN/STOP = col 7. Cleared bits = pressed.
        lda #$7F                        ; %01111111 -- select row 7
        sta $DC00
        lda $DC01
        sta ac_kbd_row7
        and #$80                        ; bit 7 = STOP column
        beq _ac_done                    ; STOP held -> exit cockpit

        ; -------- Matrix scan for roll keys (row 5) --------
        ; Row 5: "." = col 4, "," = col 7. Cleared bits = pressed.
        lda #$DF                        ; %11011111 -- select row 5
        sta $DC00
        lda $DC01
        sta ac_kbd_row5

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

        ; -------- Held roll input with automatic return-to-centre --------
        inc ac_roll_tick
        lda ac_roll_tick
        cmp #ROLL_TICK_DIV
        bcc _ac_after_roll_input
        lda #0
        sta ac_roll_tick

        ; "," held alone -> roll left. "." held alone -> roll right.
        ; If neither or both are held, bleed the roll rate back toward zero.
        lda ac_kbd_row5
        and #$80                        ; comma column clear = pressed
        beq _ac_roll_comma_down
        lda ac_kbd_row5
        and #$10                        ; period column clear = pressed
        beq _ac_roll_right
        bra _ac_roll_neutral

_ac_roll_comma_down:
        lda ac_kbd_row5
        and #$10
        beq _ac_roll_neutral            ; both pressed: neutral input
_ac_roll_left:
        lda cb_roll_rate
        cmp #RATE_MIN
        beq _ac_after_roll_input
        sec
        sbc #1
        sta cb_roll_rate
        bra _ac_after_roll_input

_ac_roll_right:
        lda cb_roll_rate
        cmp #RATE_MAX
        beq _ac_after_roll_input
        clc
        adc #1
        sta cb_roll_rate
        bra _ac_after_roll_input

_ac_roll_neutral:
        lda cb_roll_rate
        beq _ac_after_roll_input
        bmi _ac_roll_neutral_neg
        sec
        sbc #1
        sta cb_roll_rate
        bra _ac_after_roll_input
_ac_roll_neutral_neg:
        clc
        adc #1
        sta cb_roll_rate

_ac_after_roll_input:

        ; -------- Held pitch input with automatic return-to-centre --------
        inc ac_pitch_tick
        lda ac_pitch_tick
        cmp #PITCH_TICK_DIV
        bcc _ac_after_pitch_input
        lda #0
        sta ac_pitch_tick

        ; S held alone -> pitch down / dive (negative beta, marker left).
        ; X held alone -> pitch up / pull up (positive beta, marker right).
        ; If neither or both are held, bleed the pitch rate back toward zero.
        lda ac_kbd_row1
        and #$20                        ; S column clear = pressed
        beq _ac_pitch_s_down
        lda ac_kbd_row2
        and #$80                        ; X column clear = pressed
        beq _ac_pitch_input_up
        bra _ac_pitch_neutral

_ac_pitch_s_down:
        lda ac_kbd_row2
        and #$80
        beq _ac_pitch_neutral           ; both pressed: neutral input

_ac_pitch_input_down:
        sec
        lda cb_pitch_rate
        sbc #<PITCH_RATE_INC
        sta cb_pitch_rate
        lda cb_pitch_rate_hi
        sbc #>PITCH_RATE_INC
        sta cb_pitch_rate_hi
        ; Clamp to MIN.
        sec
        lda cb_pitch_rate
        sbc #<PITCH_RATE_MIN
        lda cb_pitch_rate_hi
        sbc #>PITCH_RATE_MIN
        bpl _ac_after_pitch_input
        lda #<PITCH_RATE_MIN
        sta cb_pitch_rate
        lda #>PITCH_RATE_MIN
        sta cb_pitch_rate_hi
        bra _ac_after_pitch_input

_ac_pitch_input_up:
        clc
        lda cb_pitch_rate
        adc #<PITCH_RATE_INC
        sta cb_pitch_rate
        lda cb_pitch_rate_hi
        adc #>PITCH_RATE_INC
        sta cb_pitch_rate_hi
        ; Clamp to MAX.
        sec
        lda #<PITCH_RATE_MAX
        sbc cb_pitch_rate
        lda #>PITCH_RATE_MAX
        sbc cb_pitch_rate_hi
        bpl _ac_after_pitch_input
        lda #<PITCH_RATE_MAX
        sta cb_pitch_rate
        lda #>PITCH_RATE_MAX
        sta cb_pitch_rate_hi
        bra _ac_after_pitch_input

_ac_pitch_neutral:
        lda cb_pitch_rate_hi
        bmi _ac_pitch_neutral_neg
        ora cb_pitch_rate
        beq _ac_after_pitch_input
        ; Positive: step down toward zero, snapping if we cross it.
        sec
        lda cb_pitch_rate
        sbc #<PITCH_RATE_INC
        sta cb_pitch_rate
        lda cb_pitch_rate_hi
        sbc #>PITCH_RATE_INC
        sta cb_pitch_rate_hi
        bpl _ac_after_pitch_input
        lda #0
        sta cb_pitch_rate
        sta cb_pitch_rate_hi
        bra _ac_after_pitch_input

_ac_pitch_neutral_neg:
        ; Negative: step up toward zero, snapping if we cross it.
        clc
        lda cb_pitch_rate
        adc #<PITCH_RATE_INC
        sta cb_pitch_rate
        lda cb_pitch_rate_hi
        adc #>PITCH_RATE_INC
        sta cb_pitch_rate_hi
        bmi _ac_after_pitch_input
        lda cb_pitch_rate_hi
        ora cb_pitch_rate
        beq _ac_after_pitch_input
        lda #0
        sta cb_pitch_rate
        sta cb_pitch_rate_hi

_ac_after_pitch_input:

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

        ; SID: pulse-laser zap (sfxplas).
        lda #0
        jsr audio_play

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
        ; SID: cobra exploding (sfxhit).
        lda #2
        jsr audio_play

        ; -------- $D610 buffer for the other keys --------
        ; Held flight controls live on the matrix-scan path above; the buffer
        ; is only used for discrete controls such as function-key view changes.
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

        ; Drain roll keys without acting -- matrix scan owns held roll now.
        cmp #','
        beq _ac_drain
        cmp #'<'
        beq _ac_drain
        cmp #'.'
        beq _ac_drain
        cmp #'>'
        beq _ac_drain

        ; Function keys -- swap view by rotating every ship's position +
        ; orientation around world Y. Each handler tail-calls switch_view,
        ; which is a no-op when the view is already current.
        cmp #$85                        ; F1 = front
        beq _ac_view_front
        cmp #$86                        ; F3 = rear
        beq _ac_view_rear
        cmp #$87                        ; F5 = left
        beq _ac_view_left
        cmp #$88                        ; F7 = right
        beq _ac_view_right

        and #$5F                        ; case-fold for letters
        cmp #$53                        ; 'S'
        beq _ac_drain                   ; matrix scan owns held pitch now
        cmp #$58                        ; 'X'
        beq _ac_drain                   ; matrix scan owns held pitch now
        jmp _ac_drain                   ; unrecognised key -- check next buffered

_ac_view_front:
        lda #0
        jsr switch_view
        jmp _ac_drain
_ac_view_right:
        lda #1
        jsr switch_view
        jmp _ac_drain
_ac_view_rear:
        lda #2
        jsr switch_view
        jmp _ac_drain
_ac_view_left:
        lda #3
        jsr switch_view
        jmp _ac_drain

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

        ; --- AI: both cobras chase the player. Each sets its own
        ;     cb_*_self_alpha/beta from dot products of its orientation
        ;     with the vector from itself to the player, so the next
        ;     mveit_advance rotates its orient toward us. Runs BEFORE
        ;     mveit_advance so the new rates take effect this frame.
        jsr tactics_update_a
        jsr tactics_update_b

        ; Elite-style MVEIT physics: in-place mutation of every ship's
        ; (camera-frame) position and orientation by the player's per-frame
        ; alpha (cb_roll_rate) and beta (cb_pitch_rate_hi). No more world-frame
        ; vs camera-frame split, no more accumulated cb_pangle/cb_angle, no
        ; more pre-frame trig snapshot needed at the player level.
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
        lda cb_b_z_sgn
        sta tgt_wz_sgn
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
        lda cb_b_blueprint_ptr
        sta cur_blueprint_ptr
        lda cb_b_blueprint_ptr+1
        sta cur_blueprint_ptr+1
        jsr draw_cobra_at

        ; --- Cobra A (the chase target): full x/y/z world-relative position.
        ;     Last so target_c[xyz]_world stays valid for laser hit testing.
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
        lda cb_zdist
        sta tgt_wz_lo
        lda cb_zdist+1
        sta tgt_wz_hi
        lda cb_a_z_sgn
        sta tgt_wz_sgn
        jsr compute_target_camera_position
        ; Snapshot camera-frame position for the radar (always, so the dot
        ; tracks the explosion centre too).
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
        ; Death flash active -> draw the expanding particle ring instead of
        ; the cobra blueprint.
        lda cb_death_flash
        bne _ac_a_explode
        lda cb_a_blueprint_ptr
        sta cur_blueprint_ptr
        lda cb_a_blueprint_ptr+1
        sta cur_blueprint_ptr+1
        jsr draw_cobra_at
        bra _ac_a_after_render
_ac_a_explode:
        jsr draw_explosion
_ac_a_after_render:

        jsr draw_crosshair              ; yellow + at cockpit centre
        jsr draw_lasers                 ; pulse-laser overlay (no-op unless flashing)
        jsr draw_cockpit_border         ; viewport clear erases the upper rim
        jsr redraw_sp_bar               ; live throttle gauge
        jsr redraw_rl_bar               ; live roll-rate centre gauge
        jsr redraw_dc_bar               ; live pitch-rate centre gauge
        jsr scanner_update              ; radar dots+sticks for both cobras
        jsr audio_update_frame          ; tick SID voices: counter, freq drift
        jsr engine_update               ; drive engine drone from player_speed
        jsr wait_vblank
        jsr cockpit_flip_buffers
        jmp _ac_loop

_ac_done:
        jsr engine_stop                 ; silence the noise rumble on cockpit exit
        rts


;---------------------------------------------------------------------------------------
; load_commander_screen - attract loop. Caller has already drawn the cockpit
; chrome + ELITE banner + "Load New Commander (Y/N)?" prompt. This routine
; centres a tumbling Cobra in the viewport and waits for Y. Returns when Y
; is pressed; STOP also exits.
;---------------------------------------------------------------------------------------
; Attract-screen distance, matching Elite TITLE's ldy #210 + final z_hi=1:
;   z = 1 * 256 + 210 = 466. Closer than COBRA_Z_MID so the cobra fills
;   more of the viewport and the natural ~2x silhouette-width variation
;   between head-on and edge-on poses doesn't read as the ship "jumping".
LCS_Z_DIST = 466

load_commander_screen:
        ; --- Cobra A: centred at LCS_Z_DIST, identity orientation, fast tumble ---
        lda #0
        sta cb_a_wx_lo
        sta cb_a_wx_hi
        sta cb_a_wx_sgn
        sta cb_a_wy_lo
        sta cb_a_wy_hi
        sta cb_a_wy_sgn
        sta cb_a_z_sgn
        lda #<LCS_Z_DIST
        sta cb_zdist
        lda #>LCS_Z_DIST
        sta cb_zdist+1

        lda #<cb_a_nosev
        sta cur_orient_ptr
        lda #>cb_a_nosev
        sta cur_orient_ptr+1
        lda #0
        jsr set_orientation_from_yaw

        lda #0
        sta cb_a_speed
        ; Roll/pitch rate. Elite's MVS5 effectively rotates by orient/16
        ; per frame (no damping at INWK+29/30 = 127), but Elite uses a
        ; 16-bit matrix-multiply form with a (1 - 1/512) decay, so it stays
        ; orthonormal. Our Minsky-form primitive is 8-bit and saturates at
        ; 255 in signed_add_sat, so at theta=16 the orient block drifts
        ; non-uniform and the cobra silhouette stretches. theta=8 is still
        ; a clearly visible compound tumble, AND we TIDY every frame below
        ; (cheap in attract since only A renders) to stop drift from
        ; accumulating between full re-orthogonalisations.
        lda #8
        sta cb_a_self_alpha_mag
        lda #0
        sta cb_a_self_alpha_sgn
        lda #8
        sta cb_a_self_beta_mag
        lda #0
        sta cb_a_self_beta_sgn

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
        sta cb_b_self_alpha_mag
        sta cb_b_self_alpha_sgn
        sta cb_b_self_beta_mag
        sta cb_b_self_beta_sgn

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

_lcs_loop:
        ; -------- STOP key (row 7 col 7) -> bail out --------
        lda #$7F
        sta $DC00
        lda $DC01
        and #$80
        beq _lcs_done

        ; -------- $D610 buffer: Y/N exits the attract loop, others ignored --------
_lcs_drain:
        lda $D610
        beq _lcs_render
        sta cb_tmp
        lda #0
        sta $D610
        lda cb_tmp
        cmp #'Y'
        beq _lcs_done
        cmp #'y'
        beq _lcs_done
        cmp #$D9                        ; PETSCII shifted 'Y'
        beq _lcs_done
        cmp #'N'
        beq _lcs_done
        cmp #'n'
        beq _lcs_done
        cmp #$CE                        ; PETSCII shifted 'N'
        beq _lcs_done
        bra _lcs_drain                  ; ignore everything else

_lcs_render:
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
        lda #<LCS_Z_DIST
        sta cb_zdist
        lda #>LCS_Z_DIST
        sta cb_zdist+1

        ; Skip mveit_advance entirely -- it occasionally triggered a respawn
        ; (likely a transient z_sgn flip from rotate_pos_pair_inplace's HW
        ; multiplier path), snapping the cobra to COBRA_Z_MAX and making it
        ; "jump" small/distant. For the attract scene we only need A's orient
        ; vectors to spin, not the full physics pass. Stage the self
        ; alpha/beta into mveit_alpha/beta and rotate A around its own
        ; roof/nose and roof/side axes, matching Elite's MVS5 title tumble.
        lda cb_a_self_alpha_mag
        sta mveit_alpha_mag
        lda cb_a_self_alpha_sgn
        sta mveit_alpha_sgn
        lda cb_a_self_beta_mag
        sta mveit_beta_mag
        lda cb_a_self_beta_sgn
        sta mveit_beta_sgn
        lda #<cb_a_nosev
        sta cur_orient_ptr
        lda #>cb_a_nosev
        sta cur_orient_ptr+1
        jsr mveit_rotate_self_block

        ; TIDY every frame in the attract loop. The in-game pipeline only
        ; runs TIDY every 16 frames because it pays for two ships, but here
        ; only A renders so the cost is fine, and tidying immediately after
        ; each rotation prevents the Minsky-form drift from accumulating
        ; into the saturated, stretched silhouette we'd otherwise see.
        lda #<cb_a_nosev
        sta cur_orient_ptr
        lda #>cb_a_nosev
        sta cur_orient_ptr+1
        jsr tidy_ship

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
        lda cb_zdist
        sta tgt_wz_lo
        lda cb_zdist+1
        sta tgt_wz_hi
        lda cb_a_z_sgn
        sta tgt_wz_sgn
        jsr compute_target_camera_position
        lda cb_a_blueprint_ptr
        sta cur_blueprint_ptr
        lda cb_a_blueprint_ptr+1
        sta cur_blueprint_ptr+1
        jsr draw_cobra_at

        jsr draw_cockpit_border
        jsr wait_vblank
        jsr cockpit_flip_buffers
        jmp _lcs_loop

_lcs_done:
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
;---------------------------------------------------------------------------------------
; tactics_update_b - simplified port of Elite TACTICS Part 7. Each frame,
; sets cobra B's self alpha/beta so it pitches and rolls toward the player.
;
; Algorithm:
;   1. Build v = -B_pos (vector from B to player, in camera frame). Use
;      hi-byte magnitudes from cb_b_w*_hi / cb_b_zdist+1 with the sign
;      flipped on each axis.
;   2. Load B's nosev/roofv/sidev into eff_* via compute_effective_orientation.
;   3. dot_roofv = roofv . v -> sign drives pitch direction.
;      dot_sidev = sidev . v -> sign drives roll direction.
;   4. self_beta_mag = self_alpha_mag = TACTICS_RATE; signs come from the
;      dot products so B always tries to bring its nose toward the player.
;
; The dot's signed result is the same sign convention the rotation primitive
; expects, so once we work out which direction the rotation actually goes
; (positive beta tilts the nose down per Minsky-form math), we may flip a
; sign. For V1 we mirror the result and tune empirically.
;
; No firing yet -- that's the next step.
;---------------------------------------------------------------------------------------
TACTICS_RATE = 4

tactics_update_b:
        ; Load B's orientation into eff_* (clobbers the eff_* used by render,
        ; but draw_cobra_at re-loads them each ship via compute_effective_-
        ; orientation, so that's fine).
        lda #<cb_b_nosev
        sta cur_orient_ptr
        lda #>cb_b_nosev
        sta cur_orient_ptr+1
        jsr compute_effective_orientation

        ; v = -B_pos (hi-byte magnitudes; flip the sign byte per axis).
        lda cb_b_wx_hi
        sta tac_vx_mag
        lda cb_b_wx_sgn
        eor #$80
        and #$80
        sta tac_vx_sgn

        lda cb_b_wy_hi
        sta tac_vy_mag
        lda cb_b_wy_sgn
        eor #$80
        and #$80
        sta tac_vy_sgn

        lda cb_b_zdist+1
        sta tac_vz_mag
        lda cb_b_z_sgn
        eor #$80
        and #$80
        sta tac_vz_sgn

        ; --- ROOFV . v -> drives pitch. ---
        lda eff_roofv_xmag
        sta em_Q
        lda tac_vx_mag
        jsr elite_fmltu
        sta sa_a_mag
        lda eff_roofv_xsgn
        eor tac_vx_sgn
        and #$80
        sta sa_a_sgn

        lda eff_roofv_ymag
        sta em_Q
        lda tac_vy_mag
        jsr elite_fmltu
        sta sa_b_mag
        lda eff_roofv_ysgn
        eor tac_vy_sgn
        and #$80
        sta sa_b_sgn

        jsr signed_add
        sta sa_a_mag
        stx sa_a_sgn

        lda eff_roofv_zmag
        sta em_Q
        lda tac_vz_mag
        jsr elite_fmltu
        sta sa_b_mag
        lda eff_roofv_zsgn
        eor tac_vz_sgn
        and #$80
        sta sa_b_sgn

        jsr signed_add
        ; A = magnitude, X = sign byte. If magnitude is zero, leave the
        ; pitch counter alone so B doesn't pointlessly oscillate when the
        ; player happens to lie on B's roofv plane.
        cmp #0
        beq _tub_pitch_done
        lda #TACTICS_RATE
        sta cb_b_self_beta_mag
        stx cb_b_self_beta_sgn
_tub_pitch_done:

        ; --- SIDEV . v -> drives roll. ---
        lda eff_sidev_xmag
        sta em_Q
        lda tac_vx_mag
        jsr elite_fmltu
        sta sa_a_mag
        lda eff_sidev_xsgn
        eor tac_vx_sgn
        and #$80
        sta sa_a_sgn

        lda eff_sidev_ymag
        sta em_Q
        lda tac_vy_mag
        jsr elite_fmltu
        sta sa_b_mag
        lda eff_sidev_ysgn
        eor tac_vy_sgn
        and #$80
        sta sa_b_sgn

        jsr signed_add
        sta sa_a_mag
        stx sa_a_sgn

        lda eff_sidev_zmag
        sta em_Q
        lda tac_vz_mag
        jsr elite_fmltu
        sta sa_b_mag
        lda eff_sidev_zsgn
        eor tac_vz_sgn
        and #$80
        sta sa_b_sgn

        jsr signed_add
        cmp #0
        beq _tub_roll_done
        lda #TACTICS_RATE
        sta cb_b_self_alpha_mag
        stx cb_b_self_alpha_sgn
_tub_roll_done:
        rts


;---------------------------------------------------------------------------------------
; tactics_update_a - same chase AI as tactics_update_b but on cobra A.
; Reads cb_a position and cb_a_nosev/roofv/sidev, drives cb_a_self_alpha
; and cb_a_self_beta. Z component lives split across cb_zdist (16-bit
; magnitude) + cb_a_z_sgn rather than the contiguous cb_b_zdist+cb_b_z_sgn
; layout, so we copy from those.
;---------------------------------------------------------------------------------------
tactics_update_a:
        lda #<cb_a_nosev
        sta cur_orient_ptr
        lda #>cb_a_nosev
        sta cur_orient_ptr+1
        jsr compute_effective_orientation

        lda cb_a_wx_hi
        sta tac_vx_mag
        lda cb_a_wx_sgn
        eor #$80
        and #$80
        sta tac_vx_sgn

        lda cb_a_wy_hi
        sta tac_vy_mag
        lda cb_a_wy_sgn
        eor #$80
        and #$80
        sta tac_vy_sgn

        lda cb_zdist+1
        sta tac_vz_mag
        lda cb_a_z_sgn
        eor #$80
        and #$80
        sta tac_vz_sgn

        ; --- ROOFV . v -> drives pitch ---
        lda eff_roofv_xmag
        sta em_Q
        lda tac_vx_mag
        jsr elite_fmltu
        sta sa_a_mag
        lda eff_roofv_xsgn
        eor tac_vx_sgn
        and #$80
        sta sa_a_sgn

        lda eff_roofv_ymag
        sta em_Q
        lda tac_vy_mag
        jsr elite_fmltu
        sta sa_b_mag
        lda eff_roofv_ysgn
        eor tac_vy_sgn
        and #$80
        sta sa_b_sgn

        jsr signed_add
        sta sa_a_mag
        stx sa_a_sgn

        lda eff_roofv_zmag
        sta em_Q
        lda tac_vz_mag
        jsr elite_fmltu
        sta sa_b_mag
        lda eff_roofv_zsgn
        eor tac_vz_sgn
        and #$80
        sta sa_b_sgn

        jsr signed_add
        cmp #0
        beq _tua_pitch_done
        lda #TACTICS_RATE
        sta cb_a_self_beta_mag
        stx cb_a_self_beta_sgn
_tua_pitch_done:

        ; --- SIDEV . v -> drives roll ---
        lda eff_sidev_xmag
        sta em_Q
        lda tac_vx_mag
        jsr elite_fmltu
        sta sa_a_mag
        lda eff_sidev_xsgn
        eor tac_vx_sgn
        and #$80
        sta sa_a_sgn

        lda eff_sidev_ymag
        sta em_Q
        lda tac_vy_mag
        jsr elite_fmltu
        sta sa_b_mag
        lda eff_sidev_ysgn
        eor tac_vy_sgn
        and #$80
        sta sa_b_sgn

        jsr signed_add
        sta sa_a_mag
        stx sa_a_sgn

        lda eff_sidev_zmag
        sta em_Q
        lda tac_vz_mag
        jsr elite_fmltu
        sta sa_b_mag
        lda eff_sidev_zsgn
        eor tac_vz_sgn
        and #$80
        sta sa_b_sgn

        jsr signed_add
        cmp #0
        beq _tua_roll_done
        lda #TACTICS_RATE
        sta cb_a_self_alpha_mag
        stx cb_a_self_alpha_sgn
_tua_roll_done:
        rts


tac_vx_mag: .byte 0
tac_vx_sgn: .byte 0
tac_vy_mag: .byte 0
tac_vy_sgn: .byte 0
tac_vz_mag: .byte 0
tac_vz_sgn: .byte 0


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
; draw_lasers - if cb_fire_flash > 0, overlay paired red laser lines from
; inboard viewport-bottom points up to the crosshair area. No-op otherwise.
; Drawn after the cobra so the lasers visually cross over the ship body.
;---------------------------------------------------------------------------------------
draw_lasers:
        lda cb_fire_flash
        beq _dl_done

        ; Left laser outer beam.
        lda #<LASER_L_OUT_X
        sta line_x0
        lda #>LASER_L_OUT_X
        sta line_x0+1
        lda #LASER_BOTTOM_Y
        sta line_y0
        lda #<LASER_L_OUT_TIP_X
        sta line_x1
        lda #>LASER_L_OUT_TIP_X
        sta line_x1+1
        lda #LASER_TIP_Y
        sta line_y1
        lda #LASER_COLOR
        sta line_col
        jsr draw_line

        ; Left laser inner beam.
        lda #<LASER_L_IN_X
        sta line_x0
        lda #>LASER_L_IN_X
        sta line_x0+1
        lda #LASER_BOTTOM_Y
        sta line_y0
        lda #<LASER_L_IN_TIP_X
        sta line_x1
        lda #>LASER_L_IN_TIP_X
        sta line_x1+1
        lda #LASER_TIP_Y
        sta line_y1
        lda #LASER_COLOR
        sta line_col
        jsr draw_line

        ; Right laser inner beam.
        lda #<LASER_R_IN_X
        sta line_x0
        lda #>LASER_R_IN_X
        sta line_x0+1
        lda #LASER_BOTTOM_Y
        sta line_y0
        lda #<LASER_R_IN_TIP_X
        sta line_x1
        lda #>LASER_R_IN_TIP_X
        sta line_x1+1
        lda #LASER_TIP_Y
        sta line_y1
        lda #LASER_COLOR
        sta line_col
        jsr draw_line

        ; Right laser outer beam.
        lda #<LASER_R_OUT_X
        sta line_x0
        lda #>LASER_R_OUT_X
        sta line_x0+1
        lda #LASER_BOTTOM_Y
        sta line_y0
        lda #<LASER_R_OUT_TIP_X
        sta line_x1
        lda #>LASER_R_OUT_TIP_X
        sta line_x1+1
        lda #LASER_TIP_Y
        sta line_y1
        lda #LASER_COLOR
        sta line_col
        jsr draw_line
_dl_done:
        rts


;---------------------------------------------------------------------------------------
; draw_crosshair - render the yellow "+" reticle at the cockpit centre
; (COBRA_CX, COBRA_CY). Four short bars with a small gap in the middle, like
; Elite's classic targeting reticle. Drawn every frame after the cobras and
; before the lasers, so laser fire correctly converges on it.
;---------------------------------------------------------------------------------------
draw_crosshair:
        ; Constants (avoid the DD_HLINE/DD_VLINE macros -- they're defined
        ; later in the file). Each arm is 8 pixels with a 4-pixel gap from
        ; centre.
        lda #COCKPIT_BORDER_COL
        sta line_col

        ; Left arm: (148, CY) -> (155, CY)
        lda #148
        sta line_x0
        lda #0
        sta line_x0+1
        lda #155
        sta line_x1
        lda #0
        sta line_x1+1
        lda #COBRA_CY
        sta line_y0
        sta line_y1
        jsr draw_line

        ; Right arm: (165, CY) -> (172, CY)
        lda #165
        sta line_x0
        lda #0
        sta line_x0+1
        lda #172
        sta line_x1
        lda #0
        sta line_x1+1
        lda #COBRA_CY
        sta line_y0
        sta line_y1
        jsr draw_line

        ; Top arm: (CX, 58) -> (CX, 65)
        lda #<COBRA_CX
        sta line_x0
        sta line_x1
        lda #>COBRA_CX
        sta line_x0+1
        sta line_x1+1
        lda #58
        sta line_y0
        lda #65
        sta line_y1
        jsr draw_line

        ; Bottom arm: (CX, 75) -> (CX, 82)
        lda #<COBRA_CX
        sta line_x0
        sta line_x1
        lda #>COBRA_CX
        sta line_x0+1
        sta line_x1+1
        lda #75
        sta line_y0
        lda #82
        sta line_y1
        jmp draw_line


;---------------------------------------------------------------------------------------
; draw_explosion - Elite-style expanding particle cloud, drawn while
; cb_death_flash > 0. Replaces the per-frame "render the cobra in red" flash
; with a ring of dots that scales outward from the cockpit centre.
;
; Each particle sits at a fixed angle around a circle (the expl_d[xy]_*
; tables); its distance from centre is the current radius. Radius grows
; from 0 at the moment of death (cb_death_flash = DEATH_FLASH_FRAMES) to
; (DEATH_FLASH_FRAMES * EXPLOSION_RADIUS_SCALE) at flash end. Same particles
; replotted each frame at growing distances -> smooth radial expansion.
;
; Centre is fixed at (COBRA_CX, COBRA_CY) for V1. The ship is paused (mveit
; freezes its position during death flash) so this is a reasonable
; approximation when the player is roughly head-on; we can perspective-
; project the ship's actual cam-frame position later if drift is visible.
;
; No-op if cb_death_flash is 0.
;---------------------------------------------------------------------------------------

N_EXPLOSION_PARTICLES   = 12
EXPLOSION_RADIUS_SCALE  = 2

draw_explosion:
        lda cb_death_flash
        beq _de_done

        ; radius = (DEATH_FLASH_FRAMES - cb_death_flash) * EXPLOSION_RADIUS_SCALE
        ; (Grows from 0 at start of explosion to ~60 at the end.)
        sec
        lda #DEATH_FLASH_FRAMES
        sbc cb_death_flash
        asl                             ; *2 = EXPLOSION_RADIUS_SCALE
        sta explosion_radius

        ldx #N_EXPLOSION_PARTICLES - 1
_de_loop:
        stx _de_idx

        ; --- compute |dx| = expl_dx_mag[X] * radius / 256, then *2 to undo
        ;     /256 -> /128 (so unit table values 127 map to ~radius pixels) ---
        lda expl_dx_mag,x
        sta em_Q
        lda explosion_radius
        jsr elite_fmltu
        asl
        sta _de_dx_mag

        ldx _de_idx
        lda expl_dx_sgn,x
        sta _de_dx_sgn

        ; --- compute |dy| similarly ---
        lda expl_dy_mag,x
        sta em_Q
        lda explosion_radius
        jsr elite_fmltu
        asl
        sta _de_dy_mag

        ldx _de_idx
        lda expl_dy_sgn,x
        sta _de_dy_sgn

        ; --- screen_x = COBRA_CX + signed dx (16-bit, plot_x is word) ---
        bit _de_dx_sgn
        bmi _de_dx_neg
        clc
        lda #<COBRA_CX
        adc _de_dx_mag
        sta plot_x
        lda #>COBRA_CX
        adc #0
        sta plot_x+1
        bra _de_dx_set
_de_dx_neg:
        sec
        lda #<COBRA_CX
        sbc _de_dx_mag
        sta plot_x
        lda #>COBRA_CX
        sbc #0
        sta plot_x+1
_de_dx_set:

        ; --- screen_y = COBRA_CY + signed dy (8-bit, plot_y is byte) ---
        bit _de_dy_sgn
        bmi _de_dy_neg
        clc
        lda #COBRA_CY
        adc _de_dy_mag
        sta plot_y
        bra _de_dy_set
_de_dy_neg:
        sec
        lda #COBRA_CY
        sbc _de_dy_mag
        sta plot_y
_de_dy_set:

        ; Plot in red
        lda #COBRA_DEATH_COLOR
        sta plot_col
        jsr plot_pixel

        ldx _de_idx
        dex
        bpl _de_loop
_de_done:
        rts


; Particle direction tables: 12 unit vectors at 30deg intervals around the
; circle. mag = |cos|/|sin| * 127, sgn byte = $00 positive / $80 negative.
; Index 0 = +x, increasing clockwise (or counter, depending on screen y axis).
expl_dx_mag: .byte 127, 110,  63,   0,  63, 110, 127, 110,  63,   0,  63, 110
expl_dx_sgn: .byte $00, $00, $00, $00, $80, $80, $80, $80, $80, $00, $00, $00
expl_dy_mag: .byte   0,  63, 110, 127, 110,  63,   0,  63, 110, 127, 110,  63
expl_dy_sgn: .byte $00, $00, $00, $00, $00, $00, $00, $80, $80, $80, $80, $80

explosion_radius: .byte 0
_de_idx:          .byte 0
_de_dx_mag:       .byte 0
_de_dx_sgn:       .byte 0
_de_dy_mag:       .byte 0
_de_dy_sgn:       .byte 0


;---------------------------------------------------------------------------------------
; compute_ship_velocity - given a ship's orientation block (via cur_orient_ptr)
; and a forward speed in A, compute the ship's per-frame world-space velocity
; vector and store in ship_d[xyz]_mag/sgn:
;
;   ship_dx = nosev_x * speed / 256, sign = sgn_x of nosev
;   ship_dy = nosev_y * speed / 256, sign = sgn_y of nosev
;   ship_dz = nosev_z * speed / 256, sign = sgn_z of nosev
;
; mveit_advance applies this delta directly to the ship's camera-frame
; (wx, wy, z) at the start of each per-frame physics pass -- "ship moves
; along its own nose" -- before applying player view rotation and
; player_speed.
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
        ; Match Elite's /64 effective scaling for ship-own speed (MVEIT Part
        ; 3, elite-source.asm:41095): pre-shift speed *= 4 so the FMLTU /256
        ; below ends up giving nosev * speed / 64. Caps at 64*4 = 256 max
        ; before fmltu so 8-bit fits as long as speed <= 64 (Elite ships top
        ; out at ~40, so we have headroom).
        asl _csv_speed
        asl _csv_speed

        ; ship_dx = nosev_xmag * (speed*4) / 256 = nosev_xmag * speed / 64
        ; Sign from nosev sign-byte bit 7.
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




;---------------------------------------------------------------------------------------
; mveit_advance - Elite-style per-frame physics for every ship. Each frame
; the ship's camera-frame position and orientation are mutated in place:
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
        bne _mva_after_advance
        jsr mveit_advance_a
_mva_after_advance:

        ; Periodic TIDY -- every TIDY_PERIOD frames, restore sidev = roofv x nosev
        ; for both ships to keep the orientation matrix from drifting out of
        ; orthogonality due to the small-angle rotation approximation.
        inc tidy_tick
        lda tidy_tick
        cmp #TIDY_PERIOD
        bcc _mva_done
        lda #0
        sta tidy_tick

        lda #<cb_a_nosev
        sta cur_orient_ptr
        lda #>cb_a_nosev
        sta cur_orient_ptr+1
        jsr tidy_ship

        lda #<cb_b_nosev
        sta cur_orient_ptr
        lda #>cb_b_nosev
        sta cur_orient_ptr+1
        jsr tidy_ship
_mva_done:
        rts


TIDY_PERIOD = 16

tidy_tick:        .byte 0


;---------------------------------------------------------------------------------------
; project_roofv_perp_nosev - subtract the parallel-to-nosev component out of
; roofv, leaving only the perpendicular component. Gram-Schmidt step 2:
;
;   dot = roofv . nosev = nx*rx + ny*ry + nz*rz   (8-bit signed-mag scalar)
;   roofv -= dot * nosev                           (per-component)
;
; Caller must have already normalized nosev (so |nosev| ~ 1) for this to
; produce a sensible perpendicular roofv. After this call roofv is
; perpendicular to nosev but no longer unit length; tidy_ship's NORM(roofv)
; restores the magnitude.
;
; Inputs:  cur_orient_ptr -> 12-byte orientation block (nosev at +0..+3,
;          roofv at +4..+7)
; Outputs: roofv (offset 4..7) mutated in place.
;---------------------------------------------------------------------------------------
project_roofv_perp_nosev:
        ; Unpack nosev components and signs
        ldy #0
        lda (cur_orient_ptr),y
        sta proj_nx
        iny
        lda (cur_orient_ptr),y
        sta proj_ny
        iny
        lda (cur_orient_ptr),y
        sta proj_nz
        iny
        lda (cur_orient_ptr),y
        sta proj_packed
        and #$80
        sta proj_nx_sgn
        lda proj_packed
        and #$40
        asl
        sta proj_ny_sgn
        lda proj_packed
        and #$20
        asl
        asl
        sta proj_nz_sgn

        ; Unpack roofv components and signs
        ldy #4
        lda (cur_orient_ptr),y
        sta proj_rx
        iny
        lda (cur_orient_ptr),y
        sta proj_ry
        iny
        lda (cur_orient_ptr),y
        sta proj_rz
        iny
        lda (cur_orient_ptr),y
        sta proj_packed
        and #$80
        sta proj_rx_sgn
        lda proj_packed
        and #$40
        asl
        sta proj_ry_sgn
        lda proj_packed
        and #$20
        asl
        asl
        sta proj_rz_sgn

        ; --- dot = nx*rx + ny*ry + nz*rz (signed-mag 8-bit) ---
        lda proj_nx
        sta em_Q
        lda proj_rx
        jsr elite_fmltu
        sta sa_a_mag
        lda proj_nx_sgn
        eor proj_rx_sgn
        and #$80
        sta sa_a_sgn

        lda proj_ny
        sta em_Q
        lda proj_ry
        jsr elite_fmltu
        sta sa_b_mag
        lda proj_ny_sgn
        eor proj_ry_sgn
        and #$80
        sta sa_b_sgn

        jsr signed_add
        sta sa_a_mag
        stx sa_a_sgn

        lda proj_nz
        sta em_Q
        lda proj_rz
        jsr elite_fmltu
        sta sa_b_mag
        lda proj_nz_sgn
        eor proj_rz_sgn
        and #$80
        sta sa_b_sgn

        jsr signed_add
        sta proj_dot_mag
        stx proj_dot_sgn

        ; --- new_rx = rx - dot * nx (signed_add with negated delta) ---
        lda proj_dot_mag
        sta em_Q
        lda proj_nx
        jsr elite_fmltu
        sta sa_b_mag
        lda proj_dot_sgn
        eor proj_nx_sgn
        eor #$80                        ; flip for the leading minus on -dot*nx
        and #$80
        sta sa_b_sgn
        lda proj_rx
        sta sa_a_mag
        lda proj_rx_sgn
        sta sa_a_sgn
        jsr signed_add
        sta proj_rx
        stx proj_rx_sgn

        ; --- new_ry = ry - dot * ny ---
        lda proj_dot_mag
        sta em_Q
        lda proj_ny
        jsr elite_fmltu
        sta sa_b_mag
        lda proj_dot_sgn
        eor proj_ny_sgn
        eor #$80
        and #$80
        sta sa_b_sgn
        lda proj_ry
        sta sa_a_mag
        lda proj_ry_sgn
        sta sa_a_sgn
        jsr signed_add
        sta proj_ry
        stx proj_ry_sgn

        ; --- new_rz = rz - dot * nz ---
        lda proj_dot_mag
        sta em_Q
        lda proj_nz
        jsr elite_fmltu
        sta sa_b_mag
        lda proj_dot_sgn
        eor proj_nz_sgn
        eor #$80
        and #$80
        sta sa_b_sgn
        lda proj_rz
        sta sa_a_mag
        lda proj_rz_sgn
        sta sa_a_sgn
        jsr signed_add
        sta proj_rz
        stx proj_rz_sgn

        ; --- Write back to roofv (offset 4..7), repacking signs ---
        ldy #4
        lda proj_rx
        sta (cur_orient_ptr),y
        iny
        lda proj_ry
        sta (cur_orient_ptr),y
        iny
        lda proj_rz
        sta (cur_orient_ptr),y
        iny

        lda proj_rx_sgn
        and #$80
        sta proj_packed
        lda proj_ry_sgn
        and #$80
        lsr                             ; bit 7 -> bit 6
        ora proj_packed
        sta proj_packed
        lda proj_rz_sgn
        and #$80
        lsr
        lsr                             ; bit 7 -> bit 5
        ora proj_packed
        sta (cur_orient_ptr),y
        rts


proj_nx:        .byte 0
proj_ny:        .byte 0
proj_nz:        .byte 0
proj_nx_sgn:    .byte 0
proj_ny_sgn:    .byte 0
proj_nz_sgn:    .byte 0
proj_rx:        .byte 0
proj_ry:        .byte 0
proj_rz:        .byte 0
proj_rx_sgn:    .byte 0
proj_ry_sgn:    .byte 0
proj_rz_sgn:    .byte 0
proj_dot_mag:   .byte 0
proj_dot_sgn:   .byte 0
proj_packed:    .byte 0


;---------------------------------------------------------------------------------------
; tidy_ship - Elite-style TIDY: orthonormalize the ship's three orientation
; vectors via Gram-Schmidt + cross product, called periodically by
; mveit_advance to undo magnitude / orthogonality drift introduced by the
; small-angle linearized rotation primitive.
;
; Full Gram-Schmidt orthonormalization, matching Elite TIDY's intent:
;   1. NORM(nosev)            -- rescale nosev to unit length
;   2. roofv -= (roofv . nosev) * nosev  -- project roofv perpendicular to nosev
;   3. NORM(roofv)            -- rescale the now-perpendicular roofv to unit length
;   4. sidev = roofv x nosev  -- cross product gives orthonormal sidev
;
; Cross product math (step 4). The code below computes nosev x roofv first,
; then flips all three signs when storing, yielding sidev = roofv x nosev:
;   raw_x = nosev_y * roofv_z - nosev_z * roofv_y
;   raw_y = nosev_z * roofv_x - nosev_x * roofv_z
;   raw_z = nosev_x * roofv_y - nosev_y * roofv_x
;
; Inputs:  cur_orient_ptr -> 12-byte orientation block
; Outputs: all three orientation vectors orthonormalized in place.
;---------------------------------------------------------------------------------------
tidy_ship:
        ; --- 1. NORM(nosev) ---
        lda #0
        jsr normalize_orient_axis_inplace
        ; --- 2. project roofv perpendicular to nosev ---
        jsr project_roofv_perp_nosev
        ; --- 3. NORM(roofv) ---
        lda #4
        jsr normalize_orient_axis_inplace
        ; --- 4. sidev = nosev x roofv (falls through into the existing code) ---
        ; --- Unpack nosev (offset 0..3) ---
        ldy #0
        lda (cur_orient_ptr),y
        sta tidy_nx
        iny
        lda (cur_orient_ptr),y
        sta tidy_ny
        iny
        lda (cur_orient_ptr),y
        sta tidy_nz
        iny
        lda (cur_orient_ptr),y
        sta tidy_packed
        and #$80
        sta tidy_nx_sgn
        lda tidy_packed
        and #$40
        asl
        sta tidy_ny_sgn
        lda tidy_packed
        and #$20
        asl
        asl
        sta tidy_nz_sgn

        ; --- Unpack roofv (offset 4..7) ---
        ldy #4
        lda (cur_orient_ptr),y
        sta tidy_rx
        iny
        lda (cur_orient_ptr),y
        sta tidy_ry
        iny
        lda (cur_orient_ptr),y
        sta tidy_rz
        iny
        lda (cur_orient_ptr),y
        sta tidy_packed
        and #$80
        sta tidy_rx_sgn
        lda tidy_packed
        and #$40
        asl
        sta tidy_ry_sgn
        lda tidy_packed
        and #$20
        asl
        asl
        sta tidy_rz_sgn

        ; --- sidev_x = ny*rz - nz*ry ---
        lda tidy_ny
        sta em_Q
        lda tidy_rz
        jsr elite_fmltu
        sta sa_a_mag
        lda tidy_ny_sgn
        eor tidy_rz_sgn
        and #$80
        sta sa_a_sgn

        lda tidy_nz
        sta em_Q
        lda tidy_ry
        jsr elite_fmltu
        sta sa_b_mag
        lda tidy_nz_sgn
        eor tidy_ry_sgn
        eor #$80                        ; flip for the leading minus
        and #$80
        sta sa_b_sgn

        jsr signed_add_sat
        sta tidy_sx
        stx tidy_sx_sgn

        ; --- sidev_y = nz*rx - nx*rz ---
        lda tidy_nz
        sta em_Q
        lda tidy_rx
        jsr elite_fmltu
        sta sa_a_mag
        lda tidy_nz_sgn
        eor tidy_rx_sgn
        and #$80
        sta sa_a_sgn

        lda tidy_nx
        sta em_Q
        lda tidy_rz
        jsr elite_fmltu
        sta sa_b_mag
        lda tidy_nx_sgn
        eor tidy_rz_sgn
        eor #$80
        and #$80
        sta sa_b_sgn

        jsr signed_add_sat
        sta tidy_sy
        stx tidy_sy_sgn

        ; --- sidev_z = nx*ry - ny*rx ---
        lda tidy_nx
        sta em_Q
        lda tidy_ry
        jsr elite_fmltu
        sta sa_a_mag
        lda tidy_nx_sgn
        eor tidy_ry_sgn
        and #$80
        sta sa_a_sgn

        lda tidy_ny
        sta em_Q
        lda tidy_rx
        jsr elite_fmltu
        sta sa_b_mag
        lda tidy_ny_sgn
        eor tidy_rx_sgn
        eor #$80
        and #$80
        sta sa_b_sgn

        jsr signed_add_sat
        sta tidy_sz
        stx tidy_sz_sgn

        ; --- Write sidev (offset 8..11), repacking signs ---
        ; The block above computed sidev = nosev x roofv, but our convention
        ; (matching set_orientation_from_yaw) is sidev = roofv x nosev, the
        ; opposite sign. Without this flip TIDY would mirror sidev every
        ; frame, oscillating the orient handedness and progressively breaking
        ; the rotation primitives (which read sidev to rotate ship-local +x).
        ldy #8
        lda tidy_sx
        sta (cur_orient_ptr),y
        iny
        lda tidy_sy
        sta (cur_orient_ptr),y
        iny
        lda tidy_sz
        sta (cur_orient_ptr),y
        iny

        lda tidy_sx_sgn
        eor #$80                        ; flip handedness: roofv x nosev
        and #$80
        sta tidy_packed
        lda tidy_sy_sgn
        eor #$80
        and #$80
        lsr                             ; bit 7 -> bit 6
        ora tidy_packed
        sta tidy_packed
        lda tidy_sz_sgn
        eor #$80
        and #$80
        lsr
        lsr                             ; bit 7 -> bit 5
        ora tidy_packed
        sta (cur_orient_ptr),y
        rts


tidy_nx:        .byte 0
tidy_ny:        .byte 0
tidy_nz:        .byte 0
tidy_nx_sgn:    .byte 0
tidy_ny_sgn:    .byte 0
tidy_nz_sgn:    .byte 0
tidy_rx:        .byte 0
tidy_ry:        .byte 0
tidy_rz:        .byte 0
tidy_rx_sgn:    .byte 0
tidy_ry_sgn:    .byte 0
tidy_rz_sgn:    .byte 0
tidy_sx:        .byte 0
tidy_sx_sgn:    .byte 0
tidy_sy:        .byte 0
tidy_sy_sgn:    .byte 0
tidy_sz:        .byte 0
tidy_sz_sgn:    .byte 0
tidy_packed:    .byte 0


;---------------------------------------------------------------------------------------
; normalize_orient_axis_inplace - rescale one of a ship's orientation vectors
; to unit length (so |v| ~ 255). Compensates for magnitude drift introduced
; by the small-angle rotation linearization in mveit_advance.
;
; Math:
;   sum = (x*x + y*y + z*z) / 256          (sum of squares via FMLTU)
;   |v| = sqrt(sum) * 16 (approximately, in our 0..255 unit-length convention)
;   new_a = a * 16 / sqrt(sum)             for each component a
;
; The HW divider returns the integer quotient at DIVOUT+4 (low byte) and
; DIVOUT+5 (high byte). For a heavily shrunk vector the quotient may overflow
; 8 bits, in which case we clamp the magnitude to 255.
;
; Inputs:  cur_orient_ptr -> 12-byte orientation block
;          A = byte offset of the axis to normalize (0=nosev, 4=roofv,
;          8=sidev). Sign byte at offset+3 is preserved.
; Outputs: that axis's three magnitude bytes mutated in place
;---------------------------------------------------------------------------------------
normalize_orient_axis_inplace:
        sta norm_offset
        tay
        lda (cur_orient_ptr),y
        sta norm_x
        iny
        lda (cur_orient_ptr),y
        sta norm_y
        iny
        lda (cur_orient_ptr),y
        sta norm_z

        ; sum_lo = x*x/256, then accumulate y*y/256 and z*z/256 with carry
        ; into sum_hi to keep the 16-bit total.
        lda norm_x
        sta em_Q
        jsr elite_fmltu                 ; A = x*x/256
        sta norm_sum_lo
        lda #0
        sta norm_sum_hi

        lda norm_y
        sta em_Q
        jsr elite_fmltu
        clc
        adc norm_sum_lo
        sta norm_sum_lo
        bcc _norm_no_y_carry
        inc norm_sum_hi
_norm_no_y_carry:

        lda norm_z
        sta em_Q
        jsr elite_fmltu
        clc
        adc norm_sum_lo
        sta norm_sum_lo
        bcc _norm_no_z_carry
        inc norm_sum_hi
_norm_no_z_carry:

        ; em_Q = sqrt(sum_hi:sum_lo)
        lda norm_sum_lo
        sta em_Q
        lda norm_sum_hi
        sta em_R
        jsr elite_ll5

        ; Skip if |v| = 0 (degenerate axis -- leave magnitudes alone).
        lda em_Q
        bne _norm_div_setup
        rts

_norm_div_setup:
        ; Set the divider's denominator to sqrt(sum). Each axis only updates
        ; MULTINA (the numerator), so the divisor stays put across all three
        ; divides.
        sta MULTINB
        lda #0
        sta MULTINB+1
        sta MULTINB+2
        sta MULTINB+3

        lda norm_x
        jsr _norm_divide
        sta norm_x

        lda norm_y
        jsr _norm_divide
        sta norm_y

        lda norm_z
        jsr _norm_divide
        sta norm_z

        ; Write back the three normalized magnitudes
        ldy norm_offset
        lda norm_x
        sta (cur_orient_ptr),y
        iny
        lda norm_y
        sta (cur_orient_ptr),y
        iny
        lda norm_z
        sta (cur_orient_ptr),y
        rts


_norm_divide:
        ; Input: A = component magnitude (0..255). Divisor preset in MULTINB.
        ; Output: A = component * 16 / divisor, clamped to 255 on overflow.
        sta norm_num_lo
        lda #0
        sta norm_num_hi

        ; Numerator = A << 4 (in (norm_num_lo, norm_num_hi))
        asl norm_num_lo
        rol norm_num_hi
        asl norm_num_lo
        rol norm_num_hi
        asl norm_num_lo
        rol norm_num_hi
        asl norm_num_lo
        rol norm_num_hi

        lda norm_num_lo
        sta MULTINA
        lda norm_num_hi
        sta MULTINA+1
        lda #0
        sta MULTINA+2
        sta MULTINA+3

_norm_div_wait:
        bit DIVBUSY
        bmi _norm_div_wait

        lda DIVOUT+5                    ; high byte of integer quotient
        beq _norm_div_ok
        lda #255                        ; overflow -> saturate magnitude
        rts
_norm_div_ok:
        lda DIVOUT+4
        rts


norm_offset:    .byte 0
norm_x:         .byte 0
norm_y:         .byte 0
norm_z:         .byte 0
norm_sum_lo:    .byte 0
norm_sum_hi:    .byte 0
norm_num_lo:    .byte 0
norm_num_hi:    .byte 0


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
; mveit_rotate_self_block - rotate a ship around its own axes, matching Elite's
; MVS5 title/ship-spin path rather than the camera-frame MVS4 path above.
;
; Inputs: cur_orient_ptr -> 12-byte orientation block
;         mveit_beta_*   -> self pitch  (mix roofv with nosev)
;         mveit_alpha_*  -> self roll   (mix roofv with sidev)
;
; The shared rotate_8bit_pair helper has the opposite positive sign convention
; to Elite's MVS5 formulas, so the sign is flipped before each set of pairs.
;---------------------------------------------------------------------------------------
mveit_rotate_self_block:
        ; --- self pitch: rotate (roofv_i, nosev_i) for x/y/z ---
        lda mveit_beta_mag
        beq _mrs_after_pitch
        sta rot_theta_mag
        lda mveit_beta_sgn
        eor #$80
        sta rot_theta_sgn
        lda #4                          ; first vector = roofv
        sta self_a_base
        lda #0                          ; second vector = nosev
        sta self_b_base
        jsr rotate_self_pair_x
        jsr rotate_self_pair_y
        jsr rotate_self_pair_z

_mrs_after_pitch:
        ; --- self roll: rotate (roofv_i, sidev_i) for x/y/z ---
        lda mveit_alpha_mag
        beq _mrs_done
        sta rot_theta_mag
        lda mveit_alpha_sgn
        eor #$80
        sta rot_theta_sgn
        lda #4                          ; first vector = roofv
        sta self_a_base
        lda #8                          ; second vector = sidev
        sta self_b_base
        jsr rotate_self_pair_x
        jsr rotate_self_pair_y
        jsr rotate_self_pair_z
_mrs_done:
        rts


rotate_self_pair_x:
        ; Load first vector's x component.
        lda self_a_base
        tay
        lda (cur_orient_ptr),y
        sta rot8_a_mag
        lda self_a_base
        clc
        adc #3
        tay
        lda (cur_orient_ptr),y
        and #$80
        sta rot8_a_sgn

        ; Load second vector's x component.
        lda self_b_base
        tay
        lda (cur_orient_ptr),y
        sta rot8_b_mag
        lda self_b_base
        clc
        adc #3
        tay
        lda (cur_orient_ptr),y
        and #$80
        sta rot8_b_sgn

        jsr rotate_8bit_pair

        ; Store first vector's x component and sign bit.
        lda self_a_base
        tay
        lda rot8_a_mag
        sta (cur_orient_ptr),y
        lda self_a_base
        clc
        adc #3
        tay
        lda (cur_orient_ptr),y
        and #$7F
        sta self_sign_tmp
        lda rot8_a_sgn
        and #$80
        ora self_sign_tmp
        sta (cur_orient_ptr),y

        ; Store second vector's x component and sign bit.
        lda self_b_base
        tay
        lda rot8_b_mag
        sta (cur_orient_ptr),y
        lda self_b_base
        clc
        adc #3
        tay
        lda (cur_orient_ptr),y
        and #$7F
        sta self_sign_tmp
        lda rot8_b_sgn
        and #$80
        ora self_sign_tmp
        sta (cur_orient_ptr),y
        rts


rotate_self_pair_y:
        ; Load first vector's y component.
        lda self_a_base
        clc
        adc #1
        tay
        lda (cur_orient_ptr),y
        sta rot8_a_mag
        lda self_a_base
        clc
        adc #3
        tay
        lda (cur_orient_ptr),y
        and #$40
        asl
        sta rot8_a_sgn

        ; Load second vector's y component.
        lda self_b_base
        clc
        adc #1
        tay
        lda (cur_orient_ptr),y
        sta rot8_b_mag
        lda self_b_base
        clc
        adc #3
        tay
        lda (cur_orient_ptr),y
        and #$40
        asl
        sta rot8_b_sgn

        jsr rotate_8bit_pair

        ; Store first vector's y component and sign bit.
        lda self_a_base
        clc
        adc #1
        tay
        lda rot8_a_mag
        sta (cur_orient_ptr),y
        lda self_a_base
        clc
        adc #3
        tay
        lda (cur_orient_ptr),y
        and #$BF
        sta self_sign_tmp
        lda rot8_a_sgn
        and #$80
        lsr
        ora self_sign_tmp
        sta (cur_orient_ptr),y

        ; Store second vector's y component and sign bit.
        lda self_b_base
        clc
        adc #1
        tay
        lda rot8_b_mag
        sta (cur_orient_ptr),y
        lda self_b_base
        clc
        adc #3
        tay
        lda (cur_orient_ptr),y
        and #$BF
        sta self_sign_tmp
        lda rot8_b_sgn
        and #$80
        lsr
        ora self_sign_tmp
        sta (cur_orient_ptr),y
        rts


rotate_self_pair_z:
        ; Load first vector's z component.
        lda self_a_base
        clc
        adc #2
        tay
        lda (cur_orient_ptr),y
        sta rot8_a_mag
        lda self_a_base
        clc
        adc #3
        tay
        lda (cur_orient_ptr),y
        and #$20
        asl
        asl
        sta rot8_a_sgn

        ; Load second vector's z component.
        lda self_b_base
        clc
        adc #2
        tay
        lda (cur_orient_ptr),y
        sta rot8_b_mag
        lda self_b_base
        clc
        adc #3
        tay
        lda (cur_orient_ptr),y
        and #$20
        asl
        asl
        sta rot8_b_sgn

        jsr rotate_8bit_pair

        ; Store first vector's z component and sign bit.
        lda self_a_base
        clc
        adc #2
        tay
        lda rot8_a_mag
        sta (cur_orient_ptr),y
        lda self_a_base
        clc
        adc #3
        tay
        lda (cur_orient_ptr),y
        and #$DF
        sta self_sign_tmp
        lda rot8_a_sgn
        and #$80
        lsr
        lsr
        ora self_sign_tmp
        sta (cur_orient_ptr),y

        ; Store second vector's z component and sign bit.
        lda self_b_base
        clc
        adc #2
        tay
        lda rot8_b_mag
        sta (cur_orient_ptr),y
        lda self_b_base
        clc
        adc #3
        tay
        lda (cur_orient_ptr),y
        and #$DF
        sta self_sign_tmp
        lda rot8_b_sgn
        and #$80
        lsr
        lsr
        ora self_sign_tmp
        sta (cur_orient_ptr),y
        rts


self_a_base:    .byte 0
self_b_base:    .byte 0
self_sign_tmp:  .byte 0


;---------------------------------------------------------------------------------------
; switch_view - Elite F1/F3/F5/F7 view change. A = target view (0=front,
; 1=right, 2=rear, 3=left). Computes delta = (target - cb_current_view) & 3
; CW steps and applies them; updates cb_current_view. No-op when delta == 0.
;
; Each CW step rotates every ship's position and orientation by 90deg around
; world Y so that what was on the right now lies in front. Mapping per step:
;   position:    (x, y, z) -> (-z, y,  x)
;   orient vec:  (vx,vy,vz) -> (-vz,vy, vx)
;
; Note V1: a ship that ends up behind the camera (negative z) after the
; rotation will be respawned by mveit_advance_*'s motion_z_valid_or_clamp on
; the next frame -- intentional placeholder rather than wrap-around.
;---------------------------------------------------------------------------------------
switch_view:
        sec
        sbc cb_current_view
        and #3
        beq _sv_done                    ; already in this view
        sta sv_steps
        lda cb_current_view
        clc
        adc sv_steps
        and #3
        sta cb_current_view
_sv_loop:
        jsr rotate_all_ships_90cw_step
        dec sv_steps
        bne _sv_loop
_sv_done:
        rts

sv_steps:        .byte 0


;---------------------------------------------------------------------------------------
; rotate_all_ships_90cw_step - apply one 90deg "right" step to every ship's
; position and orientation. Position rotates (x,y,z)->(-z,y,x); orientation
; vectors rotate the same way. Y component is unchanged throughout.
;---------------------------------------------------------------------------------------
rotate_all_ships_90cw_step:
        ; --- Cobra A position ---
        ;   tmp_x = wx; wx_lo = zdist_lo; wx_hi = zdist_hi; wx_sgn = z_sgn ^ $80
        ;   zdist_lo = tmp_x_lo; zdist_hi = tmp_x_hi; z_sgn = tmp_x_sgn
        ldx cb_a_wx_lo
        ldy cb_a_wx_hi
        lda cb_a_wx_sgn
        sta sv_tmp_sgn

        lda cb_zdist
        sta cb_a_wx_lo
        lda cb_zdist+1
        sta cb_a_wx_hi
        lda cb_a_z_sgn
        eor #$80
        sta cb_a_wx_sgn

        stx cb_zdist
        sty cb_zdist+1
        lda sv_tmp_sgn
        sta cb_a_z_sgn

        ; --- Cobra B position ---
        ldx cb_b_wx_lo
        ldy cb_b_wx_hi
        lda cb_b_wx_sgn
        sta sv_tmp_sgn

        lda cb_b_zdist
        sta cb_b_wx_lo
        lda cb_b_zdist+1
        sta cb_b_wx_hi
        lda cb_b_z_sgn
        eor #$80
        sta cb_b_wx_sgn

        stx cb_b_zdist
        sty cb_b_zdist+1
        lda sv_tmp_sgn
        sta cb_b_z_sgn

        ; --- Cobra A orientation ---
        lda #<cb_a_nosev
        sta orient_vec_ptr
        lda #>cb_a_nosev
        sta orient_vec_ptr+1
        jsr rotate_orient_block_90cw_step

        ; --- Cobra B orientation ---
        lda #<cb_b_nosev
        sta orient_vec_ptr
        lda #>cb_b_nosev
        sta orient_vec_ptr+1
        jsr rotate_orient_block_90cw_step
        rts

sv_tmp_sgn:      .byte 0


;---------------------------------------------------------------------------------------
; rotate_orient_block_90cw_step - rotate the 12-byte orient block at
; orient_vec_ptr (nosev, roofv, sidev) by one CW step around world Y.
; Each 4-byte vector (xmag, ymag, zmag, sgn_byte where bit7=sx, bit6=sy,
; bit5=sz) becomes:
;   new xmag = old zmag      new sgn_x (bit7) = NOT old sgn_z (bit5)
;   new ymag = old ymag      new sgn_y (bit6) = old sgn_y (bit6)
;   new zmag = old xmag      new sgn_z (bit5) = old sgn_x (bit7)
;---------------------------------------------------------------------------------------
rotate_orient_block_90cw_step:
        jsr _rob_rotate_one_vector      ; nosev
        clc
        lda orient_vec_ptr
        adc #4
        sta orient_vec_ptr
        bcc _rob_skip_a
        inc orient_vec_ptr+1
_rob_skip_a:
        jsr _rob_rotate_one_vector      ; roofv
        clc
        lda orient_vec_ptr
        adc #4
        sta orient_vec_ptr
        bcc _rob_skip_b
        inc orient_vec_ptr+1
_rob_skip_b:
        jsr _rob_rotate_one_vector      ; sidev
        rts

_rob_rotate_one_vector:
        ; Swap xmag <-> zmag (offsets 0 and 2).
        ldy #0
        lda (orient_vec_ptr),y
        pha
        ldy #2
        lda (orient_vec_ptr),y
        ldy #0
        sta (orient_vec_ptr),y
        pla
        ldy #2
        sta (orient_vec_ptr),y

        ; Recompute sgn byte: bit7 = NOT old bit5, bit6 = old bit6,
        ; bit5 = old bit7. Other bits cleared (vis distance is encoded
        ; into vertex sign bytes, not orient ones, so 0 is fine).
        ldy #3
        lda (orient_vec_ptr),y          ; old sgn byte
        sta sv_tmp_sgn                  ; cache it once

        ; new bit5 = old bit7 (sgn_x -> sgn_z): isolate, shift right 2.
        and #$80
        lsr
        lsr
        sta cb_tmp                      ; bit 5 set if old bit7 set

        ; preserve bit 6 (sgn_y)
        lda sv_tmp_sgn
        and #$40
        ora cb_tmp
        sta cb_tmp

        ; new bit7 = NOT old bit5: isolate bit5, shift left 2 to bit7,
        ; flip with EOR #$80 (after shift, 0 -> 80, 80 -> 00).
        lda sv_tmp_sgn
        and #$20
        asl
        asl
        eor #$80
        ora cb_tmp

        ldy #3
        sta (orient_vec_ptr),y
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
        ; Behind-camera ships keep whatever position the rotation in Step 2
        ; gave them -- their orientation still tumbles, but no speed-based z
        ; update applies. Step 2's pitch rotation will eventually bring them
        ; back to positive z if the player keeps pitching, so the compass
        ; dot can wrap around the ring instead of teleporting back to centre.
        lda cb_a_z_sgn
        bmi _mva_a_orient

        sec
        lda cb_zdist
        sbc player_speed
        sta cb_zdist
        lda cb_zdist+1
        sbc #0
        sta cb_zdist+1
        bcc _mva_a_respawn              ; underflow -> ship flew through us

        ; The previous COBRA_Z_MIN close-pass respawn used to fire here, but
        ; rotation in Step 2 naturally pulls z through small values as the
        ; ship orbits behind the player. Tripping a respawn there teleports
        ; the cobra back to Z_MAX before the compass dot can wrap, so the
        ; check is gone now -- only a real "flew through" underflow above
        ; or the Z_MAX clamp below intervene.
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
        ; --- Step 4: rotate orientation vectors by player alpha and beta ------
        lda #<cb_a_nosev
        sta orient_vec_ptr
        lda #>cb_a_nosev
        sta orient_vec_ptr+1
        jsr mveit_rotate_orient_block

        ; --- Step 5: ship A's own self-rotation (its own alpha/beta) ----------
        ; Save player rates so they're still in mveit_alpha/beta for the next
        ; ship's player rotation, then swap in A's self rates and rotate again.
        lda cb_a_self_alpha_mag
        ora cb_a_self_beta_mag
        beq _mva_a_no_self              ; both zero -> skip

        lda mveit_alpha_mag
        pha
        lda mveit_alpha_sgn
        pha
        lda mveit_beta_mag
        pha
        lda mveit_beta_sgn
        pha

        lda cb_a_self_alpha_mag
        sta mveit_alpha_mag
        lda cb_a_self_alpha_sgn
        sta mveit_alpha_sgn
        lda cb_a_self_beta_mag
        sta mveit_beta_mag
        lda cb_a_self_beta_sgn
        sta mveit_beta_sgn

        lda #<cb_a_nosev
        sta cur_orient_ptr
        lda #>cb_a_nosev
        sta cur_orient_ptr+1
        jsr mveit_rotate_self_block

        pla
        sta mveit_beta_sgn
        pla
        sta mveit_beta_mag
        pla
        sta mveit_alpha_sgn
        pla
        sta mveit_alpha_mag
_mva_a_no_self:
        rts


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
        ; Mirror mveit_advance_a: behind-camera ships keep their rotated
        ; position so the compass can show their direction continuously
        ; instead of triggering a respawn back to the front.
        lda cb_b_z_sgn
        bmi _mvb_orient

        sec
        lda cb_b_zdist
        sbc player_speed
        sta cb_b_zdist
        lda cb_b_zdist+1
        sbc #0
        sta cb_b_zdist+1
        bcc _mvb_respawn                ; underflow -> ship flew through us

        ; COBRA_Z_MIN close-pass respawn dropped here too -- see the comment
        ; in mveit_advance_a. Rotation in Step 2 pulls z through small
        ; values as the ship rotates behind the player, and tripping a
        ; respawn there breaks the compass wrap.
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
        jsr mveit_rotate_orient_block

        ; Ship B's own self-rotation (Elite INWK byte 29/30 equivalent).
        lda cb_b_self_alpha_mag
        ora cb_b_self_beta_mag
        beq _mvb_no_self

        lda mveit_alpha_mag
        pha
        lda mveit_alpha_sgn
        pha
        lda mveit_beta_mag
        pha
        lda mveit_beta_sgn
        pha

        lda cb_b_self_alpha_mag
        sta mveit_alpha_mag
        lda cb_b_self_alpha_sgn
        sta mveit_alpha_sgn
        lda cb_b_self_beta_mag
        sta mveit_beta_mag
        lda cb_b_self_beta_sgn
        sta mveit_beta_sgn

        lda #<cb_b_nosev
        sta cur_orient_ptr
        lda #>cb_b_nosev
        sta cur_orient_ptr+1
        jsr mveit_rotate_self_block

        pla
        sta mveit_beta_sgn
        pla
        sta mveit_beta_mag
        pla
        sta mveit_alpha_sgn
        pla
        sta mveit_alpha_mag
_mvb_no_self:
        rts


mveit_alpha_mag:  .byte 0
mveit_alpha_sgn:  .byte 0
mveit_beta_mag:   .byte 0
mveit_beta_sgn:   .byte 0
z_temp_lo:        .byte 0
z_temp_hi:        .byte 0
z_temp_sgn:       .byte 0



respawn_cobra_a:
        ; Spawn off-centre (mirroring B) so the chase AI has non-trivial
        ; geometry to act on from frame 1 instead of getting all-zero dot
        ; products and standing still.
        lda #COBRA_A_WX_LO
        sta cb_a_wx_lo
        lda #COBRA_A_WX_HI
        sta cb_a_wx_hi
        lda #COBRA_A_WX_SGN
        sta cb_a_wx_sgn
        lda #0
        sta cb_a_wy_lo
        sta cb_a_wy_hi
        sta cb_a_wy_sgn
        sta cb_a_z_sgn                  ; z is positive after respawn (in front)
        lda #<COBRA_Z_MAX
        sta cb_zdist
        lda #>COBRA_Z_MAX
        sta cb_zdist+1
        ; Yaw the orientation so A's nose roughly points at the player
        ; rather than along world +z.
        lda #<cb_a_nosev
        sta cur_orient_ptr
        lda #>cb_a_nosev
        sta cur_orient_ptr+1
        lda #COBRA_A_INIT_YAW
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



;---------------------------------------------------------------------------------------
; redraw_sp_bar - keep the dashboard's SP gauge in sync with player_speed.
; The dashboard pixels survive the partial clear, so we have to actively erase
; the bar before drawing the new width. Two filled rects: black at dashboard
; gauge width, then yellow/red scaled from SPEED_MAX to the same 50px span as
; the large right-panel bars.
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
        lda #DASH_RBAR_Y0
        sta rect_y
        lda #DASH_GAUGE_W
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

        ; Draw fill: yellow speed bar, width = player_speed * 50 / 40.
        ; Since SPEED_MAX is 40, this is exactly speed + speed/4.
        lda player_speed
        lsr
        lsr
        clc
        adc player_speed
        ; Saturate defensively in case SPEED_MAX changes later.
        cmp #DASH_GAUGE_W+1
        bcc _rsb_width_ok
        lda #DASH_GAUGE_W
_rsb_width_ok:
        sta rect_w
        lda #$00
        sta rect_w+1
        lda player_speed
        cmp #SPEED_MAX
        bcc _rsb_yellow
        lda #DASH_SP_FULL_COL
        bra _rsb_have_col
_rsb_yellow:
        lda #DASH_SP_COL
_rsb_have_col:
        sta rect_col
        sec
        jsr draw_rect
        pla
        sta bitmap_draw_bank
        rts


;---------------------------------------------------------------------------------------
; draw_rl_bar_base - static roll-rate gauge rails.
; redraw_rl_bar    - live roll-rate marker only.
;
; cb_roll_rate is signed -8..+8. Map that range to the 50px right-panel gauge:
; left roll puts the 2px marker at the left edge, no roll centres it, right
; roll puts it at the right edge.
;---------------------------------------------------------------------------------------
draw_rl_bar_base:
        lda bitmap_draw_bank
        pha
        lda #`CHAR_DATA
        sta bitmap_draw_bank

        ; Erase the RL gauge band.
        lda #<DASH_RBAR_X
        sta rect_x
        lda #>DASH_RBAR_X
        sta rect_x+1
        lda #DASH_RL_TOP
        sta rect_y
        lda #DASH_GAUGE_W
        sta rect_w
        lda #0
        sta rect_w+1
        lda #(DASH_RL_BOTTOM - DASH_RL_TOP + 1)
        sta rect_h
        lda #$00
        sta rect_col
        sta rect_grad
        sec
        jsr draw_rect

        ; Top rail.
        lda #<DASH_RBAR_X
        sta line_x0
        lda #>DASH_RBAR_X
        sta line_x0+1
        lda #<(DASH_RBAR_X + DASH_GAUGE_W - 1)
        sta line_x1
        lda #>(DASH_RBAR_X + DASH_GAUGE_W - 1)
        sta line_x1+1
        lda #DASH_RL_TOP
        sta line_y0
        sta line_y1
        lda #DASH_RC_COL
        sta line_col
        jsr draw_line

        ; Bottom rail with Elite-style notches.
        lda #DASH_RBAR_X
        sta dnl_xbase
        lda #DASH_RL_BOTTOM
        sta dnl_y
        jsr draw_notched_line

        pla
        sta bitmap_draw_bank
        rts

redraw_rl_bar:
        lda bitmap_draw_bank
        pha
        lda #`CHAR_DATA
        sta bitmap_draw_bank

        ; Erase previous 2px-wide moving marker without touching the static
        ; top rail or lower notched rail.
        lda #$00
        sta line_col
        lda rl_prev_marker_x_lo
        sta line_x0
        sta line_x1
        lda rl_prev_marker_x_hi
        sta line_x0+1
        sta line_x1+1
        lda #DASH_RL_MARK_TOP
        sta line_y0
        lda #DASH_RL_MARK_BOTTOM
        sta line_y1
        jsr draw_line
        clc
        lda rl_prev_marker_x_lo
        adc #1
        sta line_x0
        sta line_x1
        lda rl_prev_marker_x_hi
        adc #0
        sta line_x0+1
        sta line_x1+1
        lda #DASH_RL_MARK_TOP
        sta line_y0
        lda #DASH_RL_MARK_BOTTOM
        sta line_y1
        jsr draw_line

        ; Draw current marker.
        lda cb_roll_rate
        clc
        adc #8                          ; -8..+8 -> table index 0..16
        tax
        lda rl_marker_x_lo_tbl,x
        sta rl_marker_x_lo
        sta rl_prev_marker_x_lo
        sta line_x0
        sta line_x1
        lda rl_marker_x_hi_tbl,x
        sta rl_marker_x_hi
        sta rl_prev_marker_x_hi
        sta line_x0+1
        sta line_x1+1
        lda #DASH_RL_MARK_TOP
        sta line_y0
        lda #DASH_RL_MARK_BOTTOM
        sta line_y1
        lda #DASH_RC_COL
        sta line_col
        jsr draw_line

        clc
        lda rl_marker_x_lo
        adc #1
        sta line_x0
        sta line_x1
        lda rl_marker_x_hi
        adc #0
        sta line_x0+1
        sta line_x1+1
        lda #DASH_RL_MARK_TOP
        sta line_y0
        lda #DASH_RL_MARK_BOTTOM
        sta line_y1
        lda #DASH_RC_COL
        sta line_col
        jsr draw_line

        pla
        sta bitmap_draw_bank
        rts


;---------------------------------------------------------------------------------------
; draw_dc_bar_base - static pitch-rate gauge rails.
; redraw_dc_bar    - live pitch-rate marker only.
;
; cb_pitch_rate_hi is the signed beta used by MVEIT. Negative beta is the
; S/dive side of the control and moves the marker left; positive beta is the
; X/pull-up side and moves it right.
;---------------------------------------------------------------------------------------
draw_dc_bar_base:
        lda bitmap_draw_bank
        pha
        lda #`CHAR_DATA
        sta bitmap_draw_bank

        ; Erase the DC gauge band.
        lda #<DASH_RBAR_X
        sta rect_x
        lda #>DASH_RBAR_X
        sta rect_x+1
        lda #DASH_DC_TOP
        sta rect_y
        lda #DASH_GAUGE_W
        sta rect_w
        lda #0
        sta rect_w+1
        lda #(DASH_DC_BOTTOM - DASH_DC_TOP + 1)
        sta rect_h
        lda #$00
        sta rect_col
        sta rect_grad
        sec
        jsr draw_rect

        ; Top rail.
        lda #<DASH_RBAR_X
        sta line_x0
        lda #>DASH_RBAR_X
        sta line_x0+1
        lda #<(DASH_RBAR_X + DASH_GAUGE_W - 1)
        sta line_x1
        lda #>(DASH_RBAR_X + DASH_GAUGE_W - 1)
        sta line_x1+1
        lda #DASH_DC_TOP
        sta line_y0
        sta line_y1
        lda #DASH_RC_COL
        sta line_col
        jsr draw_line

        ; Bottom rail with Elite-style notches.
        lda #DASH_RBAR_X
        sta dnl_xbase
        lda #DASH_DC_BOTTOM
        sta dnl_y
        jsr draw_notched_line

        pla
        sta bitmap_draw_bank
        rts

redraw_dc_bar:
        lda bitmap_draw_bank
        pha
        lda #`CHAR_DATA
        sta bitmap_draw_bank

        ; Erase previous 2px marker, preserving the static rails.
        lda #$00
        sta line_col
        lda dc_prev_marker_x_lo
        sta line_x0
        sta line_x1
        lda dc_prev_marker_x_hi
        sta line_x0+1
        sta line_x1+1
        lda #DASH_DC_MARK_TOP
        sta line_y0
        lda #DASH_DC_MARK_BOTTOM
        sta line_y1
        jsr draw_line
        clc
        lda dc_prev_marker_x_lo
        adc #1
        sta line_x0
        sta line_x1
        lda dc_prev_marker_x_hi
        adc #0
        sta line_x0+1
        sta line_x1+1
        lda #DASH_DC_MARK_TOP
        sta line_y0
        lda #DASH_DC_MARK_BOTTOM
        sta line_y1
        jsr draw_line

        ; Map beta high byte to the same 17 marker positions as RL.
        lda cb_pitch_rate_hi
        bmi _rdc_negative
        cmp #13
        bcc _rdc_pos_ok
        lda #12
_rdc_pos_ok:
        tax
        lda dc_pitch_pos_idx_tbl,x
        bra _rdc_have_idx

_rdc_negative:
        eor #$FF
        clc
        adc #1
        cmp #14
        bcc _rdc_neg_ok
        lda #13
_rdc_neg_ok:
        tax
        lda dc_pitch_neg_idx_tbl,x

_rdc_have_idx:
        tax
        lda rl_marker_x_lo_tbl,x
        sta rl_marker_x_lo
        sta dc_prev_marker_x_lo
        sta line_x0
        sta line_x1
        lda rl_marker_x_hi_tbl,x
        sta rl_marker_x_hi
        sta dc_prev_marker_x_hi
        sta line_x0+1
        sta line_x1+1
        lda #DASH_DC_MARK_TOP
        sta line_y0
        lda #DASH_DC_MARK_BOTTOM
        sta line_y1
        lda #DASH_RC_COL
        sta line_col
        jsr draw_line

        clc
        lda rl_marker_x_lo
        adc #1
        sta line_x0
        sta line_x1
        lda rl_marker_x_hi
        adc #0
        sta line_x0+1
        sta line_x1+1
        lda #DASH_DC_MARK_TOP
        sta line_y0
        lda #DASH_DC_MARK_BOTTOM
        sta line_y1
        lda #DASH_RC_COL
        sta line_col
        jsr draw_line

        pla
        sta bitmap_draw_bank
        rts

dc_pitch_pos_idx_tbl:
        .byte 8, 9, 9, 10, 11, 11, 12, 13, 13, 14, 15, 15, 16
dc_pitch_neg_idx_tbl:
        .byte 8, 7, 7, 6, 6, 5, 4, 4, 3, 2, 2, 1, 1, 0

rl_marker_x_lo_tbl:
        .byte <(DASH_RBAR_X+0),  <(DASH_RBAR_X+3),  <(DASH_RBAR_X+6)
        .byte <(DASH_RBAR_X+9),  <(DASH_RBAR_X+12), <(DASH_RBAR_X+15)
        .byte <(DASH_RBAR_X+18), <(DASH_RBAR_X+21), <(DASH_RBAR_X+24)
        .byte <(DASH_RBAR_X+27), <(DASH_RBAR_X+30), <(DASH_RBAR_X+33)
        .byte <(DASH_RBAR_X+36), <(DASH_RBAR_X+39), <(DASH_RBAR_X+42)
        .byte <(DASH_RBAR_X+45), <(DASH_RBAR_X+48)
rl_marker_x_hi_tbl:
        .byte >(DASH_RBAR_X+0),  >(DASH_RBAR_X+3),  >(DASH_RBAR_X+6)
        .byte >(DASH_RBAR_X+9),  >(DASH_RBAR_X+12), >(DASH_RBAR_X+15)
        .byte >(DASH_RBAR_X+18), >(DASH_RBAR_X+21), >(DASH_RBAR_X+24)
        .byte >(DASH_RBAR_X+27), >(DASH_RBAR_X+30), >(DASH_RBAR_X+33)
        .byte >(DASH_RBAR_X+36), >(DASH_RBAR_X+39), >(DASH_RBAR_X+42)
        .byte >(DASH_RBAR_X+45), >(DASH_RBAR_X+48)
rl_marker_x_lo: .byte 0
rl_marker_x_hi: .byte 0
rl_prev_marker_x_lo: .byte <(DASH_RBAR_X+24)
rl_prev_marker_x_hi: .byte >(DASH_RBAR_X+24)
dc_prev_marker_x_lo: .byte <(DASH_RBAR_X+24)
dc_prev_marker_x_hi: .byte >(DASH_RBAR_X+24)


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
ac_kbd_row2:         .byte 0
ac_kbd_row5:         .byte 0
ac_kbd_row7:         .byte 0
ac_speed_tick:       .byte 0
ac_roll_tick:        .byte 0
ac_pitch_tick:       .byte 0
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
tgt_wz_sgn:          .byte 0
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

; Per-ship self-rotation rates (Elite INWK byte 29/30 equivalent: each ship
; has its own roll and pitch counters that are applied to its orientation
; vectors every frame in addition to the player's view rotation). Stored in
; sign-magnitude so they can be plugged straight into mveit_alpha/beta for
; mveit_rotate_orient_block. Set to 0 for a static ship.
cb_a_self_alpha_mag: .byte 0
cb_a_self_alpha_sgn: .byte 0
cb_a_self_beta_mag:  .byte 0
cb_a_self_beta_sgn:  .byte 0
cb_b_self_alpha_mag: .byte 0
cb_b_self_alpha_sgn: .byte 0
cb_b_self_beta_mag:  .byte 0
cb_b_self_beta_sgn:  .byte 0

; Per-ship blueprint pointer. Each ship picks any blueprint we've loaded
; from SHIPS.bin; setup_blueprint_state then derives vertex/edge/face
; addresses and counts at render time from the blueprint header bytes.
cb_a_blueprint_ptr:  .word 0
cb_b_blueprint_ptr:  .word 0

; Current view direction (Elite F1/F3/F5/F7). 0=front, 1=right (90 CW),
; 2=rear (180), 3=left (270 CW). switch_view rotates every ship's position
; and orientation by N*90 around the world Y axis to match.
cb_current_view:     .byte 0

; Active ship's blueprint render state, computed by setup_blueprint_state
; at the start of draw_cobra_at from cur_blueprint_ptr's header bytes.
cur_vertices_lo:     .byte 0
cur_vertices_hi:     .byte 0
cur_edges_lo:        .byte 0
cur_edges_hi:        .byte 0
cur_faces_lo:        .byte 0
cur_faces_hi:        .byte 0
cur_num_verts:       .byte 0
cur_num_edges:       .byte 0
cur_num_faces:       .byte 0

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
DASH_FRAME_COL  = $07                   ; yellow, matching the cockpit rim
DASH_BAR_COL    = $0d                   ; light green (notched dividers)
DASH_LLBL_COL   = $03                   ; cyan (left panel labels)
DASH_LBL_COL    = $01                   ; white (right panel labels)
DASH_SHIELD_COL = $04                   ; purple FS/AS shield bars
DASH_FUEL_COL   = $09                   ; brown FU/CT/LT bars
DASH_AL_COL     = $0d                   ; light green altitude bar
DASH_SP_COL     = $07                   ; yellow speed bar below max
DASH_SP_FULL_COL = $02                  ; red speed bar at full speed
DASH_RC_COL     = $0d                   ; green roll/climb tick bars
DASH_E_COL      = $04                   ; purple energy banks 1..4
DASH_SCAN_COL   = $09                   ; maroon/brown scanner oval
COCKPIT_BORDER_COL = $07                ; yellow, matching the C64 cockpit rim

; Bars: 6 (left) at rows 18..23, 7 (right) at rows 18..24, 8px spacing
; starting at y=146 (centered in those label rows). Each bar 4px tall.
DASH_BAR_Y0     = 146
DASH_BAR_DY     = 8
DASH_BAR_H      = 4
DASH_GAUGE_W    = 50                    ; full-width gauge bar length
DASH_RBAR_Y0    = DASH_BAR_Y0
DASH_RL_TOP     = DASH_RBAR_Y0 + DASH_BAR_DY - 3
DASH_RL_BOTTOM  = DASH_RBAR_Y0 + DASH_BAR_DY + DASH_BAR_H + 1
DASH_RL_MARK_TOP    = DASH_RL_TOP + 1
DASH_RL_MARK_BOTTOM = DASH_RL_BOTTOM - 3
DASH_DC_TOP     = DASH_RBAR_Y0 + (DASH_BAR_DY * 2) - 3
DASH_DC_BOTTOM  = DASH_RBAR_Y0 + (DASH_BAR_DY * 2) + DASH_BAR_H + 1
DASH_DC_MARK_TOP    = DASH_DC_TOP + 1
DASH_DC_MARK_BOTTOM = DASH_DC_BOTTOM - 3
; Left bars start AFTER the 2-char col-1/2 label; right bars start at the
; near edge of the right panel and end JUST BEFORE the col-37 label.
DASH_LBAR_X     = 24                    ; col 3 -- past the 2-char left label
DASH_RBAR_X     = 244                   ; col 30 -- 4px past DASH_RDIV


;---------------------------------------------------------------------------------------
; dashboard_setup_labels - call once, before animate_cobra. Walks dash_label_table
; (4 bytes per entry: ptr_lo, ptr_hi, row, col) and renders each via
; draw_petscii_string. Labels go into screen RAM so they outlive clear_bitmap.
;
; The first 6 entries are the left panel, the next 7 are the right panel,
; and the final entry is the scanner title.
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
        ; FS, AS (entries 0..1) -> white shield labels; FU..AL (2..5) ->
        ; cyan; right panel (6..12) -> white; scanner title -> cyan.
        cpx #4*13
        beq _dsl_scanner_title
        cpx #4*2
        bcc _dsl_white
        cpx #4*6
        bcs _dsl_white
        lda #DASH_LLBL_COL
        bra _dsl_have_color
_dsl_scanner_title:
        lda #DASH_LLBL_COL
        bra _dsl_have_color
_dsl_white:
        lda #DASH_LBL_COL
_dsl_have_color:
        sta str_color
        stx _dsl_idx
        jsr draw_petscii_string
        ldx _dsl_idx
        txa
        clc
        adc #4
        tax
        cpx #4*14                       ; 6 left + 7 right + scanner title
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
        jsr _dd_dividers
        jsr draw_rl_bar_base
        jsr draw_dc_bar_base
        jsr redraw_rl_bar
        jsr redraw_dc_bar
        jsr draw_scanner_background
        jsr draw_compass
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
        lda dash_left_colors,x          ; per-slot colour (purple / brown / green)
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
        adc #DASH_RBAR_Y0               ; right panel sits one row higher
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
        lda dash_right_colors,x         ; per-slot colour (yellow / green / purple)
        sta rect_col
        lda #0
        sta rect_grad
        sec
        jsr draw_rect

        ldx dd_idx
        inx
        cpx #7                          ; SP, RL, DC, 1, 2, 3, 4
        bne _ddr_loop
        rts


;---------------------------------------------------------------------------------------
; _dd_dividers - green inter-gauge separators on both panels.
;
; Left panel (rows 18..23: FS, AS, FU, CT, LT, AL): plain lines under FS
; and AS (the shield gauges, where the original Elite has no tick marks),
; notched lines under FU, CT, LT, AL. Dividers run at y = 151, 159, 167,
; 175, 183, 191.
;
; Right panel: notched divider at y=167 under SP/RL/DC (boundary between
; the navigation gauges and the energy banks), plus plain horizontal lines
; at y = 175, 183, 191 between banks 1, 2, 3. (No line under bank 4 -- the
; cockpit rim at y=199 closes the panel.)
;
; Each notched divider = 50 px horizontal stroke + 7 vertical tick marks
; (2 px tall, every 8 px) popping up above the stroke.
;---------------------------------------------------------------------------------------
_dd_dividers:
        ; Left panel: plain lines under FS (y=151) and AS (y=159), notched
        ; under FU/CT/LT/AL (y=167..191). Use the stack to save X across the
        ; JSR -- draw_notched_line uses dnl_idx as its own inner-loop
        ; counter, so we can't share that scratch.
        DD_HLINE DASH_LBAR_X, DASH_LBAR_X+49, 151, DASH_BAR_COL
        DD_HLINE DASH_LBAR_X, DASH_LBAR_X+49, 159, DASH_BAR_COL

        lda #DASH_LBAR_X
        sta dnl_xbase
        ldx #2                          ; start at FU (skip FS, AS)
_dd_left_loop:
        txa
        asl
        asl
        asl                             ; idx * 8
        clc
        adc #(DASH_BAR_Y0 + DASH_BAR_H + 1)  ; FS row offset = 151
        sta dnl_y
        phx
        jsr draw_notched_line
        plx
        inx
        cpx #6
        bne _dd_left_loop

        ; Right panel: one notched line at y=167, three plain at 175/183/191.
        lda #DASH_RBAR_X
        sta dnl_xbase
        lda #167
        sta dnl_y
        jsr draw_notched_line
        DD_HLINE DASH_RBAR_X, DASH_RBAR_X+49, 175, DASH_BAR_COL
        DD_HLINE DASH_RBAR_X, DASH_RBAR_X+49, 183, DASH_BAR_COL
        DD_HLINE DASH_RBAR_X, DASH_RBAR_X+49, 191, DASH_BAR_COL
        rts


;---------------------------------------------------------------------------------------
; draw_notched_line - 50px horizontal line at (dnl_xbase, dnl_y) plus seven
; 2px-tall tick marks popping up above it every 8 pixels. Used by both the
; left and right panel dividers.
;---------------------------------------------------------------------------------------
draw_notched_line:
        ; Horizontal stroke from xbase to xbase+49 at y. xbase reaches 244
        ; on the right panel, so xbase+49 = 293 overflows a byte -- carry
        ; from the adc has to land in the high byte, otherwise the line
        ; wraps around and draws across the scanner.
        lda dnl_xbase
        sta line_x0
        lda #0
        sta line_x0+1
        clc
        lda dnl_xbase
        adc #49
        sta line_x1
        lda #0
        adc #0
        sta line_x1+1
        lda dnl_y
        sta line_y0
        sta line_y1
        lda #DASH_BAR_COL
        sta line_col
        jsr draw_line

        ; Seven tick marks: vertical line from y-2 to y at x = xbase + idx*8.
        ldx #0
_dnl_loop:
        stx dnl_idx
        txa
        asl
        asl
        asl                             ; idx * 8
        clc
        adc dnl_xbase
        sta line_x0
        sta line_x1
        lda #0
        adc #0                          ; propagate carry into high byte
        sta line_x0+1
        sta line_x1+1
        sec
        lda dnl_y
        sbc #2
        sta line_y0
        lda dnl_y
        sta line_y1
        lda #DASH_BAR_COL
        sta line_col
        jsr draw_line
        ldx dnl_idx
        inx
        cpx #7
        bne _dnl_loop
        rts

dnl_xbase: .byte 0
dnl_y:     .byte 0
dnl_idx:   .byte 0


draw_scanner_background:
        ; Incremental scanner baseline: one 1px-wide maroon oval. The ELITE
        ; label is screen-RAM text and is drawn once by dashboard_setup_labels.
        lda #<160
        sta elip_cx
        lda #>160
        sta elip_cx+1
        lda #169
        sta elip_cy
        lda #66
        sta elip_rx
        lda #22
        sta elip_ry
        lda #DASH_SCAN_COL
        sta elip_col
        lda #0
        sta elip_grad
        clc
        jsr draw_ellipse

        ; Horizontal range lines: centre line plus halfway splits for the
        ; upper and lower halves. All use 2px-on / 2px-off dots.
        lda #DASH_SCAN_COL
        sta line_col
        lda #96
        sta scan_dash_x0
        lda #225
        sta scan_dash_x1
        lda #170
        sta scan_dash_y
        jsr scanner_dotted_hline

        lda #108
        sta scan_dash_x0
        lda #213
        sta scan_dash_x1
        lda #158
        sta scan_dash_y
        jsr scanner_dotted_hline

        lda #108
        sta scan_dash_x0
        lda #213
        sta scan_dash_x1
        lda #182
        sta scan_dash_y
        jsr scanner_dotted_hline

        lda #160
        sta scan_dash_vx
        lda #148
        sta scan_dash_y0
        lda #190
        sta scan_dash_y1
        jsr scanner_dotted_vline

        jsr scanner_draw_side_slices
        jsr scanner_draw_forward_lines

        ; "Me" indicator at scanner centre: two pixels left/right and two up.
        DD_HLINE 158, 162, 170, DASH_FRAME_COL
        DD_VLINE 160, 168, 170, DASH_FRAME_COL
        rts


scanner_dotted_hline:
        lda scan_dash_x0
        sta scan_dash_x
_sdh_loop:
        lda scan_dash_x
        cmp scan_dash_x1
        bcs _sdh_done
        sta line_x0
        lda #0
        sta line_x0+1
        clc
        lda scan_dash_x
        adc #1
        sta line_x1
        lda #0
        adc #0
        sta line_x1+1
        lda scan_dash_y
        sta line_y0
        sta line_y1
        jsr draw_line
        clc
        lda scan_dash_x
        adc #4
        sta scan_dash_x
        bra _sdh_loop
_sdh_done:
        rts


scanner_dotted_vline:
        lda scan_dash_y0
        sta scan_dash_ycur
_sdv_loop:
        lda scan_dash_ycur
        cmp scan_dash_y1
        bcs _sdv_done
        lda scan_dash_vx
        sta line_x0
        sta line_x1
        lda #0
        sta line_x0+1
        sta line_x1+1
        lda scan_dash_ycur
        sta line_y0
        clc
        adc #1
        sta line_y1
        jsr draw_line
        clc
        lda scan_dash_ycur
        adc #4
        sta scan_dash_ycur
        bra _sdv_loop
_sdv_done:
        rts


scanner_draw_side_slices:
        ldx #0
_sdsl_loop:
        lda scanner_side_slice_pts,x
        cmp #$ff
        beq _sdsl_done
        sta line_x0
        lda #0
        sta line_x0+1
        inx
        lda scanner_side_slice_pts,x
        sta line_y0
        inx
        stx scan_dash_idx

        clc
        lda line_x0
        adc #1
        sta line_x1
        lda #0
        adc #0
        sta line_x1+1
        lda line_y0
        sta line_y1
        jsr draw_line

        ldx scan_dash_idx
        bra _sdsl_loop
_sdsl_done:
        rts


scanner_draw_forward_lines:
        lda #DASH_BAR_COL
        sta line_col
        ldx #0
_sdfl_loop:
        lda scanner_forward_line_pts,x
        cmp #$ff
        beq _sdfl_done
        sta line_x0
        lda #0
        sta line_x0+1
        inx
        lda scanner_forward_line_pts,x
        sta line_y0
        inx
        stx scan_dash_idx

        clc
        lda line_x0
        adc #1
        sta line_x1
        lda #0
        adc #0
        sta line_x1+1
        lda line_y0
        sta line_y1
        jsr draw_line

        ldx scan_dash_idx
        bra _sdfl_loop
_sdfl_done:
        lda #DASH_SCAN_COL
        sta line_col
        rts

scan_dash_x0: .byte 0
scan_dash_x1: .byte 0
scan_dash_y:  .byte 0
scan_dash_x:  .byte 0
scan_dash_vx:   .byte 0
scan_dash_y0:   .byte 0
scan_dash_y1:   .byte 0
scan_dash_ycur: .byte 0
scan_dash_idx:  .byte 0


;---------------------------------------------------------------------------------------
; Compass: yellow ring at the top of the centre panel (above the scanner)
; with a small dot whose offset from centre points at the active target.
;
; Ported from Elite's COMPAS / SP2 / DOT routines:
;   * dot_x = COMPASS_CX + cam_x_hi / 2     (truncated to fit inside ring)
;   * dot_y = COMPASS_CY - cam_y_hi / 2     (screen y inverted vs camera y)
;   * yellow 2x2 dot when cobra is in front (cam_z_sgn = 0)
;   * green  2x1 dot when cobra is behind   (cam_z_sgn bit 7 set)
;
; Drawn each frame from scanner_update so the ring stays clean even when
; the dot's bounding rect nicks its inner edge -- same idea as the per-frame
; draw_scanner_background that repairs the radar oval.
;---------------------------------------------------------------------------------------
; Compass tucks into the upper-right corner of the centre panel like the
; C64 dashboard. Right edge sits 1px inside the yellow centre/right divider
; at DASH_RDIV=240, so the ring is "right against" the rim.
COMPASS_CX = 229
COMPASS_CY = 151
COMPASS_R  = 10

draw_compass:
        ; --- Erase last frame's dot (2x2 black) ---
        ; The ring's outline gets repainted right after this; only the
        ; INTERIOR pixels of the previous dot survive a ring redraw, so we
        ; have to clear them explicitly or the dot leaves a yellow trail
        ; whenever it moves.
        lda #$00
        sta line_col
        lda dco_prev_dot_x
        sta line_x0
        clc
        adc #1
        sta line_x1
        lda #0
        sta line_x0+1
        sta line_x1+1
        lda dco_prev_dot_y
        sta line_y0
        sta line_y1
        jsr draw_line
        lda dco_prev_dot_y
        clc
        adc #1
        sta line_y0
        sta line_y1
        lda dco_prev_dot_x
        sta line_x0
        clc
        adc #1
        sta line_x1
        lda #0
        sta line_x0+1
        sta line_x1+1
        jsr draw_line

        ; --- Yellow ring (always redrawn so the moving dot can't erode it) ---
        lda #<COMPASS_CX
        sta elip_cx
        lda #>COMPASS_CX
        sta elip_cx+1
        lda #COMPASS_CY
        sta elip_cy
        lda #COMPASS_R
        sta elip_rx
        sta elip_ry
        lda #DASH_FRAME_COL
        sta elip_col
        lda #0
        sta elip_grad
        clc
        jsr draw_ellipse

        ; --- Dot offset from cobra A's camera-frame high bytes ---
        ; Clamp |cam_x_hi| to (R-2)*2 = 16 so dot/2 stays in -8..+8; that
        ; keeps the 2-pixel dot fully inside a radius-10 ring with a 1px
        ; margin around it.
        lda cb_a_cam_x_hi
        cmp #17
        bcc _dco_x_clamp_done
        lda #16
_dco_x_clamp_done:
        lsr
        sta dco_dx
        bit cb_a_cam_x_sgn
        bmi _dco_x_neg
        clc
        lda #COMPASS_CX
        adc dco_dx
        sta dco_dot_x
        bra _dco_y

_dco_x_neg:
        sec
        lda #COMPASS_CX
        sbc dco_dx
        sta dco_dot_x

_dco_y:
        lda cb_a_cam_y_hi
        cmp #17
        bcc _dco_y_clamp_done
        lda #16
_dco_y_clamp_done:
        lsr
        sta dco_dy
        ; cam_y positive (target above us) -> dot above compass centre,
        ; which is a smaller screen y. cam_y negative -> dot below centre.
        bit cb_a_cam_y_sgn
        bmi _dco_y_neg
        sec
        lda #COMPASS_CY
        sbc dco_dy
        sta dco_dot_y
        bra _dco_pick_colour

_dco_y_neg:
        clc
        lda #COMPASS_CY
        adc dco_dy
        sta dco_dot_y

_dco_pick_colour:
        ; Yellow when cobra is in front of us, green when behind.
        bit cb_a_cam_z_sgn
        bmi _dco_green
        lda #DASH_FRAME_COL              ; yellow
        bra _dco_draw_top
_dco_green:
        lda #DASH_BAR_COL                ; light green

_dco_draw_top:
        sta line_col
        ; Top row of the dot (always drawn).
        lda dco_dot_x
        sta line_x0
        clc
        adc #1
        sta line_x1
        lda #0
        sta line_x0+1
        sta line_x1+1
        lda dco_dot_y
        sta line_y0
        sta line_y1
        jsr draw_line

        ; Second row only for the yellow (in-front) dot.
        bit cb_a_cam_z_sgn
        bmi _dco_done
        lda dco_dot_y
        clc
        adc #1
        sta line_y0
        sta line_y1
        lda dco_dot_x
        sta line_x0
        clc
        adc #1
        sta line_x1
        lda #0
        sta line_x0+1
        sta line_x1+1
        jsr draw_line
_dco_done:
        ; Remember this frame's position so the next frame can erase it.
        lda dco_dot_x
        sta dco_prev_dot_x
        lda dco_dot_y
        sta dco_prev_dot_y
        rts

dco_dx:        .byte 0
dco_dy:        .byte 0
dco_dot_x:     .byte 0
dco_dot_y:     .byte 0
; Initialised to compass centre so the very first erase paints harmlessly
; over the spot where the new dot is about to land.
dco_prev_dot_x: .byte COMPASS_CX
dco_prev_dot_y: .byte COMPASS_CY

scanner_side_slice_pts:
        ; Full perspective side slices, mirrored. Each side is a straight
        ; diagonal at the 8/4 o'clock angle from the top arc to the main oval.
        ; Dashes are every other scanline for a one-row gap.
        .byte 138,150, 136,152, 135,154, 133,156, 132,158
        .byte 130,160, 129,162, 127,164, 126,166, 124,168
        .byte 123,170, 121,172, 120,174, 118,176, 117,178
        .byte 115,180, 114,182, 112,184
        .byte 182,150, 184,152, 185,154, 187,156, 188,158
        .byte 190,160, 191,162, 193,164, 194,166, 196,168
        .byte 197,170, 199,172, 200,174, 202,176, 203,178
        .byte 205,180, 206,182, 208,184
        .byte $ff

scanner_forward_line_pts:
        ; Forward radar wedge: green dotted sight lines from scanner centre
        ; to the top endpoints of the 8/4 o'clock perspective slices.
        .byte 160,170, 158,168, 156,166, 153,164, 151,162
        .byte 149,160, 147,158, 144,156, 142,154, 140,152, 138,150
        .byte 160,170, 162,168, 164,166, 167,164, 169,162
        .byte 171,160, 173,158, 176,156, 178,154, 180,152, 182,150
        .byte $ff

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
        ; Repair the scanner oval where last frame's sticks may have nicked it.
        ; This is cheap enough to do every frame and avoids any per-stick
        ; column-saving bookkeeping.
        jsr draw_scanner_background
        jsr draw_compass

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


; Static gauge fill levels (px width 0..50). FS/AS healthy, FU mid, CT/LT cool,
; AL mid. Right panel: SP starts at 0 (overwritten by redraw_sp_bar each
; in-game frame), RL/DC are zero-centred indicators, energy banks 1..4 nearly
; full.
dash_left_levels:   .byte 50, 50, 36, 12,  8, 30      ; FS AS FU CT LT AL
dash_right_levels:  .byte  0,  0,  0, 50, 50, 50, 48  ; SP RL DC 1 2 3 4

; Per-slot colour: left panel is purple shields / brown fuel-temp /
; green altitude. Right panel is yellow speed / green roll-climb /
; purple energy banks.
dash_left_colors:   .byte DASH_SHIELD_COL, DASH_SHIELD_COL, DASH_FUEL_COL, DASH_FUEL_COL, DASH_FUEL_COL, DASH_AL_COL
dash_right_colors:  .byte DASH_SP_COL, DASH_RC_COL, DASH_RC_COL, DASH_E_COL, DASH_E_COL, DASH_E_COL, DASH_E_COL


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
e1_lbl: .text "1", $00
e2_lbl: .text "2", $00
e3_lbl: .text "3", $00
e4_lbl: .text "4", $00
elite_dash_lbl: .text "ELITE", $00

DASH_RLBL_COL   = 37                    ; right-panel label column (x = 296)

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
        ; right column at col 37 (x=296) -- labels sit AFTER the bars,
        ; pushed close to the rim like Elite's right-side dashboard. Rows
        ; 18..24 leave the dashboard divider clear at the top; the 7th
        ; bank "4" rides the bottom border.
        .word sp_lbl
        .byte 18, DASH_RLBL_COL
        .word rl_lbl
        .byte 19, DASH_RLBL_COL
        .word dc_lbl
        .byte 20, DASH_RLBL_COL
        .word e1_lbl
        .byte 21, DASH_RLBL_COL
        .word e2_lbl
        .byte 22, DASH_RLBL_COL
        .word e3_lbl
        .byte 23, DASH_RLBL_COL
        .word e4_lbl
        .byte 24, DASH_RLBL_COL
        ; scanner title centred under the dish
        .word elite_dash_lbl
        .byte 24, 18


;---------------------------------------------------------------------------------------
; draw_cobra - static front-on view (yaw=0). Kept as a thin wrapper so existing
; call sites and any future "show me the Cobra still" demos still work.
;---------------------------------------------------------------------------------------
draw_cobra:
        ; Static-view distance: park the ship at the mid value.
        lda #<COBRA_Z_MID
        sta cb_zdist
        lda #>COBRA_Z_MID
        sta cb_zdist+1
        lda #0
        sta cb_a_z_sgn
        ; Pick the Cobra Mk III blueprint for the static view.
        lda #<cobra_blueprint
        sta cur_blueprint_ptr
        lda #>cobra_blueprint
        sta cur_blueprint_ptr+1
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
        sta tgt_wz_sgn                  ; static-view wrapper: ship in front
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

; Camera-space vertices mirror the projected arrays above. They let the edge
; walker do true near-plane clipping when just one endpoint is unsafe.
vertex_cam_x_lo:     .fill 28, 0
vertex_cam_x_hi:     .fill 28, 0
vertex_cam_x_sgn:    .fill 28, 0
vertex_cam_y_lo:     .fill 28, 0
vertex_cam_y_hi:     .fill 28, 0
vertex_cam_y_sgn:    .fill 28, 0
vertex_cam_z_lo:     .fill 28, 0
vertex_cam_z_hi:     .fill 28, 0
vertex_cam_z_sgn:    .fill 28, 0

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


;---------------------------------------------------------------------------------------
; Sidewinder blueprint (218 bytes from SHIPS.bin offset 3595).
;   bytes   0..19   header (per-ship counts and offsets in here)
;   15 vertices, 20 edges, 7 faces
;---------------------------------------------------------------------------------------
sidewinder_blueprint:
        .binary "../target/SHIPS.bin", 3595, 218
