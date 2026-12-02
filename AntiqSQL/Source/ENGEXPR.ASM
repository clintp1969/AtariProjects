; =============================================================================
; ENGEXPR.ASM - SELECT-list expressions and aggregates as virtual columns.
; Lives in the $6100 load segment.
;
; Callers: PARSE.ASM (SX_ITEM, SX_AGG), ENGSELECT.ASM (EX_SETUP, EX_PROJ),
;          ENGUPD.ASM (EX_INFER for type checking).
;
; --- Parse phase (SX_ITEM / SX_AGG) ---
; Called from PARSE.ASM SELITEM for items that are not plain '*' or 'T.*'.
; An expression item (not an aggregate) is compiled by OREXPR into PL_CODE as:
;   [hdr_start][hdr_len][bytecode...][W_END]
; hdr_start and hdr_len are 1-based INBUF positions describing the column
; header text (alias if given with/without AS, otherwise the source text).
; A lone column with no alias collapses back to a plain KIND=0 entry
; (byte-copy fast path in ES_PROJECT).  Everything else uses KIND=$FD.
; Aggregate items (COUNT/SUM/AVG/MIN/MAX) use their keyword id as KIND.
;
; PL_COLS entry for a virtual item: [KIND, NAME_tok, EXTRA]
;   KIND=$FD expression, KIND=K_COUNT..K_MAX aggregate.
;   NAME_tok = first token of the item.
;   EXTRA = code header offset (index into PL_CODE of [hdr_start]).
;
; --- Setup phase (EX_SETUP) ---
; Called from ES_CALC_PSTRIDE (ENGSELECT.ASM) for each KIND=$FD or aggregate.
; Statically infers the result type and size using EX_INFER / EX_Type,
; then appends a virtual 16-byte column record to EI_SCH after the real ones:
;   [0-9] header text (space-padded, uppercased from the alias/source span)
;   [10]  type: 1=INT 2=REAL 3=CHAR
;   [11]  size in bytes (INT 2, REAL 6, CHAR width+1)
;   [12]  code header offset in PL_CODE
;   [13]  flags: $80=expression, $C0=aggregate
;   [14]  aggregate slot k  (aggregates only)
;   [15]  aggregate keyword id  (aggregates only)
; The virtual record is never written to disk; CREATE TABLE..AS SELECT
; builds plain records (flags=0) from them.
;
; --- Projection phase (EX_PROJ) ---
; Called from ES_PROJECT (ENGSELECT.ASM) once per result row.
; Evaluates the expression bytecode with EW_EVAL (ENGWHERE.ASM) on READBUF,
; then writes the typed result into the current PROJBUF slot.
; Returns C=1 if the result is NULL (caller sets the null bit).
; =============================================================================

; -----------------------------------------------------------------------------
; SX_ITEM  Parse one SELECT-list item that is not an aggregate keyword.
;   Called from PARSE.ASM SELITEM when the current token is not COUNT..MAX.
;   Handles: 'T.*' (table wildcard), and all expressions.
;   A lone column reference with no alias is collapsed to a plain KIND=0 item.
;   Returns normally; errors abort via PERR.
; -----------------------------------------------------------------------------
SX_ITEM:
    LDX PT
    LDA TOKBUF,X        ; type of the first token
    CMP #T_ID
    BNE SX_EXPR         ; not an identifier: go to expression path
    LDA TOKBUF+4,X      ; type of the next token (second record = +4)
    CMP #T_SYM
    BNE SX_EXPR
    LDA TOKBUF+5,X      ; SUB byte of the symbol: is it '.'?
    CMP #'.'
    BNE SX_EXPR
    LDA TOKBUF+8,X      ; type of the token after '.' (third record = +8)
    CMP #T_SYM
    BNE SX_EXPR
    LDA TOKBUF+9,X      ; SUB byte: is it '*'?
    CMP #'*'
    BNE SX_EXPR
    ; Token sequence is "ID . *": table wildcard T.*
    TXA
    CLC
    ADC #12             ; advance PT by 3 tokens (3 x 4 bytes) past "ID . *"
    STA PT
    LDA #$FE            ; KIND=$FE = table wildcard (EJ_COLRANGE / expansion in ENGINE)
    LDY #$FF            ; EXTRA=$FF (no size)
    JMP ADDCOL          ; X still = qualifier (the ID token); ADDCOL records it

