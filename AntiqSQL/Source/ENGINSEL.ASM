; =============================================================================
; ENGINSEL.ASM - INSERT INTO t SELECT ...  /  CREATE TABLE t AS SELECT ...
; $6100 segment.
;
; The parser remembers the target table (IS_TGT) and the mode (IS_MODE: 1
; insert, 2 create), then parses the rest as an ordinary SELECT, so WHERE,
; JOIN, GROUP BY, ORDER BY, expressions all work.  The SELECT runs as usual
; and builds its result file; only the last step changes: instead of being
; displayed, the result rows are appended to the target table.
;
; Rules (user decisions 2026-11-30):
;   - select columns map to target columns by position; extra target columns
;     get NULL; MORE select columns than the target has -> WRONG VALUE COUNT
;   - types: INT <- INT; REAL <- INT or REAL; CHAR <- CHAR (cut to fit);
;     anything else TYPE MISMATCH (checked before the scan)
;   - AUTO column: NULL takes NEXT_ID+1 (as INSERT); a value is stored as is
;     and NEXT_ID is raised to it when larger (also for plain INSERT:
;     IS_AUTOFIX)
;   - CREATE: the table must not exist (TABLE EXISTS); columns get the select
;     headers as names (DUPLICATE COLUMN if two match), INT/REAL/CHAR(n) of
;     the source width, no AUTO; at most 15 columns (TOO MANY COLUMNS), row
;     <= 255 bytes (STRIDE > 255)
;
; Entry points called from outside:
;   IS_PINS    - called by PINSERT after "INTO table"; hijacks parse if SELECT
;   IS_PCRE    - called by PCREATE after TABLE; hijacks parse if "name AS SELECT"
;   IS_AUTOFIX - called by EINSERT before writing a row; raises NEXT_ID for AUTO
;   IS_SETUP   - called at the end of OB_SETUP; validates target vs. select cols
;   IS_RUN     - called by EI_SELECT instead of the display loop; appends rows
;
; Buffers:
;   IS_SCH ($B000) - target schema (reuses JKEY/GRPFIRST; safe after the scan)
;   IS_ROW ($B100) - target row being built (reuses SECBUF; safe after the scan)
;   READBUF ($5800) - source (result) row read from the temp file on IOCB #3
;   ROWBUF  ($5600) - INSERT row (plain INSERT path only)
;   EI_SCH  ($5500) - source schema (the merged SELECT schema)
;
; ZP: IS_P ($B6/$B7) -> target column record, IS_Q ($B8/$B9) used in dup check.
; IOCBs: #1 for .SCH / .DAT open/write, #3 for reading the SELECT result file.
; Calls: EFNAME, EF_OPEN/CLOS/GETN/PUTN, LS_GETN/CLOS, OUTDEC16, OUTS, FLUSH,
;        OB_COLREC/OB_COLOFF (ENGORDER), EW_I2R (ENGREAL), EI_SETSCHP (ENGINSERT).
; =============================================================================

IS_SCH = $B000          ; target schema (JKEY / GRPFIRST space: free by then)
IS_ROW = $B100          ; target row being built (SECBUF: free by then)
IS_P   = $B6            ; /$B7 ZP pointer -> target column record (IS_SCH+12+j*16)
IS_Q   = $B8            ; /$B9 ZP pointer -> second record for duplicate-name check

; -----------------------------------------------------------------------------
; Parser hooks
; -----------------------------------------------------------------------------

; IS_PINS  Called by PINSERT after "INTO table" is parsed.
;   If the next token is SELECT, hijack the parse: set IS_MODE=1, record the
;   target name, and jump to PSELECT to parse the rest.  Otherwise return
;   normally and PINSERT continues as a plain INSERT.
;   Inputs:  PL_TABS = name token for the target table
;   Outputs: IS_MODE=1, IS_TGT set, then JMP PSELECT (no return to PINSERT)
IS_PINS:
    JSR CURKW           ; peek at the current keyword id
    CMP #K_SELECT
    BEQ ISP_GO
    RTS                 ; not SELECT: plain INSERT ... VALUES, return to PINSERT
ISP_GO:
    PLA                 ; discard PINSERT's return address (two bytes)
    PLA                 ; so PSELECT's RTS goes back to whoever called PINSERT
    LDA #1
    STA IS_MODE         ; mode 1 = INSERT ... SELECT
    JSR ADVANCE         ; consume the SELECT keyword
ISP_SEL:
    LDA PL_TABS         ; PL_TABS[0] is the target table's name token
    STA IS_TGT          ; save it; PL_TABS will be overwritten by the FROM clause
    LDA #0
    STA PL_NTAB         ; reset FROM table count so PSELECT starts fresh
    LDA #K_SELECT
    STA PL_CMD          ; mark plan as SELECT (for the engine dispatcher)
    JMP PSELECT         ; parse SELECT ... (fills PL_TABS, PL_COLS, etc.)

