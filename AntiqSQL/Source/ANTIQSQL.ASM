; =============================================================================
; ANTIQSQL.ASM - AntiqSQL v1.0, a standalone SQL shell (no BASIC), Atari DOS executable
;
; Load from DOS 2.x: L (binary load) H1:ANTIQSQL.XEX - it runs automatically.
; Prompts "SQL>", tokenizes and parses the line, and shows the parse plan.
; Commands (typed alone, any case):
;   EXIT or DOS   return to DOS ("M" run at address 2800 restarts the shell)
;   TOKENS        toggle the token listing before each plan
;
; Tokenizer: TOKCORE.ASM (token record format documented there).
; Parser:    PARSE.ASM (plan layout and grammar documented there).
; Zero page: shell $80-$92, engine $93-$A1, tokenizer $CB-$E1, parser $E2-$ED
; (all free without BASIC).  $D4-$FF is also the OS FP ROM's work area, so
; nothing that must survive FASC/AFP may live there.  Full map: MEMMAP.TXT.
; =============================================================================

    icl 'TOKEQU.ASM'

; --- default device for .DRIVE and .TEMP ---
; Plain build: H1: (Altirra H: device).  Distribution build for real hardware:
;   mads ANTIQSQL.ASM -o:..\ANTIQSQL.XEX -l:antiqsql.lst -d:RELEASE=1   -> D1:
; build.bat makes the RELEASE build.  The banner shows which one this is.
    .ifndef RELEASE
DEFDRV = 'H'
    .else
DEFDRV = 'D'
    .endif

; --- OS ---
DOSVEC = $000A         ; DOS entry vector; JMP (DOSVEC) exits to DOS
CIOV   = $E456         ; CIO entry: LDX #channel_offset; STA ICCOM,X; JSR CIOV
ICCOM  = $0342         ; IOCB #0 command (E: screen editor, opened by the OS at boot)
ICBAL  = $0344         ; IOCB #0 buffer address low
ICBAH  = $0345         ;   buffer address high
ICBLL  = $0348         ; IOCB #0 buffer length low (bytes read/written on return)
ICBLH  = $0349         ;   buffer length high (usually 0 for reads up to 255 bytes)
C_GETREC = 5           ; CIO command: get record (reads until EOL $9B)
C_PUTREC = 9           ; CIO command: put record (appends EOL automatically)
C_PUTCH  = 11          ; CIO command: put characters (no EOL appended; we include it)
EOL    = $9B           ; Atari ATASCII end-of-line; terminates CIO GET RECORD

; --- shell zero page ($80-$93: 100% safe from OS, CIO, and FP ROM) ---
CJ     = $80           ; plan display: bytecode index
PTOFF  = $81           ; PRTOK: token offset
SHOWTK = $82           ; nonzero = list tokens before the plan
MSGP   = $83           ; /$84  string pointer for OUTS
TP     = $85           ; offset of the current token record (LISTTOK)
RTY    = $86           ; a token record: type
RSB    = $87           ;   sub
RST    = $88           ;   start (1-based)  - also OUTSRC's input
RLN    = $89           ;   length           - also OUTSRC's input
OLEN   = $8A           ; chars in OBUF (now safe from FASC/AFP!)
DVAL   = $8B           ; OUTDEC scratch
DDIV   = $8C
DFLG   = $8D
OUTY   = $8E           ; OUTC saves Y here (now safe from FASC/AFP!)
CI     = $8F           ; plan display: item index
CK     = $90           ;   column KIND
CN     = $91           ;   column NAME
CX     = $92           ;   column EXTRA

; --- shell keyword ids ---
; K_IDENTITY = 44 and K_LASTID = 45 are defined in PARSE.ASM with the type keywords
; EXIT, DOS, TOKENS removed from KWTAB; all shell commands now use '.' meta-command syntax

; --- buffers (not saved in the file) ---
INBUF  = $5000         ; input line, 256 bytes
TOKBUF = $5100         ; token records, 256 bytes
OBUF   = $5200         ; output line, 256 bytes
PLAN   = $5300         ; parse plan, 217 bytes (layout in PARSE.ASM)

    opt h+             ; Atari DOS executable (load headers)
    ORG $2800

; -----------------------------------------------------------------------------
; Main loop
; Run from DOS with the binary load ("L H1:ANTIQSQL.XEX").  After loading, DOS
; executes at the run address (START).  Typing "M 2800" in DOS restarts it.
; -----------------------------------------------------------------------------
LMARGN = $52            ; OS left margin; 0 = column 0 (use full 40-col width)

; =============================================================================
; START  Program entry point.  Initialises output state, prints banner, falls
; through to PROMPT.  Never returns; exits via JMP (DOSVEC) or machine reset.
; =============================================================================
START:
    LDA #0
    STA LMARGN          ; left margin 0 = full-width output (default is 2)
    STA OLEN            ; output buffer starts empty
    STA SHOWTK          ; token listing off by default
    LDA #<BANNER
    LDY #>BANNER
    JSR OUTS
    JSR FLUSH           ; print the banner line
    JSR DB_CHK          ; warn if DOS allows too few open files (see DB_CHK below)
    JSR AX_RUN          ; run AUTOEXEC.SQL if present (ENGSCR.ASM); returns only if absent

; =============================================================================
; PROMPT  Top of the interactive REPL.  Prints "SQL>", reads a line, tokenizes
; it, and dispatches: meta-commands go to DOMETA, SQL goes through PARSE then
; ENGINE.  Errors print a message and loop back here.
;
; DL_INMETA flag: when a .LOAD script's meta-command (e.g. .SCHEMA) calls into
; DOMETA which ends with "JMP PROMPT", PROMPT checks this flag and redirects to
; DLM_BACK (ENGSCR.ASM) to resume the script rather than the interactive loop.
; =============================================================================
PROMPT:
    LDA DL_INMETA       ; nonzero = a script meta-command is completing
    BEQ PR_MAIN
    JMP DLM_BACK        ; resume the script (ENGSCR.ASM)
