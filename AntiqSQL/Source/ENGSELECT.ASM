; =============================================================================
; ENGSELECT.ASM - Single-table SELECT scan, projection, and display.
; Included by ENGINE.ASM (via ANTIQSQL.ASM) in the main $2800 code segment.
;
; This file also holds the WHERE/expression evaluator's opcode jump tables
; (EWJT_LO / EWJT_HI) and the static data (BITMASK, DISP_STRIDE, TEMPDAT,
; error strings) shared with ENGWHERE.ASM and ENGREAL.ASM.  Those two files
; assemble separately in the $6100 segment but their labels resolve globally.
;
; Main entry point called by ENGINE (ENGINE.ASM):
;   EI_SELECT      -- executes a SELECT statement end-to-end.
;
; Routines called from other modules:
;   ES_FLUSH_PROJ  -- called from EJ_EMIT (ENGJOIN.ASM) and AG code.
;   ES_PROJECT     -- called from EJ_EMIT and AG code.
;   ES_PRINT_HDR   -- called from ES_DISP_INIT (tail-call).
;   ES_PRINT_ROW   -- called from EJ_RUN result display (ENGJOIN.ASM).
;   ES_PRINT_COL   -- called from ES_PRINT_ROW.
;   ES_SCAN_EOF    -- jumped to by EJ_RUN when the join scan finishes.
;   ES_ERR_CLOSE   -- jumped to on a mid-scan CIO error.
;
; IOCBs:
;   IOCB #1 ($350)  source .SCH then .DAT reads (EF_OPEN / EF_GETN / EF_CLOS).
;   IOCB #3 ($370)  SQLTEMP.TMP: write during scan, read for display
;                   (LS_OPEN / LS_CLOS / LS_GETN in META.ASM).
;   IOCB #6 ($3A0)  INTO OUTFILE output (OF_OPEN / OF_CLOSE in ENGOUTF.ASM).
;
; Key ZP variables (see ENGINE.ASM for full definitions):
;   ES_PBUSED_L/H $93/$94  PROJBUF fill count (bytes) during scan;
;                          repurposed as display col-count / data-start by ESDI.
;   ES_PSTRIDE    $95      projected row stride (bytes).
;   ES_RCOL       $96      expanded column count (after T.* wildcard expansion).
;   ES_ROWNUM_L/H $97/$98  source .DAT row counter (all rows, incl. deleted).
;   EWPC          $99      WHERE bytecode program counter (EW_EVAL).
;   EWSP          $9A      WHERE evaluation stack pointer.
;   ES_SCIIDX     $9B      display column iterator.
;   ES_PROJP      $9C/$9D  ZP pointer into PROJBUF.
;   EI_SZ         $9F      byte offset of the current column within READBUF.
;   EVEC          $EC/$ED  pointer to the current schema column record in EI_SCH.
;   ECIDX         $EB      column loop counter (project / stride-calc phases).
;
; Buffers:
;   PROJBUF  $5A00  1 KB spool; flushed to SQLTEMP.TMP when it fills.
;   READBUF  $5800  current source row during scan; projected row during display.
;   EI_SCH   $5500  schema; for a JOIN holds the merged T1+T2 schema.
;   COLBUF   $5420  projection map: COLBUF[j] = schema column index for column j.
; =============================================================================

