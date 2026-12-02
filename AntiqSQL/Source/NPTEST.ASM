; =============================================================================
; NPTEST.ASM - does NOTE / POINT work on this device?  Standalone test program.
;
; Build (from Z:\HostDrive\SQL):  mads NPTEST.ASM -o:..\nptest.xex
; Run from DOS:                   L  then  H1:NPTEST.XEX
;
; 1. create H1:NPTEST.DAT containing "ABCDEFGH"
; 2. reopen it in update mode (12), read 3 bytes, NOTE, read 2 more bytes
; 3. POINT back to the NOTEd spot and write one byte "X"
; 4. reopen for read and print the file
; Pass: every status is 01 and the file reads ABCXEFGH.
; Each line shows the step and the CIO status in hex ($88 = EOF, $92 = function
; not implemented by the device, other values >= $80 = error).
; NOTE also shows the 3 position bytes it returned (sector lo, hi, byte).
; =============================================================================

CIOV   = $E456
ICCOM  = $0342
ICBAL  = $0344
ICBAH  = $0345
ICBLL  = $0348
ICBLH  = $0349
ICAX1  = $034A
ICAX2  = $034B
ICAX3  = $034C          ; NOTE / POINT position byte 0 (sector number lo)
ICAX4  = $034D          ;   byte 1 (sector number hi)
ICAX5  = $034E          ;   byte 2 (byte offset within the sector)
; NOTE (XIO 38): CIOV fills ICAX3-5 with the current file position.
; POINT (XIO 37): CIOV seeks to the position stored in ICAX3-5.
; This allows in-place (mode 12 = update) rewriting of individual bytes.
I1     = $10            ; IOCB #1 offset: LDX #I1 selects channel 1 for CIOV
CH     = $02FC          ; OS keyboard shadow: $FF = no key pressed

PTR    = $80            ; /$81 zero-page string pointer for PSTR

    opt h+
    ORG $3000

; =============================================================================
; START  Test sequence:
;   1. Create H1:NPTEST.DAT containing "ABCDEFGH" (write mode 8).
;   2. Reopen in update mode (12), read 3 bytes (now at "D"), NOTE the position,
;      read 2 more bytes (now at "F"), POINT back, write "X".
;   3. Reopen for read (mode 4), read 8 bytes: should be "ABCXEFGH".
;   4. Wait for a key press so results can be read on screen.
;
; Each step prints its result on a separate line: label + CIO status in hex.
; Pass conditions: all statuses = $01, final read = "ABCXEFGH".
; Fail: status $92 = function not implemented; $88 = EOF; $8x = error.
; =============================================================================
START:
    ; --- 1. create the file ---
    LDA #8              ; CIO access mode 8 = write (create/truncate)
    JSR OPEN1
    LDA #<M_OPW
    LDX #>M_OPW
    JSR REPORT
    LDA #<DATA
    LDY #>DATA
    LDX #8
    JSR SETBUF
    LDA #11             ; PUT CHARS
    JSR CIO1
    LDA #<M_PUT8
    LDX #>M_PUT8
    JSR REPORT
    JSR CLOSE1

    ; --- 2. update mode: read 3, NOTE, read 2 ---
    LDA #12             ; CIO access mode 12 = update (read + write in place)
    JSR OPEN1
    LDA #<M_OPU
    LDX #>M_OPU
    JSR REPORT
    LDA #<BUF
    LDY #>BUF
    LDX #3
    JSR SETBUF
    LDA #7              ; GET CHARS
    JSR CIO1
    LDA #<M_GET3
    LDX #>M_GET3
    JSR REPORT
    LDA #38             ; XIO command 38 = NOTE: fills ICAX3-5 with current position
    JSR CIO1
    STY STAT            ; Y = CIO status on return from CIOV
    LDA ICAX3+I1        ; save the 3-byte file position returned by NOTE
    STA POS
    LDA ICAX4+I1
    STA POS+1
    LDA ICAX5+I1
    STA POS+2
    LDA #<M_NOTE
    LDX #>M_NOTE
    JSR PSTR
    LDA STAT
    JSR PHEX
    LDA #' '
    JSR PCH
    LDA POS
    JSR PHEX
    LDA #' '
    JSR PCH
    LDA POS+1
    JSR PHEX
    LDA #' '
    JSR PCH
    LDA POS+2
    JSR PHEX
    JSR PLINE
    LDA #<BUF
    LDY #>BUF
    LDX #2
    JSR SETBUF
    LDA #7
    JSR CIO1
    LDA #<M_GET2
    LDX #>M_GET2
    JSR REPORT

    ; --- 3. POINT back, write "X" ---
    LDA POS
    STA ICAX3+I1
    LDA POS+1
    STA ICAX4+I1
    LDA POS+2
    STA ICAX5+I1
    LDA #37             ; XIO 37 = POINT
    JSR CIO1
    LDA #<M_POINT
    LDX #>M_POINT
    JSR REPORT
    LDA #<XCH
    LDY #>XCH
    LDX #1
    JSR SETBUF
    LDA #11
    JSR CIO1
    LDA #<M_PUTX
    LDX #>M_PUTX
    JSR REPORT
    JSR CLOSE1

    ; --- 4. read it back ---
    LDA #4
    JSR OPEN1
    LDA #<BUF
    LDY #>BUF
    LDX #8
    JSR SETBUF
    LDA #7
    JSR CIO1
    STY STAT
    LDA #<M_READ
    LDX #>M_READ
    JSR PSTR
    LDA STAT
    JSR PHEX
    LDA #' '
    JSR PCH
    LDX #0