; IS_PCRE  Called by PCREATE after the TABLE keyword.
;   Looks ahead three tokens: if the pattern is  id AS SELECT  then it is a
;   CREATE TABLE t AS SELECT statement; hijack the parse.  Anything else falls
;   through to a normal CREATE TABLE column-list parse.
;   Each TOKBUF record is 4 bytes: [type, sub, start, len].  PT points to the
;   current token; +4 is the next, +8 the one after.
;   Inputs:  PT = TOKBUF offset of the first token after TABLE
;   Outputs: IS_MODE=2, IS_TGT set, then JMP ISP_SEL -> PSELECT (no return)
;            -or- falls into TABREF to parse the column list normally
IS_PCRE:
    LDX PT              ; current token (the table name)
    LDA TOKBUF,X        ; type of token[0]
    CMP #T_ID
    BNE ISC_NORM        ; not an identifier: not our pattern
    LDA TOKBUF+4,X      ; type of token[1]
    CMP #T_KW
    BNE ISC_NORM
    LDA TOKBUF+5,X      ; keyword id of token[1]
    CMP #K_AS
    BNE ISC_NORM
    LDA TOKBUF+8,X      ; type of token[2]
    CMP #T_KW
    BNE ISC_NORM
    LDA TOKBUF+9,X      ; keyword id of token[2]
    CMP #K_SELECT
    BNE ISC_NORM
    PLA                 ; discard PCREATE's return address (two bytes)
    PLA
    STX PL_TABS         ; save the target table name token (ISP_SEL reads it)
    TXA
    CLC
    ADC #12             ; 3 tokens * 4 bytes = skip past "name AS SELECT"
    STA PT              ; PT now points to the first token of the SELECT body
    LDA #2
    STA IS_MODE         ; mode 2 = CREATE TABLE ... AS SELECT
    JMP ISP_SEL         ; shared tail: set IS_TGT, reset PL_NTAB, JMP PSELECT
ISC_NORM:
    LDA #J_FROM         ; normal CREATE: parse column list via TABREF
    JMP TABREF

; -----------------------------------------------------------------------------
; IS_AUTOFIX  Called by EINSERT (plain INSERT) just before the finished ROWBUF
; row is written.  Walks every AUTO column that has a non-NULL explicit value
; and calls IS_RAISE to bump NEXT_ID in EI_SCH+8/9 if the value is larger.
; This keeps NEXT_ID in sync when the user inserts an explicit id into an AUTO
; column, so the next NULL-inserted row gets an id above the explicit one.
;
; Inputs:  ROWBUF - the row about to be written; EI_SCH - source schema
; Outputs: EI_SCH+8/9 may be raised; nothing else changed
; Clobbers: A, X, Y, IS_J, IS_T, IS_VL, IS_VH
; -----------------------------------------------------------------------------
IS_AUTOFIX:
    LDA #0
    STA IS_J            ; IS_J = column index, 0..ncol-1
ISA_LP:
    LDA IS_J
    CMP EI_SCH+3        ; EI_SCH+3 = ncol
    BCS ISA_RTS         ; done all columns
    JSR EI_SETSCHP      ; EVEC -> column record IS_J in EI_SCH
    LDY #13
    LDA (EVEC),Y        ; flags byte [13]
    AND #1              ; bit 0 = AUTO
    BEQ ISA_NX          ; not AUTO: skip
    ; check the null bitmap: bit (j AND 7) of ROWBUF[1 + j/8]
    LDA IS_J
    LSR
    LSR
    LSR                 ; IS_J / 8 -> byte index
    TAX
    LDA ROWBUF+1,X      ; null bitmap byte for this column
    STA IS_T
    LDA IS_J
    AND #7              ; IS_J mod 8 -> bit position
    TAX
    LDA BITMASK,X       ; single-bit mask (BITMASK: 1,2,4,8,16,32,64,128)
    AND IS_T
    BNE ISA_NX          ; bit set -> column is NULL: skip (AUTO gets next id)
    ; column has an explicit value: load it and raise NEXT_ID if larger
    LDY #12
    LDA (EVEC),Y        ; col offset [12]
    TAX
    LDA ROWBUF,X        ; lo byte of the INT value
    STA IS_VL
    LDA ROWBUF+1,X      ; hi byte
    STA IS_VH
    JSR IS_RAISE        ; raise EI_SCH+8/9 to IS_VH:IS_VL if larger
ISA_NX:
    INC IS_J
    JMP ISA_LP
ISA_RTS:
    RTS

