; =============================================================================
; ENGJOIN.ASM - two-table JOIN for SELECT.  Separate load segment ($6100+)
; because the main segment ($2800-$4FFF) is full.
;
; Supported join types (J_* constants in PARSE.ASM):
;   INNER JOIN  - matched pairs only
;   LEFT JOIN   - all T1 rows; unmatched T1 rows get NULL T2 columns
;   RIGHT JOIN  - rewritten by EJ_PRESWAP as LEFT with T1/T2 swapped
;   CROSS JOIN  - every T1 x T2 pair, no ON clause
; Only two tables; three-table joins and non-equality ON give BAD JOIN.
;
; Callers: EI_SELECT (ENGSELECT.ASM) -- EJ_PRESWAP, EJ_SETUP, EJ_RUN.
;          EJ_BUILD / EJ_EMIT are also called by ENGUPD.ASM (UPDATE..FROM).
;
; Buffers:
;   PRIBUF  $9B00  T1 row batch (5.25 KB, whole rows, page-aligned)
;   JKEY    $B000  copy of the current T1 join key (up to 255 bytes)
;   SECBUF  $B100  T2 row batch (2.5 KB, whole rows, page-aligned)
;   EI_SCH  $5500  schema; EJ_SETUP merges T1+T2 into this single buffer
;   EI_SCH2 $5700  T2 schema during the merge (unused after EJ_SETUP)
;   READBUF $5800  combined row built for each matching pair
; Zero page: J_PP/J_PE ($A2/$A3, $A6/$A7) T1 current/end ptr in PRIBUF;
;            J_SP/J_SE ($A4/$A5, $A8/$A9) T2 current/end ptr in SECBUF;
;            J_T0-J_T3 ($AA-$AD) scratch; J_Q0-J_Q3 ($AE-$B1) EJ_TOKEQ.
; IOCB #4: T2 .DAT (opened at the start of each T1 batch, closed at T2 EOF).
;
; Algorithm -- block nested loop:
;   EJ_SETUP: merge schemas; resolve ON; compute batch byte counts.
;     Combined row layout: [status][CN combined null bytes][T1 data][T2 data].
;     T1 col offsets += (CN - NB1);  T2 col offsets += (CN + D1 - NB2).
;   EJ_RUN:
;     outer: read up to PLEN bytes of T1 rows into PRIBUF
;       inner: read up to SLEN bytes of T2 rows into SECBUF
;         for each live T1 row x live T2 row:
;           copy T1 key to JKEY; byte-compare with T2 key
;           on match: EJ_BUILD -> READBUF; WHERE; ES_PROJECT -> PROJBUF
;       at T2 EOF: LEFT JOIN -> EJ_LEFTPASS emits unmatched T1 rows
;     at T1 EOF: fall through to ES_SCAN_EOF
; =============================================================================

; Code segment starts at $6100 (shared with ENGREAL, ENGEXPR, ENGORDER, etc.).
; Buffers above the third segment (screen display list at $BC20):
PRIBUF = $9B00          ; T1 batch buffer (bigger = fewer passes over T2)
PRISZ  = $1500          ;   5.25KB, $9B00-$AFFF (size must be a multiple of 256)
JKEY   = $B000          ; current T1 join key (up to 255 bytes)
SECBUF = $B100          ; T2 batch buffer (page-aligned)
SECSZ  = $0A00          ;   2.5KB, $B100-$BAFF (size must be a multiple of 256)

