; =============================================================================
; TOKCORE.ASM - the SQL tokenizer, included by ANTIQSQL.ASM.
;
; Caller sets SRC (text address), SLEN (length 0-255), OUT (256-byte token
; buffer, TOKBUF) and KWBASE (keyword list, KWTAB), then JSRs TOKRUN.
; TOKRUN returns with the result in RETLO/RETHI: token count, or $FF00+error.
; (It started life shared with a BASIC USR() version, SQLTOK, which was
; dropped 2026-12-01.)
;
; Keyword list (KWTAB in ANTIQSQL.ASM): UPPERCASE words, each followed by one
; space, the whole list ended by "."  e.g. "SELECT FROM WHERE ."  A keyword's
; id (K_ constants in PARSE.ASM) is its 1-based position in this list.
;
; Output: 4-byte records, ended by a TYPE 0 (END) or TYPE 255 (ERROR) record:
;   +0 TYPE   0 END, 1 KEYWORD, 2 IDENT, 3 NUMBER, 4 STRING, 5 SYMBOL, 255 ERROR
;   +1 SUB    KEYWORD: keyword id (position in the list, 1-based)
;             SYMBOL:  the ATASCII char, or 1 '<=', 2 '>=', 3 '<>' / '!='
;             ERROR:   error code (1 bad char, 2 unterminated string,
;                      3 too many tokens - max 62)
;             others:  0
;   +2 START  1-based position in the text (STRING: first char inside quotes)
;   +3 LEN    length in the text (STRING: excludes the quotes)
; So a token's text is INBUF[START-1 .. START+LEN-2].
;
; Words are letters/digits/_ starting with a letter or _; matched
; case-insensitively against the keyword list, otherwise IDENT.  Numbers are
; digits and '.', with a leading '-' when it can't be subtraction (see
; SYMBOL).  Strings use '...' or "..." (no escapes).  Spaces separate tokens.
; =============================================================================

; =============================================================================
; TOKRUN  Tokenize SLEN bytes of text at SRC into 4-byte records at OUT.
;
; Caller initialises before JSR:
;   SRC ($CB/$CC)    pointer to input text
;   SLEN ($D0)       length of input (0-255); chars past SLEN are not read
;   OUT ($CD/$CE)    pointer to output buffer (at least 252 bytes, zeroed)
;   KWBASE ($E0/$E1) pointer to keyword list (uppercase, space-separated, '.' end)
;
; Returns (RETHI=$D5 / RETLO=$D4):
;   RETHI = 0, RETLO = token count (0-62)  on success
;   RETHI = $FF (T_ERR), RETLO = error code  on error; the last record in
;   OUT is then a T_ERR record with TSTART=error position, TSUB=error code.
;
; Clobbers: IDX, OPOS, COUNT, TSUB, TSTART, TLEN, KWID, QCH, KP, WP.
; Does not call CIO or any FP ROM routine.
; =============================================================================
TOKRUN:
    LDA #0
    STA IDX             ; start scanning at position 0
    STA OPOS            ; output buffer starts empty
    STA COUNT           ; no tokens emitted yet

; -----------------------------------------------------------------------------
; Main loop: skip spaces, then dispatch on the first char of the next token.
; TSTART is set here so every token (and the END record) records its position.
; The character is uppercased before the ISALPHA/ISDIGIT tests; the original
; byte in memory is not modified (tokens reference back into SRC via START/LEN).
; Control never falls off the bottom: each path ends with JMP NEXT or JSR+JMP NEXT.
; -----------------------------------------------------------------------------
NEXT:
    LDY IDX
    STY TSTART          ; remember start position before consuming the char
    CPY SLEN
    BCS DONE            ; IDX >= SLEN: end of input
    LDA (SRC),Y         ; (SRC),Y = SRC[IDX]: (zp),Y indirect-indexed addressing
    CMP #' '
    BEQ SKIP
    JSR UPC             ; uppercase for classification tests (A modified in register only)
    JSR ISALPHA
    BCS WORD            ; C=1: letter or '_' -> start of a keyword/identifier
    JSR ISDIGIT
    BCS NUMBER          ; C=1: digit -> numeric literal
    CMP #$27            ; $27 = single-quote '
    BEQ STRING
    CMP #$22            ; $22 = double-quote "
    BEQ STRING
    JMP SYMBOL          ; anything else: punctuation / operator
