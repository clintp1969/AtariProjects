; =============================================================================
; ENGUTIL.ASM - engine utility routines (file I/O, name handling, type helpers).
; Included by ENGINE.ASM (which is included by ANTIQSQL.ASM).
;
; Callers: ENGCREATE.ASM (most routines), ENGINSERT.ASM (EF_OPEN/CLOS/PUTN,
;          EFNAME, TOUPPER via EI_NAMEEQ, THISCOLSIZ, COLTYP, TOKNUM),
;          ENGWHERE.ASM/ENGSELECT.ASM (EF_OPEN/CLOS/PUTN/GETN, EFNAME),
;          EERR in ENGINE.ASM (EF_CLOS).
; IOCB: all file I/O goes through IOCB #1 ($350); LDX #CIOB1 ($10) selects it.
; Buffers touched: FNAME ($53E0) filename string, COLBUF ($5420) column record,
;                  INBUF ($5000) source text for name/number extraction.
; ZP used: RST ($88), RLN ($89), PTOFF ($81), MSGP ($83/$84), ECIDX ($EB),
;           EROW ($E8), ENULL ($E9) [scratch in TOKNUM].
; =============================================================================

; COLIDX  Compute byte offset of column ECIDX in the PL_COLS array.
; PL_COLS entries are 3 bytes each [KIND, NAME, EXTRA], so offset = ECIDX * 3.
; Input:  ECIDX ($EB) = column index 0..MAXCOL-1
; Output: X = byte offset; A clobbered
; X = ECIDX * 3  (index into PL_COLS 3-byte entries)
COLIDX:
    LDA ECIDX
    ASL             ; A = ECIDX * 2
    CLC
    ADC ECIDX       ; A = ECIDX * 2 + ECIDX = ECIDX * 3  (carry clear: ECIDX < 16)
    TAX
    RTS

; CR_CPNAME  Copy name from TOKBUF token at offset A into COLBUF[0..9],
;            uppercased and left-justified.  Caller must space-pad COLBUF first.
;            Stops at 10 chars (schema NAME field width) or end of token text.
; Input:  A = token offset in TOKBUF; INBUF = raw input line
; Output: COLBUF[0..min(LEN,10)-1] = uppercased name chars
; Clobbers: A, X, Y, RST ($88), RLN ($89)
; Called by: ECREATE (once per column)
CR_CPNAME:
    TAX
    LDA TOKBUF+2,X     ; START: 1-based position in INBUF
    STA RST
    LDA TOKBUF+3,X     ; LEN: number of characters in the token
    STA RLN
    LDX #0             ; X = write index into COLBUF (0..9)
CR_CP1:
    CPX #10            ; schema column NAME field is exactly 10 bytes
    BCS CR_CPX         ; filled 10 chars: stop (truncate if name longer)
    LDA RLN
    BEQ CR_CPX         ; ran out of token chars: stop (remaining bytes stay as space pad)
    LDY RST
    DEY                ; convert 1-based START to 0-based INBUF index
    LDA INBUF,Y
    JSR TOUPPER        ; A-Z passthrough; a-z converted to A-Z; others unchanged
    STA COLBUF,X
    INX
    INC RST
    DEC RLN
    JMP CR_CP1
CR_CPX:
    RTS

; EFNAME  Build "Hd:NAME.EXT" + $9B (ATASCII EOL) in FNAME ($53E0).
;         The device prefix (e.g. "H1:") comes from DEV_DRV (ENGSCR.ASM).
; Input:  A = table name token offset in TOKBUF
;         Y = lo byte of zero-terminated extension string (e.g. <SCHEXT)
;         X = hi byte of extension string (e.g. >SCHEXT)
; Output: FNAME = complete CIO filename, e.g. "H1:TABLE.SCH" + $9B
; Clobbers: A, X, Y, RST ($88), RLN ($89), PTOFF ($81), MSGP ($83/$84)
; Note: PTOFF and MSGP are shell display ZP that are idle when the engine runs.
; Called by: virtually every engine routine that opens or deletes a file.
EFNAME:
    STA PTOFF          ; save token offset (TOUPPER below clobbers A)
    STY MSGP           ; save extension ptr lo for (MSGP),Y indirect read
    STX MSGP+1         ; save extension ptr hi
    JSR DEV_DRV        ; fill FNAME[0..2] with current .DRIVE device (default "H1:")
    LDX PTOFF          ; recover token offset -> index into TOKBUF
    LDA TOKBUF+2,X     ; START: 1-based character position in INBUF
    STA RST
    LDA TOKBUF+3,X     ; LEN: character count
    STA RLN
    LDX #3             ; write position after the 3-byte device prefix "H1:"
