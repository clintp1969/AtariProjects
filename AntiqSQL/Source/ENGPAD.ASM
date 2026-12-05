; =============================================================================
; ENGPAD.ASM - column-aligned SELECT output.  $6100 segment.
;
; Without padding a SELECT prints each value followed by one space, so the
; columns wander.  With padding every column is as wide as its widest entry
; (the header name counts too) and columns are separated by '|':
;     ID|NAME      |TVSHOW
;     1 |SIMPSONS  |THE SIMPSONS
; The last column is not padded (no trailing spaces).
;
; When padding is used:
;   CSV OUTFILE       never (fields are comma separated, no alignment)
;   TEXT OUTFILE      always (a file has no width limit)
;   screen            only if the whole padded line fits without wrapping:
;                     total width <= RMARGN - LMARGN (39 with the margin of 0
;                     that START sets; a line that fills the row exactly
;                     would make the OS start an extra blank line)
;   Values are never cut off: a row that is too wide just isn't padded.
;
; How the widths are found (PW_PREP, from ES_DISP_INIT, before the header):
; the finished result file is read through once and every row is "printed"
; with the normal print routines in MEASURE mode (PW_MEAS = 1): the text goes
; into OBUF as usual, PW_SEP / PW_END note how many characters each column
; produced, and PW_END throws the line away instead of flushing it.  So the
; widths always match exactly what will be printed (REAL text from FASC,
; "NULL", the minus sign...).  Then the file is reopened and printed for real.
; Cost: the result file is read twice and REAL values are formatted twice.
;
; Hooks in ENGSELECT.ASM (main segment):
;   ES_DISP_INIT ends with JMP PW_PREP (was JMP ES_PRINT_HDR)
;   ES_PRINT_HDR / ES_PRINT_ROW call PW_SEP at the start of every column
;   (it prints the separator) and PW_END at the end of the line (it flushes);
;   the header line ends with PW_HEND, which shows it in inverse video on
;   the screen (never in an OUTFILE) and then does what PW_END does.
; =============================================================================

RMARGN = $53            ; OS right margin (39 = last screen column)
PW_MAX = 32             ; most columns we keep widths for (more: no padding)

; -----------------------------------------------------------------------------
; PW_PREP  Decide whether to pad and measure the column widths, then print
; the header (tail call to ES_PRINT_HDR).  Called (JMP) from ES_DISP_INIT,
; with the result file open for reading on IOCB #3 and DISP_NCOLS /
; DISP_DSTART / DISP_STRIDE set.  Leaves the file reopened at its start.
; A CIO error reopening the file goes to ES_ERR_LCLOSE (EERR, no return).
; -----------------------------------------------------------------------------
PW_PREP:
    LDA #0
    STA PW_PAD          ; default: plain output
    STA PW_MEAS
    STA DS_HAVE         ; DISTINCT: no previous row yet
    LDA OF_CSV
    BNE PWP_PLN         ; CSV: never padded
    LDA DISP_NCOLS
    CMP #PW_MAX+1
    BCC PWP_MS          ; too many columns to track: plain output
PWP_PLN:
    JMP ES_PRINT_HDR
PWP_MS:
    LDA #0
    LDX #PW_MAX-1
PWP_CLR:
    STA PW_W,X          ; every width starts at 0
    DEX
    BPL PWP_CLR
    INC PW_MEAS         ; measure mode on
    JSR ES_PRINT_HDR    ; header names set the starting widths
PWP_RD:
    JSR LM_ES           ; measure only the rows LIMIT lets through
    BCS PWP_EOF
    LDA #<READBUF       ; read the result rows like the display loop does
    LDY #>READBUF
    LDX DISP_STRIDE
    JSR LS_GETN
    BMI PWP_EOF         ; end of file
    JSR DS_SKIP         ; DISTINCT duplicate: not shown, so not measured
    BCS PWP_RD
    JSR ES_PRINT_ROW    ; measure this row
    INC ES_NROWS        ; count for LM_ES (reset below)
    BNE PWP_RD
    INC ES_NROWS+1
    JMP PWP_RD
PWP_EOF:
    LDA #0
    STA ES_NROWS        ; the display loop counts from 0 again
    STA ES_NROWS+1
    STA DS_HAVE         ; and compares from the first row again
    JSR LS_CLOS         ; rewind: close and reopen the result file
    JSR ES_FNAME_TEMP
    LDA #4
    JSR LS_OPEN
    BPL PWP_OK
    JMP ES_ERR_LCLOSE   ; CIO ERROR (EERR; does not return)
PWP_OK:
    LDA #0
    STA PW_MEAS         ; measure mode off
    LDA OF_ACT          ; TEXT OUTFILE: always pad
    BNE PWP_ON
    ; screen: PW_T = sum of the widths + one per column (the separators,
    ; plus one extra, which the limit below allows for)
    LDA #0
    STA PW_T
    TAX
