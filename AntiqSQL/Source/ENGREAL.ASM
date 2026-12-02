; =============================================================================
; ENGREAL.ASM - REAL (Atari 6-byte BCD float) support for the WHERE / SELECT
; expression evaluator.
;
; Lives in the $6100 load segment (ENGJOIN.ASM through ENGFUNC.ASM).
; Labels resolve globally (MADS includes); routines here are called from
; ENGWHERE.ASM and ENGSELECT.ASM in the main $2800 segment.
;
; -------------------------------------------------------------------------
; Atari 6-byte BCD float format (FR0 / EWSTK slot bytes 1-6)
; -------------------------------------------------------------------------
; Byte 0  exponent+sign: bit 7 = sign (0=positive, 1=negative)
;                        bits 6-0 = biased exponent E (bias = 64)
; Bytes 1-5  5 BCD pairs, each holding 2 decimal digits packed as:
;             upper nibble = tens digit, lower nibble = units digit (00-99)
;
; Value = sum(byte[i] * 100^(E-64-i+1)) for i=1..5, with the sign bit.
; Examples:
;   3     -> $40 03 00 00 00 00   (E=64 -> 100^0;  3*1 = 3)
;   100   -> $41 01 00 00 00 00   (E=65 -> 100^1;  1*100 = 100)
;   3.14  -> $40 03 14 00 00 00   (3*1 + 14*0.01 = 3.14)
;  -32768 -> $C2 03 27 68 00 00   (E=66, neg; 3*10000 + 27*100 + 68 = 32768)
;
; Zero is represented as all 6 bytes = $00 (no sign bit, exponent 0).
;
; -------------------------------------------------------------------------
; Comparison without FP ROM calls
; -------------------------------------------------------------------------
; Normalized floats are compared byte-by-byte (EW_REAL_CMP): for same-sign
; values a lexicographic byte comparison gives the numeric order because
; exponent is stored first and BCD pairs are ordered MSB first.  For
; negative values a bigger byte means a bigger magnitude (more negative).
;
; -------------------------------------------------------------------------
; INT -> REAL promotion (EW_I2R)
; -------------------------------------------------------------------------
; Decimal extraction via iterated subtraction of powers of 10, then packing
; into base-100 BCD pairs.  Uses no FP ROM; runs in ZP scratch ILO-IDIG.
;
; -------------------------------------------------------------------------
; FP ROM save/restore (EW_FPCALL)
; -------------------------------------------------------------------------
; AFP, FADD, FSUB, FMUL, FDIV all use FR0/FR1/FRE/FR2/$EC-$ED ($D4-$FF).
; The engine keeps live state in ESAVED ($E4) and EROW..$ED ($E8-$ED, 6
; bytes), which overlap that range.  EW_FPCALL saves them to FPSV before
; the ROM call and restores them after, then returns carry from the ROM.
;
; -------------------------------------------------------------------------
; Routines (in order):
;   EW_XEQ      -- type-dispatch for equality comparisons (from EW_CMP2)
;   EW_XCMP     -- type-dispatch for ordered comparisons (from EW_CMP2)
;   EW_REAL_CMP -- byte-wise compare two REAL slots; returns $FF/0/1
;   EW_GETAB    -- copy slots Y and X to RA and RB (6 bytes each)
;   EW_PROMOTE  -- promote INT slot to REAL when mixed with REAL
;   EW_I2R      -- convert INT slot X to REAL in place
;   EW_CP_REAL  -- push a REAL column value from READBUF
;   EW_RLIT     -- push a REAL literal token via AFP
;   EW_PUSH_FR0 -- push FR0 as a new REAL slot
;   EW_RARITH   -- REAL arithmetic (op in A; INT operands promoted first)
;   EW_ISNUM    -- carry = type A is INT or REAL
;   EW_RNEG     -- unary minus on a non-INT stack slot (flip sign bit)
;   EW_FPCALL   -- save engine ZP, JSR to FP ROM, restore; return carry
; -------------------------------------------------------------------------
; ZP and buffer use:
;   EVEC ($EC/$ED): pattern pointer in LIKE; REAL column record pointer here
;   EI_LO/EI_HI ($A0/$A1): value pointer in LIKE; promoted slot offset here
;   RSAVX/RSAVY: saved X and Y register across EW_GETAB / EW_PROMOTE
;   RA/RB: 6-byte copies of REAL slots for byte-wise comparison
;   ILO/IHI/ISGN/ITMP/ICNT/IB0/IB1/IDIG: EW_I2R working storage
;   FPVEC/FPSV: EW_FPCALL target address and 7-byte save area
; =============================================================================

