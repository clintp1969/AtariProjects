; =============================================================================
; ENGUPD.ASM - UPDATE table SET col = expr {, col = expr} [WHERE cond].
; $6100 segment.  Stage 1: single table (UPDATE ... FROM ... ON comes next).
;
; Plan from the parser: PL_COLS[i] = target column name token, PL_VALS[i] =
; PL_CODE offset of its expression, PL_NCOL = number of assignments.
;
; Setup: resolve every target column, and check the expression type fits
;   INT column  <- INT              REAL column <- INT or REAL
;   CHAR column <- CHAR             any column  <- NULL
; (else TYPE MISMATCH, before anything is written).
; Scan: T.DAT in update mode; NOTE, GET the row; if live and WHERE passes:
;   copy it to ROWBUF, evaluate every expression on the OLD row (READBUF), write
;   each result into ROWBUF (null bit set/cleared, CHAR as [len][chars][$00 pad]),
;   POINT back and PUT the whole row (which leaves the file at the next row).
; Prints "n rows updated".
; =============================================================================

; -----------------------------------------------------------------------------
; EUPDATE  Entry from ENGINE: UPDATE t SET col=expr {, col=expr} [WHERE cond]
;          and UPDATE t1 FROM t2 ON a.x=b.y SET col=expr {, ...} [WHERE cond].
; Plan fields used:
;   PL_NTAB    1 = single table, 2 = FROM join
;   PL_TABS    table name tokens (T1 at [0], T2 at [4] for FROM)
;   PL_NCOL    number of SET assignments
;   PL_COLS[i] target column name token for the i-th assignment
;   PL_VALS[i] PL_CODE offset of the i-th expression
;   PL_WHERE   bytecode offset or $FF
; Type rules at setup time:
;   INT column  <- INT             REAL column <- INT or REAL (INT promoted)
;   CHAR column <- CHAR            any column  <- NULL
; -----------------------------------------------------------------------------
EUPDATE:
    JSR ED_LOADSCH               ; read T1 schema into EI_SCH; set ECOFF/ENULL/EROW
    LDA PL_NTAB
    CMP #2
    BCC UPS_GO                   ; single-table UPDATE: skip join setup
    JSR EJ_SETUP                 ; UPDATE..FROM: open T2, merge schemas into EI_SCH, resolve ON
    LDA EI_SCH+3
    STA ECOFF                    ; merged ncol (T1 + T2 columns combined)

    ; --- resolve each SET target column and type-check its expression ---
UPS_GO:
    LDA #0
    STA ECIDX                    ; ECIDX: index of the current assignment (0..PL_NCOL-1)
UPS_LP:
    LDA ECIDX
    CMP PL_NCOL
    BCS UPS_OK                   ; all assignments checked
    JSR EI_FINDCOL               ; A = column index in EI_SCH; EVEC -> its record
    CMP #$FF
    BNE UPS_COL
    LDA #EM_BADCOL               ; column name not found
    JMP EERR
UPS_COL:
    LDX PL_NTAB                  ; with FROM only T1 columns (index < J_N1) can be SET
    CPX #2
    BCC UPS_T1
    CMP J_N1                     ; J_N1 = number of T1 columns in the merged schema
    BCC UPS_T1
    LDA #EM_BADCOL               ; tried to SET a T2 column
    JMP EERR
UPS_T1:
    LDX ECIDX
    STA UP_COL,X                 ; save the resolved column index for the scan loop
    LDY #10
    LDA (EVEC),Y
    STA UP_RT                    ; target type: 1=INT, 2=REAL, 3=CHAR
    LDY PL_VALS,X                ; PL_CODE offset of this expression
    LDA PL_CODE,Y                ; first bytecode word
    CMP #W_NULL
    BNE UPS_INF
    LDA PL_CODE+1,Y              ; second word: W_END after W_NULL = bare NULL literal
    CMP #W_END
    BEQ UPS_NEXT                 ; SET col = NULL: allowed for any column type
UPS_INF:
    LDA PL_VALS,X
    JSR EX_INFER                 ; static type inference: EX_T = stack type of the expression
    LDA EX_T
    LDX UP_RT
    CMP EX_ETYP,X               ; EX_ETYP[type] = expected stack type for that column type
    BEQ UPS_NEXT                 ; types match exactly
    CMP #EWT_INT
    BNE UPS_BAD
    CPX #2                       ; INT expression into a REAL column: promoted at write time
    BEQ UPS_NEXT