SKIP:
    INC IDX
    BNE NEXT            ; IDX is 8-bit; lines <= 255 chars so no wrap here

; End of input: write the END record and return the token count.
; RETHI = 0, RETLO = COUNT; the caller tests BNE on RETHI for the success path.
DONE:
    LDA #0
    STA TSUB
    STA TLEN
    STA RETHI           ; 0 = success
    JSR PUT4            ; A = 0 = T_END; writes the terminator record
    LDA COUNT
    STA RETLO           ; return value = number of tokens (excluding END)
    RTS

; -----------------------------------------------------------------------------
; WORD: keyword or identifier.
; On entry IDX points to the first char (letter/_) which TSTART already holds.
; The loop unconditionally increments IDX first, then checks the NEXT char.
; After scanning, KWFIND matches the word case-insensitively against KWBASE;
; a match emits T_KW (SUB = keyword id), otherwise T_ID (SUB = 0).
; BNE EMITN is always taken because T_KW (1) is never 0.
; -----------------------------------------------------------------------------
WORD:
    INC IDX             ; advance past this char; check the one after it
    LDY IDX
    CPY SLEN
    BCS WEND            ; hit end of input: word is done
    LDA (SRC),Y
    JSR UPC             ; uppercase for ISALNUM test (not stored back)
    JSR ISALNUM
    BCS WORD            ; C=1: still alphanumeric; loop
WEND:
    JSR SETLEN          ; TLEN = IDX - TSTART
    JSR KWFIND          ; A = keyword id (1-based) or 0 if no match
    STA TSUB
    BEQ ISID            ; Z=1 -> not a keyword
    LDA #T_KW
    BNE EMITN           ; always taken (T_KW = 1, never 0)
ISID:
    LDA #T_ID

; Common emit tail: A = type; TSUB/TSTART/TLEN already set by the caller.
; Calls EMIT (which calls PUT4), then jumps back to NEXT for the next token.
EMITN:
    JSR EMIT
    JMP NEXT

; -----------------------------------------------------------------------------
; NUMBER: scan one or more digits and optional '.' into a T_NUM token.
; For a negative literal, SYMBOL jumps here while still pointing at the '-',
; so the '-' is included in the token text.
; TSUB = 0 (no sub-type distinction between integer and real at this stage;
; the parser/engine infers that from the token text).
; BNE EMITN is always taken because T_NUM (3) is never 0.
; -----------------------------------------------------------------------------
NUMBER:
    INC IDX             ; advance past the current digit (or '-')
    LDY IDX
    CPY SLEN
    BCS NEND            ; reached end of input
    LDA (SRC),Y
    CMP #'.'
    BEQ NUMBER          ; '.' is part of a real literal, e.g. 3.14
    JSR ISDIGIT
    BCS NUMBER          ; another digit: keep going
NEND:
    JSR SETLEN
    LDA #0
    STA TSUB            ; T_NUM has no sub-type
    LDA #T_NUM
    BNE EMITN           ; always taken (T_NUM = 3)

; -----------------------------------------------------------------------------
; STRING: '...' or "...".  START/LEN in the record describe the text INSIDE
; the quotes (the quote characters themselves are not included).
; No escape sequences: a doubled quote is not supported.
; The scanner stores QCH = the opening-quote char (single or double), then
; re-sets TSTART to the first char inside the quotes.
; BNE SLOOP is always taken because IDX >= 1 after the INC (opening quote consumed).
; BNE EMITN after T_STR is always taken (T_STR = 4).
; -----------------------------------------------------------------------------
STRING:
    STA QCH             ; remember which quote char opened the string
    INC IDX             ; step past the opening quote
    LDA IDX
    STA TSTART          ; token "starts" at the first char inside the quotes
SLOOP:
    LDY IDX
    CPY SLEN
    BCS SERR            ; hit end of input before the closing quote
    LDA (SRC),Y
    CMP QCH             ; found the matching closing quote?
    BEQ SEND
    INC IDX
    BNE SLOOP           ; always taken (IDX is at least 1 here)