PR_MAIN:
    STA PG_CNT          ; A=0 from the BEQ above; reset page-line counter each statement
    JSR FLUSH           ; blank line before each new prompt
    LDA #<PRMSG
    LDY #>PRMSG
    JSR OUTS
    LDA #C_PUTCH        ; print "SQL>" WITHOUT EOL so cursor stays on the line
    JSR CIOOUT

    ; Read a line from E: (screen editor) into INBUF
    LDX #0
    LDA #C_GETREC       ; GET RECORD reads until EOL $9B
    STA ICCOM
    LDA #<INBUF
    STA ICBAL
    LDA #>INBUF
    STA ICBAH
    LDA #255            ; max chars to read (INBUF is 256 bytes)
    STA ICBLL
    STX ICBLH           ; high byte = 0 (length fits in one byte)
    JSR CIOV
    BMI PROMPT          ; negative status = BREAK key or CIO error; re-prompt
    LDX ICBLL           ; ICBLL = bytes actually read (including the EOL)
    DEX                 ; subtract 1 to exclude the EOL from SLEN
    STX SLEN
    JSR DLM_PRECHK      ; .PRINT/.PAUSE/.VACUUM on raw text (before tokenizing)

    ; Tokenize INBUF into TOKBUF
    LDA #<INBUF
    STA SRC             ; tokenizer source: the input line
    LDA #>INBUF
    STA SRC+1
    LDA #<TOKBUF
    STA OUT             ; tokenizer output: 4-byte records into TOKBUF
    LDA #>TOKBUF
    STA OUT+1
    LDA #<KWTAB
    STA KWBASE          ; keyword list at KWTAB (in the $5E00 static segment)
    LDA #>KWTAB
    STA KWBASE+1
    JSR TOKRUN
    LDA RETHI
    BEQ TOKOK           ; RETHI = 0: success
    JSR LISTTOK         ; tokenizer error: list tokens up to the error record
    JMP SHERR           ; then print the error message

TOKOK:
    LDA RETLO
    BNE TK3
    JMP PROMPT          ; zero tokens (blank line): just re-prompt

TK3:
    LDA TOKBUF          ; first token type: is it T_SYM?
    CMP #T_SYM
    BNE TK3A
    LDA TOKBUF+1        ; SUB byte of T_SYM: is it '.'?
    CMP #'.'
    BNE TK3A
    JMP DOMETA          ; meta-command (DOMETA is in META.ASM)
TK3A:
    LDA SHOWTK
    BEQ TK4
    LDA RETLO           ; SHOWTK on: print token count + "TOKENS"
    JSR OUTDEC
    LDA #<TOKMSG
    LDY #>TOKMSG
    JSR OUTS
    JSR FLUSH
    JSR LISTTOK         ; list all tokens (LISTTOK also checks for errors)
TK4:
    JSR PARSE           ; parse TOKBUF; fills PLAN; C=1 on syntax error
    BCS TK5
    JSR ENGINE          ; execute the plan; C=1 on engine error (A = EM_ code)
    BCS TKENG
;   JSR SHOWPLAN        ; plan display (available for debugging; suppressed in production)
    JMP PROMPT
TK5:
    JMP SHPERR          ; syntax error: format and print the parse error
TKENG:
    TAX                 ; save EM_ code; TAX preserves the value and updates N/Z
    JSR ENG_EMSG        ; print engine error message (ENGSCR.ASM); flushes output
    JMP PROMPT

; =============================================================================
; LISTTOK  Walk TOKBUF, optionally printing each token (when SHOWTK is set).
;
; If SHOWTK != 0, prints one line per token in the form:
;   "TYPE sub text"  e.g. "KW  #1 SELECT" or "ID     orders"
; The 4-char TYPE name comes from TYNAMES (indexed by type * 4).
; For keywords, an extra "#N" shows the keyword id.
;
; Returns: C=0 when it reaches T_END (end of token list, no error)
;          C=1 when it reaches T_ERR (tokenizer error)
;            RSB = error code, RST = 1-based position in INBUF
;
; Clobbers: TP, RTY, RSB, RST, RLN, A, X, Y.
; =============================================================================
LISTTOK:
    LDA #0
    STA TP              ; TP = offset into TOKBUF, starts at first record
LTNEXT:
    LDX TP              ; load the 4-byte record at TOKBUF+TP into RTY/RSB/RST/RLN
    LDA TOKBUF,X
    STA RTY             ; token type
    LDA TOKBUF+1,X
    STA RSB             ; sub (keyword id / operator code / error code)
    LDA TOKBUF+2,X
    STA RST             ; start position (1-based)
    LDA TOKBUF+3,X
    STA RLN             ; length in INBUF
    LDA RTY
    CMP #T_ERR
    BEQ LTERR           ; T_ERR ($FF): error record; return C=1
    CMP #T_END
    BNE LTTOK           ; not T_END: a valid token
    CLC                 ; T_END (0): end of list; return C=0
    RTS
LTERR:
    SEC                 ; T_ERR: error; RSB/RST hold code and position
    RTS
LTTOK:
    LDA SHOWTK
    BEQ LTSKIP          ; SHOWTK = 0: don't print, just advance TP
    LDA RTY
    ASL                 ; RTY * 4 = offset into TYNAMES (each name is 4 chars)
    ASL
    TAX
    LDY #4
