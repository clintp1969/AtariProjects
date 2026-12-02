; =============================================================================
; ENGWHERE.ASM - WHERE / expression bytecode evaluator and operator handlers.
; Included by ENGINE.ASM in the main $2800 code segment, directly after
; ENGSELECT.ASM (which holds the opcode jump tables EWJT_LO / EWJT_HI and the
; shared static data).  ENGREAL.ASM (in the $6100 segment) adds REAL support.
;
; Evaluator model: postfix bytecode in PL_CODE, evaluated by EW_EVAL.
; See the WHERE Evaluator comment block at the end of ENGSELECT.ASM for the
; full opcode list, stack slot layout, type codes, and NULL semantics.
;
; Routines in this file (in order):
;   EW_PRED       -- evaluate a WHERE predicate; return carry result.
;   EW_EVAL       -- run postfix bytecode; leave one result on EWSTK.
;   EW_STK_X      -- X = EWSP * 8 (byte offset of the top/next stack slot).
;   EW_CMP2       -- pop top two slots; check both non-null; X=B, Y=A.
;   EW_OP_EQ/NE   -- equality operators (INT, CHAR, REAL).
;   EW_OP_LT/GE/GT/LE -- signed ordered comparisons.
;   EW_POP_T      -- pop top; return 0=false, 1=true, $FF=null.
;   EW_BOOL2      -- pop B and A as truth values into $CC/$CB.
;   EW_OP_AND/OR/NOT -- boolean operators (SQL three-valued logic).
;   EW_OP_ISNULL  -- IS NULL predicate.
;   EW_DO_NUM     -- push numeric literal from token (INT or REAL).
;   EW_DO_COL     -- push column value from READBUF.
;   EW_DO_STR     -- push string literal from token.
;   EW_STR_EQ     -- compare two CHAR slots for equality.
;   EW_STR_CMP    -- lexicographic compare of two CHAR slots.
;   EW_PUSH_NULL/TRUE/FALSE -- stack push helpers.
;   EW_INT2       -- pop top two; check both EWT_INT.
;   EW_PUSH_INT   -- push EI_LO/EI_HI as a new EWT_INT slot.
;   EW_OP_ADD/SUB/MUL/DIV/NEG -- arithmetic operators.
;   EW_MUL16      -- 16-bit multiply subroutine.
;   EW_OP_LIKE    -- LIKE pattern-match operator (% and _ wildcards).
;
; ZP and buffer use: see the WHERE Evaluator header in ENGSELECT.ASM.
; =============================================================================

; =============================================================================
; EW_PRED  Evaluate the WHERE predicate; decide whether the current row passes.
;
; Entry:  A = PL_WHERE (bytecode offset in PL_CODE).
;         READBUF holds the current source row.
; Exit:   carry set = row passes (predicate is true).
;         carry clear = row rejected (predicate is false OR NULL).
; Calls EW_EVAL, which leaves the result on EWSTK.
; NULL results are treated as false (carry clear) per SQL semantics.
; =============================================================================
EW_PRED:
    JSR EW_EVAL         ; run the bytecode; result is EWSTK[EWSP-1]
    DEC EWSP            ; pop the top slot
    LDA EWSP
    ASL
    ASL
    ASL                 ; EWSP * 8 = byte offset of the popped slot
    TAX
    LDA EWSTK,X         ; TYPE byte of the slot
    BNE EW_PRED_NN
    CLC                 ; TYPE = EWT_NULL: NULL predicate -> reject row
    RTS
EW_PRED_NN:
    LDA EWSTK+1,X       ; value lo byte: 0 = false, nonzero = true (INT semantics)
    BNE EW_PRED_TRUE
    CLC                 ; false (lo = 0 and type is INT): reject
    RTS
EW_PRED_TRUE:
    SEC                 ; true: row passes
    RTS

; =============================================================================
; EW_EVAL  Run postfix bytecode from PL_CODE[A]; leave the result on EWSTK.
;
; Entry:  A = starting index into PL_CODE (the bytecode stream).
; Exit:   EWSTK[0] holds the result; EWSP = 1.
;         (For EW_PRED, the caller pops the result and checks it.)
;
; Dispatch: each opcode handler ends with JMP EW_LOOP to fetch the next opcode.
; The jump is indirect: EVEC is set from EWJT_LO/EWJT_HI[opcode], then
; JMP (EVEC) dispatches.  W_END terminates the loop and returns.
; Unknown opcodes (>= EW_OPMAX) push NULL.
;
; Also resets the scalar-function string pool FN_PTOP (ENGFUNC.ASM) so that
; string results from UPPER/LOWER/etc. built in SPOOL are discarded per row.
; =============================================================================
EW_EVAL:
    STA EWPC            ; EWPC ($99) = bytecode program counter (index into PL_CODE)
    LDA #0
    STA EWSP            ; EWSP ($9A) = stack pointer; 0 = empty stack
    STA FN_PTOP         ; reset SPOOL top (ENGFUNC.ASM); string pool freed per evaluation
EW_LOOP:
    LDX EWPC
    LDA PL_CODE,X       ; fetch next opcode byte
    INC EWPC            ; advance PC past opcode (arg bytes, if any, are consumed by handlers)
    CMP #W_END          ; W_END = 0 terminates the bytecode stream
    BEQ EW_DONE
    CMP #EW_OPMAX       ; EW_OPMAX = 22; opcodes 0..21 are valid
    BCS EW_UNK          ; >= 22: unknown opcode -> push NULL
    TAY                 ; Y = opcode index for EWJT_LO/EWJT_HI lookup
    LDA EWJT_LO,Y
    STA EVEC
    LDA EWJT_HI,Y
    STA EVEC+1
    JMP (EVEC)          ; indirect dispatch: jumps to the handler; handler ends with JMP EW_LOOP
EW_UNK:
    JMP EW_PUSH_NULL    ; unknown opcode: push NULL and continue
EW_DONE:
    RTS

; =============================================================================
; EW_STK_X  Compute X = EWSP * 8: byte offset of the top/next slot in EWSTK.
; EWSTK = $5900; slot j starts at $5900 + j*8.
; Slot layout: [+0 TYPE][+1..+6 value bytes][+7 spare]
;   EWT_INT  (1): +1 = lo byte,  +2 = hi byte.
;   EWT_CHAR (2): +1 = ptr_lo,   +2 = ptr_hi,  +3 = length.
;   EWT_REAL (3): +1..+6 = 6-byte Atari BCD float (FR0 format).
; Called by push helpers and by comparison operators before they read operands.
; =============================================================================
EW_STK_X:
    LDA EWSP
    ASL                 ; EWSP * 2
    ASL                 ; EWSP * 4
    ASL                 ; EWSP * 8
    TAX                 ; X = byte offset of the EWSP slot in EWSTK
    RTS

; =============================================================================
; EW_CMP2  Pop B (top of stack) and A (second-from-top).
; Verifies both are non-NULL and have compatible types.
;
; Returns:
;   carry set  = OK; X = byte offset of B slot; Y = byte offset of A slot.
;   carry clear = one or both operands are NULL (or incompatible types).
;                 Caller should push NULL.
;
; Type check:
;   Same type (both INT, both CHAR, or both REAL): return C=1 immediately.
;   INT and REAL mix: call EW_PROMOTE (ENGREAL.ASM) to convert the INT slot
;     to REAL in place, then return C=1.
;   Any other mismatch (e.g. CHAR vs INT): return C=0 -> push NULL.
; =============================================================================
EW_CMP2:
    DEC EWSP
    LDA EWSP
    ASL
    ASL
    ASL
    TAX                 ; X = byte offset of B (top-of-stack) slot
    DEC EWSP
    LDA EWSP
    ASL
    ASL
    ASL
    TAY                 ; Y = byte offset of A (second-from-top) slot
    LDA EWSTK,X         ; B.type
    BNE EW_CMP2_B_OK
    CLC                 ; B is NULL -> result is NULL
    RTS
