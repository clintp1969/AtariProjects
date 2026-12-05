; =============================================================================
; ENGFUNC.ASM - scalar functions and string concatenation (||).  $6100 segment.
;
; Functions:
;   COALESCE(a, b, ...)  first non-NULL argument (1..8 args); NULL if all NULL
;   LEN(s) / LENGTH(s)   INT: number of characters in s
;   UPPER(s), LOWER(s)   case conversion, ASCII a-z <-> A-Z only
;   SUBSTR(s, start [, len])  substring, 1-based; out of range -> empty string
;   ABS(x)               absolute value; INT or REAL; ABS(-32768) -> NULL
;   ROUND(x [, n])       round to n decimals (0..4), halves away from zero;
;                        INT argument passes through unchanged
;   CHR(x)               1-character CHAR string from code x (0..255); else NULL
;   ASC(s)               INT code of the first character; NULL if empty
;   a || b               string concatenation; non-CHAR operands converted to text
; Except COALESCE, any NULL argument yields NULL.
;
; Parsing (called from PARSE.ASM):
;   FN_PARSE  - OPERAND saw an identifier followed by '('; match against function
;               name table and parse argument list; emit  W_FN id nargs  bytecode
;   FN_KW     - OPERAND saw a keyword other than NULL; handles ASC (a keyword in
;               ORDER BY ... ASC) followed by '('
;   FN_CAT    - called at the end of EXPR's +/- loop; two adjacent '|' tokens
;               become a concatenation operator; emits  W_FN FN_CATID 2
;
; Type inference (called from ENGEXPR.ASM EX_INFER):
;   EXI_FN    - infers the result type/size for W_FN bytecodes
;   EXF_W     - helper: text width of an inferred stack entry (for || sizing)
;
; Evaluation (called from ENGWHERE.ASM EW_LOOP):
;   EW_DO_FN  - dispatcher; reads id and nargs from PL_CODE, checks for NULL
;               arguments (except COALESCE), then jumps via FN_JL/FN_JH table
;
; Strings built by UPPER, LOWER, CHR, and || are stored in SPOOL ($BB00, 256
; bytes).  FN_PTOP is the next free byte; EW_EVAL resets it to 0 before each
; expression.  SUBSTR does not copy: it just adjusts the pointer and length in
; the EWSTK slot pointing into the source string.
;
; The evaluation stack (EWSTK $5900): each slot is 8 bytes.
;   Slot layout: [type][val_lo][val_hi][length or unused][...spare...]
;     type 0 (EWT_NULL)  - null value
;     type 1 (EWT_INT)   - signed 16-bit: lo at +1, hi at +2
;     type 2 (EWT_CHAR)  - string: lo ptr at +1, hi ptr at +2, length at +3
;     type 3 (EWT_REAL)  - 6-byte BCD float at +1..+6
;   FN_B  = slot index of the first argument (= slot for the result)
;   FN_BX = FN_B * 8 (byte offset into EWSTK)
;   EWSP  = stack depth (slots used); FN_DONE sets EWSP = FN_B + 1
;
; ZP used: $CB/$CC as a temporary string pointer (non-critical range).
; IOCBs: none.
; FP ROM: ROUND uses FMUL/FDIV/FADD via EW_FPCALL; || uses FASC via EW_FPCALL.
;         Both save/restore $E4 and $E8-$ED around the call.
; =============================================================================

W_FN     = 21           ; WHERE bytecode opcode: function call; followed by id, nargs
SPOOL    = $BB00        ; 256-byte string pool for strings built at run-time

; Function ids (used in bytecode and in the FN_JL/FN_JH dispatch table)
FN_COAL  = 0            ; COALESCE
FN_LEN   = 1            ; LEN / LENGTH
FN_UPPER = 2            ; UPPER
FN_LOWER = 3            ; LOWER
FN_SUBS  = 4            ; SUBSTR
FN_ABS   = 5            ; ABS
FN_ROUND = 6            ; ROUND
FN_CHR   = 7            ; CHR
FN_ASC   = 8            ; ASC
FN_CATID = 9            ; || (concatenation)
FN_INV   = 10           ; INVERSE
FN_RAND  = 11           ; RAND() (no arguments)
RANDOM   = $D20A        ; POKEY: a new random byte on every read

; -----------------------------------------------------------------------------
; Parser
; -----------------------------------------------------------------------------

; FN_PARSE  Called by OPERAND when it has seen an identifier followed by '('.
;   Tries each name in the FN_NL/FN_NH table using OF_WORD (case-insensitive
;   match + consume).  When a name matches, pushes the function id and an
;   argument count onto the CPU stack, then parses a comma-separated argument
;   list (each argument via EXPR), then validates the count against FN_MINA/
;   FN_MAXA.  Emits three bytecodes: W_FN, id, nargs.
;   The CPU stack saves id and nargs while sub-calls to EXPR run, so nested
;   function calls (e.g. UPPER(SUBSTR(s,1,3))) work correctly.
;   Inputs:  current token is '(' (already seen by OPERAND)
;   Emits:   [evaluated args...] W_FN id nargs  into PL_CODE
;   Errors:  PERRM M_VALUE (EXPECTED VALUE) if name not found or bad arg count
FN_PARSE:
    LDA #0
    STA FN_I            ; FN_I = name table index
FNP_LP:
    LDX FN_I
    CPX #FN_NNAMES      ; 10 names in the table
    BCS FNP_BAD         ; fell off the end: unknown function name
    LDA FN_NL,X         ; lo byte of name string pointer
    LDY FN_NH,X         ; hi byte
    JSR OF_WORD         ; OF_WORD: C=1 if name matches and was consumed
    BCS FNP_GOT
    INC FN_I
    JMP FNP_LP
FNP_GOT:
    LDX FN_I
    LDA FN_NID,X        ; FN_NID maps name index to function id (LEN/LENGTH both->1)
FNP_GOT2:               ; entry point from FN_KW (ASC keyword case)
    PHA                 ; save function id on CPU stack
    LDA #'('
    JSR EXPSYM          ; expect and consume '('
    LDA #0
    PHA                 ; argument count = 0 on CPU stack
    LDA #')'
    JSR ACCSYM          ; "()" : no arguments (RAND); FN_MINA rejects it elsewhere
    BCS FNP_CNT
FNP_ARG:
    JSR EXPR            ; parse one argument expression (recursive)
    PLA
    CLC
    ADC #1              ; increment argument count
    PHA
    LDA #','
    JSR ACCSYM          ; ACCSYM: C=0 if ',' consumed (another argument follows)
    BCS FNP_ARG         ; no ',': stop (ACCSYM consumed ')' via EXPSYM inside)
    LDA #')'
    JSR EXPSYM          ; expect and consume ')'