LTTY:
    LDA TYNAMES,X       ; print the 4-char type name (e.g. "KW  ", "ID  ", "NUM ")
    JSR OUTC
    INX
    DEY
    BNE LTTY
    LDA RTY
    CMP #T_KW
    BNE LTSP
    LDA #'#'            ; keyword: also print "#id" to show which keyword it is
    JSR OUTC
    LDA RSB             ; RSB = keyword id for T_KW
    JSR OUTDEC
LTSP:
    LDA #' '
    JSR OUTC
    JSR OUTSRC          ; print the token's raw text from INBUF (RST/RLN set above)
    JSR FLUSH
LTSKIP:
    LDA TP
    CLC
    ADC #4              ; advance to the next 4-byte record
    STA TP
    JMP LTNEXT

; =============================================================================
; SHERR  Print a tokenizer error: "ERROR n: message AT pos", echo the input
; line, and show a '^' under the error position.  Then re-prompts.
; Inputs: RSB = error code (1-3), RST = 1-based position in INBUF.
; =============================================================================
SHERR:
    LDA #<ERRMSG
    LDY #>ERRMSG
    JSR OUTS
    LDA RSB
    JSR OUTDEC
    LDA #':'
    JSR OUTC
    LDA #' '
    JSR OUTC
    LDX RSB
    LDA ERRLO-1,X
    LDY ERRHI-1,X
    JSR OUTS
    LDA #<ATMSG
    LDY #>ATMSG
    JSR OUTS
    LDA RST
    JSR OUTDEC
    JSR FLUSH
    LDA RST
    JSR SHOWPOS
    JMP PROMPT

; =============================================================================
; SHPERR  Print a parser error: "SYNTAX ERROR: detail", echo the input line,
; and show a '^' under the first char of the offending token.  Re-prompts.
; Inputs: ETYPE = error type (ET_KW / ET_MSG / other), EVAL = keyword id or
; message number, EPOS = token offset in TOKBUF of the bad token.
; =============================================================================
SHPERR:
    LDA #<SYNMSG
    LDY #>SYNMSG
    JSR OUTS
    LDA ETYPE
    CMP #ET_MSG
    BEQ SP3
    LDA #<EXPMSG        ; "EXPECTED " + keyword or symbol
    LDY #>EXPMSG
    JSR OUTS
    LDA EVAL            ; EVAL = keyword id (ET_KW) or the expected char (other)
    LDX ETYPE
    CPX #ET_KW
    BNE SP2
    JSR PRKW            ; ET_KW: print the keyword name by id
    JMP SP4
SP2:
    JSR OUTC            ; ET_SYM or similar: print the single expected char
    JMP SP4
SP3:
    LDX EVAL            ; ET_MSG: EVAL is a 1-based message index into PMSGLO/PMSGHI
    LDA PMSGLO-1,X      ; -1 because EVAL is 1-based
    LDY PMSGHI-1,X
    JSR OUTS
SP4:
    JSR FLUSH
    LDX EPOS
    LDA TOKBUF+2,X
    JSR SHOWPOS
    JMP PROMPT

; =============================================================================
; SHOWPOS  Echo the input line (INBUF, SLEN chars) on one line, then print
; a second line with a '^' pointing at 1-based column A.
; Clobbers A, X, RST, RLN.
; =============================================================================
SHOWPOS:
    PHA                 ; save the column position
    LDA #1
    STA RST             ; OUTSRC: start at column 1
    LDA SLEN
    STA RLN             ; OUTSRC: print SLEN chars
    JSR OUTSRC          ; echo the input line
    JSR FLUSH
    PLA
    TAX                 ; X = target column (1-based)
SPOS1:
    DEX                 ; count down from X to 1
    BEQ SPOS2           ; reached the target column: print the caret
    LDA #' '
    JSR OUTC
    JMP SPOS1           ; JMP is range-safe (BNE would reach SPOS2 too early for X=0)
SPOS2:
    LDA #'^'
    JSR OUTC
    JMP FLUSH

; =============================================================================
; SHOWPLAN  Pretty-print the parsed plan in PLAN for debugging.
; Currently disabled (call is commented out in TK4).  Reads PL_CMD, PL_FLAGS,
; PL_NTAB, PL_TABS, PL_NCOL, PL_COLS, PL_VALS, PL_WHERE, PL_GROUP, PL_ORDER.
; Example output:
;   PLAN: SELECT DISTINCT
;     TABLE:  orders o
;     JOIN:   LEFT customers c ON o.cid c.id =
;     COLS:   o.id, COUNT(*)
;     WHERE:  o.qty 5 > c.name NULL ISNULL NOT AND   (postfix bytecode)
;     ORDER:  o.id DESC
; =============================================================================
SHOWPLAN:
    LDA #<PLMSG
    LDY #>PLMSG
    JSR OUTS
    LDA PL_CMD
    JSR PRKW
    LDA PL_FLAGS
    AND #F_DISTINCT
    BEQ SH1
    LDA #<DISTMSG
    LDY #>DISTMSG
    JSR OUTS
SH1:
    JSR FLUSH

    ; Tables: "TABLE: name [alias]", then one "JOIN:" line per joined table
    LDA #0
    STA CI
SHT1:
    LDA CI
    CMP PL_NTAB
    BCS SHT4            ; CI >= NTAB: done with table lines
    ASL
    ASL                 ; CI * 4 = offset into PL_TABS (4 bytes per entry)
    TAX
    LDA PL_TABS+2,X     ; join type: 0 = main table, 1-4 = INNER/LEFT/RIGHT/CROSS
    STA CK
    BNE SHT2
    LDA #<TABMSG
    LDY #>TABMSG
    JSR OUTS
    JMP SHT3
