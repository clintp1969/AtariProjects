; =============================================================================
; ENGDEL.ASM - DELETE FROM table [WHERE cond].  $6100 segment.
; Also the in-place row helpers shared with UPDATE (ENGUPD.ASM).
;
; Rows are only marked deleted (status byte 0), in place; a later VACUUM will
; compact the file.  The .SCH row count counts deleted rows too, so it is
; unchanged.
;
; T.DAT is opened in update mode (12) on IOCB #1.  For each row: NOTE the
; position, GET the row; if it is live and passes WHERE (or there is no
; WHERE), POINT back to the NOTEd position, PUT a single 0 status byte, then
; GET the rest of the row to land on the next one.  Verified on H: with
; NPTEST.ASM (NOTE/POINT/1-byte PUT in mode 12); POINT only ever uses values
; NOTE returned, so DOS 2.5's sector/byte positions work the same way.
; Prints "n rows deleted".
; =============================================================================

C_POINT = 37            ; XIO 37: POINT -- restore IOCB #1 file position (CIO reads IC1AX3..5)
C_NOTE  = 38            ; XIO 38: NOTE  -- capture current IOCB #1 file position into IC1AX3..5
IC1AX3  = $035C         ; AUX3-AUX5 of IOCB #1 ($0350 + $C): 3-byte sector/byte
                        ; position written by NOTE and consumed by POINT

; -----------------------------------------------------------------------------
; EDELETE  Entry from ENGINE: DELETE FROM table [WHERE cond].
; Inputs:  PL_TABS[0] = table name token; PL_WHERE = bytecode offset or $FF.
; Outputs: prints "n rows deleted"; calls ED_FINISH -> EF_CLOS.
; Uses:    IOCB #1 (update mode 12 on T.DAT); READBUF; ED_POS; EI_SCH.
; The .SCH row count is not decremented -- deleted rows still count there;
; .VACUUM is what reclaims them.
; -----------------------------------------------------------------------------
EDELETE:
    JSR ED_LOADSCH               ; read .SCH into EI_SCH; set ECOFF/ENULL/EROW
    JSR ED_OPENU                 ; open T.DAT in update mode (12) on IOCB #1
ED_ROW:
    JSR ED_NOTE                  ; NOTE: snapshot the current file position -> ED_POS
    BMI ED_ERR                   ; N=1 from CIOV = CIO error
    JSR ED_GETROW                ; read one full row (stride bytes) into READBUF; C=1 = EOF
    BCS ED_EOF
    LDA READBUF                  ; status byte: 1=live, 0=already deleted
    CMP #1
    BNE ED_ROW                   ; skip deleted rows (no POINT needed; just loop)
    JSR ED_MATCH                 ; C=1: WHERE passes (or no WHERE clause)
    BCC ED_ROW                   ; WHERE failed: advance to next row
    JSR ED_POINT                 ; POINT back to the status byte we NOTEd
    BMI ED_ERR
    LDA #0
    STA READBUF                  ; status 0 = deleted
    LDA #<READBUF
    LDY #>READBUF
    LDX #1
    JSR EF_PUTN                  ; write the 1 status byte at the POINTed position
    BMI ED_ERR
    JSR ED_INC                   ; count this deletion (ED_NL/ED_NH)
    LDX EI_SCH+5                 ; stride = row size in bytes
    DEX                          ; we PUT 1 byte; need stride-1 more to reach next row
    BEQ ED_ROW                   ; stride==1: nothing left to advance past
    LDA #<(READBUF+1)
    LDY #>(READBUF+1)
    JSR EF_GETN                  ; dummy read: advances file pointer to start of next row
    JMP ED_ROW
ED_EOF:
    LDA #<ED_MSG
    LDY #>ED_MSG
    JMP ED_FINISH

ED_ERR:
    JMP ES_ERR_LCLOSE   ; CIO error; EERR closes IOCB #1

; -----------------------------------------------------------------------------
; Shared helpers (DELETE / UPDATE)
; -----------------------------------------------------------------------------

