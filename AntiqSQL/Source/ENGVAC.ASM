; =============================================================================
; ENGVAC.ASM - .VACUUM table : drop the rows DELETE marked (status 0).
; $6100 segment.  Reached from DLM_GO (ENGSCR.ASM), so it works at the prompt
; and inside .LOAD scripts.
;
;   pass 1  T.DAT -> SQLTEMP.TMP, live rows only (counting kept / removed)
;   pass 2  SQLTEMP.TMP -> T.DAT  (skipped when nothing was removed)
;   then    the .SCH row count is set to the kept count and the header and
;           column records are written back
; Prints "n ROWS KEPT, m REMOVED".  Errors print a message (no EERR here: we
; are not inside ENGINE) and close what is open.
; Caveat: if pass 2 fails part way, T.DAT is truncated; SQLTEMP.TMP still holds
; every live row at that point.
; =============================================================================

; -----------------------------------------------------------------------------
; VACUUM  Entry from DLM_GO (ENGSCR.ASM): .VACUUM tablename
; Reached both at the prompt and from .LOAD scripts.
; Inputs:  INBUF holds the meta-command line; DLM_WE = index past ".VACUUM".
;          SCH1 (at EI_SCH, $5500): schema buffer used for the .SCH read.
; Outputs: "n ROWS KEPT, m REMOVED" on success, or error message.
;          Jumps to DLM_CONT when done (does not use EERR: no active ENGINE).
; Algorithm:
;   pass 1 T.DAT -> SQLTEMP.TMP (live rows only); count kept/removed
;   pass 2 SQLTEMP.TMP -> T.DAT (skipped when nothing was removed)
;   then   update .SCH row count and write it back
; -----------------------------------------------------------------------------
VACUUM:
    ; --- extract the table name from INBUF (the word after ".VACUUM") ---
    LDX DLM_WE                   ; DLM_WE = INBUF index just after the command word
VC_SK:
    CPX DL_LEN                   ; DL_LEN = line length
    BCC VC_SK1                   ; not at end of line yet
    JMP VC_NOARG                 ; ran off the end without finding a name
VC_SK1:
    LDA INBUF,X
    CMP #' '                     ; skip leading spaces
    BNE VC_NM
    INX
    BNE VC_SK                    ; BNE: X never wraps past 255 for a valid INBUF line
VC_NM:
    STX VC_NS                    ; VC_NS = start of the name in INBUF
VC_NE:
    CPX DL_LEN                   ; scan until end of line or a space
    BCS VC_NEND
    LDA INBUF,X
    CMP #' '
    BEQ VC_NEND
    INX
    BNE VC_NE                    ; BNE: same wrap guard as above
VC_NEND:
    TXA
    SEC
    SBC VC_NS                    ; A = name length = end_index - start_index
    BEQ VC_NOARG                 ; zero length: no argument
    CMP #9
    BCS VC_NOARG                 ; DOS name limit is 8 chars
    STA VC_NL                    ; VC_NL = name length

    ; --- read the schema into SCH1 (alias for EI_SCH at $5500) ---
    LDA #<SCHEXT                 ; ".SCH\0"
    LDY #>SCHEXT
    JSR VC_FNAME                 ; build FNAME = H1:NAME.SCH
    LDA #4                       ; CIO open mode 4 = read
    JSR EF_OPEN
    BPL VC_S1                    ; N=0 = OK
    JSR CIO_SCAN                 ; save CIO status before the close
    JSR EF_CLOS
    JSR CIO_NF                   ; print "FILE NOT FOUND" or "CIO ERROR nnn"
    JMP DLM_CONT
VC_S1:
    LDA #<SCH1
    LDY #>SCH1
    LDX #<SCHBSZ                 ; schema buffer size (255 bytes)
    JSR EF_GETN
    JSR EF_CLOS
    LDA SCH1                     ; check magic byte [0] = 'S'
    CMP #'S'
    BNE VC_BAD
    LDA SCH1+1                   ; check magic byte [1] = 'Q'
    CMP #'Q'
    BEQ VC_P1                    ; valid schema: proceed to pass 1
VC_BAD:
    LDA #<METABAD_MSG
    LDY #>METABAD_MSG
    JMP VC_MSG
VC_NOARG:
    LDA #<METAARG_MSG
    LDY #>METAARG_MSG
    JMP VC_MSG
VC_CIO1:
    JMP VC_CIO                   ; relay: out of branch range from pass 1

    ; --- pass 1: copy live rows from T.DAT -> SQLTEMP.TMP ---
