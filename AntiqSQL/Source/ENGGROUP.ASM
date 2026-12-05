; =============================================================================
; ENGGROUP.ASM - aggregates COUNT / SUM / AVG / MIN / MAX and GROUP BY.
; $6100 segment.
;
;   COUNT(*) counts rows; COUNT(x) counts non-NULL x.
;   SUM, AVG are REAL (INT arguments are promoted); MIN, MAX keep the
;   argument's type (INT, REAL or CHAR).  NULLs are skipped; with no values
;   SUM/AVG/MIN/MAX are NULL and COUNT is 0.
;   A plain select item must be a GROUP BY key (error NOT A GROUP KEY).
;
; Each aggregate is a virtual column (ENGEXPR.ASM) whose flag byte [13] is
; $C0; [14] = accumulator slot k, [15] = aggregate keyword id.
;
; No GROUP BY (AG_FOLD=1): the scan calls AG_ACCUM for every row that passes
;   WHERE instead of projecting it; at EOF AG_FINISH projects the one result
;   row (ES_PROJECT -> EX_PROJ -> AG_PROJ writes each accumulator).
; GROUP BY (GB_N>0):
;   phase 1  rows are projected normally, but an aggregate column holds its
;            ARGUMENT (AG_MODE=1); ORDER BY's sort runs with the GROUP BY keys
;            (OB_SETUP swapped them in), so the result file is key-sorted.
;            GROUP BY keys that are not selected ride along as hidden columns
;            after the visible ones (GB_HIDDEN; GB_VIS = visible count).
;   phase 2  GB_PASS reads that file on IOCB #1, folds each run of equal keys
;            into the accumulators and writes one row per group through
;            PROJBUF / ES_FLUSH_PROJ to SQLTMP3/4 (OB_BASE=2), sorted by the real
;            ORDER BY keys if there are any (swapped in around each flush).
; =============================================================================

; Accumulator table layout (up to 16 aggregate slots, indexed by k):
;   AG_VAL[k]  = 6 bytes: running total (SUM as REAL), or current MIN/MAX value
;                (INT uses lo 2 bytes only; CHAR MIN/MAX stored in AG_CPOOL)
;   AG_CL[k]   = count lo  (number of non-NULL rows folded; COUNT result)
;   AG_CH[k]   = count hi
;   AG_NN[k]   = 1 once at least one non-NULL row has been accumulated
;   AG_POFF[k] = offset within AG_CPOOL where CHAR MIN/MAX is stored
;   AG_REC[k]  = index of this aggregate's virtual column in EI_SCH
;   AG_CPOOL   = pool for CHAR MIN/MAX strings: [len][chars...] concatenated