SX_EXPR:
    ; Expression item: compile with OREXPR and remember header positions.
    LDA #$FD            ; KIND=$FD = expression (non-aggregate, non-wildcard)
    STA SX_KIND
    LDA PT
    STA SX_TOK          ; save first token for the ADDCOL call later
    LDA PL_CLEN
    STA SX_HDR          ; save PL_CODE offset where header bytes will go
    LDA #0
    JSR EMITW           ; placeholder for header start (1 byte at PL_CODE[SX_HDR])
    JSR EMITW           ; placeholder for header length  (1 byte at PL_CODE[SX_HDR+1])
    INC SX_BARE         ; allow COMPARE to accept a value with no operator (e.g. '1')
    JSR OREXPR          ; compile the expression into PL_CODE after the header
    DEC SX_BARE
    LDA #W_END
    JSR EMITW           ; terminate the expression bytecode

; SX_TAIL: shared ending for expressions and aggregates.
; Handles optional [AS] alias, computes the header text span, calls ADDCOL.
SX_TAIL:
    LDA PT
    SEC
    SBC #4              ; PT points just past the last consumed token; back up to it
    STA SX_LAST         ; token offset of the last token of the item (for span)
    LDA #K_AS
    JSR ACCKW           ; consume AS if present (carry set = was present)
    BCS SX_ALIAS        ; AS consumed: next token is the alias
    LDX PT
    LDA TOKBUF,X
    CMP #T_ID
    BEQ SX_ALIAS        ; bare alias token follows (no AS keyword)
    LDA SX_KIND
    CMP #$FD
    BNE SX_SPAN         ; aggregates always need a virtual column; no collapse
    ; No alias.  If the item is exactly a lone W_COL (5 bytes: hdr(2)+W_COL(1)+tok(1)+W_END(1)),
    ; collapse it back to a plain KIND=0 column (avoids overhead of EX_PROJ).
    LDX SX_HDR
    LDA PL_CODE+2,X     ; byte at SX_HDR+2 is the first opcode of the expression
    CMP #W_COL
    BNE SX_SPAN         ; not a single column: keep as expression
    LDA PL_CLEN
    SEC
    SBC SX_HDR
    CMP #5              ; hdr(2) + W_COL(1) + tok(1) + W_END(1) = exactly 5 bytes?
    BNE SX_SPAN
    LDA SX_HDR
    STA PL_CLEN         ; roll back PL_CLEN: discard the generated code
    LDX SX_TOK          ; NAME = first token of the item (the column reference)
    LDA #0              ; KIND=0: plain column copy
    LDY #$FF            ; EXTRA=$FF (no size/alias)
    JMP ADDCOL

SX_SPAN:
    ; Build the column header from the source text span (first token to last token).
    ; For string literals the quote chars are included by adjusting by 1 byte.
    LDX SX_TOK
    LDA TOKBUF+2,X      ; START of first token (1-based position in INBUF)
    LDY TOKBUF,X        ; type of first token
    CPY #T_STR
    BNE SX_S1
    SEC
    SBC #1              ; string: include the opening quote
SX_S1:
    STA SX_START        ; 1-based start of the header span
    LDX SX_LAST
    LDA TOKBUF+2,X
    CLC
    ADC TOKBUF+3,X      ; START + LEN = one past the end of the last token
    LDY TOKBUF,X        ; type of last token
    CPY #T_STR
    BNE SX_S2
    CLC
    ADC #1              ; string: include the closing quote
SX_S2:
    SEC
    SBC SX_START        ; A = header text length
    JMP SX_FILL