; Atari FP ROM entry points (all in $D800-$DFFF ROM)
FSUB   = $DA60          ; FR0 = FR0 - FR1   (carry set on overflow)
FADD   = $DA66          ; FR0 = FR0 + FR1   (carry set on overflow)
FMUL   = $DADB          ; FR0 = FR0 * FR1   (carry set on overflow)
FDIV   = $DB28          ; FR0 = FR0 / FR1   (carry set on divide-by-zero or overflow)
INBUFF = $F3            ; /$F4 (FP ZP) pointer to the text AFP parses

; =============================================================================
; EW_XEQ / EW_XCMP   Type-dispatch for CHAR or REAL comparisons.
;
; Called from EW_CMP2 (ENGWHERE.ASM) after both operands are confirmed
; non-NULL and of the same type, and that type is not EWT_INT.
;
; Entry: Y = byte offset of slot A (second operand), X = byte offset of slot B.
; EW_XEQ exits with Z flag: Z=1 -> equal, Z=0 -> not equal.
; EW_XCMP exits with A: $FF -> A<B, 0 -> A=B, 1 -> A>B.
; =============================================================================
EW_XEQ:
    LDA EWSTK,Y         ; type of slot A (must be EWT_CHAR or EWT_REAL)
    CMP #EWT_CHAR
    BNE EW_REAL_CMP     ; not CHAR: must be REAL -> byte-wise compare
    JMP EW_STR_EQ       ; CHAR: EW_STR_EQ sets Z=1 for equal (ENGWHERE.ASM)
EW_XCMP:
    LDA EWSTK,Y
    CMP #EWT_CHAR
    BNE EW_REAL_CMP     ; not CHAR: REAL ordered compare
    JMP EW_STR_CMP      ; CHAR: EW_STR_CMP returns $FF/0/1 (ENGWHERE.ASM)

; =============================================================================
; EW_REAL_CMP  Ordered compare of two REAL slots.
;
; Entry: Y = byte offset of slot A, X = byte offset of slot B.
; Exit:  A = $FF (N set) -> A < B
;        A = 0  (Z set) -> A = B
;        A = 1  (N,Z clear) -> A > B
;
; Algorithm: copy both slots to RA and RB, then compare byte by byte.
; Atari normalized floats sort correctly byte-by-byte for same-sign values:
; exponent comes first (larger exponent -> larger magnitude), then BCD mantissa
; bytes from most significant to least significant.
; For negative values: a larger byte means a larger magnitude, which is a
; smaller (more negative) value, so the comparison is inverted.
; Signs are compared first; if they differ the negative one is immediately
; smaller (regardless of magnitude).
; =============================================================================
EW_REAL_CMP:
    JSR EW_GETAB        ; copy slot Y bytes 1-6 -> RA; slot X bytes 1-6 -> RB
    ; Check whether A and B have the same sign (bit 7 of byte 0 = exponent byte).
    LDA RA
    EOR RB
    BPL ERC_SAME        ; bit 7 of (RA[0] XOR RB[0]) = 0 -> same sign
    ; Different signs: the negative operand is immediately the smaller one.
    LDA RA
    BMI ERC_LT          ; RA bit 7 set -> A is negative -> A < B
    BPL ERC_GT          ; RA bit 7 clear -> B is negative -> A > B
ERC_SAME:
    ; Same sign: scan all 6 bytes; first differing byte decides the order.
    LDX #0
ERC_LP:
    LDA RA,X
    CMP RB,X            ; sets carry: C=1 if RA[X] >= RB[X]
    BNE ERC_DIFF        ; found a difference
    INX
    CPX #6
    BNE ERC_LP
    ; All 6 bytes equal: A = B.
    LDA #0
    RTS
ERC_DIFF:
    ; Carry is still set from the CMP that found the difference.
    ; C=1 means RA[X] >= RB[X].  Since they are not equal, C=1 means RA[X] > RB[X].
    LDA RA              ; check sign of A (not RA[X]; RA[0] is the sign/exp byte)
    BMI ERC_NEG         ; both negative: invert the ordering
    ; Both positive: bigger byte -> bigger value.
    BCS ERC_GT          ; RA[X] > RB[X] -> A > B
ERC_LT:
    LDA #$FF            ; A < B
    RTS
ERC_NEG:
    ; Both negative: bigger magnitude (byte) means more negative (smaller value).
    BCS ERC_LT          ; RA[X] > RB[X] -> A's magnitude larger -> A smaller
                        ; fall through (carry clear): A < B in magnitude -> A > B
ERC_GT:
    LDA #1              ; A > B
    RTS