EFN1:
    LDA RLN
    BEQ EFN2           ; all name chars copied: append extension
    LDY RST
    DEY                ; 1-based START -> 0-based INBUF index
    LDA INBUF,Y
    JSR TOUPPER        ; DOS filenames are uppercase
    STA FNAME,X
    INX
    INC RST
    DEC RLN
    JMP EFN1
EFN2:
    LDY #0
EFN3:
    LDA (MSGP),Y       ; (zp),Y: read byte from extension string via pointer in MSGP/$84
    BEQ EFN4           ; null terminator: end of extension string
    STA FNAME,X
    INX
    INY
    JMP EFN3
EFN4:
    LDA #$9B           ; ATASCII EOL: CIO filename terminator (not '\0' on Atari)
    STA FNAME,X
    RTS

SCHEXT:
    dta c'.SCH',0      ; zero-terminated extension strings passed to EFNAME
DATEXT:
    dta c'.DAT',0

; EF_OPEN  Open IOCB #1 to the filename already in FNAME ($53E0).
; Input:  A = CIO access mode: 4=read, 8=write/create, 9=append/create,
;             12=update (read+write without truncate; for DELETE/UPDATE)
; Output: A = CIO status; N set (A < 0) means error
; Clobbers: A, X (CIOV also trashes $CB-$D1 and other ZP -- see MEMMAP.TXT)
; Caller checks BPL/BMI on return to detect errors.
EF_OPEN:
    STA IC1AX1         ; AUX1 = access mode (4/8/9/12)
    LDA #0
    STA IC1AX2         ; AUX2 = 0 (device type, 0 = default)
    LDA #<FNAME
    STA IC1BAL         ; buffer address lo = FNAME
    LDA #>FNAME
    STA IC1BAH         ; buffer address hi
    LDA #C_OPEN        ; CIO command = OPEN (3)
    STA IC1COM
    LDX #CIOB1         ; select IOCB #1 (channel offset $10)
    JMP CIOV           ; tail call: returns CIO status in A and flags

; EF_CLOS  Close IOCB #1.  Called by all success paths and by EERR on error.
; Harmless if the channel was not open.  Clobbers A, X.
EF_CLOS:
    LDA #C_CLOSE       ; CIO command = CLOSE (12)
    STA IC1COM
    LDX #CIOB1
    JMP CIOV           ; tail call; return value ignored by most callers

; EF_PUTN  Write X bytes from buffer at A(lo)/Y(hi) to IOCB #1.
; Input:  A = buffer address lo, Y = buffer address hi, X = byte count (1-255)
; Output: A = CIO status; N set means write error
; Clobbers: A, X (Y preserved by CIOV)
EF_PUTN:
    STA IC1BAL         ; buffer lo
    STY IC1BAH         ; buffer hi
    TXA
    STA IC1BLL         ; byte count lo (X fits in 8 bits)
    LDA #0
    STA IC1BLH         ; byte count hi = 0 (count <= 255)
    LDA #C_PUTCH       ; CIO command = PUT CHARS (11, no EOL appended)
    STA IC1COM
    LDX #CIOB1
    JMP CIOV           ; tail call; returns status in A

