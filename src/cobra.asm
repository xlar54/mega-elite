;=======================================================================================
; cobra.asm - Cobra Mk III rotating wireframe with back-face culling.
;
; Cherry-picks the Cobra Mk III blueprint from SHIPS.bin (offset 2243, 392 bytes
; -- 20-byte header + 28 vertices + 38 edges + 13 faces) and renders it as a
; rotating wireframe.
;
; Pipeline (per frame, given a yaw angle):
;   1. Look up sin/cos for the angle (full 0..2pi via SNE[0..31] + sign flip).
;   2. compute_face_visibility:  for each of 13 faces, rotate the normal by yaw
;      and keep only the rotated z-sign. Negative z = normal points toward camera
;      = face is visible. Store as face_visible[i] in {0, 1}.
;   3. For each of 28 vertices: rotate_vertex_yaw, then project_rotated to screen.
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

cb_sin_mag    = $B0                     ; sin(yaw): 0..255 magnitude
cb_sin_sgn    = $B1                     ; sin(yaw): 0 or $80 sign byte
cb_cos_mag    = $B2
cb_cos_sgn    = $B3
cb_angle      = $B4                     ; yaw angle, 0..63 covers 0..2pi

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

cb_zdist      = $CD                     ; current z-distance (16-bit, animated)
cb_zangle     = $CF                     ; angle driving the Z sweep, 0..63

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
COBRA_CY        = 78                    ; viewport centre; max delta_y ~49 keeps ship in y<=128
COBRA_COLOR     = $0d                   ; light green
COBRA_NUM_VERTS = 28
COBRA_NUM_EDGES = 38
COBRA_NUM_FACES = 13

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
; rotate_vertex_combined - apply pitch-then-yaw to the 4-byte mag/sgn vertex
; prefix at (cb_vptr). The composed rotation matrix gives:
;
;   v''_x =  vx*cy + vy*(sp*sy) + vz*(cp*sy)
;   v''_y =          vy*cp      - vz*sp
;   v''_z = -vx*sy + vy*(sp*cy) + vz*(cp*cy)
;
; All eight scalar multiplies use sign-magnitude FMLTU; signs are XORed bit 7s
; with the appropriate vertex axis sign (extracted from cb_sign byte: bit7=sgn_x,
; bit6=sgn_y, bit5=sgn_z). Three signed_add calls sum the three terms for x, two
; for y, three for z.
;
; Inputs (globals): cb_vptr, cb_sin_*, cb_cos_*, cb_psin_*, cb_pcos_*, plus the
;                   four composites cb_*p*y_*. Caller must have called
;                   precompute_composites this frame.
; Outputs: rx_mag/sgn, ry_mag/sgn, rz_mag/sgn, cb_sign (raw vertex sign byte).
;---------------------------------------------------------------------------------------
rotate_vertex_combined:
        ldy #0
        lda (cb_vptr),y
        sta _rv_xmag
        iny
        lda (cb_vptr),y
        sta _rv_ymag
        iny
        lda (cb_vptr),y
        sta _rv_zmag
        iny
        lda (cb_vptr),y
        sta cb_sign

        ; ============== v''_x = vx*cr - vy*(cp*sr) + vz*(sp*sr) ==============
        ; (cb_sin/cos now mean roll. cb_*p_*y composites still hold the same
        ; 4-way pitch x roll-trig products -- precompute_composites is unchanged.)

        ; p1 = vx * cos_r
        lda cb_cos_mag
        sta em_Q
        lda _rv_xmag
        jsr elite_fmltu
        sta sa_a_mag
        lda cb_sign                     ; sgn_x in bit 7
        eor cb_cos_sgn
        and #$80
        sta sa_a_sgn

        ; p2 = -vy * (cp*sr)
        lda cb_cp_sy_mag                ; (legacy name; now cp*sin_roll)
        sta em_Q
        lda _rv_ymag
        jsr elite_fmltu
        sta sa_b_mag
        lda cb_sign                     ; sgn_y in bit 6 -> shift to bit 7
        and #$40
        asl
        eor cb_cp_sy_sgn
        eor #$80                        ; flip for the leading minus
        and #$80
        sta sa_b_sgn

        jsr signed_add
        sta sa_a_mag
        stx sa_a_sgn

        ; p3 = vz * (sp*sr)
        lda cb_sp_sy_mag                ; (legacy name; now sp*sin_roll)
        sta em_Q
        lda _rv_zmag
        jsr elite_fmltu
        sta sa_b_mag
        lda cb_sign                     ; sgn_z in bit 5 -> shift to bit 7
        and #$20
        asl
        asl
        eor cb_sp_sy_sgn
        and #$80
        sta sa_b_sgn

        jsr signed_add
        sta rx_mag
        stx rx_sgn

        ; ============== v''_y = vx*sr + vy*(cp*cr) - vz*(sp*cr) ==============
        ; p1 = vx * sin_r
        lda cb_sin_mag
        sta em_Q
        lda _rv_xmag
        jsr elite_fmltu
        sta sa_a_mag
        lda cb_sign
        eor cb_sin_sgn
        and #$80
        sta sa_a_sgn

        ; p2 = vy * (cp*cr)
        lda cb_cp_cy_mag                ; (now cp*cos_roll)
        sta em_Q
        lda _rv_ymag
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

        ; p3 = -vz * (sp*cr)
        lda cb_sp_cy_mag                ; (now sp*cos_roll)
        sta em_Q
        lda _rv_zmag
        jsr elite_fmltu
        sta sa_b_mag
        lda cb_sign
        and #$20
        asl
        asl
        eor cb_sp_cy_sgn
        eor #$80                        ; flip for the leading minus
        and #$80
        sta sa_b_sgn

        jsr signed_add
        sta ry_mag
        stx ry_sgn

        ; ============== v''_z = vy*sp + vz*cp ==============
        ; (Roll preserves z; only pitch contributes here.)

        ; p1 = vy * sin_p
        lda cb_psin_mag
        sta em_Q
        lda _rv_ymag
        jsr elite_fmltu
        sta sa_a_mag
        lda cb_sign
        and #$40
        asl
        eor cb_psin_sgn
        and #$80
        sta sa_a_sgn

        ; p2 = vz * cos_p
        lda cb_pcos_mag
        sta em_Q
        lda _rv_zmag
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