RD1:
    LDA BUF,X
    JSR PCH
    INX
    CPX #8
    BNE RD1
    JSR PLINE
    JSR CLOSE1
    ; wait for a key so the results can be read
    LDA #<M_KEY
    LDX #>M_KEY
    JSR PSTR
    JSR PLINE
    LDA #$FF
    STA CH
WAITK:
    LDA CH
    CMP #$FF
    BEQ WAITK
    LDA #$FF
    STA CH              ; swallow the key
    RTS                 ; back to DOS

; --- CIO helpers (all use IOCB #1); Y = CIO status on return from CIOV ---

; -----------------------------------------------------------------------------
; OPEN1  Open H1:NPTEST.DAT on IOCB #1 with the given access mode.
;   In:  A = ICAX1 access mode  (8 = write, 12 = update, 4 = read)
;   Out: Y = CIO status ($01 = ok; >= $80 = error)
;   Clobbers A, X (via CIO1/CIOV).
;
; Sets ICAX1=mode, ICAX2=0 (no special flags), ICBAL/H -> FN (the filename),
; then falls into CIO1 with command 3 (C_OPEN).
; -----------------------------------------------------------------------------
OPEN1:
    STA ICAX1+I1        ; access mode (8=write-only, 12=update, 4=read-only)
    LDA #0
    STA ICAX2+I1        ; ICAX2 = 0: no special options
    LDA #<FN
    STA ICBAL+I1        ; ICBAL/H -> filename string "H1:NPTEST.DAT"
    LDA #>FN
    STA ICBAH+I1
    LDA #3              ; command 3 = C_OPEN; fall through to CIO1

; -----------------------------------------------------------------------------
; CIO1  Issue a CIO command on IOCB #1.
;   In:  A = CIO command byte (C_OPEN=3, GET=7, PUT=11, C_CLOSE=12, XIO 37/38)
;   Out: Y = CIO status ($01 ok; $88 EOF; $92 not implemented; >= $80 error)
;   Clobbers X (channel offset), preserves nothing else after CIOV.
;
; LDX #I1 selects IOCB #1 (offset $10 from IOCB base $340).
; JMP CIOV is a tail call: CIOV returns to CIO1's caller.
; -----------------------------------------------------------------------------
CIO1:
    LDX #I1             ; IOCB #1 offset: all IOCB fields are addressed as BASE,X
    STA ICCOM,X         ; store command in ICCOM ($0342 + $10 = $0352)
    JMP CIOV            ; tail-call CIO; Y = status on return

; -----------------------------------------------------------------------------
; CLOSE1  Close IOCB #1.
;   Out: Y = CIO status.
;
; Note: LDA #12 is the C_CLOSE command code, NOT the update-mode 12 (ICAX1).
; The two values happen to be the same number but mean entirely different things.
; -----------------------------------------------------------------------------
CLOSE1:
    LDA #12             ; C_CLOSE command (not the update access mode)
    JMP CIO1            ; tail-call: CIO1 sets ICCOM and jumps to CIOV

; -----------------------------------------------------------------------------
; SETBUF  Point IOCB #1 at a buffer and set the transfer length.
;   In:  A = buffer address lo, Y = buffer address hi, X = length (0-255)
;   Out: ICBAL/H and ICBLL/H set; ICBLH always cleared (lengths <= 255).
; -----------------------------------------------------------------------------
SETBUF:                 ; A/Y = buffer address lo/hi, X = byte count
    STA ICBAL+I1
    STY ICBAH+I1
    STX ICBLL+I1
    LDA #0
    STA ICBLH+I1
    RTS

; -----------------------------------------------------------------------------
; REPORT  Print a label string and a one-byte hex status, then end the line.
;   In:  A = string address lo, X = string address hi (zero-terminated)
;        Y = CIO status byte to display
;   Out: line flushed to E: via PLINE; STAT = Y on entry.
;   Clobbers A, X, Y, LNP, LN.
; -----------------------------------------------------------------------------
REPORT:
    STY STAT            ; save Y (CIO status) before JSR clobbers it
    JSR PSTR            ; print the label
    LDA STAT
    JSR PHEX            ; print the status byte as two hex digits
    JMP PLINE           ; tail-call: flush the line to E: and return

; --- output helpers: accumulate chars into LN[], flush with PLINE ---

; -----------------------------------------------------------------------------
; PSTR  Append a zero-terminated string to the line buffer.
;   In:  A = string address lo, X = string address hi
;   Out: chars appended to LN via PCH; PTR set to the string address.
;   Clobbers A, Y; preserves X (via PCH->SVX).
;   Terminates at the first byte that is 0.
; -----------------------------------------------------------------------------
PSTR:
    STA PTR             ; PTR = address of the string to print
    STX PTR+1
    LDY #0
PS1:
    LDA (PTR),Y         ; (PTR),Y: indirect-indexed load from the string
    BEQ PS2             ; 0 = end of string
    JSR PCH
    INY
    BNE PS1             ; always taken for strings up to 255 chars
PS2:
    RTS

; -----------------------------------------------------------------------------
; PCH  Append one character to the line buffer LN.
;   In:  A = character to append
;   Out: LN[LNP] = A; LNP incremented.
;   Preserves X and Y (saves X to SVX, restores it; Y is not touched).
; -----------------------------------------------------------------------------
PCH:
    STX SVX             ; save X (caller may have it in use)
    LDX LNP             ; LNP = next write index in LN
    STA LN,X            ; append the char
    INC LNP
    LDX SVX             ; restore X
    RTS

; -----------------------------------------------------------------------------
; PHEX  Append a byte as two uppercase hex digits to the line buffer.
;   In:  A = byte to print
;   Out: two chars appended to LN (high nibble first, then low nibble).
;   Clobbers A; preserves X and Y (via PCH).
;
; Method: PHA saves the byte; 4× LSR shifts the high nibble to bits 3-0 for
; the first PNIB call; PLA+AND #$0F isolates the low nibble for the second.
; -----------------------------------------------------------------------------
PHEX:
    PHA                 ; save the full byte
    LSR
    LSR
    LSR
    LSR                 ; shift high nibble (bits 7-4) down to bits 3-0
    JSR PNIB            ; print high nibble as one hex char
    PLA
    AND #$0F            ; isolate low nibble (bits 3-0); fall into PNIB

; PNIB  Print the low nibble of A (0-15) as a single hex digit.
;   In:  A = nibble value 0-15 (high bits ignored if entry is PNIB directly;
;        for PHEX the AND #$0F above already zeroed them)
;   Out: one char ('0'-'9' or 'A'-'F') appended via PCH.
;   Clobbers A; preserves X, Y.
;
; CMP #10 / BCC: if A < 10, C=0 -> fall to ADC #'0' (C=0: adds 0+'0').
; If A >= 10 (A=10..15), C=1; ADC #6 with C=1 adds 7, so 10+'0'+7=$41='A',
; ..., 15+'0'+7=$46='F'.
PNIB:
    CMP #10
    BCC PN1             ; 0-9: just add '0'
    ADC #6              ; 10-15: C=1 from CMP, so ADC adds 6+1=7 ('A'-'0'-10=7)
PN1:
    ADC #'0'            ; convert to ASCII digit or letter
    JMP PCH             ; tail-call: append and return

; -----------------------------------------------------------------------------
; PLINE  Terminate the current line and flush it to the E: (screen) device.
;   In:  LN[0..LNP-1] = chars accumulated so far.
;   Out: appends $9B (ATASCII end-of-line), issues CIO PUT RECORD on IOCB #0.
;        LNP reset to 0 for the next line.
;   Clobbers A, X (X=0 on entry for ICBLH=0).
;
; Uses IOCB #0 (the screen editor E:, always open): ICCOM at $0342, ICBAL/H at
; $0344/$0345, ICBLL/H at $0348/$0349.  No ,X offset needed: IOCB #0 is at
; the base addresses.
; -----------------------------------------------------------------------------
PLINE:
    LDA #$9B
    JSR PCH             ; append ATASCII EOL to terminate the record
    LDX #0
    LDA #9              ; CIO command 9 = C_PUTREC (PUT RECORD) on IOCB #0 (E:)
    STA ICCOM           ; IOCB #0 base: no ,X offset needed
    LDA #<LN
    STA ICBAL
    LDA #>LN
    STA ICBAH
    LDA LNP             ; length = number of chars including the $9B just added
    STA ICBLL
    STX ICBLH           ; ICBLH = 0 (length fits in one byte)
    JSR CIOV
    LDA #0
    STA LNP             ; reset the line buffer for the next line
    RTS

; --- data ---

FN:      dta c'H1:NPTEST.DAT',$9B  ; CIO filename; $9B = ATASCII EOL terminator
DATA:    dta c'ABCDEFGH'            ; 8 bytes written to the file in step 1
XCH:     dta c'X'                  ; the one byte written back via POINT in step 3

; Step-label strings for REPORT/PSTR.  Fixed 8-char width + NUL keeps output aligned.
M_OPW:   dta c'OPEN W  ',0         ; step 1: open for write
M_PUT8:  dta c'PUT 8   ',0         ; step 1: put 8 bytes
M_OPU:   dta c'OPEN 12 ',0         ; step 2: open in update mode
M_GET3:  dta c'GET 3   ',0         ; step 2: get first 3 bytes
M_NOTE:  dta c'NOTE    ',0         ; step 2: NOTE command (3 position bytes follow)
M_GET2:  dta c'GET 2   ',0         ; step 2: get 2 more bytes after NOTE
M_POINT: dta c'POINT   ',0         ; step 3: POINT command (seek back)
M_PUTX:  dta c'PUT X   ',0         ; step 3: put 'X' over byte at NOTEd position
M_READ:  dta c'READ    ',0         ; step 4: read 8 bytes back (should be "ABCXEFGH")
M_KEY:   dta c'PRESS A KEY',0      ; wait prompt at end of test

; --- variables ---
STAT:    dta 0           ; saved CIO status (Y on return from CIOV)
SVX:     dta 0           ; PCH's X save/restore cell
POS:     dta 0,0,0       ; NOTE position: 3 bytes (sector lo, sector hi, byte offset)
LNP:     dta 0           ; next write index into LN (0-based)
BUF:     dta 0,0,0,0,0,0,0,0  ; 8-byte scratch read buffer (GET target)
LN:      .ds 64          ; line build buffer; flushed to E: by PLINE

    run START
