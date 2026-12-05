; =============================================================================
; ENGIMP.ASM - .IMPORT file table : append the rows of a CSV file to an
; existing table.  $6100 segment.  Reached from DLM_GO / DLM_PRECHK
; (ENGSCR.ASM), so it works at the prompt and inside .LOAD scripts.
;
; Both files are on the .DRIVE device.  The CSV is read on IOCB #5 in 255-byte
; blocks; lines end with ATASCII EOL ($9B), LF or CR LF (CR is dropped).
; Blank lines are skipped.  If line 1 is exactly the column names (as INTO
; OUTFILE ... CSV writes them) it is skipped as a header.
;
; Fields: separated by ','; "..." quotes a field ("" inside = one ").  Spaces
; around an unquoted field are dropped.  Per column:
;   empty field        NULL (an AUTO column gets the next id, like INSERT)
;   "" (quoted empty)  empty string in a CHAR column, NULL otherwise
;   INT   [+|-]digits, -32768..32767 (quotes allowed)  else TYPE MISMATCH
;   REAL  anything AFP reads completely, e.g. -3.5 or 1E5  else TYPE MISMATCH
;   CHAR  the text, cut to the column width (like INSERT)
; An explicit AUTO value raises NEXT_ID (like INSERT).
;
; Two passes: pass 0 checks every line and writes nothing; the first bad line
; stops it with "LINE n: NOT ENOUGH COLUMNS" / "TOO MANY COLUMNS" /
; "TYPE MISMATCH IN col" and NOTHING IMPORTED.  Pass 1 reads the file again and
; appends (T.DAT mode 9), then the .SCH row count / NEXT_ID are written back.
; Caveat: a CIO error part way through pass 1 leaves rows in T.DAT that the
; .SCH does not count.
;
; Buffers (PRIBUF is idle outside a join): block, line, field, 256 bytes each.
; The row is built in ROWBUF, the schema is in SCH1.
;
; Entry point: IMPORT (called from ENGSCR.ASM via DLID_I / DLPC_IMP).
; Key routines:
;   IM_WORD    - parse next blank-separated word from the command line (INBUF)
;   IM_CSVNAME - build FNAME for the CSV file from INBUF (uppercased, .DRIVE device)
;   IM_GETC    - buffered byte reader from IOCB #5 (255-byte blocks into IM_BLK)
;   IM_RDLN    - assemble one line from IM_GETC into IM_LINE; handle EOL variants
;   IM_FIELD   - extract next CSV field from IM_LINE into IM_FLD; handle quoting
;   IM_ISHDR   - decide whether line 1 is a header row to skip
;   IM_PARSE   - parse one data line into ROWBUF (the main per-row routine)
;   IM_PUTCOL  - parse a single field and store it into ROWBUF for column IM_C
;   IMC_INT    - parse an INT field (manual digit loop, range check)
;   IMC_REAL   - parse a REAL field (via AFP)
;   IMC_CHAR   - copy a CHAR field (truncate to column width)
;
; ZP used: EI_LO/EI_HI ($A0/$A1) for OUTDEC16, SRC/OUT ($CB-$CE) for EFNAME,
;          CIX/INBUFF/FR0 (FP ZP, only during AFP in IMC_REAL).
; IOCBs: #5 for the CSV file (OB_OPEN5/OB_CLOS5 from ENGORDER.ASM);
;         #1 for the table's .SCH and .DAT (EF_OPEN/GETN/PUTN/CLOS).
; Calls: VC_FNAME/VC_WSCH/VC_MSG/VC_CIO2 (ENGVAC.ASM), EJ_READ (ENGJOIN.ASM),
;        IS_RAISE (ENGINSEL.ASM) for NEXT_ID, EI_MUL10ADD (ENGINSERT.ASM),
;        OB_OPEN5/OB_CLOS5 (ENGORDER.ASM), CIO_SCAN/CIO_NF (ENGSCR.ASM).
; =============================================================================

IM_BLK  = PRIBUF            ; 256-byte block buffer for IOCB #5 reads
IM_LINE = PRIBUF+$100       ; current input line (up to 255 chars)
IM_FLD  = PRIBUF+$200       ; current field extracted from the line

; =============================================================================
; IMPORT  Entry point for .IMPORT file table.
;   Called from ENGSCR.ASM (DLID_I / DLPC_IMP) with the rest of the command
;   line in INBUF[DLM_WE..DL_LEN-1].
;
;   Steps:
;   1. Parse two words from the command line: CSV filename (max 12 chars),
;      table name (max 8 chars).
;   2. Open the table's .SCH on IOCB #1 -> SCH1; validate magic bytes.
;   3. Save NEXT_ID (IM_SIDL/H) so each pass starts with the same value.
;   4. Run pass 0: open the CSV on IOCB #5, check every line via IM_PARSE,
;      do not write anything.  First bad line -> print "LINE n: message",
;      "NOTHING IMPORTED" and stop.
;   5. If pass 0 succeeds, run pass 1: open the CSV again and the table's
;      .DAT for append (mode 9), write each ROWBUF row via EF_PUTN.
;   6. Update SCH1+6/7 (row count) and VC_WSCH (write .SCH back).
;   7. Print "n ROWS IMPORTED".
;
;   Inputs:  INBUF command line, DLM_WE = offset of first arg, DL_LEN = length
;   Outputs: target .DAT appended; .SCH rewritten; "n ROWS IMPORTED" message
;   Errors:  IM_NOARG (missing args), IM_NF (file not found), IM_CIO (I/O err)
;            IM_LERR (bad data line) -> NOTHING IMPORTED
; =============================================================================
IMPORT:
    ; --- parse the two arguments from the raw command line (INBUF) ---
    LDX DLM_WE          ; DLM_WE = offset past the ".IMPORT" word
    JSR IM_WORD         ; get first word: CSV filename
    BCS IM_NOARG        ; C=1: no word found
    CPY #13             ; length must be <= 12 ("NAME.EXT" is 8, DOS name limit)
    BCS IM_NOARG
    STA IM_FS           ; IM_FS = INBUF offset of the CSV filename
    STY IM_FL           ; IM_FL = its length
    JSR IM_WORD         ; get second word: table name
    BCS IM_NOARG
    CPY #9              ; table name <= 8 chars (DOS 8-char limit)
    BCS IM_NOARG
    STA VC_NS           ; VC_NS/VC_NL = name used by VC_FNAME to build FNAME
    STY VC_NL

    ; --- load the target table's schema into SCH1 ---
    LDA #<SCHEXT
    LDY #>SCHEXT
    JSR VC_FNAME        ; FNAME = .DRIVE device + table name + ".SCH"
    LDA #4              ; open for read
    JSR EF_OPEN
    BPL IM_S1           ; N=0: opened OK
    JSR CIO_SCAN        ; save CIO status before closing
    JSR EF_CLOS
IM_NF:
    JSR CIO_NF          ; print FILE NOT FOUND or CIO ERROR nnn
    JMP DLM_CONT        ; return to the prompt / continue the script
IM_NOARG:
    LDA #<METAARG_MSG
    LDY #>METAARG_MSG
    JMP VC_MSG          ; print "ARGUMENT REQUIRED" and continue
IM_S1:
    LDA #<SCH1
    LDY #>SCH1
    LDX #<SCHBSZ        ; read up to 255 bytes
    JSR EF_GETN
    JSR EF_CLOS
    LDA SCH1            ; validate magic byte 0
    CMP #'S'
    BNE IM_BADS
    LDA SCH1+1          ; validate magic byte 1
    CMP #'Q'
    BEQ IM_S2
IM_BADS:
    LDA #<METABAD_MSG
    LDY #>METABAD_MSG
    JMP VC_MSG          ; schema file is corrupt

IM_S2:
    ; save NEXT_ID before the passes so both passes start from the same value
    LDA SCH1+8          ; NEXT_ID lo
    STA IM_SIDL
    LDA SCH1+9          ; NEXT_ID hi
    STA IM_SIDH
    LDA #0
    STA IM_PASS         ; IM_PASS: 0 = check only, 1 = write

    ; --- two-pass loop: IM_PASSGO is entered for pass 0 and pass 1 ---
IM_PASSGO:
    JSR IM_CSVNAME      ; FNAME = .DRIVE device + CSV name (uppercased)
    JSR OB_OPEN5        ; open IOCB #5 for read (CSV file)
    BPL IM_O1           ; N=0: opened OK
    JSR CIO_SCAN
    JSR OB_CLOS5
    JMP IM_NF           ; CSV not found
IM_O1:
    LDA IM_PASS
    BEQ IM_O2           ; pass 0: no .DAT needed
    ; pass 1: open the .DAT for append
    LDA #<DATEXT
    LDY #>DATEXT
    JSR VC_FNAME        ; FNAME = table.DAT
    LDA #9              ; CIO mode 9 = append
    JSR EF_OPEN
    BPL IM_O2
    JMP IM_CIO
IM_O2:
    ; reset counters for this pass
    LDA #0
    STA IM_LNL          ; line number lo
    STA IM_LNH          ; line number hi
    STA IM_NL           ; rows counted lo
    STA IM_NH           ; rows counted hi
    STA IM_BP           ; block pointer
    STA IM_BN           ; bytes in block
    STA IM_EOF          ; end-of-file flag
    LDA IM_SIDL         ; restore NEXT_ID to the pre-import value for each pass
    STA SCH1+8
    LDA IM_SIDH
    STA SCH1+9
IM_LP:
    JSR IM_RDLN         ; read the next line into IM_LINE / IM_LL
    BCS IM_PEND         ; C=1: end of file
    INC IM_LNL          ; increment line number (1-based)
    BNE IM_L1
    INC IM_LNH
IM_L1:
    LDA IM_LL
    BEQ IM_LP           ; blank line: skip
    ; check for a header on line 1 only
    LDA IM_LNH
    BNE IM_ROW          ; line number > 255: definitely not line 1
    LDA IM_LNL
    CMP #1
    BNE IM_ROW          ; not line 1
    JSR IM_ISHDR        ; is line 1 exactly the column names?
    BCS IM_LP           ; C=1: yes, skip the header line
IM_ROW:
    JSR IM_PARSE        ; parse this line into ROWBUF; C=1 on error
    BCC IM_R1
    JMP IM_LERR         ; bad line: print error and stop
IM_R1:
    LDA IM_PASS
    BEQ IM_CNT          ; pass 0: just count, don't write
    ; pass 1: write ROWBUF to the .DAT file
    LDA #<ROWBUF
    LDY #>ROWBUF
    LDX SCH1+5          ; SCH1+5 = row stride
    JSR EF_PUTN         ; write one row on IOCB #1
    BPL IM_CNT
    JMP IM_CIO
IM_CNT:
    INC IM_NL           ; rows counted lo
    BNE IM_LP
    INC IM_NH           ; carry into hi byte
    JMP IM_LP

IM_PEND:
    JSR OB_CLOS5        ; close the CSV (IOCB #5)
    LDA IM_PASS
    BNE IM_FIN          ; pass 1 done: finalize
    INC IM_PASS         ; pass 0 done cleanly: start pass 1
    JMP IM_PASSGO
IM_FIN:
    JSR EF_CLOS         ; close the .DAT (IOCB #1)
    ; update row count in SCH1: SCH1+6/7 += IM_NH:IM_NL
    CLC
    LDA SCH1+6
    ADC IM_NL
    STA SCH1+6
    LDA SCH1+7
    ADC IM_NH
    STA SCH1+7
    JSR VC_WSCH         ; write SCH1 back to disk (NEXT_ID is already updated in SCH1+8/9)
    BPL IM_F1
    JMP IM_CIO
IM_F1:
    LDA IM_NL
    STA EI_LO
    LDA IM_NH
    STA EI_HI
    JSR ST_NUM          ; "--- " + the row count (ENGPAD.ASM)
    LDA #<IM_MDONE
    LDY #>IM_MDONE
    JSR OUTS            ; " rows imported"
    JSR ST_END          ; " ---" and flush
    JMP DLM_CONT        ; continue the script / back to the prompt

IM_CIO:
    JSR CIO_SCAN        ; save CIO status BEFORE closing channels
    JSR OB_CLOS5        ; close CSV (IOCB #5)
    JMP VC_CIO2         ; close IOCB #1 and #3, print "CIO ERROR nnn"

; --- a bad line (pass 0): print "LINE n: message [column_name]", then "NOTHING IMPORTED" ---
; Called from IM_ROW when IM_PARSE returns C=1.
; A/Y = message string pointer on entry.
IM_LERR:
    STA IM_ML           ; save message pointer lo
    STY IM_MH           ; save message pointer hi
    JSR OB_CLOS5        ; close the CSV before printing (tidy up IOCB #5)
    LDA #<IM_MLINE
    LDY #>IM_MLINE
    JSR OUTS            ; print "LINE "
    LDA IM_LNL
    STA EI_LO
    LDA IM_LNH
    STA EI_HI
    JSR OUTDEC16        ; print the line number
    LDA #':'
    JSR OUTC
    LDA #' '
    JSR OUTC
    LDA IM_ML
    LDY IM_MH
    JSR OUTS            ; print the error message text
    LDA IM_TERR
    BEQ IM_LE2          ; IM_TERR = 0: no column name to append
    ; append the column name from SCH1 (at byte offset IM_CR), trimming trailing spaces
    LDX IM_CR           ; IM_CR = offset of the current column's record in SCH1
    LDY #10             ; column names are 10 bytes wide (space-padded)
IM_LE1:
    LDA SCH1,X
    CMP #' '
    BEQ IM_LE2          ; hit a space: stop (name ends here, rest is padding)
    JSR OUTC
    INX
    DEY
    BNE IM_LE1
IM_LE2:
    JSR FLUSH           ; output the error line
    LDA #<IM_MNONE
    LDY #>IM_MNONE
    JMP VC_MSG          ; print "NOTHING IMPORTED" and continue

; -----------------------------------------------------------------------------
; IM_WORD  Scan past leading spaces and return the next word from INBUF[X].
;   Inputs:  X = current position in INBUF; DL_LEN = line length
;   Outputs: C=0 on success, A = INBUF offset of word start, Y = word length,
;            X = offset one past the end of the word
;            C=1 if no non-space characters remain
;   Clobbers: A, Y; IM_T used as a scratch byte
; -----------------------------------------------------------------------------
IM_WORD:
    CPX DL_LEN
    BCS IMW_NONE        ; at or past end of line: no word
    LDA INBUF,X
    CMP #' '
    BNE IMW_S           ; not a space: start of word
    INX
    BNE IM_WORD         ; loop to skip spaces (BNE always; X cannot wrap)
IMW_S:
    STX IM_T            ; IM_T = start of word
IMW_E:
    CPX DL_LEN
    BCS IMW_D           ; reached end of line
    LDA INBUF,X
    CMP #' '
    BEQ IMW_D           ; space: end of word
    INX
    BNE IMW_E
IMW_D:
    TXA                 ; X = end of word
    SEC
    SBC IM_T            ; length = end - start
    TAY
    LDA IM_T            ; A = start
    CLC
    RTS
IMW_NONE:
    SEC
    RTS

; IM_CSVNAME  Build FNAME = .DRIVE device prefix (3 bytes) + CSV name + $9B.
;   The CSV name is taken from INBUF[IM_FS..IM_FS+IM_FL-1] and uppercased.
;   DEV_DRV fills FNAME[0..2] with e.g. "H1:", then we append the name.
;   Inputs:  IM_FS = INBUF start of CSV name, IM_FL = its length
;   Outputs: FNAME filled and $9B-terminated
;   Clobbers: A, X, Y, IM_T
IM_CSVNAME:
    JSR DEV_DRV         ; FNAME[0..2] = .DRIVE device string (e.g. "H1:")
    LDA IM_FL
    STA IM_T            ; byte counter
    LDX IM_FS           ; source: INBUF[IM_FS]
    LDY #3              ; destination: FNAME[3] (after the device prefix)
IMC_LP:
    LDA INBUF,X
    JSR TOUPPER         ; uppercase for DOS compatibility
    STA FNAME,Y
    INX
    INY
    DEC IM_T
    BNE IMC_LP
    LDA #$9B            ; ATASCII EOL terminator for CIO
    STA FNAME,Y
    RTS

; -----------------------------------------------------------------------------
; IM_GETC  Return the next byte from the CSV file in A (C=0), or C=1 at EOF.
;   Reads IOCB #5 in 255-byte blocks into IM_BLK ($A000).  IM_BP/IM_BN track
;   the current position and bytes available in the block.  IM_EOF is set when
;   a read returns fewer than 255 bytes (last block).
;   Uses EJ_READ (ENGJOIN.ASM) which calls CIO with J_LENL/J_LENH as the
;   transfer length; uses CIOB5 ($50) as the IOCB channel offset.
;   Clobbers: A, X; preserves Y
; -----------------------------------------------------------------------------
IM_GETC:
    LDX IM_BP
    CPX IM_BN           ; is there anything left in the current block?
    BCC IMG_OK          ; yes: return the next byte
    LDA IM_EOF
    BNE IMG_END         ; IM_EOF set: file is exhausted
    ; block is empty and not at EOF: read the next block
    LDA #255
    STA J_LENL          ; request 255 bytes
    LDA #0
    STA J_LENH
    LDX #CIOB5          ; IOCB #5 channel offset ($50)
    LDA #<IM_BLK
    LDY #>IM_BLK
    JSR EJ_READ         ; fills IM_BLK; sets ICBLL to actual bytes read
    LDX #CIOB5
    LDA ICBLL,X         ; bytes actually read
    STA IM_BN           ; IM_BN = new block size
    CMP #255
    BEQ IMG_R           ; exactly 255: may be more
    INC IM_EOF          ; fewer than 255: this is the last block
IMG_R:
    LDX #0
    STX IM_BP           ; reset block pointer to start
    CPX IM_BN
    BEQ IMG_END         ; block is empty (read returned 0): EOF
IMG_OK:
    LDA IM_BLK,X        ; return the byte at the current block position
    INC IM_BP
    CLC
    RTS
IMG_END:
    SEC
    RTS

; IM_RDLN  Read the next line of text from the CSV file into IM_LINE.
;   Calls IM_GETC byte by byte.  Accumulates characters until EOL is reached:
;     $9B (ATASCII EOL) or $0A (LF) ends the line.
;     $0D (CR) is silently dropped (handles Windows CR LF line endings).
;   Characters beyond position 255 are dropped (line truncated to 255 bytes).
;   At true EOF: if there are pending characters, returns them (unterminated
;   last line is accepted); if no characters, returns C=1 (no more data).
;   Outputs: IM_LINE[0..IM_LL-1] = line text (without the EOL); C=0 on success
;            C=1 when the file is fully consumed
;   Clobbers: A, X
IM_RDLN:
    LDA #0
    STA IM_LL           ; IM_LL = current line length
IMR_LP:
    JSR IM_GETC
    BCS IMR_EOF         ; C=1: end of file
    CMP #$9B            ; ATASCII EOL?
    BEQ IMR_END
    CMP #$0A            ; Unix LF?
    BEQ IMR_END
    CMP #$0D            ; CR (part of CR LF): drop it and continue
    BEQ IMR_LP
    LDX IM_LL
    CPX #255
    BCS IMR_LP          ; line is at capacity: drop the character
    STA IM_LINE,X       ; store in IM_LINE[IM_LL]
    INC IM_LL
    JMP IMR_LP
IMR_EOF:
    LDA IM_LL
    BEQ IMR_NONE        ; EOF with no pending chars: truly done
IMR_END:
    CLC                 ; success: a line is ready in IM_LINE
    RTS
IMR_NONE:
    SEC                 ; no more lines
    RTS

; -----------------------------------------------------------------------------
; IM_FIELD  Extract the next CSV field from IM_LINE into IM_FLD / IM_FLN.
;   Starts at IM_LINE[IM_P]; updates IM_P to point past the consumed field.
;   Sets IM_Q = 1 if the field was quoted, IM_MORE = 1 if a ',' followed.
;
;   Leading spaces are skipped for unquoted fields.
;   Quoted field: begins with '"'; a "" pair inside the quotes means one '"'.
;     The closing '"' is any '"' not followed by '"'.  After the closing '"'
;     any characters up to the next ',' (or end of line) are skipped.
;   Unquoted field: everything up to ',' or end of line.
;   Trailing spaces on an unquoted field are trimmed.
;
;   Outputs: IM_FLD[0..IM_FLN-1] = field text; IM_Q; IM_MORE; IM_P advanced
;   Clobbers: A, X, Y
; -----------------------------------------------------------------------------
IM_FIELD:
    LDA #0
    STA IM_FLN          ; field length = 0
    STA IM_Q            ; not quoted
    STA IM_MORE         ; no following field yet
    LDX IM_P
IMF_SK:
    CPX IM_LL           ; past end of line?
    BCS IMF_DONE        ; yes: empty field at end of line
    LDA IM_LINE,X
    CMP #' '
    BNE IMF_1           ; non-space: start of field
    INX
    BNE IMF_SK          ; skip leading spaces (BNE always)
IMF_1:
    CMP #'"'
    BNE IMF_PLAIN       ; not '"': unquoted field
    ; --- quoted field ---
    INC IM_Q            ; IM_Q = 1 (quoted)
    INX                 ; skip the opening '"'
IMF_QL:
    CPX IM_LL
    BCS IMF_DONE        ; no closing quote before end of line: accept as-is
    LDA IM_LINE,X
    INX
    CMP #'"'
    BNE IMF_QPUT        ; not '"': regular character, store it
    ; found '"': check the next character
    CPX IM_LL
    BCS IMF_DONE        ; '"' at end of line: closing quote, done
    LDA IM_LINE,X
    CMP #'"'
    BNE IMF_QEND        ; next char is not '"': this was the closing quote
    INX                 ; "" -> one '"': skip the second '"' and store one '"'
IMF_QPUT:
    JSR IMF_PUT         ; append character to IM_FLD
    JMP IMF_QL
IMF_QEND:
    ; after the closing '"', scan forward to consume the ',' (if any)
    CPX IM_LL
    BCS IMF_DONE
    LDA IM_LINE,X
    INX
    CMP #','
    BNE IMF_QEND        ; not ',' yet: keep scanning
    INC IM_MORE         ; found ',': another field follows
    BNE IMF_DONE        ; (BNE always: IM_MORE = 1, not 0)
    ; --- unquoted field ---
IMF_PLAIN:
    CPX IM_LL
    BCS IMF_TRIM        ; end of line: go trim trailing spaces
    LDA IM_LINE,X
    INX
    CMP #','
    BEQ IMF_COM         ; found ',': field ends here
    JSR IMF_PUT         ; append character
    JMP IMF_PLAIN
IMF_COM:
    INC IM_MORE         ; ',' found: another field follows
IMF_TRIM:
    ; trim trailing spaces from the unquoted field
    LDY IM_FLN
    BEQ IMF_DONE        ; empty: nothing to trim
    LDA IM_FLD-1,Y      ; IM_FLD[IM_FLN-1] (1-based Y, so -1 gives 0-based last)
    CMP #' '
    BNE IMF_DONE
    DEC IM_FLN
    JMP IMF_TRIM
IMF_DONE:
    STX IM_P            ; save updated position
    RTS

; IMF_PUT  Append byte A to IM_FLD at index IM_FLN; increment IM_FLN.
;   No overflow check: IM_FLD is 256 bytes; a single line is at most 255 chars.
IMF_PUT:
    LDY IM_FLN
    STA IM_FLD,Y
    INC IM_FLN
    RTS

; -----------------------------------------------------------------------------
; IM_ISHDR  C=1 if the current line contains exactly the column names.
;   This matches the header line written by INTO OUTFILE ... CSV.
;   Comparison is case-insensitive.  For the line to be a header:
;     - there must be exactly ncol fields (one per column)
;     - each field must match the corresponding column name from SCH1
;     - column names in SCH1 are space-padded to 10 chars
;   If any check fails, C=0 (treat as a data row, not a header).
;   Inputs:  IM_LINE/IM_LL set by IM_RDLN; SCH1 loaded
;   Outputs: C=1 if header, C=0 otherwise
; -----------------------------------------------------------------------------
IM_ISHDR:
    JSR IM_START        ; reset IM_P=0, IM_C=0, IM_CR=12
IMH_LP:
    JSR IM_FIELD        ; extract next field into IM_FLD/IM_FLN
    LDA IM_FLN
    BEQ IMH_NO          ; empty field: not a valid column name
    CMP #11             ; column names are at most 10 chars
    BCS IMH_NO
    LDY #0
    LDX IM_CR           ; IM_CR = offset of column name in SCH1 (12 + c*16)
IMH_CMP:
    LDA IM_FLD,Y        ; field character
    JSR TOUPPER         ; case-insensitive: uppercase the field char
    CMP SCH1,X          ; compare with schema name (already uppercase)
    BNE IMH_NO
    INX
    INY
    CPY IM_FLN          ; have we compared all field characters?
    BNE IMH_CMP
    ; field exhausted: the schema name must end here too
    CPY #10
    BEQ IMH_NX          ; field is 10 chars: covers the whole name, OK
    LDA SCH1,X          ; check that the schema name has a space here
    CMP #' '
    BNE IMH_NO          ; schema name is longer than the field: mismatch
IMH_NX:
    JSR IM_NEXTC        ; advance to the next column; C=1 if that was the last
    BCS IMH_LAST        ; C=1: this was the last schema column
    LDA IM_MORE
    BNE IMH_LP          ; IM_MORE=1: there is another field, loop
    ; more schema columns but no more fields: not a header
IMH_NO:
    CLC
    RTS
IMH_LAST:
    LDA IM_MORE
    BNE IMH_NO          ; more fields than schema columns: not a header
    SEC                 ; exactly ncol fields matched: it is a header
    RTS

; IM_START  Reset state to column 0, start of line.
;   IM_P = line position, IM_C = column index (0-based),
;   IM_CR = SCH1 byte offset of column 0's record (= 12),
;   IM_TERR = 0 (no type error yet).
IM_START:
    LDA #0
    STA IM_P            ; start at beginning of the line
    STA IM_C            ; column index starts at 0
    STA IM_TERR         ; clear the type-error flag
    LDA #12             ; first column record starts at SCH1+12 (after the header)
    STA IM_CR
    RTS

; IM_NEXTC  Advance to the next column.
;   Increments IM_C and IM_CR (by 16, one schema record).
;   Sets C=1 (via CMP) when IM_C equals SCH1+3 (ncol): past the last column.
;   The CMP result flags are set so the caller can use BCS (C=1 -> last column).
IM_NEXTC:
    INC IM_C
    LDA IM_CR
    CLC
    ADC #16             ; each column record is 16 bytes
    STA IM_CR
    LDA IM_C
    CMP SCH1+3          ; SCH1+3 = ncol; C=1 when IM_C >= ncol
    RTS

; -----------------------------------------------------------------------------
; IM_PARSE  Parse one CSV data line (IM_LINE / IM_LL) into ROWBUF.
;   Zeros ROWBUF[0..stride-1], sets ROWBUF[0]=1 (live), then calls IM_FIELD
;   and IM_PUTCOL for each schema column in order.
;   After processing all columns, checks for extra fields (TOO MANY COLUMNS).
;   After each column, checks whether IM_MORE=1 (more fields available) but
;   we have no more columns (or vice versa).
;
;   Outputs: C=0 and ROWBUF ready on success
;            C=1 and A/Y = error message pointer on failure
;              NOT ENOUGH COLUMNS (IM_MORE=0 but columns remain)
;              TOO MANY COLUMNS   (IM_MORE=1 but no more columns)
;              TYPE MISMATCH IN   (IM_PUTCOL returned C=1; IM_TERR set)
;   Clobbers: A, X, Y, ROWBUF, IM_P, IM_C, IM_CR, IM_TERR, IM_FLN, IM_Q, IM_MORE
; -----------------------------------------------------------------------------
IM_PARSE:
    ; zero the entire ROWBUF (clears null bitmap and CHAR padding)
    LDA #0
    TAX
IMP_Z:
    STA ROWBUF,X
    INX
    CPX SCH1+5          ; SCH1+5 = stride
    BNE IMP_Z
    LDA #1
    STA ROWBUF          ; status byte = 1 (live row)
    JSR IM_START        ; reset IM_P, IM_C, IM_CR
IMP_COL:
    JSR IM_FIELD        ; extract next field -> IM_FLD, IM_FLN, IM_MORE
    JSR IM_PUTCOL       ; store it in ROWBUF for column IM_C; C=1 on type error
    BCS IMP_TYPE
    JSR IM_NEXTC        ; advance to next column; C=1 if we just did the last one
    BCS IMP_LAST        ; C=1: that was the last schema column
    LDA IM_MORE
    BNE IMP_COL         ; IM_MORE=1: there's another field; keep going
    ; no more fields but more columns remain
    LDA #<IM_MFEW
    LDY #>IM_MFEW       ; "NOT ENOUGH COLUMNS"
    SEC
    RTS
IMP_LAST:
    ; processed all schema columns; check for extra fields
    LDA IM_MORE
    BNE IMP_MANY        ; IM_MORE=1: extra fields remain
    CLC                 ; success
    RTS
IMP_MANY:
    LDA #<IM_MMANY
    LDY #>IM_MMANY      ; "TOO MANY COLUMNS"
    SEC
    RTS
IMP_TYPE:
    INC IM_TERR         ; flag that the error has a column name to append
    LDA #<IM_MTYPE
    LDY #>IM_MTYPE      ; "TYPE MISMATCH IN "
    SEC
    RTS

; IM_PUTCOL  Store field IM_FLD[0..IM_FLN-1] into ROWBUF for column IM_C.
;   Reads the column's metadata from SCH1 at offset IM_CR:
;     type (INT/REAL/CHAR), size (stored bytes), data offset, flags (AUTO bit)
;   Empty/null handling:
;     IM_FLN=0 (empty field):
;       - for AUTO column: auto-assign NEXT_ID and store it
;       - otherwise: set the null bit in ROWBUF[1 + c/8]
;     IM_FLN=0 and IM_Q=1 (quoted-empty "" field):
;       - CHAR column: store as empty string (IMC_VAL path with zero length)
;       - INT/REAL: NULL (same as plain empty)
;   Value handling (IMC_VAL):
;     INT:  parse decimal [+|-]digits; range check; negate if minus sign
;     REAL: copy to LBUFF, call AFP, check CIX consumed the whole field
;     CHAR: copy min(IM_FLN, IM_SZ-1) chars; store length byte first
;   C=1 on type mismatch (INT/REAL parse fails).
;   Inputs:  IM_FLD/IM_FLN/IM_Q set by IM_FIELD; IM_CR = SCH1 record offset
;   Outputs: ROWBUF updated; SCH1+8/9 (NEXT_ID) may be incremented; C=0 or 1
;   Clobbers: A, X, Y, IM_TY, IM_SZ, IM_OFF, IM_FLG, IM_T, IM_NEG, IM_ND,
;             EI_LO/EI_HI (integer parse), FR0/CIX/INBUFF/LBUFF (AFP)
IM_PUTCOL:
    LDX IM_CR           ; IM_CR = offset of this column's record in SCH1
    LDA SCH1+10,X       ; column type: 1=INT, 2=REAL, 3=CHAR
    STA IM_TY
    LDA SCH1+11,X       ; stored size in bytes
    STA IM_SZ
    LDA SCH1+12,X       ; data offset within the row
    STA IM_OFF
    LDA SCH1+13,X       ; flags byte
    STA IM_FLG
    LDA IM_FLN
    BNE IMC_VAL         ; field has content: go parse it
    ; empty field (IM_FLN = 0)
    LDA IM_Q            ; IM_Q=1 if the field was quoted (a "" empty string)
    BEQ IMC_EMPTY       ; not quoted: always NULL
    LDA IM_TY           ; quoted empty: CHAR only gets empty string treatment
    CMP #3
    BEQ IMC_VAL         ; CHAR with "": store as empty string (IMC_CHAR handles 0 len)
    ; INT or REAL with "": fall through to IMC_EMPTY (NULL)
IMC_EMPTY:
    ; field is effectively NULL; check for AUTO column
    LDA IM_FLG
    AND #1              ; bit 0 = AUTO
    BEQ IMC_NULL        ; not AUTO: mark null
    ; AUTO column: assign NEXT_ID+1 (same as plain INSERT NULL)
    INC SCH1+8          ; NEXT_ID lo
    BNE IMC_A1
    INC SCH1+9          ; carry to NEXT_ID hi
IMC_A1:
    LDX IM_OFF
    LDA SCH1+8          ; store lo byte of new NEXT_ID
    STA ROWBUF,X
    LDA SCH1+9          ; store hi byte
    STA ROWBUF+1,X
    CLC
    RTS
IMC_NULL:
    ; set null bit: bit (IM_C AND 7) of ROWBUF[1 + IM_C/8]
    LDA IM_C
    LSR
    LSR
    LSR                 ; IM_C / 8 -> byte index
    TAX
    LDA IM_C
    AND #7              ; IM_C mod 8 -> bit position
    TAY
    LDA BITMASK,Y       ; single-bit mask
    ORA ROWBUF+1,X      ; set the null bit
    STA ROWBUF+1,X
    CLC
    RTS
IMC_VAL:
    ; dispatch by type
    LDA IM_TY
    CMP #1
    BEQ IMC_INT
    CMP #2
    BNE IMC_CHAR
    JMP IMC_REAL
    ; --- CHAR ---
IMC_CHAR:
    ; copy min(field_len, col_size-1) chars; store a length byte first
    LDA IM_SZ           ; stored size = len_byte + max_chars
    SEC
    SBC #1              ; max_chars = IM_SZ - 1
    CMP IM_FLN
    BCC IMC_C1          ; max_chars < field_len: truncate
    LDA IM_FLN          ; max_chars >= field_len: use field_len
IMC_C1:
    LDX IM_OFF
    STA ROWBUF,X        ; store length byte
    STA IM_T            ; IM_T = chars to copy
    LDY #0
IMC_CL:
    CPY IM_T
    BCS IMC_CD
    LDA IM_FLD,Y
    STA ROWBUF+1,X      ; store char (after the length byte)
    INX
    INY
    BNE IMC_CL
IMC_CD:
    CLC
    RTS

    ; --- INT field parser ---
    ; Accepts [+|-]digits where the value fits in -32768..32767.
    ; Uses EI_MUL10ADD (ENGINSERT.ASM) for accumulation.
    ; Range guard: if EI_HI > $0C (3276), or EI_HI = $0C and EI_LO >= $CD,
    ; the next multiply-by-10 would overflow (3277*10 = 32770 > 32767).
IMC_INT:
    LDA #0
    STA EI_LO           ; accumulator lo
    STA EI_HI           ; accumulator hi
    STA IM_NEG          ; IM_NEG: 1 if negative
    STA IM_ND           ; IM_ND: digit count (must be >= 1)
    TAY                 ; Y = field scan index
    LDA IM_FLD          ; first character
    CMP #'-'
    BNE IMI_PL
    INC IM_NEG          ; negative sign
    INY
    BNE IMI_LP          ; (BNE always; skip sign char)
IMI_PL:
    CMP #'+'
    BNE IMI_LP          ; no sign: start digits
    INY                 ; skip '+' sign
IMI_LP:
    CPY IM_FLN
    BCS IMI_END         ; all field characters consumed
    LDA IM_FLD,Y
    SEC
    SBC #'0'            ; convert ASCII digit to 0-9
    CMP #10
    BCS IMI_BAD         ; not a digit: bad INT
    STA IM_T            ; save digit
    ; range guard: if accumulator > 3276 the next *10+digit would exceed 32767
    LDA EI_HI
    CMP #$0C            ; $0C = 12 (hi byte of 3276)
    BCC IMI_OK          ; hi < $0C: safe
    BNE IMI_BAD         ; hi > $0C: overflow
    LDA EI_LO
    CMP #$CD            ; $CD = 205; 3276 lo byte = $CC; $0C$CD = 3277
    BCS IMI_BAD         ; EI_HI:EI_LO >= 3277: would overflow
IMI_OK:
    LDA IM_T
    JSR EI_MUL10ADD     ; EI_HI:EI_LO = EI_HI:EI_LO * 10 + digit
    INY
    INC IM_ND           ; count digits
    BNE IMI_LP          ; (BNE always; IM_ND wraps only past 255 digits)
IMI_END:
    LDA IM_ND
    BEQ IMI_BAD         ; no digits at all: bad INT
    ; post-loop: check for the special case -32768 (hi byte = $80, lo = $00)
    LDA EI_HI
    BPL IMI_SIGN        ; hi byte bit 7 clear: magnitude <= 32767, OK
    ; magnitude hi bit set: only valid if it is exactly $8000 = 32768 and IM_NEG
    LDA IM_NEG
    BEQ IMI_BAD         ; positive 32768 overflows INT
    LDA EI_LO
    BNE IMI_BAD         ; not exactly $0000: overflow
    LDA EI_HI
    CMP #$80
    BNE IMI_BAD         ; not exactly $80: overflow
    ; -32768 is valid: fall through to IMI_SIGN; IM_NEG=1 so negate runs,
    ; but negating $8000 wraps back to $8000 (two's complement), which is correct
IMI_SIGN:
    LDA IM_NEG
    BEQ IMI_ST          ; positive: store as-is
    ; negate: 0 - EI_HI:EI_LO
    SEC
    LDA #0
    SBC EI_LO
    STA EI_LO
    LDA #0
    SBC EI_HI
    STA EI_HI
IMI_ST:
    LDX IM_OFF
    LDA EI_LO
    STA ROWBUF,X        ; store INT lo byte
    LDA EI_HI
    STA ROWBUF+1,X      ; store INT hi byte
    LDA IM_FLG
    AND #1              ; bit 0 = AUTO
    BEQ IMI_GOOD
    ; explicit value into an AUTO column: raise NEXT_ID in SCH1
    LDA EI_LO
    STA IS_VL
    LDA EI_HI
    STA IS_VH
    JSR IS_RAISE        ; raise SCH1+8/9 (IS_RAISE uses EI_SCH+8/9; this is SCH1 = EI_SCH)
IMI_GOOD:
    CLC
    RTS
IMI_BAD:
    SEC                 ; type mismatch
    RTS

    ; --- REAL field parser ---
    ; Copies the field to LBUFF, appends $9B, sets INBUFF and CIX, calls AFP.
    ; AFP parses LBUFF starting at CIX and leaves the result in FR0.
    ; The field must be fully consumed (CIX must equal IM_FLN) to ensure
    ; the entire field is a valid number (no trailing garbage).
    ; LBUFF is 128 bytes; we reject fields >= 100 chars to stay safe.
    ; AFP uses ZP $D4-$FF (CIX=$F2, INBUFF=$F3/$F4, FR0=$D4-$D9).
IMC_REAL:
    LDA IM_FLN
    CMP #100            ; guard: LBUFF is 128 bytes; 100 is a safe limit
    BCS IMI_BAD
    LDY #0
IMR_CP:
    LDA IM_FLD,Y        ; copy field text to LBUFF
    STA LBUFF,Y
    INY
    CPY IM_FLN
    BNE IMR_CP
    LDA #$9B
    STA LBUFF,Y         ; AFP needs an ATASCII EOL to know where the number ends
    LDA #<LBUFF
    STA INBUFF          ; INBUFF ($F3/$F4) = pointer to the text AFP reads
    LDA #>LBUFF
    STA INBUFF+1
    LDA #0
    STA CIX             ; CIX ($F2) = character index; AFP starts at 0
    JSR AFP             ; parse LBUFF[CIX..] -> FR0; C=1 on error
    BCS IMI_BAD
    LDA CIX             ; AFP advances CIX past the parsed number
    CMP IM_FLN          ; did AFP consume all IM_FLN characters?
    BNE IMI_BAD         ; no: trailing garbage (e.g. "3.14x") -> type mismatch
    LDX IM_OFF
    LDY #0
IMR_ST:
    LDA FR0,Y           ; copy the 6-byte BCD result from FR0 to ROWBUF
    STA ROWBUF,X
    INX
    INY
    CPY #6
    BNE IMR_ST
    CLC
    RTS

; --- message strings ---
IMPCMD:   dta c'IMPORT',0        ; keyword matched in ENGSCR.ASM dispatch
IM_MLINE: dta c'LINE ',0
IM_MFEW:  dta c'NOT ENOUGH COLUMNS',0
IM_MMANY: dta c'TOO MANY COLUMNS',0
IM_MTYPE: dta c'TYPE MISMATCH IN ',0  ; IM_TERR=1 means column name follows
IM_MNONE: dta c'NOTHING IMPORTED',0
IM_MDONE: dta c' rows imported',0

; --- state variables ---
IM_FS:    dta 0         ; INBUF offset of the CSV filename
IM_FL:    dta 0         ; length of the CSV filename
IM_PASS:  dta 0         ; current pass: 0 = check only, 1 = write
IM_SIDL:  dta 0         ; NEXT_ID lo byte at the start of the import (before either pass)
IM_SIDH:  dta 0         ; NEXT_ID hi byte
IM_LNL:   dta 0         ; current line number lo (1-based, for error messages)
IM_LNH:   dta 0         ; current line number hi
IM_NL:    dta 0         ; rows processed successfully lo
IM_NH:    dta 0         ; rows processed successfully hi
IM_BP:    dta 0         ; current byte position within IM_BLK (block pointer)
IM_BN:    dta 0         ; number of bytes valid in IM_BLK (last read count)
IM_EOF:   dta 0         ; nonzero after the last block has been read
IM_LL:    dta 0         ; current line length (set by IM_RDLN)
IM_P:     dta 0         ; current parse position within IM_LINE (set by IM_FIELD)
IM_FLN:   dta 0         ; field length (set by IM_FIELD)
IM_Q:     dta 0         ; 1 if the field was quoted
IM_MORE:  dta 0         ; 1 if a ',' follows this field (another field on this line)
IM_C:     dta 0         ; current column index (0-based)
IM_CR:    dta 0         ; SCH1 byte offset of the current column's record (12 + 16*IM_C)
IM_TY:    dta 0         ; current column type (1=INT, 2=REAL, 3=CHAR)
IM_SZ:    dta 0         ; current column stored size in bytes
IM_OFF:   dta 0         ; current column data offset within the row
IM_FLG:   dta 0         ; current column flags byte (bit 0 = AUTO)
IM_NEG:   dta 0         ; 1 if the INT field has a leading '-'
IM_ND:    dta 0         ; number of digits scanned in the INT parser
IM_TERR:  dta 0         ; 1 when the error is TYPE MISMATCH (column name should be appended)
IM_ML:    dta 0         ; saved error message pointer lo (in IM_LERR)
IM_MH:    dta 0         ; saved error message pointer hi
IM_T:     dta 0         ; general scratch byte (char counter, temp value)
