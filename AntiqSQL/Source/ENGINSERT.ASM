; =============================================================================
; EINSERT  INSERT INTO table [cols] VALUES (vals)
;
; Two forms:
;   Implied order (PL_NCOL=0): value i goes to schema column i.
;   Named columns (PL_NCOL>0): each value goes to the named column.
; Row is built in ROWBUF ($5600) then appended to TABLE.DAT (CIO mode 9).
; Schema row count at EI_SCH+6/+7 is incremented and .SCH rewritten.
;
; Input:  PL_TABLE, PL_NCOL, PL_NVAL, PL_COLS, PL_VALS (from PARSE)
; Output: carry clear on success; JMP EERR on error (EM_VALCNT, EM_BADCOL, 0=CIO)
; ZP used: ECIDX ($EB) value loop, EROW ($E8) stride, ECOFF ($EA) schema ncol,
;           EI_HI ($A1) column index, EI_DST ($CE) ROWBUF offset, EI_VTOK ($CD)
; Buffers: EI_SCH ($5500) schema, ROWBUF ($5600) assembled row
; =============================================================================
EINSERT:
    ; --- 1. Read schema into EI_SCH (up to 255 bytes = header + 15*16 col recs) ---
    LDA PL_TABLE
    LDY #<SCHEXT
    LDX #>SCHEXT
    JSR EFNAME             ; build "Hd:TABLE.SCH\9B" in FNAME
    LDA #4                 ; CIO mode 4 = read
    JSR EF_OPEN
    BPL EI_SCH_RD
    JMP EI_CIO             ; open failed
EI_SCH_RD:
    LDA #<EI_SCH
    LDY #>EI_SCH
    LDX #255               ; read up to 255 bytes (whole schema fits)
    JSR EF_GETN            ; EF_GETN: in META.ASM; short reads (EOF) return positive status
    JSR EF_CLOS

    ; verify magic bytes 'S','Q' (sanity check for a valid schema file)
    LDA EI_SCH+0
    CMP #'S'
    BEQ EI_SQ1
    JMP EI_CIO             ; not a valid schema
EI_SQ1:
    LDA EI_SCH+1
    CMP #'Q'
    BEQ EI_SQ2
    JMP EI_CIO
EI_SQ2:

    LDA EI_SCH+3           ; EI_SCH[3] = ncol
    STA ECOFF              ; ECOFF (EI_NCOL alias) = number of columns in table
    LDA EI_SCH+5           ; EI_SCH[5] = stride
    STA EROW               ; EROW (EI_STRIDE alias) = bytes per row

    ; --- 2. Validate value count ---
    ; Named INSERT: PL_NCOL named columns must match PL_NVAL values.
    ; Implied INSERT: PL_NVAL values must match the schema's column count.
    LDA PL_NCOL            ; PL_NCOL = 0 means implied order (no column list)
    BEQ EI_CHKIMP
    CMP PL_NVAL            ; named: column count must equal value count
    BEQ EI_BUILD
    JMP EI_MISMATCH
EI_CHKIMP:
    LDA PL_NVAL            ; implied: value count must equal schema ncol
    CMP ECOFF
    BEQ EI_BUILD
    JMP EI_MISMATCH

    ; --- 3. Build row in ROWBUF ---
    ; First zero the whole row (so NULL columns and pad bytes are clean),
    ; then set status byte to 1 (live), then fill each column's value.
EI_BUILD:
    LDA #0
    LDX EROW               ; loop counter = stride (1-255)
EI_CLR:
    DEX
    STA ROWBUF,X           ; zero ROWBUF[stride-1] .. ROWBUF[0]; DEX sets Z when X reaches 0
    BNE EI_CLR             ; BNE: stop when DEX reaches 0 (Z set after the last DEX)
    LDA #1
    STA ROWBUF             ; ROWBUF[0] = status byte 1 = live row

    LDA #0
    STA ECIDX              ; EI_VIDX = value loop counter (0..PL_NVAL-1)