; IS_RAISE  Raise NEXT_ID in EI_SCH+8/9 to IS_VH:IS_VL if that value is larger.
;   16-bit unsigned comparison: compare high bytes first; if equal compare low.
;   Used by IS_AUTOFIX (plain INSERT) for AUTO columns with explicit values.
;   Inputs:  IS_VH:IS_VL = candidate value; EI_SCH+9/8 = current NEXT_ID
;   Outputs: EI_SCH+8/9 updated if IS_VH:IS_VL > current NEXT_ID
;   Clobbers: A
IS_RAISE:
    LDA EI_SCH+9        ; current NEXT_ID hi
    CMP IS_VH
    BCC ISR_SET         ; current hi < new hi: new value is larger, update
    BNE ISR_RTS         ; current hi > new hi: no update needed
    LDA EI_SCH+8        ; high bytes equal: compare lo bytes
    CMP IS_VL
    BCS ISR_RTS         ; current lo >= new lo: no update needed
ISR_SET:
    LDA IS_VL
    STA EI_SCH+8        ; store new NEXT_ID lo
    LDA IS_VH
    STA EI_SCH+9        ; store new NEXT_ID hi
ISR_RTS:
    RTS

; -----------------------------------------------------------------------------
; IS_SETUP  Called at the end of OB_SETUP, after projection is fully known but
; before any files are opened.  Validates the target table against the select
; columns.  For INSERT: load target schema, check column count and types.
; For CREATE: ensure the target does not exist, check column count <= 15 and
; that the row fits in 255 bytes, then build IS_SCH.
;
; Inputs:  IS_MODE (1=INSERT, 2=CREATE), IS_TGT, projected columns in EI_SCH
;          OB_COLREC/OB_COLOFF usable via OB_J
; Outputs: IS_SCH loaded (INSERT) or built (CREATE); IS_N set
; Errors:  EERR with EM_VALCNT / EM_TYPE / EM_TBLX / EM_MANYCOL (no return)
;          CREATE IF NOT EXISTS when table exists: restores SP and returns CLC
; -----------------------------------------------------------------------------
IS_SETUP:
    LDA IS_MODE
    BNE ISS_GO
    RTS                 ; IS_MODE = 0: not an INSERT/CREATE ... SELECT, nothing to do
ISS_GO:
    JSR IS_NSEL         ; IS_N = number of visible select columns
    LDA IS_MODE
    CMP #2
    BEQ ISS_CRE
    ; --- INSERT: the target must exist; count and types must fit ---
    JSR IS_LOADT        ; read target .SCH into IS_SCH; EERR if not found
    LDA IS_N
    CMP IS_SCH+3        ; IS_SCH+3 = target ncol
    BEQ ISS_I1
    BCC ISS_I1          ; more target cols than select cols is OK (extras get NULL)
    LDA #EM_VALCNT      ; more select columns than target columns: error
    JMP EERR
ISS_I1:
    LDA #0
    STA IS_J            ; IS_J = column index
ISS_ILP:
    LDA IS_J
    CMP IS_N
    BCS ISS_RTS         ; checked all visible select columns
    STA OB_J
    JSR OB_COLREC       ; EVEC -> source (projected) column record IS_J
    LDY #10
    LDA (EVEC),Y        ; source type (1=INT, 2=REAL, 3=CHAR)
    STA IS_T
    LDA IS_J
    JSR IS_TREC         ; IS_P -> target column record IS_J
    LDY #10
    LDA (IS_P),Y        ; target type
    CMP IS_T
    BEQ ISS_INX         ; same type: OK
    CMP #2              ; target is REAL: allow INT source (will be promoted)
    BNE ISS_TYPE
    LDA IS_T
    CMP #1              ; source must be INT for the REAL <- INT promotion
    BNE ISS_TYPE
ISS_INX:
    INC IS_J
    JMP ISS_ILP
ISS_TYPE:
    LDA #EM_TYPE        ; TYPE MISMATCH
    JMP EERR
ISS_RTS:
    RTS

ISS_CRE:
    ; --- CREATE: the table must not exist; check columns and row size ---
    LDA IS_TGT
    LDY #<SCHEXT
    LDX #>SCHEXT
    JSR EFNAME          ; FNAME = "H1:TABLE.SCH" (using .DRIVE device)
    LDA #4              ; CIO mode 4 = open for read (just testing existence)
    JSR EF_OPEN
    PHP                 ; save N flag: N=1 means open failed (file not found)
    JSR EF_CLOS         ; close immediately regardless
    PLP
    BMI ISS_C0          ; N=1: file not found, good -> proceed with CREATE
    ; file opened successfully: table already exists
    LDA DR_IFF          ; DR_IFF = 1 if IF NOT EXISTS was given
    BEQ ISS_TX          ; not IF NOT EXISTS: error TABLE EXISTS
    ; IF NOT EXISTS and table exists: silently do nothing
    ; Restore the SP to discard the whole IS_SETUP call chain, then return CLC
    ; (OB_SETUP caller sees a clean success return with nothing written)
    LDX ESAVED          ; ESAVED holds the SP value saved before the ENGINE call
    TXS                 ; restore stack to that level, discarding all nested calls
    CLC
    RTS