UPS_BAD:
    LDA #EM_TYPE
    JMP EERR
UPS_NEXT:
    INC ECIDX
    JMP UPS_LP

UPS_OK:
    LDA PL_NTAB
    CMP #2
    BCC UPS_ONE
    JMP UPJ_RUN                  ; two tables: use the block-nested-loop path

    ; --- single-table scan: NOTE/GET/POINT/PUT for each matching row ---
UPS_ONE:
    JSR ED_OPENU                 ; open T1.DAT in update mode (12) on IOCB #1
UP_ROW:
    JSR ED_NOTE                  ; NOTE: snapshot the file position for this row
    BMI UP_ERR
    JSR ED_GETROW                ; read one row into READBUF; C=1 = EOF
    BCS UP_EOF
    LDA READBUF                  ; status byte
    CMP #1
    BNE UP_ROW                   ; skip deleted rows
    JSR ED_MATCH                 ; C=1: WHERE passes (or no WHERE)
    BCC UP_ROW
    ; copy old row to ROWBUF, then apply each SET expression on top
    LDY EI_SCH+5                 ; stride = row size in bytes
UP_CP:
    DEY
    LDA READBUF,Y                ; copy old row bytes from high to low (safe with DEY loop)
    STA ROWBUF,Y
    CPY #0
    BNE UP_CP
    LDA #0
    STA UP_I                     ; UP_I: index of the current SET assignment
UP_SET:
    LDX UP_I
    CPX PL_NCOL
    BCS UP_PUT                   ; all assignments evaluated
    LDA PL_VALS,X                ; PL_CODE offset of this expression
    JSR EW_EVAL                  ; evaluate on READBUF (old row values); result -> EWSTK slot 0
    JSR UP_STORE                 ; write EWSTK slot 0 into ROWBUF at the target column
    INC UP_I
    JMP UP_SET
UP_PUT:
    JSR ED_POINT                 ; POINT back to the row's status byte
    BMI UP_ERR
    LDA #<ROWBUF
    LDY #>ROWBUF
    LDX EI_SCH+5                 ; stride = bytes to write
    JSR EF_PUTN                  ; PUT the whole modified row; file advances to next row
    BMI UP_ERR
    JSR ED_INC                   ; count this updated row
    JMP UP_ROW
UP_EOF:
    LDA #<UP_MSG
    LDY #>UP_MSG
    JMP ED_FINISH                ; close, print "n rows updated", return
UP_ERR:
    JMP ES_ERR_LCLOSE

; -----------------------------------------------------------------------------
; UP_STORE  Write EWSTK slot 0 into ROWBUF at the column position for
;           assignment UP_I (target column UP_COL[UP_I]).
; Handles INT (2 bytes), REAL (6 bytes, with INT->REAL promotion), and
; CHAR ([len][chars][$00 pad]) storage.  Also updates the null bitmap.
; Clobbers: UP_C, UP_RT, UP_SZ, UP_OFF, UP_NB, UP_MSK and other UP_* temps.
; -----------------------------------------------------------------------------
UP_STORE:
    LDX UP_I
    LDA UP_COL,X
    STA UP_C                     ; UP_C = target column index (into EI_SCH)
    JSR EI_SETSCHP               ; EVEC -> target column's schema record (EW_EVAL moved EVEC)
    LDY #10
    LDA (EVEC),Y
    STA UP_RT                    ; column type: 1=INT, 2=REAL, 3=CHAR
    INY
    LDA (EVEC),Y
    STA UP_SZ                    ; column stored byte size
    INY
    LDA (EVEC),Y
    STA UP_OFF                   ; column offset within the row (from status byte)
    LDA PL_NTAB
    CMP #2
    BCC UPST_NB                  ; single-table: offset is already correct for ROWBUF
    ; UPDATE..FROM: schema offset is in the merged row; adjust back to T1's own layout.
    ; The merged row has J_CN = T1 null bytes; T1's real row has J_NB1 null bytes.
    LDA UP_OFF
    SEC
    SBC J_CN                     ; subtract the merged null-bitmap size
    CLC
    ADC J_NB1                    ; add T1's own null-bitmap size
    STA UP_OFF
