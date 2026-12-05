; =============================================================================
; ENGOUTF.ASM - SELECT ... INTO OUTFILE('name', TEXT|CSV).  $6100 segment.
;
; The result (header line + rows) goes to H1:NAME (name uppercased, as given:
; 'testsort' -> H1:TESTSORT, 'sort.csv' -> H1:SORT.CSV) instead of the
; screen; only "n rows returned" is still shown.  Lines end CR LF (DOS).
;   TEXT  fields separated by a space, NULL written as NULL (as on screen)
;   CSV   fields separated by ',', CHAR values in double quotes with embedded
;         quotes doubled, NULL written as an empty field
; While OF_ACT is set, FLUSH (ANTIQSQL.ASM) hands the line to OF_FLUSH.
; OUTFILE / TEXT / CSV are matched as plain names, not keywords.
; =============================================================================

CIOB6  = $60            ; IOCB #6 offset for CIOV: 6 * $10 = $60 (IOCB #6 base $03A0)

; -----------------------------------------------------------------------------
; LM_PARSE  From PSELECT after ORDER BY:  [LIMIT n]  then INTO OUTFILE.
; n is a whole number 0-65535 kept in LM_L/LM_H; no LIMIT = $FFFF.  LIMIT is
; matched as a name (like OUTFILE), not a keyword.  The display loop
; (ES_DISP), the padding measure pass (PW_PREP) and INSERT/CREATE ... SELECT
; (IS_RUN) stop once n rows are done, so LIMIT applies after ORDER BY and
; GROUP BY and the row count shows the rows actually returned.
; -----------------------------------------------------------------------------
LM_PARSE:
    LDA #$FF
    STA LM_L
    STA LM_H            ; default: no limit
    LDA #<LM_W
    LDY #>LM_W
    JSR OF_WORD
    BCS LMP_GO
    JMP OF_PARSE        ; no LIMIT
LMP_GO:
    LDA #T_NUM
    LDY #M_VALUE
    JSR EXPT            ; A = the number token
    TAX
    LDA TOKBUF+2,X
    STA OF_P            ; 1-based start in INBUF (OF_P/OF_L are free here)
    LDA TOKBUF+3,X
    STA OF_L            ; digit count
    LDA #0
    STA LM_L
    STA LM_H
LMP_DIG:
    LDX OF_P
    LDA INBUF-1,X
    SEC
    SBC #'0'
    CMP #10
    BCS LMP_BAD         ; not a digit (e.g. 2.5)
    PHA
    ASL LM_L            ; value * 2
    ROL LM_H
    LDA LM_L
    STA LM_TL
    LDY LM_H
    ASL LM_L            ; value * 8
    ROL LM_H
    ASL LM_L
    ROL LM_H
    LDA LM_L            ; * 8 + * 2 = * 10
    CLC
    ADC LM_TL
    STA LM_L
    TYA
    ADC LM_H
    STA LM_H
    PLA                 ; + digit
    CLC
    ADC LM_L
    STA LM_L
    BCC LMP_NX
    INC LM_H
LMP_NX:
    INC OF_P
    DEC OF_L
    BNE LMP_DIG
    JMP OF_PARSE
LMP_BAD:
    LDA #M_VALUE
    JMP PERRM

; LM_ES   C=1 when ES_NROWS has reached the LIMIT (display, measure pass).
; LM_CHK  C=1 when the count A(lo)/X(hi) has reached the LIMIT.
LM_ES:
    LDA ES_NROWS
    LDX ES_NROWS+1
LM_CHK:
    CMP LM_L
    BNE LMC_NO
    CPX LM_H
    BNE LMC_NO
    SEC
    RTS
LMC_NO:
    CLC
    RTS

LM_W:    dta c'LIMIT',0
LM_L:    dta $FF        ; LIMIT n lo ($FFFF = none)
LM_H:    dta $FF
LM_TL:   dta 0          ; value * 2 while parsing