EW_CMP2_B_OK:
    LDA EWSTK,Y         ; A.type
    BNE EW_CMP2_OK
    CLC                 ; A is NULL -> result is NULL
    RTS
EW_CMP2_OK:
    LDA EWSTK,Y         ; A.type == B.type?
    CMP EWSTK,X
    BEQ EW_CMP2_TYPED   ; same type: return C=1
    JMP EW_PROMOTE      ; mixed INT/REAL: promote and return C=1; else C=0
EW_CMP2_TYPED:
    SEC                 ; both non-null and same type: proceed with comparison
    RTS

; --- Equality operators ---
; EW_CMP2 pops B (top) into X and A (second) into Y.  For INT we compare
; lo and hi bytes directly with CMP.  For CHAR and REAL we call EW_XEQ
; (ENGREAL.ASM dispatcher) which routes to EW_STR_EQ or EW_REAL_CMP.

EW_OP_EQ:
    JSR EW_CMP2         ; pop B (X) and A (Y); C=0 if either is NULL
    BCC EW_EQ_NULL
    LDA EWSTK,Y         ; type (EW_CMP2 guarantees A.type = B.type after EW_PROMOTE)
    CMP #EWT_INT
    BEQ EW_EQ_INT
    JSR EW_XEQ          ; CHAR -> EW_STR_EQ, REAL -> EW_REAL_CMP; Z=1 if equal
    BEQ EW_EQ_STR_MATCH
    JMP EW_PUSH_FALSE
EW_EQ_STR_MATCH:
    JMP EW_PUSH_TRUE
EW_EQ_INT:
    ; INT equality: both lo AND hi bytes must match
    LDA EWSTK+1,Y       ; A.lo
    CMP EWSTK+1,X       ; B.lo
    BNE EW_EQ_DIFF      ; lo differs -> not equal
    LDA EWSTK+2,Y       ; A.hi
    CMP EWSTK+2,X       ; B.hi
    BNE EW_EQ_DIFF
    JMP EW_PUSH_TRUE
EW_EQ_DIFF:
    JMP EW_PUSH_FALSE
EW_EQ_NULL:
    JMP EW_PUSH_NULL

EW_OP_NE:
    JSR EW_CMP2
    BCC EW_NE_NULL
    LDA EWSTK,Y
    CMP #EWT_INT
    BEQ EW_NE_INT
    JSR EW_XEQ          ; Z=1 if equal
    BEQ EW_NE_STR_SAME  ; equal -> NE is false
    JMP EW_PUSH_TRUE    ; different -> NE is true
EW_NE_STR_SAME:
    JMP EW_PUSH_FALSE
EW_NE_INT:
    LDA EWSTK+1,Y
    CMP EWSTK+1,X
    BNE EW_NE_DIFF      ; lo bytes differ -> not equal -> NE is true
    LDA EWSTK+2,Y
    CMP EWSTK+2,X
    BEQ EW_NE_SAME      ; both bytes equal -> values equal -> NE is false
EW_NE_DIFF:
    JMP EW_PUSH_TRUE
EW_NE_SAME:
    JMP EW_PUSH_FALSE
EW_NE_NULL:
    JMP EW_PUSH_NULL

; --- Ordered comparison operators ---
; Signed 16-bit compare uses A - B via SEC / SBC lo, SBC hi.
; The result of a signed comparison is in the N (negative) and V (overflow) flags:
;   A < B  <->  N XOR V = 1  (true if: no overflow and result negative,
;                               or overflow and result non-negative)
;   A >= B <->  N XOR V = 0
; The 6502 has no direct NXV test, so each case is handled with BVS/BPL or BVS/BMI.
; EW_XCMP (ENGREAL.ASM) handles CHAR (EW_STR_CMP) and REAL (EW_REAL_CMP),
; returning $FF (N=1) for A<B, 0 (Z=1) for A=B, 1 (N=0,Z=0) for A>B.

; EW_OP_LT  A < B
EW_OP_LT:
    JSR EW_CMP2
    BCC EW_LT_NULL
    LDA EWSTK,Y         ; type
    CMP #EWT_INT
    BEQ EW_LT_DO
    JSR EW_XCMP         ; CHAR/REAL: returns $FF (N=1) if A<B
    BMI EW_LT_YES
    JMP EW_PUSH_FALSE
EW_LT_DO:
    ; compute A - B (signed 16-bit): SBC lo then SBC hi
    LDA EWSTK+1,Y       ; A.lo
    SEC
    SBC EWSTK+1,X       ; - B.lo
    LDA EWSTK+2,Y       ; A.hi
    SBC EWSTK+2,X       ; - B.hi; N and V flags set after this
    BVS EW_LT_OVF
    BMI EW_LT_YES       ; V=0, N=1 -> A < B (normal case)
    JMP EW_PUSH_FALSE
EW_LT_OVF:
    BPL EW_LT_YES       ; V=1, N=0 -> A < B (overflow case)
    JMP EW_PUSH_FALSE
EW_LT_YES:
    JMP EW_PUSH_TRUE
EW_LT_NULL:
    JMP EW_PUSH_NULL

; EW_OP_GE  A >= B  (N XOR V = 0 after A - B)
EW_OP_GE:
    JSR EW_CMP2
    BCC EW_GE_NULL
    LDA EWSTK,Y
    CMP #EWT_INT
    BEQ EW_GE_DO
    JSR EW_XCMP         ; CHAR/REAL: N=0 means A>=B
    BPL EW_GE_YES
    JMP EW_PUSH_FALSE
EW_GE_DO:
    LDA EWSTK+1,Y
    SEC
    SBC EWSTK+1,X
    LDA EWSTK+2,Y
    SBC EWSTK+2,X
    BVS EW_GE_OVF
    BPL EW_GE_YES       ; V=0, N=0 -> A >= B
    JMP EW_PUSH_FALSE
EW_GE_OVF:
    BMI EW_GE_YES       ; V=1, N=1 -> A >= B
    JMP EW_PUSH_FALSE
EW_GE_YES:
    JMP EW_PUSH_TRUE
EW_GE_NULL:
    JMP EW_PUSH_NULL

; EW_OP_GT  A > B  <->  B < A: compute B - A and check N XOR V = 1
EW_OP_GT:
    JSR EW_CMP2
    BCC EW_GT_NULL
    LDA EWSTK,Y
    CMP #EWT_INT
    BEQ EW_GT_DO
    ; EW_XCMP returns 1 (N=0, Z=0) for A>B
    JSR EW_XCMP
    BEQ EW_GT_STRF      ; Z=1 -> A=B -> false
    BPL EW_GT_YES       ; N=0, Z=0 -> A>B -> true (N=1 means A<B -> false)
EW_GT_STRF:
    JMP EW_PUSH_FALSE
EW_GT_DO:
    ; compute B - A (note: X=B, Y=A here)
    LDA EWSTK+1,X       ; B.lo
    SEC
    SBC EWSTK+1,Y       ; - A.lo
    LDA EWSTK+2,X       ; B.hi
    SBC EWSTK+2,Y       ; - A.hi; N XOR V = 1 means B < A, i.e., A > B
    BVS EW_GT_OVF
    BMI EW_GT_YES       ; V=0, N=1 -> B < A -> A > B
    JMP EW_PUSH_FALSE