FNP_CNT:
    PLA                 ; pop argument count
    STA FN_N
    PLA                 ; pop function id
    STA FN_ID
    LDX FN_ID
    LDA FN_N
    CMP FN_MINA,X       ; check minimum argument count
    BCC FNP_BAD
    CMP FN_MAXA,X       ; check maximum argument count (BEQ falls through to emit)
    BEQ FNP_EMIT
    BCS FNP_BAD         ; nargs > max
FNP_EMIT:
    LDA #W_FN
    JSR EMITW           ; opcode
    LDA FN_ID
    JSR EMITW           ; function id
    LDA FN_N
    JMP EMITW           ; argument count
FNP_BAD:
    LDA #M_VALUE        ; unknown function name or wrong number of arguments
    JMP PERRM

; FN_KW  Called from OPERAND when the current token is a keyword (not NULL).
;   ASC is both the ORDER BY direction keyword (K_ASC) and a function name.
;   The tokenizer emits it as a keyword, so FN_PARSE's name scan never sees it.
;   This handles the special case: if we see K_ASC followed by '(', treat it
;   as the ASC() function.  Any other keyword at this point is a parse error.
;   Inputs:  PT = TOKBUF offset of the keyword token
;   Emits:   (via FNP_GOT2) W_FN FN_ASC 1  after parsing the argument
;   Errors:  OPE (EXPECTED VALUE) for any other keyword
FN_KW:
    LDX PT
    LDA TOKBUF+1,X      ; keyword sub-type (keyword id)
    CMP #K_ASC
    BNE FNK_BAD
    LDA TOKBUF+4,X      ; next token's type
    CMP #T_SYM
    BNE FNK_BAD
    LDA TOKBUF+5,X      ; next token's symbol value
    CMP #'('
    BNE FNK_BAD
    JSR ADVANCE         ; consume the ASC keyword token
    LDA #FN_ASC
    JMP FNP_GOT2        ; parse argument list as usual
FNK_BAD:
    JMP OPE             ; EXPECTED VALUE error

; FN_CAT  Called at the end of EXPR's additive loop to check for '||'.
;   The tokenizer (AntiqSQL build) tokenizes '|' as a T_SYM.  So '||' appears
;   as two consecutive T_SYM '|' tokens.  If we see that pair, consume both,
;   parse the right-hand TERM, emit  W_FN FN_CATID 2  and loop back to EX2
;   to pick up further +, -, or || operators.
;   Inputs:  PT = TOKBUF offset of the token after the left operand
;   Emits:   W_FN FN_CATID 2  if '||' is found
;   Returns: RTS if no '||' (normal return from the additive loop)
FN_CAT:
    LDX PT
    LDA TOKBUF,X        ; type of current token
    CMP #T_SYM
    BNE FNC_RTS
    LDA TOKBUF+1,X      ; symbol character
    CMP #'|'
    BNE FNC_RTS
    LDA TOKBUF+4,X      ; type of NEXT token
    CMP #T_SYM
    BNE FNC_RTS
    LDA TOKBUF+5,X      ; next symbol character
    CMP #'|'
    BNE FNC_RTS
    ; found ||: consume both '|' tokens and parse the right operand
    JSR ADVANCE         ; consume first '|'
    JSR ADVANCE         ; consume second '|'
    JSR TERM            ; parse right-hand operand
    LDA #W_FN
    JSR EMITW           ; opcode
    LDA #FN_CATID
    JSR EMITW           ; id = 9 (concatenation)
    LDA #2
    JSR EMITW           ; nargs = 2
    JMP EX2             ; continue the additive loop (may chain more ||, +, -)
FNC_RTS:
    RTS

; -----------------------------------------------------------------------------
; EXI_FN  Type inference for the W_FN opcode, called from EX_INFER.
;   Reads id and nargs from PL_CODE[EX_PC+1,+2], advances EX_PC by 2, then
;   computes the result type and size to push onto the inference stack.
;   The inference stack (EX_TS/EX_SS) tracks types/sizes; EX_SP is the depth.
;   FN_B = EX_SP - nargs = slot index for the first argument and the result.
;
;   Return-type rules:
;     LEN, ASC                -> INT (size 2)
;     CHR                     -> CHAR (size 2: len byte + 1 char)
;     UPPER, LOWER, SUBSTR    -> CHAR, same size as the string argument
;     ABS, ROUND              -> same type as the first argument
;     COALESCE                -> widest type/size among all arguments
;                                (INT+REAL mix -> REAL; widest CHAR size)
;     ||                      -> CHAR, size = sum of text widths + 1 (capped 255)
;
;   After computing type A and size Y, jumps to EXF_PUSH which sets
;   EX_SP = FN_B and calls EXI_PUSH (pop nargs, push result).
;   Inputs:  PL_CODE[EX_PC+1] = id, PL_CODE[EX_PC+2] = nargs;
;            EX_TS/EX_SS[FN_B..EX_SP-1] = argument types/sizes
;   Outputs: EX_TS/EX_SS updated; EX_SP reduced by nargs-1
;   Clobbers: A, X, Y, FN_ID, FN_N, FN_B, FN_T, FN_S
; -----------------------------------------------------------------------------
EXI_FN:
    LDA PL_CODE+1,X     ; function id (EX_PC already points past W_FN)
    STA FN_ID
    LDA PL_CODE+2,X     ; argument count
    STA FN_N
    INC EX_PC           ; advance past the id byte
    INC EX_PC           ; advance past the nargs byte
    LDA EX_SP
    SEC
    SBC FN_N            ; first argument's slot index = EX_SP - nargs
    STA FN_B
    TAX
    LDA EX_TS,X         ; first argument's inferred type
    STA FN_T
    LDA EX_SS,X         ; first argument's inferred size
    STA FN_S
    LDA FN_ID
    CMP #FN_LEN
    BEQ EXF_INT         ; LEN -> INT
    CMP #FN_ASC
    BEQ EXF_INT         ; ASC -> INT
    CMP #FN_CHR
    BEQ EXF_CHR1        ; CHR -> CHAR(2)
    CMP #FN_CATID
    BEQ EXF_CAT         ; || -> CHAR (computed width)
    CMP #FN_COAL
    BEQ EXF_COAL        ; COALESCE -> widest of arguments
    CMP #FN_INV
    BEQ EXF_INV         ; INVERSE -> CHAR, the argument as text
    CMP #FN_RAND
    BEQ EXF_REAL        ; RAND -> REAL
    CMP #FN_ABS
    BCS EXF_ARG0        ; ABS (5), ROUND (6): result = argument's type
    ; UPPER (2), LOWER (3), SUBSTR (4): result = CHAR, same size as the argument
    LDA #EWT_CHAR
    STA FN_T
EXF_ARG0:
    LDA FN_T            ; result type (unchanged for ABS/ROUND)
    LDY FN_S            ; result size
    JMP EXF_PUSH