; =============================================================================
; EW_GETAB  Copy REAL value bytes from two stack slots into RA and RB.
;
; Entry: Y = byte offset of slot A in EWSTK, X = byte offset of slot B.
; Exit:  RA[0..5] = slot A bytes 1-6 (the REAL value bytes, not the type byte)
;        RB[0..5] = slot B bytes 1-6
;        X = byte offset of slot B (unchanged via RSAVX)
;        Y = slot B offset + 6 (consumed by the INY trick in loop EGA2)
;
; Trick: EWSTK is 64 bytes at $5900.  LDA EWSTK+1,Y with INY each iteration
; reads bytes EWSTK+1+Y, EWSTK+2+Y, ..., EWSTK+6+Y (the 6 REAL value bytes)
; without needing a separate pointer.  The same trick reads slot B after
; RSAVX (original X) is loaded into Y.
; =============================================================================
EW_GETAB:
    STX RSAVX           ; save B slot offset; we need Y free for the INY trick
    LDX #0              ; destination index into RA
EGA1:
    LDA EWSTK+1,Y       ; read slot A's value byte [X] (Y starts at slot byte 0; +1 -> byte 1)
    STA RA,X
    INY                 ; advance to the next value byte in slot A
    INX                 ; advance destination
    CPX #6
    BNE EGA1
    LDY RSAVX           ; Y = original X = slot B's byte offset
    LDX #0              ; destination index into RB
EGA2:
    LDA EWSTK+1,Y       ; read slot B's value byte [X]
    STA RB,X
    INY
    INX
    CPX #6
    BNE EGA2
    RTS