SX_ALIAS:
    JSR EXPID           ; consume the alias identifier; A = its token offset
    TAX
    LDA TOKBUF+2,X      ; alias START
    STA SX_START
    LDA TOKBUF+3,X      ; alias LEN

SX_FILL:
    ; Write the header start and length into the two placeholder bytes in PL_CODE.
    LDX SX_HDR
    STA PL_CODE+1,X     ; header length at PL_CODE[SX_HDR+1]
    LDA SX_START
    STA PL_CODE,X       ; header start at PL_CODE[SX_HDR]
    LDX SX_TOK          ; NAME = first token of the item
    LDA SX_KIND         ; KIND: $FD expression, or K_COUNT..K_MAX for aggregates
    LDY SX_HDR          ; EXTRA = offset of the header bytes in PL_CODE
    JMP ADDCOL

; -----------------------------------------------------------------------------
; SX_AGG  Parse an aggregate: AGG '(' ('*' | expr) ')' [[AS] alias].
;   A = aggregate keyword id on entry (K_COUNT, K_SUM, K_AVG, K_MIN, K_MAX).
;   Code: [hdr_start][hdr_len][argument bytecode][W_END]
;   COUNT(*) emits no argument: [hdr_start][hdr_len][W_END].
;   Falls through to SX_TAIL for the alias / ADDCOL.
; -----------------------------------------------------------------------------
SX_AGG:
    STA SX_KIND         ; save the aggregate kind (K_COUNT..K_MAX)
    LDA PT
    STA SX_TOK          ; header text starts at the keyword token
    JSR ADVANCE         ; consume the keyword
    LDA #'('
    JSR EXPSYM          ; expect '('
    LDA PL_CLEN
    STA SX_HDR          ; save PL_CODE offset for the two header placeholder bytes
    LDA #0
    JSR EMITW           ; placeholder: header start
    JSR EMITW           ; placeholder: header length
    LDA #'*'
    JSR ACCSYM          ; accept '*' if present (carry set = was '*')
    BCC SXA_EXPR        ; not '*': parse an expression argument
    LDA SX_KIND
    CMP #K_COUNT
    BEQ SXA_END         ; COUNT(*): no argument bytecode needed
    LDA #M_VALUE        ; SUM(*), AVG(*), etc. are parse errors
    JMP PERRM
SXA_EXPR:
    INC SX_BARE         ; allow operand-only expressions inside aggregates
    JSR OREXPR          ; compile the argument expression into PL_CODE
    DEC SX_BARE
SXA_END:
    LDA #W_END
    JSR EMITW           ; terminate argument bytecode
    LDA #')'
    JSR EXPSYM          ; expect closing ')'
    JMP SX_TAIL         ; optional alias + ADDCOL

; -----------------------------------------------------------------------------
; EX_SETUP  Hook called by ES_CALC_PSTRIDE (ENGSELECT.ASM) for each virtual
;   column (KIND=$FD expression or KIND=K_COUNT..K_MAX aggregate).
;   X = ECIDX*3 (index into PL_COLS 3-byte entries).
;
;   Builds a 16-byte virtual column record in EI_SCH at index (ncol + EX_NV),
;   adds the column to COLBUF and ES_PSTRIDE, and bumps ES_RCOL.
;
;   Virtual record layout (written here):
;     [0-9]  column header (uppercased, non-space chars from alias/span, space-padded)
;     [10]   schema type: 1=INT 2=REAL 3=CHAR
;     [11]   size in bytes
;     [12]   PL_CODE offset of the [hdr_start] bytes (for display)
;     [13]   flags: $80=expression, $C0=aggregate
;     [14]   aggregate slot k  (AG_REG fills this for aggregates)
;     [15]   aggregate keyword id  (AG_REG fills this)
;
;   Inputs:  PL_COLS[X] = KIND, PL_COLS[X+2] = EXTRA (header code offset)
;   Outputs: EI_SCH extended by one record; COLBUF[ES_RCOL] = EX_VIDX;
;            ES_PSTRIDE += EX_S; ES_RCOL++; EX_NV++
;   Clobbers: A, X, Y, EVEC, EX_KIND, EX_FLAG, EX_VIDX, EX_HDR, EX_T, EX_S
; -----------------------------------------------------------------------------
EX_SETUP:
    LDA PL_COLS,X
    STA EX_KIND         ; save KIND ($FD or K_COUNT..K_MAX)
    LDA PL_COLS+2,X
    STA EX_HDR          ; save EXTRA = PL_CODE offset of [hdr_start]
    LDA EI_SCH+3        ; real column count from schema header
    CLC
    ADC EX_NV           ; EX_VIDX = ncol + virtual columns built so far
    STA EX_VIDX
    INC EX_NV           ; one more virtual column built
    JSR EX_TYPE         ; determine EX_T (stack type), EX_S (size), EX_FLAG
    LDA EX_VIDX
    JSR EI_SETSCHP      ; EVEC -> virtual column slot in EI_SCH
    ; Space-fill the name field [0-9]
    LDY #9
    LDA #' '