EXF_INT:
    LDA #EWT_INT        ; result is always INT
    LDY #2              ; INT stored size = 2 bytes
    JMP EXF_PUSH
EXF_REAL:
    LDA #EWT_REAL
    LDY #6              ; REAL stored size = 6 bytes
    JMP EXF_PUSH
EXF_INV:
    ; INVERSE(x): CHAR wide enough for x as text (CHAR size = text width + 1)
    LDX FN_B
    JSR EXF_W           ; A = text width of the argument
    CLC
    ADC #1
    BCC EXF_I1
    LDA #255            ; cap at the largest CHAR size
EXF_I1:
    TAY
    LDA #EWT_CHAR
    JMP EXF_PUSH
EXF_CHR1:
    LDA #EWT_CHAR
    LDY #2              ; CHR produces a 1-character CHAR (len + 1 char = size 2)
    JMP EXF_PUSH
EXF_CAT:
    ; || result size = sum of text widths of both operands + 1 (the extra byte
    ; comes from the CHAR length prefix), capped at 255
    LDX FN_B            ; slot of left operand
    JSR EXF_W           ; A = text width of left operand
    STA FN_S
    INX                 ; slot of right operand
    JSR EXF_W           ; A = text width of right operand
    CLC
    ADC FN_S            ; sum of widths
    BCS EXF_CMAX        ; overflow: cap at 255
    ADC #1              ; add length byte
    BCC EXF_CS
EXF_CMAX:
    LDA #255            ; max CHAR size
EXF_CS:
    TAY
    LDA #EWT_CHAR
    JMP EXF_PUSH
EXF_COAL:
    ; COALESCE: scan all arguments; keep the widest type (INT < REAL, CHAR is
    ; separate) and widest size; promote to REAL if INT and REAL are mixed
    LDX FN_B            ; FN_T/FN_S already set to first arg's type/size
EXF_CL:
    INX
    CPX EX_SP           ; have we checked all arguments?
    BCS EXF_CD
    LDA EX_SS,X         ; this argument's size
    CMP FN_S
    BCC EXF_C1
    STA FN_S            ; track widest size
EXF_C1:
    LDA EX_TS,X         ; this argument's type
    CMP #EWT_REAL
    BNE EXF_CL          ; not REAL: check next
    LDA FN_T
    CMP #EWT_INT        ; is current result type INT?
    BNE EXF_CL          ; no: already REAL or CHAR, keep going
    LDA #EWT_REAL       ; INT + REAL mix -> promote result to REAL
    STA FN_T
    LDA #6              ; REAL stored size = 6 bytes
    STA FN_S
    JMP EXF_CL
EXF_CD:
    LDA FN_T
    LDY FN_S
EXF_PUSH:
    LDX FN_B
    STX EX_SP           ; collapse stack to the first argument's slot
    JMP EXI_PUSH        ; push result type A, size Y at EX_SP, then INC EX_SP

; EXF_W  Return the maximum text width (number of printed characters) of the
;   inferred value at stack slot X, for sizing the || result.
;   CHAR: the actual stored characters = size - 1 (size includes the len byte)
;   INT:  at most 6 chars (-32768)
;   REAL: at most 14 chars (the longest FASC output)
;   Inputs:  X = slot index; EX_TS/EX_SS filled by inference
;   Outputs: A = text width
EXF_W:
    LDA EX_TS,X
    CMP #EWT_CHAR
    BNE EXW_N
    LDA EX_SS,X         ; CHAR: size includes the length byte, so subtract 1
    SEC
    SBC #1
    RTS
EXW_N:
    CMP #EWT_REAL
    BEQ EXW_R
    LDA #6              ; INT: "-32768" is 6 characters
    RTS
EXW_R:
    LDA #14             ; REAL: FASC produces at most 14 characters
    RTS

; -----------------------------------------------------------------------------
; EW_DO_FN  Evaluator for the W_FN bytecode opcode.  Called from EW_LOOP.
;   Reads id and nargs from PL_CODE[EWPC+0,+1], advances EWPC by 2.
;   Sets FN_B = EWSP - nargs (slot index of first arg = slot for result).
;   Sets FN_BX = FN_B * 8 (byte offset into EWSTK).
;   COALESCE (id=0) handles NULL itself; all others first scan the argument
;   slots and NULL the result immediately if any argument is NULL.
;   Then dispatches to the per-function evaluator via FN_JL/FN_JH table.
;   On return FN_DONE sets EWSP = FN_B + 1 (result replaces all args).
;
;   Inputs:  PL_CODE[EWPC] = id, PL_CODE[EWPC+1] = nargs;
;            EWSTK[FN_B*8 .. (FN_B+nargs)*8 - 1] = argument slots
;   Outputs: EWSTK[FN_B*8] = result slot; EWSP updated
;   Clobbers: A, X, Y, FN_B, FN_BX, FN_ID, FN_N, FN_V, FN_T (per function)
; -----------------------------------------------------------------------------
EW_DO_FN:
    LDX EWPC            ; EWPC points past W_FN already; now at the id byte
    LDA PL_CODE,X
    STA FN_ID           ; function id
    LDA PL_CODE+1,X
    STA FN_N            ; argument count
    INC EWPC            ; advance past id
    INC EWPC            ; advance past nargs
    LDA EWSP
    SEC
    SBC FN_N            ; first arg slot = stack depth - nargs
    STA FN_B
    ASL                 ; *2
    ASL                 ; *4
    ASL                 ; *8  (slot * 8 = byte offset in EWSTK)
    STA FN_BX           ; byte offset of the first arg slot
    LDA FN_ID
    BNE FNE_NULLS
    JMP FN_DOCOAL       ; COALESCE (id=0) handles NULL itself; skip the check below
FNE_NULLS:
    ; scan all argument slots; jump to FN_NULL if any is NULL (type 0 = EWT_NULL)
    LDX FN_BX           ; byte offset of first argument slot
    LDY FN_N            ; argument count
    BEQ FNE_GO          ; no arguments (RAND): nothing to check
FNE_NL:
    LDA EWSTK,X         ; type byte of this slot
    BNE FNE_NX          ; nonzero type: not NULL
    JMP FN_NULL         ; NULL argument -> result is NULL
FNE_NX:
    TXA
    CLC
    ADC #8              ; advance to next slot (8 bytes per slot)
    TAX
    DEY
    BNE FNE_NL          ; checked all args: none were NULL
FNE_GO:
    ; dispatch via jump table indexed by function id
    LDX FN_ID
    LDA FN_JL,X
    STA FN_V            ; build a 16-bit vector in FN_V
    LDA FN_JH,X
    STA FN_V+1
    LDX FN_BX           ; X = byte offset of first arg slot (passed to evaluators)
    JMP (FN_V)          ; indirect jump to the function evaluator

