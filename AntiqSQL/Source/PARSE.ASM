; =============================================================================
; PARSE.ASM - recursive-descent SQL parser over the tokenizer's records.
;
; Input:  TOKBUF (4-byte records from TOKCORE: TYPE, SUB, START, LEN).
; Output: the PLAN block (see layout below). Names and values are stored as
;         token offsets into TOKBUF (1 byte), not copies of the text.
; Call:   JSR PARSE -> carry clear = OK, carry set = syntax error
;         (ETYPE/EVAL describe it, EPOS = token offset where it happened).
;
; Grammar (keywords are case-insensitive; trailing ';' optional):
;   SELECT [DISTINCT] ('*' | item {',' item}) FROM tref {join}
;          [WHERE cond] [GROUP BY col] [ORDER BY col [ASC|DESC]]
;     item := col | (COUNT|SUM|AVG|MIN|MAX) '(' ('*' | col) ')'
;     join := [INNER] JOIN tref ON cond
;           | (LEFT|RIGHT) [OUTER] JOIN tref ON cond
;           | CROSS JOIN tref
;   INSERT INTO tref ['(' name {',' name} ')'] VALUES '(' lit {',' lit} ')'
;   UPDATE tref SET name '=' expr {',' name '=' expr} [WHERE cond]
;   DELETE FROM tref [WHERE cond]
;   CREATE TABLE tref '(' coldef {',' coldef} ')'
;   ALTER TABLE tref (ADD [COLUMN] coldef | DROP [COLUMN] name)
;   DROP TABLE tref
;     tref   := name [[AS] alias]
;     col    := name ['.' name]          (column, or table/alias.column)
;     coldef := name (INT | REAL | CHAR '(' number ')')
;     lit    := number | string | NULL   (numbers may be negative: -5)
;
;   cond    := andcond {OR andcond}
;   andcond := notcond {AND notcond}
;   notcond := {NOT} primary
;   primary := '(' cond ')' | compare
;   compare := expr (cmpop expr | IS [NOT] NULL | [NOT] LIKE operand)
;              A condition can't START with a parenthesized expression:
;              "(a+1) > 2" reads ( as a condition group; write a+1 > 2.
;   operand := col | number | string | NULL
;
;   expr    := term {('+'|'-') term}     (SET values, comparisons)
;   term    := factor {('*'|'/') factor}
;   factor  := ['-'] ('(' expr ')' | operand)
;
; Conditions and expressions compile to postfix (RPN) bytecode in PL_CODE:
; each rule emits its operator after its operands, e.g. a=1 OR b>2 ->
; COL a NUM 1 EQ COL b NUM 2 GT OR. Each piece of code (a SET value, a join's
; ON, the WHERE) ends with W_END; the plan stores where each one starts.
;
; A column reference is stored as the offset of its first token. If that
; token is followed by '.' and a name, it is table.column.
;
; Errors unwind the whole recursion at once: PARSE saves the stack pointer
; on entry and PERR restores it, so no routine has to check for failure.
; =============================================================================

; --- parser zero page ($E2-$ED; tokenizer uses $CB-$E1) ---
PT     = $E2           ; offset of the current token record in TOKBUF
PSP    = $E3           ; stack pointer saved by PARSE, for the error escape
DEPTH  = $E4           ; '(' nesting depth
ETYPE  = $E5           ; error: ET_KW / ET_SYM / ET_MSG
EVAL   = $E6           ;   keyword id, symbol char, or message number
EPOS   = $E7           ;   token offset where it happened
TMPA   = $E8
TMPB   = $E9
TMPC   = $EA
JT     = $EB           ; join type while parsing a join
PVEC   = $EC           ; /$ED  statement routine, for the dispatch JMP

; --- keyword ids (positions in KWTAB, 1-based) ---
; These IDs are stored as the SUB byte of T_KW token records.
; IDs 1-7 are the statement keywords; the dispatcher uses them as a table index.
; IDs 29-33 are the aggregate functions (K_COUNT..K_MAX), tested as a range.
K_SELECT = 1
K_INSERT = 2
K_UPDATE = 3
K_DELETE = 4
K_CREATE = 5
K_ALTER  = 6
K_DROP   = 7
K_TABLE  = 8
K_FROM   = 9
K_WHERE  = 10
K_INTO   = 11
K_VALUES = 12
K_SET    = 13
K_AND    = 14
K_OR     = 15
K_NOT    = 16
K_NULL   = 17
K_LIKE   = 18
K_IS     = 19          ; IN(19) dropped from KWTAB (never parsed); IS shifts down
K_AS     = 20
K_ORDER  = 21
K_GROUP  = 22
K_BY     = 23
K_ASC    = 24
K_DESC   = 25
K_DISTINCT = 26
K_ADD    = 27
K_COLUMN = 28
K_COUNT  = 29          ; COUNT..MAX (29-33) are the aggregates; tested as a range
K_MAX    = 33
K_INT    = 34
K_CHAR   = 35
K_JOIN   = 36
K_INNER  = 37          ; INNER/LEFT/RIGHT/CROSS = 37-40, in J_ order (K_INNER-1+J_type = kw)
K_LEFT   = 38
K_RIGHT  = 39
K_CROSS  = 40
K_ON     = 41
K_OUTER  = 42
K_REAL   = 43          ; after the join keywords so older ids don't shift
K_IDENTITY = 44        ; AUTO modifier for INT columns (auto-increment)
K_LASTID   = 45        ; LASTID([table]) function: returns schema NEXT_ID

; --- join types stored in PL_TABS[n*4+2] ---
; J_FROM marks the first (FROM) table; J_INNER..J_CROSS mark subsequent joins.
; Relationship to keywords: K_INNER - 1 + J_type = the keyword id for that join type.
J_FROM  = 0            ; first table (from the FROM clause)
J_INNER = 1            ; INNER JOIN (or plain JOIN)
J_LEFT  = 2            ; LEFT [OUTER] JOIN
J_RIGHT = 3            ; RIGHT [OUTER] JOIN (rewritten to LEFT by EJ_PRESWAP)
J_CROSS = 4            ; CROSS JOIN (no ON clause)

; --- error types (ETYPE) and message numbers (EVAL for ET_MSG) ---
; PERR stores ETYPE + EVAL + EPOS, then unwinds the stack.
; SHPERR in ANTIQSQL.ASM formats and displays the error.
ET_KW  = 1             ; "EXPECTED <keyword>": EVAL = keyword id (K_*)
ET_SYM = 2             ; "EXPECTED <char>":    EVAL = ASCII char (e.g. '(', ')')
ET_MSG = 3             ; free-form message:    EVAL = message number M_*
M_CMD    = 1           ; UNKNOWN COMMAND
M_NAME   = 2           ; EXPECTED NAME
M_VALUE  = 3           ; EXPECTED VALUE
M_NUMBER = 4           ; EXPECTED NUMBER
M_OPER   = 5           ; EXPECTED OPERATOR
M_TYPE   = 6           ; EXPECTED INT, REAL OR CHAR
M_ADDDROP = 7          ; EXPECTED ADD OR DROP
M_END    = 8           ; EXPECTED END (trailing garbage after statement)
M_MANY   = 9           ; TOO MANY ITEMS (cols or tables)
M_LONG   = 10          ; EXPRESSION TOO LONG (PL_CODE full)
M_DEEP   = 11          ; TOO MANY ( LEVELS (DEPTH >= MAXDEPTH)

; --- expression bytecode opcodes (stored in PL_CODE, executed by EW_EVAL) ---
; Bytecode is postfix (RPN): operands are pushed, then operators consume them.
; Example: WHERE a=1 OR b>2  ->  W_COL a W_NUM 1 W_EQ W_COL b W_NUM 2 W_GT W_OR W_END
; Opcodes W_COL/W_NUM/W_STR each have one argument byte (token offset) after them.
; Opcodes W_EQ and above have no argument; WNAMES[] in ENGWHERE.ASM starts at W_EQ.
; W_FN (21, defined in ENGFUNC.ASM) has two argument bytes (function id, nargs).
W_END  = 0             ; end-of-expression marker; EW_EVAL stops here
W_COL  = 1             ; push column value: next byte = token offset for col name
W_NUM  = 2             ; push number literal: next byte = token offset
W_STR  = 3             ; push string literal: next byte = token offset
W_EQ   = 4             ; binary == (pop two, push bool); first no-arg opcode
W_NE   = 5             ; binary !=
W_LT   = 6             ; binary <
W_GT   = 7             ; binary >
W_LE   = 8             ; binary <=
W_GE   = 9             ; binary >=
W_LIKE = 10            ; binary LIKE (pattern match; pattern is second operand)
W_ISNULL = 11          ; unary IS [NOT] NULL (pops one value, pushes bool)
W_AND  = 12            ; binary logical AND (short-circuit not done at bytecode level)
W_OR   = 13            ; binary logical OR
W_NOT  = 14            ; unary logical NOT
W_ADD  = 15            ; binary +
W_SUB  = 16            ; binary -
W_MUL  = 17            ; binary *
W_DIV  = 18            ; binary /
W_NEG  = 19            ; unary minus (negates top of stack)
W_NULL = 20            ; push NULL literal
W_LAST = 20            ; last opcode without a following argument byte (W_FN = 21 is next)

; --- plan block layout (PLAN = $5300, 217 bytes through PLAN+216 = $53D8) ---
; The plan is zeroed / initialized by PARSE on entry and filled by the grammar
; routines; the engine reads it via these equates.  Token offsets are single
; bytes indexing into TOKBUF (each record is 4 bytes, so offset is 4*n).
PL_CMD   = PLAN        ; statement keyword id 1-7 (K_SELECT..K_DROP)
PL_FLAGS = PLAN+1      ; F_ flag bits (see below)
PL_GROUP = PLAN+2      ; GROUP BY column token offset; $FF = no GROUP BY
PL_ORDER = PLAN+3      ; ORDER BY column token offset; $FF = no ORDER BY
PL_NCOL  = PLAN+4      ; number of entries in PL_COLS (0 = SELECT * or implied INSERT)
PL_NVAL  = PLAN+5      ; number of entries in PL_VALS
PL_CLEN  = PLAN+6      ; bytes written to PL_CODE so far
PL_WHERE = PLAN+7      ; byte offset within PL_CODE where WHERE code starts; $FF = none
PL_NTAB  = PLAN+8      ; number of entries in PL_TABS (1 = single table, 2 = join)
PL_TABS  = PLAN+9      ; MAXTAB x 4 bytes, one per table reference:
                       ;   [0] NAME: table name token offset
                       ;   [1] ALIAS: alias token offset, $FF if none
                       ;   [2] JOIN type: J_FROM / J_INNER / J_LEFT / J_RIGHT / J_CROSS
                       ;   [3] ON code start in PL_CODE: $FF for J_FROM and J_CROSS
PL_TABLE = PL_TABS     ; alias: first table's NAME token offset (= PL_TABS+0)
PL_COLS  = PLAN+25     ; MAXCOL x 3 bytes, one per selected column or column def:
                       ;   [0] KIND: 0=plain col, K_COUNT..K_MAX=aggregate,
                       ;             K_INT/K_CHAR/K_REAL=column definition type
                       ;   [1] NAME: column ref token offset, $FF = '*'
                       ;   [2] EXTRA: CHAR size token offset for coldef; alias/agg arg;
                       ;             K_IDENTITY if INT AUTO; $FF if none
PL_VALS  = PLAN+73     ; MAXVAL bytes, one per value:
                       ;   INSERT: literal token offset
                       ;   UPDATE: byte offset within PL_CODE where SET expression starts
PL_CODE  = PLAN+89     ; CMAX bytes: postfix expression bytecode (WHERE, ON, SET values,
                       ;   SELECT expressions).  PL_WHERE / PL_TABS[n*4+3] / PL_VALS[n]
                       ;   are offsets into this area.
MAXTAB = 4             ; max table references (2 is the practical limit for joins)
MAXCOL = 16            ; max select/insert columns
MAXVAL = 16            ; max values (INSERT) / SET assignments (UPDATE)
CMAX   = 128           ; max bytecode bytes in PL_CODE
MAXDEPTH = 8           ; max '(' nesting in conditions/expressions

; --- PL_FLAGS bits ---
F_DISTINCT = 1         ; SELECT DISTINCT
F_DESC     = 2         ; ORDER BY ... DESC (single-key; multi-key uses OB_DIR)
F_DROPCOL  = 4         ; ALTER TABLE ... DROP COLUMN (vs. ADD)

; -----------------------------------------------------------------------------
; PARSE  Parse the token buffer (TOKBUF) and build the plan (PLAN/$5300).
; Input:  TOKBUF populated by TOKRUN (TOKCORE.ASM); INBUF = raw input text
; Output: carry clear = OK, PLAN filled; carry set = error (ETYPE/EVAL/EPOS set)
; Clobbers: everything (the grammar routines use ZP freely)
; Note: PARSE saves the stack pointer in PSP at entry.  Any error anywhere in
; the recursive-descent grammar calls PERR, which restores SP from PSP and
; executes a single RTS that returns to PARSE's caller -- no manual cleanup.
; -----------------------------------------------------------------------------
PARSE:
    TSX
    STX PSP             ; save SP so PERR can unwind the whole parse at once
    ; Initialize token position, nesting depth, and global parse state.
    LDA #0
    STA PT              ; PT = token offset: start at TOKBUF[0]
    STA DEPTH           ; paren nesting depth = 0
    STA SX_BARE         ; SX_BARE=0: COMPARE requires an operator (strict expressions)
    STA OB_N            ; no ORDER BY keys yet
    STA OF_MODE         ; no INTO OUTFILE yet
    STA GB_N            ; no GROUP BY keys yet
    STA IS_MODE         ; not an INSERT/CREATE...SELECT variant
    STA PL_NCOL         ; no columns in plan yet
    STA PL_NVAL         ; no values yet
    STA PL_CLEN         ; no bytecode written yet
    STA PL_NTAB         ; no table references yet
    STA PL_FLAGS        ; no flags set
    LDA #$FF
    STA PL_WHERE        ; $FF = no WHERE clause
    STA PL_GROUP        ; $FF = no GROUP BY
    STA PL_ORDER        ; $FF = no ORDER BY
    ; Identify the statement keyword (must be in position 1-7: SELECT..DROP).
    JSR CURKW           ; A = current keyword id, or 0 if not a keyword
    BEQ PBAD            ; 0 = not a keyword: "UNKNOWN COMMAND"
    CMP #K_DROP+1
    BCS PBAD            ; keyword id >= 8: not a statement keyword
    STA PL_CMD          ; store statement id (K_SELECT..K_DROP = 1-7)
    ; Dispatch: index the CMDLO/CMDHI table with PL_CMD (1-based).
    ; CMDLO/CMDHI are split address tables; LDA CMDLO-1,X loads address[id-1].
    TAX
    LDA CMDLO-1,X       ; lo byte of statement routine address
    STA PVEC
    LDA CMDHI-1,X       ; hi byte
    STA PVEC+1
    JSR ADVANCE         ; consume the statement keyword before calling the parser
    JSR PCALL           ; JMP (PVEC): parse the statement body
    LDA #';'
    JSR ACCSYM          ; consume an optional trailing ';' (carry result ignored)
    LDX PT
    LDA TOKBUF,X        ; check that we consumed all tokens
    BNE PEXTRA          ; non-zero type = leftover token: "EXPECTED END"
    CLC
    RTS
PEXTRA:
    LDA #M_END
    BNE PERRM           ; BNE always taken (M_END = 8, non-zero)
PBAD:
    LDA #M_CMD          ; "UNKNOWN COMMAND"
PERRM:
    LDX #ET_MSG         ; free-form message error; fall into PERR
; PERR  Record error and abandon the parse via stack unwind.
; Input: A = EVAL (keyword id, symbol char, or message number); X = ETYPE (1-3)
; Never returns to its direct caller; RTS pops PARSE's return address.
PERR:
    STA EVAL            ; store error detail for SHPERR (ANTIQSQL.ASM)
    STX ETYPE           ; store error type (ET_KW / ET_SYM / ET_MSG)
    LDA PT
    STA EPOS            ; save token position where the error was detected
    LDX PSP             ; recover SP that was saved at PARSE entry
    TXS                 ; restore the stack: drops all JSR frames inside the parse
    SEC                 ; signal failure to PARSE's caller
    RTS                 ; pops PARSE's return address (not PERR's caller)
PCALL:
    JMP (PVEC)          ; indirect jump to statement parser (PVEC set above)

; Split address tables for statement dispatch.  Indexed 1..7 (using CMDLO-1,X).
CMDLO:
    dta <PSELECT,<PINSERT,<PUPDATE,<PDELETE,<PCREATE,<PALTER,<PDROP
CMDHI:
    dta >PSELECT,>PINSERT,>PUPDATE,>PDELETE,>PCREATE,>PALTER,>PDROP

; -----------------------------------------------------------------------------
; Statements -- each called via PCALL (JMP (PVEC)) after ADVANCE consumes
; the statement keyword.  Grammar: see file header above.
; -----------------------------------------------------------------------------

; PSELECT  Grammar: SELECT [DISTINCT] (* | item {, item}) FROM tref {join}
;                   [WHERE cond] [GROUP BY key {, key}]
;                   [ORDER BY key [ASC|DESC] {, ...}]
;                   [LIMIT n]
;                   [INTO OUTFILE('name', TEXT|CSV)]
PSELECT:
    LDA #K_DISTINCT
    JSR ACCKW           ; optional DISTINCT
    BCC SE1
    LDA PL_FLAGS
    ORA #F_DISTINCT
    STA PL_FLAGS
SE1:
    LDA #'*'
    JSR ACCSYM          ; '*' means SELECT all columns (PL_NCOL stays 0)
    BCS SE3             ; consumed '*': skip the item list
SE2:
    JSR SELITEM         ; parse one select item
    LDA #','
    JSR ACCSYM          ; look for ','
    BCS SE2             ; BCS: comma consumed -> more items follow
SE3:
    LDA #K_FROM
    JSR EXPKW           ; FROM is mandatory
    LDA #J_FROM
    JSR TABREF          ; parse first table [alias] -> PL_TABS[0]
    JSR JOINS           ; optional JOIN clauses -> PL_TABS[1..3]
    JSR OPTWHERE        ; optional WHERE cond -> PL_WHERE / PL_CODE
    LDA #K_GROUP
    JSR ACCKW           ; optional GROUP BY
    BCC SE4
    JSR GB_PARSE        ; BY key {, key} (ENGGROUP.ASM)
SE4:
    LDA #K_ORDER
    JSR ACCKW           ; optional ORDER BY
    BCC SE6
    JSR OB_PARSE        ; BY key [ASC|DESC] {, ...} (ENGORDER.ASM)
SE6:
    JMP LM_PARSE        ; optional LIMIT n, then INTO OUTFILE; tail call (ENGOUTF.ASM)

; SELITEM  Parse one SELECT list item.
; Grammar: col | (COUNT|SUM|AVG|MIN|MAX) '(' ('*' | expr) ')' [[AS] alias]
SELITEM:
    JSR CURKW
    CMP #K_COUNT        ; K_COUNT=29..K_MAX=33 is the aggregate range
    BCC SIPLAIN
    CMP #K_MAX+1
    BCS SIPLAIN
    JMP SX_AGG          ; aggregate function -> SX_AGG in ENGEXPR.ASM
SIPLAIN:
    JMP SX_ITEM         ; plain column / expression -> SX_ITEM in ENGEXPR.ASM

; JOINS  Grammar: {[INNER] JOIN tref ON cond | (LEFT|RIGHT) [OUTER] JOIN tref ON cond
;                | CROSS JOIN tref}
; Parses zero or more join clauses; called after the first TABREF.
; Adds a PL_TABS entry per join and writes ON bytecode to PL_CODE.
; JT ($EB) holds the join type constant (J_INNER/J_LEFT/J_RIGHT/J_CROSS).
JOINS:
    JSR CURKW           ; peek at the next keyword
    LDX #J_INNER        ; default: assume INNER
    CMP #K_JOIN
    BEQ JN3             ; plain "JOIN": J_INNER, one ADVANCE
    CMP #K_INNER
    BEQ JN2             ; INNER [JOIN]: J_INNER, one ADVANCE then expect JOIN
    LDX #J_LEFT
    CMP #K_LEFT
    BEQ JN1             ; LEFT [OUTER] JOIN
    LDX #J_RIGHT
    CMP #K_RIGHT
    BEQ JN1             ; RIGHT [OUTER] JOIN
    LDX #J_CROSS
    CMP #K_CROSS
    BEQ JN2             ; CROSS JOIN: no ON clause
    RTS                 ; no recognized join keyword: done
JN1:
    STX JT              ; save LEFT / RIGHT join type
    JSR ADVANCE         ; consume LEFT / RIGHT
    LDA #K_OUTER
    JSR ACCKW           ; optional OUTER keyword (ignored, just for SQL conformance)
    JMP JN2A
JN2:
    STX JT              ; save INNER / CROSS join type
    JSR ADVANCE         ; consume INNER / CROSS
JN2A:
    LDA #K_JOIN
    JSR EXPKW           ; mandatory JOIN keyword (error if missing)
    JMP JN4
JN3:
    STX JT              ; plain JOIN: type already J_INNER
    JSR ADVANCE         ; consume JOIN
JN4:
    LDA JT
    JSR TABREF          ; parse the joined table [alias] -> PL_TABS[PL_NTAB]
    LDA JT
    CMP #J_CROSS
    BEQ JOINS           ; CROSS JOIN has no ON clause; loop for more joins
    LDA #K_ON
    JSR EXPKW           ; ON is mandatory for INNER/LEFT/RIGHT
    ; Record where this table's ON expression starts in PL_CODE.
    ; PL_TABS[PL_NTAB*4+3] = ON code start.  But PL_NTAB was already incremented
    ; by TABREF, so this table is PL_NTAB-1; subtract 1*4 = -4 from the index.
    LDA PL_NTAB         ; PL_NTAB*4 = byte offset for this table's entry in PL_TABS
    ASL                 ; *2
    ASL                 ; *4
    TAX
    LDA PL_CLEN         ; current code length = start of this ON expression
    STA PL_TABS-4+3,X   ; store at PL_TABS[this_table * 4 + 3]  (-4 because NTAB already incremented)
    JSR CONDCODE        ; compile ON cond -> bytecode, appended to PL_CODE
    JMP JOINS           ; check for another join

; PINSERT  Grammar: INSERT INTO tref ['(' name {, name} ')'] VALUES '(' lit {, lit} ')'
;          or:     INSERT INTO tref SELECT ... (IS_PINS takes over if SELECT follows)
; Column names go into PL_COLS (KIND=0, NAME=token, EXTRA=$FF).
; Literal values go into PL_VALS as token offsets.
; IS_PINS (ENGINSEL.ASM) is called early to detect the INSERT..SELECT form;
; if SELECT follows immediately it handles the rest and does not return here.
PINSERT:
    LDA #K_INTO
    JSR EXPKW
    LDA #J_FROM
    JSR TABREF          ; parse table name -> PL_TABS[0]
    JSR IS_PINS         ; check for INSERT INTO t SELECT: if so, IS_PINS does not return
    LDA #'('
    JSR ACCSYM          ; optional column list
    BCC IN2             ; no '(': implied column order (all schema columns in order)
IN1:
    JSR EXPID           ; column name token; A = token offset
    TAX                 ; KIND=0 (plain col), NAME=X, EXTRA=Y=$FF
    LDA #0
    LDY #$FF
    JSR ADDCOL          ; add entry to PL_COLS
    LDA #','
    JSR ACCSYM
    BCS IN1             ; more column names
    LDA #')'
    JSR EXPSYM
IN2:
    LDA #K_VALUES
    JSR EXPKW
    LDA #'('
    JSR EXPSYM
IN3:
    JSR EXPLIT          ; literal token (number, string, NULL, or LASTID); A = token offset
    JSR ADDVAL          ; add token offset to PL_VALS
    LDA #','
    JSR ACCSYM
    BCS IN3             ; more values
    LDA #')'
    JMP EXPSYM          ; tail call: EXPSYM RTS -> caller's RTS

; PUPDATE  Grammar: UPDATE tref SET name=expr {, name=expr} [FROM t ON a=b] [WHERE cond]
; Column names go into PL_COLS; PL_VALS[i] = byte offset in PL_CODE where expr i starts.
; Each expression is compiled to PL_CODE and terminated with W_END.
PUPDATE:
    LDA #J_FROM
    JSR TABREF          ; parse table name -> PL_TABS[0]
    LDA #K_SET
    JSR EXPKW
UP1:
    JSR EXPID           ; column name token; A = token offset
    TAX
    LDA #0
    LDY #$FF
    JSR ADDCOL          ; KIND=0, NAME=X, EXTRA=$FF
    LDA #'='
    JSR EXPSYM
    LDA PL_CLEN         ; record where this SET expression starts in PL_CODE
    JSR ADDVAL          ; PL_VALS[i] = current PL_CLEN (code start)
    JSR EXPR            ; compile the value expression to PL_CODE
    LDA #W_END
    JSR EMITW           ; terminate this SET expression
    LDA #','
    JSR ACCSYM
    BCS UP1             ; another SET assignment
    JMP UP_PFROM        ; optional FROM t ON a=b, then optional WHERE (ENGUPD.ASM)

; PDELETE  Grammar: DELETE FROM tref [WHERE cond]
PDELETE:
    LDA #K_FROM
    JSR EXPKW
    LDA #J_FROM
    JSR TABREF          ; parse table name -> PL_TABS[0]
    JMP OPTWHERE        ; tail call: compile optional WHERE, then return

; PCREATE  Grammar: CREATE TABLE [IF NOT EXISTS] name '(' coldef {',' coldef} ')'
;          Or: CREATE TABLE [IF NOT EXISTS] name AS SELECT ...  (via IS_PCRE).
; DR_IFF = 1 if IF NOT EXISTS clause was present.
; IS_PCRE (ENGINSEL.ASM) is called after the name: if the next token is AS it
; hijacks the parse (never returns here) and treats the rest as a SELECT.
PCREATE:
    LDA #K_TABLE
    JSR EXPKW
    LDA #1
    JSR P_IFX           ; A=1 means CREATE form (IF NOT EXISTS); sets DR_IFF
    JSR IS_PCRE         ; peek for AS SELECT; if found, never returns here
    LDA #'('
    JSR EXPSYM          ; opening '(' of column list
CR1:
    JSR COLDEF          ; parse one column definition -> PL_COLS entry
    LDA #','
    JSR ACCSYM
    BCS CR1             ; comma found: another column follows
    LDA #')'
    JMP EXPSYM          ; tail call: enforce closing ')'

; PALTER  Grammar: ALTER TABLE name (ADD [COLUMN] coldef | DROP [COLUMN] name)
; ADD: adds a PL_COLS entry as COLDEF does (engine executes it via ECREATE path).
; DROP: sets F_DROPCOL flag in PL_FLAGS, then stores the column name as a PL_COLS
;       entry with KIND=0 (the engine uses NAME to find the column in the schema).
PALTER:
    JSR TABNAME         ; TABLE keyword + table name -> PL_TABS[0] (via fall-through)
    LDA #K_ADD
    JSR ACCKW
    BCC AL1             ; not ADD: try DROP
    LDA #K_COLUMN
    JSR ACCKW           ; optional COLUMN keyword (consumed but ignored)
    JMP COLDEF          ; parse the new column definition; tail call
AL1:
    LDA #K_DROP
    JSR ACCKW
    BCC AL2             ; neither ADD nor DROP: error
    LDA PL_FLAGS
    ORA #F_DROPCOL
    STA PL_FLAGS        ; set F_DROPCOL so ENGINE knows this is a DROP COLUMN
    LDA #K_COLUMN
    JSR ACCKW           ; optional COLUMN keyword
    JSR EXPID           ; consume the column name identifier; A = token offset
    TAX                 ; X = name token
    LDA #0
    LDY #$FF
    JMP ADDCOL          ; KIND=0, NAME=X, EXTRA=$FF (engine uses NAME only)
AL2:
    LDA #M_ADDDROP      ; "EXPECTED ADD OR DROP"
    JMP PERRM

; PDROP  Grammar: DROP TABLE [IF EXISTS] name
; DR_IFF = 1 if IF EXISTS was given; makes EDROP silently succeed on missing table.
PDROP:
    LDA #K_TABLE
    JSR EXPKW
    LDA #0
    JSR P_IFX           ; A=0: DROP form (no NOT between IF and EXISTS)
    LDA #J_FROM
    JMP TABREF          ; tail call: parse table name -> PL_TABS[0]

; P_IFX  Parse optional "IF [NOT] EXISTS" clause for CREATE or DROP TABLE.
; Input:  A = 1 for CREATE (expects IF NOT EXISTS), 0 for DROP (expects IF EXISTS)
; Output: DR_IFF = 1 if the clause was found, 0 if not
; Note: "IF" and "EXISTS" are matched as names (via OF_WORD in ENGOUTF.ASM), not
; as keywords, so they can be used as identifiers in other contexts.
; "NOT" is a keyword and must follow "IF" in the CREATE TABLE form.
P_IFX:
    STA DR_NOT          ; DR_NOT=1 means CREATE form (need NOT between IF and EXISTS)
    LDA #0
    STA DR_IFF
    LDA #<DRW_IF
    LDY #>DRW_IF
    JSR OF_WORD         ; try to match and consume the word "IF" (carry set = matched)
    BCC PIX_RTS         ; no "IF": no IF clause
    LDA DR_NOT
    BEQ PIX_EX          ; DR_NOT=0 (DROP): skip the NOT check
    LDA #K_NOT
    JSR EXPKW           ; CREATE form: NOT is mandatory after IF
PIX_EX:
    LDA #<DRW_EX
    LDY #>DRW_EX
    JSR OF_WORD         ; match and consume "EXISTS"
    BCC PIX_BAD         ; "IF" found but "EXISTS" missing: error
    INC DR_IFF          ; DR_IFF = 1: IF [NOT] EXISTS clause present
PIX_RTS:
    RTS
PIX_BAD:
    LDA #M_NAME         ; "IF" without "EXISTS": "EXPECTED NAME"
    JMP PERRM
DRW_IF:  dta c'IF',0   ; null-terminated strings for OF_WORD case-insensitive match
DRW_EX:  dta c'EXISTS',0
DR_IFF:  dta 0          ; 1 = IF [NOT] EXISTS clause was parsed
DR_NOT:  dta 0          ; 1 = CREATE form (requires NOT); 0 = DROP form

; TABNAME  Consumes TABLE keyword then falls through to TABREF.
; Used by CREATE TABLE and ALTER TABLE (which need TABLE then the name).
TABNAME:
    LDA #K_TABLE
    JSR EXPKW           ; consume TABLE keyword; fall through to TABREF
    LDA #J_FROM
; TABREF  Grammar: name [[AS] alias]
; Input:  A = join type (J_FROM, J_INNER, J_LEFT, J_RIGHT, J_CROSS)
; Output: PL_TABS[PL_NTAB] filled: [name, alias, type, $FF]; PL_NTAB incremented
; Alias: "AS name" or bare name (if followed by an identifier, not a keyword/symbol).
; $FF in alias slot means no alias.
TABREF:
    PHA                 ; save join type for later store (stack: [join_type])
    LDA PL_NTAB
    CMP #MAXTAB         ; enforce table limit
    BCC TR0
    JMP ADFULL          ; too many tables -> PERR
TR0:
    JSR EXPID           ; consume and return table name token; A = offset
    PHA                 ; save table name token offset (stack: [join_type, name])
    LDA #K_AS
    JSR ACCKW           ; optional AS keyword
    BCS TR1             ; AS consumed: alias must follow
    LDY #$FF            ; preset alias = $FF (none)
    LDX PT
    LDA TOKBUF,X        ; peek at current token type
    CMP #T_ID
    BNE TR2             ; not an identifier: no alias
    JSR TR_LIM          ; "FROM t LIMIT n": LIMIT is not an alias
    BCS TR2
TR1:
    JSR EXPID           ; consume alias identifier; A = token offset
    TAY                 ; Y = alias token offset
TR2:
    ; Store the PL_TABS entry for this table: [name, alias, join_type, $FF].
    ; PL_NTAB*4 = byte offset within PL_TABS.
    LDA PL_NTAB
    ASL                 ; *2
    ASL                 ; *4
    TAX
    PLA
    STA PL_TABS,X       ; [+0] name token offset
    TYA
    STA PL_TABS+1,X     ; [+1] alias token offset ($FF = none)
    PLA
    STA PL_TABS+2,X     ; [+2] join type (J_*)
    LDA #$FF
    STA PL_TABS+3,X     ; [+3] ON code start ($FF; JOINS fills this in later)
    INC PL_NTAB
    RTS

; TR_LIM  C=1 if the current token is the word LIMIT.  PT is left unchanged
; (OF_WORD consumes on a match, so PT is restored); Y = $FF (no alias).
TR_LIM:
    LDA PT
    PHA
    LDA #<LM_W
    LDY #>LM_W
    JSR OF_WORD
    PLA
    STA PT
    LDY #$FF
    RTS

; COLDEF  Grammar: name (INT [IDENTITY] | REAL | CHAR '(' number ')')
; Parses one column definition from CREATE TABLE or ALTER TABLE ADD.
; Adds a PL_COLS entry: KIND=type keyword, NAME=name token, EXTRA=size/IDENTITY/$FF.
; Note: ACCKW stores the matched keyword id in TMPA; this is needed below to
; check whether the matched type was K_INT (which can have the IDENTITY modifier).
COLDEF:
    JSR EXPID
    PHA                 ; save column name token offset on stack
    LDA #K_INT
    JSR ACCKW           ; try INT; on success: TMPA = K_INT, carry set
    BCS CD0
    LDA #K_REAL
    JSR ACCKW           ; try REAL; on success: TMPA = K_REAL, carry set
    BCC CD1             ; neither: try CHAR
CD0:
    ; INT or REAL: check for optional IDENTITY modifier (INT only).
    PLA                 ; A = column name token (from stack)
    TAX
    STX TMPC            ; save name token in TMPC (ACCKW will clobber X/TMPA)
    LDA TMPA            ; TMPA = the type keyword that ACCKW matched (K_INT or K_REAL)
    CMP #K_INT
    BNE CD0_NOID        ; REAL cannot be IDENTITY
    ; INT: check for optional IDENTITY keyword (auto-increment flag)
    PHA                 ; save K_INT (ACCKW clobbers TMPA and X)
    LDA #K_IDENTITY
    JSR ACCKW           ; try IDENTITY; carry set = matched
    PLA                 ; restore K_INT into A (TMPA may have changed)
    LDX TMPC            ; restore name token (X clobbered by ACCKW)
    BCS CD0_ID          ; carry set: IDENTITY was present
CD0_NOID:
    LDX TMPC            ; A = type kw (K_INT or K_REAL), X = name token, Y = $FF (no EXTRA)
    LDY #$FF
    JMP ADDCOL          ; ADDCOL: KIND=A, NAME=X, EXTRA=Y
CD0_ID:
    LDY #K_IDENTITY     ; EXTRA = K_IDENTITY (AUTO flag)
    JMP ADDCOL          ; KIND=K_INT, NAME=X, EXTRA=K_IDENTITY
CD1:
    ; Must be CHAR; anything else is a type error.
    LDA #K_CHAR
    JSR ACCKW
    BCS CD2
    LDA #M_TYPE         ; "EXPECTED INT, REAL OR CHAR"
    JMP PERRM
CD2:
    ; CHAR(n): parse the size number.
    LDA #'('
    JSR EXPSYM
    JSR EXPNUM          ; A = size token offset
    PHA                 ; save size token (stack: [name, size])
    LDA #')'
    JSR EXPSYM
    PLA                 ; A = size token (EXTRA for CHAR)
    TAY                 ; Y = size token offset
    PLA                 ; A = column name token (from first PHA)
    TAX                 ; X = name token
    LDA #K_CHAR
    JMP ADDCOL          ; KIND=K_CHAR, NAME=X, EXTRA=Y (size token)

; -----------------------------------------------------------------------------
; Condition compiler (WHERE, ON expressions) -> bytecode in PL_CODE
; Grammar: cond := andcond {OR andcond}
;          andcond := notcond {AND notcond}
;          notcond := {NOT} primary
;          primary := '(' cond ')' | compare
;          compare := expr (cmpop expr | IS [NOT] NULL | [NOT] LIKE operand)
; All rules emit postfix bytecode (W_EQ..W_AND..W_OR etc.) via EMITW.
; -----------------------------------------------------------------------------

; OPTWHERE  Parse optional WHERE clause.
; If WHERE found: sets PL_WHERE = current PL_CLEN, then compiles the condition.
; If not found: carry clear -> ORTS (immediate RTS).
OPTWHERE:
    LDA #K_WHERE
    JSR ACCKW           ; try WHERE; carry set = found
    BCC ORTS            ; no WHERE: return with carry clear (ORTS = RTS)
    LDA PL_CLEN
    STA PL_WHERE        ; record where WHERE bytecode starts
; CONDCODE  Compile a complete condition followed by W_END.
; Called for WHERE (from OPTWHERE), ON (from JOINS), and similar.
CONDCODE:
    JSR OREXPR          ; compile the whole condition
    LDA #W_END
    JMP EMITW           ; tail call: append W_END, then return

; OREXPR  Grammar: andcond {OR andcond}
; Emits W_OR after each additional AND-condition (postfix).
OREXPR:
    JSR ANDEXPR         ; compile left-hand AND-condition
OR1:
    LDA #K_OR
    JSR ACCKW           ; look for OR
    BCC ORTS            ; no OR: done
    JSR ANDEXPR         ; compile right-hand AND-condition
    LDA #W_OR
    JSR EMITW           ; emit W_OR (operates on the two results already on stack)
    JMP OR1             ; look for more OR
ORTS:
    RTS

; ANDEXPR  Grammar: notcond {AND notcond}
; Emits W_AND after each additional NOT-condition.
ANDEXPR:
    JSR NOTEXPR         ; compile left-hand NOT-condition
AN1:
    LDA #K_AND
    JSR ACCKW           ; look for AND
    BCC ORTS            ; no AND: done
    JSR NOTEXPR         ; compile right-hand NOT-condition
    LDA #W_AND
    JSR EMITW           ; emit W_AND
    JMP AN1

; NOTEXPR  Grammar: {NOT} primary
; Counts consecutive NOTs iteratively (avoids deep recursion for NOT NOT ...).
; After parsing the primary, emits that many W_NOT opcodes.
NOTEXPR:
    LDA #0
    PHA                 ; push NOT count (starts at 0)
NE1:
    LDA #K_NOT
    JSR ACCKW           ; look for NOT; carry set = found
    BCC NE2             ; no NOT: done counting
    PLA
    ADC #0              ; carry is set: PLA result + 1 (count++)
    PHA                 ; push incremented count
    JMP NE1
NE2:
    JSR PRIMARY         ; compile the primary (comparison or grouped condition)
    PLA                 ; A = NOT count
NE3:
    BEQ ORTS            ; count = 0: done emitting NOTs; BEQ = "if zero, return"
    PHA                 ; save count across EMITW
    LDA #W_NOT
    JSR EMITW           ; emit one W_NOT
    PLA
    SEC
    SBC #1              ; decrement count
    JMP NE3             ; loop until count reaches 0

; PRIMARY  Grammar: '(' cond ')' | compare
; A leading '(' opens a parenthesized sub-condition; otherwise it's a COMPARE.
PRIMARY:
    LDA #'('
    JSR ACCSYM          ; look for '('
    BCC COMPARE         ; no '(': parse a comparison
    JSR DEEPER          ; increment nesting depth (error if too deep)
    JSR OREXPR          ; compile the sub-condition
    JMP CLOSEP          ; expect ')' and decrement depth; then return

; COMPARE  Grammar: expr (cmpop expr | IS [NOT] NULL | [NOT] LIKE operand)
; Compile the left-hand expression first, then check which form follows.
; The W_ opcode is emitted AFTER both operands (postfix/RPN order).
; SX_BARE=1: in a SELECT expression, a bare expr (no operator) is legal.
COMPARE:
    JSR EXPR            ; compile left-hand expression
    LDA #K_IS           ; check for IS [NOT] NULL
    JSR ACCKW
    BCC CM1
    ; IS NULL / IS NOT NULL
    LDA #K_NOT
    JSR ACCKW           ; optional NOT; carry = NOT present
    PHP                 ; P: save carry (NOT flag) across EXPKW
    LDA #K_NULL
    JSR EXPKW           ; NULL is mandatory after IS [NOT]
    LDA #W_ISNULL
    JSR EMITW           ; emit IS NULL opcode
    PLP                 ; restore carry = NOT was present
    BCC PRTS            ; no NOT: done
    LDA #W_NOT
    JMP EMITW           ; IS NOT NULL: emit NOT after IS NULL
CM1:
    LDA #K_NOT          ; check for [NOT] LIKE
    JSR ACCKW           ; optional NOT; carry = NOT present
    PHP                 ; P: save carry (NOT flag) across ACCKW
    LDA #K_LIKE
    JSR ACCKW           ; look for LIKE; carry set = found
    BCC CM2             ; no LIKE: check for plain comparison
    ; [NOT] LIKE
    JSR OPERAND         ; compile the pattern operand (string or column)
    LDA #W_LIKE
    JSR EMITW           ; emit LIKE (operates on expr and pattern)
    PLP                 ; restore carry = NOT was present
    BCC PRTS            ; no NOT: done
    LDA #W_NOT
    JMP EMITW           ; NOT LIKE: emit NOT after LIKE
CM2:
    PLP                 ; restore carry = NOT was present (before LIKE check)
    BCC CM3             ; carry clear = NOT was not consumed: safe to continue
    ; NOT was consumed but LIKE was not found: syntax error
    LDA #K_LIKE
    LDX #ET_KW
    JMP PERR            ; "EXPECTED LIKE"
CM3:
    ; Check whether a comparison operator follows.
    ; SX_BARE=1 (inside a SELECT expression): allow a bare expr without an operator.
    LDA SX_BARE
    BEQ CM4             ; SX_BARE=0: always require an operator; go parse it
    ; SX_BARE=1: only parse a comparison if the next token is a comparison operator.
    LDX PT
    LDA TOKBUF,X        ; peek: is it T_SYM?
    CMP #T_SYM
    BNE PRTS            ; not a symbol: no operator -> return (bare expr is complete)
    LDA TOKBUF+1,X      ; sub byte: which symbol
    LDY #5
CM5:
    CMP OPSUB,Y         ; is it in the comparison-operator list?
    BEQ CM4             ; yes: parse the comparison
    DEY
    BPL CM5             ; DEY + BPL: loop Y=5..0
    RTS                 ; not an operator: bare expr complete (SX_BARE mode)
CM4:
    ; Parse comparison operator and right-hand expression.
    JSR CMPOP           ; A = W_ opcode for the operator; also consumes the token
    PHA                 ; save opcode (EXPR will clobber A)
    JSR EXPR            ; compile right-hand expression
    PLA                 ; restore opcode
    JMP EMITW           ; emit the comparison opcode (postfix: after both operands)

PRTS:
    RTS

; CMPOP  Consume a comparison operator token and return its W_ bytecode opcode.
; Input:  current token must be T_SYM with one of the comparison sub-values
; Output: A = W_ opcode (W_EQ/W_NE/W_LT/W_GT/W_LE/W_GE); token consumed
; Errors: PERRM(M_OPER) if the current token is not a comparison operator
CMPOP:
    LDX PT
    LDA TOKBUF,X        ; token type
    CMP #T_SYM
    BNE CO2             ; not a symbol: error
    LDA TOKBUF+1,X      ; sub byte: the symbol character (or OP_LE/OP_GE/OP_NE)
    LDY #5              ; search OPSUB[5..0] for a match
CO1:
    CMP OPSUB,Y         ; does this symbol match OPSUB[Y]?
    BEQ CO3             ; yes: found at index Y
    DEY
    BPL CO1             ; DEY+BPL: loop Y=5..0; BPL stops when Y wraps to $FF
CO2:
    LDA #M_OPER         ; "EXPECTED OPERATOR"
    JMP PERRM
CO3:
    JSR ADVANCE         ; consume the operator token
    LDA OPCODE,Y        ; parallel table: Y-th operator -> W_ bytecode opcode
    RTS
; Comparison operator symbol sub-bytes and their corresponding W_ opcodes.
; OP_NE='<>', OP_LE='<=', OP_GE='>=' are multi-char ops with synthetic sub-bytes.
OPSUB:
    dta '=',OP_NE,'<','>',OP_LE,OP_GE
OPCODE:
    dta W_EQ,W_NE,W_LT,W_GT,W_LE,W_GE

; -----------------------------------------------------------------------------
; Arithmetic expression compiler (SET values, comparison sides) -> bytecode
; Grammar: expr := term {('+' | '-') term}   (W_ADD, W_SUB emitted postfix)
;          term := factor {('*' | '/') factor} (W_MUL, W_DIV emitted postfix)
;          factor := ['-'] ('(' expr ')' | operand)
; Also handles '||' string concatenation (via FN_CAT in ENGFUNC.ASM).
; -----------------------------------------------------------------------------

; EXPR  Grammar: term {('+' | '-') term}
EXPR:
    JSR TERM            ; compile left-hand term
EX2:
    LDA #'+'
    JSR ACCSYM          ; look for '+'
    BCC EX3             ; not '+': check for '-'
    JSR TERM            ; compile right-hand term
    LDA #W_ADD
    JSR EMITW           ; emit W_ADD (postfix: after both operands)
    JMP EX2             ; loop for more +/- terms
EX3:
    LDA #'-'
    JSR ACCSYM          ; look for '-'
    BCS EX3S            ; found '-': compile subtraction
    JMP FN_CAT          ; check for '||' concatenation (ENGFUNC.ASM); else return
EX3S:
    JSR TERM            ; compile right-hand term
    LDA #W_SUB
    JSR EMITW
    JMP EX2             ; back to EX2 to check for more +/-

; TERM  Grammar: factor {('*' | '/') factor}
TERM:
    JSR FACTOR          ; compile left-hand factor
TM1:
    LDA #'*'
    JSR ACCSYM
    BCC TM2             ; not '*': check for '/'
    JSR FACTOR
    LDA #W_MUL
    JSR EMITW
    JMP TM1
TM2:
    LDA #'/'
    JSR ACCSYM
    BCC PRTS            ; not '/' either: end of term
    JSR FACTOR
    LDA #W_DIV
    JSR EMITW
    JMP TM1             ; back to TM1 to check for more */

; FACTOR  Grammar: ['-'] ('(' expr ')' | operand)
; Handles optional unary minus.  Note: the tokenizer already combines
; '-' + digits into a negative T_NUM token, so -5 arrives as a number.
; An explicit unary minus here handles expressions like -(a+1).
FACTOR:
    LDA #'-'
    JSR ACCSYM          ; optional unary minus; carry = found
    PHP                 ; P: save carry (minus flag) across the sub-expression
    LDA #'('
    JSR ACCSYM          ; look for '(' (grouped sub-expression)
    BCC FA1             ; no '(': parse a plain operand
    JSR DEEPER          ; increment nesting depth (MAXDEPTH check)
    JSR EXPR            ; compile the sub-expression
    JSR CLOSEP          ; expect ')' and decrement depth
    JMP FA2
FA1:
    JSR OPERAND         ; compile a column, number, string, or NULL
FA2:
    PLP                 ; restore carry = unary minus was present
    BCC DRTS            ; no unary minus: return (DRTS = RTS)
    LDA #W_NEG
    JMP EMITW           ; emit W_NEG (negates top of evaluation stack)

; DEEPER  Enter a '(' level.  Errors if already at MAXDEPTH nesting.
; CLOSEP  Exit a ')' level.  Expects ')' token and decrements depth.
DEEPER:
    INC DEPTH
    LDA DEPTH
    CMP #MAXDEPTH+1     ; >= MAXDEPTH+1 means depth exceeded (1-based count)
    BCC DRTS
    LDA #M_DEEP         ; "TOO MANY ( LEVELS"
    JMP PERRM
DRTS:
    RTS
CLOSEP:
    DEC DEPTH
    LDA #')'
    JMP EXPSYM          ; tail call: EXPSYM enforces ')' then returns

; OPERAND  Grammar: col | number | string | NULL | function '(' ... ')'
; Pushes one value onto the evaluation stack (via W_COL/W_NUM/W_STR/W_NULL).
; A column reference emits: W_COL, then the token offset for EXPCOL.
; Number/string emit: W_NUM/W_STR, then the token offset.
; NULL emits: W_NULL (no argument byte).
; A name followed by '(' is dispatched to FN_PARSE (function call).
OPERAND:
    LDX PT
    LDA TOKBUF,X        ; peek at current token type
    CMP #T_ID
    BNE OPN
    ; T_ID: check if the token after this one is '(' (function call).
    LDA TOKBUF+4,X      ; next token type (TOKBUF is 4-byte records, so +4)
    CMP #T_SYM
    BNE OPCOL
    LDA TOKBUF+5,X      ; next token sub = symbol char
    CMP #'('
    BNE OPCOL
    JMP FN_PARSE        ; name '(': parse as a function call (ENGFUNC.ASM)
OPCOL:
    ; Plain column reference: W_COL followed by the column offset.
    LDA #W_COL
    JSR EMITW           ; emit W_COL opcode
    JSR EXPCOL          ; consume [tbl.]col tokens; A = first token offset
    JMP EMITW           ; emit first token offset as the W_COL argument
OPN:
    ; Number, string, or keyword.
    LDY #W_NUM
    CMP #T_NUM
    BEQ OPD1            ; T_NUM: push W_NUM + offset
    LDY #W_STR
    CMP #T_STR
    BEQ OPD1            ; T_STR: push W_STR + offset
    CMP #T_KW
    BNE OPE             ; not a keyword: "EXPECTED VALUE"
    LDA TOKBUF+1,X      ; keyword sub-type
    CMP #K_NULL
    BEQ OPNUL
    JMP FN_KW           ; keyword with '(' might be a function (e.g. ASC(x); ENGFUNC.ASM)
OPNUL:
    JSR ADVANCE         ; consume the NULL keyword token
    LDA #W_NULL
    JMP EMITW           ; W_NULL has no argument byte
OPE:
    LDA #M_VALUE        ; "EXPECTED VALUE"
    JMP PERRM
OPD1:
    ; Number or string: emit opcode Y, then emit the token offset.
    TYA
    JSR EMITW           ; emit W_NUM or W_STR opcode
    LDA PT
    JSR EMITW           ; emit current token offset as the argument
    JMP ADVANCE         ; consume the token; tail call

; EMITW  Append byte A to the bytecode stream in PL_CODE.
; Input:  A = opcode or argument byte to append
; Output: PL_CLEN incremented; A preserved; PERR if already at CMAX (too long)
; Clobbers: X
EMITW:
    LDX PL_CLEN
    CPX #CMAX           ; PL_CODE can hold CMAX bytes
    BCS EW1             ; at or past limit: error
    STA PL_CODE,X       ; store byte at current write position
    INC PL_CLEN         ; advance write pointer
    RTS
EW1:
    LDA #M_LONG         ; "EXPRESSION TOO LONG"
    JMP PERRM

; -----------------------------------------------------------------------------
; Token helpers -- consume, peek, and validate tokens from TOKBUF.
; All operate on the current token pointer PT.  TOKBUF records are 4 bytes:
;   [PT+0] type, [PT+1] sub, [PT+2] START (1-based pos in INBUF), [PT+3] LEN.
; -----------------------------------------------------------------------------

; CURKW  Return the keyword id of the current token, or 0 if it is not a keyword.
; Input:  PT = current token offset in TOKBUF
; Output: A = keyword id if current token is T_KW; A = 0 otherwise
; Clobbers: X
CURKW:
    LDX PT
    LDA TOKBUF,X        ; token type
    CMP #T_KW
    BNE CK0
    LDA TOKBUF+1,X      ; keyword sub-type (K_SELECT, K_FROM, ...)
    RTS
CK0:
    LDA #0
    RTS

; ADVANCE  Move PT to the next token (each record is 4 bytes).
; Stays at the current token if it is T_END (type 0) so callers cannot walk past EOF.
; Preserves A and Y (useful after ACCKW/ACCSYM which return a value in A).
ADVANCE:
    PHA                 ; save A across the update
    LDX PT
    LDA TOKBUF,X        ; peek at current token type
    BEQ AD1             ; T_END (0): do not advance
    TXA
    CLC
    ADC #4              ; next record = current offset + 4 bytes
    STA PT
AD1:
    PLA                 ; restore A
    RTS

; ACCKW   If current token is keyword A, consume it and return carry set.
;         Otherwise leave PT unchanged and return carry clear.
; ACCSYM  Same but for symbol tokens (T_SYM); A = symbol char or OP_LE/OP_GE/OP_NE.
; Both share the ACC body; ACCKW branches to ACC with X=T_KW (BNE is always taken).
; Side effect: saves A to TMPA and X (token type) to TMPB (used by EXPKW/EXPSYM).
ACCKW:
    LDX #T_KW
    BNE ACC             ; always taken (BNE on non-zero constant)
ACCSYM:
    LDX #T_SYM
ACC:
    STA TMPA            ; save expected sub-value
    STX TMPB            ; save expected token type
    LDX PT
    LDA TOKBUF,X        ; current token type
    CMP TMPB
    BNE ACNO            ; wrong type: no match
    LDA TOKBUF+1,X      ; current token sub
    CMP TMPA
    BNE ACNO            ; wrong sub: no match
    JSR ADVANCE         ; consume the matching token
    SEC                 ; carry = matched
    RTS
ACNO:
    CLC                 ; carry clear = not matched (PT unchanged)
    RTS

; EXPKW   Like ACCKW, but errors (PERR) if the keyword is not present.
; EXPSYM  Like ACCSYM, but errors if the symbol is not present.
; Input:  A = expected keyword id or symbol char (also left in TMPA by ACC)
; On error: PERR with error type ET_KW or ET_SYM and the expected value in A.
EXPKW:
    JSR ACCKW
    BCS EX1             ; matched: return
    LDA TMPA            ; the value we expected (set by ACC)
    LDX #ET_KW          ; PERR will print "EXPECTED keyword TMPA"
    JMP PERR
EXPSYM:
    JSR ACCSYM
    BCS EX1
    LDA TMPA
    LDX #ET_SYM         ; PERR will print "EXPECTED symbol TMPA"
    JMP PERR
EX1:
    RTS

; EXPCOL  Grammar: col := name ['.' name]
; Consumes a column reference (optionally table-qualified, e.g. T.COL).
; Returns A = offset of the FIRST name token (the table name or bare column name).
; If '.' is present the second name is consumed but its offset is not returned;
; the engine uses only the first token offset to locate the column in the plan.
EXPCOL:
    JSR EXPID           ; consume first name; A = offset
    PHA                 ; save first name offset
    LDA #'.'
    JSR ACCSYM          ; optional '.' (table.column form)
    BCC EC1             ; no '.': single-name column
    JSR EXPID           ; consume column name after the dot (offset discarded)
EC1:
    PLA                 ; restore first name token offset
    RTS

; EXPID   Current token must be an identifier (T_ID); consume it, A = offset.
; EXPNUM  Current token must be a number (T_NUM); consume it, A = offset.
; Both share EXPT; on mismatch: PERRM with M_NAME or M_NUMBER.
EXPID:
    LDA #T_ID
    LDY #M_NAME         ; error message if mismatch
    BNE EXPT            ; always taken
EXPNUM:
    LDA #T_NUM
    LDY #M_NUMBER
EXPT:
    LDX PT
    CMP TOKBUF,X        ; check token type matches expected
    BNE EXPTE
    TXA                 ; A = current token offset
    JMP ADVANCE         ; consume the token; tail call (ADVANCE preserves A)
EXPTE:
    TYA                 ; A = error message id
    JMP PERRM

; EXPLIT  Current token must be a literal (number, string, NULL, or LASTID); consume it.
; Returns A = token offset.  LASTID(tablename) is consumed entirely; A = LASTID offset.
; Special: LASTID is the K_LASTID keyword, optionally followed by '(' tablename ')'.
; The engine uses LASTID token offset as a sentinel when processing INSERT values.
EXPLIT:
    LDX PT
    LDA TOKBUF,X        ; current token type
    CMP #T_NUM
    BEQ EL1             ; number literal
    CMP #T_STR
    BEQ EL1             ; string literal
    CMP #T_KW
    BNE EL2             ; not a keyword: error
    LDA TOKBUF+1,X      ; keyword id
    CMP #K_NULL
    BEQ EL1             ; NULL keyword: treat as a literal
    CMP #K_LASTID
    BNE EL2             ; unknown keyword: error
    ; LASTID [(tablename)] -- consume the keyword and optional arg
    TXA                 ; save LASTID token offset before ADVANCE updates PT
    PHA
    JSR ADVANCE         ; consume LASTID keyword
    LDA #'('
    JSR ACCSYM          ; optional '(' (no error if absent)
    BCC EL_LID_DONE     ; no '(': bare LASTID form
    JSR EXPID           ; consume tablename inside the parentheses
    LDA #')'
    JSR EXPSYM          ; closing ')' is mandatory if '(' was present
EL_LID_DONE:
    PLA                 ; A = LASTID token offset (what ADDVAL stores)
    RTS
EL2:
    LDA #M_VALUE        ; "EXPECTED VALUE"
    JMP PERRM
EL1:
    TXA                 ; A = current token offset
    JMP ADVANCE         ; consume it; tail call

; ADDCOL  Append one entry to PL_COLS.
; Input:  A = KIND keyword id (K_INT/K_REAL/K_CHAR or 0), X = NAME token offset,
;         Y = EXTRA (K_IDENTITY, size token, or $FF for none)
; Output: PL_NCOL incremented; PERR if already at MAXCOL (M_MANY = "TOO MANY ITEMS")
; PL_COLS entries are 3 bytes each: [KIND][NAME][EXTRA].
ADDCOL:
    STA TMPA            ; save KIND
    STX TMPB            ; save NAME
    STY TMPC            ; save EXTRA
    LDA PL_NCOL
    CMP #MAXCOL         ; max 16 columns (MAXCOL from PL_ constants)
    BCS ADFULL
    ASL                 ; PL_NCOL * 2
    ADC PL_NCOL         ; + PL_NCOL = * 3 (carry clear: NCOL < 16)
    TAX                 ; X = byte offset within PL_COLS
    LDA TMPA
    STA PL_COLS,X       ; PL_COLS[i].KIND
    LDA TMPB
    STA PL_COLS+1,X     ; PL_COLS[i].NAME
    LDA TMPC
    STA PL_COLS+2,X     ; PL_COLS[i].EXTRA
    INC PL_NCOL
    RTS
ADFULL:
    LDA #M_MANY         ; "TOO MANY ITEMS"
    JMP PERRM

; ADDVAL  Append one entry to PL_VALS.
; Input:  A = value: token offset (INSERT literal) or bytecode start (UPDATE SET expr).
; Output: PL_NVAL incremented; PERR if at MAXVAL (falls into ADFULL -> M_MANY).
ADDVAL:
    LDX PL_NVAL
    CPX #MAXVAL         ; max MAXVAL value slots
    BCS ADFULL          ; reuse ADFULL above (same error message)
    STA PL_VALS,X
    INC PL_NVAL
    RTS

; -----------------------------------------------------------------------------
; Message string tables for ET_MSG errors (M_* constants index into these).
; PERR with ET_MSG: looks up PMSGLO[A-1] / PMSGHI[A-1] to get the string pointer.
; Strings are null-terminated ASCII (not ATASCII; OUTS handles the difference).
; Index: M_CMD=1..M_DEEP=11; subtract 1 to get the 0-based table index.
; -----------------------------------------------------------------------------
PMSGLO:
    dta <PM1,<PM2,<PM3,<PM4,<PM5,<PM6,<PM7,<PM8,<PM9,<PM10,<PM11
PMSGHI:
    dta >PM1,>PM2,>PM3,>PM4,>PM5,>PM6,>PM7,>PM8,>PM9,>PM10,>PM11
PM1:  dta c'UNKNOWN COMMAND',0       ; M_CMD     = 1
PM2:  dta c'EXPECTED NAME',0         ; M_NAME    = 2
PM3:  dta c'EXPECTED VALUE',0        ; M_VALUE   = 3
PM4:  dta c'EXPECTED NUMBER',0       ; M_NUMBER  = 4
PM5:  dta c'EXPECTED OPERATOR',0     ; M_OPER    = 5
PM6:  dta c'EXPECTED INT, REAL OR CHAR',0 ; M_TYPE = 6
PM7:  dta c'EXPECTED ADD OR DROP',0  ; M_ADDDROP = 7
PM8:  dta c'EXPECTED END',0          ; M_END     = 8
PM9:  dta c'TOO MANY ITEMS',0        ; M_MANY    = 9
PM10: dta c'EXPRESSION TOO LONG',0   ; M_LONG    = 10
PM11: dta c'TOO MANY ( LEVELS',0     ; M_DEEP    = 11