EI_VLOOP:
    LDA ECIDX
    CMP PL_NVAL
    BCC EI_VLOOP_GO        ; while ECIDX < PL_NVAL
    JMP EI_VDONE
EI_VLOOP_GO:
    ; Find the target schema column for this value.
    LDA PL_NCOL
    BEQ EI_COL_IMP         ; implied order: column index = value index
    ; Named INSERT: search schema for the name from PL_COLS[ECIDX*3+1].
    JSR EI_FINDCOL         ; A = schema col index (0-based), EVEC -> col record; $FF=not found
    CMP #$FF
    BNE EI_COL_OK
    JMP EI_BADCOL_ERR      ; named column not in schema
EI_COL_IMP:
    ; Implied order: column j (EI_HI) = ECIDX; set EVEC to its schema record.
    LDA ECIDX
    STA EI_HI              ; save j for the null-bitmap code below (EI_SETSCHP trashes A)
    JSR EI_SETSCHP         ; EVEC -> schema column record ECIDX
    JMP EI_COL_OK2
EI_COL_OK:
    STA EI_HI              ; save j = schema column index (returned by EI_FINDCOL)
EI_COL_OK2:
    ; Load the value token offset for this slot.
    LDX ECIDX
    LDA PL_VALS,X          ; PL_VALS[ECIDX] = token offset for this value
    STA EI_VTOK            ; save for the type-dispatch routines below

    ; check for LASTID([table]) pseudo-function: returns the last AUTO id
    LDX EI_VTOK
    LDA TOKBUF,X           ; token type
    CMP #T_KW
    BNE EI_NOT_LASTID
    LDA TOKBUF+1,X         ; keyword sub-type
    CMP #K_LASTID
    BNE EI_NOT_LASTID
    JSR EI_DO_LASTID       ; handle LASTID: writes value to ROWBUF at EVEC[12]
    INC ECIDX
    JMP EI_VLOOP
EI_NOT_LASTID:
    ; Check if this is an IDENTITY (AUTO) column receiving NULL: auto-increment.
    LDY #13
    LDA (EVEC),Y           ; (EVEC),Y: schema column[13] = flags byte
    BEQ EI_NOID            ; bit 0 = AUTO; zero means not AUTO
    ; AUTO column: check if the value token is NULL
    LDX EI_VTOK
    LDA TOKBUF,X           ; token type
    CMP #T_KW
    BNE EI_NOID
    LDA TOKBUF+1,X         ; keyword id
    CMP #K_NULL
    BNE EI_NOID
    ; NULL on IDENTITY column: auto-increment NEXT_ID, store new value in ROWBUF
    LDY #12
    LDA (EVEC),Y           ; column data offset within row
    STA EI_DST
    INC EI_SCH+8           ; EI_SCH[8] = NEXT_ID lo: increment
    BNE EI_AID_OK
    INC EI_SCH+9           ; carry into NEXT_ID hi
EI_AID_OK:
    LDY EI_DST
    LDA EI_SCH+8           ; new NEXT_ID lo
    STA ROWBUF,Y           ; store as little-endian INT at the column's offset
    INY
    LDA EI_SCH+9           ; new NEXT_ID hi
    STA ROWBUF,Y
    INC ECIDX
    JMP EI_VLOOP
EI_NOID:
    ; Check for explicit NULL value (non-IDENTITY column).
    LDX EI_VTOK
    LDA TOKBUF,X           ; token type
    CMP #T_KW
    BNE EI_NULL_NO
    LDA TOKBUF+1,X         ; keyword id
    CMP #K_NULL
    BNE EI_NULL_NO
    ; explicit NULL: set the column's null bit in ROWBUF[1 + j>>3].
    ; The column data bytes stay as zero (from EI_CLR) -- we only set the bit.
    LDA EI_HI              ; j = schema column index
    LSR
    LSR
    LSR                    ; j >> 3 = byte index within the null bitmap
    TAX
    LDA EI_HI
    AND #7                 ; j AND 7 = bit position within that byte
    TAY
    LDA BITMASK,Y          ; BITMASK[0..7] = 1,2,4,8,16,32,64,128 (single-bit masks)
    ORA ROWBUF+1,X         ; ROWBUF[1+j>>3] |= bit(j AND 7)
    STA ROWBUF+1,X
    INC ECIDX
    JMP EI_VLOOP