EW_GT_OVF:
    BPL EW_GT_YES       ; V=1, N=0 -> B < A -> A > B
    JMP EW_PUSH_FALSE
EW_GT_YES:
    JMP EW_PUSH_TRUE
EW_GT_NULL:
    JMP EW_PUSH_NULL

; EW_OP_LE  A <= B  <->  NOT (A > B): compute B - A and check N XOR V = 0
EW_OP_LE:
    JSR EW_CMP2
    BCC EW_LE_NULL
    LDA EWSTK,Y
    CMP #EWT_INT
    BEQ EW_LE_DO
    ; EW_XCMP: Z=1 (equal) or N=1 (A<B) -> A<=B; N=0,Z=0 (A>B) -> false
    JSR EW_XCMP
    BEQ EW_LE_YES
    BMI EW_LE_YES
    JMP EW_PUSH_FALSE
EW_LE_DO:
    ; compute B - A: N XOR V = 0 means B >= A, i.e., A <= B
    LDA EWSTK+1,X       ; B.lo
    SEC
    SBC EWSTK+1,Y       ; - A.lo
    LDA EWSTK+2,X       ; B.hi
    SBC EWSTK+2,Y
    BVS EW_LE_OVF
    BPL EW_LE_YES       ; V=0, N=0 -> B >= A -> A <= B
    JMP EW_PUSH_FALSE
EW_LE_OVF:
    BMI EW_LE_YES       ; V=1, N=1 -> B >= A -> A <= B
    JMP EW_PUSH_FALSE
EW_LE_YES:
    JMP EW_PUSH_TRUE
EW_LE_NULL:
    JMP EW_PUSH_NULL

; --- Boolean operators ---
; SQL three-valued logic: FALSE AND x = FALSE (even if x is NULL);
; TRUE OR x = TRUE (even if x is NULL); otherwise NULL propagates.
; An INT operand is true if nonzero (lo OR hi != 0).

; =============================================================================
; EW_POP_T  Pop the top stack slot and return its truth value.
; Returns A = 0 (false / INT 0), 1 (true / INT nonzero), $FF (NULL or non-INT).
; N and Z flags match A: N=1 for $FF (NULL), Z=1 for 0 (false).
; Trashes X.
; =============================================================================
EW_POP_T:
    DEC EWSP
    LDA EWSP
    ASL
    ASL
    ASL
    TAX                 ; X = byte offset of the popped slot
    LDA EWSTK,X         ; TYPE
    CMP #EWT_INT
    BNE EW_PT_NULL      ; not INT -> treat as NULL (EWT_NULL, EWT_CHAR, EWT_REAL)
    LDA EWSTK+1,X
    ORA EWSTK+2,X       ; OR lo and hi: nonzero iff the INT is nonzero
    BEQ EW_PT_RET       ; Z=1: false (A=0)
    LDA #1              ; true
EW_PT_RET:
    RTS
EW_PT_NULL:
    LDA #$FF            ; NULL (or unsupported type): N=1
    RTS

; =============================================================================
; EW_BOOL2  Pop B (top) and A (second); store truth values.
; $CC = truth(B), $CB = truth(A).  Uses EW_POP_T twice.
; Note: first pop = B (top of stack), second pop = A.
; $CB/$CC are free ZP scratch during WHERE evaluation (never live across calls).
; =============================================================================
EW_BOOL2:
    JSR EW_POP_T
    STA $CC             ; $CC = truth(B)
    JSR EW_POP_T
    STA $CB             ; $CB = truth(A)
    RTS

; EW_OP_AND  SQL AND with three-valued logic:
;   FALSE AND x = FALSE  (even if x is NULL: check for false before checking null)
;   TRUE AND FALSE = FALSE
;   NULL AND TRUE = NULL
;   TRUE AND TRUE = TRUE
EW_OP_AND:
    JSR EW_BOOL2
    LDA $CB             ; A's truth value
    BEQ EW_AND_F        ; A is false (0) -> AND is false regardless of B
    LDA $CC             ; B's truth value
    BEQ EW_AND_F        ; B is false -> AND is false
    LDA $CB
    BMI EW_AND_N        ; A is NULL ($FF) -> AND is NULL (B was checked for false above)
    LDA $CC
    BMI EW_AND_N        ; B is NULL -> AND is NULL
    JMP EW_PUSH_TRUE    ; both A and B are true (1)
EW_AND_F:
    JMP EW_PUSH_FALSE
EW_AND_N:
    JMP EW_PUSH_NULL

; EW_OP_OR   SQL OR with three-valued logic:
;   TRUE OR x = TRUE   (even if x is NULL)
;   FALSE OR TRUE = TRUE
;   NULL OR FALSE = NULL
;   FALSE OR FALSE = FALSE
EW_OP_OR:
    JSR EW_BOOL2
    LDA $CB
    CMP #1              ; A == 1 (true)?
    BEQ EW_OR_T         ; A is true -> OR is true regardless of B
    LDA $CC
    CMP #1              ; B == 1?
    BEQ EW_OR_T         ; B is true -> OR is true
    LDA $CB
    BMI EW_OR_N         ; A is NULL ($FF, N=1) -> OR is NULL (B was false or null)
    LDA $CC
    BMI EW_OR_N         ; B is NULL -> OR is NULL
    JMP EW_PUSH_FALSE   ; both A and B are false (0)
EW_OR_T:
    JMP EW_PUSH_TRUE
EW_OR_N:
    JMP EW_PUSH_NULL

; EW_OP_NOT  SQL NOT: NOT false=true, NOT true=false, NOT null=null.
EW_OP_NOT:
    JSR EW_POP_T        ; A = 0 (false), 1 (true), $FF (null)
    BMI EW_NOT_N        ; N=1: NULL
    BEQ EW_NOT_T        ; Z=1: false -> NOT false = true
    JMP EW_PUSH_FALSE   ; nonzero and not null: true -> NOT true = false
EW_NOT_T:
    JMP EW_PUSH_TRUE
EW_NOT_N:
    JMP EW_PUSH_NULL

; EW_OP_ISNULL  IS NULL predicate: true if the top operand is NULL, else false.
; This always produces a definite boolean (never NULL itself).
EW_OP_ISNULL:
    DEC EWSP            ; pop the top slot
    LDA EWSP
    ASL
    ASL
    ASL
    TAX                 ; X = byte offset of the popped slot
    LDA EWSTK,X         ; TYPE
    BNE EW_ISNN_NO
    JMP EW_PUSH_TRUE    ; TYPE = EWT_NULL -> IS NULL = true
EW_ISNN_NO:
    JMP EW_PUSH_FALSE   ; any non-null type -> IS NULL = false

