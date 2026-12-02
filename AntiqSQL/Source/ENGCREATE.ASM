
; =============================================================================
; ECREATE  CREATE TABLE name (coldef {, coldef})
;          Writes NAME.SCH (12-byte header + 16-byte records) and NAME.DAT
;          (empty, opened and immediately closed so the file exists).
; Input:  PL_TABLE = name token offset; PL_NCOL = column count;
;         PL_COLS = column array (KIND/NAME/EXTRA per entry); DR_IFF = IF NOT EXISTS
; Output: carry clear on success; JMP EERR on any error (never returns to caller)
; IOCB #1 used for all file operations.
; ZP used: ECIDX ($EB), EROW ($E8) stride, ENULL ($E9) null-bitmap byte count,
;          ECOFF ($EA) current column data offset.
; Schema format: see fileformat.txt.  Row stride = 1 (status) + ENULL + col sizes.
; =============================================================================
ECREATE:
    ; --- at least one column is required ---
    LDA PL_NCOL
    BNE CR0
    LDA #EM_NOCOL
    JMP EERR

CR0:
    ; --- check that the table does not already exist ---
    ; Overwriting an existing .SCH would leave the old .DAT rows with the wrong
    ; layout; so we probe for the .SCH first.
    LDA PL_TABLE
    LDY #<SCHEXT
    LDX #>SCHEXT
    JSR EFNAME             ; build "Hd:NAME.SCH\9B" in FNAME
    LDA #4                 ; CIO mode 4 = read
    JSR EF_OPEN
    PHP                    ; save N flag (open result) across the close call
    JSR EF_CLOS            ; close immediately (we only wanted to know if it exists)
    PLP                    ; restore N flag: N set means open failed -> file absent
    BMI CR_NEW             ; open failed: no such table -> proceed
    LDA DR_IFF
    BEQ CR_EXISTS          ; DR_IFF = 0: IF NOT EXISTS was not given -> error
    RTS                    ; DR_IFF = 1: IF NOT EXISTS given -> silently succeed
CR_EXISTS:
    LDA #EM_TBLX
    JMP EERR