EI_NULL_NO:
    ; Non-null value: convert and store via EI_PUTVAL.
    JSR EI_PUTVAL          ; writes to ROWBUF at EVEC[12] using EVEC[10..12] for type/size/off
    INC ECIDX
    JMP EI_VLOOP

EI_VDONE:
    ; --- 4. Append row to TABLE.DAT (CIO mode 9 = append / create if absent) ---
    LDA PL_TABLE
    LDY #<DATEXT
    LDX #>DATEXT
    JSR EFNAME
    LDA #9                 ; mode 9 = append: adds to end of file, creates if not found
    JSR EF_OPEN
    BMI EI_CIO

    JSR IS_AUTOFIX         ; if any explicit value went into an AUTO column, raise NEXT_ID
    LDA #<ROWBUF
    LDY #>ROWBUF
    ; Reload stride from EI_SCH[5] rather than EROW ($E8) because the H: handler
    ; may have clobbered EROW during the EF_OPEN CIOV call above.
    LDX EI_SCH+5           ; stride
    JSR EF_PUTN            ; write one full row
    BMI EI_CIO2
    JSR EF_CLOS

    ; --- 5. Update row count in schema and rewrite TABLE.SCH ---
    ; Row count is a 16-bit little-endian value at EI_SCH[6..7].
    INC EI_SCH+6           ; increment lo byte
    BNE EI_CNT_OK          ; no carry into hi byte
    INC EI_SCH+7           ; carry: increment hi byte
EI_CNT_OK:
    LDA PL_TABLE
    LDY #<SCHEXT
    LDX #>SCHEXT
    JSR EFNAME
    LDA #8                 ; mode 8 = write / truncate
    JSR EF_OPEN
    BMI EI_CIO

    ; Schema size = 12 (header) + ncol * 16 (column records).
    ; Reload ncol from EI_SCH[3]: the H: handler may have trashed ECOFF ($EA) in EF_OPEN.
    LDA EI_SCH+3           ; ncol
    ASL
    ASL
    ASL
    ASL                    ; ncol * 16 (4 left-shifts)
    CLC
    ADC #12                ; + 12-byte header
    TAX                    ; X = total byte count (fits in 8 bits: max 15 cols -> 252+12=252)
    LDA #<EI_SCH
    LDY #>EI_SCH
    JSR EF_PUTN            ; write updated schema (row count / NEXT_ID now reflected)
    BMI EI_CIO2
    JSR EF_CLOS
    RTS

EI_CIO2:
    JSR EF_CLOS            ; close before calling EERR so IOCB #1 is free
EI_CIO:
    LDA #0                 ; EM_CIO = 0
    JMP EERR
EI_MISMATCH:
    LDA #EM_VALCNT         ; wrong number of values
    JMP EERR
EI_BADCOL_ERR:
    LDA #EM_BADCOL         ; named column not found in schema
    JMP EERR