SHT2:
    LDA #<JOINMSG
    LDY #>JOINMSG
    JSR OUTS
    LDA CK              ; join type 1-4 maps to K_INNER/LEFT/RIGHT/CROSS
    CLC
    ADC #K_INNER-1      ; add offset so 1 -> K_INNER, 2 -> K_LEFT, etc.
    JSR PRKW            ; print the join keyword by id
    LDA #' '
    JSR OUTC
SHT3:
    LDA CI
    ASL
    ASL
    TAX
    LDA PL_TABS,X
    JSR PRTOK           ; table name
    LDA CI
    ASL
    ASL
    TAX
    LDA PL_TABS+1,X
    CMP #$FF
    BEQ SHT3A
    PHA
    LDA #' '
    JSR OUTC
    PLA
    JSR PRTOK           ; alias
SHT3A:
    LDA CI
    ASL
    ASL
    TAX
    LDA PL_TABS+3,X     ; ON code
    CMP #$FF
    BEQ SHT3B
    PHA
    LDA #<ONMSG
    LDY #>ONMSG
    JSR OUTS
    PLA
    JSR PRCODE
SHT3B:
    JSR FLUSH
    INC CI
    JMP SHT1
SHT4:

    ; UPDATE: one "SET: col = <code>" line per assignment
    LDA PL_CMD
    CMP #K_UPDATE
    BNE SH2
    LDA #0
    STA CI
SHU1:
    LDA CI
    CMP PL_NCOL
    BCS SH4
    LDA #<SETMSG
    LDY #>SETMSG
    LDX CI
    BEQ SHU2
    LDA #<INDMSG        ; later lines: indent only
    LDY #>INDMSG
SHU2:
    JSR OUTS
    LDA CI
    ASL
    CLC
    ADC CI
    TAX
    LDA PL_COLS+1,X
    JSR PRTOK
    LDA #<EQMSG
    LDY #>EQMSG
    JSR OUTS
    LDX CI
    LDA PL_VALS,X
    JSR PRCODE
    JSR FLUSH
    INC CI
    JMP SHU1

    ; Column line: SELECT always (shows * if empty), others if they have any
SH2:
    CMP #K_SELECT
    BEQ SH2B
    LDA PL_NCOL
    BEQ SH4
SH2B:
    LDA #<COLMSG        ; label: COLS / ADD / DROP (ALTER)
    LDY #>COLMSG
    LDX PL_CMD
    CPX #K_ALTER
    BNE SH3
    LDA #<ADDMSG
    LDY #>ADDMSG
    LDX PL_FLAGS
    CPX #F_DROPCOL      ; DROPCOL is the only flag ALTER sets
    BNE SH3
    LDA #<DROPMSG
    LDY #>DROPMSG
SH3:
    JSR OUTS
    JSR PRCOLS
    JSR FLUSH

SH4:
    ; VALUES line (INSERT)
    LDA PL_CMD
    CMP #K_INSERT
    BNE SH5
    LDA #<VALMSG
    LDY #>VALMSG
    JSR OUTS
    JSR PRVALS
    JSR FLUSH
SH5:
    LDA PL_WHERE
    CMP #$FF
    BEQ SH6
    LDA #<WHMSG
    LDY #>WHMSG
    JSR OUTS
    LDA PL_WHERE
    JSR PRCODE
    JSR FLUSH
SH6:
    LDA PL_GROUP
    CMP #$FF
    BEQ SH7
    LDA #<GRPMSG
    LDY #>GRPMSG
    JSR OUTS
    LDA PL_GROUP
    JSR PRTOK
    JSR FLUSH
SH7:
    LDA PL_ORDER
    CMP #$FF
    BEQ SH8
    LDA #<ORDMSG
    LDY #>ORDMSG
    JSR OUTS
    LDA PL_ORDER
    JSR PRTOK
    LDA PL_FLAGS
    AND #F_DESC
    BEQ SH7A
    LDA #<DESCMSG
    LDY #>DESCMSG
    JSR OUTS
SH7A:
    JSR FLUSH
SH8:
    RTS

; =============================================================================
; PRCOLS  Print the column list from PL_COLS, comma-separated.
; If PL_NCOL = 0 prints '*' (SELECT * or bare column list).
; PL_COLS[i] is a 3-byte entry: KIND, NAME, EXTRA.
;   KIND = 0: plain column reference (NAME = token offset)
;   KIND = K_COUNT..K_MAX: aggregate function (AGG(col))
;   KIND = type keyword (K_INT/K_REAL/K_CHAR): CREATE TABLE column definition
;   EXTRA = $FF: no extra argument; = K_IDENTITY: AUTO; else CHAR(size) token
; =============================================================================
PRCOLS:
    LDA PL_NCOL
    BNE PC0
    LDA #'*'
    JMP OUTC
PC0:
    LDA #0
    STA CI
PC1:
    LDA CI
    CMP PL_NCOL
    BCS PCX
    TAX
    BEQ PC2
    JSR COMMA
    LDA CI
PC2:
    ASL                 ; CI * 2
    CLC
    ADC CI              ; + CI = CI * 3: each PL_COLS entry is 3 bytes
    TAX                 ; X = offset of PL_COLS[CI]
    LDA PL_COLS,X
    STA CK
    LDA PL_COLS+1,X
    STA CN
    LDA PL_COLS+2,X
    STA CX
    LDA CK
    CMP #K_COUNT
    BCC PC3             ; KIND < K_COUNT: not an aggregate
    CMP #K_MAX+1
    BCS PC3             ; KIND > K_MAX: not an aggregate
    JSR PRKW            ; KIND in K_COUNT..K_MAX range: aggregate function name
    LDA #'('
    JSR OUTC
    LDA CN
    JSR PRTOK
    LDA #')'
    JSR OUTC
    JMP PCN