UPST_NB:
    ; compute the null-bit position: bit (c AND 7) of ROWBUF[1 + c/8]
    LDA UP_C
    LSR
    LSR
    LSR                          ; c / 8 = null-bitmap byte index (0-based)
    TAX
    INX                          ; +1: ROWBUF[0] is the status byte; null map starts at [1]
    STX UP_NB                    ; UP_NB = ROWBUF byte index of the null bitmap byte
    LDA UP_C
    AND #7                       ; c AND 7 = bit position within the byte
    TAX
    LDA BITMASK,X                ; BITMASK[n] = $01 << n
    STA UP_MSK                   ; UP_MSK = the null bit to set or clear
    LDA EWSTK                    ; EWSTK[0] = type; 0 = NULL
    BNE UPST_VAL
    ; NULL value: set the null bit and zero the data field
    LDX UP_NB
    LDA UP_MSK
    ORA ROWBUF,X                 ; set the null bit in the bitmap
    STA ROWBUF,X
    LDY UP_OFF
    LDX UP_SZ
    LDA #0
UPST_Z:
    STA ROWBUF,Y                 ; zero out the data bytes
    INY
    DEX
    BNE UPST_Z
    RTS
UPST_VAL:
    LDX UP_NB                    ; non-NULL value: clear the null bit
    LDA UP_MSK
    EOR #$FF                     ; invert mask: clear only this bit
    AND ROWBUF,X
    STA ROWBUF,X
    LDA UP_RT
    CMP #3
    BEQ UPST_CHR                 ; CHAR column
    CMP #2
    BNE UPST_INT                 ; INT column (falls through if not REAL)
    LDA EWSTK                    ; REAL column: check whether the value is INT
    CMP #EWT_INT
    BNE UPST_R6                  ; already REAL: copy 6 bytes directly
    LDX #0
    JSR EW_I2R                   ; promote INT at slot 0 to REAL in place
UPST_R6:
    LDY UP_OFF
    LDX #0
UPST_RL:
    LDA EWSTK+1,X                ; EWSTK slot 0 value bytes (+1..+6)
    STA ROWBUF,Y
    INY
    INX
    CPX #6
    BNE UPST_RL
    RTS
UPST_INT:
    LDY UP_OFF
    LDA EWSTK+1                  ; INT lo byte
    STA ROWBUF,Y
    INY
    LDA EWSTK+2                  ; INT hi byte
    STA ROWBUF,Y
    RTS
UPST_CHR:
    ; CHAR storage: [len][chars][$00 pad to size-1 chars]
    ; The string pointer is in EWSTK[+1]/[+2] (lo/hi), length in EWSTK[+3].
    LDA EWSTK+1
    STA $CB                      ; $CB/$CC = string pointer (SRC ZP, re-used as temp here)
    LDA EWSTK+2
    STA $CC
    LDX UP_SZ
    DEX
    STX UP_MAX                   ; UP_MAX = size-1 = max chars to store
    TXA
    CMP EWSTK+3                  ; UP_MAX vs actual string length
    BCC UPST_CL                  ; UP_MAX < length: truncate
    LDA EWSTK+3                  ; UP_MAX >= length: use the actual length
UPST_CL:
    STA UP_L                     ; UP_L = chars to copy (capped at UP_MAX)
    LDY UP_OFF
    STA ROWBUF,Y                 ; write the length byte first
    INY
    STY UP_D                     ; UP_D = current ROWBUF write index
    LDA #0
    STA UP_J                     ; UP_J = current char index (0..UP_MAX-1)
UPST_CC:
    LDA UP_J
    CMP UP_MAX                   ; reached the allocated width?
    BCS UPST_CD                  ; yes: done (field fully written)
    CMP UP_L                     ; past the string's actual length?
    BCS UPST_PAD                 ; yes: pad with zeros
    TAY
    LDA ($CB),Y                  ; ($CB),Y = chars pointer + index; read one char
    JMP UPST_PUT
UPST_PAD:
    LDA #0                       ; zero padding byte
UPST_PUT:
    LDY UP_D
    STA ROWBUF,Y                 ; store char or pad byte
    INC UP_D
    INC UP_J
    JMP UPST_CC
UPST_CD:
    RTS