VC_P1:
    LDA #0
    STA VC_KL                    ; kept count lo
    STA VC_KH                    ; kept count hi
    STA VC_RL                    ; removed count lo
    STA VC_RH                    ; removed count hi
    STA OB_BASE                  ; OB_BASE=0: OB_FNAME builds "SQLTEMP.TMP"
    JSR OB_FNAME                 ; set FNAME = SQLTEMP.TMP (uses LS_OPEN)
    LDA #8                       ; CIO open mode 8 = write (create/truncate)
    JSR LS_OPEN                  ; open SQLTEMP.TMP for write on IOCB #3
    BMI VC_CIO1
    LDA #<DATEXT                 ; ".DAT\0"
    LDY #>DATEXT
    JSR VC_FNAME                 ; FNAME = H1:NAME.DAT
    LDA #4                       ; CIO open mode 4 = read
    JSR EF_OPEN                  ; open T.DAT for read on IOCB #1
    BMI VC_CIO1
VC_R1:
    LDA #<READBUF
    LDY #>READBUF
    LDX SCH1+5                   ; SCH1+5 = stride (row size)
    JSR EF_GETN                  ; read one row from T.DAT (IOCB #1)
    LDA IC1BLL                   ; actual bytes transferred
    CMP SCH1+5                   ; short read = EOF
    BCC VC_E1
    LDA READBUF                  ; status byte: 1=live, 0=deleted
    CMP #1
    BEQ VC_KEEP                  ; live: keep it
    INC VC_RL                    ; deleted: skip; bump 16-bit removed count
    BNE VC_R1
    INC VC_RH
    JMP VC_R1
VC_KEEP:
    LDA #<READBUF
    LDY #>READBUF
    LDX SCH1+5
    JSR LS_PUTN                  ; write the live row to SQLTEMP.TMP (IOCB #3)
    BMI VC_CIO1
    INC VC_KL                    ; bump 16-bit kept count
    BNE VC_R1
    INC VC_KH
    JMP VC_R1
VC_E1:
    JSR EF_CLOS                  ; close T.DAT (IOCB #1)
    JSR LS_CLOS                  ; close SQLTEMP.TMP (IOCB #3)
    LDA VC_RL
    ORA VC_RH
    BEQ VC_HDR                   ; no rows removed: T.DAT is already compact; skip pass 2

    ; --- pass 2: copy SQLTEMP.TMP back -> T.DAT (overwrites / truncates it) ---
    LDA #0
    JSR OB_FNAME                 ; FNAME = SQLTEMP.TMP (OB_BASE still 0)
    LDA #4                       ; CIO open mode 4 = read
    JSR LS_OPEN                  ; open SQLTEMP.TMP for read on IOCB #3
    BPL VC_OK1
    JMP VC_CIO
VC_OK1:
    LDA #<DATEXT
    LDY #>DATEXT
    JSR VC_FNAME                 ; FNAME = H1:NAME.DAT
    LDA #8                       ; CIO open mode 8 = write (create/truncate)
    JSR EF_OPEN                  ; open T.DAT for write; this truncates the old file
    BPL VC_OK2
    JMP VC_CIO
VC_OK2:
VC_R2:
    LDA #<READBUF
    LDY #>READBUF
    LDX SCH1+5
    JSR LS_GETN                  ; read one row from SQLTEMP.TMP (IOCB #3)
    LDA IC3BLL                   ; IC3BLL = actual bytes transferred on IOCB #3
    CMP SCH1+5                   ; short read = EOF on SQLTEMP.TMP
    BCC VC_E2
    LDA #<READBUF
    LDY #>READBUF
    LDX SCH1+5
    JSR EF_PUTN                  ; write the row to T.DAT (IOCB #1)
    BPL VC_OK3
    JMP VC_CIO
VC_OK3:
    JMP VC_R2
VC_E2:
    JSR EF_CLOS                  ; close T.DAT (IOCB #1)
    JSR LS_CLOS                  ; close SQLTEMP.TMP (IOCB #3)

    ; --- update .SCH row count to the kept count and write it back ---
VC_HDR:
    LDA VC_KL                    ; kept count lo -> SCH1 row count lo (bytes [6-7])
    STA SCH1+6
    LDA VC_KH                    ; kept count hi
    STA SCH1+7
    JSR VC_WSCH                  ; write SCH1 back to the .SCH file; N=0 OK, N=1 error
    BPL VC_OK5
    JMP VC_CIO
VC_OK5:

    ; --- print "n ROWS KEPT, m REMOVED" ---
    LDA VC_KL
    STA EI_LO                    ; OUTDEC16 input: 16-bit kept count
    LDA VC_KH
    STA EI_HI
    JSR ST_NUM                   ; "--- " + kept count (ENGPAD.ASM)
    LDA #<VC_M1
    LDY #>VC_M1
    JSR OUTS                     ; print " ROWS KEPT, "
    LDA VC_RL
    STA EI_LO                    ; OUTDEC16 input: 16-bit removed count
    LDA VC_RH
    STA EI_HI
    JSR OUTDEC16                 ; print removed count as decimal
    LDA #<VC_M2
    LDY #>VC_M2
    JSR OUTS                     ; print " REMOVED"
    JSR ST_END                   ; " ---" and flush
    JMP DLM_CONT                 ; return to the script / prompt loop

VC_CIO:
    JSR CIO_SCAN                 ; save the CIO error status before closing files
VC_CIO2:
    JSR EF_CLOS                  ; close IOCB #1 (may already be closed: safe)
    JSR LS_CLOS                  ; close IOCB #3 (may already be closed: safe)
    LDX #0
    JSR ENG_EMSG                 ; print "CIO ERROR nnn" using the saved status
    JMP DLM_CONT
VC_MSG:
    ; generic message path: A(lo)/Y(hi) = zero-terminated error message
    JSR OUTS
    JSR FLUSH
    JMP DLM_CONT

; VC_WSCH  Write SCH1 (the schema header + all column records) to the .SCH file.
; Output: N=0 = OK (file closed); N=1 = CIO error (file still open; caller
;         should jump to VC_CIO for cleanup).
; Also called by .IMPORT (ENGIMP.ASM) after updating the row count and NEXT_ID.
; The .SCH file size is 12 + ncol*16 bytes (ncol = SCH1[3], at most 15).
VC_WSCH:
    LDA #<SCHEXT                 ; ".SCH\0"
    LDY #>SCHEXT
    JSR VC_FNAME                 ; build FNAME = H1:NAME.SCH
    LDA #8                       ; CIO open mode 8 = write (overwrites the file)
    JSR EF_OPEN
    BMI VCW_RTS                  ; N=1 = error (file not opened; return N=1)
    LDA SCH1+3                   ; ncol: number of column records
    ASL                          ; ncol * 2
    ASL                          ; ncol * 4
    ASL                          ; ncol * 8
    ASL                          ; ncol * 16  (each column record is 16 bytes)
    CLC
    ADC #12                      ; + 12 (header size): total bytes to write
    TAX                          ; X = byte count for EF_PUTN
    LDA #<SCH1
    LDY #>SCH1
    JSR EF_PUTN                  ; write X bytes from SCH1 to the .SCH file
    BMI VCW_RTS                  ; N=1 = write error; return N=1 (file still open)
    JSR EF_CLOS                  ; close IOCB #1
    LDA #0                       ; LDA #0 clears N flag -> N=0 = success
VCW_RTS:
    RTS

; VC_FNAME  Build FNAME = .DRIVE device + uppercased table name + extension + $9B.
; Input:  A(lo)/Y(hi) = pointer to a zero-terminated extension string
;                       (e.g. SCHEXT = ".SCH\0", DATEXT = ".DAT\0").
;         VC_NS = INBUF index of the name start; VC_NL = name length.
; Output: FNAME ready for CIO OPEN; MSGP clobbered.
; Also used by VC_WSCH.  Separate from EFNAME because it reads the name from
; INBUF (the raw meta-command line) rather than from TOKBUF.
VC_FNAME:
    STA MSGP                     ; save extension pointer in MSGP (lo)
    STY MSGP+1                   ;   (hi)
    JSR DEV_DRV                  ; write .DRIVE device string into FNAME (3 chars: "H1:")
    LDA VC_NL
    STA VC_T2                    ; VC_T2 = chars left to copy (copy of VC_NL)
    LDX VC_NS                    ; INBUF index of the first name char
    LDY #3                       ; FNAME write index (after the device prefix)
VCF_NM:
    LDA INBUF,X                  ; read a char from the table name
    JSR TOUPPER                  ; table names are always uppercase in FNAME
    STA FNAME,Y
    INX
    INY
    DEC VC_T2
    BNE VCF_NM                  ; loop until all name chars are copied
    STY VC_T                     ; VC_T = FNAME write index after the name
    LDY #0                       ; Y = index into the extension string
VCF_EXT:
    LDA (MSGP),Y                 ; read next extension char
    BEQ VCF_END                  ; zero terminator: extension done
    LDX VC_T
    STA FNAME,X                  ; write extension char to FNAME
    INC VC_T
    INY
    BNE VCF_EXT                  ; BNE: extension strings are always short
VCF_END:
    LDX VC_T
    LDA #$9B                     ; ATASCII EOL terminates FNAME for CIO
    STA FNAME,X
    RTS

VC_M1:   dta c' rows kept, ',0
VC_M2:   dta c' removed',0
VACCMD:  dta c'VACUUM',0
VC_NS:   dta 0          ; table name: INBUF index
VC_NL:   dta 0          ;             length
VC_KL:   dta 0          ; rows kept
VC_KH:   dta 0
VC_RL:   dta 0          ; rows removed
VC_RH:   dta 0
VC_T:    dta 0
VC_T2:   dta 0
