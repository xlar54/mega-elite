;=======================================================================================
; lowgfx.asm - bank-0 low-memory graphics helpers.
;
; This PRG is linked at $1400 and loaded at boot. Keeping the pixel/line/text
; helpers in normal bank-0 RAM lets resident code call them with plain JSRs
; while freeing the high resident image below the overlay window.
;=======================================================================================

        .cpu "45gs02"

LOWGFX_BASE = $1400

BORDERCOL               = $D020
BACKCOL                 = $D021
VIC4_KEY                = $D02F
VIC3_CTRL               = $D031
VIC4_CTRL               = $D054
VIC4_LINESTPLSB         = $D058
VIC4_LINESTPMSB         = $D059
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

SCREEN_RAM              = $16000
CHAR_DATA               = $40000
CHAR_CODE_BASE          = $1000
PTR                     = $FC

MODE_BASIC              = 0
MODE_BITMAP40           = 3

        * = LOWGFX_BASE

        .include "graphics/fcm.asm"
        .include "graphics/text.asm"
        .include "graphics/bitmap.asm"
fill_hline = draw_line
        .include "graphics/rectangle.asm"
        .include "graphics/circle.asm"
        .include "graphics/ellipse.asm"

lowgfx_end:

LOWGFX_BODY_SIZE = lowgfx_end - LOWGFX_BASE

        .cerror * > $2000, "LOWGFX overflows $1400-$1FFF"
        .cerror LOWGFX_BODY_SIZE > $0BFE, "LOWGFX staging copy would overlap $1400; move the stage buffer"