ISS_TX:
    LDA #EM_TBLX        ; TABLE EXISTS error
    JMP EERR
ISS_C0:
    LDA IS_N
    CMP #16             ; schema allows at most 15 columns (12 + 15*16 = 252 bytes)
    BCC ISS_C1
    LDA #EM_MANYCOL     ; TOO MANY COLUMNS
    JMP EERR
ISS_C1:
    JMP IS_MKSCH        ; build IS_SCH from select columns; may EERR DUPLICATE COLUMN / STRIDE

; IS_NSEL  Set IS_N = number of visible select columns.
;   PL_NCOL = 0 means SELECT *: IS_N = the source table's ncol (EI_SCH+3).
;   Otherwise GROUP BY may add hidden key columns after the visible ones;
;   GB_VIS holds only the visible count.
IS_NSEL:
    LDA PL_NCOL
    BEQ ISN_STAR        ; PL_NCOL=0 means SELECT *
    LDA GB_VIS          ; named column list: use visible count (excludes hidden GROUP BY keys)
    STA IS_N
    RTS
ISN_STAR:
    LDA EI_SCH+3        ; SELECT *: all table columns are visible
    STA IS_N
    RTS

; IS_TREC  IS_P (ZP $B6/$B7) -> target column record A in IS_SCH.
;   Record is at IS_SCH + 12 + A*16.  A must be 0..15 (no carry out of *16).
;   Inputs:  A = column index (0-based)
;   Outputs: IS_P = pointer to the 16-byte column record
;   Clobbers: A
IS_TREC:
    STA IS_P            ; store index as lo byte temporarily
    LDA #0
    STA IS_P+1
    ASL IS_P            ; *2
    ASL IS_P            ; *4
    ASL IS_P            ; *8
    ASL IS_P            ; *16  (index < 16, so the high bit never carries)
    LDA IS_P            ; add base address IS_SCH+12
    CLC
    ADC #<(IS_SCH+12)
    STA IS_P
    LDA #>(IS_SCH+12)
    ADC #0              ; carry from lo byte addition
    STA IS_P+1
    RTS

; IS_LOADT  Read the target table's .SCH file into IS_SCH.
;   Opens with EFNAME (uses .DRIVE device), reads SCHBSZ (255) bytes.
;   Validates the magic bytes 'S','Q' so a corrupt file is caught.
;   Inputs:  IS_TGT = name token for the target table
;   Outputs: IS_SCH filled with the schema header and column records
;   Errors:  EERR EM_NOTBL (TABLE NOT FOUND) if open fails or magic is wrong
;   Clobbers: A, X, Y, EVEC (via EFNAME)
IS_LOADT:
    LDA IS_TGT
    LDY #<SCHEXT
    LDX #>SCHEXT
    JSR EFNAME          ; build FNAME = "H1:TABLE.SCH"
    LDA #4              ; open for read
    JSR EF_OPEN
    BMI ISL_NF          ; N=1: open failed
    LDA #<IS_SCH
    LDY #>IS_SCH
    LDX #<SCHBSZ        ; read up to 255 bytes
    JSR EF_GETN
    JSR EF_CLOS
    LDA IS_SCH          ; check magic byte 0 = 'S'
    CMP #'S'
    BNE ISL_NF
    LDA IS_SCH+1        ; check magic byte 1 = 'Q'
    CMP #'Q'
    BNE ISL_NF
    RTS
ISL_NF:
    LDA #EM_NOTBL       ; TABLE NOT FOUND
    JMP EERR

; IS_MKSCH  Build IS_SCH from scratch for CREATE TABLE ... AS SELECT.
;   Writes the 12-byte header and one 16-byte column record per select column.
;   Column names come from the source column records (the select headers);
;   type and size are taken directly; flags are set to 0 (no AUTO).
;   After building the records, computes the row stride and checks for
;   duplicates by comparing each pair of name fields byte by byte.
;   Inputs:  IS_N = number of select columns; OB_COLREC usable via OB_J
;   Outputs: IS_SCH filled; IS_SCH+5 = stride; IS_OFF updated per column
;   Errors:  EERR EM_STRIDE (row > 255 bytes) or EM_DUPCOL (duplicate name)
;   Clobbers: A, X, Y, IS_J, IS_K, IS_P, IS_Q, IS_OFF
IS_MKSCH:
    ; --- write the schema header ---
    LDA #'S'
    STA IS_SCH          ; magic[0]
    LDA #'Q'
    STA IS_SCH+1        ; magic[1]
    LDA #1
    STA IS_SCH+2        ; version
    LDA IS_N
    STA IS_SCH+3        ; ncol
    CLC
    ADC #7              ; ceil(ncol/8) = (ncol + 7) / 8 via three right shifts
    LSR
    LSR
    LSR
    STA IS_SCH+4        ; null_bytes = ceil(ncol / 8)
    LDA #0
    LDX #6              ; zero bytes 6..11: rowcount, NEXT_ID, reserved