SEND:
    JSR SETLEN          ; TLEN = IDX - TSTART (excludes the closing quote char)
    INC IDX             ; step past the closing quote
    LDA #0
    STA TSUB
    LDA #T_STR
    BNE EMITN           ; always taken (T_STR = 4)
SERR:
    DEC TSTART          ; back up to show the opening quote's position in the error
    LDA #E_STR          ; error 2: unterminated string
    JMP ERROR

; -----------------------------------------------------------------------------
; SYMBOL: single-character punctuation/operators, plus the two-char ops
; <= >= <> !=.  On entry A holds the (uppercased) current character.
; A '-' followed by a digit may be treated as the start of a negative number
; literal rather than a binary operator, depending on the type of the previous
; token (see inline comments).
; An unrecognised character emits E_CHAR (error code 1).
; SUB is set to the char itself for single-char ops, or OP_LE/OP_GE/OP_NE
; for two-char ops.  PEEK2 is used to look ahead one character.
; -----------------------------------------------------------------------------
SYMBOL:
    ; Negative number literal: '-' followed by a digit is part of the number,
    ; unless the previous token is a value (name/number/string) or ')',
    ; in which case it is subtraction: a-1 stays a - 1, but a = -1 gives -1.
    CMP #'-'
    BNE SYM0
    JSR PEEK2           ; look at the char one ahead of '-'
    JSR ISDIGIT
    BCC SYMMIN          ; next char is not a digit: treat '-' as binary minus
    LDA OPOS
    BEQ SYNEG           ; OPOS=0 means no previous token: '-' is unary
    ; Check the previous token's type: value tokens (ID/NUM/STR) or ')' mean binary
    SEC
    SBC #4              ; OPOS-4 = offset of the previous token record
    TAY                 ; Y indexes (OUT),Y into the previous token record
    LDA (OUT),Y         ; read its TYPE byte
    CMP #T_ID
    BEQ SYMMIN          ; after a name: binary (e.g. x-1)
    CMP #T_NUM
    BEQ SYMMIN          ; after a number: binary (e.g. 2-1)
    CMP #T_STR
    BEQ SYMMIN          ; after a string: binary (e.g. 's'-1 is unusual but consistent)
    CMP #T_SYM
    BNE SYNEG           ; not any value-like type or T_SYM: unary
    INY                 ; advance Y to the SUB byte of the previous T_SYM record
    LDA (OUT),Y
    CMP #')'
    BEQ SYMMIN          ; ')' closes an expression value: '-' that follows is binary
SYNEG:
    JMP NUMBER          ; '-' is unary: NUMBER will include the '-' in the token text
SYMMIN:
    LDA #'-'            ; restore A (clobbered by the type checks above)
SYM0:
    LDX #SYMN-1
SYLP:
    CMP SYMS,X          ; scan SYMS table backwards for a match
    BEQ SYFND
    DEX
    BPL SYLP            ; DEX: BPL loops while X >= 0 (unsigned scan 0..SYMN-1)
    CMP #'!'            ; '!' is only valid as part of '!='
    BNE BADCH
    JSR PEEK2
    CMP #'='
    BNE BADCH
    LDA #OP_NE
    BNE OP2             ; always taken (OP_NE = 3, non-zero)
BADCH:
    LDA #E_CHAR         ; error 1: unrecognised character
    JMP ERROR

SYFND:
    STA TSUB            ; default: SUB = the char itself (single-char operator)
    CMP #'<'
    BEQ LT
    CMP #'>'
    BNE OP1             ; not '<' or '>': single-char op, skip lookahead
    JSR PEEK2           ; '>' : check for '>='
    CMP #'='
    BNE OP1             ; just '>', no second char
    LDA #OP_GE
    BNE OP2             ; always taken
LT:
    JSR PEEK2           ; '<' : check for '<=' or '<>'
    LDX #OP_LE
    CMP #'='
    BEQ LT2
    LDX #OP_NE
    CMP #'>'
    BNE OP1             ; just '<', no second char
LT2:
    TXA                 ; X = OP_LE or OP_NE; transfer to A for STA TSUB