; =============================================================================
; EI_DO_LASTID  Handle LASTID([tablename]) value in an INSERT.
; LASTID with no arg returns the current NEXT_ID of the INSERT target table.
; LASTID(othertable) reads that table's .SCH header and returns its NEXT_ID.
; Writes the 2-byte little-endian INT result to ROWBUF at EVEC[12] (col offset).
;
; Input:  EI_VTOK = token offset of the K_LASTID keyword token
;         TOKBUF layout from EI_VTOK: [KW K_LASTID] [SYM '('] [ID name] [SYM ')']
;         (each token is 4 bytes, so +4 = next token type/sub, +8 = one after that)
;         EVEC -> schema col record for the destination column
; Output: ROWBUF at column offset = NEXT_ID (lo byte then hi byte)
; Clobbers: A, X, Y, EI_LO ($A0), EI_HI ($A1), FNAME, RST, RLN
; =============================================================================
EI_DO_LASTID:
    LDX EI_VTOK
    LDA TOKBUF+4,X         ; token at VTOK+1: type of the token following LASTID
    CMP #T_SYM
    BNE EI_LID_SELF        ; no '(' follows: use the INSERT table's own NEXT_ID
    LDA TOKBUF+5,X         ; sub byte: which symbol
    CMP #'('
    BNE EI_LID_SELF        ; not '(': use self
    ; The tablename identifier is at TOKBUF[EI_VTOK+8] (two tokens past K_LASTID).
    LDA EI_VTOK
    CLC
    ADC #8                 ; advance two 4-byte token records to reach the name token
    LDY #<SCHEXT
    LDX #>SCHEXT
    JSR EFNAME             ; build "Hd:TABLENAME.SCH\9B" in FNAME
    LDA #4                 ; CIO mode 4 = read
    JSR EF_OPEN
    BMI EI_LID_SELF        ; open failed: fall back to INSERT table's own NEXT_ID
    LDA #<EI_SCH2
    LDY #>EI_SCH2
    LDX #12                ; read just the 12-byte header; NEXT_ID is at bytes [8..9]
    JSR EF_GETN
    JSR EF_CLOS
    LDA EI_SCH2+8          ; foreign table NEXT_ID lo
    STA EI_LO
    LDA EI_SCH2+9          ; foreign table NEXT_ID hi
    STA EI_HI
    JMP EI_LID_STORE
EI_LID_SELF:
    LDA EI_SCH+8           ; INSERT table's own NEXT_ID lo (may have been updated by AUTO)
    STA EI_LO
    LDA EI_SCH+9
    STA EI_HI
EI_LID_STORE:
    LDY #12
    LDA (EVEC),Y           ; (EVEC),Y: column[12] = data offset within ROWBUF
    TAY                    ; use it as direct ROWBUF index
    LDA EI_LO
    STA ROWBUF,Y           ; write NEXT_ID lo byte at column's data offset
    INY
    LDA EI_HI
    STA ROWBUF,Y           ; write NEXT_ID hi byte
    RTS

; =============================================================================
; EI_SETSCHP  Set EVEC ($EC/$ED) to point to schema column record A in EI_SCH.
; Column records start at EI_SCH+12 (after the 12-byte header); each is 16 bytes.
; So: EVEC = EI_SCH+12 + A*16.
; Input:  A = column index 0-based (up to 30 for joined schemas)
; Output: EVEC -> the 16-byte column record (use (EVEC),Y to read fields)
; Clobbers: A, EVEC ($EC/$ED)
; Note: 16-bit arithmetic is used (4 ASL/ROL pairs) because JOIN merges schemas
;       that can have up to 30 columns, so A*16 can exceed 255.
; =============================================================================
EI_SETSCHP:
    STA EVEC               ; lo byte of A (index)
    LDA #0
    STA EVEC+1             ; hi byte = 0 initially
    ; multiply EVEC by 16 using four left-shifts with carry into hi byte
    ASL EVEC
    ROL EVEC+1             ; *2
    ASL EVEC
    ROL EVEC+1             ; *4
    ASL EVEC
    ROL EVEC+1             ; *8
    ASL EVEC
    ROL EVEC+1             ; *16; now EVEC = index * 16
    ; add EI_SCH+12 to get the absolute address
    LDA EVEC
    CLC
    ADC #<(EI_SCH+12)
    STA EVEC
    LDA EVEC+1
    ADC #>(EI_SCH+12)      ; propagate carry from lo byte addition
    STA EVEC+1
    RTS