; EF_DEL  Delete the file named in FNAME via CIO XIO (command C_DELETE = 33).
; IOCB #1 must NOT be open; XIO delete uses an unopened channel.
; Returns carry clear on success, carry set if the file was not found or error.
; Clobbers: A, X
EF_DEL:
    LDA #<FNAME
    STA IC1BAL         ; filename buffer (the XIO delete command reads FNAME)
    LDA #>FNAME
    STA IC1BAH
    LDA #0
    STA IC1BLL         ; length = 0 (not used for delete)
    STA IC1BLH
    STA IC1AX1         ; AUX1 = 0
    STA IC1AX2         ; AUX2 = 0
    LDA #C_DELETE      ; XIO command 33 = delete file
    STA IC1COM
    LDX #CIOB1
    JSR CIOV           ; N set on error
    BMI EF_DEL_ERR
    CLC
    RTS
EF_DEL_ERR:
    SEC
    RTS

; J_GOT  After a JOIN / UPDATE..FROM batch read (EJ_READ): turn the byte count
; into the batch end pointer, or report end of file.
; Input:  X = IOCB offset just read, Y = 0 for the T1 batch (J_PE, PRIBUF,
;         flag $BC) or 2 for the T2 batch (J_SE, SECBUF, flag $BE);
;         J_LENL/J_LENH = the byte count that was requested.
; Output: C=1 = rows to process: J_PE/J_SE (by Y) = buffer + count.
;         C=0 = end of file.
; DOS 2 D: quirk (2026-12-04): a table built by single INSERTs has one row per
; sector (DOS 2 append starts a new sector).  When a big GET CHARS reaches end
; of file part way, its count is right, but on D: the NEXT read hands back the
; last sector again = a copy of the last row (H: returns 0).  The join used
; that copy as one more batch: CARDDEMO gave every rank x Spades and Ace x
; every suit twice (70 cards, not 52); TESTJOIN test 1 gave +7.  So a short
; read (fewer bytes than requested) marks its batch as the last one, and the
; next read is ignored and reported as end of file.  The callers reset the
; flags to 0 before a join (EJ_RUN) / UPDATE..FROM (UPJ_GO).
JG_EOF = $BC            ; $BC = T1 flag, $BE = T2 flag (indexed by Y = 0 / 2)
J_GOT:
    LDA JG_EOF,Y
    BNE JG_END          ; the previous read was short: past end of file
    LDA ICBLL,X
    ORA ICBLH,X
    BEQ JG_END          ; nothing read: end of file
    LDA ICBLL,X
    STA J_PE,Y          ; J_PE (Y=0) or J_SE (Y=2); absolute,Y addressing
    CMP J_LENL          ; count - requested (16-bit): C=0 = short read
    LDA ICBLH,X
    SBC J_LENH
    BCS JG_FULL
    LDA #1
    STA JG_EOF,Y        ; short read: this is the last batch
JG_FULL:
    LDA ICBLH,X
    CLC
    ADC JG_PG,Y         ; + buffer page (both buffers are page-aligned)
    STA J_PE+1,Y
    SEC
    RTS
JG_END:
    LDA #0
    STA JG_EOF,Y        ; ready for the next file / reopen
    CLC
    RTS
JG_PG:   dta >PRIBUF,0,>SECBUF

; TOUPPER  Convert ASCII character in A to uppercase if it is 'a'-'z'.
; Input:  A = any character
; Output: A = same character, uppercased if it was a lowercase ASCII letter
; Clobbers: nothing (flags reflect the result)
TOUPPER:
    CMP #'a'
    BCC ETU1           ; below 'a': not lowercase, leave unchanged
    CMP #'z'+1
    BCS ETU1           ; above 'z': not lowercase, leave unchanged
    SEC
    SBC #32            ; 'a'-'z' are ASCII 97-122; subtract 32 -> 'A'-'Z' (65-90)
ETU1:
    RTS

; COLTYP  Map parser column KIND keyword id to .SCH type byte.
; Input:  A = PL_COLS KIND: K_INT (34), K_REAL (43), or K_CHAR (35)
; Output: A = SCH type byte: 1 (INT), 2 (REAL), 3 (CHAR)
; Clobbers: nothing (A replaced)
; Note: K_CHAR is the fall-through case (not tested explicitly).
COLTYP:
    CMP #K_INT
    BNE ECT1
    LDA #1             ; INT -> type byte 1
    RTS