; =============================================================================
; EW_PROMOTE  Promote an INT slot to REAL when mixed with a REAL operand.
;
; Called from EW_CMP2 (ENGWHERE.ASM) when A and B have different types.
; Entry: Y = byte offset of slot A, X = byte offset of slot B (both popped).
; Exit:  carry set = one slot was converted; X and Y restored.
;        carry clear = no valid promotion (CHAR, NULL, or other mismatch);
;                      caller will push NULL.
;
; Exactly one of these cases is handled:
;   A = EWT_INT  and B = EWT_REAL -> convert slot A in place (EW_I2R with X=Y)
;   A = EWT_REAL and B = EWT_INT  -> convert slot B in place (EW_I2R with X=X)
; Anything else (CHAR, NULL, two REALs, two INTs -- those are not "mixed"): fail.
; =============================================================================
EW_PROMOTE:
    STX RSAVX           ; save slot offsets across EW_I2R (which uses X)
    STY RSAVY
    LDA EWSTK,Y         ; type of slot A
    CMP #EWT_INT
    BNE EP_A            ; not INT: check if A is REAL
    ; A = INT: check that B = REAL (INT+INT would have been handled in EW_INT2)
    LDA EWSTK,X         ; type of slot B
    CMP #EWT_REAL
    BNE EP_FAIL         ; B is not REAL: no valid promotion
    ; Promote A (INT) to REAL in place: EW_I2R takes slot byte-offset in X
    TYA                 ; slot A's byte offset -> A
    TAX                 ; -> X (EW_I2R's input register)
    JSR EW_I2R          ; rewrite slot X from EWT_INT to EWT_REAL
    JMP EP_OK
EP_A:
    ; A is not INT: must be REAL for a valid mixed pair
    CMP #EWT_REAL
    BNE EP_FAIL         ; A is CHAR or NULL: fail
    LDA EWSTK,X         ; type of slot B
    CMP #EWT_INT
    BNE EP_FAIL         ; B is not INT: fail (REAL+REAL shouldn't reach here)
    ; X already points to slot B; promote B (INT) to REAL in place
    JSR EW_I2R
EP_OK:
    LDX RSAVX
    LDY RSAVY
    SEC                 ; promotion succeeded
    RTS
EP_FAIL:
    LDX RSAVX
    LDY RSAVY
    CLC                 ; no valid promotion; caller pushes NULL
    RTS

; =============================================================================
; EW_I2R  Convert the INT in EWSTK slot X to REAL in place.
;
; Entry: X = byte offset of the slot in EWSTK (slot[0] = type, [1]/[2] = INT).
; Exit:  slot X is rewritten as EWT_REAL (6 bytes); X preserved; Y trashed.
;
; Algorithm (no FP ROM; uses only ZP scratch):
;
; Step 1 -- sign and absolute value
;   Load the 16-bit signed INT from EWSTK+1,X/EWSTK+2,X into ILO/IHI.
;   Save IHI to ISGN to record the sign (bit 7).
;   If negative: two's-complement negate (ILO/IHI = 0 - value).
;   The negation of -32768 wraps to $8000 = 32768 unsigned, which is handled
;   correctly as an unsigned value in the following steps.
;
; Step 2 -- decimal digit extraction via iterated subtraction
;   Powers: 10000, 1000, 100, 10 (table I2R_PWL/I2R_PWH, 16-bit little-endian).
;   For each power (Y = 0..3): subtract repeatedly from ILO/IHI until borrow,
;   counting in ICNT.  ICNT is then the decimal digit for that place.
;   After Y=3: ILO is the units digit (the loop stopped before borrow, so ILO
;   holds the remainder which is exactly 0-9).
;   Result: IDIG[0..4] = ten-thousands, thousands, hundreds, tens, units digits.
;
; Step 3 -- pack decimal digits into base-100 BCD pairs
;   Each Atari BCD mantissa byte holds two decimal digits:
;     upper nibble = tens digit, lower nibble = units digit.
;   IB1 = (IDIG[1] << 4) | IDIG[2]  (thousands and hundreds)
;   IB0 = (IDIG[3] << 4) | IDIG[4]  (tens and units)
;   IDIG[0] is the ten-thousands digit; for 16-bit ints 0-3 (always a single
;   digit, so it needs no pairing -- it goes directly into mantissa byte 1).
;
; Step 4 -- choose exponent (number of base-100 pairs needed)
;   IDIG[0] != 0: value >= 10000; 3 BCD bytes needed; E=66 -> exponent byte $42
;   IB1 != 0:     value >= 100;   2 BCD bytes needed; E=65 -> exponent byte $41
;   IB0 != 0:     value >= 1;     1 BCD byte needed;  E=64 -> exponent byte $40
;   IB0 == 0:     value = 0;      all zero bytes; no sign bit (zero is $00*6)
;
; Step 5 -- apply sign
;   Set bit 7 of the exponent byte if ISGN bit 7 was set.
;
; Examples (slot rewritten in-place, type = EWT_REAL = 3):
;   3     -> type=3, $40 03 00 00 00 00
;   100   -> type=3, $41 01 00 00 00 00
;  -32768 -> type=3, $C2 03 27 68 00 00
; =============================================================================
EW_I2R:
    ; Step 1: load value and negate if negative.
    LDA EWSTK+1,X       ; INT lo byte
    STA ILO
    LDA EWSTK+2,X       ; INT hi byte
    STA IHI
    STA ISGN            ; bit 7 set = original value was negative
    BPL I2R_POS         ; already non-negative
    SEC                 ; two's complement: 0 - IHI:ILO
    LDA #0
    SBC ILO
    STA ILO
    LDA #0
    SBC IHI
    STA IHI             ; now IHI:ILO = |value| (unsigned; 32768 fits in 16 bits)
I2R_POS:
    ; Step 2: extract decimal digits via subtraction.
    LDY #0              ; Y = power index (0=10000, 1=1000, 2=100, 3=10)
I2R_DIG:
    LDA #0
    STA ICNT            ; digit counter for this power
I2R_SUB:
    ; Subtract I2R_PWL[Y]/I2R_PWH[Y] from IHI:ILO; count how many times we can.
    SEC
    LDA ILO
    SBC I2R_PWL,Y       ; lo byte
    STA ITMP            ; hold lo result until hi byte confirms no borrow
    LDA IHI
    SBC I2R_PWH,Y       ; hi byte (borrow from lo propagates via C)
    BCC I2R_NEXT        ; carry clear = borrow = IHI:ILO < power -> done
    ; No borrow: commit the subtracted value.
    STA IHI
    LDA ITMP
    STA ILO
    INC ICNT            ; one more count
    JMP I2R_SUB
I2R_NEXT:
    ; ICNT now holds the decimal digit for this power position.
    LDA ICNT
    STA IDIG,Y
    INY
    CPY #4
    BNE I2R_DIG         ; next power (1000, 100, 10)
    ; Y=4: remaining ILO is the units digit (after subtracting 10s).
    LDA ILO
    STA IDIG+4          ; units digit
    ; Step 3: pack decimal digits into base-100 BCD pairs.
    ; IB1 = thousands (IDIG[1]) and hundreds (IDIG[2]) combined.
    LDA IDIG+1
    ASL                 ; shift thousands digit into upper nibble position
    ASL
    ASL
    ASL                 ; (<<4 moves a 0-9 digit to the high nibble: 0x0N -> 0xN0)
    ORA IDIG+2          ; merge hundreds digit into the low nibble
    STA IB1
    ; IB0 = tens (IDIG[3]) and units (IDIG[4]) combined.
    LDA IDIG+3
    ASL
    ASL
    ASL
    ASL
    ORA IDIG+4
    STA IB0
    ; Step 4: build the slot -- zero all 6 value bytes first, then fill.
    LDA #EWT_REAL
    STA EWSTK,X         ; update type byte from EWT_INT to EWT_REAL
    LDA #0
    STA EWSTK+1,X       ; exponent byte (filled in below; 0 for the zero case)
    STA EWSTK+2,X
    STA EWSTK+3,X
    STA EWSTK+4,X
    STA EWSTK+5,X
    STA EWSTK+6,X
    ; Choose the minimum number of BCD pairs needed.
    LDA IDIG+0          ; ten-thousands digit (0-3 for 16-bit ints)
    BEQ I2R_2           ; 0: value < 10000
    ; 3 pairs needed: IDIG[0] alone, IB1, IB0; E=66.
    STA EWSTK+2,X       ; mantissa byte 1 = single digit (e.g. $03 for 32768)
    LDA IB1
    STA EWSTK+3,X       ; mantissa byte 2 = thousands+hundreds pair
    LDA IB0
    STA EWSTK+4,X       ; mantissa byte 3 = tens+units pair
    LDA #$42            ; exponent $42 -> E=66; value = mantissa * 100^2 = * 10000
    BNE I2R_EXP         ; (always taken: $42 is not 0)
I2R_2:
    LDA IB1             ; check the thousands+hundreds pair
    BEQ I2R_1           ; 0: value < 100
    ; 2 pairs needed: IB1 and IB0; E=65.
    STA EWSTK+2,X       ; mantissa byte 1 = thousands+hundreds (e.g. $01 for 100)
    LDA IB0
    STA EWSTK+3,X       ; mantissa byte 2 = tens+units
    LDA #$41            ; exponent $41 -> E=65; value = mantissa * 100^1 = * 100
    BNE I2R_EXP
I2R_1:
    LDA IB0             ; just the units pair (00-99)
    BEQ I2R_RTS         ; value = 0: all bytes stay $00; no exponent, no sign (zero = all zeros)
    ; 1 pair needed: IB0; E=64.
    STA EWSTK+2,X       ; mantissa byte 1 = tens+units (e.g. $03 for 3)
    LDA #$40            ; exponent $40 -> E=64; value = mantissa * 100^0 = * 1
I2R_EXP:
    ; Step 5: apply sign (set bit 7 of the exponent byte if negative).
    BIT ISGN            ; test bit 7 of ISGN without changing A
    BPL I2R_STE         ; bit 7 clear: positive -> leave exponent byte as-is
    ORA #$80            ; set bit 7 of the exponent byte to indicate negative
I2R_STE:
    STA EWSTK+1,X       ; store the final exponent+sign byte
I2R_RTS:
    RTS

; Decimal power table for the extraction loop (little-endian 16-bit values)
I2R_PWL: dta <10000,<1000,<100,<10   ; low bytes: $10,$E8,$64,$0A
I2R_PWH: dta >10000,>1000,>100,>10   ; high bytes: $27,$03,$00,$00

; =============================================================================
; EW_CP_REAL  Push a REAL column value from READBUF onto the eval stack.
;
; Entry: EVEC -> the column record (16 bytes; byte 12 = offset within row).
;        READBUF holds the current source row.
; Exit:  a new EWT_REAL slot is pushed; jumps back to EW_LOOP.
;
; Copies 6 consecutive bytes from READBUF[col.offset] into the new stack slot.
; Uses RSAVY to save col.offset across EW_STK_X (which clobbers EWSP).
; ICNT counts down the 6 bytes; X is advanced byte by byte alongside Y.
; =============================================================================
EW_CP_REAL:
    LDY #12
    LDA (EVEC),Y        ; col.offset: byte offset of this column within the row
    STA RSAVY           ; save across EW_STK_X (uses X, clobbers nothing critical)
    JSR EW_STK_X        ; X = EWSP * 8 (byte offset of the new top slot)
    LDA #EWT_REAL
    STA EWSTK,X         ; set type byte
    LDY RSAVY           ; restore col.offset -> Y (index into READBUF)
    LDA #6
    STA ICNT            ; copy 6 bytes of REAL data
ECR_LP:
    LDA READBUF,Y       ; one byte from the row at col.offset + k
    STA EWSTK+1,X       ; into the slot's value bytes (slot[0]=type, so +1 for byte 0)
    INY                 ; next source byte
    INX                 ; next destination byte (slot byte 0 -> 1 -> ... -> 5)
    DEC ICNT
    BNE ECR_LP
    INC EWSP            ; commit the new slot
    JMP EW_LOOP         ; fetch and dispatch the next bytecode opcode

; =============================================================================
; EW_RLIT  Push a REAL literal from a token onto the eval stack.
;
; Entry: RST = start index of the token text in INBUF (1-based, as stored
;         by the tokenizer); RLN = token length in characters.
; Exit:  pushes the REAL value via EW_PUSH_FR0 if AFP succeeds, else NULL.
;
; AFP ($D800) parses ASCII->FR0.  It reads from INBUFF/CIX (a pointer into
; LBUFF and a character index).  We copy the token from INBUF into LBUFF,
; append a space (AFP stops at the first non-numeric character), then call AFP
; via EW_FPCALL so that the engine ZP bytes ($E4, $E8-$ED) are preserved.
;
; RST is 1-based (the tokenizer stores RST-1 as INBUF byte 0); RST-1 gives
; the correct 0-based index into INBUF where the token starts.
; AFP error (overflow, non-numeric): push NULL.
; =============================================================================
EW_RLIT:
    LDA RST
    SEC
    SBC #1              ; RST-1 = 0-based start index into INBUF
    TAY                 ; Y = INBUF source index
    LDX #0              ; X = LBUFF destination index
ERL_CP:
    CPX RLN             ; copied RLN bytes yet?
    BCS ERL_END         ; yes: done
    LDA INBUF,Y         ; copy one character of the literal
    STA LBUFF,X
    INY
    INX
    JMP ERL_CP
ERL_END:
    LDA #' '            ; AFP terminates on the first non-numeric character
    STA LBUFF,X         ; append a space so AFP knows where the number ends
    ; Set up INBUFF to point at LBUFF and CIX=0 so AFP starts at the beginning.
    LDA #<LBUFF
    STA INBUFF
    LDA #>LBUFF
    STA INBUFF+1
    LDA #0
    STA CIX             ; AFP reads from LBUFF[CIX]; start at index 0
    ; Call AFP via EW_FPCALL to preserve engine ZP state around the ROM call.
    LDA #<AFP
    LDY #>AFP
    JSR EW_FPCALL       ; FR0 = parsed float; carry set on error
    BCS ERL_NULL        ; AFP failed (number too large, etc.): push NULL
    JMP EW_PUSH_FR0     ; success: push FR0 as a new REAL slot
ERL_NULL:
    JMP EW_PUSH_NULL

; =============================================================================
; EW_PUSH_FR0  Push the value in FR0 as a new EWT_REAL stack slot.
;
; FR0 ($D4-$D9) holds the 6-byte Atari BCD float after any FP ROM call.
; Allocates a new slot (via EW_STK_X), sets its type to EWT_REAL, copies all
; 6 bytes of FR0 into the slot's value bytes 1-6, then commits the slot by
; incrementing EWSP.
; Ends by jumping to EW_LOOP to fetch the next bytecode opcode.
; =============================================================================
EW_PUSH_FR0:
    JSR EW_STK_X        ; X = EWSP*8, the byte offset of the new stack top
    LDA #EWT_REAL
    STA EWSTK,X         ; slot type byte
    LDY #0
EPF_LP:
    LDA FR0,Y           ; FR0[Y] ($D4+Y): one byte of the BCD float
    STA EWSTK+1,X       ; into slot value byte Y (slot[0]=type, so +1 -> value start)
    INX                 ; advance slot destination (X goes from slot byte 1 to 6)
    INY
    CPY #6
    BNE EPF_LP
    INC EWSP            ; commit the new slot
    JMP EW_LOOP

; =============================================================================
; EW_RARITH  REAL (or mixed INT/REAL) arithmetic.
;
; Entry: A = operation index (0=ADD, 1=SUB, 2=MUL, 3=DIV)
;        Y = byte offset of slot A (second operand, was on top before the
;            arithmetic opcode dispatched), already popped by EW_INT2 or
;            by the arithmetic opcode's INT-fail path.
;        X = byte offset of slot B.
;
; Called when EW_INT2 found that the operands are not both EWT_INT.
; Promotes any EWT_INT operand to EWT_REAL in the slot, then loads both
; into FR0 and FR1 and calls the appropriate FP ROM routine.
;
; If either operand is CHAR or NULL (not numeric): push NULL.
; If the FP ROM call sets carry (overflow, divide by zero): push NULL.
; Otherwise: push FR0 as a new EWT_REAL slot.
;
; ERA_OPL/ERA_OPH: lo/hi byte table of FP ROM addresses indexed by op.
; =============================================================================
EW_RARITH:
    STA ROP             ; save operation index (0-3) for ERA_OPL/ERA_OPH lookup
    ; Reject non-numeric operands (CHAR or NULL).
    LDA EWSTK,Y         ; type of A
    JSR EW_ISNUM        ; carry set = INT or REAL
    BCC ERA_NULL        ; not numeric -> NULL
    LDA EWSTK,X         ; type of B
    JSR EW_ISNUM
    BCC ERA_NULL
    ; Both operands are numeric; promote INT slots to REAL.
    STX RSAVX           ; save slot offsets (EW_I2R uses X)
    STY RSAVY
    LDA EWSTK,Y         ; is A an INT?
    CMP #EWT_INT
    BNE ERA_B           ; no: already REAL
    TYA                 ; slot A's byte offset -> A, then X (EW_I2R's input register)
    TAX
    JSR EW_I2R          ; promote A: slot[X] becomes EWT_REAL
    LDX RSAVX           ; restore B's slot offset
ERA_B:
    LDA EWSTK,X         ; is B an INT?
    CMP #EWT_INT
    BNE ERA_GO          ; no: already REAL
    JSR EW_I2R          ; promote B: slot[X] becomes EWT_REAL (X still = B offset)
ERA_GO:
    ; Both slots are now EWT_REAL.  Copy them to RA/RB, then to FR0/FR1.
    LDX RSAVX
    LDY RSAVY
    JSR EW_GETAB        ; RA = slot Y (A), RB = slot X (B)
    ; Load FR0 = A, FR1 = B (6 bytes each, MSB-first from RA/RB).
    LDX #5
ERA_LD:
    LDA RA,X
    STA FR0,X           ; FR0 = A operand
    LDA RB,X
    STA FR1,X           ; FR1 = B operand
    DEX
    BPL ERA_LD
    ; Call the FP ROM routine: FADD/FSUB/FMUL/FDIV = ERA_OPL/ERA_OPH[ROP].
    LDX ROP             ; operation index
    LDA ERA_OPL,X       ; lo byte of the ROM routine address
    LDY ERA_OPH,X       ; hi byte
    JSR EW_FPCALL       ; saves/restores engine ZP; result in FR0; carry on error
    BCS ERA_NULL        ; FP error (overflow, div-by-zero): push NULL
    JMP EW_PUSH_FR0     ; success: push FR0 as a new REAL slot
ERA_NULL:
    JMP EW_PUSH_NULL

; FP ROM routine address table, indexed by operation (0=+, 1=-, 2=*, 3=/)
ERA_OPL: dta <FADD,<FSUB,<FMUL,<FDIV
ERA_OPH: dta >FADD,>FSUB,>FMUL,>FDIV

; =============================================================================
; EW_ISNUM  Test whether a type code represents a numeric type.
;
; Entry: A = type code (EWT_NULL=0, EWT_INT=1, EWT_CHAR=2, EWT_REAL=3).
; Exit:  carry set = numeric (EWT_INT or EWT_REAL); carry clear = not numeric.
; =============================================================================
EW_ISNUM:
    CMP #EWT_INT
    BEQ EIN_YES
    CMP #EWT_REAL
    BEQ EIN_YES
    CLC                 ; EWT_NULL or EWT_CHAR: not numeric
    RTS
EIN_YES:
    SEC
    RTS

; =============================================================================
; EW_RNEG  Unary minus on a non-INT stack slot (from EW_OP_NEG).
;
; Entry: X = byte offset of the top slot in EWSTK (already "popped" by
;         EW_OP_NEG: EWSP decremented, X computed, before the BNE here).
; Exit:  if EWT_REAL: negates the slot in place (flip sign bit), re-pushes it.
;        if anything else (CHAR, NULL, unknown): push NULL.
;
; Negation of a REAL: the sign is bit 7 of the exponent byte (slot byte 1 =
; EWSTK+1,X).  EOR #$80 flips that bit.  Special case: zero ($00 for all 6
; bytes) has no sign; flipping bit 7 of a $00 exponent would make it $80 which
; would look like -0, so we skip the flip for zero.
; The slot data is reused in-place; INC EWSP re-pushes the same slot.
; =============================================================================
EW_RNEG:
    LDA EWSTK,X         ; type byte of the popped slot
    CMP #EWT_REAL
    BNE ERN_NULL        ; not REAL: push NULL (CHAR negation and -NULL are both NULL)
    LDA EWSTK+1,X       ; exponent byte (zero for the value 0.0)
    BEQ ERN_DONE        ; value is exactly zero: negation is a no-op (-0 = 0)
    EOR #$80            ; flip bit 7 (the sign bit) to negate the magnitude
    STA EWSTK+1,X