; FN_DONE  Common exit: adjust EWSP so the result slot is the top of stack.
FN_DONE:
    LDA FN_B
    CLC
    ADC #1
    STA EWSP            ; EWSP = FN_B + 1 (one result replaces all nargs arguments)
    JMP EW_LOOP         ; continue the evaluation loop

; FN_NULL  Set the result slot to NULL and return.
FN_NULL:
    LDX FN_BX           ; byte offset of the first arg slot (= result slot)
    LDA #EWT_NULL
    STA EWSTK,X         ; type = 0 = NULL
    JMP FN_DONE

; --- COALESCE(a, b, ...) ---
; Scan argument slots from first to last.  Return the first non-NULL one.
; If all are NULL, return NULL.  The matching slot is copied over the first
; slot (FN_BX) so it becomes the result; then FN_DONE reduces EWSP.
; Inputs: FN_BX = byte offset of first slot; FN_N = arg count
FN_DOCOAL:
    LDX FN_BX           ; start at the first argument slot
    LDY FN_N
FCO_LP:
    LDA EWSTK,X         ; type byte
    BNE FCO_GOT         ; nonzero = not NULL: use this one
    TXA
    CLC
    ADC #8              ; next slot
    TAX
    DEY
    BNE FCO_LP
    JMP FN_NULL         ; all arguments were NULL
FCO_GOT:
    ; found a non-NULL slot at byte offset X; copy it to slot FN_BX
    LDY FN_BX           ; destination byte offset
    LDA #8
    STA FN_T            ; copy 8 bytes (a whole slot)
FCO_CP:
    LDA EWSTK,X
    STA EWSTK,Y
    INX
    INY
    DEC FN_T
    BNE FCO_CP
    JMP FN_DONE

; --- LEN(s) ---
; Return INT = length of CHAR argument.  NULL if not CHAR (type mismatch).
; The length is stored at slot+3 (EWSTK slot layout: type, lo, hi, len).
; Inputs: X = FN_BX (byte offset of the single argument slot)
FN_DOLEN:
    LDA EWSTK,X
    CMP #EWT_CHAR
    BNE FNL_NUL         ; not CHAR: type mismatch -> NULL
    LDA EWSTK+3,X       ; length (0..255 fits in one byte)
    STA EWSTK+1,X       ; store as INT lo byte
    LDA #0
    STA EWSTK+2,X       ; INT hi byte = 0 (length is non-negative)
    LDA #EWT_INT
    STA EWSTK,X         ; change type to INT in place
    JMP FN_DONE
FNL_NUL:
    JMP FN_NULL         ; shared NULL exit used by several evaluators

; --- ASC(s) ---
; Return INT = code of the first character of CHAR argument.
; NULL if not CHAR or if the string is empty.
; Uses $CB/$CC as a temporary pointer to fetch the first character.
; Inputs: X = FN_BX
FN_DOASC:
    LDA EWSTK,X
    CMP #EWT_CHAR
    BNE FNL_NUL         ; not CHAR -> NULL
    LDA EWSTK+3,X
    BEQ FNL_NUL         ; empty string -> NULL
    LDA EWSTK+1,X       ; string pointer lo -> $CB (non-critical ZP)
    STA $CB
    LDA EWSTK+2,X       ; string pointer hi -> $CC
    STA $CC
    LDY #0
    LDA ($CB),Y         ; first character byte
    STA EWSTK+1,X       ; return as INT lo byte
    LDA #0
    STA EWSTK+2,X       ; INT hi byte = 0
    LDA #EWT_INT
    STA EWSTK,X
    JMP FN_DONE

; --- CHR(x) ---
; Return CHAR of length 1 containing the character with code x (0..255).
; NULL if x is not INT or if the hi byte is nonzero (x outside 0..255).
; The single character is appended to SPOOL via FN_PUT, then FN_SRES sets
; the slot to point at SPOOL[FN_T..FN_PTOP).
; Inputs: X = FN_BX
FN_DOCHR:
    LDA EWSTK,X
    CMP #EWT_INT
    BNE FNL_NUL         ; not INT -> NULL
    LDA EWSTK+2,X       ; hi byte of INT
    BNE FNL_NUL         ; nonzero hi byte -> value > 255 -> NULL
    LDA FN_PTOP
    STA FN_T            ; remember start position in SPOOL
    LDA EWSTK+1,X       ; lo byte = the character code
    JSR FN_PUT          ; append to SPOOL
    JMP FN_SRES         ; set slot to CHAR at SPOOL[FN_T..FN_PTOP)

; --- UPPER(s) / LOWER(s) ---
; Both functions share the same code; FN_ID distinguishes them.
; Copies the CHAR argument character by character to SPOOL, converting
; lowercase a-z to A-Z (UPPER) or uppercase A-Z to a-z (LOWER).
; Only ASCII range is converted; other characters pass through unchanged.
; NULL result if the argument is not CHAR.
; Inputs: X = FN_BX; FN_ID = FN_UPPER or FN_LOWER
FN_DOUP:
FN_DOLOW:
    LDA EWSTK,X
    CMP #EWT_CHAR
    BNE FNL_NUL         ; not CHAR -> NULL
    LDA EWSTK+1,X       ; string pointer lo
    STA $CB
    LDA EWSTK+2,X       ; string pointer hi
    STA $CC
    LDA EWSTK+3,X       ; string length
    STA FN_L
    LDA FN_PTOP
    STA FN_T            ; remember start of this string in SPOOL
    LDY #0
FNU_LP:
    CPY FN_L
    BCS FNU_D           ; all characters copied
    LDA ($CB),Y         ; get character via (ZP),Y indirect indexed
    LDX FN_ID
    CPX #FN_UPPER
    BNE FNU_LO
    ; UPPER: convert a-z -> A-Z
    CMP #'a'
    BCC FNU_PUT         ; below 'a': pass through
    CMP #'z'+1
    BCS FNU_PUT         ; above 'z': pass through
    SEC
    SBC #32             ; subtract 32 to convert to uppercase (ASCII distance)
    JMP FNU_PUT
FNU_LO:
    ; LOWER: convert A-Z -> a-z
    CMP #'A'
    BCC FNU_PUT         ; below 'A': pass through
    CMP #'Z'+1
    BCS FNU_PUT         ; above 'Z': pass through
    CLC
    ADC #32             ; add 32 to convert to lowercase
FNU_PUT:
    JSR FN_PUT          ; append converted character to SPOOL (preserves X, Y)
    INY
    BNE FNU_LP          ; Y = 0 would wrap (string can be at most 255 chars)
FNU_D:
    JMP FN_SRES         ; set slot to point at the new SPOOL string

