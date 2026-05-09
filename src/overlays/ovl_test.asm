;=======================================================================================
; OVLTEST - minimal overlay payload
;
; This is only a disk/loading proof.  It deliberately avoids calling resident
; routines so it can be assembled independently before we formalise a resident
; overlay API table.
;=======================================================================================

        .cpu "45gs02"

        * = $A000

overlay_entry:
        inc $D020                       ; visible if we ever call OVERLAY_TEST
        rts