EXS_SP:
    STA (EVEC),Y
    DEY
    BPL EXS_SP          ; BPL stops after Y=0 completes; Y wraps to $FF
    ; Copy up to 10 non-space chars from the header span in INBUF, uppercased
    LDX EX_HDR
    LDA PL_CODE,X       ; hdr_start: 1-based start position in INBUF
    STA EX_P
    LDA PL_CODE+1,X     ; hdr_len: character count
    STA EX_L
    LDY #0              ; Y = destination index in name field [0..9]
EXS_NM:
    LDA EX_L
    BEQ EXS_NMD         ; no more source chars
    CPY #10
    BCS EXS_NMD         ; name field full
    LDX EX_P
    LDA INBUF-1,X       ; INBUF is 1-based: INBUF-1+EX_P = character at EX_P
    INC EX_P
    DEC EX_L
    CMP #' '
    BEQ EXS_NM          ; skip spaces in the source text
    JSR TOUPPER
    STA (EVEC),Y        ; write to name field
    INY
    JMP EXS_NM
EXS_NMD:
    ; Fill in the type, size, header offset, and flags fields
    LDX EX_T
    LDA EX_RTYP,X       ; convert stack type (0=NULL,1=INT,2=CHAR,3=REAL) to schema type
    LDY #10
    STA (EVEC),Y        ; [10] schema type (1=INT, 2=REAL, 3=CHAR)
    LDA EX_S
    INY
    STA (EVEC),Y        ; [11] byte size
    LDA EX_HDR
    INY
    STA (EVEC),Y        ; [12] PL_CODE offset of header bytes (used by display code)
    LDA EX_FLAG
    INY
    STA (EVEC),Y        ; [13] $80=expression, $C0=aggregate
    JSR AG_REG          ; aggregates: writes [14]=slot, [15]=kind; inits accumulator
    ; Add this virtual column to the projected column map
    LDX ES_RCOL
    LDA EX_VIDX
    STA COLBUF,X        ; COLBUF[ES_RCOL] = schema index of this virtual column
    LDA ES_PSTRIDE
    CLC
    ADC EX_S
    STA ES_PSTRIDE      ; projected row stride grows by the column's byte size
    INC ES_RCOL         ; one more projected column
    RTS

; EX_TYPE  Determine the result type for the item (EX_KIND, EX_HDR).
;   Sets EX_T (EWT_* stack type), EX_S (byte size), EX_FLAG ($80 or $C0).
;   Rules: KIND=$FD -> infer from bytecode; COUNT -> INT; SUM/AVG -> REAL;
;          MIN/MAX -> infer from argument bytecode.
EX_TYPE:
    LDA #$80            ; default flag: virtual expression column
    STA EX_FLAG
    LDA EX_KIND
    CMP #$FD
    BEQ EXT_INFER       ; expression: infer type from bytecode
    LDA #$C0            ; aggregate: both virtual and aggregate bits set
    STA EX_FLAG
    LDA EX_KIND
    CMP #K_COUNT
    BEQ EXT_INT         ; COUNT: always INT
    CMP #K_COUNT+3      ; K_MIN = K_COUNT+3, K_MAX = K_COUNT+4
    BCS EXT_INFER       ; MIN, MAX: infer from argument bytecode
    LDA #EWT_REAL       ; SUM (K_COUNT+1), AVG (K_COUNT+2): always REAL
    STA EX_T
    LDA #6
    STA EX_S
    RTS