ERN_DONE:
    INC EWSP            ; the slot is still in place; push it back onto the stack
    JMP EW_LOOP
ERN_NULL:
    JMP EW_PUSH_NULL

; =============================================================================
; EW_FPCALL  Wrapper for FP ROM calls that preserves engine ZP state.
;
; Entry: A = lo byte of the FP ROM routine address.
;        Y = hi byte.
; Exit:  FR0 set by the ROM routine; carry preserved from the ROM call.
;        Engine ZP state restored.
;
; Why this is needed: the Atari FP ROM ($D800-$DFFF) uses the entire region
; $D4-$FF as its work area (FR0 $D4-$D9, FRE $DA-$DF, FR1 $E0-$E5,
; FR2 $E6-$EB, and other FP temporaries through $FF).  The engine keeps live
; state in some of those bytes:
;   ESAVED = $E4   (saved stack pointer for EERR unwind)
;   EROW   = $E8   (through $ED, 6 bytes: EROW/ENULL/ECOFF/ECIDX/EVEC)
; The FP ROM clobbers all of these.  EW_FPCALL saves them to FPSV before
; the call and restores them after.
;
; Save layout (FPSV, 7 bytes):
;   FPSV+0 = ESAVED ($E4)
;   FPSV+1 = EROW ($E8)
;   FPSV+2 = ENULL ($E9)
;   FPSV+3 = ECOFF ($EA)
;   FPSV+4 = ECIDX ($EB)
;   FPSV+5 = EVEC lo ($EC)
;   FPSV+6 = EVEC hi ($ED)
;
; Carry preservation: LDA/STA/DEX/BPL do not touch carry, so the restore
; loop does not disturb the carry that the ROM left.  The RTS carries it
; to the caller.
;
; EFC_GO: a JMP (FPVEC) wrapped in a JSR so the ROM routine's RTS returns
; here (into the JSR EFC_GO frame), not to our caller.  This lets EW_FPCALL
; control carry on the way back.
; =============================================================================
EW_FPCALL:
    STA FPVEC           ; store the target ROM address lo
    STY FPVEC+1         ; and hi byte
    ; Save engine ZP bytes that the FP ROM will clobber.
    LDA ESAVED          ; saved SP for EERR ($E4)
    STA FPSV
    LDX #5
