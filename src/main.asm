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
; binaries under temp_c64_elite/ are reference assets used during porting.
; They are NOT touched at build time -- everything the build needs (math
; tables, ship blueprints, title music, all string pools) is inlined as
; .byte data in src/ or src/bank1/.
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
VIC_RASTER              = $D012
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
VIC4_SCRNPTRMB          = $D063
VIC4_COLPTRLSB          = $D064
VIC4_COLPTRMSB          = $D065
VIC4_COLPTRBNK          = $D066
VIC4_COLPTRMB           = $D067
VIC4_CHARPTRLSB         = $D068
VIC4_CHARPTRMSB         = $D069
VIC4_CHARPTRBNK         = $D06A
VIC4_CHARPTRMB          = $D06B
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

; Runtime display buffers must avoid the C65 KERNAL/DOS variable range at
; $10000-$11FFF, bank-1 blueprints at $12000, and the color-RAM mirror at
; $1F800-$1FFFF on real hardware.
SCREEN_RAM              = $16000
SCREEN_RAM_ALT          = $16800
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

BOOT_SAFE_CPU_PORT_01   = $85
BOOT_SAFE_D030_VALUE    = $64
BOOT_SETTLE_FRAMES      = 24

;---------------------------------------------------------------------------------------
; DRAWSTR <label>, <row>, <col>, <color> -- shorthand for a draw_petscii_string
; call. All resident UI strings live in CPU-visible RAM; no MAP gymnastics.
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
        cli

        ; Xemu cold autoload can enter with slightly different legacy banking
        ; state than a reset followed by RUN"*". Normalize the state we know
        ; KERNAL/HYPPO disk I/O tolerates on real hardware before boot LOADs.
        lda #BOOT_SAFE_CPU_PORT_01
        sta $01
        sta boot_cpu_port_01
        lda #BOOT_SAFE_D030_VALUE
        sta $D030
        sta boot_d030
        jsr boot_settle_before_loads

        ; --- Boot-time overlay load to Attic RAM ---
        ;
        ; Must happen BEFORE `sei`, before `lda #65; sta $00`, and before any
        ; custom MAP. We're entering main_entry via BASIC65's `BANK 0 : SYS
        ; 8210`, so interrupts are still on, the CPU is in whatever speed
        ; BASIC was using, and the default boot MAP (KERNAL/HYPPO at $E000,
        ; DOS at $2000-$BFFF) is still in effect -- the only configuration
        ; in which KERNAL/HYPPO LOAD works. The c128-emu-m65 host loader has
        ; the same constraint and follows the same pattern.
        ;
        ; boot_load_overlays KERNAL-LOADs each overlay PRG into a low-RAM
        ; staging buffer and DMA-copies the staged bytes into the overlay's
        ; Attic slot. After return all overlays live in Attic; further swap
        ; ops are pure DMA, MAP-state-independent.
        jsr boot_load_overlays

        sei

        ; MEGA65 boots in C64-compat mode at 3.5MHz; switch to native 40MHz so the
        ; rotation/projection math actually keeps up with a 320x200 frame.
        lda #65
        sta $00

        ; Install the runtime MAP: unmaps $A000-$BFFF (which the boot map had
        ; pointing at MEGA65 DOS workspace ROM) so resident RAM and the shared
        ; overlay window are CPU-visible bank 0 RAM. KERNAL stays mapped at
        ; $E000 for the BASIC-restore path on quit.
        jsr setup_runtime_map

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
        jsr reset_new_commander_state

        ; --- Attract screen: cockpit chrome + tumbling Cobra. The OVLTITLE
        ;     overlay owns the banner / "Load New Commander" prompt / tumble
        ;     loop. Returns when the player presses Y / N / STOP.
        jsr setup_cockpit_chrome
        sei                                     ; cockpit owns KERNAL/BASIC scratch
        jsr show_title_screen
        lda title_load_requested
        beq _main_after_title_load
        jsr show_title_load_commander_screen
_main_after_title_load:

        ; --- Game entry. Re-init chrome from scratch to clear the attract
        ;     page, then enter the docked Commander Status page explicitly.
        ;     launch (called via F1) rebuilds the cockpit chrome for flight.
        jsr setup_cockpit_chrome
        jsr bay_init
        jsr show_status_screen
        jsr animate_cobra
        lda game_exit_reason
        cmp #GAME_EXIT_TITLE
        beq _main_title
        lda #$37                        ; restore BASIC+KERNAL before returning
        sta $01
        cli

        lda #MODE_BASIC
        jsr set_screen_mode
        rts