; -----------------------------------------------------------------------------
; UP_PFROM  Parser for the optional FROM clause after the SET list.
; Syntax: [FROM table2 [[AS] alias] ON a.col = b.col] [WHERE cond]
; The FROM table is added as PL_TABS entry 1 (INNER join flag), so EJ_SETUP
; can build the merged schema exactly as it does for SELECT..JOIN.
; Called from PARSE.ASM after the SET column list is accepted.
; -----------------------------------------------------------------------------
UP_PFROM:
    LDA #K_FROM
    JSR ACCKW                    ; optional FROM keyword; C=1 if present
    BCC UPF_WHERE                ; no FROM: skip to WHERE
    LDA #J_INNER
    JSR TABREF                   ; parse T2 name + optional alias; store in PL_TABS[1]
    LDA #K_ON
    JSR EXPKW                    ; require ON keyword
    LDA PL_NTAB                  ; PL_NTAB = 2 after TABREF (1-based entry index)
    ASL                          ; *2
    ASL                          ; *4 (each PL_TABS entry is 4 bytes)
    TAX
    LDA PL_CLEN                  ; PL_CLEN = current bytecode write offset
    STA PL_TABS-4+3,X            ; store as the ON code start offset for T2
    JSR CONDCODE                 ; compile the ON condition into PL_CODE
UPF_WHERE:
    JMP OPTWHERE                 ; tail call: parse optional WHERE clause

; -----------------------------------------------------------------------------
; UPJ_RUN  UPDATE t1..FROM t2 ON a.x=b.y [WHERE]: block nested-loop join but
; with NOTE/POINT rewrites.  T2 is on IOCB #4; T1 on IOCB #1 in update mode.
; Algorithm (each outer iteration is one T1 batch):
;   1. Read up to 255 T1 rows into PRIBUF; save each row's NOTE position in
;      UPJ_PL/PM/PH (3-byte arrays, using the ORDER BY buffers which are free).
;   2. NOTE the position after the batch (to resume T1 there next time).
;   3. Open T2 and read it in SECBUF batches; for each T1 row still at status 1
;      scan T2 for a row with equal ON key: EJ_BUILD + WHERE + UPJ_APPLY.
;      Each T1 row is rewritten at most once (marked status 2 in PRIBUF copy).
;   4. POINT back to the saved batch-end position; loop for the next T1 batch.
; Self-join (T1 name == T2 name) is refused with EM_SELFUP.
; -----------------------------------------------------------------------------
UPJ_PL  = OBPL          ; T1 row NOTE positions: lo bytes  (ORDER BY buffers,
UPJ_PM  = OBPH          ;                        mid bytes   free during UPDATE)
UPJ_PH  = MRGBUF        ;                        hi bytes

UPJ_RUN:
    ; refuse UPDATE t ... FROM t (self-join): later batches would see
    ; rows already rewritten by earlier batches; DOS may hold a stale sector
    LDX PL_TABS+0                ; T1 name token
    LDY PL_TABS+4                ; T2 name token
    JSR EJ_TOKEQ                 ; compare the two name tokens (source text)
    BNE UPJ_GO                   ; different names: allow
    LDA #EM_SELFUP               ; same table on both sides
    JMP EERR
UPJ_GO:
    JSR ED_OPENU                 ; open T1.DAT in update mode (12) on IOCB #1
UPJ_BATCH:
    LDA #0
    STA UPJ_N                    ; rows loaded into this T1 batch
    STA UPJ_EOF                  ; 0 = more T1 rows exist after this batch
    LDA #<PRIBUF
    STA J_PP                     ; J_PP = pointer to the current row in PRIBUF
    LDA #>PRIBUF
    STA J_PP+1
UPJ_FILL:
    ; fill the batch: up to 255 rows, or until PRIBUF would overflow
    LDA UPJ_N
    CMP #255
    BCS UPJ_FULL                 ; hit the 255 NOTE-slot limit
    LDA J_PP                     ; check whether one more row (J_S1 bytes) fits
    CLC
    ADC J_S1
    LDA J_PP+1
    ADC #0
    CMP #>(PRIBUF+PRISZ)         ; past the end of PRIBUF?
    BCS UPJ_FULL
    JSR ED_NOTE                  ; NOTE the position before reading this row
    BPL UPJ_F1
    JMP UP_ERR