PWP_SUM:
    CPX DISP_NCOLS
    BCS PWP_FIT
    LDA PW_T
    SEC                 ; carry in = the +1 for this column's separator
    ADC PW_W,X
    BCS PWP_HDR         ; over 255: certainly too wide
    STA PW_T
    INX
    BNE PWP_SUM         ; always taken (X <= PW_MAX)
PWP_FIT:
    ; real line length = PW_T - 1; it fits if PW_T - 1 <= RMARGN - LMARGN,
    ; i.e. if RMARGN - LMARGN + 1 >= PW_T
    LDA RMARGN
    SEC
    SBC LMARGN
    CLC
    ADC #1
    CMP PW_T
    BCC PWP_HDR         ; A < PW_T: too wide, plain output
PWP_ON:
    INC PW_PAD          ; PW_PAD = 1: pad
PWP_HDR:
    JMP ES_PRINT_HDR    ; print the header for real; its RTS returns to our caller

; -----------------------------------------------------------------------------
; PW_SEP  Start of column ES_SCIIDX in ES_PRINT_HDR / ES_PRINT_ROW.
; For every column but the first it ends the previous column:
;   measuring: record the previous column's width
;   padding:   pad the previous column with spaces, then print '|'
;   plain:     print OF_SEP (' ', or ',' for CSV)
; Then it notes where this column starts in OBUF (PW_ST).
; Clobbers A and X.
; -----------------------------------------------------------------------------
PW_SEP:
    LDX ES_SCIIDX
    BEQ PWS_ST          ; first column: nothing before it
    LDA PW_MEAS
    BEQ PWS_OUT
    JSR PW_REC          ; measuring: width of column X-1
    JMP PWS_ST
PWS_OUT:
    LDA PW_PAD
    BEQ PWS_PLAIN
PWS_PAD:
    LDA OLEN
    CMP #250            ; OBUF nearly full (OUTC would drop the spaces): stop
    BCS PWS_BAR
    SEC
    SBC PW_ST           ; A = characters printed for column X-1 so far
    CMP PW_W-1,X
    BCS PWS_BAR         ; reached its width
    LDA #' '
    JSR OUTC            ; OUTC keeps X
    JMP PWS_PAD
PWS_BAR:
    LDA #'|'
    BNE PWS_PUT         ; always taken
PWS_PLAIN:
    LDA OF_SEP
PWS_PUT:
    JSR OUTC
PWS_ST:
    LDA OLEN            ; this column's text starts here
    STA PW_ST
    RTS

; PW_REC  Measuring: PW_W[X-1] = max(PW_W[X-1], OLEN - PW_ST).  X >= 1.
PW_REC:
    LDA OLEN
    SEC
    SBC PW_ST
    CMP PW_W-1,X
    BCC PWR_RTS         ; not wider than before
    STA PW_W-1,X
PWR_RTS:
    RTS

; -----------------------------------------------------------------------------
; PW_END  End of a header / row line (replaces JSR FLUSH there).
; Measuring: record the last column's width and discard the line (OLEN = 0).
; Otherwise: FLUSH as before.
; -----------------------------------------------------------------------------
PW_END:
    LDA PW_MEAS
    BEQ PWE_FL
    LDX ES_SCIIDX       ; = number of columns at the end of the line
    BEQ PWE_Z
    JSR PW_REC          ; width of the last column
PWE_Z:
    LDA #0
    STA OLEN            ; throw the measured line away
    RTS
PWE_FL:
    JMP FLUSH

; -----------------------------------------------------------------------------
; PW_HEND  End of the header line (ES_PRINT_HDR).  On the screen the whole
; header is shown in inverse video (padding spaces included, so a padded
; table gets a solid title bar); then it ends like any line (PW_END).
; Not in the measuring pass and not when writing an OUTFILE.
; -----------------------------------------------------------------------------
PW_HEND:
    LDA PW_MEAS
    BNE PW_END          ; measuring: just record widths
    LDA OF_ACT
    BNE PW_END          ; OUTFILE: plain text
    LDX #0
PWH_LP:
    CPX OLEN
    BCS PW_END          ; every character done: flush
    LDA OBUF,X
    ORA #$80            ; inverse video
    STA OBUF,X
    INX
    BNE PWH_LP          ; always taken (OLEN <= 254)