ECT1:
    CMP #K_REAL
    BNE ECT2
    LDA #2             ; REAL -> type byte 2
    RTS
ECT2:
    LDA #3             ; everything else (K_CHAR) -> type byte 3
    RTS

; THISCOLSIZ_K  Return the fixed stored byte size for KIND keyword in A.
; Input:  A = KIND: K_INT->2, K_REAL->6, K_CHAR->1 (placeholder, not n+1)
; Output: A = stored byte size (INT 2, REAL 6; CHAR returns 1 as a placeholder)
; Note: for CHAR the caller (THISCOLSIZ) replaces this with the real n+1.
THISCOLSIZ_K:
    CMP #K_INT
    BNE ETK1
    LDA #2             ; INT always takes 2 bytes (signed 16-bit little-endian)
    RTS
ETK1:
    CMP #K_REAL
    BNE ETK2
    LDA #6             ; REAL always takes 6 bytes (Atari BCD float)
    RTS
ETK2:
    LDA #1             ; CHAR placeholder; THISCOLSIZ overwrites with n+1
    RTS

; THISCOLSIZ  Return the actual stored byte size for column ECIDX.
; Input:  ECIDX ($EB) = column index; PL_COLS = parser column array
; Output: A = stored byte size: INT 2, REAL 6, CHAR(n) n+1
; Clobbers: A, X, Y, RST, RLN, EROW ($E8), ENULL ($E9) for CHAR columns
; Note: trashes EROW and ENULL via TOKNUM; CREATE saves/restores both before calling.
;       CHAR(255) returns 255 so CREATE's stride check catches the overflow.
THISCOLSIZ:
    JSR COLIDX         ; X = ECIDX * 3 -> index into PL_COLS
    LDA PL_COLS,X      ; KIND keyword id
    CMP #K_CHAR
    BNE ETSZ1          ; not CHAR: use fixed-size helper
    LDA PL_COLS+2,X    ; EXTRA = token offset of the size number, e.g. CHAR(10)
    JSR TOKNUM         ; convert size token to binary (0-255)
    CLC
    ADC #1             ; add 1 for the length-prefix byte (CHAR storage is [len][chars...])
    BCC ETSZ0          ; no overflow: return n+1
    LDA #255           ; overflow: return 255 (triggers stride-too-large error in CREATE)
ETSZ0:
    RTS
ETSZ1:
    JMP THISCOLSIZ_K   ; INT or REAL: delegate to the fixed-size helper

; TOKNUM  Convert a decimal number token at TOKBUF offset A to 8-bit binary.
; Input:  A = token offset; the token must be T_NUM (digit chars in INBUF)
; Output: A = binary value 0-255; RLN = 0, RST advanced past the digits
; Clobbers: A, X, Y, EROW ($E8), ENULL ($E9)
; Algorithm: left-to-right digit accumulation, EROW = EROW*10 + digit.
;            ENULL is used as a temporary for the *2 partial product.
; Note: trashes EROW and ENULL -- caller saves EROW if stride accumulation in progress.
TOKNUM:
    TAX
    LDA TOKBUF+2,X     ; START (1-based)
    STA RST
    LDA TOKBUF+3,X     ; LEN
    STA RLN
    LDA #0
    STA EROW           ; accumulator starts at 0
ETN1:
    LDA RLN
    BEQ ETN2           ; all digits consumed
    LDA EROW
    ASL
    STA ENULL          ; ENULL = EROW * 2  (temporary)
    ASL
    ASL                ; A    = EROW * 8
    CLC
    ADC ENULL          ; A    = EROW * 8 + EROW * 2 = EROW * 10
    LDY RST
    DEY                ; 1-based START -> 0-based index
    CLC
    ADC INBUF,Y        ; add the next digit's ASCII value
    SEC
    SBC #'0'           ; subtract '0' (48) to convert ASCII to 0-9
    STA EROW           ; EROW = EROW * 10 + digit
    INC RST
    DEC RLN
    JMP ETN1
ETN2:
    LDA EROW           ; return result in A
    RTS

