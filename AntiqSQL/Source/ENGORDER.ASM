; =============================================================================
; ENGORDER.ASM - ORDER BY sort and merge.  Lives in the $6100 load segment.
;
;   Syntax: ORDER BY key [ASC|DESC] {, key [ASC|DESC]}   (up to OB_MAX=4 keys)
;   key = projected column: name, T.name, expression alias, or 1-based position.
;   NULLs sort before all values (after all values for DESC).
;
; Callers:
;   PARSE.ASM:      OB_PARSE (from PSELECT after ORDER keyword accepted)
;   ENGSELECT.ASM:  OB_SETUP (from EI_SELECT after projection is built)
;                   OB_FLUSH (ES_FLUSH_PROJ hook, called when PROJBUF fills)
;   ENGGROUP.ASM:   OB_SETUP (GROUP BY swaps keys in/out around it)
;
; Sort algorithm -- two-phase sort/merge:
;   Phase 1 (first OB_FLUSH call):
;     - Build row pointers (lo in OBPL, hi in OBPH) for all rows in PROJBUF.
;     - Insertion-sort the pointer arrays using OB_CMP.
;     - Write the rows in sorted order to SQLTEMP.TMP (IOCB #3).
;     - If the whole result fits in one PROJBUF flush, this is the entire sort.
;   Phase 2 (every subsequent OB_FLUSH):
;     - Insertion-sort the new batch (same as phase 1).
;     - Close the current result file (IOCB #3).
;     - Open the other temp file (IOCB #5 for reading, IOCB #3 for writing).
;     - Merge the sorted file with the sorted batch: file rows win ties (stable).
;     - Toggle OB_CUR (0=SQLTEMP.TMP, 1=SQLTMP2.TMP) to track which file is current.
;
; Buffers:
;   OBPL  $9D00   row pointer low bytes  (up to 256 pointers)
;   OBPH  $9E00   row pointer high bytes
;   MRGBUF $9F00  one row from the previous file during merge
; IOCBs:
;   #3  writes the output temp file (via LS_PUTN from ENGSELECT.ASM)
;   #5  reads the previous sorted file during merge (OB_OPEN5/OB_CLOS5)
; =============================================================================

OB_MAX = 4              ; maximum ORDER BY keys
OBPL   = $9D00          ; sort: row pointer lo bytes, one per row (up to 256 rows)
OBPH   = $9E00          ; sort: row pointer hi bytes (parallel to OBPL)
MRGBUF = $9F00          ; merge: holds one row read from the previous sorted file
CIOB5  = $50            ; IOCB #5 offset (=$50; base=$300, channel 5 = $300+$50=$350)

; Zero-page pointer pairs for OB_CMP (free in engine phase, outside FP ZP)
OB_PA  = $B2            ; /$B3 pointer to row A (the row being tested during sort)
OB_PB  = $B4            ; /$B5 pointer to row B (the key row or the MRGBUF row)

; -----------------------------------------------------------------------------
; OB_PARSE  Parse the ORDER BY clause.
;   Called from PARSE.ASM PSELECT after the ORDER keyword has been consumed.
;   Fills OB_TOK[0..OB_N) and OB_DIR[0..OB_N) for each key; sets PL_ORDER
;   and F_DESC for the first key (plan display).  Errors abort via PERRM.
;
;   Inputs:  PT (current token), OB_N (should be 0 from PARSE init)
;   Outputs: OB_N, OB_TOK[0..OB_N), OB_DIR[0..OB_N), PL_ORDER, PL_FLAGS
;   Clobbers: A, X
; -----------------------------------------------------------------------------
OB_PARSE:
    LDA #K_BY
    JSR EXPKW           ; require the BY keyword
OBP_ITEM:
    LDX OB_N
    CPX #OB_MAX
    BCC OBP_ROOM
    LDA #M_MANY         ; too many keys: "TOO MANY COLUMNS" parse error
    JMP PERRM
OBP_ROOM:
    LDX PT
    LDA TOKBUF,X
    CMP #T_NUM
    BNE OBP_COL
    JSR EXPNUM          ; positional: "ORDER BY 2" -> token for the number literal
    JMP OBP_GOT
OBP_COL:
    JSR EXPCOL          ; named: returns A = first token of name ['.' name]
OBP_GOT:
    LDX OB_N
    STA OB_TOK,X        ; save token offset for this key
    LDA #0
    STA OB_DIR,X        ; default direction: ASC (0)
    LDA #K_DESC
    JSR ACCKW           ; accept DESC keyword if present (C=1 if accepted)
    BCC OBP_ASC         ; not DESC: check for explicit ASC
    LDX OB_N
    LDA #1
    STA OB_DIR,X        ; DESC = 1
    JMP OBP_PLAN
OBP_ASC:
    LDA #K_ASC
    JSR ACCKW           ; accept ASC keyword if present (optional; direction stays 0)
OBP_PLAN:
    LDA OB_N
    BNE OBP_NEXT        ; only the first key goes to the plan display
    LDA OB_TOK
    STA PL_ORDER        ; first key token for display
    LDA OB_DIR
    BEQ OBP_NEXT        ; ASC: no flag to set
    LDA PL_FLAGS
    ORA #F_DESC         ; set F_DESC flag in the plan (for display only)
    STA PL_FLAGS
OBP_NEXT:
    INC OB_N            ; one more key
    LDA #','
    JSR ACCSYM          ; accept ',' (C=1 if present) -> loop for the next key
    BCS OBP_ITEM
    RTS

; -----------------------------------------------------------------------------
; OB_SETUP  Hook called from EI_SELECT after COLBUF and ES_PSTRIDE are built.
;   Resolves each ORDER BY key to its projected column's null bit, row offset
;   and type.  Also handles GROUP BY: when present, the ORDER BY keys are
;   resolved now but the phase-1 sort uses the GROUP BY keys instead.
;
;   Inputs:  OB_N, OB_TOK[], COLBUF, ES_PSTRIDE, ES_RCOL, EI_SCH
;   Outputs: OB_CUR=0, OB_NFL=0, OB_BASE=0; OB_KB[], OB_KO[], OB_KT[]
;   Then calls IS_SETUP (ENGINSEL.ASM) which may also check constraints.
;   Errors abort via EERR.
; -----------------------------------------------------------------------------
OB_SETUP:
    LDA #0
    STA OB_CUR          ; start with SQLTEMP.TMP (index 0) as the current result file
    STA OB_NFL          ; flush count = 0
    STA OB_BASE         ; base 0: use SQLTEMP/SQLTMP2; GROUP BY phase 2 sets base=2
    LDA GB_N
    BEQ OBS_PLAIN       ; no GROUP BY: resolve ORDER BY keys directly
    ; GROUP BY present: resolve and park the ORDER BY keys first (OB_RESOLVE),
    ; then swap in the GROUP BY keys so phase 1 sorts by them (GB_SWAP/GB_LOADKEYS).
    JSR OB_RESOLVE      ; resolve ORDER BY keys -> OB_KB/KO/KT; validates names
    JSR GB_SWAP         ; save ORDER BY keys; install GROUP BY keys as the sort keys
    JSR GB_LOADKEYS     ; fill OB_KB/KO/KT from the GROUP BY key list
OBS_PLAIN:
    JSR OB_RESOLVE      ; resolve the active sort keys (GROUP BY or ORDER BY)
    JSR AG_CHECK        ; verify plain select columns are GROUP BY keys (ENGGROUP.ASM)
    JSR DS_SETUP        ; DISTINCT state (ENGDIST.ASM)
    JMP IS_SETUP        ; INSERT/CREATE..SELECT validation (ENGINSEL.ASM); returns via RTS

; OB_RESOLVE  Resolve OB_TOK[0..OB_N) to projected column descriptors.
;   Fills OB_KB[k] (projected column index / null bit), OB_KT[k] (type),
;   OB_KO[k] (byte offset in projected row) for each ORDER BY key k.
;   Three lookup strategies in order: alias/expression header, then real column.
;   Errors abort via EERR (column not found, or position out of range).
OB_RESOLVE:
    LDA OB_N
    BNE OBS_GO
    RTS                 ; no ORDER BY keys: nothing to resolve
OBS_GO:
    ; Determine the projected column count (OB_NCOL):
    ; SELECT * uses the schema count; a named column list uses ES_RCOL.
    LDA PL_NCOL
    BEQ OBS_STAR
    LDA ES_RCOL         ; named SELECT: includes expression and aggregate virtual cols
    JMP OBS_NC
OBS_STAR:
    LDA EI_SCH+3        ; SELECT *: all schema columns
OBS_NC:
    STA OB_NCOL
    LDA #0
    STA OB_K            ; key index 0..OB_N-1
OBS_KEY:
    LDX OB_K
    CPX OB_N
    BCC OBS_ONE
    RTS                 ; all keys resolved
OBS_ONE:
    LDA OB_TOK,X        ; token offset for key k
    TAX
    LDA TOKBUF,X        ; token type
    CMP #T_NUM
    BNE OBS_NAME
    ; --- Positional key: "ORDER BY 2" ---
    ; TOKNUM trashes EROW/ENULL ($E8/$E9), so save and restore them.
    LDA EROW
    PHA
    LDA ENULL
    PHA
    TXA
    JSR TOKNUM          ; convert number token to binary 0-255 -> A
    TAX
    PLA
    STA ENULL
    PLA
    STA EROW
    DEX                 ; position is 1-based: convert to 0-based index
    CPX OB_NCOL
    BCC OBS_NUMOK
    JMP OBS_BAD         ; position 0 or beyond the last column
OBS_NUMOK:
    TXA                 ; A = 0-based projected column index
    JMP OBS_FOUND

OBS_NAME:
    ; --- Named key: try alias/expression header first (bare name only) ---
    LDA PL_NCOL
    BEQ OBS_SCH         ; SELECT *: no aliases; skip to schema search
    LDA TOKBUF+4,X      ; token type after the name
    CMP #T_SYM
    BNE OBS_ALIAS
    LDA TOKBUF+5,X      ; SUB byte of that symbol
    CMP #'.'
    BEQ OBS_SCH         ; qualified name (T.col): skip alias search, use schema
OBS_ALIAS:
    ; Scan projected columns for a virtual column whose header matches this name.
    LDA TOKBUF+2,X      ; START of the key token
    STA OB_RST
    LDA TOKBUF+3,X      ; LEN
    STA RLN             ; EI_NAMEEQ reads RLN and OB_RST/RST
    LDA #0
    STA OB_J            ; projected column iterator
OBS_AL1:
    LDA OB_J
    CMP OB_NCOL
    BCS OBS_SCH         ; exhausted projected cols: fall through to schema search
    JSR OB_COLREC       ; EVEC -> schema record for projected column OB_J
    LDY #13
    LDA (EVEC),Y
    BPL OBS_AL2         ; bit 7 clear: not a virtual (expression/aggregate) column
    LDA OB_RST
    STA RST             ; EI_NAMEEQ uses RST (1-based start) and RLN
    JSR EI_NAMEEQ       ; compare key name with column's header text; Z=1 if equal
    BNE OBS_AL2         ; no match
    LDA OB_J
    JMP OBS_FOUND       ; alias/header match found
OBS_AL2:
    INC OB_J
    JMP OBS_AL1

OBS_SCH:
    ; --- Named key: schema (real) column ---
    LDX OB_K
    LDA OB_TOK,X
    TAX
    JSR EI_FINDTOK      ; look up the name in the schema; A = merged column index or $FF
    CMP #$FF
    BEQ OBS_BAD         ; column not in schema
    LDX PL_NCOL
    BEQ OBS_FOUND       ; SELECT *: projected index = schema index directly
    ; Named SELECT: find which position in COLBUF holds this schema index
    STA OB_T            ; save the schema index
    LDX #0
OBS_SC1:
    CPX OB_NCOL
    BCS OBS_BAD         ; schema column is not in the projected list
    LDA COLBUF,X
    CMP OB_T
    BEQ OBS_SC2         ; found it at projected column X
    INX
    JMP OBS_SC1
OBS_SC2:
    TXA                 ; A = 0-based projected column index

OBS_FOUND:
    ; A = 0-based projected column index; record it and fetch type + row offset.
    LDX OB_K
    STA OB_KB,X         ; OB_KB doubles as the null-bit column index in OB_CMP
    STA OB_J            ; OB_J is used by OB_COLREC and OB_COLOFF
    JSR OB_COLREC       ; EVEC -> schema record for this projected column
    LDY #10
    LDA (EVEC),Y        ; schema type: 1=INT 2=REAL 3=CHAR
    LDX OB_K
    STA OB_KT,X
    JSR OB_COLOFF       ; A = byte offset of this column in a projected row
    LDX OB_K
    STA OB_KO,X
    INC OB_K
    JMP OBS_KEY

OBS_BAD:
    LDA #EM_BADCOL
    JMP EERR

; OB_COLREC  Set EVEC to the schema record for projected column OB_J.
;   For SELECT *: projected index = schema index (uses EI_SETSCHP directly).
;   For named SELECT: looks up COLBUF[OB_J] to get the schema index.
;   Clobbers A, X; preserves OB_J.
OB_COLREC:
    LDA OB_J
    LDX PL_NCOL
    BEQ OBCR_GO         ; SELECT *: OB_J is already the schema index
    TAX
    LDA COLBUF,X        ; COLBUF[OB_J] = schema index for this projected column
OBCR_GO:
    JMP EI_SETSCHP      ; EVEC -> EI_SCH record for schema index A

; OB_COLOFF  Compute the byte offset of projected column OB_J within a projected row.
;   Projected row layout: [row# lo][row# hi][null bitmap NB bytes][data columns...].
;   For SELECT *: offset = schema OFFSET field + 1 (schema includes status byte;
;     projected row replaces the status byte with a 2-byte row number, so net +1).
;   For named SELECT: offset = 2 + NB + sum of sizes of projected columns 0..OB_J-1.
;     NB = ceil(ES_RCOL / 8) = (ES_RCOL + 7) >> 3.
;   Returns A = byte offset.  Clobbers X, Y, OB_T, OB_I; restores OB_J.
OB_COLOFF:
    LDA PL_NCOL
    BNE OBCO_N
    ; SELECT *: projected row is the source row minus status byte plus 2-byte row#.
    ; The schema OFFSET for each column already accounts for status (offset 0).
    LDA OB_J
    JSR EI_SETSCHP      ; EVEC -> schema record for this column
    LDY #12
    LDA (EVEC),Y        ; schema OFFSET (0=status, so first data col is at 1+NB)
    CLC
    ADC #1              ; projected row: row# occupies 2 bytes, status removed -> net +1
    RTS
OBCO_N:
    ; Named SELECT: compute offset as 2 (row#) + NB + sum of preceding column sizes.
    LDA ES_RCOL         ; total projected columns (real + virtual)
    CLC
    ADC #7              ; ceil(ES_RCOL / 8): (ES_RCOL + 7) >> 3
    LSR
    LSR
    LSR
    CLC
    ADC #2              ; add 2 for the row-number prefix bytes
    STA OB_T            ; OB_T = current accumulator (starts at 2 + NB)
    LDA OB_J
    STA OB_I            ; save target column index
    LDA #0
    STA OB_J            ; iterate from 0 to OB_I-1
OBCO_LP:
    LDA OB_J
    CMP OB_I
    BCS OBCO_D          ; reached OB_I: accumulator is the answer
    JSR OB_COLREC       ; EVEC -> schema record for projected column OB_J
    LDY #11
    LDA (EVEC),Y        ; [11] = size in bytes
    CLC
    ADC OB_T
    STA OB_T            ; accumulate size
    INC OB_J
    JMP OBCO_LP
OBCO_D:
    LDA OB_I
    STA OB_J            ; restore OB_J to its original value
    LDA OB_T            ; return accumulated offset
    RTS

; -----------------------------------------------------------------------------
; OB_FLUSH  ES_FLUSH_PROJ hook for ORDER BY.
;   Registered as ES_FLUSH_PROJ by OB_SETUP (via ENGSELECT.ASM).
;   Called whenever PROJBUF is about to overflow, and once more at EOF.
;
;   Phase 1 (OB_NFL=0, first call):
;     Build row pointers in OBPL/OBPH, insertion-sort them, write the sorted
;     rows straight to the current output temp file on IOCB #3.
;   Phase 2 (OB_NFL>0, subsequent calls):
;     Sort the new batch in memory (same as phase 1), then merge it with the
;     already-sorted file: open the previous file on IOCB #5 (read), open the
;     other temp file on IOCB #3 (write), two-way merge (file rows win ties
;     for stability), toggle OB_CUR.
;
;   Returns C=0 on success; C=1 on CIO write error.
;   On return, PROJBUF is empty (ES_PBUSED_L/H = 0) and OB_NFL is incremented.
;   Clobbers: A, X, Y, OB_NR, OB_I, OB_J, OB_OFFL/H, OB_KEYL/H, OB_FEOF
;
; FUTURE (speed notes 2026-12-01; not implemented):
;  - Every flush after the first rewrites the whole sorted file so far, so the
;    merge I/O grows with the square of the number of flushes.  The batch is
;    only PROJBUF (1KB; 9 rows for a 109-byte cross-join row).
;  - Cheapest real gain, single-table SELECT: sort the batch in PRIBUF ($A000,
;    4KB, idle when there is no join) instead of PROJBUF, about 36x less merge
;    I/O.  Still capped at 255 rows per batch by OBPL/OBPH.
;  - With 255-row batches, replace the insertion sort below (up to ~32K
;    OB_CMP calls) with a shell sort (a few thousand).
;  - To cover joins too (PRIBUF/SECBUF are busy during a join scan): write
;    rows UNSORTED to the result file during the scan, then after the scan
;    read it back in big batches using PRIBUF+SECBUF (8.5KB), sort and merge.
;    One design for single table, join and GROUP BY phase 2.
;  - Measure one slow query first (merge vs sort time).  Batching CIO calls
;    probably helps little (CIO calls the handler per byte anyway), and a
;    balanced multi-run merge is not worth its code size once batches are big.
; -----------------------------------------------------------------------------
OB_FLUSH:
    ; --- Build row-pointer arrays for the rows in PROJBUF ---
    ; Walk PROJBUF in steps of ES_PSTRIDE; for each row store lo/hi of its
    ; absolute address in OBPL[i]/OBPH[i].  Stop when OB_OFFL/H >= ES_PBUSED.
    LDA #0
    STA OB_NR           ; number of rows in this batch
    STA OB_OFFL         ; current offset within PROJBUF (lo)
    STA OB_OFFH         ; current offset within PROJBUF (hi)
OBF_PTR:
    ; 16-bit compare: OB_OFFH/OB_OFFL vs ES_PBUSED_H/L
    LDA OB_OFFH
    CMP ES_PBUSED_H
    BCC OBF_P1          ; OB_OFFH < fill count hi: still inside the buffer
    BNE OBF_SORT        ; OB_OFFH > fill count hi: past end
    LDA OB_OFFL
    CMP ES_PBUSED_L
    BCS OBF_SORT        ; OB_OFFL >= fill count lo (hi bytes equal): past end
OBF_P1:
    LDX OB_NR
    LDA OB_OFFL
    CLC
    ADC #<PROJBUF       ; absolute address lo = PROJBUF + offset lo
    STA OBPL,X
    LDA OB_OFFH
    ADC #>PROJBUF       ; absolute address hi (carry from lo addition)
    STA OBPH,X
    JSR DS_NROW         ; DISTINCT: normalize the row (ENGDIST.ASM)
    INC OB_NR
    LDA OB_OFFL
    CLC
    ADC ES_PSTRIDE      ; advance offset by one projected row
    STA OB_OFFL
    BCC OBF_PTR         ; no page carry: continue
    INC OB_OFFH
    JMP OBF_PTR

OBF_SORT:
    ; --- Insertion sort of the row-pointer arrays OBPL/OBPH ---
    ; Classic insertion sort: outer loop i = 1..OB_NR-1; for each i, find the
    ; correct position j for OBPL[i]/OBPH[i] by shifting larger entries right.
    ; OB_CMP(A, B) returns $FF (N=1) if A < B, 0 (Z=1) if equal, 1 otherwise.
    ; OB_PA/OB_PB are the two row pointers passed to OB_CMP.
    LDA #1
    STA OB_I            ; start with the second element (index 1)
OBS_I:
    LDA OB_I
    CMP OB_NR
    BCS OBF_OUT         ; all elements sorted
    TAX
    LDA OBPL,X          ; save the pointer to be inserted (OB_KEY = OBPL[i]/OBPH[i])
    STA OB_KEYL
    LDA OBPH,X
    STA OB_KEYH
    STX OB_J            ; j = i (scan left from here)
OBS_J:
    LDX OB_J
    BEQ OBS_PUT         ; j=0: insert at the beginning
    ; Compare OBPL[j-1] (OB_PA) with the key (OB_PB)
    LDA OBPL-1,X        ; OBPL[j-1] (note: X is used as 1-based here)
    STA OB_PA
    LDA OBPH-1,X
    STA OB_PA+1
    LDA OB_KEYL
    STA OB_PB
    LDA OB_KEYH
    STA OB_PB+1
    JSR DS_CMP          ; OB_CMP (+ raw bytes for DISTINCT); $FF if PA < PB
    BMI OBS_PUT         ; row[j-1] sorts before key: insert here
    BEQ OBS_PUT         ; equal: stop shifting (stable sort: file row wins in merge)
    ; row[j-1] sorts after key: shift it right to make room
    LDX OB_J
    LDA OBPL-1,X
    STA OBPL,X          ; OBPL[j] = OBPL[j-1]
    LDA OBPH-1,X
    STA OBPH,X
    DEC OB_J
    JMP OBS_J
OBS_PUT:
    LDX OB_J
    LDA OB_KEYL
    STA OBPL,X          ; place the key at position j
    LDA OB_KEYH
    STA OBPH,X
    INC OB_I
    JMP OBS_I

OBF_OUT:
    LDA OB_NFL
    BNE OBF_MERGE
    ; --- Phase 1: write sorted batch straight to the current output file ---
    LDA #0
    STA OB_I            ; pointer index 0..OB_NR-1
OBF_W1:
    LDA OB_I
    CMP OB_NR
    BCC OBF_W2
    JMP OBF_DONE        ; all rows written
OBF_W2:
    TAX
    JSR OB_PUTB         ; write row pointed to by OBPL[X]/OBPH[X] to IOCB #3
    BPL OBF_W3          ; N=0: write succeeded
    JMP OBF_ERR
OBF_W3:
    INC OB_I
    JMP OBF_W1

OBF_MERGE:
    ; --- Phase 2: merge sorted file (IOCB #5) with sorted batch -> other file (IOCB #3) ---
    JSR LS_CLOS         ; close the current output file (all previous rows are there)
    ; Open the current result file for reading on IOCB #5
    LDA OB_CUR          ; 0=SQLTEMP.TMP, 1=SQLTMP2.TMP
    JSR OB_FNAME        ; build the filename in FNAME
    JSR OB_OPEN5        ; open for read on IOCB #5
    BMI OBF_ERR
    ; Open the OTHER file for writing on IOCB #3
    LDA OB_CUR
    EOR #1              ; flip: 0->1, 1->0
    JSR OB_FNAME        ; build the other file's name
    LDA #8              ; mode 8: create/write
    JSR LS_OPEN         ; open on IOCB #3
    BMI OBF_ERR
    JSR OB_RDF          ; pre-load first row from the file into MRGBUF
    LDA #0
    STA OB_I            ; batch pointer index
OBM_LP:
    LDA OB_I
    CMP OB_NR
    BCS OBM_DRAIN       ; batch exhausted: drain remaining file rows
    LDA OB_FEOF
    BNE OBM_B           ; file exhausted: write remaining batch rows
    ; Both have rows: compare batch row OB_I (OB_PA) with file row MRGBUF (OB_PB).
    ; File row wins ties to maintain sort stability across flushes.
    LDX OB_I
    LDA OBPL,X
    STA OB_PA           ; OB_PA -> batch row
    LDA OBPH,X
    STA OB_PA+1
    LDA #<MRGBUF
    STA OB_PB           ; OB_PB -> file row in MRGBUF
    LDA #>MRGBUF
    STA OB_PB+1
    JSR DS_CMP          ; $FF (N=1) = batch row sorts first; file wins ties
    BMI OBM_B           ; batch row < file row: write the batch row first
OBM_F:
    ; Write the file row (MRGBUF) and read the next one
    LDA #<MRGBUF
    LDY #>MRGBUF
    LDX ES_PSTRIDE
    JSR LS_PUTN         ; write ES_PSTRIDE bytes from MRGBUF to IOCB #3
    BMI OBF_ERR
    JSR OB_RDF          ; advance to the next file row (or set OB_FEOF)
    JMP OBM_LP
OBM_B:
    LDX OB_I            ; write the batch row
    JSR OB_PUTB
    BMI OBF_ERR
    INC OB_I
    JMP OBM_LP
OBM_DRAIN:
    LDA OB_FEOF
    BEQ OBM_F           ; file still has rows: drain them
    JSR OB_CLOS5        ; all file rows written; close IOCB #5
    LDA OB_CUR
    EOR #1
    STA OB_CUR          ; the new (other) file is now the result; IOCB #3 still open

OBF_DONE:
    INC OB_NFL          ; one more flush completed
    LDA #0
    STA ES_PBUSED_L     ; PROJBUF is now empty
    STA ES_PBUSED_H
    CLC                 ; C=0: success
    RTS
OBF_ERR:
    JSR OB_CLOS5        ; best-effort close IOCB #5
    SEC                 ; C=1: error
    RTS

; OB_PUTB  Write the batch row pointed to by OBPL[X]/OBPH[X] to IOCB #3.
;   Input: X = batch index; uses ES_PSTRIDE as the byte count.
;   Returns: N=0 on success (CIO status positive), N=1 on error.
OB_PUTB:
    LDA OBPL,X          ; lo byte of the row's absolute address in PROJBUF
    LDY OBPH,X          ; hi byte
    LDX ES_PSTRIDE      ; number of bytes in a projected row
    JMP LS_PUTN         ; write to IOCB #3 (ENGSELECT.ASM helper)

; OB_RDF  Read the next row from the previous sorted file (IOCB #5) into MRGBUF.
;   Sets OB_FEOF=1 if fewer than ES_PSTRIDE bytes were transferred (EOF or error).
;   On success, OB_FEOF=0 and MRGBUF holds the row.
;   Uses J_LENL/J_LENH as scratch for EJ_READ.
OB_RDF:
    LDA ES_PSTRIDE
    STA J_LENL          ; request exactly one projected row
    LDA #0
    STA J_LENH
    LDX #CIOB5
    LDA #<MRGBUF
    LDY #>MRGBUF
    JSR EJ_READ         ; reads up to J_LENL bytes into MRGBUF; actual count in ICBLL/H
    LDX #CIOB5
    LDA ICBLH,X         ; check if a full row was read (hi byte first)
    BNE OBR_OK          ; hi nonzero: certainly got a full row
    LDA ICBLL,X         ; low byte of actual transfer count
    CMP ES_PSTRIDE      ; did we get a full row?
    BCS OBR_OK
    LDA #1
    STA OB_FEOF         ; short read: at EOF (or file error)
    RTS
OBR_OK:
    LDA #0
    STA OB_FEOF
    RTS

; -----------------------------------------------------------------------------
; OB_CMP  Compare two projected rows on all ORDER BY keys.
;   Inputs:  OB_PA/OB_PB = pointers to the two projected rows to compare.
;   Returns: A = $FF and N=1  if row A sorts before B (A < B)
;            A = 0  and Z=1  if all keys are equal
;            A = 1  and N=0,Z=0 if row B sorts before A (A > B)
;   The caller reads N or Z (never both) depending on which outcome it needs.
;   Preserves OB_PA/OB_PB.  Clobbers A, X, Y, OB_KC, OB_T, OB_NA, OB_NB,
;   OB_KA[6], OB_KBB[6].
; -----------------------------------------------------------------------------
OB_CMP:
    LDA #0
    STA OB_KC           ; key index 0..OB_N-1
OBC_KEY:
    LDX OB_KC
    CPX OB_N
    BCC OBC_ONE
    LDA #0              ; all keys equal: return 0 with Z=1
    RTS
OBC_ONE:
    ; --- NULL check for this key ---
    ; Projected row layout: [row# lo][row# hi][null bitmap...][data...]
    ; Null bitmap starts at row offset 2; bit layout same as in source rows.
    ; OB_KB[k] = 0-based projected column index for this key; bit = OB_KB[k] AND 7,
    ; byte = OB_KB[k]/8 + 2.
    LDA OB_KB,X         ; projected column index for key k
    LSR
    LSR
    LSR                 ; /8: byte index within null bitmap
    CLC
    ADC #2              ; +2: skip the 2-byte row-number prefix
    TAY                 ; Y = offset of the null-bitmap byte to test
    LDA OB_KB,X
    AND #7              ; bit position within that byte
    TAX
    LDA BITMASK,X       ; single-bit mask
    STA OB_T            ; save the mask
    LDA (OB_PA),Y
    AND OB_T
    STA OB_NA           ; nonzero if column is NULL in row A
    LDA (OB_PB),Y
    AND OB_T            ; nonzero if column is NULL in row B
    BEQ OBC_BNN         ; B not null: check A
    LDA OB_NA
    BEQ OBC_BNUL        ; A not null, B null: B sorts last -> A first
    JMP OBC_NEXT        ; both null: this key is equal, try the next key
OBC_BNUL:
    LDA #1              ; A not null, B null: B sorts last (NULLs sort first by default)
    JMP OBC_DIR         ; apply direction (DESC reverses this)
OBC_BNN:
    LDA OB_NA
    BEQ OBC_VAL         ; A also not null: compare values
    LDA #$FF            ; A null, B not null: A sorts first (NULLs sort first)
    JMP OBC_DIR

OBC_VAL:
    ; --- Value comparison ---
    LDX OB_KC
    LDY OB_KO,X         ; Y = byte offset of this column in the projected row
    LDA OB_KT,X         ; schema type: 1=INT 2=REAL 3=CHAR
    CMP #3
    BEQ OBC_CHR
    CMP #1
    BEQ OBC_INT

    ; --- REAL comparison (6 bytes, Atari BCD float) ---
    ; Atari float: sign in bit 7 of byte 0 (1=negative).  To sort as unsigned bytes:
    ; positive/zero -> set bit 7 of byte 0 (makes it $40 -> $C0 for a typical value);
    ; negative -> invert ALL 6 bytes (larger magnitude gets a smaller byte sequence).
    ; After the transform all values compare correctly with unsigned byte comparison.
    LDX #0
OBC_R1:
    LDA (OB_PA),Y       ; copy 6 bytes from row A -> OB_KA
    STA OB_KA,X
    LDA (OB_PB),Y       ; copy 6 bytes from row B -> OB_KBB
    STA OB_KBB,X
    INY
    INX
    CPX #6
    BNE OBC_R1
    LDX #OB_KA-OB_KA   ; = 0: apply transform to OB_KA (the A value)
    JSR OB_RFIX
    LDX #OB_KBB-OB_KA  ; = 6: apply transform to OB_KBB (the B value; 6 bytes past OB_KA)
    JSR OB_RFIX
    LDA #6
    JMP OBC_BYTES       ; compare 6 transformed bytes

OBC_INT:
    ; --- INT comparison (2 bytes, little-endian signed) ---
    ; To compare signed integers with unsigned byte compare: flip the sign bit
    ; in the high byte.  Then compare hi first, then lo.
    INY                 ; Y points to the lo byte; +1 -> hi byte
    LDA (OB_PA),Y
    EOR #$80            ; flip sign bit: makes -32768 -> 0, 0 -> $80, +32767 -> $FF...
    STA OB_KA           ; OB_KA[0] = adjusted hi byte of A
    LDA (OB_PB),Y
    EOR #$80
    STA OB_KBB          ; OB_KBB[0] = adjusted hi byte of B
    DEY                 ; back to lo byte
    LDA (OB_PA),Y
    STA OB_KA+1         ; OB_KA[1] = lo byte of A
    LDA (OB_PB),Y
    STA OB_KBB+1
    LDA #2              ; compare 2 bytes (hi then lo)
OBC_BYTES:
    ; Unsigned byte-by-byte comparison of OB_KA vs OB_KBB (OB_T = count)
    STA OB_T
    LDX #0
OBC_B1:
    LDA OB_KA,X
    CMP OB_KBB,X        ; CMP sets C: C=0 means A < B at this byte
    BNE OBC_DIFF        ; bytes differ: C tells us the order
    INX
    CPX OB_T
    BNE OBC_B1
    BEQ OBC_NEXT        ; all bytes equal for this key (BEQ always taken)

OBC_CHR:
    ; --- CHAR comparison: [len_A][chars_A] vs [len_B][chars_B] ---
    ; Compare the first min(len_A, len_B) characters; if equal, the shorter string is first.
    LDA (OB_PA),Y       ; length of A's string
    STA OB_NA
    LDA (OB_PB),Y       ; length of B's string
    STA OB_NB
    CMP OB_NA           ; B length < A length?
    BCC OBC_C0
    LDA OB_NA           ; min(len_A, len_B)
OBC_C0:
    STA OB_T            ; OB_T = character count to compare
    LDX #0
OBC_C1:
    CPX OB_T
    BCS OBC_CLEN        ; all shared characters equal: compare lengths
    INY                 ; advance Y past the length byte (or past the previous char)
    LDA (OB_PA),Y       ; character from A
    CMP (OB_PB),Y       ; character from B; CMP sets C=0 if A < B
    BNE OBC_DIFF
    INX
    JMP OBC_C1
OBC_CLEN:
    LDA OB_NA
    CMP OB_NB           ; shorter string sorts first; if equal, strings are equal
    BNE OBC_DIFF        ; C=0 if A is shorter (A before B), C=1 if B shorter

OBC_NEXT:
    INC OB_KC           ; this key is equal: move to the next key
    JMP OBC_KEY

OBC_DIFF:
    ; C is set by the last CMP: C=0 means A < B (A sorts first).
    LDA #1              ; assume B first
    BCS OBC_DIR         ; C=1: A >= B -> B goes first -> return 1
    LDA #$FF            ; C=0: A < B  -> A goes first -> return $FF
OBC_DIR:
    LDX OB_KC
    LDY OB_DIR,X        ; 0=ASC, 1=DESC
    BEQ OBC_RET         ; ASC: return as computed
    EOR #$FE            ; DESC: swap $FF and $01 ($FF EOR $FE = $01, $01 EOR $FE = $FF)
OBC_RET:
    ORA #0              ; refresh N and Z flags from A (LDY above left Z based on direction
    RTS                 ; byte, not on our result; ORA #0 restores correct N/Z for A)

; -----------------------------------------------------------------------------
; OB_RFIX  Transform a 6-byte Atari BCD float in-place so it sorts correctly
;          with unsigned byte comparison (most-significant byte first).
;   Input:  X = offset into OB_KA[] where the 6-byte value starts (0 or 6).
;   Output: OB_KA+X .. OB_KA+X+5 replaced with the unsigned-sortable form.
;   Clobbers: A, Y, X (X advances by 6 for negatives; caller doesn't use it
;             after return, so that's fine).
;
;   Atari float format: byte 0 = $00 for zero, $40..7F for positive
;   (bit 7 clear), $C0..$FF for negative (bit 7 set).  Sign-magnitude, not
;   two's complement, so a simple unsigned compare would put negatives after
;   positives, and among negatives a larger magnitude would sort higher.
;
;   Transform:
;     positive/zero: set bit 7 of byte 0 ($40 -> $C0, $7F -> $FF, $00 -> $80).
;       All positive/zero values now have byte 0 >= $80, while all negative
;       values (after inversion below) have byte 0 < $80.  Within positives,
;       larger exponents give larger byte 0, mantissa bytes follow naturally.
;     negative: invert all 6 bytes (EOR #$FF each).
;       A negative value with a larger magnitude has a larger exponent in byte 0
;       (before inversion).  After inversion the larger magnitude has a smaller
;       byte 0, so it sorts earlier -- correct since it is "more negative."
; -----------------------------------------------------------------------------
OB_RFIX:
    LDA OB_KA,X
    BMI OBRF_NEG            ; bit 7 set -> negative (Atari float sign bit)
    ORA #$80                ; positive/zero: set bit 7 so it sorts above all negatives
    STA OB_KA,X
    RTS
OBRF_NEG:
    LDY #6                  ; invert all 6 bytes: larger magnitude -> smaller bytes
OBRF_LP:
    LDA OB_KA,X
    EOR #$FF
    STA OB_KA,X
    INX
    DEY
    BNE OBRF_LP
    RTS

; -----------------------------------------------------------------------------
; File helpers — set up FNAME for the ORDER BY temp files, and open/close
; IOCB #5 (the merge-read channel used by OB_RDF / OB_FLUSH phase 2).
; -----------------------------------------------------------------------------

; OB_FNAME  Build the temp-file name in FNAME.
;   Input:  A = file index relative to OB_BASE (0 for the current result file,
;               1 for the merge partner).  OB_BASE = 0 for ORDER BY only,
;               OB_BASE = 2 for GROUP BY phase 2 (uses SQLTMP3/4 instead).
;   Output: FNAME = "H1:SQLTEMP.TMP\9B" when A+OB_BASE=0,
;           FNAME = "H1:SQLTMPn.TMP\9B" when A+OB_BASE=1/2/3 (n='2'/'3'/'4').
;           DEV_TMP may replace "H1:" with the configured .TEMP device prefix.
;   Clobbers: A, X, Y.
;   Called by: OB_FLUSH (to open and alternate between the two temp files).
OB_FNAME:
    CLC
    ADC OB_BASE             ; A = absolute file index (0..3)
    TAY                     ; save index; Y=0 -> SQLTEMP, Y>0 -> SQLTMPn
    LDX #0
OBFN_LP:
    LDA TEMPDAT,X           ; copy "H1:SQLTEMP.TMP\9B" from static string
    STA FNAME,X
    INX
    CMP #$9B                ; $9B = Atari EOL (end-of-string sentinel)
    BNE OBFN_LP
    JSR DEV_TMP             ; patch device prefix (default H1:); preserves Y
    TYA
    BEQ OBFN_RTS            ; Y=0: SQLTEMP.TMP, done
    CLC
    ADC #'1'                ; Y=1 -> '2', Y=2 -> '3', Y=3 -> '4' (ASCII digit)
    STA FNAME+9             ; overwrite the last 'P' digit position: ...TMP + digit
    LDA #'M'                ; overwrite "SQLTEMP" -> "SQLTMP" + digit:
    STA FNAME+7             ; FNAME[7] = 'M'  (was 'E' in SQLTE_M_P)
    LDA #'P'
    STA FNAME+8             ; FNAME[8] = 'P', FNAME[9] = digit already set above
OBFN_RTS:
    RTS

; OB_OPEN5  Open the file named in FNAME for reading on IOCB #5.
;   IOCB #5 is the ORDER BY merge-read channel; it reads the previously
;   sorted file one row at a time during OB_FLUSH phase 2 merge.
;   Input:  FNAME = filename to open (set by OB_FNAME).
;   Output: CIOV result; N=1 on error.
;   Clobbers: A, X.
OB_OPEN5:
    LDX #CIOB5              ; IOCB #5 offset ($50 relative to IOCB base)
    LDA #C_OPEN
    STA ICCOM,X
    LDA #<FNAME
    STA ICBAL,X             ; filename low byte
    LDA #>FNAME
    STA ICBAH,X             ; filename high byte
    LDA #4                  ; mode 4 = read
    STA EJ_AX1,X
    LDA #0
    STA EJ_AX2,X
    JMP CIOV                ; tail call; N=1 from CIOV on error

; OB_CLOS5  Close IOCB #5 (harmless if not open).
;   Called by OB_FLUSH after phase 2 merge is complete, and by EERR cleanup.
OB_CLOS5:
    LDX #CIOB5
    LDA #C_CLOSE
    STA ICCOM,X
    JMP CIOV

; --- data ---
; Key descriptors (arrays of 4, one entry per ORDER BY key; set by OB_RESOLVE):
OB_N:    dta 0          ; number of ORDER BY keys (0 = no ORDER BY); cleared by OB_PARSE
OB_TOK:  dta 0,0,0,0    ; token index of the key name/number (OB_PARSE input)
OB_DIR:  dta 0,0,0,0    ; sort direction: 0=ASC, 1=DESC
OB_KB:   dta 0,0,0,0    ; projected column index for null-bitmap lookup (0-based)
OB_KO:   dta 0,0,0,0    ; byte offset of this key's value within a projected row
OB_KT:   dta 0,0,0,0    ; schema type of the key: 1=INT, 2=REAL, 3=CHAR

; State variables (set by OB_SETUP / OB_FLUSH):
OB_CUR:  dta 0          ; which temp file currently holds the sorted result:
                         ;   0 -> SQLTEMP.TMP (or SQLTMP3.TMP if OB_BASE=2)
                         ;   1 -> SQLTMP2.TMP (or SQLTMP4.TMP)
                         ; OB_FNAME uses OB_CUR to build the right filename.
OB_BASE: dta 0          ; base file index: 0 for plain ORDER BY (SQLTEMP/2),
                         ;   2 for GROUP BY phase 2 output (SQLTMP3/4)
OB_NFL:  dta 0          ; number of PROJBUF flushes completed so far in this SELECT;
                         ;   0=first flush (write only), 1+=merge pass needed

; Per-flush scratch (overwritten each OB_FLUSH call):
OB_NCOL: dta 0          ; projected column count (copy of ES_RCOL at flush time)
OB_K:    dta 0          ; insertion-sort: outer loop column index
OB_KC:   dta 0          ; OB_CMP key index (which key we're currently comparing)
OB_J:    dta 0          ; insertion-sort: inner shift loop index (j)
OB_I:    dta 0          ; insertion-sort: outer loop row index (i)
OB_T:    dta 0          ; byte count scratch (OB_CMP), min-length scratch (CHAR cmp)
OB_RST:  dta 0          ; projected row stride (ES_PSTRIDE at flush time)
OB_NR:   dta 0          ; number of rows in the current PROJBUF batch (<= 256)
OB_OFFL: dta 0          ; 16-bit byte offset within PROJBUF for the current row (lo)
OB_OFFH: dta 0          ; ... (hi)
OB_KEYL: dta 0          ; 16-bit fill-count threshold for detecting a full PRIBUF (lo)
OB_KEYH: dta 0          ; ... (hi)
OB_FEOF: dta 0          ; nonzero when the merge-source file (IOCB #5) is exhausted

; OB_CMP scratch (overwritten each comparison):
OB_NA:   dta 0          ; null flag / string length for row A
OB_NB:   dta 0          ; string length for row B (CHAR comparison)
OB_KA:   dta 0,0,0,0,0,0   ; key value from row A (up to 6 bytes for REAL)
OB_KBB:  dta 0,0,0,0,0,0   ; key value from row B (up to 6 bytes for REAL)