_rv_xmag: .byte 0
_rv_ymag: .byte 0
_rv_zmag: .byte 0


;---------------------------------------------------------------------------------------
; project_rotated - given rx_*/ry_*/rz_* (sign-magnitude rotated coords), project
; to screen and store at vertex_screen_*[cb_idx].
;
; world_z = COBRA_Z_DIST +/- |rz|. screen_x = CX +/- |rx|*256/world_z, screen_y =
; CY -/+ |ry|*256/world_z. The 256 numerator scaling makes the divide a 16/16->8
; case in practice (max quotient 117 for the Cobra at Z_DIST=500).
;---------------------------------------------------------------------------------------
project_rotated:
        bit rz_sgn
        bmi _pr_zneg
        clc
        lda cb_zdist
        adc rz_mag
        sta cb_wz
        lda cb_zdist+1
        adc #0
        sta cb_wz+1
        jmp _pr_zdone
_pr_zneg:
        sec
        lda cb_zdist
        sbc rz_mag
        sta cb_wz
        lda cb_zdist+1
        sbc #0
        sta cb_wz+1
_pr_zdone:

        ; --- screen_x ---
        lda #0
        sta MULTINA
        sta MULTINA+2
        sta MULTINA+3
        lda rx_mag
        sta MULTINA+1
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
        lda DIVOUT+4
        bit rx_sgn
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
        lda #0
        sta MULTINA
        sta MULTINA+2
        sta MULTINA+3
        lda ry_mag
        sta MULTINA+1
        ; MULTINB still holds world_z from the x-divide
_pr_ywait:
        bit DIVBUSY
        bmi _pr_ywait
        lda DIVOUT+4
        sta cb_tmp
        bit ry_sgn
        bmi _pr_yneg
        ; positive ship-y -> screen_y = CY - q  (ship up = screen up = lower y)
        sec
        lda #COBRA_CY
        sbc cb_tmp
        jmp _pr_ystore
_pr_yneg:
        clc
        lda #COBRA_CY
        adc cb_tmp