UPJ_F1:
    LDX UPJ_N
    LDA ED_POS                   ; save the 3-byte NOTE position for this slot
    STA UPJ_PL,X
    LDA ED_POS+1
    STA UPJ_PM,X
    LDA ED_POS+2
    STA UPJ_PH,X
    LDA J_PP                     ; read the T1 row into PRIBUF at J_PP
    LDY J_PP+1
    LDX J_S1                     ; J_S1 = T1 row stride
    JSR EF_GETN
    LDA IC1BLL
    CMP J_S1
    BCC UPJ_LAST                 ; short read = EOF: this was the last T1 row
    INC UPJ_N                    ; one more row in the batch
    LDA J_PP                     ; advance J_PP by J_S1 bytes
    CLC
    ADC J_S1
    STA J_PP
    BCC UPJ_FJ
    INC J_PP+1
UPJ_FJ:
    JMP UPJ_FILL
UPJ_LAST:
    INC UPJ_EOF                  ; mark: T1 is exhausted; no resume needed
UPJ_FULL:
    LDA J_PP                     ; J_PE = one-past-end of the batch in PRIBUF
    STA J_PE
    LDA J_PP+1
    STA J_PE+1
    LDA UPJ_N
    BNE UPJ_HAVE
    JMP UPJ_DONE                 ; empty batch = we were already at EOF
UPJ_HAVE:
    LDA UPJ_EOF
    BNE UPJ_T2                   ; T1 is done: no resume point needed
    JSR ED_NOTE                  ; NOTE the byte after the batch (resume point)
    LDA ED_POS
    STA UPJ_RES
    LDA ED_POS+1
    STA UPJ_RES+1
    LDA ED_POS+2
    STA UPJ_RES+2

UPJ_T2:
    ; --- scan T2 against the whole T1 batch ---
    LDA PL_TABS+4                ; T2 name token
    LDY #<DATEXT
    LDX #>DATEXT
    JSR EFNAME                   ; build FNAME = H1:T2.DAT
    JSR EJ_OPEN4                 ; open T2.DAT on IOCB #4
    BPL UPJ_IN
    JMP UP_ERR
UPJ_IN:
    ; EJ_READ fills SECBUF with as many T2 rows as fit
    LDA J_SLEN
    STA J_LENL                   ; J_SLEN = T2 file length in bytes (lo/hi)
    LDA J_SLEN+1
    STA J_LENH
    LDX #CIOB4
    LDA #<SECBUF
    LDY #>SECBUF
    JSR EJ_READ                  ; read a SECBUF batch from T2
    LDX #CIOB4
    LDA ICBLL,X                  ; bytes actually read (lo)
    STA J_SE
    LDA ICBLH,X                  ; bytes actually read (hi)
    STA J_SE+1
    ORA J_SE
    BNE UPJ_IN2                  ; got some bytes: process the batch
    JSR EJ_CLOS4                 ; T2 exhausted: close IOCB #4
    JMP UPJ_NEXTB
UPJ_IN2:
    ; convert byte count to end pointer: J_SE = SECBUF + bytes_read
    LDA J_SE+1
    CLC
    ADC #>SECBUF
    STA J_SE+1                   ; J_SE lo is already the byte count lo; add SECBUF hi
    LDA #0
    STA UPJ_I                    ; UPJ_I: index into the T1 batch
    LDA #<PRIBUF
    STA J_PP                     ; J_PP: pointer to current T1 row in PRIBUF
    LDA #>PRIBUF
    STA J_PP+1
UPJ_P:
    ; for each T1 row in the batch...
    LDA UPJ_I
    CMP UPJ_N
    BCC UPJ_P1
    JMP UPJ_IN                   ; all T1 rows processed for this T2 batch; get next T2 batch
UPJ_P1:
    LDY #0
    LDA (J_PP),Y                 ; check T1 row status (in PRIBUF copy)
    CMP #1
    BNE UPJ_PN                   ; status 0 (deleted) or 2 (already updated): skip
    JSR UPJ_KEY1                 ; extract T1 ON key into JKEY; C=1 if NULL
    BCS UPJ_PN                   ; NULL key: no match possible
    LDA #<SECBUF
    STA J_SP                     ; J_SP: pointer to current T2 row in SECBUF
    LDA #>SECBUF
    STA J_SP+1