; -----------------------------------------------------------------------------
; OF_PARSE  Called from PSELECT after the column list: optionally consume
;   INTO OUTFILE ( 'name' , TEXT|CSV )
; Stores the file name token in OF_TOK and the mode in OF_MODE (1=TEXT, 2=CSV).
; If INTO is absent, returns immediately with OF_MODE still 0 (from PARSE reset).
; Errors on bad syntax -> PERRM (does not return).
; Note: OUTFILE, TEXT, CSV are matched as plain identifiers (not keywords) so
; they don't collide with column names.
; -----------------------------------------------------------------------------
OF_PARSE:
    LDA #K_INTO
    JSR ACCKW                    ; optional: consume INTO keyword; C=1 if present
    BCC OFP_RTS                  ; not present: no OUTFILE clause
    LDA #<OF_WOUT
    LDY #>OF_WOUT
    JSR OF_WORD                  ; expect the identifier "OUTFILE"
    BCC OFP_BAD
    LDA #'('
    JSR EXPSYM                   ; expect '('
    LDA #T_STR
    LDY #M_VALUE
    JSR EXPT                     ; expect a string literal: the file name; A = token index
    STA OF_TOK                   ; remember which token holds the name
    LDA #','
    JSR EXPSYM
    LDA #<OF_WTEXT
    LDY #>OF_WTEXT
    JSR OF_WORD                  ; try "TEXT"
    LDA #1
    BCS OFP_TYPE                 ; matched TEXT: mode 1
    LDA #<OF_WCSV
    LDY #>OF_WCSV
    JSR OF_WORD                  ; try "CSV"
    BCC OFP_BAD                  ; neither: syntax error
    LDA #2                       ; matched CSV: mode 2
OFP_TYPE:
    STA OF_MODE                  ; OF_MODE: 1 TEXT, 2 CSV
    LDA #')'
    JMP EXPSYM                   ; expect ')' (tail call; EXPSYM errors on mismatch)
OFP_RTS:
    RTS
OFP_BAD:
    LDA #M_VALUE
    JMP PERRM

; OF_WORD  Try to consume the current token as the identifier A(lo)/Y(hi).
; The comparison is case-insensitive; the keyword string is uppercase and
; zero-terminated.  Advances the parse pointer on a match.
; Output: C=1 = matched and consumed; C=0 = not a match (pointer unchanged).
; Uses MSGP (ZP, shared with OUTS) as a pointer to the keyword string.
OF_WORD:
    STA MSGP                     ; MSGP = pointer to keyword string (lo)
    STY MSGP+1                   ;   (hi)
    LDX PT                       ; PT = current token offset in TOKBUF
    LDA TOKBUF,X                 ; token type byte
    CMP #T_ID                    ; must be an identifier
    BNE OFW_NO
    LDA TOKBUF+3,X               ; TOKBUF[+3] = token length
    STA OF_L
    LDA TOKBUF+2,X               ; TOKBUF[+2] = 1-based start in INBUF
    STA OF_P
    LDY #0                       ; Y = index into the keyword string
OFW_LP:
    LDA OF_L                     ; chars remaining in token
    BEQ OFW_END                  ; all token chars matched
    LDX OF_P                     ; OF_P = 1-based INBUF offset (INBUF-1,X = INBUF[OF_P-1])
    LDA INBUF-1,X
    JSR TOUPPER                  ; case-insensitive: uppercase the source char
    CMP (MSGP),Y                 ; compare against the keyword char
    BNE OFW_NO
    INC OF_P
    DEC OF_L
    INY
    JMP OFW_LP
OFW_END:
    LDA (MSGP),Y                 ; next keyword char must be 0 (end of string)
    BNE OFW_NO                   ; keyword is longer than the token: not a match
    JSR ADVANCE                  ; consume the token (advance PT)
    SEC                          ; C=1 = matched
    RTS
OFW_NO:
    CLC                          ; C=0 = not matched; PT unchanged
    RTS