EXT_INT:
    LDA #EWT_INT
    STA EX_T
    LDA #2
    STA EX_S
    RTS
EXT_INFER:
    LDA EX_HDR
    CLC
    ADC #2              ; skip the two header bytes to reach the expression bytecode
    JMP EX_INFER        ; sets EX_T and EX_S from bytecode; returns via its own RTS

; Type conversion tables:
; Stack (EWT_*): 0=NULL, 1=INT, 2=CHAR, 3=REAL
; Schema:        1=INT,  2=REAL, 3=CHAR
EX_RTYP: dta 1,1,3,2    ; stack type -> schema type (NULL maps to INT as a default)
EX_ETYP: dta 0,1,3,2    ; schema type -> stack type (schema type 0 not valid)

; -----------------------------------------------------------------------------
; EX_INFER  Statically infer the type of an expression without evaluating it.
;   A = PL_CODE offset of the expression bytecode (past the two header bytes).
;   Simulates the evaluator's stack using EX_TS (type) and EX_SS (size) arrays.
;
;   Type rules (mirror the evaluator EW_EVAL in ENGWHERE.ASM):
;     W_COL -> schema type of the column
;     W_NUM -> INT if no '.' in the literal, else REAL
;     W_STR -> CHAR, size = length+1 (len byte + chars)
;     W_NULL -> INT (NULL can be compared to any type at eval time)
;     W_NEG  -> keeps the operand's type (CHAR -> INT)
;     W_ISNULL, W_NOT, comparisons, AND, OR, LIKE -> INT
;     W_ADD..W_DIV -> REAL if either operand is REAL, else INT
;     W_FN -> dispatched to EXI_FN in ENGFUNC.ASM
;
;   Outputs: EX_T = EWT_* stack type, EX_S = byte size.
;   Clobbers: A, X, Y, EX_PC, EX_SP, EX_TS[], EX_SS[], EX_P, EX_L
; -----------------------------------------------------------------------------
EX_INFER:
    STA EX_PC           ; bytecode program counter (index into PL_CODE)
    LDA #0
    STA EX_SP           ; inference stack pointer (number of items on the stack)
EXI_LP:
    LDX EX_PC
    LDA PL_CODE,X       ; fetch next opcode
    INC EX_PC
    CMP #W_END
    BNE EXI_D1
    JMP EXI_DONE        ; expression ended: result is top-of-stack
EXI_D1:
    CMP #W_COL
    BNE EXI_D2
    JMP EXI_COL         ; W_COL: push column's type
EXI_D2:
    CMP #W_NUM
    BNE EXI_D3
    JMP EXI_NUM         ; W_NUM: scan literal for '.' to decide INT vs REAL
EXI_D3:
    CMP #W_STR
    BNE EXI_D4
    JMP EXI_STR         ; W_STR: push CHAR with size = token length + 1
EXI_D4:
    CMP #W_NULL
    BEQ EXI_PINT        ; W_NULL: treat as INT for type purposes
    CMP #W_NEG
    BNE EXI_D5
    JMP EXI_NEG         ; W_NEG: keep type except CHAR -> INT
EXI_D5:
    CMP #W_ISNULL
    BEQ EXI_UN          ; W_ISNULL: unary, result is INT
    CMP #W_NOT
    BEQ EXI_UN          ; W_NOT: unary logical, result is INT
    CMP #W_FN
    BNE EXI_D6
    JMP EXI_FN          ; function call: EXI_FN in ENGFUNC.ASM handles it