; =============================================================================
; EI_FINDCOL  Find schema column matching PL_COLS[ECIDX*3+1] (the name token
;             of the ECIDX-th named column in the INSERT column list).
; Input:  ECIDX = INSERT value loop index (0-based)
; Output: A = schema column index (0-based); EVEC -> that column's record
;         A = $FF if not found
; Clobbers: A, X, Y, RST, RLN, EI_SCHIDX ($CB), EI_SRST ($CC), EI_SRLN ($CD)
; Note: RST/RLN are saved in EI_SRST/EI_SRLN before the loop because EI_NAMEEQ
;       advances RST as it reads token chars; they are restored for each compare.
; =============================================================================
EI_FINDCOL:
    LDA ECIDX              ; EI_VIDX = current value index
    ASL
    CLC
    ADC ECIDX              ; ECIDX * 3 = PL_COLS byte offset for this entry
    TAX
    LDA PL_COLS+1,X        ; PL_COLS[ECIDX*3+1] = NAME: token offset for the column name
    TAX                    ; X = token offset -> index into TOKBUF for the name token
; EI_FINDTOK  Shared entry: search for schema column matching TOKBUF name token at X.
; The token may be "name" alone or "table.name"; EJ_COLRANGE resolves the qualifier
; to a schema search range [EJ_CLO..EJ_CHI) so joins work correctly.
; For single-table statements EJ_COLRANGE always gives the full column range.
EI_FINDTOK:
    JSR EJ_COLRANGE        ; X may advance past "qualifier."; sets EJ_CLO/EJ_CHI search range
    BCS EI_FC_NOTFOUND     ; C=1 means unknown qualifier name -> not found
    LDA TOKBUF+2,X         ; START of field-name token (1-based position in INBUF)
    STA RST
    STA EI_SRST            ; save so we can restore before each EI_NAMEEQ call
    LDA TOKBUF+3,X         ; LEN of field-name token
    STA RLN
    STA EI_SRLN
    LDA EJ_CLO
    STA EI_SCHIDX          ; schema search starts at EJ_CLO (lo column index for this table)
EI_FC1:
    LDA EI_SCHIDX
    CMP EJ_CHI             ; reached end of column range for this table?
    BCS EI_FC_NOTFOUND     ; yes: column not found
    LDA EI_SCHIDX
    JSR EI_SETSCHP         ; EVEC -> schema column record EI_SCHIDX
    LDA EI_SRST            ; restore RST before comparing (EI_NAMEEQ advances it)
    STA RST
    LDA EI_SRLN
    STA RLN
    JSR EI_NAMEEQ          ; compare token name against schema col name; Z=1 if match
    BEQ EI_FC_FOUND
    INC EI_SCHIDX
    JMP EI_FC1
EI_FC_FOUND:
    LDA EI_SCHIDX          ; return column index; EVEC already points to it
    RTS
EI_FC_NOTFOUND:
    LDA #$FF               ; sentinel: not found
    RTS

; =============================================================================
; EI_NAMEEQ  Compare uppercased token text (INBUF[RST-1..RST+RLN-2]) against
;            the 10-byte space-padded schema column name at (EVEC)[0..9].
; Input:  RST = 1-based start of token text in INBUF; RLN = token length
;         EVEC -> schema column record (name is in bytes [0..9])
; Output: Z=1 (A=0) if equal; Z=0 (A=$FF) if not equal
; Clobbers: A, X, Y, EI_SZ ($9F), ENULL ($E9)
; Note: RST is advanced as token chars are consumed; caller must save and restore
;       RST/RLN before each call when searching multiple schema columns.
;       Token text shorter than 10 chars is compared as if space-padded on the right.
; =============================================================================
EI_NAMEEQ:
    LDA RLN
    STA EI_SZ              ; EI_SZ counts how many token chars remain
    LDY #0                 ; Y = schema name position (0..9)
EI_NE1:
    CPY #10                ; schema name field is exactly 10 bytes
    BCS EI_NE_MATCH        ; matched all 10 without a mismatch: equal
    LDA EI_SZ
    BEQ EI_NE_SPC          ; ran out of token chars: pad with spaces for comparison
    LDX RST
    DEX                    ; convert 1-based RST to 0-based INBUF index
    LDA INBUF,X            ; read next token char
    JSR TOUPPER            ; case-insensitive compare
    DEC EI_SZ
    INC RST                ; advance token position
    JMP EI_NE_GOT