CR_NEW:
    ; --- compute null-bitmap size: ceil(NCOL / 8) ---
    ; Each column needs one null bit; bytes are rounded up.
    ; (NCOL + 7) / 8 = three right-shifts after adding 7.
    LDA PL_NCOL
    CLC
    ADC #7
    LSR
    LSR
    LSR                    ; A = ceil(NCOL/8) = null-bitmap bytes per row
    STA ENULL

    ; --- compute row stride = 1 (status byte) + ENULL + sum of column sizes ---
    ; ECOFF starts equal to EROW (the first column's data offset within the row).
    LDA ENULL
    CLC
    ADC #1                 ; +1 for the status byte at row offset 0
    STA EROW               ; EROW = running stride (also = offset of col 0 at start)
    STA ECOFF              ; ECOFF = offset of the next column to place

    LDA #0
    STA ECIDX              ; loop over columns 0..NCOL-1
CR_SZ:
    LDA ECIDX
    CMP PL_NCOL
    BCS CR_SZ_OK           ; all columns measured
    ; Save EROW and ENULL: THISCOLSIZ calls TOKNUM which clobbers both.
    LDA EROW
    PHA                    ; save stride accumulator
    LDA ENULL
    PHA                    ; save null-byte count
    JSR THISCOLSIZ         ; A = stored byte size for column ECIDX
    TAX                    ; stash size in X before PLA overwrites A
    PLA
    STA ENULL              ; restore ENULL
    PLA
    STA EROW               ; restore stride accumulator
    TXA                    ; A = column size again
    CLC
    ADC EROW
    BCS CR_OVF             ; ADC carry set = wrapped past 255: stride > 255
    STA EROW               ; accumulate new stride
    INC ECIDX
    JMP CR_SZ
CR_OVF:
    LDA #EM_STRIDE
    JMP EERR

CR_SZ_OK:
    ; --- write NAME.SCH ---
    LDA PL_TABLE
    LDY #<SCHEXT
    LDX #>SCHEXT
    JSR EFNAME
    LDA #8                 ; CIO mode 8 = write, creates or truncates
    JSR EF_OPEN
    BPL CR_HDR             ; N clear (status >= 0) = opened OK
    JMP CR_CIO
CR_HDR:

    ; --- assemble and write the 12-byte schema header into SCHBUF ---
    ; Format: 'S','Q',version,ncol,null_bytes,stride,rowcount(2),next_id(2),reserved(2)
    LDA #'S'
    STA SCHBUF+0           ; magic byte 0
    LDA #'Q'
    STA SCHBUF+1           ; magic byte 1
    LDA #1
    STA SCHBUF+2           ; schema version = 1
    LDA PL_NCOL
    STA SCHBUF+3           ; column count
    LDA ENULL
    STA SCHBUF+4           ; null-bitmap bytes per row
    LDA EROW
    STA SCHBUF+5           ; row stride (bytes)
    LDA #0
    STA SCHBUF+6           ; row count lo = 0 (empty table)
    STA SCHBUF+7           ; row count hi = 0
    STA SCHBUF+8           ; NEXT_ID lo = 0
    STA SCHBUF+9           ; NEXT_ID hi = 0
    STA SCHBUF+10          ; reserved
    STA SCHBUF+11          ; reserved
    LDA #<SCHBUF
    LDY #>SCHBUF
    LDX #12                ; write exactly 12 bytes
    JSR EF_PUTN
    BPL CR_COLS            ; OK: proceed to column records
    JMP CR_CIO
CR_COLS:

    ; --- write one 16-byte column record per column ---
    ; Format per record: [0-9] name (space-padded), [10] type, [11] size,
    ; [12] row offset, [13] flags (bit0=IDENTITY), [14-15] reserved.
    LDA #0
    STA ECIDX
CR_COL:
    LDA ECIDX
    CMP PL_NCOL
    BCS CR_COLS_DONE       ; all column records written

    ; zero COLBUF (MADS assembles to safe zero bytes for unused fields)
    LDX #15
    LDA #0
CR_CLR:
    STA COLBUF,X
    DEX
    BPL CR_CLR             ; BPL: DEX sets N when X wraps to $FF, so this fills 0..15

    ; space-pad name field (bytes 0-9) before copying the actual name
    LDX #9
    LDA #' '
CR_SP:
    STA COLBUF,X
    DEX
    BPL CR_SP              ; same DEX-then-BPL idiom: fills bytes 9..0

    ; copy column name (uppercased) into COLBUF bytes 0-9
    JSR COLIDX             ; X = ECIDX*3 (PL_COLS index)
    LDA PL_COLS+1,X        ; NAME field: token offset for the column name
    JSR CR_CPNAME          ; uppercased name -> COLBUF[0..9]

    ; type byte [10]: KIND keyword -> SCH type (1=INT, 2=REAL, 3=CHAR)
    JSR COLIDX
    LDA PL_COLS,X          ; KIND: K_INT / K_REAL / K_CHAR
    JSR COLTYP             ; convert keyword to 1/2/3
    STA COLBUF+10

    ; size byte [11]: THISCOLSIZ is safe here because EROW/ENULL are already
    ; written to SCHBUF and no longer need to be preserved.
    JSR THISCOLSIZ         ; A = stored byte size for this column
    STA COLBUF+11

    ; offset byte [12]: current ECOFF is this column's data offset within the row
    LDA ECOFF
    STA COLBUF+12
    CLC
    ADC COLBUF+11          ; advance ECOFF by this column's size
    STA ECOFF

    ; identity flag [13]: 1 if this is an INT IDENTITY (AUTO) column
    JSR COLIDX
    LDA PL_COLS,X          ; KIND
    CMP #K_INT
    BNE CR_NOID            ; only INT can be IDENTITY
    JSR COLIDX
    LDA PL_COLS+2,X        ; EXTRA: K_IDENTITY token or $FF
    CMP #K_IDENTITY
    BNE CR_NOID
    LDA #1
    STA COLBUF+13          ; flag bit 0 = AUTO
CR_NOID:

    ; write the 16-byte column record
    LDA #<COLBUF
    LDY #>COLBUF
    LDX #16
    JSR EF_PUTN
    BPL CR_COL_OK
    JMP CR_CIO
CR_COL_OK:
    INC ECIDX
    JMP CR_COL

CR_COLS_DONE:
    JSR EF_CLOS            ; close NAME.SCH

    ; --- create an empty NAME.DAT so the table exists on disk ---
    ; Open with mode 8 (write/create) and close immediately.
    LDA PL_TABLE
    LDY #<DATEXT
    LDX #>DATEXT
    JSR EFNAME
    LDA #8
    JSR EF_OPEN
    BPL CR_DAT_OK
    JMP CR_CIO
CR_DAT_OK:
    JMP EF_CLOS            ; tail call: EF_CLOS RTS -> ENGINE's CLC RTS -> caller

CR_CIO:
    LDA #0                 ; EM_CIO: a CIO call failed; ENG_EMSG will show which
    JMP EERR

; =============================================================================
; EDROP  DROP TABLE [IF EXISTS] name
;        Deletes NAME.SCH then NAME.DAT via CIO XIO delete.
; Input:  PL_TABLE = name token offset; DR_IFF = 1 if IF EXISTS was given
; Output: carry clear (success or IF EXISTS suppressed missing-table error);
;         JMP EERR(EM_NOTBL) if the table does not exist and IF EXISTS was not given.
; Note: .DAT delete errors are ignored -- if .SCH existed, the table existed;
;       the .DAT might be absent if the table was empty.
; =============================================================================
EDROP:
    ; delete NAME.SCH -- if this fails, assume the table does not exist
    LDA PL_TABLE
    LDY #<SCHEXT
    LDX #>SCHEXT
    JSR EFNAME             ; build "Hd:NAME.SCH\9B" in FNAME
    JSR EF_DEL             ; EF_DEL: carry set on error, carry clear on success
    BCC EDROP_DAT          ; deleted: now remove the data file
    ; .SCH delete failed: table not found
    LDA DR_IFF             ; was IF EXISTS given?
    BEQ EDROP_ERR          ; no: report error
    RTS                    ; yes: silently succeed (the table was already gone)
EDROP_ERR:
    LDA #EM_NOTBL
    JMP EERR

EDROP_DAT:
    ; delete NAME.DAT -- ignore the result (empty table has no .DAT)
    LDA PL_TABLE
    LDY #<DATEXT
    LDX #>DATEXT
    JSR EFNAME
    JSR EF_DEL             ; carry result ignored; fall through to RTS
    RTS