EFC_SV:
    LDA EROW,X          ; EROW=$E8, ENULL=$E9, ECOFF=$EA, ECIDX=$EB, EVEC lo=$EC, hi=$ED
    STA FPSV+1,X        ; FPSV+1 through FPSV+6
    DEX
    BPL EFC_SV
    ; Call the ROM routine.  EFC_GO does JMP (FPVEC); when the ROM's RTS fires
    ; it returns to the instruction after JSR EFC_GO (the restore sequence).
    JSR EFC_GO
    ; Restore engine ZP bytes.  Carry is left untouched by LDA/STA/DEX/BPL.
    LDA FPSV
    STA ESAVED
    LDX #5
EFC_RS:
    LDA FPSV+1,X
    STA EROW,X
    DEX
    BPL EFC_RS
    RTS                 ; return to EW_FPCALL's caller with the ROM's carry flag
EFC_GO:
    JMP (FPVEC)         ; tail-call into the FP ROM; its RTS returns to our caller

; =============================================================================
; Data -- working storage for ENGREAL routines
; All in the $6100 segment (non-ZP); no bank-switching needed.
; =============================================================================
; EW_REAL_CMP / EW_RARITH working copies of REAL slot bytes
RA:      dta 0,0,0,0,0,0   ; 6-byte copy of slot A's REAL value (EW_GETAB)
RB:      dta 0,0,0,0,0,0   ; 6-byte copy of slot B's REAL value