EXI_D6:
    CMP #W_ADD
    BCC EXI_BIN         ; W_EQ..W_OR (opcodes 4-14, all < W_ADD=15): binary, result INT
    ; W_ADD, W_SUB, W_MUL, W_DIV: result is REAL if either operand is REAL, else INT
    DEC EX_SP
    LDX EX_SP
    LDA EX_TS,X         ; type of top operand (B)
    DEC EX_SP
    LDX EX_SP
    CMP #EWT_REAL
    BEQ EXI_PREAL       ; B is REAL -> result is REAL
    LDA EX_TS,X         ; type of second operand (A)
    CMP #EWT_REAL
    BEQ EXI_PREAL       ; A is REAL -> result is REAL
    BNE EXI_PINT        ; both INT -> result is INT (BNE always taken; A != EWT_REAL)
EXI_BIN:
    DEC EX_SP           ; binary comparison/logical: pop both operands
EXI_UN:
    DEC EX_SP           ; pop one operand (also reached from EXI_BIN)
    JMP EXI_PINT        ; comparison / logical result is always INT
EXI_PREAL:
    LDA #EWT_REAL
    LDY #6
    JMP EXI_PUSH
EXI_PINT:
    LDA #EWT_INT
    LDY #2
EXI_PUSH:
    LDX EX_SP           ; push type A and size Y onto the inference stack
    STA EX_TS,X
    TYA
    STA EX_SS,X
    INC EX_SP
    JMP EXI_LP
EXI_NEG:
    LDX EX_SP           ; look at top of stack without popping
    LDA EX_TS-1,X
    CMP #EWT_CHAR
    BEQ EXI_NCH
    JMP EXI_LP          ; INT or REAL: unary minus keeps type, no stack change
EXI_NCH:
    DEC EX_SP           ; CHAR negated: pop CHAR, push INT (makes no semantic sense
    JMP EXI_PINT        ; but INT is the safest fallback)
EXI_DONE:
    LDX EX_SP           ; top of stack = result
    LDA EX_TS-1,X       ; EX_SP is 1-based count; EX_TS-1,X addresses the top entry
    STA EX_T
    LDA EX_SS-1,X
    STA EX_S
    RTS
EXI_COL:
    LDA PL_CODE+1,X     ; X = current opcode offset; token byte follows
    INC EX_PC           ; consume the token argument byte
    TAX
    JSR EI_FINDTOK      ; look up the column in the schema; EVEC -> record
    CMP #$FF
    BNE EXI_COK
    LDA #EM_BADCOL      ; column not found (should not happen if parser was correct)
    JMP EERR
EXI_COK:
    LDY #11
    LDA (EVEC),Y        ; schema record [11] = byte size
    TAY
    STY EX_P            ; save size
    LDY #10
    LDA (EVEC),Y        ; schema record [10] = schema type (1=INT 2=REAL 3=CHAR)
    TAX
    LDA EX_ETYP,X       ; convert to stack type
    LDY EX_P            ; restore size
    JMP EXI_PUSH
EXI_STR:
    LDA PL_CODE+1,X     ; X = opcode offset; consume token argument
    INC EX_PC
    TAX
    LDY TOKBUF+3,X      ; LEN of string token (number of characters between quotes)
    INY                 ; add 1 for the length byte in CHAR storage
    LDA #EWT_CHAR
    JMP EXI_PUSH
EXI_NUM:
    LDA PL_CODE+1,X     ; consume token argument byte
    INC EX_PC
    TAX
    LDA TOKBUF+3,X      ; LEN of number token
    STA EX_L
    LDY TOKBUF+2,X      ; START (1-based position in INBUF)
EXI_DOT:
    LDA EX_L
    BEQ EXI_NINT        ; exhausted all digits: no dot found -> INT
    LDA INBUF-1,Y       ; INBUF-1+START = character at position START
    CMP #'.'
    BEQ EXI_NREAL       ; found a dot: REAL
    INY
    DEC EX_L
    JMP EXI_DOT