EI_NE_SPC:
    LDA #' '               ; space-pad short token (schema names are space-padded on the right)
EI_NE_GOT:
    STA ENULL              ; stash token char in ZP while (EVEC),Y loads schema char
    LDA (EVEC),Y           ; (zp),Y: read schema name byte at position Y
    CMP ENULL              ; compare schema char to token char
    BNE EI_NE_NO           ; mismatch: not equal
    INY
    JMP EI_NE1
EI_NE_NO:
    LDA #$FF               ; Z=0: not equal
    RTS
EI_NE_MATCH:
    LDA #0                 ; Z=1: equal
    RTS

; =============================================================================
; EI_PUTVAL  Convert value token at EI_VTOK and store it in ROWBUF.
; Reads column metadata from EVEC (set by EI_FINDCOL or EI_SETSCHP).
; Dispatches on column type to EI_PUT_CHAR / EI_PUT_INT / EI_PUT_REAL.
; Input:  EI_VTOK = token offset; EVEC -> schema column record
; Output: ROWBUF at column's data offset filled with the converted value
; Clobbers: A, X, Y, EI_DST ($CE), EI_SZ ($9F), and what each PUT clobbers
; =============================================================================
EI_PUTVAL:
    LDY #12
    LDA (EVEC),Y           ; col.offset: byte offset of this column's data within ROWBUF
    STA EI_DST
    LDY #11
    LDA (EVEC),Y           ; col.size: stored byte width (INT=2, REAL=6, CHAR=n+1)
    STA EI_SZ
    LDY #10
    LDA (EVEC),Y           ; col.type: 1=INT, 2=REAL, 3=CHAR
    CMP #1
    BEQ EI_PUT_INT         ; INT: branch forward (CHAR code is in between)
    CMP #2
    BNE EI_PUT_CHAR        ; type != 2: must be CHAR (fall through 2 bytes below)
    JMP EI_PUT_REAL        ; REAL: longer jump needed

; =============================================================================
; EI_PUT_CHAR  Write CHAR value as [len][chars...][$00 pad] in ROWBUF.
; Storage format: n+1 bytes -- a 1-byte length prefix followed by n character
; bytes.  Strings shorter than n are zero-padded at the right; longer ones
; are truncated to n chars.
; Example: "HELLO" into CHAR(10) -> 05 48 45 4C 4C 4F 00 00 00 00 00
; Input:  EI_DST = field byte offset in ROWBUF; EI_SZ = n+1 (from col.size)
;         EI_VTOK = string token (START/LEN in TOKBUF; text in INBUF, quotes stripped)
; Output: ROWBUF[EI_DST..EI_DST+n] = [len][chars...][0 padding]
; Clobbers: A, X, Y, EI_SZ, RST ($88), RLN ($89)
; =============================================================================
EI_PUT_CHAR:
    DEC EI_SZ              ; EI_SZ was n+1; now EI_SZ = n (max chars, not counting len byte)
    LDX EI_VTOK
    LDA TOKBUF+2,X         ; START: 1-based position of string content in INBUF (quotes stripped)
    STA RST
    LDA TOKBUF+3,X         ; LEN: content character count (without quotes)
    CMP EI_SZ              ; truncate to column width if too long
    BCC EI_PC0             ; LEN < EI_SZ: use LEN as-is
    LDA EI_SZ              ; LEN >= n: use n (truncate)
EI_PC0:
    STA RLN                ; RLN = copy count = min(LEN, n)
    LDX EI_DST
    STA ROWBUF,X           ; write length prefix at EI_DST
    INC EI_DST             ; advance past the length byte to the char area
    LDA EI_SZ
    SEC
    SBC RLN                ; pad count = n - copy count
    STA EI_SZ              ; EI_SZ = number of zero pad bytes at the end

    ; Copy RLN chars from INBUF (Y = 0-based index) to ROWBUF (X = index).
    LDA RST
    SEC
    SBC #1                 ; convert 1-based START to 0-based INBUF index
    TAY
    LDX EI_DST
    LDA RLN
    BEQ EI_PC_PAD          ; zero-length string: skip to padding