ISM_Z:
    STA IS_SCH,X
    INX
    CPX #12
    BNE ISM_Z
    ; first column offset = status byte (1) + null_bytes
    LDA IS_SCH+4
    CLC
    ADC #1              ; offset for the first column's data
    STA IS_OFF
    LDA #0
    STA IS_J
    ; --- build one column record per select column ---
ISM_LP:
    LDA IS_J
    CMP IS_N
    BCS ISM_DONE        ; all columns processed
    STA OB_J
    JSR OB_COLREC       ; EVEC -> projected column record IS_J in EI_SCH
    LDA IS_J
    JSR IS_TREC         ; IS_P -> destination record in IS_SCH
    LDY #15             ; zero the whole 16-byte record first
    LDA #0
ISM_CZ:
    STA (IS_P),Y
    DEY
    BPL ISM_CZ          ; DEY sets N when Y wraps to $FF (was 0); BPL stops
    LDY #11             ; copy source fields 0..11: name[0..9], type[10], size[11]
ISM_CN:
    LDA (EVEC),Y        ; source: name 0-9, type at [10], stored size at [11]
    STA (IS_P),Y
    DEY
    BPL ISM_CN
    LDY #12
    LDA IS_OFF
    STA (IS_P),Y        ; store column offset [12]
    LDY #11
    CLC
    ADC (IS_P),Y        ; IS_OFF += this column's size
    BCS ISM_BIG         ; carry: row would exceed 255 bytes
    STA IS_OFF
    INC IS_J
    JMP ISM_LP
ISM_BIG:
    LDA #EM_STRIDE      ; STRIDE > 255
    JMP EERR
ISM_DONE:
    LDA IS_OFF
    STA IS_SCH+5        ; stride = total row size
    ; --- O(n^2) duplicate-name check: compare every pair ---
    LDA #0
    STA IS_J
ISM_D1:
    LDA IS_J
    CMP IS_N
    BCS ISM_RTS         ; outer loop done
    STA IS_K            ; IS_K starts at IS_J; inner loop increments before compare
ISM_D2:
    INC IS_K
    LDA IS_K
    CMP IS_N
    BCS ISM_D3          ; inner loop done for this outer index
    LDA IS_J
    JSR IS_TREC         ; IS_P -> record IS_J
    LDA IS_P            ; save IS_P in IS_Q so IS_TREC can overwrite IS_P
    STA IS_Q
    LDA IS_P+1
    STA IS_Q+1
    LDA IS_K
    JSR IS_TREC         ; IS_P -> record IS_K
    LDY #9              ; compare name bytes 0..9 (10 bytes, space-padded)
ISM_DC:
    LDA (IS_P),Y        ; byte from record IS_K
    CMP (IS_Q),Y        ; byte from record IS_J
    BNE ISM_D2          ; different: not a duplicate
    DEY
    BPL ISM_DC          ; BPL exits when Y goes below 0 (all 10 bytes matched)
    LDA #EM_DUPCOL      ; DUPLICATE COLUMN
    JMP EERR
ISM_D3:
    INC IS_J
    JMP ISM_D1
ISM_RTS:
    RTS

; -----------------------------------------------------------------------------
; IS_RUN  Called by EI_SELECT after the scan is done and the result file is
; open for reading on IOCB #3.  Instead of displaying rows, appends every
; result row (translated via IS_BUILD) to the target table's .DAT file.
; For CREATE: writes the .SCH first, opens an empty .DAT (mode 8), then
; appends (mode 9).  For INSERT: reloads IS_SCH (IS_SCH/$B000 may have been
; overwritten by GRPFIRST / JOIN during the scan) then opens .DAT mode 9.
;
; Inputs:  IS_MODE, IS_TGT, IS_N, DISP_STRIDE, result rows on IOCB #3
; Outputs: target .DAT appended; IS_SCH row count and NEXT_ID updated;
;          prints "n rows inserted" (via OUTDEC16 + OUTS) and flushes
; Errors:  ISR_CIO -> ES_ERR_LCLOSE on any CIO failure
; -----------------------------------------------------------------------------
IS_RUN:
    JSR IS_NSEL         ; recompute IS_N (safe to call again)
    LDA IS_MODE
    CMP #2
    BEQ ISR_CRE
    JSR IS_LOADT        ; INSERT: IS_SCH/$B000 was reused by scan; reload from disk
    JMP ISR_OPEN
ISR_CRE:
    ; CREATE: build schema and write .SCH, then create an empty .DAT
    JSR IS_MKSCH        ; (re)build IS_SCH from projected columns
    JSR IS_WSCH         ; write IS_SCH to disk
    LDA IS_TGT
    LDY #<DATEXT
    LDX #>DATEXT
    JSR EFNAME          ; FNAME = "H1:TABLE.DAT"
    LDA #8              ; CIO mode 8 = create/write (makes an empty file)
    JSR EF_OPEN
    BMI ISR_CIO
    JSR EF_CLOS         ; close immediately; we reopen in append mode below
