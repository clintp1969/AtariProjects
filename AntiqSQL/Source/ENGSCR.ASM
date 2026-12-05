; =============================================================================
; ENGSCR.ASM - meta-commands (.PRINT, .PAUSE, .QUIT, .DRIVE, .TEMP, .IMPORT,
; .LOAD, .VACUUM, plus the .SCHEMA/.TOKENS dispatch trick), device helpers, and
; CIO error reporting.  $6100 segment.
;
; In a .LOAD file a line whose first character is '.' is a meta-command; it
; ends at the end of the line (no ';').  A ';' in such a line is plain text
; (DOLOAD only ends SQL statements at ';').  '--' still starts a comment.
;   .PRINT text   print text as written (also works at the prompt)
;   .PAUSE        print "Press <return> to continue", wait for RETURN (prompt too)
;   .QUIT         stop the script, return to the SQL> prompt
;   .DRIVE [dev]  device for tables, .LOAD scripts, .SCHEMA and INTO OUTFILE
;   .TEMP [dev]   device for the temp files (e.g. a RAMdisk); default H1:
;   .IMPORT f t   append CSV file f to table t (ENGIMP.ASM)
;   .LOAD file    refused inside a script (NO NESTED .LOAD, then stops the script)
;   .VACUUM t     compact a table (ENGVAC.ASM)
;   .SCHEMA [t], .TOKENS, and anything else: tokenize the line and run via DOMETA,
;                 then continue the script (the DLM_CALLMETA / DLM_BACK trick)
;
; The DLM_CALLMETA / DLM_BACK trick:
;   DOMETA normally ends with JMP PROMPT.  When called from a script, we want it
;   to return to the script's next statement instead.  DLM_CALLMETA saves the
;   CPU stack pointer in DL_MSP and sets DL_INMETA=1 before jumping to DOMETA.
;   PROMPT checks DL_INMETA; if set, it calls DLM_BACK which restores SP from
;   DL_MSP (restoring our caller's return address to the stack), clears DL_INMETA,
;   and returns.  The script then calls JMP DL_NEXT to get the next statement.
;
; Entry points:
;   DLM_RUN     - from DL_PROCESS when INBUF[0]='.' inside a script
;   DLM_PRECHK  - from the main loop BEFORE tokenization (handles raw '.' lines)
;   DLM_IACT    - from DOMETA's unknown-command path (interactive .PRINT/.PAUSE)
;   DLM_BACK    - from PROMPT when DL_INMETA=1 (restore after DOMETA in script)
;   DEV_DRV     - fill FNAME[0..2] with the .DRIVE device string
;   DEV_TMP     - fill FNAME[0..2] with the .TEMP device string
;   CIO_SCAN    - scan IOCB #1-#6 for the first real error status
;   CIO_SHOW    - print " nnn" if CIO_ST is set
;   CIO_NF      - print FILE NOT FOUND or CIO ERROR nnn
;   ENG_EMSG    - print an engine error (EM_ code) with optional CIO number
;
; ZP used: MSGP ($83/$84) for DLM_IS message pointer; DLM_WE/DLM_WL/DL_MSP/
;          DL_INMETA as file-level variables.
; IOCBs: IOCB #0 (E:) used by DLM_PAUSE to read a line.
; Calls: TOUPPER (ENGUTIL), OUTS/OUTC/FLUSH/OUTDEC16 (AntiqSQL), LF_CLOS/DL_NEXT
;        (META), DOMETA (ENGINE), VACUUM (ENGVAC), IMPORT (ENGIMP),
;        DM_MCMD (META), TOKRUN (TOKCORE).
; =============================================================================

; DLM_RUN  Called from DL_PROCESS when INBUF[0]='.' and we are inside a script.
;   Sets DLM_SCR=1 (script context) then falls into DLM_GO.
;   DLM_GO is the shared dispatcher used both from DLM_RUN (script) and from
;   DLM_PRECHK (prompt) with DLM_SCR=0.
DLM_RUN:
    LDA #1
    STA DLM_SCR         ; DLM_SCR=1: running from a .LOAD script
DLM_GO:
    JSR DLM_WORD        ; parse the command word from INBUF[1..]; sets DLM_WE/WL
    ; --- check for .PRINT ---
    LDA #<DLM_WPRINT
    LDY #>DLM_WPRINT
    JSR DLM_IS          ; Z=1 if word matches
    BNE DLMB1
    JMP DLM_PRINT
DLMB1:
    ; --- check for .PAUSE ---
    LDA #<DLM_WPAUSE
    LDY #>DLM_WPAUSE
    JSR DLM_IS
    BNE DLMB2
    JMP DLM_PAUSE
DLMB2:
    ; --- check for .VACUUM ---
    LDA #<VACCMD
    LDY #>VACCMD
    JSR DLM_IS
    BNE DLM_NVAC
    JMP VACUUM          ; dispatch to ENGVAC.ASM
DLM_NVAC:
    JSR DLM_ISDEV       ; check for .DRIVE, .TEMP, .IMPORT (no return if matched)
    LDA DLM_SCR
    BNE DLM_GO2
    JMP DLM_UNK         ; at the prompt: only PRINT/PAUSE/VACUUM/DRIVE/TEMP/IMPORT handled
DLM_GO2:
    ; --- script-only commands ---
    LDA #<QUITCMD
    LDY #>QUITCMD
    JSR DLM_IS
    BNE DLMB3
    JMP DLM_QUIT
DLMB3:
    LDA #<LOADCMD
    LDY #>LOADCMD
    JSR DLM_IS
    BNE DLMB4
    JMP DLM_NEST        ; nested .LOAD: refuse with error message, stop script
DLMB4:
    ; --- .SCHEMA, .TOKENS, or anything else: tokenize and run via DOMETA ---
    ; DLM_CALLMETA arranges for DOMETA's final JMP PROMPT to return here instead.
    JSR DLM_TOK         ; tokenize the script line into TOKBUF
    JSR DLM_CALLMETA    ; save SP; JMP DOMETA; returns when DLM_BACK is called
    JMP DL_NEXT         ; continue with the next script statement

; DLM_PRECHK  Called from the main loop immediately after reading a line, BEFORE
;   tokenization.  Some meta-commands must be intercepted here because the
;   tokenizer would reject characters in them (e.g. ':' in a .DRIVE argument,
;   arbitrary text in a .PRINT argument, or OS filenames in a .VACUUM argument).
;   If INBUF[0] != '.', returns immediately (not a meta-command line).
;   If the command is one of the pre-tokenize list, pops the JSR return address
;   (two PLA's) so we do not return to the main loop, and jumps directly to the
;   handler.  Anything not in the list falls through to normal tokenization.
;
;   Commands handled here (before tokenization):
;     .PRINT, .PAUSE, .VACUUM, .DRIVE, .TEMP, .IMPORT
;   Commands NOT listed here are still handled by DLM_RUN (after tokenization)
;   when they occur inside a script, or by DOMETA (at the prompt).
DLM_PRECHK:
    LDA INBUF           ; first byte of the input line
    CMP #'.'
    BNE DLPC_RTS        ; not a meta-command line: return to main loop
    LDA SLEN
    STA DL_LEN          ; save line length for DLM_WORD (SLEN may be overwritten)
    LDA #0
    STA DLM_SCR         ; DLM_SCR=0: interactive (DLM_CONT will JMP PROMPT)
    JSR DLM_WORD        ; parse the command word
    LDA #<DLM_WPRINT
    LDY #>DLM_WPRINT
    JSR DLM_IS
    BEQ DLPC_PRT
    LDA #<DLM_WPAUSE
    LDY #>DLM_WPAUSE
    JSR DLM_IS
    BEQ DLPC_PAU
    LDA #<VACCMD
    LDY #>VACCMD
    JSR DLM_IS
    BEQ DLPC_VAC
    LDA #<DLM_WDRIVE
    LDY #>DLM_WDRIVE
    JSR DLM_IS
    BEQ DLPC_DRV
    LDA #<DLM_WTEMP
    LDY #>DLM_WTEMP
    JSR DLM_IS
    BEQ DLPC_TMP
    LDA #<IMPCMD
    LDY #>IMPCMD
    JSR DLM_IS
    BEQ DLPC_IMP
DLPC_RTS:
    RTS                 ; not a pre-tokenize command: return to main loop
; For each recognized command: discard the JSR DLM_PRECHK return address so
; we do not go back to the main loop, then jump to the handler.
DLPC_IMP:
    PLA                 ; discard JSR return address lo
    PLA                 ; discard JSR return address hi
    JMP IMPORT
DLPC_DRV:
    PLA
    PLA
    JMP DLM_DRIVE
DLPC_TMP:
    PLA
    PLA
    JMP DLM_TEMP
DLPC_PRT:
    PLA                 ; not returning to the main loop: drop the JSR
    PLA
    JMP DLM_PRINT
DLPC_PAU:
    PLA
    PLA
    JMP DLM_PAUSE
DLPC_VAC:
    PLA
    PLA
    JMP VACUUM

; DLM_IACT  Entry from DOMETA's unknown-command path at the interactive prompt.
;   DOMETA has already tokenized the line; here we just want to try .PRINT and
;   .PAUSE on the raw text.  Sets up DL_LEN / DLM_SCR=0 and joins DLM_GO.
DLM_IACT:
    LDA SLEN
    STA DL_LEN          ; line length for DLM_WORD / DLM_PRINT
    LDA #0
    STA DLM_SCR         ; interactive context (DLM_CONT -> PROMPT)
    JMP DLM_GO

; DLM_PRINT  Print everything after ".PRINT" (leading spaces stripped) as-is.
;   Reads directly from INBUF rather than from TOKBUF so the text is printed
;   verbatim (no token processing, quotes, casing, etc.).
DLM_PRINT:
    LDX DLM_WE          ; DLM_WE = index of first byte AFTER the command word
DLMP_SK:
    CPX DL_LEN
    BCS DLMP_OUT        ; nothing left: print an empty line
    LDA INBUF,X
    CMP #' '
    BNE DLMP_LP         ; non-space: start printing here
    INX                 ; skip leading space
    BNE DLMP_SK         ; (always branches -- X can't wrap to 0 in a 256-byte buf)
DLMP_LP:
    CPX DL_LEN
    BCS DLMP_OUT        ; past end of line: done
    LDA INBUF,X
    JSR OUTC            ; OUTC preserves X (saves to OUTY)
    INX
    BNE DLMP_LP
DLMP_OUT:
    JSR FLUSH           ; emit the line with a newline
    JMP DLM_CONT        ; return to prompt or script

; DLM_PAUSE  Print "Press <return> to continue" and wait for a line from E:.
;   Uses LBUFF ($0580) as the read buffer (safe; FP state irrelevant here).
;   After the GET RECORD returns (user pressed RETURN), falls into DLM_CONT.
DLM_PAUSE:
    LDA #<DLM_MPAUSE
    LDY #>DLM_MPAUSE
    JSR OUTS
    JSR FLUSH
    LDX #0              ; IOCB channel 0 (E: screen editor)
    LDA #C_GETREC       ; CIO command: GET RECORD (read until RETURN)
    STA ICCOM
    LDA #<LBUFF
    STA ICBAL           ; buffer lo
    LDA #>LBUFF
    STA ICBAH           ; buffer hi
    LDA #120            ; max characters to read
    STA ICBLL
    STX ICBLH           ; hi byte = 0 (X still 0 from above)
    JSR CIOV            ; blocks until user presses RETURN
    LDA #0
    STA PG_CNT          ; the user has seen the screen: .PAGE counts from here
; DLM_CONT  Common tail for .PRINT and .PAUSE: if in a script, go to the next
;   statement; if at the interactive prompt, return to the SQL> prompt.
DLM_CONT:
    LDA DLM_SCR
    BEQ DLMC_PR
    JMP DL_NEXT         ; script: advance to the next statement
DLMC_PR:
    JMP PROMPT          ; interactive: redisplay the prompt

; DLM_QUIT  Stop the current script and return to the interactive prompt.
;   LF_CLOS closes IOCB #2 and clears the script state.
DLM_QUIT:
    JSR LF_CLOS         ; close the .LOAD script file (IOCB #2)
    JMP PROMPT

; DLM_NEST  Nested .LOAD is not allowed.  Print the error, close the script,
;   and return to the prompt.
DLM_NEST:
    LDA #<DLM_MNEST
    LDY #>DLM_MNEST
    JSR OUTS
    JSR FLUSH
    JSR LF_CLOS         ; abort the script
    JMP PROMPT

; DLM_UNK  Unrecognized '.' command at the interactive prompt.
;   At the prompt only .PRINT, .PAUSE, .VACUUM, .DRIVE, .TEMP, .IMPORT are
;   handled; anything else (including .SCHEMA, .TOKENS) goes through DOMETA
;   instead.  This path should rarely be reached at the prompt.
DLM_UNK:
    LDA #<METAUNK_MSG
    LDY #>METAUNK_MSG
    JSR OUTS
    JSR FLUSH
    JMP PROMPT

; DLM_WORD  Parse the command word from INBUF[1..].
;   Scans forward from byte 1 until a space or the end of the line.
;   On return: DLM_WE = index of first byte after the word (space or EOL),
;              DLM_WL = length of the word (DLM_WE - 1).
;   Both are used by DLM_IS for the comparison and by DLM_PRINT to find the
;   start of the argument text.
DLM_WORD:
    LDX #1              ; start at INBUF[1], skipping the leading '.'
DLMW_LP:
    CPX DL_LEN
    BCS DLMW_D          ; reached EOL: word ends here
    LDA INBUF,X
    CMP #' '
    BEQ DLMW_D          ; space: word ends here
    INX
    BNE DLMW_LP         ; (always -- X wrapping is impossible in practice)
DLMW_D:
    STX DLM_WE          ; index of first byte after the word
    DEX
    STX DLM_WL          ; length = DLM_WE - 1
    RTS

; DLM_IS  Compare the command word (INBUF[1..DLM_WL]) to the ASCIZ string at
;   A(lo)/Y(hi).  Returns Z=1 if they match (via DM_MCMD in ENGINE.ASM).
;   RST=2 (1-based, after the '.'), RLN=DLM_WL, MSGP = reference string.
DLM_IS:
    STA MSGP
    STY MSGP+1
    LDA #2              ; 1-based index: INBUF[1] = offset 2 from INBUF[0]
    STA RST
    LDA DLM_WL
    STA RLN             ; number of characters to compare
    JMP DM_MCMD         ; tail-call: sets Z flag; returns to DLM_IS's caller

; DLM_TOK  Tokenize the current INBUF line so DOMETA can process it.
;   Sets up the TOKRUN ZP pointers (SRC, OUT, KWBASE, SLEN) and calls TOKRUN.
;   TOKRUN is a tail-call (JMP); DLM_TOK's caller returns after tokenization.
DLM_TOK:
    LDA DL_LEN
    STA SLEN            ; source length
    LDA #<INBUF
    STA SRC             ; source pointer lo
    LDA #>INBUF
    STA SRC+1           ; source pointer hi
    LDA #<TOKBUF
    STA OUT             ; token output pointer lo
    LDA #>TOKBUF
    STA OUT+1           ; token output pointer hi
    LDA #<KWTAB
    STA KWBASE          ; keyword table lo
    LDA #>KWTAB
    STA KWBASE+1        ; keyword table hi
    JMP TOKRUN          ; tail-call; fills TOKBUF; returns to DLM_TOK's caller

; DLM_CALLMETA  Run DOMETA in a way that lets it "return" to a script.
;   Normally DOMETA ends with JMP PROMPT, which never returns.  Here we save
;   the CPU stack pointer in DL_MSP and set DL_INMETA=1 before jumping to
;   DOMETA.  When DOMETA reaches "JMP PROMPT", PROMPT checks DL_INMETA; if set
;   it calls DLM_BACK, which restores SP from DL_MSP (re-exposing our return
;   address on the stack) and returns.  The script then calls JMP DL_NEXT.
DLM_CALLMETA:
    TSX
    STX DL_MSP          ; save SP (our caller's return address is on top)
    LDA #1
    STA DL_INMETA       ; tell PROMPT to call DLM_BACK instead of looping
    JMP DOMETA          ; run .SCHEMA / .TOKENS / unknown meta-command

; DLM_BACK  Called by PROMPT when DL_INMETA is set, restoring the script's
;   stack frame so DLM_CALLMETA appears to return normally.
;   Restores SP from DL_MSP, clears DL_INMETA, and RTS back to DLM_GO's
;   "JMP DL_NEXT" caller.
DLM_BACK:
    LDX DL_MSP
    TXS                 ; restore stack pointer; now DLM_CALLMETA's return addr is on top
    LDA #0
    STA DL_INMETA       ; clear the flag so PROMPT does not call us again
    RTS                 ; returns to DLM_GO -> "JSR DLM_CALLMETA" return site

; -----------------------------------------------------------------------------
; .DRIVE [dev]  device for tables, .LOAD scripts, .SCHEMA and INTO OUTFILE
; .TEMP [dev]   device for the temp files (SQLTEMP / SQLTMP2-4), e.g. a RAMdisk
; dev = "X:" (= X1:) or "Xn:" with X = A-Z, n = 1-9.  Both default to H1:.
; Without an argument the current setting is shown.
; -----------------------------------------------------------------------------

; DLM_ISDEV  From DLM_GO: check if the command word is DRIVE, TEMP, or IMPORT.
;   If matched, discards DLM_GO's JSR return address (two PLA's) so we do not
;   go back to DLM_GO, and jumps to the handler.
;   If nothing matches, returns normally so DLM_GO can try other commands.
DLM_ISDEV:
    LDA #<DLM_WDRIVE
    LDY #>DLM_WDRIVE
    JSR DLM_IS
    BEQ DLID_D
    LDA #<DLM_WTEMP
    LDY #>DLM_WTEMP
    JSR DLM_IS
    BEQ DLID_T
    LDA #<IMPCMD
    LDY #>IMPCMD
    JSR DLM_IS
    BEQ DLID_I
    LDA #<DLM_WPAGE
    LDY #>DLM_WPAGE
    JSR DLM_IS
    BEQ DLID_P
    RTS                 ; not DRIVE/TEMP/IMPORT/PAGE: return to DLM_GO
DLID_P:
    PLA                 ; discard DLM_GO's JSR DLM_ISDEV return address
    PLA
    JMP DLM_PAGE        ; toggle pagination; DLM_CONT returns control
DLID_I:
    PLA                 ; discard DLM_GO's JSR return address lo
    PLA                 ; discard DLM_GO's JSR return address hi
    JMP IMPORT          ; .IMPORT file table (ENGIMP.ASM)
DLID_D:
    PLA
    PLA
    JMP DLM_DRIVE
DLID_T:
    PLA
    PLA
    JMP DLM_TEMP

; DLM_DRIVE  Handle ".DRIVE [dev]" -- set or display the table/script device.
; DLM_TEMP   Handle ".TEMP [dev]"  -- set or display the temp-file device.
;   DEVS[0..2] = .DRIVE letter, digit, ':' (default "H1")
;   DEVS[3..5] = .TEMP  letter, digit, ':' (default "H1")
;   DV_I = 0 for DRIVE, 3 for TEMP (byte offset into DEVS).
DLM_DRIVE:
    LDA #0              ; DEVS offset: DRIVE is first (bytes 0-2)
    JMP DLM_DEV
DLM_TEMP:
    LDA #3              ; DEVS offset: TEMP is second (bytes 3-5)
DLM_DEV:
    STA DV_I            ; remember which device we are updating
    LDX DLM_WE          ; index of first byte after the command word
DLDV_SK:
    CPX DL_LEN
    BCS DLDV_SHOW       ; nothing left after the word: show the current setting
    LDA INBUF,X
    CMP #' '
    BNE DLDV_ARG        ; non-space: start of the device argument
    INX                 ; skip leading space
    BNE DLDV_SK
DLDV_ARG:
    ; Parse device string: "X:" (treated as "X1:") or "Xn:"
    ; INBUF[X] = device letter, INBUF[X+1] = digit or ':', INBUF[X+2] = ':'
    JSR TOUPPER         ; uppercase the device letter in A
    CMP #'A'
    BCC DLDV_BAD        ; below 'A': not a letter
    CMP #'Z'+1
    BCS DLDV_BAD        ; above 'Z': not a letter
    STA DV_C            ; save the letter
    LDA INBUF+1,X
    CMP #':'
    BNE DLDV_NUM        ; not ':', so a digit number follows
    LDA #'1'            ; "X:" shorthand: treat as "X1:"
    STA DV_N
    INX                 ; advance X to point at the ':'
    JMP DLDV_END
DLDV_NUM:
    ; INBUF[X+1] should be a digit '1'-'9', INBUF[X+2] should be ':'
    CMP #'1'
    BCC DLDV_BAD        ; digit below '1'
    CMP #'9'+1
    BCS DLDV_BAD        ; digit above '9'
    STA DV_N            ; save the digit
    LDA INBUF+2,X
    CMP #':'
    BNE DLDV_BAD        ; third character must be ':'
    INX
    INX                 ; X -> points at the ':'
DLDV_END:
    CPX DL_LEN          ; make sure the ':' is within the line, not past EOL
    BCS DLDV_BAD
    ; Store the new setting into DEVS[DV_I] = letter, DEVS[DV_I+1] = digit
    LDX DV_I
    LDA DV_C
    STA DEVS,X          ; e.g. DEVS[0] = 'H'
    LDA DV_N
    STA DEVS+1,X        ; e.g. DEVS[1] = '1'
    JSR DB_CHK          ; D: device: warn if DOS allows < 6 open files (ANTIQSQL.ASM)
; DLDV_SHOW  Print the current setting, e.g. "DRIVE H1:"
DLDV_SHOW:
    LDA #<DLM_WDRIVE
    LDY #>DLM_WDRIVE
    LDX DV_I
    BEQ DLDV_S1         ; DV_I=0: label is "DRIVE"
    LDA #<DLM_WTEMP
    LDY #>DLM_WTEMP     ; DV_I=3: label is "TEMP"
DLDV_S1:
    JSR OUTS            ; print "DRIVE" or "TEMP"
    LDA #' '
    JSR OUTC
    LDX DV_I
    LDA DEVS,X
    JSR OUTC            ; print device letter
    LDA DEVS+1,X
    JSR OUTC            ; print device digit
    LDA #':'
    JSR OUTC            ; print ':'
    JSR FLUSH
    JMP DLM_CONT
DLDV_BAD:
    LDA #<DLM_MBADDV
    LDY #>DLM_MBADDV
    JSR OUTS
    JSR FLUSH
    JMP DLM_CONT

; DEV_DRV  Copy the .DRIVE device string into FNAME[0..2] (letter, digit, ':').
;   Called by ENGUTIL's EFNAME and ENGOUTF before constructing a full filename.
;   Preserves X and Y.
DEV_DRV:
    LDA DEVS            ; e.g. 'H'
    STA FNAME
    LDA DEVS+1          ; e.g. '1'
    STA FNAME+1
    LDA #':'
    STA FNAME+2         ; FNAME[0..2] = "H1:" (3 bytes; EFNAME appends name + $9B)
    RTS

; DEV_TMP  Same for the .TEMP device (temp files: SQLTEMP.TMP, SQLTMP2-4.TMP).
DEV_TMP:
    LDA DEVS+3          ; .TEMP letter (DEVS[3])
    STA FNAME
    LDA DEVS+4          ; .TEMP digit  (DEVS[4])
    STA FNAME+1
    LDA #':'
    STA FNAME+2
    RTS

; -----------------------------------------------------------------------------
; CIO error reporting helpers.
;
; Each IOCB keeps its last CIO status in ICSTA ($0343 + channel*$10).  Closing
; a channel can overwrite ICSTA, so error paths must call CIO_SCAN BEFORE they
; close any IOCB.  CIO_SCAN captures the status in CIO_ST, and the message
; routines then append the number.
;
; CIO status values used here:
;   136 ($88) = end of file (normal at EOF, not a real error)
;   170 ($AA) = file not found
;   negative (bit 7 set) = any error from CIO
; -----------------------------------------------------------------------------
ICSTA = $0343           ; ICSTA base: IOCB #0 status; IOCB #n = ICSTA + n*$10

; CIO_SCAN  Scan IOCB #1 through #6 for the first error status.
;   Sets CIO_ST to the first status byte with bit 7 set (i.e. a CIO error).
;   Skips 136 (end-of-file) unless it is the only negative status found.
;   On return: CIO_ST = error code, or 136 if only EOF seen, or 0 if none.
CIO_SCAN:
    LDA #0
    STA CIO_ST          ; default: no error
    LDX #$10            ; start at IOCB #1 offset ($10; IOCB #0 is the console)
CS_LP:
    LDA ICSTA,X         ; ICSTA + X = status of this IOCB
    BPL CS_NX           ; bit 7 clear: no error on this IOCB
    STA CIO_ST          ; save this error
    CMP #136
    BNE CS_RTS          ; not EOF: a real error, stop scanning
CS_NX:
    TXA
    CLC
    ADC #$10            ; next IOCB (each is $10 bytes apart)
    TAX
    CPX #$70            ; $70 = IOCB #7 (past #6, the last one we check)
    BNE CS_LP
CS_RTS:
    RTS

; CIO_SHOW  Append " nnn" to the current output line if CIO_ST is non-zero.
;   Uses OUTDEC16 with EI_LO/EI_HI; since the status is a single byte, EI_HI=0.
;   Branches to CS_RTS (above) when CIO_ST is 0 to avoid printing " 0".
CIO_SHOW:
    LDA CIO_ST
    BEQ CS_RTS          ; nothing to show (CS_RTS = RTS, shared with CIO_SCAN)
    STA EI_LO           ; low byte of the number to print
    LDA #0
    STA EI_HI           ; high byte = 0 (status fits in one byte)
    LDA #' '
    JSR OUTC
    JMP OUTDEC16        ; tail-call: prints the decimal number

; CIO_NF  Report a failed open.
;   Status 170 (file not found) or no error captured -> prints "FILE NOT FOUND".
;   Any other CIO error -> prints "CIO ERROR nnn" via ENG_EMSG with EM_CIO (0).
CIO_NF:
    LDA CIO_ST
    BEQ CNF_NF          ; CIO_ST=0 (open failed without a captured status): NF
    CMP #170
    BEQ CNF_NF          ; status 170 = file not found
    LDX #0              ; EM_CIO = 0 (the generic "CIO ERROR nnn" message)
    JMP ENG_EMSG
CNF_NF:
    LDA #<METANF_MSG
    LDY #>METANF_MSG
    JSR OUTS
    JMP FLUSH           ; tail-call: flushes and returns

; ENG_EMSG  Print engine error message X (EM_ code from ENGINE.ASM) and flush.
;   Special case: if X = EM_NOTBL (TABLE NOT FOUND) but the CIO error was
;   something other than "file not found" (170) or EOF (136), override the
;   message to "CIO ERROR nnn" (EM_CIO=0) so the actual CIO status is shown.
;   This handles e.g. permission errors that surface as TABLE NOT FOUND.
ENG_EMSG:
    STX CIO_T           ; save the EM_ code
    CPX #EM_NOTBL       ; is it TABLE NOT FOUND?
    BNE EEM_1
    LDA CIO_ST
    BEQ EEM_1           ; no captured error: use the TABLE NOT FOUND message
    CMP #170
    BEQ EEM_1           ; real file-not-found: keep TABLE NOT FOUND message
    CMP #136            ; leftover EOF is not the cause of the error
    BEQ EEM_1
    LDA #0
    STA CIO_T           ; override: use EM_CIO (0) = "CIO ERROR nnn"
EEM_1:
    LDX CIO_T
    LDA ENGMSGLO,X      ; message string pointer lo (from ENGWHERE's table)
    LDY ENGMSGHI,X      ; message string pointer hi
    JSR OUTS
    LDA CIO_T
    BNE EEM_F           ; non-CIO error: no number to append
    JSR CIO_SHOW        ; EM_CIO: append " nnn"
EEM_F:
    JMP FLUSH           ; tail-call

; DLM_PAGE  Handle ".PAGE" -- toggle paginated SELECT output on/off.
;   When on, every screen line FLUSH writes is counted (PG_LINE, ENGPAD.ASM);
;   after BOTSCR-1 lines it shows "<return for more>" and waits for a key.
DLM_PAGE:
    LDA PG_ON           ; current state (ENGPAD.ASM)
    EOR #1              ; toggle: 0 -> 1, 1 -> 0
    STA PG_ON
    BEQ DLP_OFF
    LDA #<DLM_MPGON
    LDY #>DLM_MPGON
    BNE DLP_MSG         ; always taken
DLP_OFF:
    LDA #<DLM_MPGOFF
    LDY #>DLM_MPGOFF
DLP_MSG:
    JSR OUTS
    JSR FLUSH
    JMP DLM_CONT

; AX_RUN  From START: run AUTOEXEC.SQL from the .DRIVE device as a .LOAD
;   script.  If it can't be opened (missing file, missing device, any CIO
;   error) nothing is printed and we return, so START falls into PROMPT.
;   If it opens, the JSR return address is dropped and DOLOAD's read loop
;   takes over; the script ends at PROMPT like any .LOAD.
AX_RUN:
    JSR DEV_DRV         ; FNAME[0..2] = device
    LDX #0
AXR_CP:
    LDA AX_NAME,X       ; "AUTOEXEC.SQL" + $9B -> FNAME[3..15]
    STA FNAME+3,X
    INX
    CPX #13
    BNE AXR_CP
    LDA #4
    JSR LF_OPEN         ; IOCB #2, read
    BMI AXR_NO
    PLA                 ; not returning to START
    PLA
    JMP DL_LOOP_INIT
AXR_NO:
    JMP LF_CLOS         ; free IOCB #2; its RTS returns to START

AX_NAME:    dta c'AUTOEXEC.SQL',$9B

; DB_CHK  Print a warning when .DRIVE or .TEMP is a D: device and DOS allows
; fewer than 6 open files (CIO ERROR 161 otherwise; see the big TODO comment
; next to DB_MSG in ANTIQSQL.ASM).  Called from START and from DLM_DEV.
DOSFILES = $0709        ; DOS 2.x: number of open-file sector buffers
DB_CHK:
    LDA DEVS            ; .DRIVE device letter
    CMP #'D'
    BEQ DBC_D
    LDA DEVS+3          ; .TEMP device letter
    CMP #'D'
    BNE DBC_RTS         ; neither is D: -> no limit applies
DBC_D:
    LDA DOSFILES
    CMP #6
    BCS DBC_RTS         ; 6 or more: fine
    LDA #<DB_MSG
    LDY #>DB_MSG
    JSR OUTS
    JMP FLUSH
DBC_RTS:
    RTS

; --- module variables and string data ---

CIO_ST:     dta 0       ; CIO error status captured by CIO_SCAN
CIO_T:      dta 0       ; ENG_EMSG working copy of the EM_ code

; DEVS is 6 bytes: [drive_letter][drive_digit][':'(unused)][temp_letter][temp_digit][':'(unused)]
; DLM_DEV stores only the letter (DEVS,X) and digit (DEVS+1,X); the colon is
; hardcoded at runtime by DEV_DRV / DEV_TMP, so DEVS[2] and DEVS[5] are never read.
; DEV_TMP accesses DEVS+3 (letter) and DEVS+4 (digit).
; Both start as DEFDRV + '1' (H1:, or D1: in a RELEASE build; see ANTIQSQL.ASM).
DEVS:       dta DEFDRV,c'1:'    ; .DRIVE: bytes 0=letter, 1='1', 2=':' (colon unused)
            dta DEFDRV,c'1:'    ; .TEMP:  bytes 3=letter, 4='1', 5=':' (colon unused)
DV_I:       dta 0       ; working variable: 0=DRIVE slot, 3=TEMP slot in DEVS
DV_C:       dta 0       ; device letter parsed by DLM_DEV
DV_N:       dta 0       ; device digit  parsed by DLM_DEV
DLM_WDRIVE: dta c'DRIVE',0  ; ASCIZ command name for .DRIVE
DLM_WTEMP:  dta c'TEMP',0   ; ASCIZ command name for .TEMP
DLM_MBADDV: dta c'BAD DEVICE, USE D1: OR H1: ETC',0

DLM_WPRINT: dta c'PRINT',0  ; ASCIZ command name for .PRINT
DLM_WPAUSE: dta c'PAUSE',0  ; ASCIZ command name for .PAUSE
DLM_MPAUSE: dta c'Press <return> to continue',0
DLM_WPAGE:  dta c'PAGE',0   ; ASCIZ command name for .PAGE
DLM_MPGON:  dta c'PAGING ON',0
DLM_MPGOFF: dta c'PAGING OFF',0
DLM_MNEST:  dta c'NO NESTED .LOAD',0

; Script/prompt state variables (small, in this segment to stay near users)
DLM_SCR:    dta 0       ; 1 = currently executing a .LOAD script; 0 = interactive
DLM_WE:     dta 0       ; index of first byte after the command word (DLM_WORD)
DLM_WL:     dta 0       ; length of the command word
DL_MSP:     dta 0       ; saved CPU stack pointer for the DLM_CALLMETA trick
DL_INMETA:  dta 0       ; 1 = DOMETA is running on behalf of a script statement