; FN_SRES  Store a CHAR result pointing to SPOOL[FN_T .. FN_PTOP) in the slot.
;   SPOOL is page-aligned at $BB00, so the lo byte of the pointer is FN_T
;   and the hi byte is always >SPOOL.  Length = FN_PTOP - FN_T.
;   Inputs:  FN_T = start offset in SPOOL; FN_PTOP = end offset; FN_BX = slot
FN_SRES:
    LDX FN_BX
    LDA #EWT_CHAR
    STA EWSTK,X         ; type = CHAR
    LDA FN_T
    STA EWSTK+1,X       ; lo byte of pointer = offset within SPOOL page
    LDA #>SPOOL
    STA EWSTK+2,X       ; hi byte of pointer = SPOOL page ($BB)
    LDA FN_PTOP
    SEC
    SBC FN_T            ; length = end - start
    STA EWSTK+3,X
    JMP FN_DONE

; FN_PUT  Append byte A to SPOOL at FN_PTOP; drop silently if SPOOL is full.
;   Preserves X (saved to FN_SX) and Y.
FN_PUT:
    STX FN_SX           ; save caller's X
    LDX FN_PTOP
    CPX #255            ; FN_PTOP = 255 means SPOOL is full (256 bytes, 0..255)
    BCS FNP_FULL        ; at or past 255: drop the character
    STA SPOOL,X         ; store at SPOOL[FN_PTOP]
    INC FN_PTOP
FNP_FULL:
    LDX FN_SX           ; restore X
    RTS

; --- SUBSTR(s, start [, len]) ---
; Return a substring of s starting at 1-based position start, optionally
; limited to len characters.  Result is a view into the same string (pointer
; and length adjusted in place, no SPOOL copy).
; Argument slots (8 bytes each): slot 0 = s (at FN_BX), slot 1 = start
; (at FN_BX+8), slot 2 = len (at FN_BX+16, only if FN_N = 3).
; NULL if s is not CHAR or start is not INT.
; Out-of-range start (< 1 or > length) or zero-length result -> empty string.
; Inputs: X = FN_BX; FN_N = 2 or 3
FN_DOSUBS:
    LDA EWSTK,X         ; s type
    CMP #EWT_CHAR
    BNE FNS_NUL
    LDA EWSTK+8,X       ; start type (second slot = X+8)
    CMP #EWT_INT
    BNE FNS_NUL
    ; validate start: must be 1 .. length (lo byte only: hi byte must be 0)
    LDA EWSTK+10,X      ; start hi byte
    BNE FNS_EMPTY       ; hi byte != 0: start > 255, out of range
    LDA EWSTK+9,X       ; start lo byte
    BEQ FNS_EMPTY       ; start = 0: 1-based, so 0 is out of range
    CMP EWSTK+3,X       ; compare start with string length
    BEQ FNS_S1          ; start = length: single character (or empty below)
    BCS FNS_EMPTY       ; start > length: empty
FNS_S1:
    STA FN_T            ; FN_T = start (1-based)
    ; remaining chars from start to end = length - start + 1
    LDA EWSTK+3,X       ; string length
    SEC
    SBC FN_T            ; length - start
    CLC
    ADC #1              ; + 1 = chars remaining
    STA FN_L
    LDA FN_N
    CMP #3
    BNE FNS_SET         ; no len argument: take the rest of the string
    ; len argument is at slot 2 (FN_BX + 16)
    LDA EWSTK+16,X      ; len type
    CMP #EWT_INT
    BNE FNS_NUL         ; not INT -> NULL
    LDA EWSTK+18,X      ; len hi byte
    BMI FNS_EMPTY       ; negative len -> empty (hi byte has sign bit)
    BNE FNS_SET         ; len hi byte >= 1: len >= 256, use rest of string
    LDA EWSTK+17,X      ; len lo byte
    BEQ FNS_EMPTY       ; len = 0: empty result
    CMP FN_L
    BCS FNS_SET         ; len >= remaining: take rest of string
    STA FN_L            ; len < remaining: limit to len
FNS_SET:
    ; advance the pointer by (start - 1) characters (pointer arithmetic)
    ; pointer += start - 1 = FN_T - 1
    LDA EWSTK+1,X       ; pointer lo
    CLC
    ADC FN_T            ; + start
    STA EWSTK+1,X
    BCC FNS_S2
    INC EWSTK+2,X       ; carry into hi byte
FNS_S2:
    LDA EWSTK+1,X
    SEC
    SBC #1              ; - 1 (net effect: + start - 1)
    STA EWSTK+1,X
    BCS FNS_S3
    DEC EWSTK+2,X       ; borrow into hi byte
FNS_S3:
    LDA FN_L
    STA EWSTK+3,X       ; update length in the slot
    JMP FN_DONE
FNS_EMPTY:
    LDA #0
    STA EWSTK+3,X       ; zero length = empty string (pointer unchanged)
    JMP FN_DONE
FNS_NUL:
    JMP FN_NULL

; --- ABS(x) ---
; Return absolute value of INT or REAL argument.
; INT: negate if negative (hi byte has bit 7 set) using 0 - value.
;      Special case: -32768 ($8000) cannot be represented as a positive INT
;      (would need $8000 which is -32768 again), so ABS(-32768) = NULL.
; REAL: clear the sign bit in the exponent byte (EWSTK+1 = FR0 byte 0).
;       The Atari BCD float sign is bit 7 of byte 0.
; Inputs: X = FN_BX
FN_DOABS:
    LDA EWSTK,X         ; type
    CMP #EWT_REAL
    BEQ FNA_R
    CMP #EWT_INT
    BNE FNS_NUL         ; not INT or REAL -> NULL (reuse FNS_NUL)
    LDA EWSTK+2,X       ; INT hi byte
    BPL FNA_D           ; hi bit clear: already non-negative, done
    CMP #$80            ; is hi byte exactly $80?
    BNE FNA_NEG
    LDA EWSTK+1,X
    BEQ FNS_NUL         ; hi=$80, lo=$00: value is -32768, no positive INT -> NULL