ISR_OPEN:
    LDA IS_TGT
    LDY #<DATEXT
    LDX #>DATEXT
    JSR EFNAME
    LDA #9              ; CIO mode 9 = open for append
    JSR EF_OPEN
    BMI ISR_CIO
    LDA #0
    STA IS_CL           ; IS_CH:IS_CL = rows written (16-bit counter)
    STA IS_CH
    STA DS_HAVE         ; DISTINCT: no previous row yet
ISR_ROW:
    LDA IS_CL
    LDX IS_CH
    JSR LM_CHK          ; LIMIT n rows inserted: stop (ENGOUTF.ASM)
    BCS ISR_END
    ; read one result row from the temp file (IOCB #3) into READBUF
    LDA #<READBUF
    LDY #>READBUF
    LDX DISP_STRIDE     ; number of bytes per projected row
    JSR LS_GETN
    LDA IC3BLL          ; IC3BLL = bytes actually read (CIO fills this)
    CMP DISP_STRIDE
    BCC ISR_END         ; short read: end of file
    JSR DS_SKIP         ; DISTINCT duplicate: don't insert it (ENGDIST.ASM)
    BCS ISR_ROW
    JSR IS_BUILD        ; translate result row in READBUF -> target row in IS_ROW
    LDA #<IS_ROW
    LDY #>IS_ROW
    LDX IS_SCH+5        ; target stride (bytes per row)
    JSR EF_PUTN         ; write IS_ROW to the .DAT file on IOCB #1
    BMI ISR_CIO
    INC IS_CL           ; rows written lo
    BNE ISR_R1
    INC IS_CH           ; rows written hi (carry)
ISR_R1:
    INC IS_SCH+6        ; IS_SCH+6/7 = total rows in this schema (lo)
    BNE ISR_ROW
    INC IS_SCH+7        ; rows hi
    JMP ISR_ROW
ISR_CIO:
    JMP ES_ERR_LCLOSE   ; CIO error: close open files and report
ISR_END:
    JSR EF_CLOS         ; close the .DAT (IOCB #1)
    JSR LS_CLOS         ; close the result file (IOCB #3)
    JSR IS_WSCH         ; rewrite .SCH with updated row count and NEXT_ID
    LDA IS_CL
    STA EI_LO
    LDA IS_CH
    STA EI_HI
    JSR ST_NUM          ; "--- " + the row count (ENGPAD.ASM)
    LDA #<IS_MSG
    LDY #>IS_MSG
    JSR OUTS            ; " rows inserted"
    JSR ST_END          ; " ---" and flush
    CLC                 ; success
    RTS

; IS_WSCH  Write IS_SCH to the target table's .SCH file.
;   Byte count = 12 (header) + ncol * 16 (column records).
;   ncol * 16 is computed by shifting ncol left four times (multiply by 16).
;   Inputs:  IS_TGT, IS_SCH filled
;   Outputs: .SCH written; EF_CLOS called (IOCB #1 closed)
;   Errors:  ISR_CIO on open/write failure
;   Clobbers: A, X, Y
IS_WSCH:
    LDA IS_TGT
    LDY #<SCHEXT
    LDX #>SCHEXT
    JSR EFNAME          ; FNAME = "H1:TABLE.SCH"
    LDA #8              ; mode 8 = create/write (truncates existing file)
    JSR EF_OPEN
    BMI ISR_CIO
    LDA IS_SCH+3        ; ncol
    ASL                 ; *2
    ASL                 ; *4
    ASL                 ; *8
    ASL                 ; *16
    CLC
    ADC #12             ; + 12-byte header
    TAX                 ; X = total bytes to write
    LDA #<IS_SCH
    LDY #>IS_SCH
    JSR EF_PUTN         ; write X bytes from IS_SCH
    BMI ISR_CIO
    JMP EF_CLOS         ; close IOCB #1

; IS_BUILD  Translate one result row from READBUF into a target row in IS_ROW.
;   For each target column (0..ncol-1):
;     - if IS_J >= IS_N (no matching select column): NULL (or AUTO next_id)
;     - else check the result row's null bitmap (READBUF+2); if set: NULL
;     - else copy value, converting INT->REAL when needed; for CHAR truncate
;       to fit the target width; for AUTO INT columns, raise IS_SCH NEXT_ID
;   The result row layout: [2 bytes row_num][NB null bytes][data...]
;   null byte for column j is bit (j AND 7) of READBUF[2 + j/8].
;
;   Inputs:  READBUF = source row; IS_SCH = target schema; IS_N = visible cols
;            OB_COLREC/OB_COLOFF usable via OB_J
;   Outputs: IS_ROW built; IS_SCH+8/9 (NEXT_ID) may be raised
;   Clobbers: A, X, Y, IS_J, IS_T, IS_ST, IS_TT, IS_TSZ, IS_TOFF, IS_AUTO,
;             IS_VL, IS_VH, EWSTK (INT->REAL promotion uses slot 0)
IS_BUILD:
    LDX IS_SCH+5        ; zero IS_ROW[0..stride-1] (clears null bitmap and CHAR padding)
    LDA #0
ISB_Z:
    DEX
    STA IS_ROW,X
    BNE ISB_Z           ; BNE taken until X wraps to 0, zeroing all stride bytes
    LDA #1
    STA IS_ROW          ; IS_ROW[0] = status byte: 1 = live
    LDA #0
    STA IS_J            ; IS_J = target column index
ISB_LP:
    LDA IS_J
    CMP IS_SCH+3        ; IS_SCH+3 = target ncol
    BCC ISB_COL
    RTS                 ; all target columns processed
ISB_COL:
    JSR IS_TREC         ; IS_P -> target column record IS_J
    LDY #10
    LDA (IS_P),Y        ; [10] = type (1=INT, 2=REAL, 3=CHAR)
    STA IS_TT
    INY
    LDA (IS_P),Y        ; [11] = size (stored bytes)
    STA IS_TSZ
    INY
    LDA (IS_P),Y        ; [12] = offset within the row
    STA IS_TOFF
    INY
    LDA (IS_P),Y        ; [13] = flags
    AND #1              ; bit 0 = AUTO
    STA IS_AUTO
    LDA IS_J
    CMP IS_N
    BCC ISB_HAVE        ; IS_J < IS_N: there is a matching select column
    JMP ISB_NULL        ; IS_J >= IS_N: no select column -> NULL
ISB_HAVE:
    STA OB_J            ; OB_J = IS_J for OB_COLREC/OB_COLOFF
    ; check the null bitmap in the result row: bit (j AND 7) of READBUF[2 + j/8]
    LSR                 ; IS_J / 8 -> byte index (using the value still in A)
    LSR
    LSR
    TAX
    LDA READBUF+2,X     ; null bitmap byte (result row starts with 2-byte row_num)
    STA IS_T
    LDA IS_J
    AND #7              ; IS_J mod 8 -> bit position
    TAX
    LDA BITMASK,X       ; single-bit mask
    AND IS_T
    BEQ ISB_NN          ; bit clear: not null
    JMP ISB_NULL        ; bit set: source column is NULL
ISB_NN:
    JSR OB_COLREC       ; EVEC -> source projected column record
    LDY #10
    LDA (EVEC),Y        ; source type
    STA IS_ST
    JSR OB_COLOFF       ; A = byte offset of this column's data in READBUF
    TAX                 ; X = source offset in READBUF
    LDA IS_TT           ; dispatch on target type
    CMP #3
    BEQ ISB_CHR
    CMP #2
    BEQ ISB_REAL
    ; --- target INT: copy 2 bytes; check AUTO ---
    LDY IS_TOFF
    LDA READBUF,X       ; lo byte
    STA IS_ROW,Y
    STA IS_VL
    LDA READBUF+1,X     ; hi byte
    STA IS_ROW+1,Y
    STA IS_VH
    LDA IS_AUTO
    BEQ ISB_INX
    JSR IS_RAISET       ; AUTO column with explicit value: raise IS_SCH NEXT_ID
ISB_INX:
    JMP ISB_NX
ISB_REAL:
    ; --- target REAL: source is INT or REAL ---
    LDA IS_ST
    CMP #1
    BNE ISB_R6          ; source is already REAL: copy 6 bytes directly
    ; source is INT: promote via EW_I2R (uses EWSTK slot 0)
    LDA READBUF,X       ; lo byte of source INT
    STA EWSTK+1
    LDA READBUF+1,X     ; hi byte
    STA EWSTK+2
    LDA #EWT_INT
    STA EWSTK           ; slot 0 type = INT
    LDX #0              ; slot index
    JSR EW_I2R          ; convert INT -> REAL in slot 0 (result in EWSTK+1..+6)
    LDY IS_TOFF
    LDX #0
ISB_RI:
    LDA EWSTK+1,X       ; copy 6 BCD bytes from EWSTK slot 0 to IS_ROW
    STA IS_ROW,Y
    INY
    INX
    CPX #6
    BNE ISB_RI
    JMP ISB_NX
ISB_R6:
    ; source is REAL: copy 6 bytes directly from READBUF
    LDY IS_TOFF
    LDA #6
    STA IS_T            ; byte counter
ISB_RC:
    LDA READBUF,X
    STA IS_ROW,Y
    INX
    INY
    DEC IS_T
    BNE ISB_RC
    JMP ISB_NX
ISB_CHR:
    ; --- target CHAR: copy min(source_len, target_size-1) chars ---
    ; CHAR storage: [len][chars]; target has IS_TSZ bytes = len_byte + IS_TSZ-1 chars
    LDY IS_TSZ
    DEY                 ; max storable chars = IS_TSZ - 1
    TYA
    CMP READBUF,X       ; compare with source length byte (READBUF[offset])
    BCC ISB_CL          ; max < source len: truncate to max
    LDA READBUF,X       ; max >= source len: use source length
ISB_CL:
    STA IS_T            ; IS_T = chars to copy
    LDY IS_TOFF
    STA IS_ROW,Y        ; store length byte
ISB_CC:
    LDA IS_T
    BEQ ISB_NX          ; no more chars
    INX                 ; advance source pointer
    INY                 ; advance dest pointer
    LDA READBUF,X
    STA IS_ROW,Y
    DEC IS_T
    JMP ISB_CC
ISB_NULL:
    ; --- NULL: for AUTO columns assign next_id; for others set null bit ---
    LDA IS_AUTO
    BEQ ISB_SETN        ; not AUTO: mark null bit
    ; AUTO column NULL: assign NEXT_ID+1 (same as plain INSERT)
    INC IS_SCH+8        ; increment NEXT_ID lo
    BNE ISB_A1
    INC IS_SCH+9        ; carry into hi byte
ISB_A1:
    LDY IS_TOFF
    LDA IS_SCH+8        ; store new NEXT_ID lo into the row
    STA IS_ROW,Y
    LDA IS_SCH+9        ; store new NEXT_ID hi
    STA IS_ROW+1,Y
    JMP ISB_NX
ISB_SETN:
    ; set bit (IS_J AND 7) of IS_ROW[1 + IS_J/8] (the null bitmap)
    LDA IS_J
    LSR
    LSR
    LSR                 ; IS_J / 8 -> byte index
    TAX
    LDA IS_J
    AND #7              ; IS_J mod 8 -> bit position
    TAY
    LDA BITMASK,Y       ; single-bit mask
    ORA IS_ROW+1,X      ; set the bit in the null bitmap
    STA IS_ROW+1,X
ISB_NX:
    INC IS_J
    JMP ISB_LP

; IS_RAISET  Raise NEXT_ID in IS_SCH+8/9 to IS_VH:IS_VL if that value is larger.
;   Like IS_RAISE but operates on IS_SCH (the target schema) instead of EI_SCH.
;   Used by IS_BUILD when an AUTO column receives an explicit value.
;   Inputs:  IS_VH:IS_VL = candidate value; IS_SCH+9/8 = current NEXT_ID
;   Outputs: IS_SCH+8/9 updated if IS_VH:IS_VL > current NEXT_ID
;   Clobbers: A
IS_RAISET:
    LDA IS_SCH+9        ; current NEXT_ID hi
    CMP IS_VH
    BCC IST_SET         ; current hi < new hi: update
    BNE IST_RTS         ; current hi > new hi: no update
    LDA IS_SCH+8        ; high bytes equal: compare lo bytes
    CMP IS_VL
    BCS IST_RTS         ; current lo >= new lo: no update
IST_SET:
    LDA IS_VL
    STA IS_SCH+8
    LDA IS_VH
    STA IS_SCH+9
IST_RTS:
    RTS

; --- data ---
IS_MSG:  dta c' rows inserted',0
ENGMSG11: dta c'TABLE EXISTS',0       ; EM_TBLX
ENGMSG12: dta c'DUPLICATE COLUMN',0   ; EM_DUPCOL
ENGMSG13: dta c'TOO MANY COLUMNS',0   ; EM_MANYCOL
IS_MODE: dta 0          ; 0 = none, 1 = INSERT ... SELECT, 2 = CREATE ... AS SELECT
IS_TGT:  dta 0          ; TOKBUF offset of the target table name token
IS_N:    dta 0          ; number of visible select columns (from IS_NSEL)
IS_J:    dta 0          ; current column loop index
IS_K:    dta 0          ; inner loop index for duplicate-name check
IS_T:    dta 0          ; scratch byte (char count, byte counter, null bit temp)
IS_ST:   dta 0          ; source column type (1=INT, 2=REAL, 3=CHAR)
IS_TT:   dta 0          ; target column type
IS_TSZ:  dta 0          ; target column stored size in bytes
IS_TOFF: dta 0          ; target column data offset within the row
IS_AUTO: dta 0          ; 1 if the current target column has the AUTO flag
IS_OFF:  dta 0          ; running row offset for IS_MKSCH
IS_VL:   dta 0          ; lo byte of an INT value (for NEXT_ID raise checks)
IS_VH:   dta 0          ; hi byte of an INT value
IS_CL:   dta 0          ; rows written counter lo
IS_CH:   dta 0          ; rows written counter hi