; =============================================================================
; EI_SELECT  Execute a SELECT statement.
; Called by ENGINE (ENGINE.ASM) for K_SELECT statements.
; Calls EJ_PRESWAP first so a RIGHT JOIN is converted to a swapped LEFT JOIN.
;
; Flow:
;   1. Open NAME.SCH (IOCB #1, mode 4) and read schema into EI_SCH.
;      Validate 'S','Q' magic bytes; error EM_NOTBL if the file is missing.
;   2. If PL_NTAB >= 2 (JOIN): EJ_SETUP merges both schemas into EI_SCH.
;   3. Build ALIASTAB entry 0 (alias_tok / name_tok / schema pointer).
;   4. Compute ES_PSTRIDE:
;        SELECT * -> schema stride - 1 (drop status) + 2 (row-number prefix).
;        Column list -> ES_CALC_PSTRIDE: build COLBUF, sum col sizes, add bitmap.
;   5. OB_SETUP (ENGORDER.ASM): resolve ORDER BY keys into projected columns.
;   6. Open SQLTEMP.TMP for write (IOCB #3, mode 8 = create/truncate).
;   7. Open NAME.DAT for read (IOCB #1, mode 4).
;   8. Scan loop: for each live row that passes WHERE (EW_PRED):
;        aggregates with no GROUP BY -> AG_ACCUM only;
;        otherwise project (ES_PROJECT) and flush PROJBUF if full.
;      For a JOIN, EJ_RUN handles the inner scan; it jumps to ES_SCAN_EOF.
;   9. Close NAME.DAT; AG_FINISH; flush remaining PROJBUF; close SQLTEMP write.
;  10. Reopen SQLTEMP for read.  If IS_MODE != 0: hand off to IS_RUN (ENGINSEL).
;  11. Otherwise: OF_OPEN; ES_DISP_INIT (header); display rows; OF_CLOSE.
;  12. Print "n rows returned"; return carry clear.
;
; Errors go through EERR (ENGINE.ASM) which unwinds the stack and never returns.
; =============================================================================
EI_SELECT:
    JSR EJ_PRESWAP      ; RIGHT JOIN -> swapped LEFT JOIN (ENGJOIN.ASM)

    ; --- load schema ---
    LDA PL_TABS         ; table name token offset (PL_TABS+0)
    LDY #<SCHEXT        ; ".SCH" extension string (ENGUTIL.ASM)
    LDX #>SCHEXT
    JSR EFNAME          ; build "H1:NAME.SCH" in FNAME (ENGUTIL.ASM)
    LDA #4              ; CIO mode 4 = open for read
    JSR EF_OPEN         ; open via IOCB #1 (ENGUTIL.ASM)
    BPL ES_EOP_OK       ; N clear = success (CIO status < 128)
    JMP ES_ERR_NOTBL    ; schema not found -> TABLE NOT FOUND
ES_EOP_OK:
    LDA #<EI_SCH        ; destination buffer
    LDY #>EI_SCH
    LDX #<SCHBSZ        ; max 255 bytes (SCHBSZ = 255 in META.ASM)
    JSR EF_GETN         ; read up to SCHBSZ bytes; actual count in IC1BLL
    JSR EF_CLOS         ; close IOCB #1 (re-opened below for .DAT)

    ; validate 'S','Q' magic bytes at EI_SCH[0..1]
    LDA EI_SCH+0
    CMP #'S'
    BNE ES_MAGIC_FAIL
    LDA EI_SCH+1
    CMP #'Q'
    BEQ ES_MAGIC_OK
ES_MAGIC_FAIL:
    JMP ES_ERR_NOTBL    ; not a valid .SCH -> TABLE NOT FOUND
ES_MAGIC_OK:
    ; JOIN: load the second schema and merge both into EI_SCH (ENGJOIN.ASM)
    ; PL_NTAB < 2 means single table (CMP sets C if PL_NTAB >= 2)
    LDA PL_NTAB
    CMP #2
    BCC ES_NOJOIN
    JSR EJ_SETUP        ; merges T2 schema; expands EI_SCH to hold all columns
ES_NOJOIN:

    ; --- build ALIASTAB entry 0 for the FROM table ---
    ; ALIASTAB: 4 entries x 4 bytes: [alias_tok, name_tok, sch_lo, sch_hi]
    ; Used by EJ_QRANGE / EI_FINDTOK to map "T.col" qualifiers to schema ranges.
    LDA PL_TABS+1       ; alias_tok ($FF if no alias given in FROM clause)
    STA ALIASTAB+0
    LDA PL_TABS+0       ; name_tok (token offset of the table name)
    STA ALIASTAB+1
    LDA #<EI_SCH        ; schema pointer for this table
    STA ALIASTAB+2
    LDA #>EI_SCH
    STA ALIASTAB+3
    ; slots 1-3 unused; $FF in alias_tok marks a slot as empty
    LDA #$FF
    STA ALIASTAB+4      ; slot 1 alias_tok
    STA ALIASTAB+8      ; slot 2 alias_tok
    STA ALIASTAB+12     ; slot 3 alias_tok

    ; extract schema fields into ZP (safe across CIOV since they live in $80-$A1)
    LDA EI_SCH+3        ; schema[3] = ncol
    STA ECOFF           ; ECOFF ($EA) = ncol (used as a column count limit)
    LDA EI_SCH+4        ; schema[4] = null bitmap bytes per row
    STA ENULL           ; ENULL ($E9)
    LDA EI_SCH+5        ; schema[5] = row stride (status + null bytes + data)
    STA EROW            ; EROW ($E8) = stride

    ; --- compute projected row stride ---
    LDA PL_NCOL         ; 0 = SELECT *, nonzero = explicit column list
    BNE ES_PSTRIDE_N
    ; SELECT *: each result row is [row_num_lo][row_num_hi][READBUF[1..stride-1]]
    ; (the status byte READBUF[0] is dropped).  So projected stride = stride - 1 + 2.
    LDA EROW            ; schema stride (includes status byte)
    CLC
    ADC #1              ; -1 (drop status) + 2 (row-number prefix) = net +1
    STA ES_PSTRIDE
    JMP ES_PSTRIDE_OK
ES_PSTRIDE_N:
    JSR ES_CALC_PSTRIDE ; named columns: build COLBUF, sum col sizes, sets ES_PSTRIDE
ES_PSTRIDE_OK:
    LDA ES_PSTRIDE
    STA DISP_STRIDE     ; non-ZP copy survives CIOV trashing EROW ($E8)
    JSR OB_SETUP        ; ORDER BY: resolve keys -> projected col offsets (ENGORDER.ASM)

    ; --- init row counter to $FFFF so the first INC wraps to 0 ---
    ; Row numbers are 0-based; ES_ROWNUM is incremented before the first use.
    LDA #$FF
    STA ES_ROWNUM_L
    STA ES_ROWNUM_H

    ; --- open SQLTEMP.TMP for write (IOCB #3, mode 8 = create/truncate write) ---
    ; ES_FNAME_TEMP builds FNAME to either SQLTEMP.TMP or SQLTMP2.TMP depending
    ; on how many ORDER BY merge passes have run (OB_CUR in ENGORDER.ASM).
    JSR ES_FNAME_TEMP
    LDA #8              ; CIO mode 8 = open for write (create/truncate)
    JSR LS_OPEN         ; open IOCB #3 (LS_OPEN/CLOS/GETN in META.ASM)
    BPL ES_ELP_OK       ; N clear = success
    JMP ES_ERR_LCLOSE_PRE
ES_ELP_OK:

    ; --- open source .DAT for read (IOCB #1, mode 4) ---
    LDA PL_TABS         ; table name token offset (same as for the .SCH open)
    LDY #<DATEXT        ; ".DAT" extension string (ENGUTIL.ASM)
    LDX #>DATEXT
    JSR EFNAME          ; build "H1:NAME.DAT" in FNAME
    LDA #4              ; CIO mode 4 = open for read
    JSR EF_OPEN         ; open via IOCB #1
    BPL ES_DAT_OK
    JMP ES_ERR_LCLOSE_PRE
ES_DAT_OK:
    ; init PROJBUF fill count to 0; also reload ES_PSTRIDE from DISP_STRIDE.
    ; The reload is a leftover from when ES_* lived in the CIOV-trashed $CB-$D1;
    ; they are now at $93-$95 which CIOV does not touch, but the reload is harmless.
    LDA #0
    STA ES_PBUSED_L
    STA ES_PBUSED_H
    LDA DISP_STRIDE     ; safe copy of ES_PSTRIDE
    STA ES_PSTRIDE
    ; two-table join: EJ_RUN takes over the scan and jumps to ES_SCAN_EOF when done
    LDA PL_NTAB
    CMP #2              ; CMP: C set if PL_NTAB >= 2
    BCC ES_SCAN
    JMP EJ_RUN          ; JOIN scan (ENGJOIN.ASM); rejoins at ES_SCAN_EOF

    ; --- scan loop: read one row at a time ---
ES_SCAN:
    LDA #<READBUF
    LDY #>READBUF
    LDX EI_SCH+5        ; reload stride from schema buf (EROW=$E8 is trashed by CIOV)
    JSR EF_GETN         ; CIO: read exactly stride bytes into READBUF
    LDA IC1BLL          ; IC1BLL = actual bytes transferred (IOCB #1 low count)
    CMP EI_SCH+5        ; did we get a full row?  (BCS = unsigned >=)
    BCS ES_ROW_OK
    JMP ES_SCAN_EOF     ; short read (or 0) means EOF or error; end of data
ES_ROW_OK:
    ; count all rows (live and deleted) so ROWNUM matches the .DAT file position.
    ; A 16-bit increment: INC low byte; if it wraps to 0 (BNE not taken), carry into high byte.
    INC ES_ROWNUM_L
    BNE ES_SCAN_RNINC
    INC ES_ROWNUM_H
ES_SCAN_RNINC:
    LDA READBUF         ; READBUF[0] = row status: 1 = live, 0 = deleted
    CMP #1
    BNE ES_SCAN         ; skip deleted rows (status != 1)

    ; WHERE filter
    LDA PL_WHERE        ; $FF means no WHERE clause was parsed
    CMP #$FF
    BEQ EW_PASS         ; no WHERE: every live row passes
    JSR EW_PRED         ; run bytecode evaluator (ENGWHERE.ASM); C=1 = row passes
    BCC ES_SCAN         ; C=0: row rejected (false or NULL predicate)
EW_PASS:
    ; aggregate without GROUP BY: accumulate but do NOT project a row
    LDA AG_FOLD         ; AG_FOLD = 1 when there are aggregates with no GROUP BY
    BEQ ES_NOAGG
    JSR AG_ACCUM        ; fold this row into the accumulators (ENGGROUP.ASM)
    JMP ES_SCAN
ES_NOAGG:

    ; flush check: would adding one more projected row overflow PROJBUF (1 KB)?
    ; ES_PBUSED + ES_PSTRIDE >= $0400?  Carry from the low-byte add tells us.
    LDA ES_PBUSED_L
    CLC
    ADC ES_PSTRIDE
    STA EI_DST          ; low byte result (EI_DST=$CE is free here; used as scratch)
    LDA ES_PBUSED_H
    ADC #0              ; propagate carry from low byte into high byte
    CMP #4              ; high byte >= 4 means total >= $0400 = 1024
    BCC ES_NO_FLUSH
    JSR ES_FLUSH_PROJ   ; write PROJBUF to SQLTEMP.TMP; C=1 on error
    BCS ES_ERR_CLOSE    ; flush failed: close and report error
ES_NO_FLUSH:
    JSR ES_PROJECT      ; append this row to PROJBUF
    JMP ES_SCAN

ES_ERR_CLOSE:
    JSR EF_CLOS
    JMP ES_ERR_LCLOSE

ES_SCAN_EOF:
    ; reached here by the short-read check above, or by JMP from EJ_RUN (JOIN scan).
    JSR EF_CLOS         ; close source .DAT (IOCB #1)
    JSR AG_FINISH       ; aggregates: project the one accumulated result row (or no-op)

    ; flush any rows remaining in PROJBUF
    LDA ES_PBUSED_L     ; ORA: sets Z=1 only when both bytes are 0
    ORA ES_PBUSED_H
    BEQ ES_SKIP_FINAL   ; Z=1: nothing left to flush
    JSR ES_FLUSH_PROJ
    BCS ES_ERR_LCLOSE
ES_SKIP_FINAL:
    JSR LS_CLOS         ; close SQLTEMP.TMP write (IOCB #3)

    ; --- reopen SQLTEMP.TMP for read (IOCB #3, mode 4) ---
    ; ES_FNAME_TEMP must rebuild FNAME: the scan just had NAME.DAT in it.
    JSR ES_FNAME_TEMP   ; rebuild FNAME for the result file (SQLTEMP or SQLTMP2)
    LDA #4
    JSR LS_OPEN
    BMI ES_ERR_LCLOSE_PRE

    LDA IS_MODE         ; IS_MODE != 0: INSERT..SELECT or CREATE..AS SELECT
    BEQ ES_NOIS
    JMP IS_RUN          ; hand rows to ENGINSEL.ASM; it returns carry clear to ENGINE
ES_NOIS:
    ; --- INTO OUTFILE: open the output file (no-op if no OUTFILE clause) ---
    JSR OF_OPEN         ; OF_OPEN: open IOCB #6 if INTO OUTFILE was parsed
    BCC ES_OF_OK        ; C=0 = opened or no-op
    JMP ES_ERR_LCLOSE
ES_OF_OK:
    ; precompute display parameters and print the column name header line
    JSR ES_DISP_INIT    ; sets DISP_NCOLS / DISP_DSTART; calls ES_PRINT_HDR

    ; --- display loop: read one projected row at a time from SQLTEMP.TMP ---
ES_DISP:
    JSR LM_ES           ; LIMIT reached? (ENGOUTF.ASM)
    BCS ES_DISP_EOF
    LDA #<READBUF       ; destination: reuse READBUF for the display read
    LDY #>READBUF
    LDX DISP_STRIDE     ; projected row stride (DISP_STRIDE = non-ZP copy of ES_PSTRIDE)
    JSR LS_GETN         ; read one projected row from IOCB #3
    BMI ES_DISP_EOF     ; N set = CIO error or EOF (status byte $88 or similar)
    JSR DS_SKIP         ; DISTINCT: same as the previous row? (ENGDIST.ASM)
    BCS ES_DISP
    ; 16-bit increment: INC low; carry into high if low wraps to 0
    INC ES_NROWS
    BNE ES_DISP_CNT
    INC ES_NROWS+1
ES_DISP_CNT:
    JSR ES_PRINT_ROW    ; print one row to screen (and INTO OUTFILE if open)
    JMP ES_DISP
ES_DISP_EOF:
    JSR LS_CLOS         ; close SQLTEMP.TMP read (IOCB #3); file left on disk
    JSR OF_CLOSE        ; close INTO OUTFILE if open (ENGOUTF.ASM)

    ; print "n rows returned" using OUTDEC16 (unsigned 16-bit decimal)
    LDA ES_NROWS        ; row count lo -> EI_LO:EI_HI for OUTDEC16
    STA EI_LO
    LDA ES_NROWS+1
    STA EI_HI
    JSR ST_NUM          ; "--- " + the count (ENGPAD.ASM)
    LDA #<ES_ROWSMSG
    LDY #>ES_ROWSMSG
    JSR OUTS            ; " rows returned"
    JSR ST_END          ; " ---" and flush
    CLC                 ; success: carry clear back to ENGINE
    RTS

ES_ERR_LCLOSE_PRE:
ES_ERR_LCLOSE:
    JSR LS_CLOS
    LDA #0
    JMP EERR

ES_ERR_NOTBL:
    LDA #EM_NOTBL
    JMP EERR

; =============================================================================
; ES_CALC_PSTRIDE  Compute ES_PSTRIDE and fill COLBUF[j] with the schema
; column index for each projected column.
;
; PL_COLS[i] is a 3-byte entry: [KIND, qualifier_tok, col_tok].
;   KIND = 0       plain column name: EI_FINDCOL resolves it.
;   KIND = $FD     expression (EX_SETUP in ENGEXPR.ASM builds a virtual col).
;   KIND = $FE     T.* wildcard: expand to all columns in the named range.
;   KIND >= K_COUNT aggregate: EX_SETUP builds a virtual aggregate column.
;
; Outputs:
;   COLBUF[j]  schema column index for projected column j (0-based).
;   ES_RCOL    total expanded column count (>= PL_NCOL when T.* is present).
;   ES_PSTRIDE data bytes per projected row (without the row-number prefix but
;              including the null bitmap); +2 for the prefix is added at ESCPS_DONE.
;
; Returns carry clear always (EERR is called on error and never returns).
; =============================================================================
ES_CALC_PSTRIDE:
    LDA #0
    STA ES_PSTRIDE      ; running data-byte total; null bitmap added at ESCPS_DONE
    STA ES_RCOL         ; expanded column count (output)
    STA ECIDX           ; iterator over PL_COLS[0..PL_NCOL-1]
ESCPS_LOOP:
    LDA ECIDX
    CMP PL_NCOL         ; BCS: unsigned >=, so exit when ECIDX == PL_NCOL
    BCS ESCPS_DONE
    ; compute index into PL_COLS: each entry is 3 bytes, so offset = ECIDX*3
    ASL                 ; ECIDX * 2
    CLC
    ADC ECIDX           ; + ECIDX = ECIDX * 3
    TAX                 ; X = byte offset of PL_COLS[ECIDX]
    LDA PL_COLS,X       ; KIND byte
    CMP #$FE
    BEQ ESCPS_EXPAND    ; T.* wildcard: expand all columns in the qualifier's range
    CMP #K_COUNT        ; K_COUNT=29: aggregate and expression KINDs are >= K_COUNT
    BCC ESCPS_COL       ; KIND < K_COUNT (0 = plain column)
    JSR EX_SETUP        ; expression ($FD) or aggregate: adds a virtual column record
    INC ECIDX
    JMP ESCPS_LOOP
ESCPS_COL:
    ; plain column: EI_FINDCOL resolves the name against EI_SCH, sets EVEC.
    ; EI_FINDCOL trashes EI_SRLN ($CD); preserve ES_PSTRIDE (it's in ZP $95, safe).
    LDA ES_PSTRIDE
    PHA                 ; save running stride total across EI_FINDCOL
    JSR EI_FINDCOL      ; A = schema col index (0..ncol-1), or $FF if not found
    TAY                 ; save result in Y
    PLA
    STA ES_PSTRIDE      ; restore running stride total
    TYA                 ; recover schema col index into A
    CMP #$FF
    BNE ESCPS_OK
    LDA #EM_BADCOL      ; column name not in schema
    JMP EERR
ESCPS_OK:
    LDX ES_RCOL         ; output slot j (expanded index)
    STA COLBUF,X        ; COLBUF[j] = schema col index
    LDY #11
    LDA (EVEC),Y        ; col.size (from schema record at EVEC)
    CLC
    ADC ES_PSTRIDE      ; accumulate data bytes
    STA ES_PSTRIDE
    INC ES_RCOL
    INC ECIDX
    JMP ESCPS_LOOP

ESCPS_EXPAND:
    ; KIND=$FE T.*: EJ_QRANGE returns the schema column index range [EJ_CLO, EJ_CHI).
    ; For a single-table query EJ_QRANGE always returns [0, ncol).
    LDA PL_COLS+1,X     ; qualifier token offset (X = ECIDX*3, set above)
    TAX
    JSR EJ_QRANGE       ; C=0 = OK; C=1 = bad qualifier
    BCC ESCPS_QOK
    LDA #EM_BADCOL
    JMP EERR
ESCPS_QOK:
    LDA EJ_CHI          ; exclusive end of the column range
    STA EI_SZ           ; EI_SZ ($9F) = limit
    LDA EJ_CLO          ; inclusive start
    STA EI_DST          ; EI_DST ($CE, free before any CIOV) = current schema col index
ESCPS_EXP_LOOP:
    LDA EI_DST
    CMP EI_SZ           ; BCS: EI_DST >= EJ_CHI -> all columns in range done
    BCS ESCPS_EXP_DONE
    JSR EI_SETSCHP      ; set EVEC -> schema record for column EI_DST (trashes A)
    LDA EI_DST          ; restore A = schema col index (EI_SETSCHP trashes A)
    LDX ES_RCOL
    STA COLBUF,X        ; COLBUF[ES_RCOL] = schema col index
    LDY #11
    LDA (EVEC),Y        ; col.size from the schema record
    CLC
    ADC ES_PSTRIDE
    STA ES_PSTRIDE
    INC ES_RCOL
    INC EI_DST          ; advance to the next column in this qualifier's range
    JMP ESCPS_EXP_LOOP
ESCPS_EXP_DONE:
    INC ECIDX           ; move to the next PL_COLS entry (after the T.* entry)
    JMP ESCPS_LOOP

ESCPS_DONE:
    ; GB_HIDDEN may append hidden GROUP BY key columns after the visible ones.
    JSR GB_HIDDEN       ; (ENGGROUP.ASM); updates ES_RCOL; sets GB_VIS = visible count
    ; compute null bitmap width: ceil(ES_RCOL / 8) = (ES_RCOL + 7) >> 3
    LDA ES_RCOL
    CLC
    ADC #7
    LSR
    LSR
    LSR                 ; A = ceil(ES_RCOL / 8) = null bitmap bytes
    CLC
    ADC ES_PSTRIDE      ; add null bitmap to the data total
    CLC
    ADC #2              ; add 2-byte row-number prefix
    STA ES_PSTRIDE
    CLC                 ; success (errors went through EERR above)
    RTS

; =============================================================================
; ES_PROJECT  Project the current source row (READBUF) into PROJBUF.
; Writes a result row at PROJBUF + ES_PBUSED, then advances ES_PBUSED.
;
; SELECT *:  copy READBUF[1 .. stride-1] verbatim (drop status byte READBUF[0]).
;            The null bitmap is the schema's null bitmap and all offsets carry over.
; Named columns:
;            write [row_num_lo][row_num_hi][null_bitmap][col0 bytes][col1 bytes]...
;            For each column: check the source null bit; if null set the projected
;            null bit and skip the data bytes; otherwise copy the data bytes.
;            Expressions (flag bit 7 set) go through EX_PROJ (ENGEXPR.ASM).
;
; Callers: ES_SCAN (single table), EJ_EMIT (ENGJOIN.ASM), AG paths (ENGGROUP.ASM).
;
; Entry:
;   READBUF   source row (already loaded by EF_GETN or by EJ_BUILD).
;   PROJBUF   start of the spool buffer.
;   ES_PBUSED current write offset within PROJBUF (0 on the first call after flush).
;   ES_PSTRIDE projected row stride; COLBUF[] and ES_RCOL set by ES_CALC_PSTRIDE.
;
; Advances ES_PBUSED by ES_PSTRIDE.
; Does not flush — the caller checks for overflow before calling.
; =============================================================================
ES_PROJECT:
    ; ES_PROJP = PROJBUF + ES_PBUSED (16-bit add; PROJBUF = $5A00 so hi byte rarely changes)
    LDA ES_PBUSED_L
    CLC
    ADC #<PROJBUF
    STA ES_PROJP
    LDA ES_PBUSED_H
    ADC #>PROJBUF
    STA ES_PROJP+1

    ; write 2-byte little-endian row number at the start of the projected row
    LDA ES_ROWNUM_L
    LDY #0
    STA (ES_PROJP),Y
    LDA ES_ROWNUM_H
    INY
    STA (ES_PROJP),Y

    ; advance ES_PROJP past the 2-byte row-number field so the bitmap/data code
    ; below can use Y=0 as the first byte after it.
    ; A 16-bit increment done as two INC+BNE pairs (no carry across INC).
    INC ES_PROJP
    BNE ESP_P2
    INC ES_PROJP+1
ESP_P2:
    INC ES_PROJP
    BNE ESP_P3
    INC ES_PROJP+1
ESP_P3:
    LDA PL_NCOL
    BNE ESPRJ_NAMED     ; nonzero = named column list

    ; SELECT *: copy READBUF[1 .. stride-1] into the projected row.
    ; READBUF[0] is the status byte; we skip it.  The null bitmap and all
    ; column data come through unchanged, matching the schema's layout.
    LDX #1              ; source index starts at READBUF[1]
    LDY #0              ; dest index (Y=0 past the already-written row-number)
ESPRJ_STAR:
    TXA
    CMP EI_SCH+5        ; EI_SCH+5 = schema stride (safe; EROW=$E8 is trashed by EF_GETN)
    BCC ESPRJ_STAR_BODY ; X < stride: more bytes to copy
    JMP ESPRJ_DONE      ; X == stride: done
ESPRJ_STAR_BODY:
    LDA READBUF,X
    STA (ES_PROJP),Y    ; (zp),Y indirect indexed write into PROJBUF
    INX
    INY
    JMP ESPRJ_STAR

ESPRJ_NAMED:
    ; compute proj_nullb = ceil(ES_RCOL / 8) = (ES_RCOL + 7) >> 3
    ; ES_RCOL is the expanded column count (may differ from PL_NCOL after T.*).
    LDA ES_RCOL
    CLC
    ADC #7
    LSR
    LSR
    LSR                 ; A = proj_nullb (bytes for the null bitmap)
    TAX                 ; X = number of bitmap bytes to clear
    ; zero the null bitmap in the projected row (at the current ES_PROJP position)
    LDA #0
    LDY #0
ESPRJN_CLR:
    STA (ES_PROJP),Y    ; clear bitmap byte Y
    INY
    DEX
    BNE ESPRJN_CLR      ; loop proj_nullb times; Y ends at proj_nullb
    STY EI_SZ           ; EI_SZ = data write offset (past the null bitmap)
    LDA #0
    STA ECIDX           ; iterator over projected columns 0..ES_RCOL-1
ESPRJN_COL:
    LDA ECIDX
    CMP ES_RCOL         ; use ES_RCOL (expanded), not PL_NCOL
    BCC ESPRJN_BODY
    JMP ESPRJ_DONE
ESPRJN_BODY:
    ; get the schema column index for projected column ECIDX
    TAX
    LDA COLBUF,X        ; COLBUF[ECIDX] = schema col index
    STA EI_DST          ; save schema col index in EI_DST temporarily
    JSR EI_SETSCHP      ; set EVEC -> schema record for column EI_DST
    LDY #13
    LDA (EVEC),Y        ; schema record [13] = flags byte
    BPL ESPRJN_SRC      ; bit 7 clear = plain (source) column
    ; bit 7 set = expression or aggregate virtual column
    JSR EX_PROJ         ; evaluate the expression and write to ES_PROJP+EI_SZ; C=1 = NULL
    BCS ESPRJN_NULL
    JMP ESPRJN_ADV      ; EX_PROJ already advanced EI_SZ
ESPRJN_SRC:
    ; plain source column: test the null bit in the source row's null bitmap.
    ; The source null map starts at READBUF[1]; bit (EI_DST AND 7) of byte (EI_DST>>3).
    LDA EI_DST          ; schema col index
    LSR
    LSR
    LSR                 ; A = EI_DST / 8 (bitmap byte index)
    TAX
    LDA READBUF+1,X     ; null bitmap byte containing this column's bit
    TAY                 ; save the bitmap byte
    LDA EI_DST
    AND #7              ; bit position within the byte
    TAX
    TYA
    AND BITMASK,X       ; test: nonzero = this column is NULL in the source row
    BNE ESPRJN_NULL     ; source null -> mark in projected bitmap too
    ; not null: copy col.size bytes from READBUF[col.offset] to ES_PROJP[EI_SZ]
    LDY #11
    LDA (EVEC),Y        ; col.size (bytes to copy)
    STA EI_DST          ; reuse EI_DST as a countdown
    LDY #12
    LDA (EVEC),Y        ; col.offset (byte offset from start of READBUF, incl. status byte)
    TAX                 ; X = source index into READBUF
    LDY EI_SZ           ; Y = dest index past the null bitmap
ESPRJN_CPY:
    LDA EI_DST
    BEQ ESPRJN_ADV      ; countdown done
    LDA READBUF,X
    STA (ES_PROJP),Y    ; write to projected row
    INX
    INY
    DEC EI_DST
    JMP ESPRJN_CPY
ESPRJN_ADV:
    ; advance EI_SZ by this column's size, then step to the next column
    LDY #11
    LDA (EVEC),Y        ; col.size
    CLC
    ADC EI_SZ
    STA EI_SZ           ; EI_SZ now points past this column's data
    INC ECIDX
    JMP ESPRJN_COL

ESPRJN_NULL:
    ; set projected null bit: bit (ECIDX AND 7) of projected bitmap byte (ECIDX>>3).
    LDA ECIDX
    LSR
    LSR
    LSR                 ; A = ECIDX / 8 (bitmap byte index)
    TAY                 ; Y = byte index (from ES_PROJP base)
    LDA (ES_PROJP),Y    ; read current bitmap byte
    STA EI_DST          ; save it
    LDA ECIDX
    AND #7              ; bit position within the byte
    TAX
    LDA BITMASK,X       ; mask with the bit set (BITMASK = 1,2,4,8,16,32,64,128)
    ORA EI_DST          ; OR in the null bit
    STA (ES_PROJP),Y    ; write back
    JMP ESPRJN_ADV      ; advance EI_SZ and move to next column (shared with non-null path)

ESPRJ_DONE:
    ; advance PROJBUF fill count by one projected row
    LDA ES_PBUSED_L
    CLC
    ADC ES_PSTRIDE
    STA ES_PBUSED_L
    BCC ESPRJ_RET       ; no carry: high byte unchanged
    INC ES_PBUSED_H     ; carry from low byte into high byte
ESPRJ_RET:
    RTS

; =============================================================================
; ES_FLUSH_PROJ  Write ES_PBUSED bytes from PROJBUF to IOCB #3 (SQLTEMP.TMP).
; If ORDER BY is active (OB_N > 0): hand the buffer to OB_FLUSH (ENGORDER.ASM)
; for in-place sort and external-merge write.
; Otherwise: direct CIO write (C_PUTCH = 11) to IOCB #3.
;
; Entry:  PROJBUF holds ES_PBUSED bytes of projected rows.
; Exit:   carry clear = OK, ES_PBUSED reset to 0.
;         carry set   = CIO error (ES_PBUSED unchanged).
; Callers: ES_SCAN flush check; EJ_EMIT flush check; AG_FINISH.
; =============================================================================
ES_FLUSH_PROJ:
    LDA OB_N            ; OB_N = number of ORDER BY keys; 0 = no ORDER BY
    ORA DS_ACT          ; DISTINCT also needs the sort (ENGDIST.ASM)
    BEQ ESFP_RAW
    JMP OB_FLUSH        ; ORDER BY: sort PROJBUF rows, write/merge (ENGORDER.ASM)
ESFP_RAW:
    ; CIO put-characters: write ES_PBUSED bytes from PROJBUF to IOCB #3
    LDA #<PROJBUF
    STA IC3BAL          ; IC3BAL/H = buffer address (IOCB #3 buffer lo/hi)
    LDA #>PROJBUF
    STA IC3BAH
    LDA ES_PBUSED_L
    STA IC3BLL          ; IC3BLL/H = byte count lo/hi
    LDA ES_PBUSED_H
    STA IC3BLH
    LDA #C_PUTCH        ; C_PUTCH = 11 = CIO put-characters command
    STA IC3COM
    LDX #CIOB3          ; CIOB3 = $30 = X value to select IOCB #3 for CIOV
    JSR CIOV
    BMI ESFP_ERR        ; N set = CIO error
    LDA #0
    STA ES_PBUSED_L     ; reset fill count
    STA ES_PBUSED_H
    CLC                 ; success
    RTS
ESFP_ERR:
    SEC                 ; error: carry set; caller calls EERR
    RTS

; =============================================================================
; ES_FNAME_TEMP  Set FNAME to the current result temp file name.
; During ORDER BY, the result ping-pongs between SQLTEMP.TMP (OB_CUR=0) and
; SQLTMP2.TMP (OB_CUR=1) on each merge pass.  After all merges, OB_CUR holds
; the index of the file that contains the final sorted result.
; OB_FNAME (ENGORDER.ASM) looks up the name from a table using OB_CUR.
; This is a tail-call: OB_FNAME's RTS returns directly to ES_FNAME_TEMP's caller.
; =============================================================================
ES_FNAME_TEMP:
    LDA OB_CUR          ; 0 = SQLTEMP.TMP, 1 = SQLTMP2.TMP
    JMP OB_FNAME        ; tail-call: builds "H1:SQLTEMP.TMP" or "H1:SQLTMP2.TMP"

; =============================================================================
; ES_DISP_INIT  Compute display parameters and print the column header line.
; The scan phase is over, so ECOFF and ENULL ($EA/$E9) are dead.  ES_PBUSED_H
; and ES_PBUSED_L ($94/$93) are repurposed as display-only variables:
;   ES_PBUSED_H -> DISP_NCOLS  = number of visible columns to display.
;   ES_PBUSED_L -> DISP_DSTART = byte offset of the first column's data within
;                                the projected row in READBUF.
;
; SELECT *:   DISP_NCOLS  = schema ncol (EI_SCH+3; reloaded because ECOFF is dead).
;             DISP_DSTART = 2 (row-number prefix) + ENULL (EI_SCH+4; reloaded).
; Named:      DISP_NCOLS  = GB_VIS (visible columns; hidden GROUP BY keys excluded).
;             DISP_DSTART = 2 + proj_nullb (= ceil(ES_RCOL / 8)).
;
; Ends with a tail-call to ES_PRINT_HDR; that routine's RTS returns to our caller.
; =============================================================================
ES_DISP_INIT:
    LDA PL_NCOL
    BNE ESDI_NAMED
    ; SELECT *: reload ncol and enull from EI_SCH (safe; ZP copies are dead post-scan)
    LDA EI_SCH+3        ; schema[3] = ncol
    STA ES_PBUSED_H     ; -> DISP_NCOLS
    LDA EI_SCH+4        ; schema[4] = null bitmap bytes per row
    CLC
    ADC #2              ; data start = 2 (row-number prefix) + schema null bytes
    STA ES_PBUSED_L     ; -> DISP_DSTART
    JMP ESDI_DONE
ESDI_NAMED:
    LDA GB_VIS          ; GB_VIS = visible column count (set by GB_HIDDEN in ENGGROUP.ASM)
    STA ES_PBUSED_H     ; -> DISP_NCOLS
    ; proj_nullb = ceil(ES_RCOL / 8) = (ES_RCOL + 7) >> 3
    LDA ES_RCOL         ; expanded column count (includes hidden GROUP BY keys)
    CLC
    ADC #7
    LSR
    LSR
    LSR                 ; A = proj_nullb
    CLC
    ADC #2              ; data start = 2 (row-number prefix) + proj_nullb
    STA ES_PBUSED_L     ; -> DISP_DSTART
ESDI_DONE:
    LDA ES_PBUSED_L
    STA DISP_DSTART     ; copy to non-ZP static bytes for use by ES_PRINT_ROW
    LDA ES_PBUSED_H
    STA DISP_NCOLS
    LDA #0
    STA ES_NROWS        ; reset row counter before the display loop
    STA ES_NROWS+1
    JMP PW_PREP         ; ENGPAD.ASM: measure column widths, decide on padding,
                        ; then tail-call ES_PRINT_HDR (its RTS returns to our caller)

; =============================================================================
; ES_PRINT_HDR  Print the column name header line, then FLUSH.
; Iterates DISP_NCOLS columns.  For SELECT * the schema col index equals
; ES_SCIIDX directly; for a named list COLBUF[ES_SCIIDX] gives the index.
; Column names are 10 bytes, space-padded; printing stops at the first space.
; The separator between columns is OF_SEP (' ' normally, ',' for CSV output).
; Called via tail-call from ES_DISP_INIT.
; =============================================================================
ES_PRINT_HDR:
    LDA #0
    STA ES_SCIIDX       ; column iterator 0..DISP_NCOLS-1
ESPH_LOOP:
    LDA ES_SCIIDX
    CMP DISP_NCOLS      ; BCS exits when ES_SCIIDX == DISP_NCOLS
    BCS ESPH_DONE
    ; separator before every column except the first (' ', ',' for CSV, or
    ; padding + '|'), and note where this column starts (ENGPAD.ASM)
    JSR PW_SEP
    ; resolve schema col index -> EVEC
    LDX PL_NCOL
    BEQ ESPH_STAR_EV    ; Z=1: SELECT * -> col index = ES_SCIIDX
    LDX ES_SCIIDX
    LDA COLBUF,X        ; named: look up schema col index from projection map
    JMP ESPH_SET_EV
ESPH_STAR_EV:
    LDA ES_SCIIDX       ; SELECT *: schema col index = display col index
ESPH_SET_EV:
    JSR EI_SETSCHP      ; EVEC -> 16-byte schema record (name at bytes 0..9)
    ; print the column name: schema record[0..9], space-padded; stop at first space
    LDY #0
ESPH_NM:
    LDA (EVEC),Y        ; (zp),Y: read byte Y of schema record
    CMP #' '
    BEQ ESPH_NM_DONE    ; space padding = end of name
    JSR OUTC
    INY
    CPY #10             ; names are at most 10 characters (schema field width)
    BCC ESPH_NM
ESPH_NM_DONE:
    INC ES_SCIIDX
    JMP ESPH_LOOP
ESPH_DONE:
    JSR PW_HEND         ; send the header line (inverse video on the screen);
    RTS                 ; in the measuring pass: record widths, discard it

; =============================================================================
; ES_PRINT_ROW  Print one projected row from READBUF.
;
; Entry:
;   READBUF  holds the projected row read from SQLTEMP.TMP.
;            Layout: [row_num_lo][row_num_hi][null_bitmap][col0 bytes][col1 bytes]...
;   DISP_DSTART  byte offset of the first column's data (past row-num + null bitmap).
;   DISP_NCOLS   number of columns to print.
;
; SELECT *:  null bitmap is the schema null bitmap (EI_SCH+4 bytes starting at READBUF+2).
;            EVEC is set to the schema column record for each column.
; Named:     null bitmap is ceil(ES_RCOL/8) bytes starting at READBUF+2.
;            COLBUF[j] gives the schema col index; EVEC is set via EI_SETSCHP.
;
; For each column:
;   - check bit ES_SCIIDX of READBUF+2 (projected null bitmap).
;   - if null: print "NULL" (or empty CSV field via OF_NULL); advance EI_SZ.
;   - if not null: dispatch to ES_PRINT_COL (INT/REAL/CHAR).
; The separator between columns is OF_SEP (' ' normally, ',' for CSV output).
; Ends with FLUSH to send the line.
; =============================================================================
ES_PRINT_ROW:
    LDA #0
    STA ES_SCIIDX       ; column iterator 0..DISP_NCOLS-1
    LDA DISP_DSTART     ; byte offset of the first column's data within READBUF
    STA EI_SZ           ; EI_SZ ($9F) will track the current column's data offset
ESPR_LOOP:
    LDA ES_SCIIDX
    CMP DISP_NCOLS      ; BCS exits when all columns printed
    BCS ESPR_DONE
    ; separator before every column except the first (' ', ',' for CSV, or
    ; padding + '|'), and note where this column starts (ENGPAD.ASM)
    JSR PW_SEP
    ; resolve the schema col index and set EVEC -> schema record
    ; EI_SETSCHP: EVEC = EI_SCH + 12 + (A * 16)  (16 bytes per schema col record)
    LDX PL_NCOL
    BEQ ESPR_STAR_EV
    LDX ES_SCIIDX
    LDA COLBUF,X        ; named SELECT: COLBUF[j] = schema col index
    JMP ESPR_SET_EV
ESPR_STAR_EV:
    LDA ES_SCIIDX       ; SELECT *: schema col index = display col index
ESPR_SET_EV:
    JSR EI_SETSCHP      ; sets EVEC -> 16-byte schema col record; trashes A only

    ; null check: test bit (ES_SCIIDX AND 7) of READBUF[2 + ES_SCIIDX>>3].
    ; The projected row in READBUF has: [row_num (2)] [null_bitmap (N)] [data...]
    ; The bitmap starts at READBUF+2.
    LDA ES_SCIIDX
    LSR
    LSR
    LSR                 ; A = ES_SCIIDX / 8 = bitmap byte index
    TAX
    LDA READBUF+2,X     ; null bitmap byte containing this column's bit
    TAY                 ; save bitmap byte in Y
    LDA ES_SCIIDX
    AND #7              ; bit position within the byte (0..7)
    TAX
    TYA
    AND BITMASK,X       ; test: nonzero = this column is NULL in the projected row
    BNE ESPR_NULL

    ; not null: ES_PRINT_COL dispatches on type, prints the value, advances EI_SZ
    JSR ES_PRINT_COL
    JMP ESPR_NEXT

ESPR_NULL:
    JSR OF_NULL         ; print "NULL" (TEXT) or nothing (CSV empty field)
    ; advance EI_SZ by this column's size to keep in sync with the data layout
    LDY #11
    LDA (EVEC),Y        ; col.size from schema record
    CLC
    ADC EI_SZ
    STA EI_SZ
ESPR_NEXT:
    INC ES_SCIIDX
    JMP ESPR_LOOP
ESPR_DONE:
    JSR PW_END          ; send the row to screen (or OUTFILE if open);
    RTS                 ; in the measuring pass: record widths, discard it

; =============================================================================
; ES_PRINT_COL  Print one column value from READBUF and advance EI_SZ.
; Dispatches on col.type from the schema record at EVEC.
;
; Entry:
;   EVEC ($EC/$ED)  -> 16-byte schema column record in EI_SCH.
;   EI_SZ ($9F)     = byte offset of this column's data within READBUF.
;
; Relevant schema record offsets:
;   +10  type:  1 = INT, 2 = REAL, 3 = CHAR
;   +11  size:  stored byte width (INT 2, REAL 6, CHAR n+1)
;   +12  offset within the raw .DAT row (not used here; EI_SZ tracks the offset)
;
; Advances EI_SZ by col.size (via ESPC_END for INT and CHAR; ESPR_ADV +6 for REAL).
; For REAL, FASC corrupts EVEC ($EC/$ED = FRX/EEXP in FP ZP), so ESPR_ADV adds 6
; directly instead of reading col.size from (EVEC),11 like ESPC_END does.
; =============================================================================
ES_PRINT_COL:
    LDY #10
    LDA (EVEC),Y        ; col.type from schema record byte +10
    CMP #1
    BEQ ESPC_INT
    CMP #2
    BEQ ESPC_REAL
    ; --- CHAR: stored as [len][chars...][padding], n+1 bytes total ---
    ; EI_HI ($A1) is the character countdown; X walks through READBUF.
    LDX EI_SZ           ; X = offset of the length byte
    LDA READBUF,X       ; stored length (0..n)
    STA EI_HI           ; countdown
    JSR OF_QUOTE        ; CSV: print opening '"' (no-op in TEXT mode)
ESPC_CHAR:
    LDA EI_HI
    BEQ ESPC_CQ         ; Z=1: all characters printed
    INX
    LDA READBUF,X       ; next character byte
    JSR OF_OUTCH        ; OUTC (TEXT) or OUTC + double any '"' (CSV)
    DEC EI_HI
    JMP ESPC_CHAR
ESPC_CQ:
    JSR OF_QUOTE        ; CSV: print closing '"' (no-op in TEXT mode)
    JMP ESPC_END        ; advance EI_SZ by col.size (EVEC still valid after CHAR)
ESPC_INT:
    ; --- INT: signed 16-bit little-endian at READBUF[EI_SZ..EI_SZ+1] ---
    ; OUTDEC16 is unsigned; negate and print '-' first if the value is negative.
    LDX EI_SZ
    LDA READBUF,X       ; lo byte
    STA EI_LO
    INX
    LDA READBUF,X       ; hi byte
    STA EI_HI
    BPL ESPI_POS        ; N=0 -> non-negative (bit 15 clear)
    LDA #'-'
    JSR OUTC
    SEC                 ; two's complement negate: 0 - value
    LDA #0
    SBC EI_LO
    STA EI_LO
    LDA #0
    SBC EI_HI
    STA EI_HI           ; $8000 (-32768) -> $8000 (OUTDEC16 handles 0..65535)
ESPI_POS:
    JSR OUTDEC16        ; print unsigned decimal; uses OUTC only, never CIOV
    JMP ESPC_END        ; EVEC still valid after INT; read col.size from (EVEC),11

; =============================================================================
; ESPC_REAL  Display a REAL (Atari BCD float) column.
;
; Atari 6-byte BCD float format (same as FR0):
;   byte 0:   exponent byte:  bit 7 = sign (0=pos, 1=neg);
;                              bits 6-0 = biased exponent E where
;                              value = mantissa * 100^(E-64).
;             Examples: $40 -> E=64 -> 100^0 = 1; $41 -> 100^1 = 100.
;   bytes 1-5: BCD mantissa pairs, two decimal digits per byte.
;             3.14  -> {$40, $03, $14, $00, $00, $00}
;             100.3 -> {$41, $01, $00, $30, $00, $00}
;
; FASC ($D8E6): converts FR0 to an ASCII string in the buffer pointed to by
;   INBUFF ($F3/$F4).  The last character has bit 7 set as the end-of-string
;   marker; no $9B terminator is appended.
;   Example: 3.14 -> bytes $33 $2E $31 $B4  ($B4 = '4' | $80)
;   FASC uses the entire FP ZP area $D4-$FF, which clobbers EVEC ($EC/$ED).
;   EI_SZ ($9F), OLEN ($8A), and OUTY ($8E) are safely outside that range.
;   For negative numbers FASC places '-' at INBUFF-1 (one byte before LBUFF),
;   so the string pointer comes from INBUFF, not from LBUFF directly.
;   (Historical note: OLEN and OUTY used to live at $F7 and $FB inside FP ZP,
;   which caused the garbled-REAL-output bug; they were moved to $8A/$8E.)
;
; =============================================================================
ESPC_REAL:
    LDX EI_SZ           ; X = byte offset of this REAL column in READBUF
    LDY #0
ESPR_LOAD:
    ; copy 6 bytes from READBUF[EI_SZ..EI_SZ+5] into FR0[0..5]
    LDA READBUF,X
    STA FR0,Y
    INX
    INY
    CPY #6
    BNE ESPR_LOAD
    JSR FASC            ; FR0 -> ASCII in LBUFF; EVEC ($EC/$ED) IS NOW GARBAGE
    ; FASC sets INBUFF ($F3/$F4) to point at the first character of the string.
    ; For a positive number this equals LBUFF; for negative it is LBUFF-1 ('-').
    LDA INBUFF          ; save the string start pointer to FASCP ($BA/$BB):
    STA FASCP           ; a non-ZP copy that is safe across OUTC
    LDA INBUFF+1
    STA FASCP+1
    LDY #0
ESPR_PRINT:
    ; Read each character from FASCP+Y and print it.
    ; OUTC saves Y to OUTY ($8E) and restores it, so Y is preserved across OUTC.
    LDA (FASCP),Y       ; (zp),Y: read character Y from the FASC output string
    BMI ESPR_LAST       ; bit 7 set = last character (FASC end-of-string marker)
    JSR OUTC
    INY
    BNE ESPR_PRINT      ; float strings are well under 256 chars; Y wrapping = bug
ESPR_LAST:
    AND #$7F            ; strip the end-of-string marker bit to get the printable char
    JSR OUTC            ; print the final digit
ESPR_ADV:
    ; advance EI_SZ by 6 (REAL is always 6 bytes).
    ; Cannot use (EVEC),11 like ESPC_END does: FASC corrupted EVEC above.
    LDA EI_SZ
    CLC
    ADC #6              ; REAL is always exactly 6 bytes in Atari BCD format
    STA EI_SZ
    RTS

ESPC_END:
    ; Advance EI_SZ by this column's size (read from schema record at EVEC).
    ; Used by ESPC_INT and ESPC_CHAR, both of which leave EVEC intact.
    ; NOT used after ESPC_REAL, which calls ESPR_ADV because FASC corrupts EVEC.
    LDY #11
    LDA (EVEC),Y        ; col.size from schema record byte +11
    CLC
    ADC EI_SZ
    STA EI_SZ
    RTS

; =============================================================================
; WHERE / Expression Evaluator -- bytecode interpreter shared by WHERE, ON,
; UPDATE SET, and SELECT-list expressions (ENGWHERE.ASM + ENGREAL.ASM).
;
; The jump tables below (EWJT_LO / EWJT_HI) live here, in the main segment,
; because ENGWHERE.ASM is included directly by ENGINE.ASM in the same segment.
; The actual opcode handlers follow in ENGWHERE.ASM.
;
; Bytecode (compiled by PARSE.ASM into PL_CODE, up to 128 bytes):
;   Postfix / RPN notation.  Each opcode is one byte; some take an arg byte.
;   W_END = 0 terminates the stream (checked before dispatch; never dispatched).
;   W_COL = 1  + tok_off: push the value of the named column from READBUF.
;   W_NUM = 2  + tok_off: push an integer (or REAL if '.' in the token) literal.
;   W_STR = 3  + tok_off: push a CHAR string literal (points into INBUF).
;   W_EQ..W_GE (4-9): pop two operands, push INT 1 (true) or 0 (false) or NULL.
;   W_LIKE=10, W_ISNULL=11: pattern and null tests.
;   W_AND=12, W_OR=13, W_NOT=14: SQL three-valued logic (NULL propagates).
;   W_ADD..W_DIV (15-18): arithmetic; INT unless one operand is REAL.
;   W_NEG=19: unary minus.
;   W_NULL=20: push NULL.
;   W_FN=21 + id + nargs: scalar function (ENGFUNC.ASM).
;
; Evaluation stack (EWSTK = $5900, 8 slots x 8 bytes):
;   Each slot: [TYPE][val0][val1][val2][val3][val4][val5][spare]
;   TYPE codes:
;     EWT_NULL = 0   NULL value (val bytes are unused / zero)
;     EWT_INT  = 1   16-bit signed integer: val0 = lo, val1 = hi
;     EWT_CHAR = 2   string: val0 = ptr_lo, val1 = ptr_hi, val2 = length
;     EWT_REAL = 3   6-byte Atari BCD float: val0..val5 = FR0 format
;   The stack pointer EWSP ($9A) = number of occupied slots (0=empty).
;   EW_STK_X: X = EWSP * 8 = byte offset of the top/next slot.
;
; NULL handling (SQL three-valued logic):
;   W_EQ..W_GE, arithmetic: either operand NULL -> result NULL.
;   W_AND: FALSE AND x = FALSE (even if x is NULL); otherwise NULL propagates.
;   W_OR:  TRUE OR x = TRUE (even if x is NULL); otherwise NULL propagates.
;   W_NOT: NOT NULL = NULL.
;   W_ISNULL: IS NULL of NULL = TRUE (not NULL = FALSE; never yields NULL).
;   EW_PRED maps: NULL or false -> carry clear (row rejected).
;
; ZP used during evaluation (safe from FP ROM; outside $D4-$FF):
;   EWPC $99, EWSP $9A, EI_SZ $9F, EI_LO $A0, EI_HI $A1, EVEC $EC/$ED.
;   EI_NAMEEQ (called by EW_DO_COL) also uses ENULL ($E9): saved on the CPU stack.
;   $CB/$CC are scratch inside EW_DO_NUM, EW_MUL16, EW_OP_DIV, EW_OP_LIKE, and
;   EW_STR_CMP; nothing live in them across those calls.
; =============================================================================
; Opcode jump tables: indexed by opcode byte.
; W_END = 0 is handled before dispatch; EW_PUSH_NULL is its placeholder entry.
; Opcodes >= EW_OPMAX (22) are treated as W_NULL (unknown -> push null).
; lo bytes of handler addresses, indexed by opcode (EW_LOOP loads EWJT_LO,Y / EWJT_HI,Y
; then does JMP (EVEC) to dispatch).  Hi bytes follow in EWJT_HI.
EWJT_LO:
    dta <EW_PUSH_NULL   ; 0  W_END    -- placeholder; handled before dispatch
    dta <EW_DO_COL      ; 1  W_COL    + token-offset arg: push column value
    dta <EW_DO_NUM      ; 2  W_NUM    + token-offset arg: push numeric literal
    dta <EW_DO_STR      ; 3  W_STR    + token-offset arg: push string literal
    dta <EW_OP_EQ       ; 4  W_EQ     =
    dta <EW_OP_NE       ; 5  W_NE     <>
    dta <EW_OP_LT       ; 6  W_LT     <
    dta <EW_OP_GT       ; 7  W_GT     >
    dta <EW_OP_LE       ; 8  W_LE     <=
    dta <EW_OP_GE       ; 9  W_GE     >=
    dta <EW_OP_LIKE     ; 10 W_LIKE   LIKE (% and _ wildcards)
    dta <EW_OP_ISNULL   ; 11 W_ISNULL IS NULL
    dta <EW_OP_AND      ; 12 W_AND    AND (three-valued)
    dta <EW_OP_OR       ; 13 W_OR     OR  (three-valued)
    dta <EW_OP_NOT      ; 14 W_NOT    NOT (three-valued)
    dta <EW_OP_ADD      ; 15 W_ADD    +
    dta <EW_OP_SUB      ; 16 W_SUB    -
    dta <EW_OP_MUL      ; 17 W_MUL    *
    dta <EW_OP_DIV      ; 18 W_DIV    / (truncating toward zero)
    dta <EW_OP_NEG      ; 19 W_NEG    unary minus
    dta <EW_PUSH_NULL   ; 20 W_NULL   push NULL
    dta <EW_DO_FN       ; 21 W_FN     + id + nargs: scalar function (ENGFUNC.ASM)
EWJT_HI:
    ; hi bytes in the same order (MADS '<' and '>' extract lo/hi from a label address)
    dta >EW_PUSH_NULL,>EW_DO_COL,>EW_DO_NUM,>EW_DO_STR
    dta >EW_OP_EQ,>EW_OP_NE,>EW_OP_LT,>EW_OP_GT
    dta >EW_OP_LE,>EW_OP_GE,>EW_OP_LIKE,>EW_OP_ISNULL
    dta >EW_OP_AND,>EW_OP_OR,>EW_OP_NOT,>EW_OP_ADD
    dta >EW_OP_SUB,>EW_OP_MUL,>EW_OP_DIV,>EW_OP_NEG
    dta >EW_PUSH_NULL,>EW_DO_FN