EXI_NINT:
    JMP EXI_PINT
EXI_NREAL:
    JMP EXI_PREAL

; -----------------------------------------------------------------------------
; EX_PROJ  Per-row projection for a virtual column.
;   Called from ES_PROJECT (ENGSELECT.ASM) for each virtual column in COLBUF.
;   EVEC -> the virtual column record in EI_SCH; EI_SZ = byte offset to write
;   within the current projected row at ES_PROJP.
;
;   For aggregates (flag bit 6 set): delegates to AG_PROJ (ENGGROUP.ASM) which
;   writes the accumulated value.
;   For expressions: runs EW_EVAL on the bytecode compiled into PL_CODE, then
;   writes the typed result into the projected row.
;
;   Returns: C=0 and result written on success; C=1 if result is NULL
;   (caller in ES_PROJECT sets the null bit in the projected row).
;   Preserves EVEC and EI_SZ (saves/restores them around EW_EVAL).
;   Clobbers: A, X, Y, EX_RT, EX_S, EX_PC, EX_EV, EX_SZ, EX_L, EX_D, EX_I
; -----------------------------------------------------------------------------
EX_PROJ:
    LDY #13
    LDA (EVEC),Y        ; flag byte: bit 6 = aggregate
    AND #$40
    BEQ EXP_EXPR
    JMP AG_PROJ         ; aggregate: write accumulated value (ENGGROUP.ASM)
EXP_EXPR:
    ; Read type, size, and bytecode offset from the virtual column record
    LDY #10
    LDA (EVEC),Y
    STA EX_RT           ; schema type of the result column (1=INT 2=REAL 3=CHAR)
    INY
    LDA (EVEC),Y        ; [11] = byte size
    STA EX_S
    INY
    LDA (EVEC),Y        ; [12] = PL_CODE offset of the header bytes
    CLC
    ADC #2              ; skip hdr_start and hdr_len -> bytecode starts here
    STA EX_PC
    ; Save EVEC and EI_SZ before EW_EVAL (which may clobber them via CIOV etc.)
    LDA EVEC
    STA EX_EV
    LDA EVEC+1
    STA EX_EV+1
    LDA EI_SZ
    STA EX_SZ
    LDA EX_PC
    JSR EW_EVAL         ; evaluate the expression; result left in EWSTK slot 0
    ; Restore EVEC and EI_SZ after the evaluator
    LDA EX_EV
    STA EVEC
    LDA EX_EV+1
    STA EVEC+1
    LDA EX_SZ
    STA EI_SZ
    ; Check the result type
    LDA EWSTK           ; EWSTK[0] = result type (EWT_NULL/INT/CHAR/REAL)
    BEQ EXP_NULL        ; NULL result: tell caller to set the null bit
    LDX EX_RT           ; expected schema type
    CMP EX_ETYP,X       ; compare actual stack type with expected stack type
    BEQ EXP_TOK         ; types match: write the value
    CMP #EWT_INT        ; INT result into a REAL column?
    BNE EXP_NULL        ; other mismatches produce NULL
    LDA EX_ETYP,X
    CMP #EWT_REAL
    BNE EXP_NULL        ; confirm target really is REAL
    LDX #0
    JSR EW_I2R          ; promote INT to REAL in EWSTK slot 0 (ENGREAL.ASM)
    LDA #EWT_REAL
EXP_TOK:
    CMP #EWT_CHAR
    BEQ EXP_CHR
    ; INT (2 bytes) or REAL (6 bytes): copy from EWSTK+1 into the projected row
    LDX #0
    LDY EI_SZ           ; Y = write offset in the projected row
EXP_CP:
    LDA EWSTK+1,X       ; value bytes start at EWSTK+1 (slot 0 value)
    STA (ES_PROJP),Y    ; ES_PROJP points to the current projected row in PROJBUF
    INX
    INY
    CPX EX_S
    BNE EXP_CP
    CLC
    RTS