PC3:
    LDA CN
    JSR PRTOK
    LDA CK
    BEQ PCN
    LDA #' '            ; column type
    JSR OUTC
    LDA CK
    JSR PRKW
    LDA CX
    CMP #$FF
    BEQ PCN
    CMP #K_IDENTITY
    BNE PC3S
    LDA #' '
    JSR OUTC
    LDA #K_IDENTITY
    JSR PRKW
    JMP PCN
PC3S:
    LDA #'('
    JSR OUTC
    LDA CX
    JSR PRTOK
    LDA #')'
    JSR OUTC
PCN:
    INC CI
    JMP PC1
PCX:
    RTS

; PRVALS  Print PL_VALS entries (INSERT value token offsets), comma-separated.
PRVALS:
    LDA #0
    STA CI
PV1:
    LDA CI
    CMP PL_NVAL
    BCS PCX
    TAX
    BEQ PV2
    JSR COMMA
    LDX CI
PV2:
    LDA PL_VALS,X
    JSR PRTOK
    INC CI
    JMP PV1

; =============================================================================
; PRCODE  Print WHERE/ON/expression bytecode in human-readable postfix form.
; A = starting offset within PL_CODE.  Stops at W_END (opcode 0).
; Opcodes < W_EQ (4) are push opcodes: the next byte is a TOKBUF offset
; and PRTOK prints the token's text.
; Opcodes >= W_EQ are operator opcodes: printed as text via WNLO/WNHI table.
; Between items, a space separator is printed (not after the last item).
; =============================================================================
PRCODE:
    STA CJ
PW1:
    LDX CJ              ; CJ = current bytecode offset
    LDA PL_CODE,X
    BEQ PCX             ; W_END (0): done
    INX                 ; advance past the opcode byte
    CMP #W_EQ           ; W_EQ is the first binary operator opcode (value 4)
    BCS PW2             ; opcode >= W_EQ: an operator (no argument byte)
    LDA PL_CODE,X       ; opcode < W_EQ: a push opcode; next byte is TOKBUF offset
    INX                 ; advance past the argument byte
    STX CJ
    JSR PRTOK           ; print the token's text (value push)
    JMP PW3
PW2:
    STX CJ              ; save updated offset (operator has no argument byte)
    TAX                 ; X = opcode; index into WNLO/WNHI name tables
    LDA WNLO-W_EQ,X     ; WNLO[opcode - W_EQ] = lo byte of name string pointer
    LDY WNHI-W_EQ,X
    JSR OUTS            ; print the operator name (e.g. "=", "<>", "AND", "LIKE")
PW3:
    LDX CJ
    LDA PL_CODE,X
    BEQ PCX             ; next byte is W_END: suppress the trailing space
    LDA #' '
    JSR OUTC
    JMP PW1

COMMA:
    LDA #','
    JSR OUTC
    LDA #' '
    JMP OUTC

; =============================================================================
; PRTOK  Print the token at TOKBUF offset A.
; Special cases:
;   A = $FF  prints '*' (wildcard)
;   T_STR    wraps the text in single quotes
;   T_ID     if the token is followed by T_SYM '.' and another T_ID, prints
;            as "table.column" (recursive call with offset+8)
; Inputs: A = byte offset of the token record in TOKBUF.
; Clobbers: PTOFF, RST, RLN, A, X, Y.
; =============================================================================
PRTOK:
    CMP #$FF
    BNE PT1
    LDA #'*'
    JMP OUTC
PT1:
    STA PTOFF           ; save the offset for the dot-notation lookahead below
    TAX                 ; X = token offset
    LDA TOKBUF+2,X      ; START (1-based position in INBUF)
    STA RST
    LDA TOKBUF+3,X      ; LEN
    STA RLN
    LDA TOKBUF,X        ; TYPE
    CMP #T_STR
    BNE PT2
    LDA #$27            ; $27 = single-quote character
    JSR OUTC
    JSR OUTSRC          ; print text inside the quotes (RST/RLN already set)
    LDA #$27
    JMP OUTC            ; JMP OUTC returns for us (tail call)
PT2:
    PHA                 ; save TYPE before OUTSRC (which clobbers A)
    JSR OUTSRC          ; print the token's raw text from INBUF
    PLA
    CMP #T_ID
    BNE PT3             ; not an identifier: no dot-notation check
    LDX PTOFF           ; look at the token TWO records ahead (+4 = next, +8 = one after)
    LDA TOKBUF+4,X      ; next token's TYPE
    CMP #T_SYM
    BNE PT3
    LDA TOKBUF+5,X      ; next token's SUB: is it '.'?
    CMP #'.'
    BNE PT3
    LDA TOKBUF+8,X      ; the token after the dot: must be T_ID
    CMP #T_ID
    BNE PT3
    LDA #'.'            ; found "name . name": print the dot and recurse
    JSR OUTC
    LDA PTOFF
    CLC
    ADC #8              ; skip over this token AND the dot token to the column name
    JMP PRTOK           ; tail-recursive call prints the second name
PT3:
    RTS

; =============================================================================
; PRKW  Print the keyword name for keyword id A (1-based).
; Scans KWTAB: id=1 is the first entry, id=2 is the second, etc.
; The scan advances MSGP byte-by-byte past each space-terminated entry.
; Stops printing at the entry-terminating ' ' or the list-terminating '.'.
; Clobbers A, X, Y, MSGP.
; =============================================================================
PRKW:
    TAX                     ; X = keyword id (countdown to 1)
    LDA #<KWTAB
    STA MSGP
    LDA #>KWTAB
    STA MSGP+1              ; MSGP = start of keyword list
    DEX
    BEQ PK3                 ; id=1: MSGP already points at the first keyword