OP2:
    STA TSUB            ; overwrite the char with the two-char op code
    INC IDX             ; consume the second character of the two-char operator
OP1:
    INC IDX             ; consume the (first/only) character
    JSR SETLEN
    LDA #T_SYM
    JMP EMITN

; -----------------------------------------------------------------------------
; Helpers
; -----------------------------------------------------------------------------

; SETLEN  Set TLEN = IDX - TSTART (the length of the token just scanned).
; Called after a scan loop has left IDX one past the last char of the token.
SETLEN:
    LDA IDX
    SEC
    SBC TSTART          ; SEC before SBC: standard 6502 subtract (SBC = A - M - (1-C))
    STA TLEN
    RTS

; PEEK2  Return the char at IDX+1 (one past the current position), or 0 at end.
; Used to look ahead for two-char operators (<=, >=, <>, !=) and to check
; whether '-' precedes a digit.  Preserves X.
PEEK2:
    LDY IDX
    INY
    CPY SLEN
    BCS PK0
    LDA (SRC),Y
    RTS
PK0:
    LDA #0
    RTS

; -----------------------------------------------------------------------------
; KWFIND  Compare the word SRC[TSTART..TSTART+TLEN-1] against every entry in
; the KWBASE keyword list (case-insensitive sequential scan).
; WP points to the word in SRC; KP walks through KWBASE.
; Returns A = keyword id (1-based, Z clear), or A = 0 (Z set) if not found.
; The keyword list is "KW1 KW2 ... KWn." where entries are UPPERCASE and
; each is followed by exactly one space; a bare '.' terminates the whole list.
; Clobbers A, X, Y, KP, WP, KWID.
; -----------------------------------------------------------------------------
KWFIND:
    LDA KWBASE
    STA KP
    LDA KWBASE+1
    STA KP+1            ; KP = start of keyword list
    LDA SRC
    CLC
    ADC TSTART
    STA WP
    LDA SRC+1
    ADC #0              ; ADC #0 propagates carry from the low byte add
    STA WP+1            ; WP = SRC + TSTART = pointer to the current word
    LDA #1
    STA KWID            ; keyword ids are 1-based
KWNEXT:
    LDY #0
    LDA (KP),Y
    CMP #'.'            ; '.' terminates the keyword list
    BEQ KWNONE
KWCMP:
    CPY TLEN
    BEQ KWEND           ; matched all TLEN chars; check the keyword terminator
    LDA (WP),Y
    JSR UPC             ; uppercase the word's char for comparison
    CMP (KP),Y          ; compare against the keyword char (already uppercase)
    BNE KWSKIP          ; mismatch: skip to the next keyword
    INY
    BNE KWCMP           ; always (Y < 256; keywords are much shorter)
KWEND:
    LDA (KP),Y          ; the keyword entry must end here too (space terminator)
    CMP #' '
    BEQ KWFOUND         ; exact match
KWSKIP:
    LDY #0              ; advance KP past the next space to the next keyword
KWS1:
    LDA (KP),Y
    INY
    CMP #' '
    BNE KWS1
    TYA                 ; Y = bytes to advance (past the space we just found)
    CLC
    ADC KP
    STA KP
    BCC KWS2            ; add Y to KP 16-bit: BCC skips high-byte increment
    INC KP+1
KWS2:
    INC KWID            ; next keyword's id
    BNE KWNEXT          ; always taken (KWID is 8-bit, list has < 128 keywords)
KWFOUND:
    LDA KWID            ; return the 1-based id of the matched keyword
    RTS
KWNONE:
    LDA #0              ; not found: return 0 with Z set
    RTS

; -----------------------------------------------------------------------------
; EMIT  Append a token record (A = type); increment COUNT.
; Checks OPOS < MAXOUT first.  If the buffer is full, the call stack is
; unwound by discarding EMIT's return address (PLA PLA), writing an ERROR
; record, and returning.  PUT4's RTS then returns to TOKRUN's first caller
; (the JSR TOKRUN call site).
; On success falls through to PUT4.
; -----------------------------------------------------------------------------
EMIT:
    LDX OPOS
    CPX #MAXOUT
    BCC EMOK
    PLA                 ; discard the low byte  } of EMIT's return address --
    PLA                 ; discard the high byte } unwinds to TOKRUN's caller
    LDA #E_FULL         ; error 3: too many tokens
    JMP ERROR