FNA_NEG:
    ; negate: 0 - value using SEC + two SBC instructions (16-bit two's complement)
    SEC
    LDA #0
    SBC EWSTK+1,X       ; 0 - lo byte (with borrow)
    STA EWSTK+1,X
    LDA #0
    SBC EWSTK+2,X       ; 0 - hi byte - borrow
    STA EWSTK+2,X
    JMP FN_DONE
FNA_R:
    LDA EWSTK+1,X       ; REAL: byte 0 of FR0 format holds exponent and sign
    AND #$7F            ; clear bit 7 (sign bit) to make positive
    STA EWSTK+1,X
FNA_D:
    JMP FN_DONE

; --- ROUND(x [, n]) ---
; Round x to n decimal places (0..4), halves away from zero.
; INT argument: already whole, return unchanged.
; REAL argument:
;   Algorithm: if n > 0, multiply by 10^n first; add 0.5 with x's sign
;   (so positive rounds up, negative rounds down from zero); then truncate the
;   BCD fraction by zeroing bytes past the whole-number part; then divide by
;   10^n if n > 0 to restore scale.
;
; Atari BCD REAL format: FR0[0] = exponent byte ($40 = 1, $41 = 100, etc.;
;   bit 7 = sign).  The exponent e = (FR0[0] & $7F) - $40 tells how many
;   base-100 digit-pair bytes are whole (bytes FR0[1..e] inclusive, e in 0..5).
;   Bytes beyond FR0[e+1] are fractional; zeroing them truncates to integer.
;   If e < 0 (|value| < 1), zero all 6 bytes.
;
; Inputs: X = FN_BX; FN_N = 1 (no n) or 2 (n given at slot FN_BX+8)
; Clobbers: FR0, FR1, FN_L, FN_SGN, A, X, Y (all saved/restored by EW_FPCALL)
FN_DOROUND:
    LDA EWSTK,X
    CMP #EWT_REAL
    BEQ FNR_R
    CMP #EWT_INT
    BNE FNS_NUL         ; not numeric -> NULL
    JMP FN_DONE         ; INT: already a whole number, nothing to do
FNR_R:
    LDA #0
    STA FN_L            ; FN_L = decimal places (0..4)
    LDA FN_N
    CMP #2
    BNE FNR_GO          ; only 1 argument: round to 0 decimals
    ; read the n argument from slot 1 (FN_BX + 8)
    LDA EWSTK+8,X       ; n type
    CMP #EWT_INT
    BNE FNS_NUL         ; n not INT -> NULL
    LDA EWSTK+10,X      ; n hi byte
    BMI FNR_GO          ; negative n -> treat as 0
    BNE FNR_4           ; n >= 256 -> cap at 4
    LDA EWSTK+9,X       ; n lo byte
    CMP #5
    BCC FNR_N           ; n < 5: use it
FNR_4:
    LDA #4              ; cap at 4 decimals
FNR_N:
    STA FN_L
FNR_GO:
    LDY #0
FNR_LD:                 ; copy 6 bytes from EWSTK slot to FR0
    LDA EWSTK+1,X
    STA FR0,Y
    INX                 ; (slot byte pointer)
    INY
    CPY #6
    BNE FNR_LD
    LDA FR0             ; check for zero (exponent byte = 0 means the value is 0)
    BEQ FNR_ST          ; zero: skip the rounding and store back
    AND #$80
    STA FN_SGN          ; save the sign bit ($00 or $80)
    LDA FN_L
    BEQ FNR_HALF        ; n=0: skip the scale-up
    JSR FNR_POW         ; FR1 = 10^n (from FNR_PT table)
    LDA #<FMUL
    LDY #>FMUL
    JSR EW_FPCALL       ; FR0 *= 10^n (scale up so whole digits = desired decimals)
    BCS FNR_NUL
FNR_HALF:
    ; add 0.5 with the sign of x so we round away from zero
    LDA FN_SGN          ; $00 (positive) or $80 (negative)
    ORA #$3F            ; exponent for 0.5: $3F (10^-1 in Atari BCD)
    STA FR1             ; FR1[0] = $3F (pos) or $BF (neg)
    LDA #$50            ; mantissa byte 1: 0.5 in BCD
    STA FR1+1
    LDA #0
    STA FR1+2
    STA FR1+3
    STA FR1+4
    STA FR1+5
    LDA #<FADD
    LDY #>FADD
    JSR EW_FPCALL       ; FR0 += 0.5 (or -0.5) = rounds half away from zero
    BCS FNR_NUL
    ; truncate: determine which bytes of FR0 are fractional and zero them
    ; e = (FR0[0] & $7F) - $40 = number of whole base-100 pairs
    LDA FR0
    AND #$7F            ; mask off sign
    SEC
    SBC #$40            ; e = exponent - $40 (-1 means |value| < 1)
    BCC FNR_ZERO        ; e < 0: |value| < 1, zero the whole thing
    CLC
    ADC #2              ; first fractional byte index = e + 2 (FR0[0]=exp, FR0[1..e+1]=whole)
    TAX
FNR_TR:
    CPX #6
    BCS FNR_SC          ; X >= 6: no fractional bytes, skip
    LDA #0
    STA FR0,X           ; zero this fractional byte
    INX
    BNE FNR_TR          ; (BNE always; X cannot reach 0 from 2..6 range)
FNR_ZERO:
    ; |value| < 1 after rounding (or was < 1 to begin with): result is 0
    LDX #5
    LDA #0
FNR_Z:
    STA FR0,X           ; zero all 6 bytes of FR0
    DEX
    BPL FNR_Z
    JMP FNR_ST
FNR_SC:
    ; scale back down if we scaled up
    LDA FN_L
    BEQ FNR_ST          ; n=0: no scale-down needed
    JSR FNR_POW         ; FR1 = 10^n again
    LDA #<FDIV
    LDY #>FDIV
    JSR EW_FPCALL       ; FR0 /= 10^n
    BCS FNR_NUL
FNR_ST:
    ; copy FR0 back to the EWSTK slot
    LDX FN_BX
    LDY #0
FNR_SV:
    LDA FR0,Y
    STA EWSTK+1,X       ; store byte by byte
    INX
    INY
    CPY #6
    BNE FNR_SV
    JMP FN_DONE
FNR_NUL:
    JMP FN_NULL         ; FP overflow / error

; FNR_POW  Set FR1 = 10^FN_L  (FN_L must be 1..4).
;   Looks up a compact 4-byte Atari BCD constant from FNR_PT:
;     [exponent_byte, mantissa_byte1, mantissa_byte2, mantissa_byte3]
;   The last two mantissa bytes are always 0 and are set directly.
;   Index into the table: (FN_L - 1) * 4, so we offset by -4 (FN_L*4-4).
FNR_POW:
    LDA FN_L
    ASL                 ; FN_L * 2
    ASL                 ; FN_L * 4 (4 bytes per table entry)
    TAX
    LDA FNR_PT-4,X      ; base is FNR_PT; offset by -4 since FN_L starts at 1
    STA FR1
    LDA FNR_PT-3,X
    STA FR1+1
    LDA FNR_PT-2,X
    STA FR1+2
    LDA FNR_PT-1,X
    STA FR1+3
    LDA #0
    STA FR1+4
    STA FR1+5
    RTS
; Atari BCD constants for powers of 10 (exponent byte, then 2.5 mantissa digits).
; Atari exponent: $40 = 10^0..10^1, $41 = 10^2..10^3, $42 = 10^4..10^5.
; Mantissa pairs are BCD: $10 = 10 (the digit pair for 10), $01 = 01, etc.
FNR_PT:  dta $40,$10,$00,$00    ; FR1 = 10    (1.0 * 10^1)
         dta $41,$01,$00,$00    ; FR1 = 100   (1.0 * 10^2, BCD mantissa $01 = "01.00")
         dta $41,$10,$00,$00    ; FR1 = 1000  (1.0 * 10^3)
         dta $42,$01,$00,$00    ; FR1 = 10000 (1.0 * 10^4)

; --- a || b ---
; Concatenate two values as text.  Each operand is converted to text via
; FN_TEXT (CHAR is copied directly; INT uses digit-extraction; REAL uses FASC).
; The left operand is at FN_BX (X), the right at FN_BX+8.
; Both are appended to SPOOL starting at FN_T, then FN_SRES sets the slot.
FN_DOCAT:
    LDA FN_PTOP
    STA FN_T            ; remember where this string starts in SPOOL
    JSR FN_TEXT         ; append slot X (left operand) to SPOOL as text
    LDX FN_BX
    TXA
    CLC
    ADC #8              ; advance to right operand slot (FN_BX + 8)
    TAX
    JSR FN_TEXT         ; append slot X (right operand) to SPOOL as text
    JMP FN_SRES         ; set the result slot to SPOOL[FN_T..FN_PTOP)

; --- INVERSE(x) ---
; x as text (like ||) with bit 7 set on every character: ATASCII inverse
; video on the screen.  OF_OUTCH (ENGOUTF.ASM) clears bit 7 again when the
; output goes to an OUTFILE, so exported files get plain text.  A NULL
; argument gives NULL (EW_DO_FN checks that before we get here).
; Entry: X = FN_BX (the argument's slot).
FN_DOINV:
    LDA FN_PTOP
    STA FN_T            ; the string starts here in SPOOL
    JSR FN_TEXT         ; append the argument as text
    LDX FN_T
FNI_LP:
    CPX FN_PTOP         ; X runs over the characters just appended
    BCS FNI_D
    LDA SPOOL,X
    ORA #$80            ; inverse video
    STA SPOOL,X
    INX
    BNE FNI_LP          ; always taken (FN_PTOP <= 255)
FNI_D:
    JMP FN_SRES         ; result = CHAR at SPOOL[FN_T..FN_PTOP)

; --- RAND() ---
; A REAL from 0 up to (not including) 1, new on every evaluation, so it works
; per row in a select list or WHERE (e.g. WHERE RAND() < 0.1 keeps ~10%).
; Built like Atari BASIC's RND: exponent $3F (value = 0.d1d2...d10) and five
; mantissa bytes, each a random BCD pair 00-99 from POKEY's RANDOM (bytes
; with a nibble above 9 are thrown away and read again).  A leading 00 byte is
; shifted out (exponent - 1) so the number is normalized; all zeros = 0.
; Entry: X = FN_BX (result slot; there are no arguments).
FN_DORAND:
    LDA #EWT_REAL
    STA EWSTK,X
    LDA #$3F
    STA EWSTK+1,X       ; exponent: 100^-1
    LDY #5
FNR_LP:
    LDA RANDOM
    STA FN_T
    CMP #$A0
    BCS FNR_LP          ; high digit above 9
    AND #$0F
    CMP #10
    BCS FNR_LP          ; low digit above 9
    LDA FN_T
    STA EWSTK+2,X       ; next mantissa byte
    INX
    DEY
    BNE FNR_LP
    LDX FN_BX
    LDY #5              ; at most 5 shifts
FNR_NRM:
    LDA EWSTK+2,X
    BNE FNR_D           ; first mantissa byte nonzero: normalized
    LDA EWSTK+3,X       ; shift the mantissa left one byte
    STA EWSTK+2,X
    LDA EWSTK+4,X
    STA EWSTK+3,X
    LDA EWSTK+5,X
    STA EWSTK+4,X
    LDA EWSTK+6,X
    STA EWSTK+5,X
    LDA #0
    STA EWSTK+6,X
    DEC EWSTK+1,X       ; exponent - 1
    DEY
    BNE FNR_NRM
    STA EWSTK+1,X       ; all digits 0: the number is 0 (A = 0)
FNR_D:
    JMP FN_DONE

; FN_TEXT  Append the value in EWSTK slot at byte offset X to SPOOL as text.
;   CHAR: copies the characters directly.
;   INT:  converts to signed decimal using repeated subtraction against powers
;         of 10 (10000, 1000, 100, 10), suppressing leading zeros, then units.
;         The I2R_PWL/I2R_PWH tables (ENGREAL.ASM) hold lo/hi bytes of the
;         four powers: 10000, 1000, 100, 10.
;   REAL: calls FASC (via EW_FPCALL to protect ZP $E4/$E8-$ED) to get ASCII
;         digits in LBUFF; copies until bit 7 set on the last digit.
;         INBUFF ($F3/$F4) points to where FASC actually started writing
;         (one byte before LBUFF if the number is negative, to include '-').
;   Preserves nothing; called from FN_DOCAT with X = slot byte offset.
FN_TEXT:
    LDA EWSTK,X
    CMP #EWT_CHAR
    BEQ FNT_CHR
    CMP #EWT_REAL
    BNE FNTB1
    JMP FNT_REAL
FNTB1:
    ; --- INT to decimal ---
    LDA EWSTK+1,X       ; lo byte
    STA FN_VL
    LDA EWSTK+2,X       ; hi byte
    STA FN_VH
    BPL FNT_POS         ; non-negative: skip the minus sign
    LDA #'-'
    JSR FN_PUT          ; emit '-'
    ; negate: 0 - value (two's complement via SEC + two SBC)
    SEC
    LDA #0
    SBC FN_VL
    STA FN_VL
    LDA #0
    SBC FN_VH
    STA FN_VH           ; note: -32768 negates to 32768 which fits in an unsigned 16-bit
FNT_POS:
    LDA #0
    STA FN_LZ           ; FN_LZ = 0 means we have not yet emitted a nonzero digit
    LDY #0              ; Y = power-of-10 index (I2R_PWL/I2R_PWH[0..3] = 10000..10)
FNT_DIG:
    LDA #0
    STA FN_D            ; digit count for this power
FNT_SUB:
    ; subtract I2R_PWL/I2R_PWH[Y] from FN_VH:FN_VL while >= 0
    SEC
    LDA FN_VL
    SBC I2R_PWL,Y       ; subtract lo byte (with borrow)
    TAX                 ; save lo result
    LDA FN_VH
    SBC I2R_PWH,Y       ; subtract hi byte
    BCC FNT_DN          ; underflow: digit is FN_D
    STA FN_VH           ; accept: update running value hi
    STX FN_VL           ;                              lo
    INC FN_D            ; increment digit count
    JMP FNT_SUB
FNT_DN:
    LDA FN_D
    ORA FN_LZ           ; if FN_LZ != 0, we have already started emitting
    BEQ FNT_SKIP        ; digit=0 and no prior nonzero: suppress leading zero
    LDA FN_D
    ORA #'0'            ; convert digit 0-9 to ASCII '0'-'9'
    JSR FN_PUT
    STA FN_LZ           ; FN_LZ is now nonzero: emit zeros from here on
FNT_SKIP:
    INY
    CPY #4
    BNE FNT_DIG         ; processed all four power entries (10000, 1000, 100, 10)
    LDA FN_VL           ; remainder = units digit (always emit, even if 0)
    ORA #'0'
    JMP FN_PUT
FNT_CHR:
    ; --- CHAR: copy characters through (ZP),Y indirect indexed ---
    LDA EWSTK+1,X       ; string pointer lo
    STA $CB
    LDA EWSTK+2,X       ; string pointer hi
    STA $CC
    LDA EWSTK+3,X       ; string length
    STA FN_L
    LDY #0
FNT_CL:
    CPY FN_L
    BCS FNT_CD
    LDA ($CB),Y         ; indirect indexed: fetch character
    JSR FN_PUT
    INY
    BNE FNT_CL
FNT_CD:
    RTS
FNT_REAL:
    ; --- REAL: use FASC to convert FR0 -> ASCII digits in LBUFF ---
    LDY #0
FNT_RL:
    LDA EWSTK+1,X       ; copy 6 bytes of REAL value into FR0
    STA FR0,Y
    INX
    INY
    CPY #6
    BNE FNT_RL
    LDA #<FASC
    LDY #>FASC
    JSR EW_FPCALL       ; call FASC; EW_FPCALL saves/restores $E4, $E8-$ED
    ; FASC sets INBUFF to point one byte before LBUFF if the number is negative
    ; (to include the '-' sign), or to LBUFF itself if positive.
    LDA INBUFF          ; actual start of the FASC string (lo)
    STA FASCP           ; FASCP ($BA/$BB) = safe copy of INBUFF (not in FP ZP)
    LDA INBUFF+1
    STA FASCP+1
    LDY #0
FNT_RC:
    LDA (FASCP),Y       ; read character; FASC sets bit 7 on the last digit
    BMI FNT_RLAST       ; bit 7 set: last character
    JSR FN_PUT
    INY
    BNE FNT_RC
FNT_RLAST:
    AND #$7F            ; strip bit 7 to get the actual printable character
    JMP FN_PUT

; --- dispatch and name tables ---
; FN_JL/FN_JH: lo/hi bytes of each evaluator's address, indexed by function id.
; The ids are FN_COAL=0 through FN_CATID=9; FN_KW dispatches ASC via FNP_GOT2.
FN_JL:   dta <FN_DOCOAL,<FN_DOLEN,<FN_DOUP,<FN_DOLOW,<FN_DOSUBS
         dta <FN_DOABS,<FN_DOROUND,<FN_DOCHR,<FN_DOASC,<FN_DOCAT
         dta <FN_DOINV,<FN_DORAND
FN_JH:   dta >FN_DOCOAL,>FN_DOLEN,>FN_DOUP,>FN_DOLOW,>FN_DOSUBS
         dta >FN_DOABS,>FN_DOROUND,>FN_DOCHR,>FN_DOASC,>FN_DOCAT
         dta >FN_DOINV,>FN_DORAND

; FN_MINA/FN_MAXA: minimum and maximum argument counts per function id.
; Indexed by function id 0..11.
FN_MINA: dta 1,1,1,1,2,1,1,1,1,2,1,0 ; COAL:1 LEN:1 UP:1 LOW:1 SUBS:2 ABS:1 RND:1 CHR:1 ASC:1 CAT:2 INV:1 RAND:0
FN_MAXA: dta 8,1,1,1,3,1,2,1,1,2,1,0 ; COAL:8 LEN:1 UP:1 LOW:1 SUBS:3 ABS:1 RND:2 CHR:1 ASC:1 CAT:2 INV:1 RAND:0

; FN_NL/FN_NH/FN_NID: name string pointers (lo, hi) and function ids.
; FN_NNAMES = 12 entries; LEN and LENGTH both map to id FN_LEN.
FN_NNAMES = 12
FN_NL:   dta <FNN_COAL,<FNN_LEN,<FNN_LENG,<FNN_UP,<FNN_LOW
         dta <FNN_SUBS,<FNN_ABS,<FNN_ROUND,<FNN_CHR,<FNN_ASC
         dta <FNN_INV,<FNN_RAND
FN_NH:   dta >FNN_COAL,>FNN_LEN,>FNN_LENG,>FNN_UP,>FNN_LOW
         dta >FNN_SUBS,>FNN_ABS,>FNN_ROUND,>FNN_CHR,>FNN_ASC
         dta >FNN_INV,>FNN_RAND
FN_NID:  dta FN_COAL,FN_LEN,FN_LEN,FN_UPPER,FN_LOWER
         dta FN_SUBS,FN_ABS,FN_ROUND,FN_CHR,FN_ASC
         dta FN_INV,FN_RAND
FNN_COAL:  dta c'COALESCE',0
FNN_LEN:   dta c'LEN',0
FNN_LENG:  dta c'LENGTH',0
FNN_UP:    dta c'UPPER',0
FNN_LOW:   dta c'LOWER',0
FNN_SUBS:  dta c'SUBSTR',0
FNN_ABS:   dta c'ABS',0
FNN_ROUND: dta c'ROUND',0
FNN_CHR:   dta c'CHR',0
FNN_ASC:   dta c'ASC',0
FNN_INV:   dta c'INVERSE',0
FNN_RAND:  dta c'RAND',0

; --- data ---
FN_PTOP: dta 0          ; next free byte in SPOOL (reset to 0 by EW_EVAL before each expression)
FN_I:    dta 0          ; name-table scan index in FN_PARSE
FN_ID:   dta 0          ; current function id
FN_N:    dta 0          ; argument count
FN_B:    dta 0          ; EWSTK slot index of first argument (= result slot)
FN_BX:   dta 0          ; FN_B * 8: byte offset of first argument in EWSTK
FN_T:    dta 0          ; scratch: char/byte count, SPOOL start position
FN_S:    dta 0          ; scratch: type/size for inference
FN_L:    dta 0          ; scratch: string length, decimal count
FN_SX:   dta 0          ; saved X in FN_PUT
FN_SGN:  dta 0          ; sign byte of REAL ($00 positive, $80 negative) in ROUND
FN_VL:   dta 0          ; INT value lo byte (FN_TEXT digit conversion)
FN_VH:   dta 0          ; INT value hi byte
FN_D:    dta 0          ; current digit count in FN_TEXT digit loop
FN_LZ:   dta 0          ; nonzero after the first nonzero digit (leading-zero suppression)
FN_V:    dta 0,0        ; 2-byte dispatch vector for the evaluator JMP (FN_V)