;---------------------------------------------------------------------------------------
; boot_settle_before_loads - wait briefly before the boot overlay LOAD batch.
;
; Manual reset + RUN"*" gives the virtual drive / KERNAL display state a small
; quiet period before our code starts issuing a dozen KERNAL LOADs. Cold
; emulator autoload can jump into the program immediately, so wait a few
; raster frames here while IRQs are enabled and before we touch custom MAPs.
;---------------------------------------------------------------------------------------
boot_settle_before_loads:
        ldx #BOOT_SETTLE_FRAMES
_bsbl_wait_zero:
        lda VIC_RASTER
        bne _bsbl_wait_zero
_bsbl_wait_advance:
        lda VIC_RASTER
        beq _bsbl_wait_advance
        dex
        bne _bsbl_wait_zero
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
        jsr player_sync_fuel_gauge_state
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
; SNE - Elite's 32-byte sine lookup table, lifted from upstream LODATA.bin
; (file offset 960, length 32; lives at $0AC0 in the original C64 layout).
; Bytes are int(256 * abs(sin((I / 64) * 2 * PI)) + 0.5) for I in 0..31;
; FMLTU2 / SIN(A) in the original use this as their ground truth.
;---------------------------------------------------------------------------------------
sne_table:
        .byte $00, $19, $32, $4a, $62, $79, $8e, $a2, $b5, $c6, $d5, $e2, $ed, $f5, $fb, $ff
        .byte $ff, $ff, $fb, $f5, $ed, $e2, $d5, $c6, $b5, $a2, $8e, $79, $62, $4a, $32, $19

;---------------------------------------------------------------------------------------
; ACT - Elite's 32-byte arctangent lookup table, lifted from upstream LODATA.bin
; (file offset 992, length 32; immediately after SNE at $0AE0 in the original).
; Each entry is the angle (scaled to 0..31 = 0..pi/4) for an index t * 32
; where t = P/Q.
;---------------------------------------------------------------------------------------
act_table:
        .byte $00, $01, $03, $04, $05, $06, $08, $09, $0a, $0b, $0c, $0d, $0f, $10, $11, $12
        .byte $13, $14, $15, $16, $17, $18, $19, $19, $1a, $1b, $1c, $1d, $1d, $1e, $1f, $1f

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
;                  blueprint cache + DMA helper, render_one_ship.
;   ships        - per-ship persistent state + the per-slot LUTs
;                  (ship_orient/pos/self/speed/blueprint/cam_dest/scan)
;                  + respawn_ship.
;   celestial    - planet/sun state and station safe-zone/docking behaviour;
;                  station movement/render/scanner use the generic ship slot.
;   static_text  - resident static UI strings + strlen helper. Everything
;                  used by resident code (HUD, hyperspace, charts, market,
;                  data, inventory, buy/sell/equip, status) lives here.
;   cockpit      - dashboard chrome + dynamic overlays (lasers, crosshair,
;                  explosion, gauges, scanner, compass); scanner_update
;                  iterates the slot list via _su_undraw_one /
;                  _su_redraw_one helpers.
;   docked stubs - stable show_* entry points for status/chart/trade pages.
;                  They currently jump to resident screen bodies directly.
;   flight_loop  - animate_cobra (the per-frame in-cockpit loop) and
;                  load_commander_screen (the title/attract loop).
;   tactics      - per-ship "turn toward player" AI (tactics_update,
;                  parameterised by slot index in X).
;   stars        - parallax star backdrop.
;   audio        - SID-based engine drone + sound-effects pipeline.
;=======================================================================================
; galactic_chart.asm, status_screen.asm, docked_screens.asm and the docked
; string pool live in the OVLDOCK / OVLSTAT overlays under src/overlays/,
; not in the resident image. screen_routes.asm provides resident draw_*_screen
; aliases pointing at the overlay window so the dispatch code stays the same.

; Low-level graphics helpers live in a boot-loaded bank-0 PRG at $1400.
; Import their fixed labels so resident and overlays can call them directly.
        .include "../target/lowgfx_imports.lbl"

        .include "screen_routes.asm"
        .include "elite_math.asm"
        .include "inwk.asm"
        .include "physics.asm"
        .include "render.asm"
        .include "ships.asm"
        .include "celestial.asm"
        .include "commander.asm"
        .include "galaxy.asm"
        .include "cockpit.asm"
        .include "flight_loop.asm"
        .include "tactics.asm"
        .include "stars.asm"
        .include "audio.asm"
        .include "static_text.asm"

        .cerror * > OVL_WINDOW_BASE, "resident image overlaps OVL_WINDOW_BASE"