; =============================================================================
; EW_DO_NUM  Push a numeric literal.  The token arg byte is a TOKBUF offset
; pointing to the literal's text in INBUF (via TOKBUF+2 = START, +3 = LEN).
;
; Prescan for '.' to decide INT vs REAL:
;   REAL (contains '.'): jump to EW_RLIT (ENGREAL.ASM) which calls AFP.
;   INT: parse decimal digits using EI_MUL10ADD (ENGINSERT.ASM); handle sign.
;
; EI_MUL10ADD trashes $CB/$CC.
; The ES_PBUSED ($93/$94) save/restore below is a leftover from when ES_PBUSED
; lived at $CB/$CC; now redundant but harmless (preserves them anyway).
; =============================================================================
EW_DO_NUM:
    LDX EWPC
    LDA PL_CODE,X
    INC EWPC
    TAX                 ; X = token offset in TOKBUF (byte index, not slot number)
    ; save ES_PBUSED across EI_MUL10ADD (which uses $CB/$CC as scratch)
    LDA ES_PBUSED_L
    PHA
    LDA ES_PBUSED_H
    PHA
    LDA TOKBUF+2,X      ; token START: 1-based offset into INBUF
    STA RST
    LDA TOKBUF+3,X      ; token LEN: character count
    STA RLN
    ; prescan the token text for a '.' decimal point
    LDA RST
    SEC
    SBC #1              ; convert 1-based START to 0-based INBUF index
    TAY                 ; Y = INBUF index
    LDA RLN
    BEQ EW_NUM_INT_OK   ; empty token: treat as 0
    TAX                 ; X = scan character count
EW_NUM_PRESCAN:
    LDA INBUF,Y
    CMP #'.'
    BEQ EW_NUM_REAL     ; '.' found: REAL literal
    INY
    DEX
    BNE EW_NUM_PRESCAN
EW_NUM_INT_OK:
    ; INT literal: parse decimal digits left-to-right; handle leading '-'
    LDA #0
    STA EI_LO           ; accumulator lo
    STA EI_HI           ; accumulator hi
    STA EI_SZ           ; sign flag: 0 = positive, 1 = negative
    LDA RST
    SEC
    SBC #1
    TAY                 ; Y = INBUF index (re-establish at token start)
    LDA RLN
    BEQ EW_NUM_LP       ; no chars (or empty after earlier empty check)
    LDA INBUF,Y
    CMP #'-'
    BNE EW_NUM_LP
    INC EI_SZ           ; leading '-' found: set negative flag
    INY                 ; skip the '-'
    DEC RLN
EW_NUM_LP:
    LDA RLN
    BEQ EW_NUM_DONE     ; Z=1: all digits processed
    LDA INBUF,Y
    SEC
    SBC #'0'            ; convert ASCII digit to 0-9
    JSR EI_MUL10ADD     ; EI_HI:EI_LO = EI_HI:EI_LO * 10 + digit
    INY
    DEC RLN
    JMP EW_NUM_LP
EW_NUM_DONE:
    PLA
    STA ES_PBUSED_H     ; restore ES_PBUSED
    PLA
    STA ES_PBUSED_L
    LDA EI_SZ
    BEQ EW_NUM_PUSH     ; Z=1: positive; skip negation
    ; negate: two's complement of EI_HI:EI_LO
    SEC
    LDA #0
    SBC EI_LO
    STA EI_LO
    LDA #0
    SBC EI_HI           ; carry from lo-byte negate propagates into hi-byte negate
    STA EI_HI
EW_NUM_PUSH:
    JSR EW_STK_X        ; X = byte offset of the next slot
    LDA #EWT_INT
    STA EWSTK,X
    LDA EI_LO
    STA EWSTK+1,X
    LDA EI_HI
    STA EWSTK+2,X
    INC EWSP
    JMP EW_LOOP
EW_NUM_REAL:
    PLA
    STA ES_PBUSED_H     ; restore ES_PBUSED before the AFP call
    PLA
    STA ES_PBUSED_L
    JMP EW_RLIT         ; tail-call to ENGREAL.ASM: AFP -> push REAL on stack