OF_WOUT:  dta c'OUTFILE',0
OF_WTEXT: dta c'TEXT',0
OF_WCSV:  dta c'CSV',0

; -----------------------------------------------------------------------------
; OF_OPEN  Called from EI_SELECT before printing the column-name header.
; Every SELECT comes through here, so it also resets OF_SEP / OF_CSV / OF_ACT
; to safe defaults even when there is no OUTFILE clause.
; Output: C=1 = open failed (bad file name or CIO error); C=0 = OK.
; If OF_MODE=0 (no OUTFILE), just resets the state and returns C=0.
; -----------------------------------------------------------------------------
OF_OPEN:
    LDA #' '
    STA OF_SEP                   ; TEXT separator (also the default)
    LDA #0
    STA OF_ACT                   ; not writing to a file yet
    STA OF_CSV                   ; not in CSV mode
    LDA OF_MODE
    BNE OFO_GO                   ; OUTFILE was parsed: open the file
    CLC                          ; no OUTFILE clause: nothing to open
    RTS
OFO_GO:
    ; build FNAME = .DRIVE device + uppercased file name + $9B
    LDX OF_TOK                   ; token index of the string literal
    LDA TOKBUF+3,X               ; token length (name chars, no quotes)
    BEQ OFO_BAD                  ; empty name: reject
    CMP #13                      ; name must fit: device "H1:" (3) + name <= 12 chars
    BCS OFO_BAD
    STA OF_L                     ; chars left to copy
    LDA TOKBUF+2,X               ; 1-based INBUF start of the name
    STA OF_P
    JSR DEV_DRV                  ; write .DRIVE device prefix ("H1:" etc.) into FNAME
    LDY #3                       ; FNAME write index (after the 3-char device prefix)
OFO_NM:
    LDX OF_P
    LDA INBUF-1,X                ; read a char from the name token
    JSR TOUPPER                  ; names are stored uppercase
    STA FNAME,Y
    INY
    INC OF_P
    DEC OF_L
    BNE OFO_NM
    LDA #$9B                     ; ATASCII EOL terminates the FNAME string for CIO
    STA FNAME,Y
    ; open FNAME for write (create/truncate) on IOCB #6
    LDX #CIOB6
    LDA #C_OPEN
    STA ICCOM,X
    LDA #<FNAME
    STA ICBAL,X                  ; buffer address lo
    LDA #>FNAME
    STA ICBAH,X                  ; buffer address hi
    LDA #8                       ; AUX1 = 8 = write (create/truncate)
    STA EJ_AX1,X
    LDA #0                       ; AUX2 = 0
    STA EJ_AX2,X
    JSR CIOV                     ; BMI = negative status = CIO error
    BMI OFO_BAD
    INC OF_ACT                   ; OF_ACT=1: FLUSH will now redirect to the file
    LDA OF_MODE
    CMP #2                       ; CSV mode?
    BNE OFO_OK
    INC OF_CSV                   ; OF_CSV=1: enable quote/double-quote logic
    LDA #','
    STA OF_SEP                   ; CSV field separator
OFO_OK:
    CLC
    RTS
OFO_BAD:
    SEC
    RTS

; OF_CLOSE  Close the output file and restore normal (screen) output.
; Called at end of EI_SELECT and also from EERR (error cleanup).
; If OF_ACT=0 (no file open), returns immediately.
; Tail-calls CIOV for the C_CLOSE so the last status is returned to callers.
OF_CLOSE:
    LDA #' '
    STA OF_SEP                   ; reset separator to space (TEXT default)
    LDA #0
    STA OF_CSV                   ; clear CSV flag
    LDA OF_ACT                   ; is a file open?
    BEQ OFC_RTS                  ; no: nothing to close
    LDA #0
    STA OF_ACT                   ; clear the flag before the CIOV call
    LDX #CIOB6
    LDA #C_CLOSE
    STA ICCOM,X
    JMP CIOV                     ; tail call: close IOCB #6
