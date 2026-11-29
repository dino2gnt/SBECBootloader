; JTEC_Kernel.asm
;
; SBECBootloader extension (https://github.com/dino2gnt/SBECBootloader)
; Copyright (C) 2022-2025, Dino Yancey
;
; PCM: JTEC
; MCU: 68HC16Z
; Flash: TI TMS28F010A dual-chip pair at $40000-$7FFFF (256KB total,
;        128KB per chip). $4040/$C0C0 word-mirrored commands. Bulk
;        erase only - no sectors.
; EEPROM: 640 bytes via 68HC11K4 co-processor. Hybrid transport:
;   - Command byte via parallel bus to $20101 (EK=2 momentarily)
;   - Data byte via QSPI (low byte of TR), with PORTF bit 5 as ready
;
; Host-facing commands (parallels JTECPLUS_Kernel.asm):
;   $10                                  alive check        -> $11
;   $20                                  erase whole chip   -> $21 echo, $22/err
;   $30 CNTHI CNTLO <data>               RAM upload         -> $31 echo, $22 done
;   $40 BANK ADRHI ADRLO CNTHI CNTLO     flash write        -> $41 echo, $22/err
;   $45 BANK ADRHI ADRLO CNTHI CNTLO     memory dump        -> $46 echo, <bytes>
;   $50 OFFHI OFFLO CNTHI CNTLO          EEPROM block read  -> $51 echo, <bytes>
;   $55 OFFHI OFFLO CNTHI CNTLO <data>   EEPROM block write -> $56 echo, $22/err

         ORG     $0100
         LBRA    SETUP

;-------------------------------------------------------------------------
; Dispatcher
;-------------------------------------------------------------------------
START:   jsr     RXBYTE
         cmpb    #$10
         beq     CMD_10
         cmpb    #$20
         lbeq    CMD_20
         cmpb    #$30
         lbeq    CMD_30
         cmpb    #$40
         lbeq    CMD_40
         cmpb    #$45
         lbeq    CMD_45
         cmpb    #$50
         lbeq    CMD_50
         cmpb    #$55
         lbeq    CMD_55
         bra     START

CMD_10:  ldab    #$11
         jsr     TXBYTE
         bra     START

;-------------------------------------------------------------------------
; SCI primitives
;-------------------------------------------------------------------------
TXBYTE:  ldaa    $7C0C,Z
         anda    #$01
         beq     TXBYTE
         stab    $7C0F,Z
         ldd     #$0190
         jsr     DELAY
         rts

RXBYTE:  ldaa    $7C0D,Z
         anda    #$42
         cmpa    #$40
         bne     RXBYTE
         ldab    $7C0F,Z
         rts

DELAY:   subd    #$0001
         bne     DELAY
         rts

;-------------------------------------------------------------------------
; CMD_45 - memory dump
;-------------------------------------------------------------------------
DUMPCNT: NOP
         NOP
CMD_45:  ldab    #$46
         jsr     TXBYTE
         jsr     RXBYTE
         tbxk
         jsr     TXBYTE
         jsr     RXBYTE
         stab    ADRWORD
         jsr     TXBYTE
         jsr     RXBYTE
         stab    ADRWORD+1
         ldx     ADRWORD
         jsr     TXBYTE
         jsr     RXBYTE
         stab    DUMPCNT
         jsr     TXBYTE
         jsr     RXBYTE
         stab    DUMPCNT+1
         jsr     TXBYTE
DUMPLP:  ldab    0,X
         jsr     TXBYTE
         aix     #1
         decw    DUMPCNT
         bne     DUMPLP
         lbra    START
ADRWORD: NOP
         NOP

;-------------------------------------------------------------------------
; PROG_WORD - pulse-program one word at E,X
; In:   X = bank base, E = offset into bank, SRCWORD = data
; Out:  B = 0 success, B != 0 pulse retries exhausted
;
; TI/Intel protocol: $4040 setup, write data, ~10us pulse, $C0C0 verify,
; readback compare. Up to 26 pulses per TMS28F010A datasheet.
;-------------------------------------------------------------------------
PROG_WORD:
         ldab    #$1A
         stab    PULSES
PW_PULS: ldd     #$4040
         std     E,X
         ldd     SRCWORD
         std     E,X
         ldd     #$0010
         jsr     DELAY
         ldd     #$C0C0
         std     E,X
         ldd     E,X
         cpd     SRCWORD
         beq     PW_OK
         decw    PULSES
         bne     PW_PULS
         ldab    #$01
         rts
PW_OK:   clrb
         rts
SRCWORD: NOP
         NOP
PULSES:  NOP
         NOP

;-------------------------------------------------------------------------
; CMD_20 - erase whole flash chip
;
; Phase 1: pre-zero every word via PROG_WORD
; Phase 2: $2020 setup + $2020 confirm (bulk erase)
; Phase 3: $A0A0 verify pulses until all cells read $FFFF (max 3000)
;-------------------------------------------------------------------------
CMD_20:  ldab    #$21
         jsr     TXBYTE

         ; Phase 1: walk chip programming $0000 at each word
         clrd
         std     SRCWORD
         ldab    #4
         tbxk
         ldx     #0
         clre

PZ_LOOP: jsr     PROG_WORD
         tstb
         lbne    ER_FAIL
         adde    #2              ; advance offset; E=0 indicates 64K wrap
         bne     PZ_LOOP
         txkb                    ; bump bank
         addb    #1
         tbxk
         cmpb    #8              ; XK=8 means past $80000 (chip end)
         blt     PZ_LOOP

         ; Phase 2: bulk erase
         clre
         ldab    #4
         tbxk
         ldx     #0
         ldd     #$2020
         std     0,X             ; erase setup
         ldd     #$2020
         std     0,X             ; erase confirm

         ; Phase 3: verify all $FFFF with shared pulse budget
         ldd     #$0BB8
         std     CNTBYTE

VR_LOOP: ldd     #$A0A0
         std     E,X             ; verify pulse
         ldd     E,X
         cpd     #$FFFF
         beq     VR_NEXT
         decw    CNTBYTE
         beq     ER_TMO
         bra     VR_LOOP         ; retry same word

VR_NEXT: adde    #2
         bne     VR_LOOP
         txkb
         addb    #1
         tbxk
         cmpb    #8
         blt     VR_LOOP

         ldab    #$22
         bra     ER_DONE

ER_TMO:  ldab    #$80
ER_FAIL:
ER_DONE: jsr     TXBYTE
         ldab    #4
         tbxk
         ldx     #0
         ldd     #$FFFF          ; force read-array on both chips
         std     0,X
         lbra    START

;-------------------------------------------------------------------------
; CMD_30 - RAM upload
;-------------------------------------------------------------------------
CMD_30:  ldab    #$31
         jsr     TXBYTE
         jsr     RDCOUNT
         jsr     LOADY
         clre
RD_STOR: jsr     RXBYTE
         stab    E,Y
         adde    #1
         cpe     CNTBYTE
         bne     RD_STOR
         clre
         ldab    #$22
         jsr     TXBYTE
         lbra    START
CNTBYTE: NOP
         NOP

RDCOUNT: jsr     RXBYTE
         stab    CNTBYTE
         jsr     TXBYTE
         jsr     RXBYTE
         stab    CNTBYTE+1
         jsr     TXBYTE
         rts

LOADY:   ldab    #0
         tbyk
         ldy     #SETUP
         rts

;-------------------------------------------------------------------------
; CMD_40 - write RAM buffer to flash (TI dual-chip)
;-------------------------------------------------------------------------
CMD_40:  ldab    #$41
         jsr     TXBYTE
         jsr     PGMADDR         ; XK=bank, X=addr, CNTBYTE=count, clre
         jsr     LOADY

WR_LOOP: ldd     E,Y             ; source word
         cpd     #$FFFF
         beq     WR_SKIP
         std     SRCWORD
         jsr     PROG_WORD
         tstb
         bne     WR_ERR
         bra     WR_NEXT

WR_SKIP: ldd     #$C0C0          ; verify
         std     E,X
         ldd     E,X
         cpd     #$FFFF
         bne     WR_ERR          ; erase wasn't clean

WR_NEXT: adde    #2
         cpe     CNTBYTE
         bne     WR_LOOP
         ldab    #$22
         bra     WR_DONE

WR_ERR:  ldab    #$01
WR_DONE: jsr     TXBYTE
         ldd     #$FFFF
         std     0,X             ; read-array on both chips
         lbra    START

PGMADDR: jsr     RXBYTE
         tbxk
         jsr     TXBYTE
         jsr     RXBYTE
         stab    ADRWORD
         jsr     TXBYTE
         jsr     RXBYTE
         stab    ADRWORD+1
         jsr     TXBYTE
         jsr     RDCOUNT
         ldx     ADRWORD
         clre
         rts

;-------------------------------------------------------------------------
; HC11_TX - JTEC HC11K4 hybrid transport
; In:   A = data byte, B = command byte
; Out:  D = response (B = response data byte)
; Preserves: Y, K (XK/YK/ZK), Z
;-------------------------------------------------------------------------
HC11_TX:
         psha                    ; save data byte
         pshb                    ; save command byte
HC11_W:  ldaa    $7A11,Z         ; PORTF
         bita    #$20
         bne     HC11_W          ; wait for HC11K4 ready
         tekb                    ; B = old EK
         tba                     ; A = old EK
         ldab    #2
         tbek                    ; EK = 2 (HC11K4 bank)
         pulb                    ; B = command byte (top of stack)
         stab    $0101           ; write command to $20101
         tab                     ; B = old EK
         tbek                    ; restore EK
         pulb                    ; B = data byte
         clra                    ; D = $00:data
         std     $7D20,Z         ; TR (QSPI TX RAM word 0)
         ldaa    #$1E
         staa    $7D40,Z         ; CR (QSPI command RAM) - 1 word, CONT
         ldd     #0
         std     $7C1C,Z         ; SPCR2 - 1-word queue
         ldd     #$8404
         std     $7C1A,Z         ; SPCR1 - SPE on, start transfer
HC11_CK: ldaa    $7C1F,Z         ; SPSR
         bpl     HC11_CK         ; wait for SPIF (bit 7)
         clra
         staa    $7C1F,Z         ; clear SPSR
         ldd     $7D00,Z         ; RR -> D (B = response data byte)
         rts

;-------------------------------------------------------------------------
; HC11_RDBYTE - read one byte from HC11K4 memory
; In:   D = HC11K4 16-bit address
; Out:  B = byte value
;-------------------------------------------------------------------------
HC11_RDBYTE:
         pshm    E,X
         std     SAVADR
         ldaa    SAVADR
         ldab    #$AF
         jsr     HC11_TX
         ldaa    SAVADR+1
         ldab    #$A0
         jsr     HC11_TX
         ldaa    #0
         ldab    #$A2
         jsr     HC11_TX         ; B has the byte
         pulm    X,E
         rts
SAVADR:  NOP
         NOP

;-------------------------------------------------------------------------
; HC11_WRBYTE - write one byte to HC11K4 memory, verify
; In:   X = HC11K4 16-bit address, A = byte to write
; Out:  B = 0 success, B != 0 mismatch
;-------------------------------------------------------------------------
HC11_WRBYTE:
         pshm    E
         stx     SAVADR
         staa    SAVDAT
         ldaa    SAVADR
         ldab    #$AF
         jsr     HC11_TX
         ldaa    SAVADR+1
         ldab    #$A0
         jsr     HC11_TX
         ldaa    SAVDAT
         ldab    #$A1
         jsr     HC11_TX
         ldaa    #0
         ldab    #$A2
         jsr     HC11_TX         ; B = readback
         cmpb    SAVDAT
         beq     HC11_WROK
         ldab    #$FF
         bra     HC11_WRX
HC11_WROK:
         clrb
HC11_WRX:
         pulm    E
         rts
SAVDAT:  NOP

;-------------------------------------------------------------------------
; CMD_50 - read EEPROM block via HC11K4
;-------------------------------------------------------------------------
CMD_50:  ldab    #$51
         jsr     TXBYTE
         jsr     RXBYTE
         stab    ADRWORD
         jsr     TXBYTE
         jsr     RXBYTE
         stab    ADRWORD+1
         jsr     TXBYTE
         jsr     RDCOUNT
         ldd     ADRWORD
         cpd     #$0280
         lbcc    EE_OFF
         addd    CNTBYTE
         cpd     #$0280
         lbhi    EE_CNT
         ldd     CNTBYTE
         lbeq    EE_CNT
         ldd     ADRWORD
         addd    #$0D80
         std     ADRWORD
         clre

RD_EE_LP:
         ldd     ADRWORD
         jsr     HC11_RDBYTE
         jsr     TXBYTE
         ldd     ADRWORD
         addd    #1
         std     ADRWORD
         adde    #1
         cpe     CNTBYTE
         blt     RD_EE_LP
         lbra    START

;-------------------------------------------------------------------------
; CMD_55 - write EEPROM block via HC11K4
;-------------------------------------------------------------------------
CMD_55:  ldab    #$56
         jsr     TXBYTE
         jsr     RXBYTE
         stab    ADRWORD
         jsr     TXBYTE
         jsr     RXBYTE
         stab    ADRWORD+1
         jsr     TXBYTE
         jsr     RDCOUNT
         ldd     ADRWORD
         cpd     #$0280
         lbcc    EE_OFF
         addd    CNTBYTE
         cpd     #$0280
         lbhi    EE_CNT
         ldd     CNTBYTE
         lbeq    EE_CNT
         ldd     ADRWORD
         addd    #$0D80
         std     ADRWORD
         clre

WR_EE_LP:
         jsr     RXBYTE
         jsr     TXBYTE
         pshb                    ; save byte (ldd next will clobber B)
         ldd     ADRWORD
         xgdx                    ; X = HC11K4 address
         pula                    ; A = byte (originally in B)
         jsr     HC11_WRBYTE
         cmpb    #0
         lbne    EE_WRERR
         ldd     ADRWORD
         addd    #1
         std     ADRWORD
         adde    #1
         cpe     CNTBYTE
         blt     WR_EE_LP
         ldab    #$22
         jsr     TXBYTE
         lbra    START

EE_OFF:  ldab    #$84
         jsr     TXBYTE
         lbra    START
EE_CNT:  ldab    #$80
         jsr     TXBYTE
         lbra    START
EE_WRERR:
         ldab    #$01
         jsr     TXBYTE
         lbra    START

;=========================================================================
; SETUP - runs once, then overwritable by CMD_30
;=========================================================================
SETUP:   orp     #$00E0
         ldab    #$0F
         tbzk
         ldz     #$8000
         ldab    #$00
         tbsk
         lds     #$07F6          ; 2KB default
         ldab    $7A02,Z         ; SIMTR
         cmpb    #$83
         beq     SU_SS
         lds     #$0FF6          ; 4KB part
SU_SS:   clrb
         tbek
         tbyk
         ldab    #$04
         tbxk
         ldx     #$8000

         ; SIM / SYPCR
         ldd     #$0148
         std     $7A00,Z         ; SIMCR
         bclr    $7A21,Z,#$80    ; SYPCR clear SWE

         ; CSOR1 = $5130 (CS1 -> high-byte chip)
         lde     #$5130
         ste     $7A52,Z
         ; CSOR2 = $3130 (CS2 -> low-byte chip)
         lde     #$3130
         ste     $7A56,Z
         ; CSBAR1 = CSBAR2 = $0405 (256KB at $40000)
         lde     #$0405
         ste     $7A50,Z         ; CSBAR1
         ste     $7A54,Z         ; CSBAR2
         ste     $7A74,Z         ; CSBAR10
         lde     #$6930
         ste     $7A76,Z         ; CSOR10
         ; CSBAR5 = $0200, CSOR5 = $3070 (HC11K4 window at $20000)
         lde     #$0200
         ste     $7A60,Z         ; CSBAR5
         lde     #$3070
         ste     $7A62,Z         ; CSOR5

         ; PORTQS / DDRQS / PQSPAR for QSPI+GPIO
         ldaa    #$7C
         staa    $7C15,Z         ; PORTQS
         ldaa    #$1E
         staa    $7C17,Z         ; DDRQS
         ldaa    #$1F
         staa    $7C16,Z         ; PQSPAR

         jsr     HC11_INIT

         ldab    #$22
         jsr     TXBYTE
         lbra    START

;-------------------------------------------------------------------------
; HC11_INIT - upload bytecode to HC11K4 and run it at $0000
;
; JTEC uploads byte-by-byte via cmd $10 (vs JTEC+ which uploads words).
; Then issues cmd $11 with A=0 to jump to $0000.
;-------------------------------------------------------------------------
HC11_INIT:
         clrb
         tbyk
         ldy     #HC11_BOOT_SZ
         lde     0,Y             ; E = $00C4 (196)
         aiy     #2

HC11_UP: pshm    E
         ldab    0,Y             ; B = next byte
         tba                     ; A = byte (data)
         ldab    #$10            ; cmd: upload byte
         jsr     HC11_TX
         pulm    E
         aiy     #1
         sube    #1
         bne     HC11_UP

         ldaa    #0              ; addr = 0
         ldab    #$11            ; cmd: run at addr
         jsr     HC11_TX
         rts

;-------------------------------------------------------------------------
; HC11K4 firmware bytecode (lifted from JTEC_Read_PN.asm)
; Declared as 196 bytes; actual content is 194 bytes plus 2 padding
; bytes (the original worker reads 2 bytes of RAM garbage past the end;
; we make that deterministic).
;-------------------------------------------------------------------------
HC11_BOOT_SZ:
         fdb     $00C4
HC11_BOOT:
         fcb     $8D,$45,$81,$AF,$26,$1E,$F7,$01,$53,$53,$8D,$22,$81,$A0,$26,$14
         fcb     $F7,$01,$54,$8D,$13,$8D,$17,$81,$A1,$26,$09,$F7,$01,$55,$8D,$35
         fcb     $8D,$06,$20,$00,$8D,$0D,$20,$D8,$FE,$01,$53,$E6,$00,$39,$8D,$03
         fcb     $8D,$15,$39,$F7,$00,$2A,$F6,$00,$82,$C4,$FD,$F7,$00,$04,$CA,$02
         fcb     $F7,$00,$04,$F7,$00,$82,$39,$8D,$6F,$B6,$00,$29,$2A,$F9,$F6,$00
         fcb     $2A,$B6,$00,$06,$39,$86,$03,$B7,$01,$52,$8D,$5C,$F6,$01,$55,$FE
         fcb     $01,$53,$8D,$13,$F6,$01,$55,$E1,$00,$27,$09,$7A,$01,$52,$26,$EA
         fcb     $C6,$01,$20,$02,$C6,$22,$39,$37,$A6,$00,$81,$FF,$27,$15,$86,$16
         fcb     $B7,$00,$3B,$A7,$00,$8A,$03,$B7,$00,$3B,$18,$CE,$00,$14,$8D,$1E
         fcb     $7F,$00,$3B,$33,$C1,$FF,$27,$15,$86,$02,$B7,$00,$3B,$E7,$00,$C6
         fcb     $03,$F7,$00,$3B,$18,$CE,$00,$14,$8D,$04,$7F,$00,$3B,$39,$C6,$C8
         fcb     $5A,$26,$FD,$18,$09,$26,$F7,$39,$CC,$55,$AA,$B7,$00,$3A,$F7,$00
         fcb     $3A,$39
         fcb     $00,$00         ; deterministic padding (original loops past
                                 ; end of 194-byte BlockData by 2)
