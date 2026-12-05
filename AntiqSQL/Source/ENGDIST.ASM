; =============================================================================
; ENGDIST.ASM - SELECT DISTINCT.  $6100 segment.
;
; DISTINCT rides on the ORDER BY sort:
;   1. ES_FLUSH_PROJ sends batches to OB_FLUSH when DS_ACT is set, even with
;      no ORDER BY keys.
;   2. OB_FLUSH normalizes every row of the batch (DS_NROW): value bytes of
;      NULL columns and CHAR bytes past the length are zeroed, and hidden
;      GROUP BY key columns are blanked completely.  After that, two rows with
;      equal visible values are byte-for-byte equal from offset 2 (null
;      bitmap) to the end (the 2-byte row number in front is ignored).
;   3. The sort and the merge compare with DS_CMP: the ORDER BY keys first
;      (OB_CMP), and on a tie the raw bytes, so identical rows end up next to
;      each other.  Output order without ORDER BY is therefore arbitrary.
;   4. Readers of the result (display, the padding measure pass, INSERT ...
;      SELECT) call DS_SKIP, which drops a row equal to the one before it
;      (kept in MRGBUF, idle once the sort is done).
; With GROUP BY, DISTINCT applies to the grouped rows: DS_ACT stays 0 during
; phase 1 (that sort, and GB_PASS's group compare, use plain OB_CMP) and
; GB_PASS sets it for phase 2.  ORDER BY on a GROUP BY key that is not
; selected does not order a DISTINCT result (standard SQL forbids it anyway).
; =============================================================================

; DS_SETUP  From OB_SETUP, after the sort keys are resolved.
DS_SETUP:
    LDA PL_FLAGS
    AND #F_DISTINCT
    STA DS_ON           ; nonzero = DISTINCT
    LDX GB_N
    BEQ DSS_1
    LDA #0              ; GROUP BY: not during phase 1 (GB_PASS turns it on)
DSS_1:
    STA DS_ACT
    LDA ES_RCOL         ; projected columns: named list ...
    LDX PL_NCOL
    BNE DSS_2
    LDA EI_SCH+3        ; ... or SELECT * (schema columns)
DSS_2:
    STA DS_NCOL
    LDX GB_N
    BEQ DSS_3
    LDA GB_VIS          ; GROUP BY: columns from GB_VIS on are hidden keys
DSS_3:
    STA DS_NVIS
    RTS

; DS_NROW  From OB_FLUSH's pointer loop: normalize batch row X (OBPL/OBPH).
DS_NROW:
    LDA DS_ACT
    BNE DSN_GO
    RTS
DSN_GO:
    LDA OBPL,X
    STA OB_PA
    LDA OBPH,X
    STA OB_PA+1
; DS_NORM  Normalize the projected row at OB_PA (see the file header).
; Clobbers A, X, Y, OB_J, EVEC.
DS_NORM:
    LDA #0
    STA OB_J
    STA DS_J
    JSR OB_COLOFF       ; offset of column 0; the others follow back to back
    STA DS_OFF
DSN_LP:
    LDA DS_J
    CMP DS_NCOL
    BCS DSN_RTS
    STA OB_J
    JSR OB_COLREC       ; EVEC -> this column's record
    LDY #11
    LDA (EVEC),Y
    CLC
    ADC DS_OFF
    STA DS_E            ; end of this column's bytes
    LDA DS_J            ; null bit: byte 2 + j/8, mask BITMASK[j & 7]
    LSR
    LSR
    LSR
    CLC
    ADC #2
    STA DS_NB
    LDA DS_J
    AND #7
    TAX
    LDA BITMASK,X
    LDY DS_NB
    LDX DS_J
    CPX DS_NVIS
    BCC DSN_VIS
    EOR #$FF            ; hidden column: clear its null bit, zero its bytes
    AND (OB_PA),Y
    STA (OB_PA),Y
    BCS DSN_ALL         ; always taken (C still set from CPX)
DSN_VIS:
    AND (OB_PA),Y
    BNE DSN_ALL         ; NULL: zero the value bytes
    LDY #10
    LDA (EVEC),Y
    CMP #3
    BNE DSN_NX          ; INT / REAL: nothing to do
    LDY DS_OFF          ; CHAR: zero from just past the last character
    LDA (OB_PA),Y       ; length
    SEC
    ADC DS_OFF          ; + offset + 1
    BCC DSN_Z           ; (a bad length past 255 just skips the padding)
    BCS DSN_NX
DSN_ALL:
    LDA DS_OFF
DSN_Z:
    TAY
    LDA #0
DSN_ZL:
    CPY DS_E
    BCS DSN_NX
    STA (OB_PA),Y
    INY
    BNE DSN_ZL
DSN_NX:
    LDA DS_E
    STA DS_OFF          ; next column starts where this one ends
    INC DS_J
    JMP DSN_LP
DSN_RTS:
    RTS

; DS_CMP  OB_CMP, then (DISTINCT only) the raw row bytes on a tie.
;   Same results as OB_CMP: A = $FF (N=1) A first, 0 (Z=1) equal, 1 B first.
DS_CMP:
    JSR OB_CMP
    BNE DSC_R
    LDA DS_ACT
    BEQ DSC_R           ; not DISTINCT: equal (A = 0, Z = 1)
    LDY #2
DSC_LP:
    CPY ES_PSTRIDE
    BCS DSC_EQ
    LDA (OB_PA),Y
    CMP (OB_PB),Y
    BNE DSC_DF
    INY
    BNE DSC_LP
DSC_EQ:
    LDA #0
DSC_R:
    RTS
DSC_DF:
    LDA #1              ; C=1: A's byte is larger -> B first
    BCS DSC_R
    LDA #$FF
    RTS

; DS_SKIP  After a result row is read into READBUF.  C=1: same as the row
; before (skip it); C=0: keep it (it is remembered in MRGBUF).
; Callers reset DS_HAVE to 0 before their first row.
DS_SKIP:
    LDA DS_ACT
    BEQ DSK_NO
    LDA DS_HAVE
    BEQ DSK_CP
    LDY #2
DSK_LP:
    CPY ES_PSTRIDE
    BCS DSK_DUP         ; every byte equal: a duplicate
    LDA READBUF,Y
    CMP MRGBUF,Y
    BNE DSK_CP
    INY
    BNE DSK_LP
DSK_DUP:
    RTS                 ; C=1
DSK_CP:
    LDY #0
DSK_C1:
    LDA READBUF,Y
    STA MRGBUF,Y
    INY
    CPY ES_PSTRIDE
    BCC DSK_C1
    STY DS_HAVE         ; nonzero: a previous row exists
DSK_NO:
    CLC
    RTS

DS_ON:   dta 0          ; nonzero = SELECT DISTINCT
DS_ACT:  dta 0          ; nonzero = DISTINCT active for the current sort / output
DS_HAVE: dta 0          ; nonzero = MRGBUF holds the previous output row
DS_NCOL: dta 0          ; projected columns (incl. hidden GROUP BY keys)
DS_NVIS: dta 0          ; visible columns
DS_J:    dta 0          ; DS_NORM: column index
DS_OFF:  dta 0          ;          column start
DS_E:    dta 0          ;          column end
DS_NB:   dta 0          ;          null-bitmap byte offset
