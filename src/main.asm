;=======================================================================================
; MEGA-ELITE - native MEGA65 port informed by C64 Elite
;
; Original Elite by Ian Bell and David Braben, (C) 1985.
; C64 source from https://github.com/markmoxon/elite-source-code-commodore-64
;
; Strategy: rather than literally translate the C64 source (which is intimately
; wedded to VIC-II / SID / KERNAL / multicolour bitmap mode and the 64K memory
; map), this is a fresh native MEGA65 build that cherry-picks the durable parts
; of the original -- math routines, ship blueprints, token tables, game logic --
; and pairs them with native MEGA65 platform code (FCM graphics from m65-fcm,
; VIC-IV registers, MEGA65 audio, MEGA65 input).
;
; The converted upstream source under src/generated/ and the per-section
; binaries under target/ are reference assets we mine from on a "first need
; it, port it" basis. They are produced by tools/regenerate_reference.bat,
; which is run on demand, NOT every build.
;
; Build with 64tass via build.bat.
;=======================================================================================

        .cpu "45gs02"

;=======================================================================================
; VIC-IV / MEGA65 hardware constants (used by the m65-fcm graphics library)
;=======================================================================================
BORDERCOL               = $D020
BACKCOL                 = $D021
VIC4_KEY                = $D02F
VIC3_CTRL               = $D031
VIC_TBDRPOS             = $D048
VIC_BBDRPOS             = $D049
VIC4_CTRL               = $D054
VIC4_LINESTPLSB         = $D058
VIC4_LINESTPMSB         = $D059
VIC_SDBDRWD             = $D05C
VIC4_SCRNPTRLSB         = $D060
VIC4_SCRNPTRMSB         = $D061
VIC4_SCRBPTRBNK         = $D062
VIC4_COLPTRLSB          = $D064
VIC4_COLPTRMSB          = $D065
VIC4_TEXTXPOS           = $D04C
VIC4_TEXTYPOS           = $D04E
VIC4_CHRCOUNT           = $D05E
VIC4_DISPROWS           = $D07B

MULTINA                 = $D770
MULTINB                 = $D774
MULTOUT                 = $D778
DIVOUT                  = $D768
DIVBUSY                 = $D70F

; Primary SID at $D400. Three voices, each occupying a contiguous 7-byte
; block at SID + 7*voice. Master volume / filter type is at SID+$18.
SID                     = $D400

SCREEN_RAM              = $10000
SCREEN_RAM_ALT          = $12000
CHAR_DATA               = $40000
CHAR_DATA_ALT           = $50000
CHAR_CODE_BASE          = $1000
CHAR_CODE_BASE_ALT      = $1400
PTR                     = $FC

MODE_BASIC              = 0
MODE_TEXT40             = 1
MODE_TEXT80             = 2
MODE_BITMAP40           = 3
MODE_BITMAP80           = 4
MODE_NCM40              = 5
MODE_NCM80              = 6

;---------------------------------------------------------------------------------------
; DRAWSTR <label>, <row>, <col>, <color> -- shorthand for a draw_petscii_string call.
;---------------------------------------------------------------------------------------
DRAWSTR .macro label, row, col, color
        lda #<\label
        sta str_ptr
        lda #>\label
        sta str_ptr+1
        lda #\row
        sta str_row
        lda #\col
        sta str_col
        lda #\color
        sta str_color
        jsr draw_petscii_string
.endm

;=======================================================================================
; BASIC stub - SYS 8210 ($2012)
;=======================================================================================
        * = $2001

        .word (+), 2025
        .byte $fe, $02, $30                     ; BANK 0
        .byte ':'
        .byte $9e                               ; SYS
        .text "8210"
        .byte 0
+       .word 0

        * = $2012