UPJ_S:
    ; scan T2 batch for a T2 row matching this T1 row
    LDA J_SP+1
    CMP J_SE+1                   ; T2 pointer vs end pointer (hi bytes)
    BCC UPJ_S1                   ; hi < end_hi: more rows
    BNE UPJ_PN                   ; hi > end_hi: past end
    LDA J_SP
    CMP J_SE                     ; lo bytes
    BCS UPJ_PN                   ; lo >= end_lo: at or past end
UPJ_S1:
    JSR UPJ_KEYEQ                ; C=1: T2 row is live and its key == JKEY
    BCC UPJ_SN
    JSR EJ_BUILD                 ; build combined row in READBUF (T1 from J_PP, T2 from J_SP)
    JSR ED_MATCH                 ; test WHERE on the combined row
    BCC UPJ_SN
    JSR UPJ_APPLY                ; rewrite this T1 row; marks it status 2 in PRIBUF
    JMP UPJ_PN                   ; at most once per T1 row (first match wins)
UPJ_SN:
    LDA J_SP                     ; advance J_SP to the next T2 row
    CLC
    ADC J_S2                     ; J_S2 = T2 row stride
    STA J_SP
    BCC UPJ_S
    INC J_SP+1
    JMP UPJ_S
UPJ_PN:
    INC UPJ_I                    ; next T1 row
    LDA J_PP                     ; advance J_PP by J_S1 bytes
    CLC
    ADC J_S1
    STA J_PP
    BCC UPJ_PJ
    INC J_PP+1
UPJ_PJ:
    JMP UPJ_P

UPJ_NEXTB:
    LDA UPJ_EOF
    BNE UPJ_DONE                 ; T1 finished inside the last batch: all done
    LDA UPJ_RES                  ; POINT back to where the batch ended in T1
    STA ED_POS
    LDA UPJ_RES+1
    STA ED_POS+1
    LDA UPJ_RES+2
    STA ED_POS+2
    JSR ED_POINT                 ; reposition IOCB #1 to the next T1 batch start
    BPL UPJ_NB2
    JMP UP_ERR
UPJ_NB2:
    JMP UPJ_BATCH
UPJ_DONE:
    LDA #<UP_MSG
    LDY #>UP_MSG
    JMP ED_FINISH                ; close, print "n rows updated"

; UPJ_KEY1  Read the T1 row (J_PP) ON-join key into JKEY.  C=1 if it is NULL.
; J_KB1 = T1 null-bitmap column bit (bit and byte packed: lo 3 bits = bit,
;         upper bits / 8 + 1 = bitmap byte offset).  J_K1OFF = key data offset.
; J_KSIZ = key size in bytes (0 = CHAR; then length byte leads the data).
UPJ_KEY1:
    LDA J_KB1                    ; null-bitmap info for T1 key column
    LSR
    LSR
    LSR                          ; c / 8 = null bitmap byte index (0-based)
    TAY
    INY                          ; +1: row status at byte 0, null map starts at 1
    LDA (J_PP),Y                 ; load the null-bitmap byte containing this column's bit
    STA J_T0
    LDA J_KB1
    AND #7                       ; bit position within that byte
    TAX
    LDA BITMASK,X                ; BITMASK[n] = $01 << n
    AND J_T0
    BEQ UPK_NN                   ; bit clear = not NULL; proceed
    SEC                          ; bit set = key is NULL: C=1
    RTS
UPK_NN:
    LDY J_K1OFF                  ; Y = key data offset within the row
    LDA J_KSIZ                   ; J_KSIZ = 0 for CHAR, 2 for INT, 6 for REAL
    BNE UPK_LEN                  ; non-CHAR: J_KSIZ is the byte count directly
    LDA (J_PP),Y                 ; CHAR: first byte is the length; total = length+1 (len byte)
    CLC
    ADC #1
UPK_LEN:
    STA J_KLEN                   ; J_KLEN = bytes to copy into JKEY
    LDX #0
UPK_CP:
    LDA (J_PP),Y                 ; copy from the T1 row at J_PP
    STA JKEY,X                   ; into JKEY (key scratch buffer)
    INY
    INX
    CPX J_KLEN
    BNE UPK_CP
    CLC                          ; C=0 = key is not NULL
    RTS