CIOB4  = $40            ; IOCB #4: T2 .DAT
EJ_AX1 = $034A          ; ICAX1 (IOCB #0 base; index with X)
EJ_AX2 = $034B

; Zero page ($A2-$B1): free during engine phase; outside FP ZP ($D4-$FF)
; and the CIOV-trashed range ($CB-$D1).
J_PP   = $A2            ; /$A3 current T1 row in PRIBUF
J_SP   = $A4            ; /$A5 current T2 row in SECBUF
J_PE   = $A6            ; /$A7 end of T1 batch
J_SE   = $A8            ; /$A9 end of T2 batch
J_T0   = $AA            ; scratch
J_T1   = $AB
J_T2   = $AC
J_T3   = $AD
J_Q0   = $AE            ; EJ_TOKEQ scratch
J_Q1   = $AF
J_Q2   = $B0
J_Q3   = $B1

; =============================================================================
; EJ_PRESWAP
;   Called at the top of EI_SELECT, before schema loading.
;   Purpose: canonicalise RIGHT JOIN as LEFT JOIN with T1/T2 swapped, and
;   reset per-statement counters (expression columns, aggregates).
;
;   RIGHT JOIN rewrite: swap PL_TABS[0..3] with PL_TABS[4..7] and change the
;   join type to LEFT.  For SELECT * the column list is set to "A.*, B.*" so
;   the user still sees the original left table's columns first.
;   Column references use qualifiers (table alias / name), so they resolve
;   correctly after the swap without any name fixup.
;
;   Inputs:  PL_NTAB, PL_TABS (parser output)
;   Outputs: PL_TABS entries possibly swapped; EX_NV, AG_N, AG_PTOP = 0
;   Clobbers: A, X
; =============================================================================
EJ_PRESWAP:
    LDA #0
    STA EX_NV           ; no expression columns built yet (ENGEXPR.ASM)
    STA AG_N            ; no aggregates yet (ENGGROUP.ASM)
    STA AG_PTOP
    LDA PL_NTAB
    CMP #2
    BNE EJ_PS_RTS       ; not a join: nothing to do
    LDA PL_TABS+6       ; join type stored in table-1 entry byte 2 (J_*)
    CMP #J_RIGHT
    BNE EJ_PS_RTS       ; not RIGHT JOIN
    LDA PL_NCOL
    BNE EJ_PS_SWAP      ; explicit column list: qualifiers sort it out, just swap
    ; SELECT *: build a two-entry column list "A.*, B.*" (KIND=$FE = table.*)
    ; so the original left-table columns still print first after the swap.
    LDA PL_TABS+1       ; T1 alias token; use name token if no alias ($FF)
    CMP #$FF
    BNE EJ_PS_A
    LDA PL_TABS+0       ; T1 name token
EJ_PS_A:
    STA PL_COLS+1       ; first column entry: NAME = T1 qualifier
    LDA PL_TABS+5       ; T2 alias token
    CMP #$FF
    BNE EJ_PS_B
    LDA PL_TABS+4       ; T2 name token
EJ_PS_B:
    STA PL_COLS+4       ; second column entry: NAME = T2 qualifier
    LDA #$FE            ; KIND=$FE: table wildcard (T.*)
    STA PL_COLS+0
    STA PL_COLS+3
    LDA #$FF            ; EXTRA=$FF: no size token needed
    STA PL_COLS+2
    STA PL_COLS+5
    LDA #2
    STA PL_NCOL         ; two entries
EJ_PS_SWAP:
    ; Swap PL_TABS[0..3] (T1 slot) with PL_TABS[4..7] (T2 slot)
    LDX PL_TABS+0       ; swap table name tokens
    LDA PL_TABS+4
    STA PL_TABS+0
    STX PL_TABS+4
    LDX PL_TABS+1       ; swap alias tokens
    LDA PL_TABS+5
    STA PL_TABS+1
    STX PL_TABS+5
    ; PL_TABS+2/+3 (ON code start) and PL_TABS+6/+7 (second table) need no swap
    LDA #J_LEFT         ; the join is now LEFT (was RIGHT)
    STA PL_TABS+6
EJ_PS_RTS:
    RTS

; =============================================================================
; EJ_SETUP
;   Validate the join type, load T2's schema, build the merged schema in
;   EI_SCH, resolve the ON column pair to raw byte offsets, and compute the
;   batch byte counts.  Called from EI_SELECT after T1's schema is loaded.
;   Errors abort via EERR (restores SP and prints the error).
;
;   Inputs:  EI_SCH (T1 schema), PL_TABS (table names, aliases, join type, ON)
;   Outputs: EI_SCH (merged schema); J_N1/N2, J_NB1/NB2, J_S1/S2, J_D1/D2,
;            J_CN, J_K1OFF/J_K2OFF/J_KB1/J_KB2/J_KSIZ, J_PLEN/J_SLEN
;   Clobbers: A, X, Y, EVEC, EI_SCH2 (T2 schema stays there for key size info)
; =============================================================================
EJ_SETUP:
    LDA PL_NTAB
    CMP #2
    BNE EJ_BADJ         ; only two-table joins are supported
    LDA #0
    STA J_LEFTF         ; clear join-type flags before examining the type
    STA J_CROSSF
    STA J_NULL2
    LDA PL_TABS+6       ; join type (J_INNER/J_LEFT/J_CROSS; RIGHT rewritten by EJ_PRESWAP)
    CMP #J_INNER
    BEQ EJ_JTOK
    CMP #J_LEFT
    BEQ EJ_JLEFT
    CMP #J_CROSS
    BNE EJ_BADJ
    INC J_CROSSF        ; CROSS JOIN: skip key compare, emit every T1 x T2 pair
    JMP EJ_JTOK
EJ_JLEFT:
    INC J_LEFTF         ; LEFT JOIN: EJ_LEFTPASS will emit unmatched T1 rows
EJ_JTOK:

    ; --- load T2 schema into EI_SCH2 ---
    LDA PL_TABS+4       ; T2 name token (second PL_TABS slot)
    LDY #<SCHEXT
    LDX #>SCHEXT
    JSR EFNAME          ; build "H1:T2NAME.SCH" in FNAME
    LDA #4
    JSR EF_OPEN         ; open for read on IOCB #1
    BPL EJ_S2OPEN
    JMP ES_ERR_NOTBL    ; schema file not found -> error
EJ_S2OPEN:
    LDA #<EI_SCH2
    LDY #>EI_SCH2
    LDX #<SCHBSZ
    JSR EF_GETN         ; read up to SCHBSZ bytes into EI_SCH2
    JSR EF_CLOS
    LDA EI_SCH2         ; validate magic bytes 'S','Q'
    CMP #'S'
    BNE EJ_NOTBL
    LDA EI_SCH2+1
    CMP #'Q'
    BEQ EJ_S2OK
EJ_NOTBL:
    JMP ES_ERR_NOTBL    ; wrong magic: not a valid schema
EJ_BADJ:
    LDA #EM_JOIN        ; join form not supported (too many tables, bad ON, etc.)
    JMP EERR
EJ_STRIDE:
    LDA #EM_STRIDE      ; merged row would exceed 254 bytes
    JMP EERR
EJ_S2OK:

    ; --- per-table geometry: col count, null bytes, stride, data bytes ---
    ; Schema header: [3]=ncol [4]=null_bytes [5]=stride (1+null_bytes+data)
    LDA EI_SCH+3
    STA J_N1            ; T1 column count
    LDA EI_SCH+4
    STA J_NB1           ; T1 null-bitmap bytes per row
    LDA EI_SCH+5
    STA J_S1            ; T1 row stride (status + null_bytes + data)
    SEC
    SBC #1              ; subtract status byte
    SBC J_NB1           ; subtract null bytes -> data bytes only
    STA J_D1            ; T1 data bytes per row
    LDA EI_SCH2+3
    STA J_N2            ; T2 column count
    LDA EI_SCH2+4
    STA J_NB2
    LDA EI_SCH2+5
    STA J_S2
    SEC
    SBC #1
    SBC J_NB2
    STA J_D2            ; T2 data bytes per row

    ; --- merged schema header: ncol, null bytes, stride ---
    ; Combined row: [status][CN null bytes][T1 data][T2 data]
    ; Merged stride must be <= 254 so a projected row can add one byte of overhead.
    LDA J_N1
    CLC
    ADC J_N2
    STA EI_SCH+3        ; merged ncol = n1 + n2
    CLC
    ADC #7              ; ceil((n1+n2)/8): add 7 then shift right 3
    LSR
    LSR
    LSR
    STA J_CN            ; combined null-bitmap bytes (also saved to schema [4])
    STA EI_SCH+4
    CLC
    ADC #1              ; status byte
    ADC J_D1            ; T1 data bytes
    BCS EJ_STRIDE       ; carry = overflow past 255
    ADC J_D2            ; T2 data bytes
    BCS EJ_STRIDE
    CMP #255
    BCS EJ_STRIDE       ; exactly 255 also rejected (must leave room for projected row)
    STA EI_SCH+5        ; merged stride

    ; --- Adjust T1 column offsets in EI_SCH ---
    ; Original T1 offset = 1 + NB1 + data_offset_in_T1.
    ; Combined offset   = 1 + CN  + data_offset_in_T1.
    ; Delta: subtract NB1, add CN.  (EI_SETSCHP sets EVEC to the record.)
    LDA #0
    STA J_T0            ; column index 0..N1-1
EJ_A1:
    LDA J_T0
    CMP J_N1
    BCS EJ_A1D
    JSR EI_SETSCHP      ; EVEC -> EI_SCH record for column J_T0
    LDY #12
    LDA (EVEC),Y        ; read current offset byte from column record
    SEC
    SBC J_NB1           ; remove T1's null-bitmap byte count
    CLC
    ADC J_CN            ; add combined null-bitmap byte count
    STA (EVEC),Y        ; write adjusted offset back
    INC J_T0
    JMP EJ_A1
EJ_A1D:

    ; --- Append T2 column records at positions n1+j in EI_SCH, adjust offsets ---
    ; Original T2 offset = 1 + NB2 + data_offset_in_T2.
    ; Combined offset   = 1 + CN  + D1 + data_offset_in_T2.
    ; Delta: subtract NB2, add CN, add D1.
    ; J_SP walks EI_SCH2's column records (source); EVEC walks EI_SCH (dest).
    LDA #<(EI_SCH2+12)  ; first T2 column record (past the 12-byte header)
    STA J_SP
    LDA #>(EI_SCH2+12)
    STA J_SP+1
    LDA #0
    STA J_T0            ; T2 column index 0..N2-1
EJ_A2:
    LDA J_T0
    CMP J_N2
    BCS EJ_A2D
    CLC
    ADC J_N1            ; merged index = n1 + j
    JSR EI_SETSCHP      ; EVEC -> merged EI_SCH slot at index n1+j
    LDY #15             ; copy all 16 bytes of the T2 record
EJ_A2C:
    LDA (J_SP),Y        ; (J_SP),Y = T2 schema record byte Y
    STA (EVEC),Y        ; (EVEC),Y = merged schema slot byte Y
    DEY
    BPL EJ_A2C          ; loop until Y wraps from 0 to $FF (BPL stops at -1)
    LDY #12             ; now adjust the offset field
    LDA (EVEC),Y        ; freshly copied T2 offset
    SEC
    SBC J_NB2           ; remove T2's own null bytes
    CLC
    ADC J_CN            ; add combined null bytes
    CLC                 ; clear carry again (ADC may have set it; stride check caught overflow)
    ADC J_D1            ; skip past T1's data block
    STA (EVEC),Y        ; write adjusted offset back
    LDA J_SP            ; advance J_SP by 16 bytes to next T2 record
    CLC
    ADC #16
    STA J_SP
    BCC EJ_A2N          ; no page cross
    INC J_SP+1
EJ_A2N:
    INC J_T0
    JMP EJ_A2
EJ_A2D:
    LDA J_CROSSF
    BNE EJ_A2X
    JMP EJ_ON           ; INNER/LEFT: resolve the ON column pair
EJ_A2X:
    JMP EJ_BATCH        ; CROSS JOIN has no ON clause; go straight to batch sizing

EJ_BADCOL:
    LDA #EM_BADCOL
    JMP EERR
EJ_BADJ2:
    LDA #EM_JOIN
    JMP EERR

EJ_ON:
    ; --- Validate and resolve the ON clause ---
    ; Parser stores ON as bytecode at PL_TABS+7 (code start offset in PL_CODE).
    ; Only "W_COL tok_a, W_COL tok_b, W_EQ, W_END" is accepted.
    LDX PL_TABS+7       ; ON code start index into PL_CODE
    LDA PL_CODE,X
    CMP #W_COL
    BNE EJ_BADJ2        ; first operand must be a column reference
    LDA PL_CODE+2,X
    CMP #W_COL
    BNE EJ_BADJ2        ; second operand must also be a column
    LDA PL_CODE+4,X
    CMP #W_EQ
    BNE EJ_BADJ2        ; operator must be equality
    LDA PL_CODE+5,X
    CMP #W_END
    BNE EJ_BADJ2        ; nothing else allowed in the ON expression
    LDA PL_CODE+3,X     ; token offset for the second (b) column
    PHA                 ; save b token; resolve a first (X still = code start)
    LDA PL_CODE+1,X     ; token offset for the first (a) column
    TAX
    JSR EI_FINDTOK      ; look up a in the merged schema -> A = merged column index
    STA J_T1            ; tentative: "a" column
    PLA
    TAX
    JSR EI_FINDTOK      ; look up b in the merged schema
    STA J_T2            ; tentative: "b" column
    LDA J_T1
    CMP #$FF
    BEQ EJ_BADCOL       ; a column not found in schema
    LDA J_T2
    CMP #$FF
    BEQ EJ_BADCOL       ; b column not found in schema
    ; Normalise: J_T1 must be the T1 column, J_T2 the T2 column.
    ; The parser does not enforce which side of '=' is from which table.
    LDA J_T1
    CMP J_N1            ; merged index < n1 means it is a T1 column
    BCC EJ_ORD          ; already in order
    LDX J_T2            ; swap: a was from T2, b from T1
    STA J_T2
    STX J_T1
EJ_ORD:
    LDA J_T1
    CMP J_N1
    BCS EJ_BADJ2        ; both columns from T2 (index >= n1 after swap)
    LDA J_T2
    CMP J_N1
    BCC EJ_BADJ2        ; both columns from T1 (index < n1)

    ; Recover raw row byte offsets from the merged offsets.
    ; Merged T2 offset = 1 + CN + D1 + raw_T2_data_offset.
    ; Raw T2 row offset = merged - CN - D1 + NB2  (re-adds T2's own null bytes).
    LDA J_T2
    JSR EI_SETSCHP      ; EVEC -> merged record for the T2 key column
    LDY #10
    LDA (EVEC),Y
    STA J_T3            ; save T2 key type (1=INT 2=REAL 3=CHAR) for type-match check
    LDY #12
    LDA (EVEC),Y        ; merged byte offset
    SEC
    SBC J_CN            ; undo combined null bytes
    SEC
    SBC J_D1            ; undo T1 data block
    CLC
    ADC J_NB2           ; add T2's own null bytes back
    STA J_K2OFF         ; byte offset of the T2 key within a raw T2 row
    LDA J_T2
    SEC
    SBC J_N1            ; null-bit index = T2 column index within T2 (0-based)
    STA J_KB2           ; used to check if the T2 key is NULL: bit J_KB2 of null map

    ; Merged T1 offset = 1 + CN + raw_T1_data_offset.
    ; Raw T1 row offset = merged - CN + NB1.
    LDA J_T1
    STA J_KB1           ; T1 null-bit index = T1 column index (0-based)
    JSR EI_SETSCHP      ; EVEC -> merged record for the T1 key column
    LDY #10
    LDA (EVEC),Y
    CMP J_T3            ; both ON columns must have the same type
    BEQ EJ_TYOK
    JMP EJ_BADJ2        ; type mismatch: reject the join
EJ_TYOK:
    CMP #3
    BEQ EJ_KCHAR
    LDY #11
    LDA (EVEC),Y        ; size field: INT=2, REAL=6
    JMP EJ_KSET
EJ_KCHAR:
    LDA #0              ; CHAR key: J_KSIZ=0 is a sentinel meaning "read len first"
                        ; actual bytes to compare = 1 (len) + len (chars), computed per row
EJ_KSET:
    STA J_KSIZ          ; key comparison size; 0 = CHAR (variable)
    LDY #12
    LDA (EVEC),Y        ; T1 merged offset
    SEC
    SBC J_CN            ; undo combined null bytes
    CLC
    ADC J_NB1           ; add T1's own null bytes back
    STA J_K1OFF         ; byte offset of the T1 key within a raw T1 row

    ; --- Compute batch byte counts: largest whole-row multiple that fits each buffer ---
    ; PLEN = largest N such that N*S1 < PRISZ; SLEN = same for S2/SECSZ.
EJ_BATCH:
    LDA J_S1            ; T1 stride
    LDX #>PRISZ         ; PRISZ / 256 (high byte of buffer size; both are page-multiples)
    JSR EJ_BLEN
    LDA J_T0
    STA J_PLEN          ; T1 batch byte count lo
    LDA J_T1
    STA J_PLEN+1        ; T1 batch byte count hi
    LDA J_S2            ; T2 stride
    LDX #>SECSZ
    JSR EJ_BLEN
    LDA J_T0
    STA J_SLEN          ; T2 batch byte count lo
    LDA J_T1
    STA J_SLEN+1
    RTS

; EJ_BLEN  Compute the largest multiple of a stride that fits in a buffer.
;   Input:  A = row stride (1-255), X = buffer size / 256 (buffer is page-aligned)
;   Output: J_T0/J_T1 (lo/hi) = byte count of rows that fit (< buffer size)
;   Clobbers: A, Y, J_T2, J_T3
EJ_BLEN:
    STA J_T2            ; save stride
    STX J_T3            ; save buffer size / 256
    LDA #0
    STA J_T0            ; accumulator lo
    STA J_T1            ; accumulator hi
EJ_BL1:
    LDA J_T0
    CLC
    ADC J_T2            ; add one stride (lo byte)
    TAY                 ; tentative new lo
    LDA J_T1
    ADC #0              ; carry into hi byte
    CMP J_T3            ; would the hi byte reach or exceed buffer size / 256?
    BCS EJ_BL2          ; yes: stop (would overflow the buffer)
    STA J_T1            ; accept: update hi
    STY J_T0            ; accept: update lo
    JMP EJ_BL1
EJ_BL2:
    RTS                 ; J_T0/J_T1 = largest safe batch size in bytes

; =============================================================================
; EJ_RUN  Block nested-loop join scan.
;   Called from EI_SELECT after T1 .DAT is open on IOCB #1 and SQLTEMP.DAT
;   is open for write.  PROJBUF is empty on entry.  Exits via ES_SCAN_EOF.
;
;   Outer loop: read T1 batch -> PRIBUF; J_PP walks rows, J_PE = end ptr.
;   Inner loop: (re)open T2 .DAT on IOCB #4; read T2 batch -> SECBUF;
;               J_SP walks rows, J_SE = end ptr.
;   Each live T1 x live T2 pair is key-compared; a match calls EJ_EMIT.
;   After T2 is exhausted for a batch, EJ_LEFTPASS handles unmatched T1 rows,
;   then the outer loop reads the next T1 batch.
;   On T1 EOF (zero bytes read): jump to ES_SCAN_EOF (ENGSELECT.ASM).
;
;   Clobbers: virtually everything; J_PP, J_SP, J_PE, J_SE updated throughout.
; =============================================================================
EJ_RUN:
EJ_OUTER:
    ; --- read up to PLEN bytes of T1 rows into PRIBUF ---
    LDA J_PLEN
    STA J_LENL
    LDA J_PLEN+1
    STA J_LENH
    LDX #CIOB1
    LDA #<PRIBUF
    LDY #>PRIBUF
    JSR EJ_READ         ; GET CHARS: reads up to PLEN bytes; actual count in ICBLL/ICBLH
    LDX #CIOB1
    LDA ICBLL,X         ; bytes actually transferred (lo)
    STA J_PE
    LDA ICBLH,X         ; bytes transferred (hi)
    STA J_PE+1
    ORA J_PE            ; test both bytes for zero
    BNE EJ_O_HAVE
    JMP ES_SCAN_EOF     ; zero bytes = T1 EOF: scan complete
EJ_O_HAVE:
    LDA J_PE+1
    CLC
    ADC #>PRIBUF        ; PRIBUF is page-aligned, so J_PE = PRIBUF + bytes read
    STA J_PE+1          ; J_PE now points one byte past the last T1 row read

    ; --- (re)open T2 .DAT on IOCB #4 for each new T1 batch ---
    LDA PL_TABS+4       ; T2 table name token
    LDY #<DATEXT
    LDX #>DATEXT
    JSR EFNAME          ; build "H1:T2NAME.DAT" in FNAME
    JSR EJ_OPEN4        ; open T2 for read on IOCB #4
    BPL EJ_INNER        ; N clear = opened OK
    JMP EJ_ERR          ; N set = CIO error

EJ_INNER:
    ; --- read next T2 batch into SECBUF ---
    LDA J_SLEN
    STA J_LENL
    LDA J_SLEN+1
    STA J_LENH
    LDX #CIOB4
    LDA #<SECBUF
    LDY #>SECBUF
    JSR EJ_READ         ; read up to SLEN bytes of T2 rows
    LDX #CIOB4
    LDA ICBLL,X
    STA J_SE
    LDA ICBLH,X
    STA J_SE+1
    ORA J_SE
    BNE EJ_I_HAVE
    JSR EJ_CLOS4        ; T2 EOF for this T1 batch: close T2
    JSR EJ_LEFTPASS     ; LEFT JOIN: emit T1 rows that never matched in this batch
    JMP EJ_OUTER        ; move to next T1 batch
EJ_I_HAVE:
    LDA J_SE+1
    CLC
    ADC #>SECBUF        ; convert bytes-read to end pointer (SECBUF + bytes)
    STA J_SE+1
    ; Reset J_PP to the start of PRIBUF for each new T2 batch
    LDA #<PRIBUF
    STA J_PP
    LDA #>PRIBUF
    STA J_PP+1

EJ_PLOOP:
    ; --- Walk T1 batch: compare current J_PP against T2 batch end J_PE ---
    ; 16-bit unsigned compare: if J_PP >= J_PE, this T1 batch is done vs this T2 batch.
    LDA J_PP+1
    CMP J_PE+1          ; compare high bytes first
    BCC EJ_P1           ; J_PP.hi < J_PE.hi: definitely less
    BNE EJ_PDONE        ; J_PP.hi > J_PE.hi: definitely done
    LDA J_PP            ; high bytes equal: compare low bytes
    CMP J_PE
    BCC EJ_P1           ; J_PP.lo < J_PE.lo: not done yet
EJ_PDONE:
    JMP EJ_INNER        ; this T1 batch exhausted vs current T2 batch: get next T2 batch
EJ_PSKIP:
    JMP EJ_PNEXT        ; jump target for branches that cannot reach EJ_PNEXT directly
EJ_P1:
    LDY #0
    LDA (J_PP),Y        ; status byte at start of T1 row: 1=live, 0=deleted, 2=live+matched
    BEQ EJ_PSKIP        ; deleted row: skip entirely
    LDA J_CROSSF
    BNE EJ_SSTART       ; CROSS JOIN: skip key check, compare with every T2 row
    ; Check if T1 key is NULL.  Null-bit layout: bit (J_KB1 AND 7) of byte (J_KB1/8 + 1).
    ; A NULL T1 key never matches any T2 row (but LEFT JOIN will still emit it via LEFTPASS).
    LDA J_KB1           ; column index (0-based) within T1
    LSR
    LSR
    LSR                 ; /8: byte index within null bitmap
    TAY
    INY                 ; +1: skip the status byte
    LDA (J_PP),Y        ; null-bitmap byte
    STA J_T0
    LDA J_KB1
    AND #7              ; bit position within that byte
    TAX
    LDA BITMASK,X       ; single-bit mask (1<<bit)
    AND J_T0            ; nonzero if the T1 key column is NULL
    BNE EJ_PSKIP        ; NULL key: skip (LEFTPASS handles the unmatched row for LEFT JOIN)
    ; Copy the T1 key into JKEY for comparison against each T2 row.
    ; INT/REAL: J_KSIZ bytes; CHAR: J_KSIZ=0 means read the length byte first.
    LDY J_K1OFF         ; Y = byte offset of the key within the T1 row
    LDA J_KSIZ
    BNE EJ_KLEN         ; nonzero = INT (2) or REAL (6): use J_KSIZ directly
    LDA (J_PP),Y        ; CHAR: read the length byte from the row
    CLC
    ADC #1              ; include the length byte itself in the copy count
EJ_KLEN:
    STA J_KLEN          ; total bytes to copy: 2, 6, or len+1
    LDX #0
EJ_KCOPY:
    LDA (J_PP),Y        ; copy key bytes from PRIBUF (T1 row) into JKEY
    STA JKEY,X
    INY
    INX
    CPX J_KLEN
    BNE EJ_KCOPY

EJ_SSTART:
    ; Reset J_SP to the start of SECBUF for each new T1 row
    LDA #<SECBUF
    STA J_SP
    LDA #>SECBUF
    STA J_SP+1
EJ_SLOOP:
    ; --- Walk T2 batch: 16-bit J_SP vs J_SE ---
    LDA J_SP+1
    CMP J_SE+1
    BCC EJ_S1
    BNE EJ_PNEXT        ; J_SP >= J_SE: T2 batch done for this T1 row
    LDA J_SP
    CMP J_SE
    BCS EJ_PNEXT
EJ_S1:
    LDY #0
    LDA (J_SP),Y        ; T2 row status byte
    CMP #1
    BNE EJ_SNEXT        ; deleted T2 row: skip
    LDA J_CROSSF
    BNE EJ_MATCH        ; CROSS JOIN: every live pair matches, no key compare
    ; Check T2 key for NULL (same bitmap extraction as T1 above)
    LDA J_KB2           ; T2 key column index within T2 (0-based)
    LSR
    LSR
    LSR                 ; byte index in T2 null bitmap
    TAY
    INY                 ; skip T2 status byte
    LDA (J_SP),Y
    STA J_T0
    LDA J_KB2
    AND #7
    TAX
    LDA BITMASK,X
    AND J_T0
    BNE EJ_SNEXT        ; T2 key is NULL: cannot match
    ; Byte-by-byte comparison of T2 key (at J_K2OFF) with the JKEY copy
    LDY J_K2OFF
    LDX #0
EJ_CMP:
    LDA (J_SP),Y        ; T2 key byte from SECBUF
    CMP JKEY,X          ; compare with T1 key byte in JKEY
    BNE EJ_SNEXT        ; mismatch: not a match
    INY
    INX
    CPX J_KLEN          ; compared all key bytes?
    BNE EJ_CMP
EJ_MATCH:
    ; Keys equal (or CROSS JOIN): mark the T1 row as "matched" in PRIBUF.
    ; Status 2 = live + matched at least once; prevents LEFTPASS from emitting it.
    LDY #0
    LDA #2
    STA (J_PP),Y        ; overwrite T1 status byte in PRIBUF (not in the .DAT file)
    JSR EJ_EMIT         ; build combined row in READBUF, apply WHERE, project it
EJ_SNEXT:
    ; Advance J_SP to the next T2 row
    LDA J_SP
    CLC
    ADC J_S2            ; J_S2 = T2 row stride
    STA J_SP
    BCC EJ_SLOOP        ; no page carry: continue
    INC J_SP+1
    JMP EJ_SLOOP

EJ_PNEXT:
    ; Advance J_PP to the next T1 row
    LDA J_PP
    CLC
    ADC J_S1            ; J_S1 = T1 row stride
    STA J_PP
    BCC EJ_PN1
    INC J_PP+1
EJ_PN1:
    JMP EJ_PLOOP

EJ_ERR:
    JSR EJ_CLOS4        ; close T2 (best-effort)
    JMP ES_ERR_CLOSE    ; close T1 (IOCB #1) and SQLTEMP.DAT; report the CIO error

; =============================================================================
; EJ_LEFTPASS
;   LEFT JOIN only: after all T2 rows are processed for the current T1 batch,
;   scan the batch for T1 rows that never matched (status still 1, not 2).
;   Each such row is emitted with T2 columns set to NULL (J_NULL2 nonzero).
;   WHERE still applies -- e.g. "WHERE b.Y IS NULL" selects these rows.
;
;   Inputs:  J_LEFTF, PRIBUF, J_PP (reset internally), J_PE, J_S1
;   Outputs: matched rows projected via EJ_EMIT (with T2 all-NULL)
;   Clobbers: A, X, Y, J_PP, J_NULL2
; =============================================================================
EJ_LEFTPASS:
    LDA J_LEFTF
    BEQ EJ_LP_RTS       ; not a LEFT JOIN: nothing to do
    LDA #<PRIBUF        ; re-scan the whole T1 batch from the beginning
    STA J_PP
    LDA #>PRIBUF
    STA J_PP+1
EJ_LP_LOOP:
    LDA J_PP+1          ; 16-bit J_PP vs J_PE boundary check
    CMP J_PE+1
    BCC EJ_LP_ROW
    BNE EJ_LP_DONE
    LDA J_PP
    CMP J_PE
    BCS EJ_LP_DONE
EJ_LP_ROW:
    LDY #0
    LDA (J_PP),Y        ; T1 row status: 0=deleted, 1=live+unmatched, 2=live+matched
    CMP #1
    BNE EJ_LP_NEXT      ; skip deleted rows and rows already matched (status 2)
    INC J_NULL2         ; signal EJ_BUILD: fill T2 portion of combined row with NULL
    JSR EJ_EMIT
    LDA #0
    STA J_NULL2         ; reset flag for the next row
EJ_LP_NEXT:
    LDA J_PP
    CLC
    ADC J_S1
    STA J_PP
    BCC EJ_LP_LOOP
    INC J_PP+1
    JMP EJ_LP_LOOP
EJ_LP_DONE:
EJ_LP_RTS:
    RTS

; =============================================================================
; EJ_BUILD  Assemble the combined row into READBUF from J_PP (T1) and J_SP (T2).
; EJ_EMIT   Call EJ_BUILD, then apply WHERE, then project via ES_PROJECT.
;
;   J_NULL2 nonzero: LEFT JOIN unmatched row -- T2 portion is all-NULL ($00),
;   J_SP is not dereferenced.
;
;   Combined row layout in READBUF:
;     [0]        status = 1 (live)
;     [1..CN]    combined null bitmap (CN = J_CN bytes)
;     [1+CN ..]  T1 data bytes (J_D1 of them)
;     [1+CN+D1..] T2 data bytes (J_D2 of them, or zeros for LEFT unmatched)
;
;   Inputs:  J_PP, J_SP, J_NULL2, J_NB1/NB2, J_N1/N2, J_CN, J_S1/S2, J_D1
;   Outputs: READBUF filled; also used by ENGUPD for UPDATE..FROM
;   Clobbers: A, X, Y, J_T0, J_T1, J_T2
; =============================================================================
EJ_BUILD:
    LDA #1
    STA READBUF         ; status byte: 1 = live
    ; Zero the combined null bitmap READBUF[1..CN]
    LDX J_CN
    LDA #0
EJ_E0:
    STA READBUF,X       ; fill READBUF[CN], [CN-1], ... [1] with 0
    DEX
    BNE EJ_E0           ; DEX sets Z=1 when X wraps to 0 (stop after writing byte 1)
    ; Copy T1's null bitmap bytes into READBUF[1..NB1].
    ; T1 columns occupy bits 0..N1-1 of the combined bitmap; their bits are stored
    ; starting at bit 0, so the first NB1 null-bytes copy unchanged.
    LDX J_NB1
    LDY #1
EJ_E1:
    LDA (J_PP),Y        ; T1 null-bitmap byte Y (Y=1 for first byte)
    STA READBUF,Y
    INY
    DEX
    BNE EJ_E1
    ; Map T2 null bits into the combined bitmap.
    ; T2 column j (0-based within T2) maps to combined bit (N1+j).
    ; Bit (N1+j): byte index = (N1+j)/8, bit = (N1+j) AND 7.
    LDA #0
    STA J_T1            ; T2 column iterator j = 0..N2-1
EJ_E2:
    LDA J_T1
    CMP J_N2
    BCS EJ_E3           ; all T2 columns processed
    LDX J_NULL2
    BNE EJ_E2SET        ; LEFT unmatched: all T2 columns are NULL
    ; Read T2's null bit for column J_T1.  A still holds J_T1 from the LDA
    ; above (CMP and LDX do not change A).
    LSR
    LSR
    LSR                 ; byte index within T2 null bitmap
    TAY
    INY                 ; skip T2 status byte
    LDA (J_SP),Y        ; T2 null-bitmap byte
    STA J_T0
    LDA J_T1
    AND #7              ; bit position within that byte
    TAX
    LDA BITMASK,X       ; mask for that bit
    AND J_T0            ; nonzero if T2 column J_T1 is NULL
    BEQ EJ_E2N          ; not null: nothing to set in combined bitmap
EJ_E2SET:
    ; Set the combined null bit for column (N1 + J_T1)
    LDA J_T1
    CLC
    ADC J_N1            ; combined column index
    STA J_T2
    LSR
    LSR
    LSR                 ; byte index in READBUF null bitmap
    TAY
    LDA J_T2
    AND #7
    TAX
    LDA BITMASK,X       ; bit mask for the combined column
    ORA READBUF+1,Y     ; set the bit without disturbing others
    STA READBUF+1,Y
EJ_E2N:
    INC J_T1
    JMP EJ_E2
EJ_E3:
    ; Copy T1 data bytes: T1 row bytes [NB1+1 .. S1-1] -> READBUF[1+CN ..]
    LDA J_CN
    CLC
    ADC #1
    TAX                 ; X = READBUF write index
    LDY J_NB1
    INY                 ; Y = T1 read index (skip status + null bytes)
EJ_E4:
    CPY J_S1            ; past end of T1 row?
    BCS EJ_E5
    LDA (J_PP),Y
    STA READBUF,X
    INY
    INX
    JMP EJ_E4
EJ_E5:
    ; Copy T2 data bytes: T2 row bytes [NB2+1 .. S2-1] -> READBUF[1+CN+D1 ..]
    LDY J_NB2
    INY                 ; Y = T2 read index (skip T2 status + null bytes)
EJ_E6:
    CPY J_S2
    BCS EJ_BEND
    LDA J_NULL2
    BEQ EJ_E6R          ; normal T2 row: read from SECBUF
    LDA #0              ; LEFT unmatched: write zero (NULL placeholder)
    JMP EJ_E6S
EJ_E6R:
    LDA (J_SP),Y        ; T2 data byte from SECBUF
EJ_E6S:
    STA READBUF,X
    INY
    INX
    JMP EJ_E6
EJ_BEND:
    RTS                 ; EJ_BUILD done; READBUF holds the combined row

EJ_EMIT:
    JSR EJ_BUILD        ; fill READBUF with the combined row
EJ_E7:
    ; Apply WHERE predicate; carry set = row passes
    LDA PL_WHERE
    CMP #$FF
    BEQ EJ_E8           ; no WHERE clause: always passes
    JSR EW_PRED         ; evaluates WHERE on READBUF; C=1 passes, C=0 rejects
    BCC EJ_ERTS         ; row filtered out
EJ_E8:
    LDA AG_FOLD         ; nonzero = aggregate with no GROUP BY (count/sum/min/max)
    BEQ EJ_E8P
    JMP AG_ACCUM        ; fold this row into the accumulators (ENGGROUP.ASM)
EJ_E8P:
    ; Flush PROJBUF to SQLTEMP.DAT if one more projected row would overflow it.
    ; PROJBUF is 1024 bytes ($5A00-$5DFF); ES_PBUSED + ES_PSTRIDE >= $0400 triggers flush.
    LDA ES_PBUSED_L
    CLC
    ADC ES_PSTRIDE      ; tentative new fill count lo
    LDA ES_PBUSED_H
    ADC #0              ; carry into hi
    CMP #4              ; >= $0400 (1024 bytes)?
    BCC EJ_E9           ; not full: project directly
    JSR ES_FLUSH_PROJ   ; flush and reset PROJBUF; C=1 on write error
    BCC EJ_E9
    JMP EJ_ERR          ; write error: clean up and report
EJ_E9:
    JSR ES_PROJECT      ; project READBUF into PROJBUF (ENGSELECT.ASM)
EJ_ERTS:
    RTS

; =============================================================================
; Column-reference scoping.  Called by EI_FINDTOK (ENGUTIL.ASM) and
; ES_CALC_PSTRIDE (ENGSELECT.ASM) when resolving a column name in a SELECT
; list, WHERE, ON, or ORDER BY.
;
; The result is the range [EJ_CLO, EJ_CHI) of merged schema indices to search.
; For a bare name, the full range 0..ncol is used (T1 columns found first on
; duplicates).  For a qualified name (q.col), only the matching table's range.
; =============================================================================

; EJ_COLRANGE  X = offset of the first token record of a column reference.
;   If the tokens form "qualifier . name", set the search range for that table
;   and advance X to the name token.  For a bare "name", search all columns.
;   Returns: EJ_CLO/EJ_CHI = search range; X = name token; C=1 = bad qualifier.
EJ_COLRANGE:
    LDA TOKBUF+4,X      ; look at the token after the first name
    CMP #T_SYM
    BNE EJ_CR_ALL       ; not a symbol: bare column name, search all
    LDA TOKBUF+5,X      ; SUB byte of the symbol
    CMP #'.'
    BNE EJ_CR_ALL       ; not '.': bare name
    JSR EJ_QRANGE       ; qualified: resolve the qualifier to a table range
    BCS EJ_CR_RTS       ; unknown qualifier: carry set, return error
    TXA
    CLC
    ADC #8              ; advance X by 2 tokens (8 bytes) to the field-name token
    TAX
    CLC                 ; carry clear = success
EJ_CR_RTS:
    RTS
EJ_CR_ALL:
    LDA #0
    STA EJ_CLO          ; search from column 0
    LDA EI_SCH+3
    STA EJ_CHI          ; search to ncol (all merged columns)
    CLC
    RTS

; EJ_QRANGE  X = token offset of the qualifier identifier.
;   For a single-table statement: ignore the qualifier, search all columns.
;   For a join: match the qualifier against each table's alias then name.
;   Returns: EJ_CLO/EJ_CHI set; X preserved; C=1 if no table matched.
EJ_QRANGE:
    LDA #0              ; default: full range
    STA EJ_CLO
    LDA EI_SCH+3
    STA EJ_CHI
    LDA PL_NTAB
    CMP #2
    BCC EJ_Q_OK         ; single table: accept any qualifier (column search will verify)
    LDY PL_TABS+1       ; T1 alias token ($FF = no alias)
    JSR EJ_TQ
    BEQ EJ_Q_T1         ; qualifier matches T1 alias
    LDY PL_TABS+0       ; T1 name token
    JSR EJ_TQ
    BEQ EJ_Q_T1         ; qualifier matches T1 name
    LDY PL_TABS+5       ; T2 alias token
    JSR EJ_TQ
    BEQ EJ_Q_T2
    LDY PL_TABS+4       ; T2 name token
    JSR EJ_TQ
    BEQ EJ_Q_T2
    SEC                 ; qualifier did not match any table
    RTS
EJ_Q_T1:
    LDA J_N1            ; T1 columns are indices 0..N1-1
    STA EJ_CHI          ; restrict search to [0, N1)
    CLC
    RTS
EJ_Q_T2:
    LDA J_N1            ; T2 columns are indices N1..N1+N2-1
    STA EJ_CLO          ; restrict search to [N1, ncol)
EJ_Q_OK:
    CLC
    RTS

; EJ_TQ  Compare the text of token X with token Y (case-insensitive).
;   Y = $FF means "no token" (e.g. no alias): returns Z=0 (no match).
;   Returns Z=1 if texts are equal, Z=0 otherwise.  X preserved.
EJ_TQ:
    CPY #$FF
    BNE EJ_TOKEQ
    LDA #$FF            ; nonzero -> Z=0 (no match)
    RTS
EJ_TOKEQ:
    LDA TOKBUF+3,X      ; LEN of token X
    CMP TOKBUF+3,Y      ; LEN of token Y
    BNE EJ_TQ_NE        ; different lengths: cannot be equal
    STA J_Q0            ; character count to compare
    LDA TOKBUF+2,X
    STA J_Q1            ; 1-based START in INBUF for token X
    LDA TOKBUF+2,Y
    STA J_Q2            ; 1-based START in INBUF for token Y
EJ_TQ_LP:
    LDA J_Q0
    BEQ EJ_TQ_EQ        ; all characters matched
    LDY J_Q1
    LDA INBUF-1,Y       ; INBUF is 1-based: INBUF-1+START = INBUF[START-1]
    JSR TOUPPER
    STA J_Q3
    LDY J_Q2
    LDA INBUF-1,Y
    JSR TOUPPER
    CMP J_Q3
    BNE EJ_TQ_NE        ; character mismatch
    INC J_Q1
    INC J_Q2
    DEC J_Q0
    JMP EJ_TQ_LP
EJ_TQ_EQ:
    LDA #0              ; Z=1 (equal)
    RTS
EJ_TQ_NE:
    LDA #$FF            ; Z=0 (not equal)
    RTS

; =============================================================================
; IOCB helpers
; =============================================================================

; EJ_READ  Issue GET CHARS on IOCB X.
;   Inputs:  X = IOCB index (CIOB1 or CIOB4); A/Y = buffer lo/hi address;
;            J_LENL/J_LENH = maximum bytes to read.
;   Outputs: bytes actually transferred left in ICBLL/ICBLH of that IOCB
;            (0 at EOF or error).  Tail-calls CIOV.
EJ_READ:
    STA ICBAL,X         ; buffer address lo
    TYA
    STA ICBAH,X         ; buffer address hi
    LDA J_LENL
    STA ICBLL,X         ; requested byte count lo
    LDA J_LENH
    STA ICBLH,X         ; requested byte count hi
    LDA #C_GETC
    STA ICCOM,X         ; GET CHARS command
    JMP CIOV            ; execute; falls through to caller on return

; EJ_OPEN4  Open FNAME for sequential read on IOCB #4.
;   Inputs:  FNAME = "H1:TABLE.DAT\9B"
;   Returns: N=0 (CIO status positive) on success, N=1 on error.
EJ_OPEN4:
    LDX #CIOB4
    LDA #C_OPEN
    STA ICCOM,X
    LDA #<FNAME
    STA ICBAL,X
    LDA #>FNAME
    STA ICBAH,X
    LDA #4              ; ICAX1 = 4: open for read
    STA EJ_AX1,X        ; EJ_AX1 = $034A = ICAX1 base; X offsets to IOCB #4
    LDA #0
    STA EJ_AX2,X        ; ICAX2 = 0
    JMP CIOV

; EJ_CLOS4  Close IOCB #4 (harmless if already closed or never opened).
EJ_CLOS4:
    LDX #CIOB4
    LDA #C_CLOSE
    STA ICCOM,X
    JMP CIOV

; =============================================================================
; Data
; =============================================================================
ENGMSG7: dta c'BAD JOIN',0  ; error string for EM_JOIN (bad join form or ON clause)

; --- EJ_COLRANGE / EJ_QRANGE search range ---
EJ_CLO:  dta 0          ; merged column index to start searching from
EJ_CHI:  dta 0          ; merged column index to stop at (exclusive)

; --- per-table geometry set up by EJ_SETUP ---
J_N1:    dta 0          ; T1 column count (from EI_SCH[3])
J_N2:    dta 0          ; T2 column count (from EI_SCH2[3])
J_NB1:   dta 0          ; T1 null-bitmap bytes per row
J_NB2:   dta 0          ; T2 null-bitmap bytes per row
J_S1:    dta 0          ; T1 row stride (status + null + data)
J_S2:    dta 0          ; T2 row stride
J_D1:    dta 0          ; T1 data bytes per row (= S1 - 1 - NB1)
J_D2:    dta 0          ; T2 data bytes per row

; --- merged schema ---
J_CN:    dta 0          ; combined null-bitmap bytes = ceil((N1+N2)/8)

; --- ON clause key descriptors ---
J_K1OFF: dta 0          ; key byte offset within a raw T1 row
J_K2OFF: dta 0          ; key byte offset within a raw T2 row
J_KB1:   dta 0          ; T1 key column index (0-based within T1; indexes null bit)
J_KB2:   dta 0          ; T2 key column index (0-based within T2)
J_KSIZ:  dta 0          ; key comparison size: INT=2, REAL=6, CHAR=0 (variable)
J_KLEN:  dta 0          ; actual bytes to compare for the current T1 row

; --- join-type flags ---
J_LEFTF: dta 0          ; nonzero = LEFT JOIN (EJ_LEFTPASS emits unmatched rows)
J_CROSSF: dta 0         ; nonzero = CROSS JOIN (skip key compare, emit all pairs)
J_NULL2: dta 0          ; nonzero = build T1-only combined row with T2 columns NULL

; --- batch I/O sizes (computed by EJ_BLEN, in bytes) ---
J_PLEN:  dta 0,0        ; lo/hi: how many T1 bytes to read per batch
J_SLEN:  dta 0,0        ; lo/hi: how many T2 bytes to read per batch
J_LENL:  dta 0          ; EJ_READ: requested byte count lo
J_LENH:  dta 0          ; EJ_READ: requested byte count hi