;=======================================================================================
; main entry. Boot -> attract screen (rotating Cobra, "Load New Commander
; (Y/N)?") -> cockpit game loop -> back to BASIC.
;=======================================================================================
main_entry:
        cld

        ; MEGA65 boots in C64-compat mode at 3.5MHz; switch to native 40MHz so the
        ; rotation/projection math actually keeps up with a 320x200 frame.
        lda #65
        sta $00

        ; Pin CIA1 port directions for keyboard scan: PRA = output (we write
        ; row-select bytes to $DC00), PRB = input (we read column states from
        ; $DC01). KERNAL/BASIC sets these on boot, but the 40MHz native-mode
        ; switch above is one of several places those defaults can shift, and
        ; if PRB ends up an output the BIT-7 read in animate_cobra's STOP
        ; check becomes "always pressed" -> immediate exit, OR matrix scan
        ; returns the last row written instead of the keyboard column state
        ; -> all controls dead.
        lda #$FF
        sta $DC02                       ; PRA DDR = all outputs
        lda #$00
        sta $DC03                       ; PRB DDR = all inputs

        lda #$00
        sta BORDERCOL
        sta BACKCOL

        lda #MODE_BITMAP40
        jsr set_screen_mode

_main_title:
        ; --- Attract screen: cockpit chrome + ELITE banner + Load Commander
        ;     prompt. The Cobra slowly tumbles in the centre until the player
        ;     presses Y. Same chrome as the in-game cockpit so the transition
        ;     to gameplay is instant -- only the row-1 / row-14/16 text differs.
        jsr setup_cockpit_chrome
        DRAWSTR elite_banner,    1, 11, $01     ; "---- E L I T E ----", white
        DRAWSTR load_cmdr_text, 14,  7, $01     ; "Load New Commander (Y/N)?"
        DRAWSTR copyright_text, 16,  7, $01
        sei                                     ; cockpit owns KERNAL/BASIC scratch
        jsr load_commander_screen

        ; --- Game entry. Re-init chrome from scratch to clear the attract
        ;     page, then route through bay_init so animate_cobra opens on
        ;     the full-screen docked Commander Status page. launch (called
        ;     via F1) rebuilds the cockpit chrome for flight.
        jsr galaxy_init_defaults
        jsr setup_cockpit_chrome
        jsr bay_init
        jsr animate_cobra
        lda game_exit_reason
        cmp #GAME_EXIT_TITLE
        beq _main_title
        cli

        lda #MODE_BASIC
        jsr set_screen_mode
        rts


;---------------------------------------------------------------------------------------
; setup_cockpit_chrome - one-shot cockpit init: black screen + border, fresh
; bitmap, dashboard labels and bars rendered, double-buffer cloned, star
; backdrop seeded. Called once before each cockpit phase (attract, then game).
;
; init_bitmap rebuilds screen RAM pointing at CHAR_DATA, so we have to force
; the page state to match before draw_dashboard runs: otherwise a leftover
; bitmap_draw_bank (e.g. CHAR_DATA_ALT after the attract loop) would send
; the dashboard pixels to the hidden page, then cockpit_double_buffer_setup
; (CHAR_DATA -> CHAR_DATA_ALT clone) would erase them again.
;---------------------------------------------------------------------------------------
setup_cockpit_chrome:
        lda #$00
        sta BORDERCOL
        sta BACKCOL

        ; Force the active drawing target to CHAR_DATA so the dashboard +
        ; init_bitmap land on the page that the clone step then mirrors.
        lda #0
        sta cb_visible_page
        lda #1
        sta cb_draw_page
        lda #`CHAR_DATA
        sta bitmap_draw_bank

        jsr init_bitmap
        lda #$00
        jsr clear_bitmap
        jsr dashboard_setup_labels
        jsr draw_dashboard                      ; one-time bitmap render of bars/scanner
        jsr cockpit_double_buffer_setup         ; clone screen+bitmap into the hidden page
        jsr init_stars                          ; populate static star backdrop
        jsr audio_init                          ; clear SID, raise master volume
        rts

;---------------------------------------------------------------------------------------
; wait_vblank - busy-wait for the next off-screen period. Polls $D011 bit 7
; (raster line bit 8): if we are already past line 255, first wait for visible
; scanout to resume, then wait for the next raster >= 256. Returning at the
; start of the off-screen/bottom period gives the renderer time to update the
; bitmap before the next visible scan reaches the cockpit viewport.
;---------------------------------------------------------------------------------------
wait_vblank:
        bit $D011
        bmi wait_vblank
_wv2:
        bit $D011
        bpl _wv2
        rts

;---------------------------------------------------------------------------------------
; PETSCII text strings (null-terminated) used by the cockpit screens.
;---------------------------------------------------------------------------------------
elite_banner:      .text "---- E L I T E ----", $00                     ; 19
load_cmdr_text:    .text "Load New Commander (Y/N)?", $00               ; 25
copyright_text:    .text "(C) D.Braben & I.Bell 1985", $00              ; 26
cobra_header:      .text "Front View", $00                              ; 10

;---------------------------------------------------------------------------------------
; SNE - Elite's 32-byte sine lookup table, sliced straight from upstream LODATA.bin.
; LODATA loads at $0700 in the original C64 layout; SNE is at $0AC0, so file offset
; is $0AC0 - $0700 = $03C0 = 960. Length 32. The bytes are
;     int(256 * abs(sin((I / 64) * 2 * PI)) + 0.5)  for I in 0..31.
; FMLTU2 / SIN(A) in the original use this as their ground truth.
;---------------------------------------------------------------------------------------
sne_table:
        .binary "../temp_c64_elite/3-assembled-output/LODATA.bin", 960, 32

;---------------------------------------------------------------------------------------
; ACT - Elite's 32-byte arctangent lookup table, sliced from upstream LODATA.bin.
; Located at $0AE0 in the original C64 layout, immediately after SNE.
; File offset is $0AE0 - $0700 = $03E0 = 992. Length 32. Each entry is the
; angle (scaled to 0..31 = 0..pi/4) for an index t * 32 where t = P/Q.
;---------------------------------------------------------------------------------------
act_table:
        .binary "../temp_c64_elite/3-assembled-output/LODATA.bin", 992, 32

;=======================================================================================
; Game modules. Split out of the original cobra.asm monolith into discrete
; areas of responsibility so a screen change (combat -> map -> hyperspace ->
; trading -> docking) only touches the modules it actually owns.
;
; Per-ship engine work (tactics, mveit, respawn, render, scanner) is
; routed through the upstream-Elite-shaped slot model: every routine
; takes a slot index in X and reads the ship's state through the per-ship
; pointer LUTs in ships.asm. Adding ships is just adding LUT rows and
; populating more slots; no algorithm changes.
;
;   elite_math   - HW multiplier/divider wrappers + the FMLTU / DVID
;                  routines lifted from upstream Elite.
;   inwk         - INWK / K% / FRIN layout + ZINF / GINF / NIOS load+store.
;                  Core live ship state is now stored in K% slots, while the
;                  current routines address those slots through LUTs.
;   physics      - sign-magnitude rotation primitives, MVEIT, TIDY,
;                  per-ship velocity integration, and staggered
;                  TIDY via mcnt EOR slot. mveit_advance_one is the
;                  per-ship kernel; mveit_advance is its dispatcher.
;   render       - 3D wireframe pipeline: orientation, vertex rotation,
;                  near-plane projection, face culling, edge clipping,
;                  blueprint .binary slices, render_one_ship.
;   ships        - per-ship persistent state + the per-slot LUTs
;                  (ship_orient/pos/self/speed/blueprint/cam_dest/scan)
;                  + respawn_ship.
;   celestial    - planet/station-sized world objects that use the same
;                  camera-frame position model as ships.
;   overlay      - disk-loaded overlay manager.  The first pass loads PRG
;                  modules directly from unit 8 into the fixed $A000-$BFFF
;                  window; real callers land after resident code is moved
;                  below $A000.
;   cockpit      - dashboard chrome + dynamic overlays (lasers, crosshair,
;                  explosion, gauges, scanner, compass); scanner_update
;                  iterates the slot list via _su_undraw_one /
;                  _su_redraw_one helpers.
;   docked stubs - resident wrappers that load OVLDOCK and dispatch to the
;                  requested docked/status/chart page.
;   flight_loop  - animate_cobra (the per-frame in-cockpit loop) and
;                  load_commander_screen (the title/attract loop).
;   tactics      - per-ship "turn toward player" AI (tactics_update,
;                  parameterised by slot index in X).
;   stars        - parallax star backdrop.
;   audio        - SID-based engine drone + sound-effects pipeline.
;=======================================================================================
        .include "elite_math.asm"
        .include "inwk.asm"
        .include "physics.asm"
        .include "render.asm"
        .include "ships.asm"
        .include "celestial.asm"
        .include "commander.asm"
        .include "galaxy.asm"
        .include "overlay.asm"
        .include "cockpit.asm"
        .include "galactic_chart.asm"
        .include "docked_overlay_stubs.asm"
        .include "flight_loop.asm"
        .include "tactics.asm"
        .include "stars.asm"
        .include "audio.asm"

;=======================================================================================
; Graphics library (copied from m65-fcm; do not edit in place - re-sync from upstream).
;=======================================================================================
        .include "graphics/fcm.asm"
;        .include "graphics/ncm_scroll.asm"
        .include "graphics/text.asm"
        .include "graphics/bitmap.asm"
fill_hline = draw_line
        .include "graphics/rectangle.asm"
        .include "graphics/circle.asm"
        .include "graphics/ellipse.asm"
;        .include "graphics/polygon.asm"
;        .include "graphics/floodfill.asm"