; UPJ_KEYEQ  C=1 if the T2 row at J_SP is: live (status=1), key not NULL,
;            and key data == JKEY (the T1 key set by UPJ_KEY1).
; Uses J_KB2 (T2 null-bitmap bit), J_K2OFF (T2 key data offset), J_KLEN.
UPJ_KEYEQ:
    LDY #0
    LDA (J_SP),Y                 ; T2 row status byte
    CMP #1
    BNE UPQ_NO                   ; not live (deleted): skip
    LDA J_KB2                    ; null-bitmap info for T2 key column
    LSR
    LSR
    LSR                          ; / 8 = bitmap byte index
    TAY
    INY                          ; +1 for the status byte
    LDA (J_SP),Y                 ; load the T2 null-bitmap byte
    STA J_T0
    LDA J_KB2
    AND #7                       ; bit position
    TAX
    LDA BITMASK,X
    AND J_T0
    BNE UPQ_NO                   ; bit set = T2 key is NULL: no match
    LDY J_K2OFF                  ; Y = T2 key data offset in the row
    LDX #0
UPQ_LP:
    LDA (J_SP),Y                 ; compare T2 key byte vs JKEY byte
    CMP JKEY,X
    BNE UPQ_NO                   ; mismatch: not equal
    INY
    INX
    CPX J_KLEN                   ; all J_KLEN bytes matched?
    BNE UPQ_LP
    SEC                          ; equal: C=1
    RTS
UPQ_NO:
    CLC                          ; not a match: C=0
    RTS

; UPJ_APPLY  Apply the SET assignments to the current T1 row and write it back.
; J_PP points to the T1 row in PRIBUF; READBUF holds the combined (T1+T2) row
; built by EJ_BUILD so expressions can reference T2 columns.
; Loads UPJ_PL/PM/PH[UPJ_I] to get the NOTE position, then POINTs and PUTs.
; Marks the row done in PRIBUF (status 2) so it is skipped in later T2 batches.
UPJ_APPLY:
    LDY J_S1                     ; copy T1 row (J_S1 bytes) from PRIBUF into ROWBUF
UPA_CP:
    DEY
    LDA (J_PP),Y
    STA ROWBUF,Y
    CPY #0
    BNE UPA_CP
    LDA #0
    STA UP_I                     ; UP_I: index of current SET assignment
UPA_SET:
    LDX UP_I
    CPX PL_NCOL
    BCS UPA_PUT                  ; all assignments evaluated
    LDA PL_VALS,X
    JSR EW_EVAL                  ; evaluate on combined row in READBUF; result -> EWSTK slot 0
    JSR UP_STORE                 ; write the result into ROWBUF at the target column
    INC UP_I
    JMP UPA_SET
UPA_PUT:
    LDX UPJ_I                    ; retrieve the saved NOTE position for this T1 row
    LDA UPJ_PL,X
    STA ED_POS
    LDA UPJ_PM,X
    STA ED_POS+1
    LDA UPJ_PH,X
    STA ED_POS+2
    JSR ED_POINT                 ; POINT back to the row's status byte in T1.DAT
    BMI UPA_ERR
    LDA #<ROWBUF
    LDY #>ROWBUF
    LDX J_S1
    JSR EF_PUTN                  ; write the modified row back to T1.DAT
    BMI UPA_ERR
    JSR ED_INC                   ; count this updated row
    LDY #0
    LDA #2
    STA (J_PP),Y                 ; mark the PRIBUF copy as done (status 2 = updated)
    RTS
UPA_ERR:
    JMP UP_ERR

; --- data ---
UPJ_N:   dta 0          ; T1 rows in the batch
UPJ_I:   dta 0
UPJ_EOF: dta 0          ; 1 = T1 ended inside this batch
UPJ_RES: dta 0,0,0      ; T1 position after the batch
ENGMSG10: dta c'TYPE MISMATCH',0
UP_MSG:  dta c' rows updated',0
UP_COL:  dta 0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0   ; target column per assignment
UP_I:    dta 0
UP_C:    dta 0
UP_RT:   dta 0
UP_SZ:   dta 0
UP_OFF:  dta 0
UP_NB:   dta 0
UP_MSK:  dta 0
UP_L:    dta 0
UP_MAX:  dta 0
UP_D:    dta 0
UP_J:    dta 0