EI_PC1:
    LDA INBUF,Y
    STA ROWBUF,X
    INX
    INY
    DEC RLN
    BNE EI_PC1
    STX EI_DST             ; save updated destination for the pad loop

EI_PC_PAD:
    ; Write EI_SZ zero bytes for padding (may be zero bytes if string filled the field).
    LDA EI_SZ
    BEQ EI_PC_DONE
    LDA #0
    LDX EI_DST
EI_PC2:
    STA ROWBUF,X
    INX
    DEC EI_SZ
    BNE EI_PC2
EI_PC_DONE:
    RTS

; =============================================================================
; EI_PUT_INT  Parse a decimal token and store as 2-byte signed little-endian INT.
; Accepts an optional leading '-' for negative numbers.
; The tokenizer emits '-' + digits as a single T_NUM token (TOKCORE SYMBOL).
; Input:  EI_VTOK = number token offset; EI_DST = field byte offset in ROWBUF
; Output: ROWBUF[EI_DST..EI_DST+1] = 16-bit signed integer, little-endian
; Clobbers: A, X, Y, EI_LO ($A0), EI_HI ($A1), EI_SZ ($9F), RST, RLN,
;           EI_SRCP_L ($CB), EI_SRCP_H ($CC) [via EI_MUL10ADD]
; Note: EI_SZ is reused here as the negative flag (not for column size);
;       this is safe because INT size is a fixed 2 bytes, never needed.
; =============================================================================
EI_PUT_INT:
    LDA #0
    STA EI_LO          ; accumulator lo = 0
    STA EI_HI          ; accumulator hi = 0
    STA EI_SZ          ; EI_SZ = 0 means positive; 1 means negative (repurposed flag)
    LDX EI_VTOK
    LDA TOKBUF+2,X     ; START (1-based)
    STA RST
    LDA TOKBUF+3,X     ; LEN
    STA RLN
    LDA RST
    SEC
    SBC #1             ; convert 1-based START to 0-based INBUF index
    TAY
    LDA INBUF,Y
    CMP #'-'
    BNE EI_PI1         ; no leading minus: proceed with digit loop
    INC EI_SZ          ; set negative flag
    INY                ; skip past the '-'
    DEC RLN
EI_PI1:
    LDA RLN
    BEQ EI_PI_DONE     ; all digits consumed
    LDA INBUF,Y
    SEC
    SBC #'0'           ; ASCII '0'-'9' -> binary 0-9
    JSR EI_MUL10ADD    ; EI_HI:EI_LO = EI_HI:EI_LO * 10 + digit
    INY
    DEC RLN
    JMP EI_PI1
EI_PI_DONE:
    LDA EI_SZ
    BEQ EI_PI_STORE    ; positive: store as-is
    ; Two's complement negation: 0 - EI_HI:EI_LO = -(EI_HI:EI_LO).
    ; SEC before the first SBC sets the borrow-not flag correctly for subtraction.
    SEC
    LDA #0
    SBC EI_LO
    STA EI_LO          ; lo = 0 - lo (carry = not-borrow propagated to hi)
    LDA #0
    SBC EI_HI
    STA EI_HI          ; hi = 0 - hi - borrow
EI_PI_STORE:
    LDX EI_DST
    LDA EI_LO
    STA ROWBUF,X       ; lo byte first (little-endian)
    INX
    LDA EI_HI
    STA ROWBUF,X       ; hi byte second
    RTS