; -----------------------------------------------------------------------------
; Screen paging (.PAGE) and ESC to stop output.
; PG_LINE runs after every line FLUSH puts on the screen (not OUTFILE lines,
; not the measuring pass, not the "SQL>" prompt, which goes straight to CIOOUT).
;   ESC pressed (CH = key code $1C)  -> PG_ABORT
;   .PAGE on: count the line; when BOTSCR-1 lines (23) have gone out since
;   the last pause (or the SQL> prompt), PG_WAIT shows "<return for more>" on
;   the bottom row without an EOL, so nothing scrolls away, and waits for a
;   key.  ESC there also stops; any other key erases the prompt line (ATASCII
;   $9C = delete line) and output carries on from that row.
; CH ($02FC) is where the OS keyboard handler leaves the last key code; $FF =
; none.  Nothing else reads CH while a statement runs, so a key typed during
; output stays there until we look.
; -----------------------------------------------------------------------------
CH     = $02FC          ; OS: last key code ($FF = no key)
BOTSCR = $02BF          ; OS: number of text rows (24 in GRAPHICS 0)
K_ESC  = $1C            ; key code of ESC (bits 6/7 = SHIFT/CTRL, masked off)

PG_LINE:
    LDA CH
    AND #$3F            ; ignore SHIFT / CTRL
    CMP #K_ESC
    BEQ PG_ABORT        ; ESC: stop the output
    LDA PG_ON
    BEQ PGL_RTS         ; paging off
    INC PG_CNT
    LDX PG_CNT
    INX
    CPX BOTSCR          ; PG_CNT + 1 < 24: room for more
    BCC PGL_RTS
    LDA #0
    STA PG_CNT          ; new page starts after the pause
PG_WAIT:
    LDA #<PG_MSG
    LDY #>PG_MSG
    JSR OUTS
    LDA #C_PUTCH
    JSR CIOOUT          ; prompt without EOL: the screen does not scroll
    LDA #$FF
    STA CH              ; forget keys pressed before the prompt appeared
PGW_LP:
    LDA CH
    CMP #$FF
    BEQ PGW_LP          ; wait for a key
    AND #$3F
    CMP #K_ESC
    BEQ PG_ABORT
    LDA #$FF
    STA CH              ; eat the key so it never reaches the SQL> prompt
    LDA #$9C            ; delete line: remove the prompt, cursor to its start
    JSR OUTC
    LDA #C_PUTCH
    JMP CIOOUT          ; its RTS returns to FLUSH's caller
PGL_RTS:
    RTS

; PG_ABORT  ESC: close every channel a statement or script can have open,
; drop the 6502 stack (nothing below the main loop is ever returned to), say
; STOPPED and go back to SQL>.  A running .LOAD script is stopped too.
; The table files are safe: SELECT only reads them, and the statements that
; write (DELETE, UPDATE, INSERT ... SELECT, .VACUUM, .IMPORT) print nothing
; until their files are closed.
PG_ABORT:
    LDA #$FF
    STA CH
    JSR EF_CLOS         ; #1 tables
    JSR LS_CLOS         ; #3 result file
    JSR EJ_CLOS4        ; #4 join
    JSR OB_CLOS5        ; #5 ORDER BY merge / CSV
    JSR OF_CLOSE        ; #6 OUTFILE (also sends output back to the screen)
    JSR LF_CLOS         ; #2 .LOAD script
    LDA #0
    STA DL_INMETA
    STA OLEN            ; drop any half-built line
    LDX #$FF
    TXS                 ; empty stack
    LDA #<PG_MSTOP
    LDY #>PG_MSTOP
    JSR OUTS
    JSR FLUSH
    JMP PROMPT

PG_MSG:   dta c'<return for more>',0
PG_MSTOP: dta c'STOPPED',0

; -----------------------------------------------------------------------------
; ST_NUM / ST_END  Frame a result line:  --- 12 rows returned ---
; ST_NUM prints "--- " and the 16-bit count in EI_LO/EI_HI (OUTS leaves them
; alone); the caller prints its message; ST_END prints " ---" and flushes.
; Used by SELECT, DELETE, UPDATE, INSERT/CREATE ... SELECT, .VACUUM, .IMPORT.
; -----------------------------------------------------------------------------
ST_NUM:
    LDA #<ST_D1
    LDY #>ST_D1
    JSR OUTS
    JMP OUTDEC16
ST_END:
    LDA #<ST_D2
    LDY #>ST_D2
    JSR OUTS
    JMP FLUSH
ST_D1:   dta c'--- ',0
ST_D2:   dta c' ---',0

; --- data ---
PW_MEAS: dta 0          ; 1 = measuring pass (nothing is output)
PW_PAD:  dta 0          ; 1 = pad columns and separate them with '|'
PW_ST:   dta 0          ; OBUF position where the current column started
PW_T:    dta 0          ; total width while deciding
PW_W:    dta 0,0,0,0,0,0,0,0    ; widest entry per column (PW_MAX bytes)
         dta 0,0,0,0,0,0,0,0
         dta 0,0,0,0,0,0,0,0
         dta 0,0,0,0,0,0,0,0

PG_ON:   dta 0          ; 1 = pagination enabled (toggled by .PAGE)
PG_CNT:  dta 0          ; screen lines since the last pause / SQL> prompt / .PAUSE