; Saved register copies (across calls that use X or Y internally)
RSAVX:   dta 0             ; saved X register (slot B byte offset)
RSAVY:   dta 0             ; saved Y register (slot A byte offset or col.offset)

; EW_RARITH operation selector
ROP:     dta 0             ; FP operation index: 0=ADD, 1=SUB, 2=MUL, 3=DIV

; EW_I2R working storage (decimal extraction + BCD packing)
ILO:     dta 0             ; |value| low byte (modified by subtraction loop)
IHI:     dta 0             ; |value| high byte
ISGN:    dta 0             ; original IHI; bit 7 = negative flag
ITMP:    dta 0             ; holds lo-byte trial result while hi-byte borrow is checked
ICNT:    dta 0             ; digit counter per power level; also byte-copy count in EW_CP_REAL
IB0:     dta 0             ; BCD pair: (IDIG[3] << 4) | IDIG[4] (tens + units)
IB1:     dta 0             ; BCD pair: (IDIG[1] << 4) | IDIG[2] (thousands + hundreds)
IDIG:    dta 0,0,0,0,0     ; decimal digits: [0]=ten-thousands .. [4]=units

; EW_FPCALL target address and save area
FPVEC:   dta 0,0           ; lo/hi bytes of the FP ROM routine to call (JMP indirect)
FPSV:    dta 0,0,0,0,0,0,0 ; 7-byte save: ESAVED + EROW($E8) through EVEC($ED)
