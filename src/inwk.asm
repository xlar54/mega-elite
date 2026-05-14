;=======================================================================================
; inwk.asm - Elite-style ship workspace, slot table, and per-ship copy
; primitives. Models upstream Elite's INWK / K% / FRIN / GINF / NIOS / ZINF.
;
; INWK ("inner workspace") is a 37-byte (NI) contiguous block holding the
; full state of the currently-being-processed ship in the original Elite.
; This port now stores live ship core state in the same NI-byte shape inside
; K_PCT. The current ship-aware routines address those K_PCT slots directly
; through pointer LUTs; the INWK scratch and NIOS copy helpers remain here for
; routines that we later port more literally from upstream.
;
; Per-ship persistent state lives in K%, a NOSH-element table of NI-byte
; ship slots. The active-slot list is FRIN[0..NOSH] (zero-terminated). A
; slot X is "alive" iff FRIN[X] != 0; the byte at FRIN[X] is the ship type
; (used as an index into the ship blueprint table). Current resident code
; treats FRIN as a slot-indexed table and scans all NOSH entries, so holes from
; despawned ships do not hide later ships. FRIN+NOSH remains a zero sentinel
; for future literal ports of upstream zero-terminated walkers.
;
; Original per-frame main-loop pattern (MAL1 in upstream elite-source.asm):
;
;   for X = 0..NOSH-1:
;       slot_type = FRIN[X]
;       if slot_type == 0: break
;       jsr ginf                   ; INF = address of K% slot X
;       jsr load_inwk_from_slot    ; copy K%[X] -> INWK     (NIOS in)
;       ; -- per-ship work runs against INWK --
;       jsr mveit                  ; advance ship in space, calls tactics inside
;       ; ... render, scanner, etc. ...
;       jsr store_inwk_to_slot     ; copy INWK -> K%[X]     (NIOS out)
;
; INWK byte layout (matches Elite's NI% = 37):
;
;   +0..2   x_lo,  x_hi,  x_sign      24-bit signed x (sign in bit 7 of byte 2)
;   +3..5   y_lo,  y_hi,  y_sign
;   +6..8   z_lo,  z_hi,  z_sign
;   +9..14  nosev: x_lo, x_hi, y_lo, y_hi, z_lo, z_hi    (16-bit sign-mag each)
;   +15..20 roofv  (same shape)
;   +21..26 sidev  (same shape)
;   +27     speed (8-bit unsigned)
;   +28     acceleration (signed; MVEIT applies once, then clears)
;   +29     self alpha (roll counter; bit 7 = sign, bits 0..6 = magnitude;
;            magnitude $7F is the no-damping marker, otherwise it
;            decrements once per frame in mveit_advance_one Step 5)
;   +30     self beta  (pitch counter; same shape as +29)
;   +31     exploding/missile flags
;   +32     AI flag / aggression
;   +33..34 ship line heap pointer (unused -- we don't keep per-ship line heaps)
;   +35     energy / HP
;   +36     NEWB flags (ship behaviour flags: trader/pirate/docking/...)
;
; Orientation vector encoding (matches upstream Elite scaling):
;
;   $6000 = +1.0    (hi = $60 = 96, lo = 0)
;   $E000 = -1.0    (hi = $E0 = sign bit + 96, lo = 0)
;
; Bit 7 of the high byte is the sign; magnitude is (hi & $7F) * 256 + lo.
; The 16-bit precision is what lets the per-frame Minsky-form rotations
; (MVS4 / MVS5 in upstream) accumulate cleanly over many frames without
; drift.
;
; NOTE on nose convention: upstream ZINF writes nosev = (0, 0, -1) so a
; fresh ship faces the camera (-z = toward player in upstream's frame).
; This port uses +z = forward instead -- see the deviation note in zinf
; below. set_orientation_from_yaw matches the +z convention, so both
; orient writers agree.
;=======================================================================================

NOSH            = 13                    ; max ships in local bubble (matches upstream)
NI              = 37                    ; bytes per ship slot

;---------------------------------------------------------------------------------------
; INWK byte offsets. Read via INWK,y or INWK + INWK_<field>.
;---------------------------------------------------------------------------------------
INWK_X_LO       = 0
INWK_X_HI       = 1
INWK_X_SGN      = 2
INWK_Y_LO       = 3
INWK_Y_HI       = 4
INWK_Y_SGN      = 5
INWK_Z_LO       = 6
INWK_Z_HI       = 7
INWK_Z_SGN      = 8
INWK_NOSEV_X_LO = 9
INWK_NOSEV_X_HI = 10
INWK_NOSEV_Y_LO = 11
INWK_NOSEV_Y_HI = 12
INWK_NOSEV_Z_LO = 13
INWK_NOSEV_Z_HI = 14
INWK_ROOFV_X_LO = 15
INWK_ROOFV_X_HI = 16
INWK_ROOFV_Y_LO = 17
INWK_ROOFV_Y_HI = 18
INWK_ROOFV_Z_LO = 19
INWK_ROOFV_Z_HI = 20
INWK_SIDEV_X_LO = 21
INWK_SIDEV_X_HI = 22
INWK_SIDEV_Y_LO = 23
INWK_SIDEV_Y_HI = 24
INWK_SIDEV_Z_LO = 25
INWK_SIDEV_Z_HI = 26
INWK_SPEED      = 27
INWK_ACCEL      = 28
INWK_ALPHA      = 29
INWK_BETA       = 30
INWK_EXPL       = 31
INWK_AI         = 32
INWK_HEAP_LO    = 33
INWK_HEAP_HI    = 34
INWK_ENERGY     = 35
INWK_NEWB       = 36

ORIENT_ONE_HI   = $60                   ; hi byte representing +1.0 ($6000)

;---------------------------------------------------------------------------------------
; ZP allocation: INF holds the address of the active slot in K%, used as the
; (INF),y indirect target for load_inwk_from_slot / store_inwk_to_slot.
;---------------------------------------------------------------------------------------
INF             = $DA                   ; word -- pointer to K%[active_slot]


;---------------------------------------------------------------------------------------
; Persistent storage: INWK scratch + K% slot table + FRIN active-slot list.
;---------------------------------------------------------------------------------------
INWK:           .fill NI, 0
K_PCT:          .fill NOSH * NI, 0      ; upstream K% (renamed for the assembler)
FRIN:           .fill NOSH + 1, 0


;---------------------------------------------------------------------------------------
; zinf - clear INWK and reset orientation vectors to identity, with nosev
; pointing in the FORWARD direction (+z):
;
;   sidev = (1,  0,  0)
;   roofv = (0,  1,  0)
;   nosev = (0,  0, +1)
;
; DEVIATION from upstream Elite ZINF, which writes nosev = (0, 0, -1) so
; a fresh-spawned ship faces the camera. We use +z because the renderer
; (set_orientation_from_yaw, compute_effective_orientation, the projection
; matrix) was written against "forward = +z" -- flipping that would
; require re-orienting every existing scene and re-checking the face-cull
; sign convention. Both zinf and set_orientation_from_yaw now agree on
; +z forward; tactics_update spins fresh ships to face the player from
; frame 1 anyway, so the visible behaviour matches Elite's even with the
; opposite-handed init.
;
; If a future commit switches to an Elite-strict camera frame, the change
; is a single line in zinf (OR `ora #$80` onto nosev_z_hi to set the sign
; bit) plus a coordinated flip in the projection's z-sign convention.
;---------------------------------------------------------------------------------------
zinf:
        ldy #NI-1
        lda #0
_zi1:   sta INWK,y
        dey
        bpl _zi1

        lda #ORIENT_ONE_HI
        sta INWK + INWK_ROOFV_Y_HI
        sta INWK + INWK_SIDEV_X_HI
        sta INWK + INWK_NOSEV_Z_HI      ; +z forward (deviates from upstream -z)
        rts


;---------------------------------------------------------------------------------------
; ginf - given a ship slot index in X (0..NOSH-1), point INF at the start of
; that slot's K% block. Mirrors upstream GINF, which uses a 16-byte lookup
; table because NI% = 37 isn't a power of two and the 6502 can't multiply.
;---------------------------------------------------------------------------------------
ginf:
        lda ginf_lo,x
        clc
        adc #<K_PCT
        sta INF
        lda ginf_hi,x
        adc #>K_PCT
        sta INF+1
        rts

ginf_lo: .byte <(0*NI), <(1*NI), <(2*NI), <(3*NI),  <(4*NI),  <(5*NI),  <(6*NI)
         .byte <(7*NI), <(8*NI), <(9*NI), <(10*NI), <(11*NI), <(12*NI)
ginf_hi: .byte >(0*NI), >(1*NI), >(2*NI), >(3*NI),  >(4*NI),  >(5*NI),  >(6*NI)
         .byte >(7*NI), >(8*NI), >(9*NI), >(10*NI), >(11*NI), >(12*NI)


;---------------------------------------------------------------------------------------
; load_inwk_from_slot / store_inwk_to_slot - the NIOS-equivalent copy
; primitives. Caller must have set INF (typically via ginf) so it points
; at the active K% slot. Both routines preserve all registers except A and Y.
;
; Upstream Elite inlines these as MAL2 / MAL3 inside the main flight loop;
; we keep them as named subroutines so non-flight call sites (respawn,
; spawn-on-kill, save/load) can reuse them.
;---------------------------------------------------------------------------------------
load_inwk_from_slot:
        ldy #NI-1
_lif_loop:
        lda (INF),y
        sta INWK,y
        dey
        bpl _lif_loop
        rts

store_inwk_to_slot:
        ldy #NI-1
_sif_loop:
        lda INWK,y
        sta (INF),y
        dey
        bpl _sif_loop
        rts