; =============================================================================
; EI_PUT_REAL  Convert ASCII number token to Atari 6-byte BCD float; store in ROWBUF.
; Uses AFP ($D800, OS FP ROM) which reads from LBUFF ($0580) via CIX ($F2).
; ROWBUF is pre-zeroed by EI_CLR; on AFP overflow (C=1) the zeros remain (store 0).
; AFP uses ZP $D4-$FF (including FR0 $D4-$D9 as output, CIX $F2, INBUFF $F3/$F4).
; No shell state lives in $D4-$FF when the engine runs (see MEMMAP.TXT).
; Input:  EI_VTOK = number token offset; EI_DST = field byte offset in ROWBUF
; Output: ROWBUF[EI_DST..EI_DST+5] = 6-byte Atari BCD float (FR0 format)
; Clobbers: A, X, Y, EI_SZ ($9F), FR0 ($D4-$D9), LBUFF ($0580 area), $F3/$F4/CIX
; =============================================================================
EI_PUT_REAL:
    LDX EI_VTOK
    LDA TOKBUF+3,X         ; LEN: number of token characters
    BEQ EPR_DONE           ; zero-length token: leave ROWBUF zeroed (AFP would fail)
    STA EI_SZ              ; loop counter for the copy
    LDA TOKBUF+2,X         ; START (1-based)
    SEC
    SBC #1                 ; convert to 0-based INBUF index
    TAY                    ; Y = source position in INBUF
    LDX #0                 ; X = destination position in LBUFF
EPR_COPY:
    LDA INBUF,Y
    STA LBUFF,X            ; copy digit/sign/decimal chars to LBUFF for AFP to read
    INY
    INX
    DEC EI_SZ
    BNE EPR_COPY
    LDA #' '
    STA LBUFF,X            ; AFP stops reading at any non-numeric char; space works as a terminator
    ; Point AFP at LBUFF by setting INBUFF ($F3/$F4) in the FP ROM ZP.
    ; INBUFF is a 2-byte pointer that AFP dereferences to find its input.
    LDA #<LBUFF
    STA $F3                ; INBUFF lo = lo byte of LBUFF ($0580)
    LDA #>LBUFF
    STA $F4                ; INBUFF hi = hi byte of LBUFF
    LDA #0
    STA CIX                ; CIX ($F2) = index into LBUFF; AFP starts reading at offset 0
    JSR AFP                ; convert ASCII number in LBUFF to Atari BCD float in FR0; C=1 on error
    BCS EPR_DONE           ; overflow or parse error: leave ROWBUF zeroed
    LDX EI_DST             ; destination: column's data offset in ROWBUF
    LDY #0
EPR_FR0:
    LDA FR0,Y              ; FR0 = $D4-$D9: 6-byte Atari BCD float result from AFP
    STA ROWBUF,X
    INX
    INY
    CPY #6
    BNE EPR_FR0
EPR_DONE:
    RTS

; =============================================================================
; EI_MUL10ADD  EI_HI:EI_LO = EI_HI:EI_LO * 10 + A   (A = one decimal digit 0-9)
; Implements the classic multiply-by-10 trick: x*10 = x*8 + x*2.
; Input:  EI_HI:EI_LO = current accumulator; A = new digit 0-9
; Output: EI_HI:EI_LO updated
; Clobbers: A, EI_SRCP_L ($CB), EI_SRCP_H ($CC)
; Used by: EI_PUT_INT (digit-by-digit decimal parse)
; =============================================================================
EI_MUL10ADD:
    PHA                    ; save the incoming digit across the shifts
    ASL EI_LO
    ROL EI_HI              ; EI_HI:EI_LO * 2
    LDA EI_LO
    STA EI_SRCP_L          ; save the *2 result (lo)
    LDA EI_HI
    STA EI_SRCP_H          ; save the *2 result (hi)
    ASL EI_LO
    ROL EI_HI              ; *4
    ASL EI_LO
    ROL EI_HI              ; *8
    ; add *2 and *8 to get *10
    LDA EI_LO
    CLC
    ADC EI_SRCP_L
    STA EI_LO              ; *10 lo
    LDA EI_HI
    ADC EI_SRCP_H          ; ADC propagates carry from lo-byte addition
    STA EI_HI              ; *10 hi
    PLA                    ; restore digit
    CLC
    ADC EI_LO
    STA EI_LO              ; *10 + digit: lo byte
    BCC EI_MA1
    INC EI_HI              ; propagate carry into hi byte
EI_MA1:
    RTS