PK1:
    LDY #0                  ; advance MSGP past one "KEYWORD " entry (to the next)
PK2:
    LDA (MSGP),Y            ; read a byte of the current entry
    INC MSGP                ; advance MSGP one byte (16-bit: check for page cross)
    BNE PK2a
    INC MSGP+1
PK2a:
    CMP #' '                ; found the space terminator of this entry?
    BNE PK2                 ; no: keep scanning to the space
    DEX
    BNE PK1                 ; more entries to skip: keep going
PK3:
    LDY #0                  ; MSGP now points at the target keyword
PK4:
    LDA (MSGP),Y
    CMP #' '
    BEQ PKX                 ; space: end of this keyword's text
    CMP #'.'
    BEQ PKX                 ; '.': end of the entire keyword list (should not reach here)
    JSR OUTC
    INY
    BNE PK4                 ; always (keywords are much shorter than 256 chars)
PKX:
    RTS

; =============================================================================
; Output helpers.
; Text is collected in OBUF ($5200, 256 bytes) and written in a single CIO
; PUT CHARS call by FLUSH.  OUTC appends one character; OUTS appends a
; zero-terminated string; OUTSRC appends a range of INBUF; OUTDEC appends a
; decimal number.  FLUSH sends OBUF to the screen (or to OUTFILE if active)
; and resets OLEN to 0.
; =============================================================================

; =============================================================================
; OUTC  Append character A to OBUF.  Silently drops it if the buffer is full
; (OLEN >= 254; two bytes reserved for the EOL and a possible CRLF).
; Preserves X and Y (saves/restores Y via OUTY).
; =============================================================================
OUTC:
    STY OUTY            ; save Y (OUTY is at $8E, safe from FP ROM)
    LDY OLEN
    CPY #254            ; 254: leave 2 bytes for EOL + possible CRLF
    BCS OC1             ; buffer full: drop this char
    STA OBUF,Y          ; store char at OBUF[OLEN]
    INC OLEN
OC1:
    LDY OUTY            ; restore Y
    RTS

; =============================================================================
; OUTS  Append the zero-terminated string pointed to by A(lo)/Y(hi).
; Advances MSGP through the string; stops at the NUL terminator ($00).
; Clobbers MSGP, A, Y.
; =============================================================================
OUTS:
    STA MSGP
    STY MSGP+1
    LDY #0
OUTS1:
    LDA (MSGP),Y
    BEQ OUTS2
    JSR OUTC
    INY
    BNE OUTS1
OUTS2:
    RTS

; =============================================================================
; OUTSRC  Append RLN characters from INBUF starting at 1-based position RST.
; (RST-1 is the 0-based index into INBUF.)  If RLN = 0, does nothing.
; Clobbers A, X, Y.
; =============================================================================
OUTSRC:
    LDX RLN
    BEQ OSX             ; RLN = 0: nothing to print
    LDY RST
    DEY                 ; RST is 1-based; convert to 0-based index
OS1:
    LDA INBUF,Y
    JSR OUTC
    INY
    DEX
    BNE OS1
OSX:
    RTS

; =============================================================================
; OUTDEC  Append value A (0-255) as 1-3 decimal digits, no leading zeros.
; Uses scratch bytes DVAL (the remaining value), DDIV (current divisor),
; DFLG (nonzero once a non-zero digit has been printed; suppresses leading 0s).
; Processes hundreds, tens, ones in order.
; Clobbers A, X, DVAL, DDIV, DFLG.
; =============================================================================
OUTDEC:
    STA DVAL
    LDA #0
    STA DFLG            ; DFLG = 0: no non-zero digit printed yet
    LDA #100
    JSR DIGIT           ; extract and print the hundreds digit
    LDA #10
    JSR DIGIT           ; extract and print the tens digit
    LDA DVAL            ; DVAL now holds the ones digit
    ORA #'0'            ; convert 0-9 to '0'-'9'
    JMP OUTC            ; print it (always, even if 0 -- ones place always shown)
; -----------------------------------------------------------------------------
; DIGIT  Extract the digit DVAL / A (A = divisor 100 or 10).
; Counts how many times DDIV fits in DVAL by repeated subtraction.
; If the count is 0 and DFLG = 0, it is a leading zero: skip it.
; Otherwise prints the digit and sets DFLG to suppress further leading zeros.
; The 6502 SBC without SEC uses the existing carry, which may leave a borrow;
; here we use CMP/BCC to loop, keeping the subtraction correct.
; Clobbers A, X, DDIV, DVAL, DFLG.
; -----------------------------------------------------------------------------
DIGIT:                  ; A = divisor; extract DVAL / A, update DVAL to the remainder
    STA DDIV
    LDX #0              ; X = quotient (digit value)
    LDA DVAL
DG1:
    CMP DDIV
    BCC DG2             ; A < DDIV: can't subtract again
    SBC DDIV            ; A >= DDIV: subtract (CMP set C=1 so this is exact)
    INX
    BNE DG1             ; always (X never reaches 256 for 0-255 / 100)
DG2:
    STA DVAL            ; save remainder
    TXA                 ; X = quotient digit value (0-9)
    ORA DFLG            ; if DFLG=0 and X=0, result is 0 -> leading zero
    BEQ DG3             ; skip leading zero
    TXA
    ORA #'0'            ; convert digit to ASCII
    JSR OUTC
    LDA #$FF
    STA DFLG            ; DFLG nonzero: future zeros are not leading zeros
DG3:
    RTS