EMOK:
    INC COUNT           ; one more valid token
; -----------------------------------------------------------------------------
; PUT4  Write [A, TSUB, TSTART+1, TLEN] at OUT+OPOS; advance OPOS by 4.
; +1 converts TSTART from 0-based to 1-based (positions in INBUF are 1-based).
; Ends with RTS; after an error, this RTS unwinds to TOKRUN's first caller.
; -----------------------------------------------------------------------------
PUT4:
    LDY OPOS
    STA (OUT),Y
    INY
    LDA TSUB
    STA (OUT),Y
    INY
    LDX TSTART
    INX                 ; START is stored 1-based
    TXA
    STA (OUT),Y
    INY
    LDA TLEN
    STA (OUT),Y
    INY
    STY OPOS
    RTS

; -----------------------------------------------------------------------------
; ERROR  Write an ERROR record and return $FF00+code to TOKRUN's caller.
; A = error code (1-3), TSTART = 0-based position of the error.
; Sets RETHI = T_ERR ($FF, so RETHI is "negative" for a BMI test) and
; RETLO = error code.  Writes a T_ERR record via PUT4, whose RTS returns to
; TOKRUN's first caller (the EMIT overflow path already peeled the stack with
; PLA PLA; direct ERROR callers like SERR and BADCH are at the top-level
; NEXT loop so the stack is already at TOKRUN's first caller's return address).
; -----------------------------------------------------------------------------
ERROR:
    STA TSUB
    STA RETLO
    LDA #0
    STA TLEN
    LDA #T_ERR
    STA RETHI
    JMP PUT4            ; PUT4 RTS returns to the caller of TOKRUN

; UPC  Uppercase a-z -> A-Z.  AND #$DF clears bit 5, the only bit that differs
; between lowercase ('a'=$61) and uppercase ('A'=$41).  Other chars are unchanged.
UPC:
    CMP #'a'
    BCC UPX             ; below 'a': not a lowercase letter
    CMP #'z'+1
    BCS UPX             ; above 'z': not a lowercase letter
    AND #$DF            ; clear bit 5: 'a'->'A', 'b'->'B', etc.
UPX:
    RTS

; ISALNUM  Carry set if A is a letter (A-Z), digit (0-9), or underscore.
; A must already be uppercased (call UPC first if the source may be lowercase).
; Falls through to ISALPHA if not a digit; ISALPHA then checks A-Z or _.
ISALNUM:
    JSR ISDIGIT
    BCS ISX             ; C=1: it is a digit; return with C set
; ISALPHA  Carry set if A is A-Z or _.  A must be uppercased.
ISALPHA:
    CMP #'_'
    BEQ ISY             ; underscore is a valid identifier char
    CMP #'A'
    BCC ISN             ; below 'A': not a letter
    CMP #'Z'+1
    BCS ISN             ; above 'Z': not a letter
ISY:
    SEC                 ; C=1: it is a letter or _
ISX:
    RTS
ISN:
    CLC                 ; C=0: not a letter/digit/_
    RTS

; ISDIGIT  Carry set if A is '0'-'9' (ASCII $30-$39).
; CMP #'0': sets C=0 if A<$30; CMP #'9'+1: sets C=1 if A>=$3A.
ISDIGIT:
    CMP #'0'
    BCC ISN             ; below '0': not a digit (ISN also clears carry)
    CMP #'9'+1
    BCS ISN             ; above '9': not a digit
    SEC                 ; C=1: it is a digit
    RTS

; SYMS  Valid single-character symbols.  SYLP scans this table backwards.
; A SYMBOL token's SUB is the char itself for entries here.
; '|' is here for '||' (concatenation); the parser pairs two '|' tokens.
SYMS:
    dta c'=<>+-*/,();.'
    dta c'|'            ; '||' concatenation (ENGFUNC.ASM FN_CAT)
SYMN = * - SYMS         ; count of valid single-char symbols