EXP_NULL:
    SEC                 ; signal to caller: result is NULL; do not write data bytes
    RTS
EXP_CHR:
    ; CHAR result: write [len][chars...] with len = min(actual_len, column_width-1).
    ; EWSTK+1/+2 = lo/hi pointer to the string data; EWSTK+3 = string length.
    LDA EWSTK+1
    STA $CB             ; store string pointer lo in ZP (EI_SRCP_L; free in engine phase)
    LDA EWSTK+2
    STA $CC             ; store string pointer hi in ZP (EI_SRCP_H)
    LDX EX_S
    DEX                 ; column storage width = size - 1 chars (1 byte used for len)
    TXA
    CMP EWSTK+3         ; is the actual string length smaller than the column width?
    BCC EXP_CL
    LDA EWSTK+3         ; string is shorter: use actual length
EXP_CL:
    STA EX_L            ; EX_L = number of characters to copy
    LDY EI_SZ
    STA (ES_PROJP),Y    ; write the length byte first
    INY
    STY EX_D            ; EX_D = current write offset (past the length byte)
    LDA #0
    STA EX_I            ; character index 0..EX_L-1
EXP_CC:
    LDA EX_I
    CMP EX_L
    BCS EXP_CD          ; all characters written
    TAY
    LDA ($CB),Y         ; read character EX_I from the string (($CB) = pointer to string)
    LDY EX_D
    STA (ES_PROJP),Y    ; write to projected row
    INC EX_D
    INC EX_I
    JMP EXP_CC
EXP_CD:
    CLC                 ; success: caller need not set null bit
    RTS

; --- data ---

; Parse-phase state (SX_ITEM / SX_AGG)
SX_TOK:  dta 0          ; token offset of the first token of the item
SX_LAST: dta 0          ; token offset of the last token (for the header span)
SX_HDR:  dta 0          ; PL_CODE offset where the two header placeholder bytes are
SX_START: dta 0         ; 1-based INBUF start of the header text
SX_BARE: dta 0          ; nonzero: COMPARE accepts a value without an operator
SX_KIND: dta 0          ; KIND for ADDCOL: $FD=expression, K_COUNT..K_MAX=aggregate

; Setup-phase state (EX_SETUP / EX_TYPE)
EX_KIND: dta 0          ; PL_COLS KIND of the item being set up
EX_FLAG: dta 0          ; virtual record flag byte: $80=expression, $C0=aggregate
EX_NV:   dta 0          ; number of virtual columns built for this SELECT so far
EX_VIDX: dta 0          ; merged schema index of the current virtual column
EX_HDR:  dta 0          ; PL_CODE offset of the header bytes for this item

; Type inference state (EX_INFER)
EX_T:    dta 0          ; inferred EWT_* stack type result
EX_S:    dta 0          ; inferred byte size result

; Projection state (EX_PROJ)
EX_RT:   dta 0          ; schema type of the column being projected (1=INT 2=REAL 3=CHAR)
EX_PC:   dta 0          ; bytecode PC (index into PL_CODE) for EX_INFER / EX_PROJ

; Shared scratch
EX_SP:   dta 0          ; EX_INFER: inference stack pointer
EX_P:    dta 0          ; EX_INFER: scan position; EX_SETUP: source char pointer
EX_L:    dta 0          ; EX_INFER: remaining chars; EXP_CHR: chars to copy
EX_I:    dta 0          ; EXP_CHR: character copy index
EX_D:    dta 0          ; EXP_CHR: destination offset in projected row
EX_SZ:   dta 0          ; saved EI_SZ across EW_EVAL call in EX_PROJ
EX_EV:   dta 0,0        ; saved EVEC (lo/hi) across EW_EVAL call in EX_PROJ
EX_TS:   dta 0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0   ; EX_INFER: type stack (up to 16 entries)
EX_SS:   dta 0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0   ; EX_INFER: size stack (parallel to EX_TS)