; =============================================================================
; FLUSH  Append EOL ($9B) to OBUF and write the whole line to the screen (or
; to the OUTFILE if SELECT ... INTO OUTFILE is active).
; Resets OLEN to 0 after the write.
; We use C_PUTCH and include our own $9B rather than C_PUTREC, to avoid a
; double EOL (PUT RECORD would append another $9B after ours).
; Clobbers A, X, Y (via CIOOUT -> CIOV).
; =============================================================================
FLUSH:
    LDA OF_ACT          ; OF_ACT nonzero = INTO OUTFILE is open: redirect output
    BEQ FL_SCR
    JMP OF_FLUSH        ; OF_FLUSH (ENGOUTF.ASM) writes to the file and resets OLEN
FL_SCR:
    LDA #EOL            ; append $9B end-of-line
    LDY OLEN
    STA OBUF,Y
    INC OLEN
    LDA #C_PUTCH        ; PUT CHARS (we supply $9B ourselves; PUT RECORD would double it)
    JSR CIOOUT          ; write the line to the screen
    JMP PG_LINE         ; ESC check and .PAGE line counting (ENGPAD.ASM)
; =============================================================================
; CIOOUT  Write OBUF (OLEN bytes) to IOCB #0 (E: screen editor) using command A.
; Resets OLEN to 0.  Called by FLUSH (screen output) and by PR_MAIN (prints the
; "SQL>" prompt without a newline -- no pagination for that call).
; Clobbers A, X (CIOV may clobber registers).
; =============================================================================
CIOOUT:
    LDX #0              ; LDX #0: IOCB #0 offset = 0 (channel 0 = screen editor E:)
    STA ICCOM           ; set CIO command on IOCB #0
    LDA #<OBUF
    STA ICBAL
    LDA #>OBUF
    STA ICBAH           ; buffer address
    LDA OLEN
    STA ICBLL
    STX ICBLH           ; buffer length (high byte = 0, already in X)
    JSR CIOV
    LDA #0
    STA OLEN            ; reset output buffer to empty
    RTS

; -----------------------------------------------------------------------------
; Tokenizer and parser
; -----------------------------------------------------------------------------
    icl 'TOKCORE.ASM'
    icl 'PARSE.ASM'
    icl 'ENGINE.ASM'
    icl 'META.ASM'

; code (AntiqSQL through META) must stay below the dynamic buffer area
    .if * > INBUF
    .error "main code runs into INBUF"
    .endif

; -----------------------------------------------------------------------------
; Read-only data: separate DOS load segment at $5E00, above dynamic buffers.
; PROJBUF ends at $5DFF, so $5E00 is the first safe address for static data
; that must survive user-input writes to INBUF ($5000+) and scan I/O.
; -----------------------------------------------------------------------------
    ORG $5E00

; Keyword list for the shell tokenizer.  Each keyword is UPPERCASE, followed
; by one space; the whole list ends with '.'.  Keyword ids are 1-based positions
; in this list (K_SELECT=1, K_INSERT=2, ... as defined in PARSE.ASM).
; EXIT/DOS/TOKENS have been removed from KWTAB; they are now handled as meta-
; commands (.QUIT, .TOKENS) so the keyword table is cleaner and shorter.
; No size limit on KWTAB -- PRKW uses a 16-bit ZP pointer to scan it.
KWTAB:
    dta c'SELECT INSERT UPDATE DELETE CREATE ALTER DROP TABLE FROM WHERE '
    dta c'INTO VALUES SET AND OR NOT NULL LIKE IS AS ORDER GROUP BY '
    dta c'ASC DESC DISTINCT ADD COLUMN COUNT SUM AVG MIN MAX '
    dta c'INT CHAR JOIN INNER LEFT RIGHT CROSS ON OUTER REAL '
    dta c'AUTO LAST_ID '
    dta '.'             ; KWFIND terminator (EXIT/DOS/TOKENS removed; detected separately)
KWTEND:

; TYNAMES: 4-char names for each token type, packed consecutively.
; Indexed by type * 4 (types 0-5 -> offsets 0,4,8,12,16,20).  Used by LISTTOK.
TYNAMES:
    dta c'END KW  ID  NUM STR SYM '

; WHERE/expression operator name strings, one per opcode starting at W_EQ (4).
; WNLO[i]/WNHI[i] is the pointer to the name for opcode W_EQ+i.
; Indexed as WNLO-W_EQ,X (PRCODE puts the opcode in X) so no subtraction needed.
WNLO:
    dta <WN4,<WN5,<WN6,<WN7,<WN8,<WN9,<WN10,<WN11,<WN12,<WN13,<WN14,<WN15,<WN16,<WN17,<WN18,<WN19,<WN20
WNHI:
    dta >WN4,>WN5,>WN6,>WN7,>WN8,>WN9,>WN10,>WN11,>WN12,>WN13,>WN14,>WN15,>WN16,>WN17,>WN18,>WN19,>WN20
WN4:  dta c'=',0
WN5:  dta c'<>',0
WN6:  dta c'<',0
WN7:  dta c'>',0
WN8:  dta c'<=',0
WN9:  dta c'>=',0
WN10: dta c'LIKE',0
WN11: dta c'ISNULL',0
WN12: dta c'AND',0
WN13: dta c'OR',0
WN14: dta c'NOT',0
WN15: dta c'+',0
WN16: dta c'-',0
WN17: dta c'*',0
WN18: dta c'/',0
WN19: dta c'NEG',0
WN20: dta c'NULL',0

; Banner: clear screen ($7D), title with the build's default device, then a
; second line ($9B = EOL inside the string) with the build stamp.  build.bat /
; buildrelease.bat write BUILDID.ASM (one "dta c'BUILD yyyy-mm-dd hh:mm DEV'"
; line, REL for release) and pass -d:STAMP=1; a plain MADS run has no stamp.
BANNER:   dta $7D,c'AntiqSQL v1.0 (',DEFDRV,c'1:) - .QUIT TO EXIT',$9B
    .ifdef STAMP
    icl 'BUILDID.ASM'
    .else
    dta c'BUILD: MANUAL (NO STAMP)'
    .endif
    dta 0