AG_VAL   = $5440        ; slot k: 6 value bytes at k*6 (INT uses 2)   $5440-$549F
AG_CL    = $54A0        ; slot k: count low                           $54A0-$54AF
AG_CH    = $54B0        ; slot k: count high                          $54B0-$54BF
AG_NN    = $54C0        ; slot k: 1 = a value has been seen           $54C0-$54CF
AG_POFF  = $54D0        ; slot k: CHAR MIN/MAX offset in AG_CPOOL     $54D0-$54DF
AG_REC   = $54E0        ; slot k: virtual column index                $54E0-$54EF
AG_CPOOL = $5940        ; CHAR MIN/MAX values [len][chars]            $5940-$59FF
AG_CPSZ  = 192          ; pool size in bytes (AG_CPOOL to end of EWSTK at $5940-$59FF)
GRPFIRST = $B000        ; GROUP BY phase 2: first row of the current group
                        ; (reuses JKEY's space; the join is finished by then)

K_MIN    = K_COUNT+3    ; keyword ids: COUNT=29, SUM=30, AVG=31, MIN=32, MAX=33
K_AVG    = K_COUNT+2
GB_MAX   = 4            ; maximum GROUP BY keys

; -----------------------------------------------------------------------------
; GB_PARSE  Parse the GROUP BY key list after GROUP BY has been accepted.
; Called from PARSE.ASM (PSELECT) when GROUP keyword is seen.
; Accepts: BY key {, key}  where key = name [. name] or a 1-based position.
; Stores each key's token index in GB_TOK[0..GB_N-1]; increments GB_N.
; Errors on too many keys (> GB_MAX) -> PERRM.
; -----------------------------------------------------------------------------
GB_PARSE:
    LDA #K_BY
    JSR EXPKW                    ; require the BY keyword after GROUP
GBP_ITEM:
    LDX GB_N
    CPX #GB_MAX                  ; at most GB_MAX=4 GROUP BY keys
    BCC GBP_ROOM
    LDA #M_MANY
    JMP PERRM
GBP_ROOM:
    LDX PT                       ; current token
    LDA TOKBUF,X
    CMP #T_NUM
    BNE GBP_COL
    JSR EXPNUM                   ; numeric literal: a 1-based select-list position
    JMP GBP_GOT
GBP_COL:
    JSR EXPCOL                   ; identifier (possibly qualified): a column name or alias
GBP_GOT:
    LDX GB_N
    STA GB_TOK,X                 ; store the token index for this key
    BNE GBP_NF                   ; BNE: X != 0 means not the first key
    STA PL_GROUP                 ; PL_GROUP: first key token (for plan display)
GBP_NF:
    INC GB_N
    LDA #','
    JSR ACCSYM                   ; optional comma: C=1 if present, C=0 if not
    BCS GBP_ITEM                 ; comma: another key follows
    RTS

; -----------------------------------------------------------------------------
; GB_HIDDEN  Append GROUP BY keys that are not in the select list as hidden
; projected columns.  Called from ES_CALC_PSTRIDE before the null bitmap is
; sized.  Hidden columns are projected alongside the visible ones so the
; phase-1 sort can compare keys; they are never displayed.
; Sets GB_VIS = ES_RCOL (visible column count) before adding hidden columns.
; -----------------------------------------------------------------------------
GB_HIDDEN:
    LDA ES_RCOL
    STA GB_VIS                   ; remember visible column count before hidden ones
    LDA #0
    STA GB_K                     ; GB_K: index into GB_TOK (current key)
GBH_LP:
    LDX GB_K
    CPX GB_N                     ; all keys checked?
    BCC GBH_ONE
    RTS
GBH_ONE:
    LDA GB_TOK,X                 ; token index for this GROUP BY key
    TAX
    LDA TOKBUF,X                 ; token type
    CMP #T_NUM
    BEQ GBH_NEXT                 ; positional key: refers to a visible item; nothing to add
    JSR EI_FINDTOK               ; look up name -> schema column index (A) or $FF
    CMP #$FF
    BEQ GBH_NEXT                 ; not found as a real column (may be an alias; skip)
    STA AG_T                     ; AG_T = column index
    LDX #0
GBH_FIND:
    CPX ES_RCOL                  ; scan COLBUF[0..ES_RCOL-1] to see if it is already projected
    BCS GBH_ADD
    LDA COLBUF,X
    CMP AG_T
    BEQ GBH_NEXT                 ; already in the select list: nothing to add
    INX
    JMP GBH_FIND
GBH_ADD:
    LDA AG_T
    STA COLBUF,X                 ; append as a hidden column (X = current ES_RCOL)
    LDY #11
    LDA (EVEC),Y                 ; EVEC -> schema record (left by EI_FINDTOK); [11] = size
    CLC
    ADC ES_PSTRIDE               ; extend the projected row stride by this column's size
    STA ES_PSTRIDE
    INC ES_RCOL                  ; one more projected column (hidden)
GBH_NEXT:
    INC GB_K
    JMP GBH_LP

; GB_SWAP  Toggle the active sort key set between GROUP BY keys and ORDER BY keys.
; Swaps the 21-byte block OB_N..OB_KT+3 with GK_SAVE.
; Called before each GB_EMIT flush (to sort by ORDER BY keys) and after (to
; restore GROUP BY keys for the next group boundary check).
GB_SWAP:
    LDX #20                      ; 21 bytes: OB_N (1) + OB_TOK (4) + OB_DIR (4) + OB_KB (4) + OB_KT (4*2)
GBS_LP:
    LDA OB_N,X
    LDY GK_SAVE,X
    STA GK_SAVE,X
    TYA
    STA OB_N,X
    DEX
    BPL GBS_LP                   ; BPL: loop until X wraps past 0
    RTS

; GB_LOADKEYS  Copy GB_N / GB_TOK -> OB_N / OB_TOK; set all OB_DIR to 0 (ASC).
; Called once at the start of OB_SETUP to install the GROUP BY sort keys so
; that OB_SETUP resolves them against the schema.
GB_LOADKEYS:
    LDA GB_N
    STA OB_N                     ; tell ORDER BY how many sort keys there are
    LDX #GB_MAX-1
GBL_LP:
    LDA GB_TOK,X
    STA OB_TOK,X                 ; copy key tokens
    LDA #0
    STA OB_DIR,X                 ; all ascending (dir 0)
    DEX
    BPL GBL_LP
    RTS

; -----------------------------------------------------------------------------
; AG_REG  Register a new aggregate accumulator slot.  Called from EX_SETUP
; (ENGEXPR.ASM) right after the virtual column record is written to EI_SCH.
; Only processes records with flag [13] bit 6 set ($C0 = aggregate flag).
; Writes the slot index into the record at [14] and the keyword id at [15].
; For CHAR MIN/MAX, allocates space in AG_CPOOL.
; EX_FLAG = virtual column flag byte; EX_KIND = keyword id; EX_VIDX = virtual
; column index; EX_T/EX_S = result stack type / size.
; -----------------------------------------------------------------------------
AG_REG:
    LDA EX_FLAG
    AND #$40                     ; bit 6: aggregate flag ($C0 & $40 = $40 = set)
    BEQ AGR_RTS                  ; not an aggregate: nothing to register
    LDX AG_N                     ; AG_N = next free slot index
    TXA
    LDY #14
    STA (EVEC),Y                 ; write slot index k into virtual record byte [14]
    LDA EX_KIND
    INY
    STA (EVEC),Y                 ; write aggregate keyword id into byte [15]
    LDA EX_VIDX
    STA AG_REC,X                 ; AG_REC[k] = virtual column index (for EI_SETSCHP)
    LDA #0
    STA AG_CL,X                  ; clear the count (lo)
    STA AG_CH,X                  ; clear the count (hi)
    STA AG_NN,X                  ; AG_NN[k]=0: no value seen yet
    LDA EX_T
    CMP #EWT_CHAR
    BNE AGR_DONE                 ; INT or REAL: no pool allocation needed
    LDA AG_PTOP                  ; CHAR MIN/MAX: allocate EX_S bytes in AG_CPOOL
    STA AG_POFF,X                ; AG_POFF[k] = offset within AG_CPOOL
    CLC
    ADC EX_S                     ; EX_S = column size (CHAR(n): n+1 bytes)
    BCS AGR_FULL                 ; overflow (> 255)
    CMP #AG_CPSZ+1
    BCS AGR_FULL                 ; past the end of AG_CPOOL
    STA AG_PTOP                  ; advance the pool top
AGR_DONE:
    INC AG_N                     ; one more registered aggregate
AGR_RTS:
    RTS
AGR_FULL:
    LDA #EM_STRIDE
    JMP EERR                     ; too many CHAR MIN/MAX aggregates for the pool

; -----------------------------------------------------------------------------
; AG_CHECK  Validate the select list against the GROUP BY keys and set modes.
; Called at the end of OB_SETUP after GROUP BY keys are resolved into OB_KB.
; Rules: every visible plain (non-aggregate) column must appear in OB_KB.
;        SELECT * with GROUP BY is rejected (PL_NCOL=0 means SELECT *).
; Sets AG_FOLD=1 (whole-result aggregate, no GROUP BY) or AG_MODE=1 (phase 1
; projects arguments) as appropriate.
; -----------------------------------------------------------------------------
AG_CHECK:
    LDA #0
    STA AG_FOLD                  ; reset both mode flags
    STA AG_MODE
    LDA AG_N
    ORA GB_N
    BNE AGC_GO                   ; at least one aggregate or GROUP BY key: validate
    RTS                          ; no aggregates, no GROUP BY: nothing to do
AGC_GO:
    LDA PL_NCOL
    BEQ AGC_BAD                  ; SELECT * with GROUP BY is not allowed
    LDX #0
AGC_LP:
    CPX GB_VIS                   ; GB_VIS = number of visible (non-hidden) columns
    BCS AGC_DONE                 ; all visible columns checked
    STX AG_T                     ; AG_T = current column index in COLBUF
    LDA COLBUF,X
    JSR EI_SETSCHP               ; EVEC -> this column's schema record
    LDY #13
    LDA (EVEC),Y
    AND #$40                     ; bit 6 of flags: set for aggregate virtual columns
    BNE AGC_OK                   ; this is an aggregate: always OK
    LDA GB_N
    BEQ AGC_BAD                  ; plain column but no GROUP BY at all: not allowed
    LDY #0
AGC_KEY:
    CPY GB_N
    BCS AGC_BAD                  ; exhausted GROUP BY keys without finding a match: error
    LDA OB_KB,Y                  ; OB_KB[y] = resolved schema column index for GROUP BY key y
    CMP AG_T                     ; does it match this column?
    BEQ AGC_OK
    INY
    JMP AGC_KEY
AGC_OK:
    LDX AG_T
    INX
    JMP AGC_LP
AGC_DONE:
    LDA GB_N
    BNE AGC_GRP
    LDA #1
    STA AG_FOLD                  ; AG_FOLD=1: aggregate entire result, no GROUP BY
    RTS
AGC_GRP:
    LDA #1
    STA AG_MODE                  ; AG_MODE=1: GROUP BY phase 1 (project arguments)
    RTS
AGC_BAD:
    LDA #EM_GROUP
    JMP EERR                     ; "NOT A GROUP KEY" error

; -----------------------------------------------------------------------------
; AG_ACCUM  Fold the current row (READBUF) into every aggregate accumulator.
; Called once per row from ES_SCAN instead of ES_PROJECT when AG_FOLD=1
; (aggregates without GROUP BY).  After all rows, AG_FINISH projects the one
; result row.
; -----------------------------------------------------------------------------
AG_ACCUM:
    LDA #0
    STA AG_K                     ; AG_K: current aggregate slot index
AGA_LP:
    LDX AG_K
    CPX AG_N                     ; all aggregates processed?
    BCC AGA_ONE
    RTS
AGA_ONE:
    JSR AG_INFO                  ; sets AG_ET/SZ/HDR/KIND; X = AG_HDR (PL_CODE offset)
    LDA PL_CODE+2,X              ; the opcode after the aggregate header
    CMP #W_END
    BEQ AGA_CNT                  ; W_END immediately after header = COUNT(*): no argument
    TXA                          ; X = AG_HDR (header opcode offset)
    CLC
    ADC #2                       ; skip 2-byte header to reach the argument expression
    JSR EW_EVAL                  ; evaluate the argument; result -> EWSTK slot 0
    LDA EWSTK                    ; slot 0 type; 0 = NULL
    BEQ AGA_NEXT                 ; NULL argument: skip (NULLs are ignored by all aggregates)
    JSR AG_FOLD1                 ; fold the non-NULL value into accumulator AG_K
    JMP AGA_NEXT
AGA_CNT:
    JSR AGA_INC                  ; COUNT(*): just increment the count
AGA_NEXT:
    INC AG_K
    JMP AGA_LP

; AG_INFO  Point EVEC at slot AG_K's virtual column record and load working vars.
; Outputs: AG_ET = EW stack type of the result (EWT_INT/REAL/CHAR);
;          AG_SZ = stored size in bytes; AG_KIND = keyword id (K_COUNT..K_MIN+1);
;          AG_HDR = PL_CODE offset of the aggregate header word (the bytecode
;                   that marks this aggregate inside the expression bytecode);
;          X = AG_HDR (ready for PL_CODE+2,X to fetch the first argument opcode).
AG_INFO:
    LDX AG_K
    LDA AG_REC,X                 ; AG_REC[k] = virtual column index in EI_SCH
    JSR EI_SETSCHP               ; EVEC -> that column's schema record
    LDY #10
    LDA (EVEC),Y                 ; record byte [10] = column type (1=INT,2=REAL,3=CHAR)
    TAX
    LDA EX_ETYP,X               ; EX_ETYP[type] = EW stack type constant
    STA AG_ET                    ; AG_ET: stack type for accumulators and comparisons
    LDY #11
    LDA (EVEC),Y                 ; record byte [11] = stored size in bytes
    STA AG_SZ
    LDY #15
    LDA (EVEC),Y                 ; record byte [15] = aggregate keyword id
    STA AG_KIND
    LDY #12
    LDA (EVEC),Y                 ; record byte [12] = PL_CODE offset of the header opcode
    STA AG_HDR
    TAX                          ; X = AG_HDR for the caller's PL_CODE+2,X expression
    RTS

; -----------------------------------------------------------------------------
; AG_FOLD1  Fold the non-NULL value in EWSTK slot 0 into accumulator AG_K.
; Preconditions: AG_KIND / AG_ET / AG_SZ already set (by AG_INFO or similar);
;                EWSTK type byte (slot 0) != 0 (caller ensures non-NULL).
; Dispatches to COUNT, SUM/AVG (REAL running total), or MIN/MAX.
; -----------------------------------------------------------------------------
AG_FOLD1:
    LDA AG_KIND
    CMP #K_COUNT
    BNE AGF_1
    JMP AGA_INC                  ; COUNT(x) with a non-NULL value: just increment
AGF_1:
    CMP #K_MIN                   ; K_MIN = K_COUNT+3; SUM and AVG are below K_MIN
    BCC AGA_SUM                  ; AG_KIND < K_MIN: SUM or AVG
    JMP AGA_MM                   ; AG_KIND >= K_MIN: MIN or MAX

    ; --- SUM / AVG: running REAL total; promote INT argument to REAL ---
AGA_SUM:
    LDA EWSTK                    ; stack type of the argument
    CMP #EWT_INT
    BNE AGA_S1
    LDX #0
    JSR EW_I2R                   ; promote slot 0 from INT to REAL in place
    JMP AGA_S2
AGA_S1:
    CMP #EWT_REAL
    BEQ AGA_S2
    RTS                          ; CHAR argument: not summable; silently ignored
AGA_S2:
    JSR AGA_INC                  ; increment the value count (used for AVG)
    LDA AG_K
    JSR AG_VOFF                  ; A = k*6 = offset of slot k in AG_VAL
    TAX                          ; X = AG_VAL index
    LDY AG_K
    LDA AG_NN,Y
    BNE AGA_ADD                  ; AG_NN=1: an accumulator value exists; add to it
    LDY #0                       ; first non-NULL value: just store it
AGA_S3:
    LDA EWSTK+1,Y                ; copy 6 bytes from EWSTK slot 0 (+1..+6)
    STA AG_VAL,X
    INX
    INY
    CPY #6
    BNE AGA_S3
    JMP AGA_MARK                 ; set AG_NN=1
AGA_ADD:
    ; AG_VAL[k] is in FR0, EWSTK slot 0 is in FR1; FR0 = FR0 + FR1
    LDY #0
AGA_S4:
    LDA AG_VAL,X                 ; load existing total into FR0
    STA FR0,Y
    LDA EWSTK+1,Y                ; load new value into FR1
    STA FR1,Y
    INX
    INY
    CPY #6
    BNE AGA_S4
    LDA #<FADD
    LDY #>FADD
    JSR EW_FPCALL                ; FR0 = FR0 + FR1 (via ROM FADD); C=1 = overflow
    BCC AGA_S5
    RTS                          ; overflow: silently keep the old total
AGA_S5:
    LDA AG_K
    JSR AG_VOFF                  ; recompute X (EW_FPCALL may have clobbered it)
    TAX
    LDY #0
AGA_S6:
    LDA FR0,Y                    ; save new total from FR0 back into AG_VAL[k]
    STA AG_VAL,X
    INX
    INY
    CPY #6
    BNE AGA_S6
    RTS

    ; --- MIN / MAX ---
AGA_MM:
    LDA EWSTK                    ; stack type of the argument
    CMP AG_ET                    ; must match the expected type
    BEQ AGA_M1
    RTS                          ; type mismatch: silently ignore
AGA_M1:
    LDX AG_K
    LDA AG_NN,X
    BNE AGA_M2
    JMP AGA_STORE                ; first non-NULL value: becomes the initial min/max
AGA_M2:
    JSR AG_LOADACC               ; load existing accumulator into EWSTK slot 1 (offset 8)
    LDA AG_ET
    CMP #EWT_INT
    BNE AGA_XC
    ; INT comparison (signed): flip sign bit so unsigned CMP gives the right order
    ; EOR $80 on the high byte converts two's-complement to excess-128 (unsigned order)
    LDA EWSTK+2                  ; new value high byte (slot 0 at +1/+2)
    EOR #$80
    STA AG_T
    LDA EWSTK+10                 ; accumulator high byte (slot 1 at +9/+10)
    EOR #$80
    STA AG_T2
    LDA AG_T
    CMP AG_T2                    ; compare high bytes (unsigned)
    BNE AGA_IDF                  ; high bytes differ: carry tells us the order
    LDA EWSTK+1                  ; high bytes equal: compare low bytes
    CMP EWSTK+9
    BNE AGA_IDF
    LDA #0                       ; equal: neither min nor max wins
    JMP AGA_HAVE
AGA_IDF:
    LDA #1                       ; C=1 from CMP: value > accumulator
    BCS AGA_HAVE
    LDA #$FF                     ; C=0: value < accumulator
    JMP AGA_HAVE
AGA_XC:
    LDY #0                       ; EW_XCMP: A-slot = 0 (new value), B-slot = 8 (accumulator)
    LDX #8
    JSR EW_XCMP                  ; REAL or CHAR compare: returns $FF=less, 0=equal, 1=greater
AGA_HAVE:
    STA AG_T                     ; AG_T = comparison result
    LDA AG_KIND
    CMP #K_MIN
    BNE AGA_MAX
    LDA AG_T
    BMI AGA_STORE                ; MIN: store when new value < accumulator ($FF = negative)
    RTS
AGA_MAX:
    LDA AG_T
    CMP #1
    BEQ AGA_STORE                ; MAX: store when new value > accumulator (1 = greater)
    RTS
AGA_STORE:
    ; Store EWSTK slot 0 (the new best value) into the accumulator
    LDA AG_ET
    CMP #EWT_CHAR
    BEQ AGA_SCHR
    LDA AG_K                     ; INT or REAL: copy 6 bytes from slot 0 into AG_VAL[k]
    JSR AG_VOFF
    TAX
    LDY #0
AGA_ST1:
    LDA EWSTK+1,Y
    STA AG_VAL,X
    INX
    INY
    CPY #6
    BNE AGA_ST1
    JMP AGA_MARK
AGA_SCHR:
    ; CHAR: copy [len][chars] into AG_CPOOL at the slot's offset
    LDA EWSTK+1                  ; string pointer lo (from EW_EVAL CHAR result)
    STA $CB                      ; $CB/$CC = string pointer (SRC ZP, temporary use)
    LDA EWSTK+2
    STA $CC
    LDX AG_SZ
    DEX                          ; AG_SZ-1 = max storable chars (size excludes length byte)
    TXA
    CMP EWSTK+3                  ; AG_SZ-1 vs string length (EWSTK+3)
    BCC AGA_SC1                  ; AG_SZ-1 < length: truncate
    LDA EWSTK+3                  ; AG_SZ-1 >= length: use the actual length
AGA_SC1:
    STA AG_T                     ; AG_T = chars to copy (truncated length)
    LDX AG_K
    LDA AG_POFF,X                ; pool offset for this slot
    TAX
    LDA AG_T
    STA AG_CPOOL,X               ; write the length byte
    LDY #0
AGA_SC2:
    CPY AG_T                     ; all chars copied?
    BCS AGA_MARK
    LDA ($CB),Y                  ; read a char from the string
    STA AG_CPOOL+1,X             ; write into pool (past the length byte)
    INX
    INY
    JMP AGA_SC2
AGA_MARK:
    LDX AG_K
    LDA #1
    STA AG_NN,X                  ; AG_NN[k]=1: accumulator now holds a value
    RTS

; AGA_INC  Increment 16-bit count for slot AG_K (AG_CL[k] / AG_CH[k]).
; Used for COUNT (always), and for SUM/AVG (to track the number of values).
AGA_INC:
    LDX AG_K
    INC AG_CL,X                  ; low byte
    BNE AGI_RTS                  ; BNE: no carry needed
    INC AG_CH,X                  ; carry into high byte
AGI_RTS:
    RTS

; AG_VOFF  Compute byte offset of slot k within AG_VAL: A = k * 6.
; Input: A = k.  Clobbers AG_T.
AG_VOFF:
    STA AG_T                     ; save k
    ASL                          ; k * 2
    CLC
    ADC AG_T                     ; k * 2 + k = k * 3
    ASL                          ; k * 6
    RTS

; AG_LOADACC  Copy slot AG_K's accumulator into EWSTK slot 1 (byte offset 8).
; Used by AGA_MM to compare the new value against the current min/max.
; Slot 1 layout: [+8]=type, [+9/+10]=lo/hi pointer or value, [+11..+13]=more.
AG_LOADACC:
    LDA AG_ET
    STA EWSTK+8                  ; slot 1 type
    CMP #EWT_CHAR
    BEQ AGL_CHR                  ; CHAR: set up a pointer into AG_CPOOL
    LDA AG_K
    JSR AG_VOFF
    TAX                          ; X = byte offset of slot k in AG_VAL
    LDY #0
AGL_LP:
    LDA AG_VAL,X                 ; copy 6 value bytes from AG_VAL[k] into EWSTK slot 1
    STA EWSTK+9,Y                ; slot 1 value bytes start at +9
    INX
    INY
    CPY #6
    BNE AGL_LP
    RTS
AGL_CHR:
    ; CHAR: slot 1 holds a pointer (lo/hi) to the chars in AG_CPOOL, plus the length
    LDX AG_K
    LDA AG_POFF,X                ; pool offset for this slot
    TAX
    LDA AG_CPOOL,X               ; length byte at the pool offset
    STA EWSTK+11                 ; slot 1 +3 = length
    TXA
    CLC
    ADC #<(AG_CPOOL+1)           ; pointer to chars (after the length byte)
    STA EWSTK+9                  ; slot 1 +1 = pointer lo
    LDA #>(AG_CPOOL+1)
    ADC #0                       ; add carry from low-byte addition
    STA EWSTK+10                 ; slot 1 +2 = pointer hi
    RTS

; AG_RESET  Clear all accumulators (called at the start of each new group).
; Zeroes AG_CL, AG_CH, AG_NN for all AG_N slots.
; AG_VAL is not zeroed: AGA_MARK/AGA_STORE always set it before AGA_MARK sets
; AG_NN, so the first real write overwrites whatever is there.
AG_RESET:
    LDX AG_N
    BEQ AGRS_RTS                 ; no aggregates: nothing to do
    DEX                          ; DEX before the loop so BPL stops at X=0
AGRS_LP:
    LDA #0
    STA AG_CL,X                  ; clear count lo
    STA AG_CH,X                  ; clear count hi
    STA AG_NN,X                  ; AG_NN=0: "no value seen" flag
    DEX
    BPL AGRS_LP                  ; BPL: loop while X >= 0 (stops after slot 0)
AGRS_RTS:
    RTS

; -----------------------------------------------------------------------------
; AG_FINISH  Called at scan EOF (from ES_SCAN_EOF) before the final PROJBUF
; flush.  Decides which path to take based on the aggregate mode:
;   AG_FOLD=1  (no GROUP BY): project the single accumulated result row.
;   GB_N>0     (GROUP BY): hand off to GB_PASS for phase 2.
;   otherwise  (no aggregates at all): just return; ES_SCAN_EOF handles it.
; -----------------------------------------------------------------------------
AG_FINISH:
    LDA AG_FOLD
    BEQ AGF_GB
    JMP ES_PROJECT                ; AG_FOLD=1: project the one accumulated row and flush
AGF_GB:
    LDA GB_N
    BNE GB_PASS                  ; GROUP BY: run phase 2
    RTS                          ; no aggregates: nothing extra needed

; -----------------------------------------------------------------------------
; GB_PASS  GROUP BY phase 2: fold the phase-1 sorted result into one row per
; group and write those rows to SQLTMP3/4.  Returns to ES_SCAN_EOF which
; flushes what is left in PROJBUF and displays the SQLTMP3/4 result.
;
; At entry: phase-1 result is fully flushed and sitting in OB_CUR's file
; (SQLTEMP.TMP or SQLTMP2.TMP).  The ORDER BY sort keys are still in place;
; GB_SWAP will park them and load the GROUP BY keys before OB_CMP is called.
; -----------------------------------------------------------------------------
GB_PASS:
    ; --- finish phase 1: flush any remaining rows in PROJBUF ---
    LDA ES_PBUSED_L
    ORA ES_PBUSED_H
    BEQ GBP_F1                   ; nothing buffered: phase 1 file is complete
    JSR ES_FLUSH_PROJ            ; flush the last partial buffer
    BCC GBP_F1
    JMP ES_ERR_LCLOSE
GBP_F1:
    JSR LS_CLOS                  ; close the phase-1 output file (IOCB #3)
    LDA OB_CUR
    JSR OB_FNAME                 ; set FNAME to the phase-1 result file (base 0)
    LDA #4                       ; CIO open mode 4 = read
    JSR EF_OPEN                  ; open the phase-1 result for reading on IOCB #1
    BPL GBP_F2
    JMP ES_ERR_LCLOSE
GBP_F2:
    ; --- set up phase-2 output on SQLTMP3 / SQLTMP4 ---
    LDA #2
    STA OB_BASE                  ; OB_BASE=2: OB_FNAME generates SQLTMP3/SQLTMP4
    LDA #0
    STA OB_CUR                   ; start with SQLTMP3
    STA OB_NFL                   ; reset flush counter
    JSR OB_FNAME                 ; FNAME = SQLTMP3.TMP (A = 0)
    LDA #8                       ; CIO open mode 8 = write
    JSR LS_OPEN                  ; open SQLTMP3 on IOCB #3
    BPL GBP_F3
    JMP ES_ERR_LCLOSE
GBP_F3:
    LDA DS_ON
    STA DS_ACT                   ; DISTINCT applies to the grouped rows (ENGDIST.ASM)
    LDA #0
    STA AG_MODE                 ; AG_MODE=0: AG_PROJ writes final accumulator values
    STA GB_HAVE                  ; no group is open yet
    ; --- build AG_PJ[] / AG_PO[]: map each aggregate slot to its projected column ---
    STA OB_J                     ; OB_J: projected column index (0..ES_RCOL-1)
GBP_MAP:
    LDA OB_J
    CMP ES_RCOL                  ; all columns mapped?
    BCS GBP_RD
    JSR OB_COLREC                ; EVEC -> schema record for column OB_J
    LDY #13
    LDA (EVEC),Y
    AND #$40                     ; bit 6: aggregate flag
    BEQ GBP_MN                   ; not an aggregate: skip
    LDY #14
    LDA (EVEC),Y
    TAX                          ; X = accumulator slot k
    LDA OB_J
    STA AG_PJ,X                  ; AG_PJ[k] = projected column index (for null-bit access)
    STX AG_T2
    JSR OB_COLOFF                ; A = byte offset of column OB_J in a projected row
    LDX AG_T2
    STA AG_PO,X                  ; AG_PO[k] = byte offset for writing the aggregate value
GBP_MN:
    INC OB_J
    JMP GBP_MAP

GBP_RD:
    ; --- main loop: read phase-1 rows, fold runs of equal keys ---
    LDA #<READBUF
    LDY #>READBUF
    LDX ES_PSTRIDE
    JSR EF_GETN                  ; read one projected row from the phase-1 file (IOCB #1)
    LDA IC1BLL
    CMP ES_PSTRIDE               ; short read = EOF
    BCC GBP_EOF
    LDA GB_HAVE
    BEQ GBP_NEW                  ; no open group yet: start one
    LDA #<READBUF                ; check whether this row belongs to the same group
    STA OB_PA                    ; OB_PA -> new row (READBUF)
    LDA #>READBUF
    STA OB_PA+1
    LDA #<GRPFIRST
    STA OB_PB                    ; OB_PB -> first row of the current group (GRPFIRST)
    LDA #>GRPFIRST
    STA OB_PB+1
    JSR OB_CMP                   ; compare using GROUP BY keys (loaded via GB_SWAP)
    BEQ GBP_SAME                 ; equal keys: same group
    JSR GB_EMIT                  ; different keys: emit the finished group
GBP_NEW:
    LDY ES_PSTRIDE               ; start a new group: save first row, clear accumulators
GBP_CP:
    DEY
    LDA READBUF,Y
    STA GRPFIRST,Y               ; copy row to GRPFIRST (loop goes high-to-low for DEY)
    CPY #0
    BNE GBP_CP
    JSR AG_RESET                 ; zero all accumulator counts and AG_NN flags
    LDA #1
    STA GB_HAVE                  ; a group is now open
GBP_SAME:
    JSR GB_FOLDROW               ; accumulate this row's aggregate arguments
    JMP GBP_RD
GBP_EOF:
    LDA GB_HAVE                  ; was any group open when we hit EOF?
    BEQ GBP_END
    JSR GB_EMIT                  ; emit the last group
GBP_END:
    JSR EF_CLOS                  ; close the phase-1 file (IOCB #1)
    JMP GB_SWAP                  ; restore ORDER BY keys for the final display flush

; GB_FOLDROW  Fold all aggregate arguments from the current phase-1 READBUF
; row into the running accumulators.  Called once per row inside each group.
; In phase 1, aggregate columns hold the argument value (AG_MODE=1 projected it
; there); we read it from READBUF using AG_PO[k] (byte offset) and AG_PJ[k]
; (projected column index for the null bit).
GB_FOLDROW:
    LDA #0
    STA AG_K
GBF_LP:
    LDX AG_K
    CPX AG_N
    BCC GBF_ONE
    RTS
GBF_ONE:
    JSR AG_INFO                  ; sets AG_KIND/ET/SZ/HDR; X = AG_HDR
    LDA PL_CODE+2,X              ; opcode after the aggregate header
    CMP #W_END
    BNE GBF_ARG
    JSR AGA_INC                  ; COUNT(*): just increment; no argument to read
    JMP GBF_NEXT
GBF_ARG:
    ; check the null bit for this aggregate's projected column
    LDX AG_K
    LDA AG_PJ,X                  ; AG_PJ[k] = projected column index
    STA AG_T
    LSR
    LSR
    LSR                          ; / 8 = null-bitmap byte index (0-based)
    TAY
    LDA AG_T
    AND #7                       ; bit position within that byte
    TAX
    LDA BITMASK,X
    AND READBUF+2,Y              ; READBUF+2 = start of the null bitmap in the projected row
    BNE GBF_NEXT                 ; bit set = NULL argument: skip
    ; load the argument value into EWSTK slot 0
    ; (SUM/AVG were projected as REAL in phase 1; MIN/MAX keep their own type)
    LDX AG_K
    LDY AG_PO,X                  ; Y = byte offset of the argument in READBUF
    LDA AG_KIND
    CMP #K_COUNT
    BEQ GBF_INT                  ; COUNT(x): argument is INT (we only care it was non-NULL)
    CMP #K_MIN
    BCC GBF_REAL                 ; SUM or AVG: argument projected as REAL
    LDA AG_ET
    CMP #EWT_CHAR
    BEQ GBF_CHR                  ; MIN/MAX CHAR
    CMP #EWT_REAL
    BEQ GBF_REAL                 ; MIN/MAX REAL
GBF_INT:
    LDA #EWT_INT
    BNE GBF_CPY                  ; BNE: EWT_INT != 0, always taken (branch to copy 6 bytes)
GBF_REAL:
    LDA #EWT_REAL
GBF_CPY:
    STA EWSTK                    ; set EWSTK slot 0 type
    LDX #0
GBF_C1:
    LDA READBUF,Y                ; copy 6 bytes from READBUF (at Y) into EWSTK slot 0
    STA EWSTK+1,X
    INY
    INX
    CPX #6
    BNE GBF_C1
    JMP GBF_FOLD
GBF_CHR:
    LDA #EWT_CHAR
    STA EWSTK                    ; slot 0 type
    LDA READBUF,Y
    STA EWSTK+3                  ; slot 0 +3 = length byte
    INY                          ; Y now points to the first character
    TYA
    CLC
    ADC #<READBUF                ; pointer to chars = READBUF + Y
    STA EWSTK+1                  ; slot 0 +1 = pointer lo
    LDA #>READBUF
    ADC #0
    STA EWSTK+2                  ; slot 0 +2 = pointer hi
GBF_FOLD:
    JSR AG_FOLD1                 ; fold EWSTK slot 0 into accumulator AG_K
GBF_NEXT:
    INC AG_K
    JMP GBF_LP

; GB_EMIT  Build one output row for the finished group and append it to PROJBUF.
; Starts from GRPFIRST (the group's first projected row), then overwrites each
; aggregate column with its final accumulated value and adjusts the null bits.
; If PROJBUF is full, flushes it first (with ORDER BY keys active, not GROUP BY).
GB_EMIT:
    ; check whether one more row (ES_PSTRIDE bytes) fits in PROJBUF
    LDA ES_PBUSED_L
    CLC
    ADC ES_PSTRIDE
    LDA ES_PBUSED_H                ; 16-bit add: check if ES_PBUSED + stride >= 1024 ($400)
    ADC #0
    CMP #4                         ; hi byte of 1024 is 4; $400 / $100 = 4
    BCC GBE_ROOM
    ; PROJBUF full: flush it, temporarily using ORDER BY keys (not GROUP BY)
    JSR GB_SWAP                    ; install ORDER BY keys for the flush
    JSR ES_FLUSH_PROJ              ; flush; sets C on error
    PHP                            ; save error flag across GB_SWAP
    JSR GB_SWAP                    ; restore GROUP BY keys
    PLP                            ; recover the error flag
    BCC GBE_ROOM
    JMP ES_ERR_LCLOSE
GBE_ROOM:
    ; compute the write pointer into PROJBUF
    LDA ES_PBUSED_L
    CLC
    ADC #<PROJBUF
    STA ES_PROJP                   ; ES_PROJP = PROJBUF + ES_PBUSED
    LDA ES_PBUSED_H
    ADC #>PROJBUF
    STA ES_PROJP+1
    ; copy the group's first row (GRPFIRST) into the PROJBUF slot
    LDY ES_PSTRIDE
GBE_CP:
    DEY
    LDA GRPFIRST,Y
    STA (ES_PROJP),Y               ; copy high-to-low (DEY loop)
    CPY #0
    BNE GBE_CP
    LDA #0
    STA AG_K                       ; AG_K: aggregate slot index
GBE_LP:
    LDX AG_K
    CPX AG_N
    BCS GBE_DONE
    LDA AG_REC,X
    JSR EI_SETSCHP               ; EVEC -> this aggregate's virtual column record
    LDX AG_K
    LDA AG_PO,X
    STA EI_SZ                    ; EI_SZ = write offset within the projected row
    JSR AG_PROJ                  ; write the aggregate value at ES_PROJP+EI_SZ; C=1 = NULL
    ; update the null bit in the projected row's bitmap
    PHP                          ; save C (C=1 = NULL) across the bit arithmetic
    LDX AG_K
    LDA AG_PJ,X                  ; projected column index for this aggregate
    STA AG_T
    LSR
    LSR
    LSR                          ; / 8 = null-bitmap byte index
    CLC
    ADC #2                       ; +2: projected row bytes 0-1 are the row number
    TAY                          ; Y = bitmap byte offset within the projected row
    LDA AG_T
    AND #7                       ; bit position within that byte
    TAX
    LDA BITMASK,X
    PLP                          ; restore C: C=1 = NULL, C=0 = not NULL
    BCC GBE_NN
    ORA (ES_PROJP),Y             ; NULL: set the bit
    JMP GBE_SB
GBE_NN:
    EOR #$FF                     ; not NULL: clear the bit (invert mask, then AND)
    AND (ES_PROJP),Y
GBE_SB:
    STA (ES_PROJP),Y
    INC AG_K
    JMP GBE_LP
GBE_DONE:
    ; advance PROJBUF fill pointer by one row
    LDA ES_PBUSED_L
    CLC
    ADC ES_PSTRIDE
    STA ES_PBUSED_L
    BCC GBE_RTS
    INC ES_PBUSED_H
GBE_RTS:
    RTS

; -----------------------------------------------------------------------------
; AG_PROJ  Write the aggregate value for the current group into the projected
; row buffer (ES_PROJP + EI_SZ).  Called from EX_PROJ and from GB_EMIT.
; Precondition: EVEC -> this aggregate's virtual column record.
; Output: C=1 = NULL (no values seen, or division error); C=0 = value written.
; EVEC and EI_SZ are saved and restored (EW_EVAL and EW_I2R may move them).
;
; AG_MODE=0 (AGP_ACC): write the accumulated value from the slot.
; AG_MODE=1 (phase 1): project the ARGUMENT for this row (not the total);
;   COUNT -> null/not-null only; SUM/AVG/MIN/MAX -> evaluate the expression.
; -----------------------------------------------------------------------------
AG_PROJ:
    LDA AG_MODE
    BEQ AGP_ACC                  ; mode 0: write the accumulator
    ; --- phase 1: project the argument value for this row ---
    LDY #15
    LDA (EVEC),Y                 ; virtual record byte [15] = keyword id
    CMP #K_COUNT
    BEQ AGP_CNTA
    JMP EXP_EXPR                 ; SUM/AVG/MIN/MAX: evaluate the expression and write it
AGP_CNTA:
    ; COUNT: phase 1 only records whether the argument is NULL
    LDY #12                      ; virtual record byte [12] = PL_CODE offset of the header
    LDA (EVEC),Y
    TAX
    LDA PL_CODE+2,X              ; opcode after the header
    CMP #W_END
    BNE AGP_CX
    CLC                          ; COUNT(*): argument is always non-NULL; write a dummy INT 0
    RTS
AGP_CX:
    STX AG_T                     ; save the PL_CODE offset
    LDA EVEC                     ; save EVEC (EW_EVAL will move it)
    STA AG_EV
    LDA EVEC+1
    STA AG_EV+1
    LDA EI_SZ
    STA AG_SZ0                   ; save EI_SZ (EW_EVAL may change it)
    LDA AG_T
    CLC
    ADC #2                       ; skip the 2-byte header to reach the argument expression
    JSR EW_EVAL                  ; evaluate argument; slot 0 type = 0 if NULL
    LDA AG_EV                    ; restore EVEC
    STA EVEC
    LDA AG_EV+1
    STA EVEC+1
    LDA AG_SZ0
    STA EI_SZ                    ; restore EI_SZ
    LDA EWSTK                    ; slot 0 type
    BEQ AGP_NUL                  ; 0 = NULL
    CLC                          ; non-NULL: C=0
    RTS
AGP_NUL:
    SEC                          ; NULL: C=1
    RTS

AGP_ACC:
    ; --- mode 0: write the final accumulated value ---
    LDY #14
    LDA (EVEC),Y
    STA AG_K                     ; virtual record byte [14] = accumulator slot k
    INY
    LDA (EVEC),Y
    STA AG_KIND                  ; virtual record byte [15] = keyword id
    LDY #10
    LDA (EVEC),Y
    TAX
    LDA EX_ETYP,X               ; EX_ETYP[type] = EW stack type
    STA AG_ET
    LDY #11
    LDA (EVEC),Y
    STA AG_SZ                    ; stored size in bytes
    LDX AG_K
    LDA AG_KIND
    CMP #K_COUNT
    BNE AGP_1
    ; COUNT: result is a 16-bit INT; never NULL
    LDY EI_SZ                    ; EI_SZ = write offset in the projected row
    LDA AG_CL,X
    STA (ES_PROJP),Y             ; write count lo
    INY
    LDA AG_CH,X
    STA (ES_PROJP),Y             ; write count hi
    CLC
    RTS
AGP_1:
    LDA AG_NN,X
    BNE AGP_2
    SEC                          ; AG_NN=0: no non-NULL values seen -> result is NULL
    RTS
AGP_2:
    LDA AG_KIND
    CMP #K_AVG
    BEQ AGP_AVG
    LDA AG_ET
    CMP #EWT_CHAR
    BEQ AGP_CHR
    ; SUM (REAL, 6 bytes) / MIN / MAX (INT 2 bytes or REAL 6 bytes)
    LDA AG_K
    JSR AG_VOFF                  ; A = k*6 = offset of slot k in AG_VAL
    TAX
    LDA AG_SZ
    STA AG_T                     ; byte count to copy
    LDY EI_SZ
AGP_CP:
    LDA AG_VAL,X
    STA (ES_PROJP),Y             ; write to projected row
    INX
    INY
    DEC AG_T
    BNE AGP_CP
    CLC
    RTS
AGP_CHR:
    ; CHAR MIN/MAX: copy [len][chars] from AG_CPOOL to the projected row
    LDA AG_POFF,X                ; X = AG_K; pool offset for this slot
    TAX
    LDA AG_CPOOL,X               ; length byte
    STA AG_T
    INC AG_T                     ; total bytes to copy = length + 1 (for the length byte itself)
    LDY EI_SZ
AGP_CC:
    LDA AG_CPOOL,X               ; copy length byte then chars
    STA (ES_PROJP),Y
    INX
    INY
    DEC AG_T
    BNE AGP_CC
    CLC
    RTS
AGP_AVG:
    ; AVG = running SUM / COUNT: FR0 = total (from AG_VAL), FR1 = count as REAL
    LDA AG_K
    JSR AG_VOFF
    TAX
    LDY #0
AGP_A1:
    LDA AG_VAL,X                 ; load the REAL running total into FR0
    STA FR0,Y
    INX
    INY
    CPY #6
    BNE AGP_A1
    ; convert the INT count (AG_CL/AG_CH) to REAL in EWSTK slot 7 (offset 56)
    LDX AG_K
    LDA AG_CL,X
    STA EWSTK+57                 ; slot 7 value lo (INT lo)
    LDA AG_CH,X
    STA EWSTK+58                 ; slot 7 value hi (INT hi)
    LDA #EWT_INT
    STA EWSTK+56                 ; slot 7 type = INT
    LDX #56                      ; slot 7 base offset
    JSR EW_I2R                   ; promote slot 7 from INT to REAL in place
    LDX #5
AGP_A2:
    LDA EWSTK+57,X               ; copy 6 REAL bytes from slot 7 into FR1
    STA FR1,X
    DEX
    BPL AGP_A2
    LDA #<FDIV
    LDY #>FDIV
    JSR EW_FPCALL                ; FR0 = FR0 / FR1 (SUM / COUNT); C=1 = error
    BCC AGP_A3
    RTS                          ; division error (count=0 possible): C=1 = NULL
AGP_A3:
    LDY EI_SZ
    LDX #0
AGP_A4:
    LDA FR0,X                    ; write the 6-byte REAL result to the projected row
    STA (ES_PROJP),Y
    INY
    INX
    CPX #6
    BNE AGP_A4
    CLC
    RTS

; --- data ---
ENGMSG8: dta c'NOT A GROUP KEY',0       ; EM_GROUP error (non-key column in GROUP BY query)
ENGMSG9: dta c'NO SELF-JOIN UPDATE',0   ; EM_SELFUP error (ENGUPD.ASM: UPDATE t FROM t)
AG_N:    dta 0          ; number of aggregate slots in this SELECT (0 = none); reset per SELECT
AG_PTOP: dta 0          ; next free byte offset in AG_CPOOL (CHAR MIN/MAX pool allocator)
AG_FOLD: dta 0          ; 1 = whole-result aggregate (no GROUP BY); scan calls AG_ACCUM
AG_MODE: dta 0          ; 1 = GROUP BY phase 1 (AG_PROJ writes the argument, not the total)
AG_K:    dta 0          ; working aggregate slot index (scratch used by many routines)
AG_KIND: dta 0          ; keyword id of the current aggregate (K_COUNT..K_MIN+1)
AG_ET:   dta 0          ; EW stack type of the accumulator (EWT_INT/REAL/CHAR)
AG_SZ:   dta 0          ; stored byte size of the accumulator
AG_HDR:  dta 0          ; PL_CODE offset of the aggregate header opcode
AG_T:    dta 0          ; general scratch byte
AG_T2:   dta 0          ; second scratch byte
AG_SZ0:  dta 0          ; saved EI_SZ for AGP_CX (preserve across EW_EVAL)
AG_EV:   dta 0,0        ; saved EVEC lo/hi for AGP_CX (preserve across EW_EVAL)
AG_PJ:   dta 0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0   ; slot k: projected column index
AG_PO:   dta 0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0   ; slot k: byte offset within a projected row
GB_N:    dta 0          ; number of GROUP BY keys (0 = no GROUP BY); reset by PARSE
GB_TOK:  dta 0,0,0,0    ; token index for each GROUP BY key (up to GB_MAX=4)
GB_VIS:  dta 0          ; number of visible (non-hidden) projected columns
GB_K:    dta 0          ; loop index scratch used by GB_HIDDEN
GB_HAVE: dta 0          ; 1 = a group is currently open in GB_PASS
GK_SAVE: dta 0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0   ; 21-byte ORDER BY key save area