; ED_LOADSCH  Open and read the schema for PL_TABS[0] into EI_SCH.
; Sets engine globals: ECOFF (ncol), ENULL (null-bitmap bytes per row),
; EROW (stride = row size).  Also zeroes the 16-bit counter ED_NL/ED_NH.
; Errors: table not found or bad magic -> ES_ERR_NOTBL (does not return).
; Called by EDELETE and EUPDATE before they open the .DAT file.
ED_LOADSCH:
    LDA PL_TABS                  ; table name token (index into TOKBUF)
    LDY #<SCHEXT                 ; ".SCH\0" extension string
    LDX #>SCHEXT
    JSR EFNAME                   ; build FNAME = H1:NAME.SCH + $9B
    LDA #4                       ; CIO open mode 4 = read
    JSR EF_OPEN
    BPL EDL_OK                   ; N=0 = opened OK
EDL_NOTBL:
    JMP ES_ERR_NOTBL             ; table does not exist (or magic check failed)
EDL_OK:
    LDA #<EI_SCH
    LDY #>EI_SCH
    LDX #<SCHBSZ                 ; schema buffer size (255 bytes, fits 15 columns)
    JSR EF_GETN                  ; read up to SCHBSZ bytes from the .SCH file
    JSR EF_CLOS
    LDA EI_SCH                   ; check magic byte [0] = 'S'
    CMP #'S'
    BNE EDL_NOTBL
    LDA EI_SCH+1                 ; check magic byte [1] = 'Q'
    CMP #'Q'
    BNE EDL_NOTBL
    LDA EI_SCH+3                 ; schema byte [3] = ncol (column count)
    STA ECOFF                    ; ECOFF: used by EW_PRED as column count
    LDA EI_SCH+4                 ; schema byte [4] = null-bitmap bytes per row
    STA ENULL
    LDA EI_SCH+5                 ; schema byte [5] = row stride (data bytes only)
    STA EROW                     ; EROW: used by ESPC_* display / engine scan loops
    LDA #0
    STA ED_NL                    ; zero the 16-bit modified-row counter (lo)
    STA ED_NH                    ;   (hi)
    RTS

; ED_OPENU  Open PL_TABS[0]'s .DAT for in-place update (CIO mode 12) on IOCB #1.
; Mode 12 (read/write) is needed so that NOTE/POINT/GET/PUT all work on one
; open channel.  Errors -> ED_ERR.  Also called by EUPDATE (single-table path).
ED_OPENU:
    LDA PL_TABS                  ; table name token
    LDY #<DATEXT                 ; ".DAT\0" extension
    LDX #>DATEXT
    JSR EFNAME                   ; build FNAME = H1:NAME.DAT + $9B
    LDA #12                      ; CIO open mode 12 = read+write (update in place)
    JSR EF_OPEN
    BPL EDO_RTS                  ; N=0 = OK
    JMP ED_ERR                   ; CIO error opening the data file
EDO_RTS:
    RTS