PRMSG:    dta c'SQL>',0
TOKMSG:   dta c' TOKENS',0
TKONMSG:  dta c'TOKEN LIST ON',0
TKOFFMSG: dta c'TOKEN LIST OFF',0
ERRMSG:   dta c'ERROR ',0
ATMSG:    dta c' AT ',0
SYNMSG:   dta c'SYNTAX ERROR: ',0
EXPMSG:   dta c'EXPECTED ',0
PLMSG:    dta c'PLAN: ',0
DISTMSG:  dta c' DISTINCT',0
TABMSG:   dta c'  TABLE:  ',0
COLMSG:   dta c'  COLS:   ',0
SETMSG:   dta c'  SET:    ',0
ADDMSG:   dta c'  ADD:    ',0
DROPMSG:  dta c'  DROP:   ',0
VALMSG:   dta c'  VALUES: ',0
WHMSG:    dta c'  WHERE:  ',0
JOINMSG:  dta c'  JOIN:   ',0
ONMSG:    dta c' ON ',0
INDMSG:   dta c'          ',0
EQMSG:    dta c' = ',0
GRPMSG:   dta c'  GROUP:  ',0
ORDMSG:   dta c'  ORDER:  ',0
DESCMSG:  dta c' DESC',0
ERR1:     dta c'BAD CHAR',0
ERR2:     dta c'OPEN STRING',0
ERR3:     dta c'TOO MANY TOKENS',0
ERRLO:
    dta <ERR1,<ERR2,<ERR3
ERRHI:
    dta >ERR1,>ERR2,>ERR3

; Engine error message pointer tables, indexed by EM_ code (0-12).
; EM_CIO=0 is at index 0 (ENG_EMSG in ENGSCR.ASM handles the CIO status separately).
; 8 was EM_GRPBY; repurposed as EM_SELFUP (UPDATE..FROM self-join not allowed).
ENGMSGLO:
    dta <ENGMSG3,<ENGMSG1,<ENGMSG2,<ENGMSG4,<ENGMSG5,<ENGMSG6,<ENGMSG7,<ENGMSG8,<ENGMSG9,<ENGMSG10
    dta <ENGMSG11,<ENGMSG12,<ENGMSG13
ENGMSGHI:
    dta >ENGMSG3,>ENGMSG1,>ENGMSG2,>ENGMSG4,>ENGMSG5,>ENGMSG6,>ENGMSG7,>ENGMSG8,>ENGMSG9,>ENGMSG10
    dta >ENGMSG11,>ENGMSG12,>ENGMSG13

; #############################################################################
; ##  TODO FOR THE USER DOCUMENTATION: DOS OPEN-FILE LIMIT (CIO ERROR 161)  ##
; #############################################################################
; Atari DOS 2.x keeps one 128-byte sector buffer per open D: file.  The count
; is the byte at $0709 (1801), default 3.  Any D: drive counts, including the
; DOS 2.5 RAMdisk D8:.  AntiqSQL can have up to SIX D: files open at once:
;   #1 table   #2 .LOAD script   #3 SQLTEMP.TMP   #4 JOIN 2nd table
;   #5 ORDER BY merge / .IMPORT CSV   #6 INTO OUTFILE
; e.g. a JOIN run from a script needs 4 and fails with CIO ERROR 161
; ("too many open files") under a stock DOS.  H: (Altirra) has no limit.
; Users must set 6 buffers and save DOS: POKE 1801,6 (or Altirra debugger
; "e 709 6"), then DOS menu option H (Write DOS Files) to the boot disk,
; then reboot.  Each extra buffer costs 128 bytes of MEMLO (3 more = 384;
; DOS 2.5 + N: handler measured $23ED before, so still below $2800).
; Ship release ATRs with DOS already set to 6.
; #############################################################################
; The check itself is DB_CHK in ENGSCR.ASM (called from START and from
; .DRIVE / .TEMP); only its message lives here.
DB_MSG:   dta c'WARNING: DOS FILE LIMIT < 6 (1801)',0

; =============================================================================
; Third DOS load segment at $6100.
; The main code segment ($2800-~$4FFF) is nearly full; new features go here.
; Segment holds: ENGJOIN, ENGREAL, ENGEXPR, ENGORDER, ENGOUTF, ENGGROUP,
; ENGDEL, ENGSCR, ENGUPD, ENGVAC, ENGINSEL, ENGFUNC, ENGIMP, ENGPAD, ENGDIST.
; Must end below OBPL ($9D00); the ORDER BY / JOIN buffers live at $9D00-$BBFF.
; Check antiqsql.lst for the current top address.
; =============================================================================
    .if * > $6100
    .error "static data runs into the JOIN segment at $6100"
    .endif
    ORG $6100
    icl 'ENGJOIN.ASM'
    icl 'ENGREAL.ASM'
    icl 'ENGEXPR.ASM'
    icl 'ENGORDER.ASM'
    icl 'ENGOUTF.ASM'
    icl 'ENGGROUP.ASM'
    icl 'ENGDEL.ASM'
    icl 'ENGSCR.ASM'
    icl 'ENGUPD.ASM'
    icl 'ENGVAC.ASM'
    icl 'ENGINSEL.ASM'
    icl 'ENGFUNC.ASM'
    icl 'ENGIMP.ASM'
    icl 'ENGPAD.ASM'
    icl 'ENGDIST.ASM'
    .if * > OBPL
    .error "$6100 segment runs into the ORDER BY buffers at OBPL ($9D00)"
    .endif

    run START   ; after all load segments; DOS jumps here on load