; =============================================================================
; EW_DO_COL  Push the value of a named column from READBUF.
;
; The arg byte from PL_CODE is a TOKBUF token offset for the column-name token.
;   Bare name "col":    tok offset -> T_ID token with the column name.
;   Qualified "T.col":  tok offset -> T_ID alias token; tok+4 = T_SYM '.';
;                       tok+8 = T_ID field name (EI_FINDTOK convention).
;
; EI_FINDTOK (ENGUTIL.ASM) resolves the name to a schema column index and sets
; EVEC -> the column record.  For joins it uses the qualifier to restrict the
; search to the correct table's column range (EJ_QRANGE).
;
; ENULL ($E9) must be saved across EI_FINDTOK because EI_NAMEEQ (called by
; EI_FINDTOK) uses $E9 as scratch.  ENULL is restored from the CPU stack.
;
; col.offset in the schema record includes the status byte at READBUF[0], so
; for a column at logical offset 0 within the data, col.offset = 1 + null_bytes.
; =============================================================================
EW_DO_COL:
    LDX EWPC
    LDA PL_CODE,X
    INC EWPC
    TAX                 ; X = token offset in TOKBUF
    LDA ENULL
    PHA                 ; save ENULL ($E9): EI_NAMEEQ trashes it
    JSR EI_FINDTOK      ; A = schema col index (0..ncol-1) or $FF if not found
    STA EI_HI           ; save result
    PLA
    STA ENULL           ; restore ENULL
    LDA EI_HI
    CMP #$FF
    BNE EW_CP_FOUND
    ; column not found: close files and report error (EERR never returns)
    JSR EF_CLOS         ; close source .DAT (IOCB #1)
    JSR LS_CLOS         ; close SQLTEMP.DAT (IOCB #3)
    LDA #EM_BADCOL      ; "COLUMN NOT FOUND"
    JMP EERR

EW_CP_FOUND:
    ; null check: test bit (j AND 7) of READBUF[1 + j>>3]
    ; The source null bitmap starts at READBUF[1]; for column j:
    ;   byte index = j >> 3, bit index = j AND 7.
    LDA EI_HI           ; schema col index j
    LSR
    LSR
    LSR                 ; A = j / 8 = byte index into null bitmap
    TAX
    LDA READBUF+1,X     ; null bitmap byte containing column j's bit
    STA EI_SZ           ; save it
    LDA EI_HI
    AND #7              ; bit position within that byte
    TAX
    LDA BITMASK,X       ; bit mask for column j
    AND EI_SZ           ; test: nonzero = this column is NULL in READBUF
    BNE EW_CP_NULL_ROW  ; null: push EWT_NULL
    ; not null: dispatch on col.type
    LDY #10
    LDA (EVEC),Y        ; col.type: 1=INT, 2=REAL, 3=CHAR
    CMP #1
    BEQ EW_CP_INT
    CMP #2
    BNE EW_CP_NREAL
    JMP EW_CP_REAL      ; REAL column handler in ENGREAL.ASM
EW_CP_NREAL:
    CMP #3
    BNE EW_CP_NULL_ROW  ; unexpected type -> push NULL
    JMP EW_CP_CHAR
EW_CP_INT:
    ; read 2-byte little-endian INT at READBUF[col.offset]
    LDY #12
    LDA (EVEC),Y        ; col.offset (includes status byte at READBUF[0])
    TAY                 ; Y = source byte offset in READBUF
    LDA READBUF,Y       ; INT lo
    STA EI_LO
    INY
    LDA READBUF,Y       ; INT hi
    STA EI_HI
    JSR EW_STK_X        ; X = next slot offset
    LDA #EWT_INT
    STA EWSTK,X
    LDA EI_LO
    STA EWSTK+1,X
    LDA EI_HI
    STA EWSTK+2,X
    INC EWSP
    JMP EW_LOOP
EW_CP_NULL_ROW:
    JMP EW_PUSH_NULL
EW_CP_CHAR:
    ; push EWT_CHAR slot: [type, ptr_lo, ptr_hi, len]
    ; CHAR field in READBUF: [len][chars...][padding], n+1 bytes at col.offset.
    ; The pointer points to the first character byte (past the length byte).
    ; READBUF = $5800 (page-aligned): ptr_hi = $58; ptr_lo = col.offset + 1.
    LDY #12
    LDA (EVEC),Y        ; col.offset (< $100 so no carry when adding 1)
    TAY                 ; Y = offset of the length byte
    LDA READBUF,Y       ; stored string length (0..n)
    STA EI_SZ
    INY                 ; Y now points to the first character
    STY EI_LO           ; ptr_lo = offset of first char (lo byte of pointer)
    LDA #>READBUF       ; ptr_hi = $58 (READBUF high byte)
    STA EI_HI
    JSR EW_STK_X
    LDA #EWT_CHAR
    STA EWSTK,X
    LDA EI_LO
    STA EWSTK+1,X       ; ptr_lo
    LDA EI_HI
    STA EWSTK+2,X       ; ptr_hi
    LDA EI_SZ
    STA EWSTK+3,X       ; length
    INC EWSP
    JMP EW_LOOP

; =============================================================================
; EW_DO_STR  Push a CHAR string literal onto EWSTK.
;
; The arg byte from PL_CODE is a TOKBUF token offset for the string token.
; The token's START (1-based byte offset in INBUF, quotes stripped) and LEN
; (character count, without quotes) come from TOKBUF+2,X and TOKBUF+3,X.
;
; INBUF = $5000 (page-aligned), so ptr_hi is always $50 and ptr_lo = START-1
; (the -1 converts START from 1-based to 0-based, which equals the lo byte of
; the pointer since the hi byte is $50).
;
; Stack slot: [EWT_CHAR, ptr_lo, ptr_hi, len, 0, 0, 0, 0]
; =============================================================================
EW_DO_STR:
    LDX EWPC
    LDA PL_CODE,X
    INC EWPC
    TAX                     ; X = token offset in TOKBUF
    LDA TOKBUF+2,X          ; START (1-based, quotes stripped)
    SEC
    SBC #1                  ; convert to 0-based = ptr_lo (since hi byte is $50)
    STA EI_LO               ; ptr_lo
    LDA TOKBUF+3,X          ; LEN (character count, without quote characters)
    STA EI_HI               ; save temporarily in EI_HI
    JSR EW_STK_X            ; X = byte offset of the next slot
    LDA #EWT_CHAR
    STA EWSTK,X
    LDA EI_LO
    STA EWSTK+1,X           ; ptr_lo
    LDA #>INBUF             ; ptr_hi = $50 (INBUF high byte; always constant)
    STA EWSTK+2,X
    LDA EI_HI               ; string length
    STA EWSTK+3,X
    INC EWSP
    JMP EW_LOOP

; =============================================================================
; EW_STR_EQ  Test two CHAR strings for equality.
; Called by EW_XEQ (ENGREAL.ASM dispatcher) for EW_OP_EQ/NE on CHAR operands.
;
; Entry: X = B slot byte offset, Y = A slot byte offset (in EWSTK).
; Returns: A=0, Z=1 if equal; A=$FF, Z=0 if not equal.
;
; Lengths must be equal (they are exact: from the length byte for columns, from
; the token's character count for literals).  If lengths differ: not equal.
; Otherwise compares len bytes using (EVEC),Y vs (EI_LO),Y (indirect indexed).
; Uses EVEC ($EC/$ED) = ptr_a, EI_LO/EI_HI ($A0/$A1) = ptr_b, EI_SZ = length.
; =============================================================================
EW_STR_EQ:
    LDA EWSTK+3,Y           ; len_a
    CMP EWSTK+3,X           ; len_b
    BNE EW_SE_NEQ           ; different lengths: cannot be equal
    STA EI_SZ               ; save common length for the loop
    LDA EWSTK+1,Y           ; ptr_a lo
    STA EVEC
    LDA EWSTK+2,Y           ; ptr_a hi
    STA EVEC+1
    LDA EWSTK+1,X           ; ptr_b lo
    STA EI_LO
    LDA EWSTK+2,X           ; ptr_b hi
    STA EI_HI
    LDY #0
EW_SE_LP:
    CPY EI_SZ               ; BCS exits when Y = len (all bytes matched)
    BCS EW_SE_EQ
    LDA (EVEC),Y            ; (zp),Y: read byte Y of string A
    CMP (EI_LO),Y           ; compare with byte Y of string B
    BNE EW_SE_NEQ           ; mismatch: not equal
    INY
    BNE EW_SE_LP            ; Y <= 255: BNE is always taken until CPY exits
EW_SE_EQ:
    LDA #0                  ; Z=1: equal
    RTS
EW_SE_NEQ:
    LDA #$FF                ; Z=0: not equal
    RTS

; =============================================================================
; EW_STR_CMP  Lexicographic compare of CHAR A (slot Y) vs CHAR B (slot X).
; Called by EW_XCMP (ENGREAL.ASM) for LT/GT/LE/GE on CHAR operands.
;
; Byte-wise unsigned comparison in ATASCII order (same as ASCII for A-Z, 0-9).
; If the first min(len_a, len_b) bytes are equal, the shorter string sorts first.
;
; Returns:
;   A = $FF (N=1)       A < B
;   A =  0  (Z=1)       A = B
;   A =  1  (N=0, Z=0)  A > B
;
; Uses: EVEC = ptr_a, EI_LO/EI_HI = ptr_b, EI_SZ = min(len_a, len_b).
;       $CB = len_a, $CC = len_b (free ZP scratch during WHERE evaluation).
; =============================================================================
EW_STR_CMP:
    LDA EWSTK+3,Y
    STA $CB                 ; len_a
    LDA EWSTK+3,X
    STA $CC                 ; len_b
    LDA EWSTK+1,Y           ; ptr_a lo
    STA EVEC
    LDA EWSTK+2,Y           ; ptr_a hi
    STA EVEC+1
    LDA EWSTK+1,X           ; ptr_b lo
    STA EI_LO
    LDA EWSTK+2,X           ; ptr_b hi
    STA EI_HI
    ; compute min(len_a, len_b) for the byte-wise loop
    LDA $CB
    CMP $CC                 ; CMP sets C: if len_a < len_b, BCC taken
    BCC EW_SC_MIN           ; len_a < len_b: use len_a
    LDA $CC                 ; len_a >= len_b: use len_b
EW_SC_MIN:
    STA EI_SZ               ; min(len_a, len_b)
    LDY #0
EW_SC_LP:
    CPY EI_SZ               ; BCS: Y = min_len -> common prefix exhausted
    BCS EW_SC_TIE
    LDA (EVEC),Y            ; A[Y]
    CMP (EI_LO),Y           ; compare with B[Y]; sets C: C=0 if A[Y] < B[Y]
    BNE EW_SC_DIFF
    INY
    BNE EW_SC_LP            ; always taken (len <= 255, exits via CPY)
EW_SC_DIFF:
    BCC EW_SC_LT            ; C=0: A[Y] < B[Y] (unsigned) -> A < B
    LDA #1                  ; A[Y] > B[Y] -> A > B
    RTS
EW_SC_TIE:
    ; common prefix is equal; the shorter string sorts before the longer
    LDA $CB
    CMP $CC
    BEQ EW_SC_EQ            ; same length -> equal
    BCC EW_SC_LT            ; len_a < len_b: A is a prefix of B -> A < B
    LDA #1                  ; len_a > len_b -> A > B
    RTS
EW_SC_EQ:
    LDA #0
    RTS
EW_SC_LT:
    LDA #$FF
    RTS

; --- stack push helpers ---
; Each pushes a value onto EWSTK, increments EWSP, and jumps back to EW_LOOP.
; These are the standard endings for all operator handlers.

EW_PUSH_NULL:
    JSR EW_STK_X            ; X = byte offset of the next slot
    LDA #EWT_NULL           ; TYPE = 0 (NULL)
    STA EWSTK,X
    INC EWSP
    JMP EW_LOOP

EW_PUSH_TRUE:
    JSR EW_STK_X
    LDA #EWT_INT            ; TYPE = 1 (INT)
    STA EWSTK,X
    LDA #1
    STA EWSTK+1,X           ; lo = 1 (nonzero = true)
    LDA #0
    STA EWSTK+2,X           ; hi = 0
    INC EWSP
    JMP EW_LOOP

EW_PUSH_FALSE:
    JSR EW_STK_X
    LDA #EWT_INT            ; TYPE = 1 (INT)
    STA EWSTK,X
    LDA #0
    STA EWSTK+1,X           ; lo = 0 (zero = false)
    STA EWSTK+2,X           ; hi = 0
    INC EWSP
    JMP EW_LOOP

; =============================================================================
; Arithmetic operators (W_ADD, W_SUB, W_MUL, W_DIV, W_NEG)
;
; All try the INT-only path first (EW_INT2).  If both operands are EWT_INT the
; computation is done in integer arithmetic and the result is pushed as EWT_INT.
; Otherwise EW_RARITH (ENGREAL.ASM) is called: it promotes INT operands to REAL
; and uses the FP ROM (FADD/FSUB/FMUL/FDIV) wrapped by EW_FPCALL.  Any NULL or
; CHAR operand gives NULL.
; =============================================================================

; =============================================================================
; EW_INT2  Pop B (top) into X and A (second) into Y; verify both are EWT_INT.
; Returns carry set = both INT (proceed); carry clear = not both INT (try REAL).
; =============================================================================
EW_INT2:
    DEC EWSP
    LDA EWSP
    ASL
    ASL
    ASL
    TAX                 ; X = byte offset of B slot (top)
    DEC EWSP
    LDA EWSP
    ASL
    ASL
    ASL
    TAY                 ; Y = byte offset of A slot (second)
    LDA EWSTK,X         ; B.type
    CMP #EWT_INT
    BNE EW_INT2_NO      ; B is not INT
    LDA EWSTK,Y         ; A.type
    CMP #EWT_INT
    BEQ EW_INT2_YES
EW_INT2_NO:
    CLC                 ; not both INT: fall through to EW_RARITH
    RTS
EW_INT2_YES:
    SEC                 ; both INT: proceed with integer arithmetic
    RTS

; =============================================================================
; EW_PUSH_INT  Push EI_LO/EI_HI as a new EWT_INT slot, then JMP EW_LOOP.
; Used by arithmetic operators after computing a result in EI_LO/EI_HI.
; =============================================================================
EW_PUSH_INT:
    JSR EW_STK_X
    LDA #EWT_INT
    STA EWSTK,X
    LDA EI_LO
    STA EWSTK+1,X
    LDA EI_HI
    STA EWSTK+2,X
    INC EWSP
    JMP EW_LOOP

; EW_OP_ADD  A + B: 16-bit addition (lo then hi with carry).
EW_OP_ADD:
    JSR EW_INT2
    BCC EW_ADD_NULL     ; not both INT -> try REAL via EW_RARITH
    CLC
    LDA EWSTK+1,Y       ; A.lo
    ADC EWSTK+1,X       ; + B.lo; carry out if overflow of lo byte
    STA EI_LO
    LDA EWSTK+2,Y       ; A.hi
    ADC EWSTK+2,X       ; + B.hi + carry (16-bit addition)
    STA EI_HI
    JMP EW_PUSH_INT
EW_ADD_NULL:
    LDA #0              ; op index 0 = FADD (ERA_OPL/OPH table in ENGREAL.ASM)
    JMP EW_RARITH

; EW_OP_SUB  A - B: 16-bit subtraction (lo then hi with borrow).
EW_OP_SUB:
    JSR EW_INT2
    BCC EW_SUB_NULL
    SEC
    LDA EWSTK+1,Y       ; A.lo
    SBC EWSTK+1,X       ; - B.lo; borrow (clear carry) if B.lo > A.lo
    STA EI_LO
    LDA EWSTK+2,Y       ; A.hi
    SBC EWSTK+2,X       ; - B.hi - borrow
    STA EI_HI
    JMP EW_PUSH_INT
EW_SUB_NULL:
    LDA #1              ; op index 1 = FSUB
    JMP EW_RARITH

; EW_OP_MUL  A * B: 16-bit multiply (low 16 bits; see EW_MUL16 for the algorithm).
EW_OP_MUL:
    JSR EW_INT2
    BCC EW_MUL_NULL
    JSR EW_MUL16        ; EI_LO/EI_HI = A * B (low 16 bits; correct for signed too)
    JMP EW_PUSH_INT
EW_MUL_NULL:
    LDA #2              ; op index 2 = FMUL
    JMP EW_RARITH

; =============================================================================
; EW_MUL16  16-bit multiply: EI_LO/EI_HI = EWSTK+1/+2,Y * EWSTK+1/+2,X
; Computes only the low 16 bits; the low 16 bits of a two's-complement product
; equal the signed result for signed 16-bit inputs (e.g. (-2)*3 = $FFFE = -2).
;
; Algorithm: shift-and-add (binary long multiply), 16 iterations.
;   For each bit of the multiplier (LSB first):
;     if the bit is 1: add the current multiplicand to the running result.
;     shift the multiplicand left by 1 (for the next bit position).
;
; Uses $CB/$CC (multiplicand), $D2/$D3 (multiplier) as ZP scratch.
; ES_PBUSED ($93/$94) save/restore is a leftover from when it lived at $CB/$CC;
; now redundant but harmless.
; =============================================================================
EW_MUL16:
    LDA ES_PBUSED_L
    PHA
    LDA ES_PBUSED_H
    PHA
    LDA EWSTK+1,Y       ; multiplicand lo (A operand)
    STA $CB
    LDA EWSTK+2,Y       ; multiplicand hi
    STA $CC
    LDA EWSTK+1,X       ; multiplier lo (B operand)
    STA $D2
    LDA EWSTK+2,X       ; multiplier hi
    STA $D3
    LDA #0
    STA EI_LO           ; result lo = 0
    STA EI_HI           ; result hi = 0
    LDX #16             ; 16 bit-pairs to process
EW_MUL_LP:
    ; shift multiplier right 1 bit; LSB enters carry
    LSR $D3
    ROR $D2             ; ROR shifts carry into MSB of $D2, LSB into carry
    BCC EW_MUL_SKIP     ; C=0: multiplier bit was 0; skip add
    ; multiplier bit = 1: result += current multiplicand
    CLC
    LDA EI_LO
    ADC $CB
    STA EI_LO
    LDA EI_HI
    ADC $CC             ; carry from lo-byte add propagates here
    STA EI_HI
EW_MUL_SKIP:
    ; shift multiplicand left 1 bit (double it for the next bit position)
    ASL $CB
    ROL $CC             ; ASL $CB shifts 0 into LSB, MSB into carry; ROL $CC uses that carry
    DEX
    BNE EW_MUL_LP      ; 16 iterations total
    PLA
    STA ES_PBUSED_H
    PLA
    STA ES_PBUSED_L
    RTS

; =============================================================================
; EW_OP_DIV  A / B  (op index 3 for EW_RARITH)
; Signed 16-bit divide, truncating toward zero (e.g. -7/2 = -3, 7/-2 = -3).
; Algorithm: unsigned long division on the absolute values, then negate if the
; two operands had opposite signs (XOR of the high bytes, bit 7).
; Division by zero -> NULL (SQL semantics: undefined result).
; EI_SZ bit 7 holds the sign of the result.
; ZP scratch: $D2/$D3 = |dividend|, $D4/$D5 = |divisor|,
;             $CB/$CC = remainder (16-bit).
; =============================================================================
EW_OP_DIV:
    JSR EW_INT2         ; pop A (dividend, Y slot) and B (divisor, X slot)
    BCS EW_DIV_INT      ; both EWT_INT: use integer path
    LDA #3              ; op index 3 = FDIV (REAL or NULL operand: fall through to FP ROM)
    JMP EW_RARITH
EW_DIV_INT:
    LDA EWSTK+1,X       ; divisor lo
    ORA EWSTK+2,X       ; divisor hi; OR both: zero only if the whole value is 0
    BNE EW_DIV_GO
EW_DIV_NULL0:
    JMP EW_PUSH_NULL    ; divisor is zero (or operand was NULL from EW_INT2): -> NULL
EW_DIV_GO:
    ; Determine result sign: XOR of the sign bits (bit 7 of the high bytes).
    ; EI_SZ bit 7 = 1 means the result should be negative.
    LDA EWSTK+2,Y       ; dividend hi (A operand high byte)
    EOR EWSTK+2,X       ; EOR with divisor hi (B operand high byte)
    STA EI_SZ           ; bit 7 set = signs differ = quotient is negative
    ; Build |dividend| in $D2/$D3.
    LDA EWSTK+1,Y       ; dividend lo
    STA $D2
    LDA EWSTK+2,Y       ; dividend hi
    STA $D3
    BPL EW_DIV_APOS     ; already positive
    SEC                 ; two's-complement negate: 0 - dividend
    LDA #0
    SBC $D2
    STA $D2
    LDA #0
    SBC $D3
    STA $D3
EW_DIV_APOS:
    ; Build |divisor| in $D4/$D5.
    LDA EWSTK+1,X       ; divisor lo
    STA $D4
    LDA EWSTK+2,X       ; divisor hi
    STA $D5
    BPL EW_DIV_BPOS     ; already positive
    SEC                 ; negate
    LDA #0
    SBC $D4
    STA $D4
    LDA #0
    SBC $D5
    STA $D5
EW_DIV_BPOS:
    ; Unsigned 16-bit long division: EI_LO/EI_HI = $D2/$D3 / $D4/$D5.
    ; Algorithm: shift dividend into remainder one bit at a time (MSB first);
    ; after each shift subtract the divisor from the remainder if it fits,
    ; and shift that result bit (1 or 0) into the quotient.
    LDA #0
    STA EI_LO           ; quotient lo = 0
    STA EI_HI           ; quotient hi = 0
    STA $CB             ; remainder lo = 0
    STA $CC             ; remainder hi = 0
    LDX #16             ; 16 iterations (one per dividend bit)
EW_DIV_LP:
    ; Shift the top bit of |dividend| into the bottom of remainder.
    ASL $D2
    ROL $D3             ; ASL $D2 shifts 0 into LSB, MSB into carry; ROL $D3 uses that carry
    ROL $CB
    ROL $CC             ; likewise: LSB of remainder gets the bit just shifted out of $D3
    ; Trial subtraction: does divisor fit in the current partial remainder?
    SEC
    LDA $CB
    SBC $D4             ; trial: remainder_lo - divisor_lo
    TAY                 ; save lo result
    LDA $CC
    SBC $D5             ; trial: remainder_hi - divisor_hi (carry from lo)
    BCC EW_DIV_SKIP     ; borrow: remainder < divisor; this quotient bit = 0
    ; Divisor fits: commit the subtracted remainder, quotient bit = 1.
    STA $CC             ; committed remainder hi
    STY $CB             ; committed remainder lo
    SEC                 ; carry = 1 -> quotient bit will be 1
    JMP EW_DIV_BIT
EW_DIV_SKIP:
    CLC                 ; carry = 0 -> quotient bit will be 0
EW_DIV_BIT:
    ROL EI_LO           ; shift quotient bit (from carry) into the quotient LSB
    ROL EI_HI           ; carry from EI_LO propagates
    DEX
    BNE EW_DIV_LP       ; 16 iterations total
    ; Apply sign: negate the quotient if the operands had opposite signs.
    LDA EI_SZ
    BPL EW_DIV_DONE     ; bit 7 clear: same sign -> result positive
    SEC                 ; two's-complement negate: 0 - quotient
    LDA #0
    SBC EI_LO
    STA EI_LO
    LDA #0
    SBC EI_HI
    STA EI_HI
EW_DIV_DONE:
    JMP EW_PUSH_INT

; =============================================================================
; EW_OP_NEG  Unary minus: replace the top stack value with its negation.
; INT: two's-complement negate (0 - value).
; REAL: EW_RNEG (ENGREAL.ASM) flips bit 7 of the exponent byte (the sign bit).
; NULL or CHAR: push NULL (NULL propagation; CHAR negation is not defined).
; =============================================================================
EW_OP_NEG:
    DEC EWSP            ; peek at the top slot (don't discard yet -- re-push into the same slot)
    LDA EWSP
    ASL
    ASL
    ASL
    TAX                 ; X = byte offset of the top slot in EWSTK
    LDA EWSTK,X         ; TYPE byte
    CMP #EWT_INT
    BNE EW_NEG_NULL
    ; INT: EI_LO/EI_HI = 0 - value (two's complement).
    SEC
    LDA #0
    SBC EWSTK+1,X       ; lo byte: 0 - value_lo; borrow into carry
    STA EI_LO
    LDA #0
    SBC EWSTK+2,X       ; hi byte: 0 - value_hi - borrow
    STA EI_HI
    JMP EW_PUSH_INT     ; push the negated INT (increments EWSP again)
EW_NEG_NULL:
    JMP EW_RNEG         ; REAL: flip sign bit in the exponent byte (ENGREAL.ASM);
                        ; anything else (CHAR, NULL): fall through in EW_RNEG to push NULL

; =============================================================================
; EW_OP_LIKE  CHAR LIKE CHAR_pattern -> INT (1 = match, 0 = no match)
;
; Pattern wildcards (SQL LIKE semantics):
;   '%'  matches any sequence of zero or more characters.
;   '_'  matches any single character.
;   All other characters match themselves (case-sensitive, ATASCII order).
; Lengths come from the CHAR slot's length field; no $00 terminator is used.
; If either operand is not EWT_CHAR (or is NULL): push NULL.
;
; Algorithm: greedy scan with backtrack state.  Two position counters:
;   $CB = vp (position in value string), $CC = pp (position in pattern).
; When a '%' is consumed, save the position pair ($D4=star_pp, $D1=star_vp)
; so we can backtrack and try advancing vp if the match later fails.
;
; ZP scratch (all free during WHERE eval; no FP or CIOV calls in this routine):
;   EVEC ($EC/$ED): pattern base pointer
;   EI_LO ($A0/$A1): value base pointer
;   $CB = vp, $CC = pp, $D1 = star_vp, $D2 = plen, $D3 = vlen, $D4 = star_pp.
; $FF in star_vp/star_pp means "no wildcard seen yet".
; ES_PBUSED ($93/$94) save/restore is a leftover from an earlier layout change;
; now redundant but harmless (just saves/restores a live counter across EVEC use,
; because EVEC lives in FP ZP and is shared with other engine code).
; =============================================================================
EW_OP_LIKE:
    ; Pop the pattern (top) and value (second) slots; check both are EWT_CHAR.
    DEC EWSP
    LDA EWSP
    ASL
    ASL
    ASL
    TAX                 ; X = byte offset of the pattern slot
    DEC EWSP
    LDA EWSP
    ASL
    ASL
    ASL
    TAY                 ; Y = byte offset of the value slot
    LDA EWSTK,X         ; pattern TYPE
    CMP #EWT_CHAR
    BEQ EW_LIKE_PAT_OK
    JMP EW_LIKE_NULL    ; pattern is not CHAR (or NULL): result NULL
EW_LIKE_PAT_OK:
    LDA EWSTK,Y         ; value TYPE
    CMP #EWT_CHAR
    BEQ EW_LIKE_VAL_OK
    JMP EW_LIKE_NULL    ; value is not CHAR (or NULL): result NULL
EW_LIKE_VAL_OK:
    ; Save ES_PBUSED across use of EVEC (which is in FP ZP at $EC/$ED).
    LDA ES_PBUSED_L
    PHA
    LDA ES_PBUSED_H
    PHA
    ; Load pattern pointer and length.
    LDA EWSTK+1,X       ; pattern ptr lo
    STA EVEC
    LDA EWSTK+2,X       ; pattern ptr hi
    STA EVEC+1
    LDA EWSTK+3,X       ; pattern length (from CHAR slot's length field)
    STA $D2             ; plen
    ; Load value pointer and length.
    LDA EWSTK+1,Y       ; value ptr lo
    STA EI_LO
    LDA EWSTK+2,Y       ; value ptr hi
    STA EI_HI
    LDA EWSTK+3,Y       ; value length
    STA $D3             ; vlen
EW_LK_INIT:
    ; Initialize position counters and backtrack state.
    LDA #0
    STA $CB             ; vp = 0 (start of value)
    STA $CC             ; pp = 0 (start of pattern)
    LDA #$FF
    STA $D1             ; star_vp = $FF (sentinel: no wildcard seen)
    STA $D4             ; star_pp = $FF
EW_LK_LP:
    ; Check if pattern is exhausted.
    LDA $CC
    CMP $D2             ; pp == plen?
    BNE EW_LK_NOTEND    ; not done yet
    ; Pattern exhausted: match succeeds only if value is also exhausted.
    LDA $CB             ; vp
    CMP $D3             ; vlen
    BCS EW_LK_YES       ; vp >= vlen: both exhausted -> match
    JMP EW_LK_BACK      ; value has chars remaining -> backtrack
EW_LK_NOTEND:
    LDY $CC
    LDA (EVEC),Y        ; pattern[pp]
    CMP #'%'
    BNE EW_LK_NOSTAR
    ; '%' wildcard: save current vp/pp as the backtrack point, advance pp.
    LDY $CC
    STY $D4             ; star_pp = pp (the position of the '%')
    LDY $CB
    STY $D1             ; star_vp = vp (value position when this '%' was matched)
    INC $CC             ; pp++ (consume the '%')
    JMP EW_LK_LP
EW_LK_NOSTAR:
    ; Non-wildcard pattern char: value must have a char to match against.
    LDA $CB
    CMP $D3             ; vp vs vlen
    BCS EW_LK_BACK      ; vp >= vlen: pattern has a non-wildcard but value is done
    LDY $CC
    LDA (EVEC),Y        ; pattern[pp]
    CMP #'_'
    BEQ EW_LK_ADVANCE   ; '_' matches any single char: skip the compare
    LDY $CB
    CMP (EI_LO),Y       ; pattern[pp] vs value[vp]: exact match required
    BNE EW_LK_BACK      ; mismatch: backtrack
EW_LK_ADVANCE:
    ; Both positions advance by 1 (character consumed on both sides).
    INC $CB             ; vp++
    INC $CC             ; pp++
    JMP EW_LK_LP
EW_LK_BACK:
    ; Mismatch or value exhausted while pattern has non-wildcards.
    ; If we saw a '%', retry by allowing it to consume one more value char.
    LDA $D4
    CMP #$FF
    BEQ EW_LK_NO        ; no wildcard recorded: nothing to backtrack to -> fail
    ; Advance star_vp by 1 (let the '%' "eat" one more char) and retry.
    INC $D1             ; star_vp++
    LDA $D1
    CMP $D3             ; vs vlen
    BCC EW_LK_GOT       ; < vlen: ok, that position exists
    BEQ EW_LK_GOT       ; == vlen: '%' matching all remaining chars is still valid
    JMP EW_LK_NO        ; > vlen: exhausted all value chars -> fail
EW_LK_GOT:
    ; Reset scan state: vp = new star_vp, pp = star_pp + 1 (char after the '%').
    STA $CB             ; vp = star_vp (updated above, still in A)
    LDA $D4
    CLC
    ADC #1
    STA $CC             ; pp = star_pp + 1 (re-enter pattern just after the '%')
    JMP EW_LK_LP
EW_LK_YES:
    ; Match: restore ES_PBUSED and push TRUE (INT 1).
    PLA
    STA ES_PBUSED_H
    PLA
    STA ES_PBUSED_L
    JMP EW_PUSH_TRUE
EW_LK_NO:
    ; No match: restore ES_PBUSED and push FALSE (INT 0).
    PLA
    STA ES_PBUSED_H
    PLA
    STA ES_PBUSED_L
    JMP EW_PUSH_FALSE
EW_LIKE_NULL:
    JMP EW_PUSH_NULL    ; non-CHAR or NULL operand -> NULL result

; --- static data: SELECT / display / engine ---
TEMPDAT:    dta c'H1:SQLTEMP.DAT',$9B  ; filename string for the primary result file
BITMASK:    dta 1,2,4,8,16,32,64,128  ; bit masks for null-bitmap manipulation (bit j = 1<<j)

; Non-ZP copies of display parameters (survive CIOV trashing EROW=$E8 etc.)
; Addresses float with code size; MEMMAP.TXT / the listing are authoritative.
DISP_STRIDE: dta 0   ; copy of ES_PSTRIDE: projected row stride in bytes
DISP_NCOLS:  dta 0   ; number of columns to display (GB_VIS for GROUP BY; ncol for *)
DISP_DSTART: dta 0   ; byte offset of the first column's data in READBUF (initial EI_SZ)

ES_NROWS:    dta 0,0 ; 16-bit count of rows printed (lo,hi); for the final message
ES_ROWSMSG:  dta c' rows returned',0  ; suffix after the row count (null-terminated for OUTS)

; --- engine error message strings ---
; EM_ code (1-based) indexes into ENGMSGLO / ENGMSGHI tables in ANTIQSQL.ASM.
; EM_CIO (0) is special: ENGINE prints the CIO status separately.
ENGMSG1: dta c'NO COLUMNS',0          ; EM_NOCOL  = 1
ENGMSG2: dta c'STRIDE > 255',0        ; EM_STRIDE = 2
ENGMSG3: dta c'CIO ERROR',0           ; EM_CIO    = 0 (also shown when A=0)
ENGMSG4: dta c'TABLE NOT FOUND',0     ; EM_NOTBL  = 3
ENGMSG5: dta c'WRONG VALUE COUNT',0   ; EM_VALCNT = 4
ENGMSG6: dta c'COLUMN NOT FOUND',0    ; EM_BADCOL = 5

    ; MADS assembly-time guard: the main segment must not reach FNAME ($53E0).
    .if * > FNAME
    .error "ENGINE code overlaps FNAME scratch"
    .endif