; ED_NOTE  Snapshot the current IOCB #1 file position into ED_POS (3 bytes).
; Output: N=1 means CIO error; N=0 (guaranteed by LDA #0 on success path) means OK.
; CIO fills IC1AX3..IC1AX5 with the DOS sector/byte position after XIO 38 (NOTE).
; We save it so ED_POINT can restore it before a 1-byte PUT.
ED_NOTE:
    LDA #C_NOTE                  ; XIO command 38 = NOTE
    STA IC1COM                   ; set IOCB #1 command byte
    LDX #CIOB1                   ; CIOB1 = $10 (IOCB #1 offset used by CIOV)
    JSR CIOV                     ; CIO fills IC1AX3..IC1AX5 with the file position
    BMI EDN_RTS                  ; N=1 from CIOV status = error; skip the copy
    LDA IC1AX3                   ; save the 3-byte position
    STA ED_POS
    LDA IC1AX3+1
    STA ED_POS+1
    LDA IC1AX3+2
    STA ED_POS+2
    LDA #0                       ; LDA #0 clears N flag -> caller's BMI is not taken
EDN_RTS:
    RTS

; ED_POINT  Restore IOCB #1 file position to ED_POS (a value saved by ED_NOTE).
; Output: N=1 = CIO error (from CIOV tail call); N=0 = success.
; After POINT the next PUT or GET happens at the status byte of the row
; that was current when ED_NOTE ran.
ED_POINT:
    LDA ED_POS                   ; restore the 3-byte position into the IOCB AUX regs
    STA IC1AX3                   ; CIO reads IC1AX3..IC1AX5 for the POINT command
    LDA ED_POS+1
    STA IC1AX3+1
    LDA ED_POS+2
    STA IC1AX3+2
    LDA #C_POINT                 ; XIO command 37 = POINT
    STA IC1COM
    LDX #CIOB1
    JMP CIOV                     ; tail call; N=1 from CIO status = error

; ED_GETROW  Read one row (stride bytes) from IOCB #1 into READBUF.
; Output: C=0 = full row read; C=1 = end of file (short read on Atari DOS = EOF).
; EI_SCH+5 = stride; IC1BLL = actual bytes transferred (CIO fills this after GET).
; After return: READBUF[0]=status, READBUF[1..stride-1]=null map + data.
ED_GETROW:
    LDA #<READBUF
    LDY #>READBUF
    LDX EI_SCH+5                 ; stride = row size in bytes; EF_GETN uses X as count
    JSR EF_GETN                  ; read up to X bytes from IOCB #1
    LDA IC1BLL                   ; IC1BLL = actual bytes transferred
    CMP EI_SCH+5                 ; C=0 (BCC below): short read means EOF on this DOS
    BCC EDG_EOF
    CLC                          ; full row: C=0 = success
    RTS
EDG_EOF:
    SEC                          ; short or zero read: C=1 = end of file
    RTS

; ED_MATCH  Test whether the row in READBUF satisfies the WHERE clause.
; Output: C=1 = match (or no WHERE); C=0 = row does not match.
; PL_WHERE = $FF means no WHERE clause was parsed -> always match.
; EW_PRED (ENGWHERE.ASM) evaluates the bytecode at PL_CODE+PL_WHERE and
; returns C=1 if the predicate is true for the current READBUF row.
ED_MATCH:
    LDA PL_WHERE
    CMP #$FF                     ; $FF = no WHERE clause in the plan
    BEQ EDM_YES
    JMP EW_PRED                  ; tail call: A = bytecode offset; C=1 = match
EDM_YES:
    SEC                          ; no WHERE: always a match
    RTS

; ED_INC  Increment the 16-bit modified-row counter ED_NL/ED_NH (lo/hi).
; Called once per successfully deleted (or updated) row.
ED_INC:
    INC ED_NL                    ; low byte; BNE: if no wrap, skip the carry
    BNE EDI_RTS
    INC ED_NH                    ; carry into high byte
EDI_RTS:
    RTS

; ED_FINISH  Close IOCB #1, print the count and a message, then flush.
; Input:  A(lo)/Y(hi) = zero-terminated message string (e.g. ED_MSG / UP_MSG).
; Output: C=0 (callers JMP here as a tail call; they can RTS or fall through).
; Also called from ENGUPD.ASM after UPDATE finishes.
ED_FINISH:
    STA ED_MP                    ; save message pointer before EF_CLOS clobbers A
    STY ED_MP+1
    JSR EF_CLOS                  ; close IOCB #1 (the .DAT file)
    LDA ED_NL                    ; move 16-bit count into OUTDEC16's input regs
    STA EI_LO
    LDA ED_NH
    STA EI_HI
    JSR ST_NUM                   ; "--- " + the count (ENGPAD.ASM)
    LDA ED_MP
    LDY ED_MP+1
    JSR OUTS                     ; print " rows deleted" or " rows updated"
    JSR ST_END                   ; " ---" and send the line to the screen
    CLC                          ; return C=0 for callers that check the flag
    RTS

ED_MSG:  dta c' rows deleted',0
ED_NL:   dta 0
ED_NH:   dta 0
ED_POS:  dta 0,0,0
ED_MP:   dta 0,0