OFC_RTS:
    RTS

; OF_FLUSH  Write OBUF (the pending output line) + CR LF to IOCB #6.
; Called from FLUSH (ANTIQSQL.ASM) while OF_ACT is set, in place of the normal
; screen write.  OUTC guarantees OLEN <= 254, so both CR ($0D) and LF ($0A)
; fit before the 256-byte OBUF boundary.
; Lines end CR LF (DOS convention) rather than the Atari's ATASCII $9B.
OF_FLUSH:
    LDY OLEN                     ; Y = current fill level (0..254)
    LDA #$0D
    STA OBUF,Y                   ; append CR
    INY
    LDA #$0A
    STA OBUF,Y                   ; append LF
    INY
    STY OLEN                     ; update length to include the two terminator bytes
    LDX #CIOB6
    LDA #C_PUTCH                 ; CIO command: write block of characters
    STA ICCOM,X
    LDA #<OBUF
    STA ICBAL,X                  ; source buffer lo
    LDA #>OBUF
    STA ICBAH,X                  ; source buffer hi
    LDA OLEN
    STA ICBLL,X                  ; byte count lo
    LDA #0
    STA ICBLH,X                  ; byte count hi
    JSR CIOV                     ; write OLEN bytes to the output file
    LDA #0
    STA OLEN                     ; reset the output buffer for the next line
    RTS

; --- display hooks called by ES_PRINT_ROW / ES_PRINT_COL; all preserve X and Y ---

; OF_QUOTE  Emit a double-quote before and after a CHAR column value in CSV mode.
; In TEXT mode (OF_CSV=0) this is a no-op; the column is printed without quotes.
OF_QUOTE:
    LDA OF_CSV                   ; CSV mode?
    BEQ OFQ_RTS                  ; no: skip the quote
    LDA #'"'
    JMP OUTC                     ; output the opening (or closing) '"'
OFQ_RTS:
    RTS

; OF_OUTCH  Output one character of a CHAR column value.
; In CSV mode a '"' inside the value is doubled (RFC 4180 escaping).
; In TEXT mode it is output as-is.
; Input: A = the character to output.  Preserves X, Y.
OF_OUTCH:
    LDY OF_ACT                   ; writing to an OUTFILE?  (Y is free here;
    BEQ OFH_SCR                  ;  the caller's loop uses X)
    AND #$7F                     ; files get plain text: drop INVERSE()'s bit 7
OFH_SCR:
    CMP #'"'                     ; is this a double-quote?
    BNE OFH_OUT                  ; no: just output it
    LDA OF_CSV                   ; CSV mode?
    BEQ OFH_Q                    ; no: skip the extra quote
    LDA #'"'
    JSR OUTC                     ; CSV: output the first (prefix) '"' for doubling
OFH_Q:
    LDA #'"'                     ; re-load the char (A was clobbered by OF_CSV check)
OFH_OUT:
    JMP OUTC                     ; output the character (original or second quote)

; OF_NULL  Output a NULL column value.
; TEXT / screen: prints the word "NULL".  CSV: outputs nothing (empty field).
OF_NULL:
    LDA OF_CSV                   ; CSV mode?
    BNE OFN_RTS                  ; yes: empty field -> output nothing
    LDA #<WN20
    LDY #>WN20
    JMP OUTS                     ; TEXT: print "NULL" (WN20 is the "NULL" string)
OFN_RTS:
    RTS

; --- data ---
OF_MODE: dta 0          ; parse: 0 none, 1 TEXT, 2 CSV (reset by PARSE)
OF_TOK:  dta 0          ; parse: file name token
OF_ACT:  dta 0          ; 1 = FLUSH writes to the file
OF_CSV:  dta 0          ; 1 = CSV quoting / empty NULLs
OF_SEP:  dta ' '        ; field separator used by the display code
OF_L:    dta 0
OF_P:    dta 0