_pr_ystore:
        ldx cb_idx
        sta vertex_screen_y,x
        lda _pr_xlo
        sta vertex_screen_x_lo,x
        lda _pr_xhi
        sta vertex_screen_x_hi,x
        rts

_pr_xlo: .byte 0
_pr_xhi: .byte 0


;---------------------------------------------------------------------------------------
; compute_face_visibility - for each of 13 faces, compute the rotated normal's
; z-sign and store face_visible[i] = 1 (visible) or 0 (back-facing).
;
; Face layout (4 bytes): sign_byte, |nx|, |ny|, |nz|.
; Pitch-then-yaw rotated nz = -nx*sy + ny*(sp*cy) + nz*(cp*cy). The face is
; visible if rotated_nz < 0 (normal points toward camera, which sits at -z
; relative to the ship). Uses the same composites precompute_composites set up.
;---------------------------------------------------------------------------------------
compute_face_visibility:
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
        ldy #2
        lda (cb_vptr),y
        sta _cf_nymag
        ldy #3
        lda (cb_vptr),y
        sta _cf_nzmag

        ; rotated_nz = ny*sin_p + nz*cos_p (roll doesn't affect z)

        ; p1 = ny * sin_p
        lda cb_psin_mag
        sta em_Q
        lda _cf_nymag
        jsr elite_fmltu
        sta sa_a_mag
        lda cb_sign                     ; sgn_y in bit 6
        and #$40
        asl
        eor cb_psin_sgn
        and #$80
        sta sa_a_sgn

        ; p2 = nz * cos_p
        lda cb_pcos_mag
        sta em_Q
        lda _cf_nzmag
        jsr elite_fmltu
        sta sa_b_mag
        lda cb_sign                     ; sgn_z in bit 5
        and #$20
        asl
        asl
        eor cb_pcos_sgn
        and #$80
        sta sa_b_sgn

        jsr signed_add                  ; A = magnitude, X = sign byte
        ; Face counts as visible if rotated_nz < 0 OR magnitude == 0 (grazing
        ; angle counts as on-the-silhouette; without this, face 9 disappears
        ; at exactly perpendicular view and the engine edges all blink out).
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

_cf_nymag: .byte 0
_cf_nzmag: .byte 0


;---------------------------------------------------------------------------------------
; draw_cobra_at - render the Cobra at the yaw angle stored in cb_angle.
; Caller must have a clean bitmap (and any text labels already rendered).
;---------------------------------------------------------------------------------------
;---------------------------------------------------------------------------------------
; compute_view_trig - populate cb_sin/cos, cb_psin/pcos, and the four pitch/yaw
; composite products. Called once per frame from animate_cobra so both the star
; field (yaw rotation only) and the cobra renderer (full pitch+yaw) share one
; trig snapshot.
;---------------------------------------------------------------------------------------
compute_view_trig:
        lda cb_angle
        jsr signed_sin
        sta cb_sin_mag
        stx cb_sin_sgn

        lda cb_angle
        clc
        adc #64                         ; cos(t) = sin(t + pi/2); pi/2 = 64 in 8-bit angle
        jsr signed_sin
        sta cb_cos_mag
        stx cb_cos_sgn

        lda cb_pangle
        jsr signed_sin
        sta cb_psin_mag
        stx cb_psin_sgn

        lda cb_pangle
        clc
        adc #64
        jsr signed_sin
        sta cb_pcos_mag
        stx cb_pcos_sgn

        jsr precompute_composites
        rts


;---------------------------------------------------------------------------------------
; draw_cobra_at - render the cobra at current (cb_angle, cb_pangle, cb_zdist).
; Caller must have already called compute_view_trig this frame so the trig
; globals are valid.
;---------------------------------------------------------------------------------------
draw_cobra_at:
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

        ; Skip the edge if vertex 1 is outside the viewport. (draw_line is
        ; unclipped: a y past the viewport bottom wraps into the next char row,
        ; and an x past 320 spills into the row below. Skipping is sufficient
        ; for "ship fills viewport but doesn't garble" -- partial silhouettes.)
        lda vertex_screen_y,x
        cmp #COBRA_VP_TOP
        bcc _dc_skip
        cmp #COBRA_VP_BOT
        bcs _dc_skip
        lda vertex_screen_x_hi,x
        bmi _dc_skip                    ; high bit -> 16-bit signed-negative
        cmp #2
        bcs _dc_skip
        cmp #1
        bcc _dc_v1_xok
        lda vertex_screen_x_lo,x
        cmp #COBRA_VP_RIGHT_LO
        bcs _dc_skip
_dc_v1_xok:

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

        ; Same bounds check for vertex 2.
        lda vertex_screen_y,x
        cmp #COBRA_VP_TOP
        bcc _dc_skip
        cmp #COBRA_VP_BOT
        bcs _dc_skip
        lda vertex_screen_x_hi,x
        bmi _dc_skip
        cmp #2
        bcs _dc_skip
        cmp #1
        bcc _dc_v2_xok
        lda vertex_screen_x_lo,x
        cmp #COBRA_VP_RIGHT_LO
        bcs _dc_skip
_dc_v2_xok:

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
        lda #COBRA_COLOR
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
; (capped at MIN_SPEED). Each frame, cobra_zdist -= player_speed and stars get
; the same advance, so the cobra's apparent size and the streaming stars stay
; in sync with the speedometer.
SPEED_MAX       = 40                    ; matches Elite DELTA's 1..40 range
SPEED_MIN       = 0                     ; (Elite has 1, we allow 0 for full stop)
; Z_MIN must keep the cobra fully on-screen. Worst case rotated extent is sqrt
; (128^2 + 90^2) ~= 156 in xz and 94 in y. With Z_MIN=600 -> world_z >= 444 ->
; max delta_x = 156*256/444 = 90 (ship width 180), max delta_y = 54 (height
; 108). Fits inside viewport with margin.
COBRA_Z_MIN     = 250                   ; close-pass distance: ship fills viewport
COBRA_Z_MAX     = 5000                  ; spawn far enough to start as a tiny dot
COBRA_VP_TOP    = 24                    ; viewport bounds for edge clipping
COBRA_VP_BOT    = 136
COBRA_VP_RIGHT_HI = 1                   ; x < 320 = (hi=1 AND lo<64) OR hi=0
COBRA_VP_RIGHT_LO = 64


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
        sta ac_speed_tick
        sta cb_visible_page

        lda #`CHAR_DATA_ALT
        sta bitmap_draw_bank

        ; Spawn the target ship far ahead so the player has something to chase.
        lda #<COBRA_Z_MAX
        sta cb_zdist
        lda #>COBRA_Z_MAX
        sta cb_zdist+1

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

        ; -------- $D610 buffer for the other keys --------
        ; A/Z events from the buffer are ignored -- we already handled those
        ; via matrix scan above. Anything else (S/X/,/./SPACE) gets dispatched.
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

        cmp #' '
        beq _ac_done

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
        lda cb_pitch_rate
        cmp #RATE_MIN
        beq _ac_render
        sec
        sbc #1
        sta cb_pitch_rate
        jmp _ac_render
_ac_pitch_dn:
        lda cb_pitch_rate
        cmp #RATE_MAX
        beq _ac_render
        clc
        adc #1
        sta cb_pitch_rate
        jmp _ac_render

_ac_render:
        ; Advance angles by their per-frame rates. cb_angle/pangle are 8-bit so
        ; the natural 256-wrap gives us 4x finer rate granularity than the
        ; 32-entry SNE table -- signed_sin divides by 4 on lookup. Rate $FC (-4)
        ; on angle 0 wraps via 8-bit subtract to 252 = 252/256 of a circle.
        clc
        lda cb_angle
        adc cb_roll_rate
        sta cb_angle

        clc
        lda cb_pangle
        adc cb_pitch_rate
        sta cb_pangle

        jsr apply_speed_to_cobra        ; ship_z -= player_speed; respawn far if past
        jsr compute_view_trig           ; trig snapshot for the ship's rotation matrix
        jsr cockpit_select_back_buffer

.if COBRA_DEBUG_NO_VIEW_CLEAR = 0
        lda #$00
        jsr clear_bitmap_viewport       ; partial clear so dashboard pixels survive
.endif
        jsr update_and_plot_stars       ; star field first
        jsr draw_cobra_at               ; target ship overdrawn on top
        jsr redraw_sp_bar               ; live throttle gauge
        jsr wait_vblank
        jsr cockpit_flip_buffers
        jmp _ac_loop

_ac_done:
        rts


;---------------------------------------------------------------------------------------
; apply_speed_to_cobra - cb_zdist -= player_speed (signed). When the ship gets
; too close (zdist < COBRA_Z_MIN), respawn it at COBRA_Z_MAX so it's a fresh
; target in the distance. Reverse speed (Z key) clamps at COBRA_Z_MAX (no
; respawn-near, just stays far).
;---------------------------------------------------------------------------------------
apply_speed_to_cobra:
        lda player_speed
        beq _as_done
        bmi _as_neg

        ; positive: cb_zdist -= speed
        sec
        lda cb_zdist
        sbc player_speed
        sta ac_zlo
        lda cb_zdist+1
        sbc #0
        sta ac_zhi

        ; If new zdist < COBRA_Z_MIN, the ship just flew past us -- respawn far.
        lda ac_zhi
        cmp #>COBRA_Z_MIN
        bcc _as_respawn_far
        bne _as_store
        lda ac_zlo
        cmp #<COBRA_Z_MIN
        bcs _as_store
_as_respawn_far:
        lda #<COBRA_Z_MAX
        sta ac_zlo
        lda #>COBRA_Z_MAX
        sta ac_zhi
        jmp _as_store

_as_neg:
        ; reverse: cb_zdist += |speed|, clamp at MAX (don't fly stars away).
        sec
        lda #0
        sbc player_speed
        clc
        adc cb_zdist
        sta ac_zlo
        lda cb_zdist+1
        adc #0
        sta ac_zhi

        lda ac_zhi
        cmp #>COBRA_Z_MAX
        bcc _as_store
        bne _as_clamp_max
        lda ac_zlo
        cmp #<COBRA_Z_MAX
        bcc _as_store
_as_clamp_max:
        lda #<COBRA_Z_MAX
        sta ac_zlo
        lda #>COBRA_Z_MAX
        sta ac_zhi

_as_store:
        lda ac_zlo
        sta cb_zdist
        lda ac_zhi
        sta cb_zdist+1
_as_done:
        rts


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


ac_key:            .byte 0
ac_zlo:            .byte 0
ac_zhi:            .byte 0
cb_roll_rate:      .byte 0
cb_pitch_rate:     .byte 0
ac_kbd_row1:       .byte 0
ac_speed_tick:     .byte 0
cb_visible_page:   .byte 0
cb_draw_page:      .byte 1
cdb_count:         .word 0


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
        jsr _dd_frame
        jsr _dd_bars_left
        jsr _dd_bars_right
        jsr _dd_scanner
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
        stx _dd_idx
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

        ldx _dd_idx
        inx
        cpx #6
        bne _ddl_loop
        rts


_dd_bars_right:
        ldx #0
_ddr_loop:
        stx _dd_idx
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

        ldx _dd_idx
        inx
        cpx #6
        bne _ddr_loop
        rts


_dd_scanner:
        ; outline rectangle 90, 144 -> 230, 196 (size 140 x 52)
        lda #90
        sta rect_x
        lda #0
        sta rect_x+1
        lda #144
        sta rect_y
        lda #<140
        sta rect_w
        lda #>140
        sta rect_w+1
        lda #52
        sta rect_h
        lda #DASH_SCAN_COL
        sta rect_col
        lda #0
        sta rect_grad
        clc                             ; outline (not filled)
        jsr draw_rect

        ; crosshairs through scanner centre (160, 170)
        DD_HLINE 100, 220, 170, DASH_SCAN_COL
        DD_VLINE 160, 148, 192, DASH_SCAN_COL
        rts

_dd_idx: .byte 0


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
        ; Static-view distance: park the ship at the mid value.
        lda #<COBRA_Z_MID
        sta cb_zdist
        lda #>COBRA_Z_MID
        sta cb_zdist+1
        jsr compute_view_trig
        jmp draw_cobra_at


cobra_tmp:  .byte 0

vertex_screen_x_lo:  .fill 28, 0
vertex_screen_x_hi:  .fill 28, 0
vertex_screen_y:     .fill 28, 0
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
