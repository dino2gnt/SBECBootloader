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
;   $30 CNTHI CNTLO <data>               RAM upload         -> $31 echo, $22 done,
;                                        $80 count zero or larger than buffer
;   $40 BANK ADRHI ADRLO CNTHI CNTLO     flash write        -> $41 echo, $22/err
;   $45 BANK ADRHI ADRLO CNTHI CNTLO     memory dump        -> $46 echo, <bytes>
;   $50 OFFHI OFFLO CNTHI CNTLO          EEPROM block read  -> $51 echo, $22/err, <bytes>
;   $55 OFFHI OFFLO CNTHI CNTLO <data>   EEPROM block write -> $56 echo, $22/err,
;                                        <each data byte echoed>, $22/$01

         ORG     $0100
         LBRA    SETUP

;-------------------------------------------------------------------------
; Dispatcher
;
; Every command is acknowledged with command+1, so the ack is sent here
; and the handlers are plain subroutines. Invariants the handlers rely
; on and must keep: YK = 0, EK = 0, ZK:IZ = $F8000.
;-------------------------------------------------------------------------
START:   bsr     RXBYTE
         ldy     #CMDTBL
DSP_LP:  ldaa    0,Y
         beq     START           ; end of table: unknown command, ignore
         cba
         beq     DSP_GO
         aiy     #3
         bra     DSP_LP
DSP_GO:  incb
         bsr     TXBYTE          ; ack = command + 1
         ldy     1,Y
         jsr     0,Y
         bra     START

CMDTBL:  fcb     $10
         fdb     NOOP
         fcb     $20
         fdb     CMD_20
         fcb     $30
         fdb     CMD_30
         fcb     $40
         fdb     CMD_40
         fcb     $45
         fdb     CMD_45
         fcb     $50
         fdb     CMD_50
         fcb     $55
         fdb     CMD_55
         fcb     $00             ; end of table

;-------------------------------------------------------------------------
; SCI primitives
;   RXBYTE  - receive into B (clobbers A)
;   TXBYTE  - send B. Preserves B, clobbers A.
;   RXECHO  - receive into B and echo it
;   RXWORD  - receive two echoed bytes, big-endian, into D
;   DELAY   - D * 0.625us. Returns D = 0.
;-------------------------------------------------------------------------
RXECHO:  bsr     RXBYTE
TXBYTE:  ldaa    $7C0C,Z         ; SCSR hi - TDRE in bit 0
         anda    #$01
         beq     TXBYTE
         stab    $7C0F,Z         ; SCDR lo
         pshb
         ldd     #$0043          ; inter-byte delay (~42us, as the SBEC kernels)
         bsr     DELAY
         pulb
NOOP:    rts

RXBYTE:  ldaa    $7C0D,Z         ; SCSR lo - RDRF / FE
         anda    #$42
         cmpa    #$40            ; RDRF=1, FE=0
         bne     RXBYTE
         ldab    $7C0F,Z
         rts

DELAY:   subd    #$0001
         bne     DELAY
         rts

RXWORD:  bsr     RXECHO
         pshb
         bsr     RXECHO
         pula
         rts

; RDCOUNT - read CNTHI CNTLO into CNTBYTE. Out: D = count, Z set if zero.
RDCOUNT: bsr     RXWORD
         std     CNTBYTE
         rts

; PGMADDR - read BANK ADRHI ADRLO CNTHI CNTLO.
; Out: XK:IX = address, CNTBYTE = count, E = 0
PGMADDR: bsr     RXECHO
         tbxk
         bsr     RXWORD
         xgdx
         bsr     RDCOUNT
         clre
         rts

;-------------------------------------------------------------------------
; CMD_45 - memory dump
; Host: $45 BANK ADRHI ADRLO CNTHI CNTLO   (count 0 = 65536)
;-------------------------------------------------------------------------
CMD_45:  bsr     PGMADDR
DUMPLP:  ldab    0,X
         bsr     TXBYTE
         aix     #1              ; 20-bit add, carries into XK
         decw    CNTBYTE
         bne     DUMPLP
         rts

;-------------------------------------------------------------------------
; CMD_30 - RAM upload into the buffer at SETUP
; Reply: $22 stored, $80 count zero or larger than the buffer. An
; oversized upload is still consumed so the data is not parsed as
; commands.
;-------------------------------------------------------------------------
CMD_30:  bsr     RDCOUNT
         beq     RD_BAD          ; zero count
         ldy     #SETUP
         clre
RD_STOR: bsr     RXBYTE
         cpe     BUFMAX
         bcc     RD_SKIP         ; past end of buffer: swallow, don't store
         stab    E,Y
RD_SKIP: adde    #1
         cpe     CNTBYTE
         bne     RD_STOR
         ldd     BUFMAX
         cpd     CNTBYTE
         bcs     RD_BAD          ; count > buffer
         ldab    #$22
         bra     RD_TX
RD_BAD:  ldab    #$80
RD_TX:   jmp     TXBYTE
CNTBYTE: NOP
         NOP
BUFMAX:  fdb     $07C6-SETUP     ; buffer bytes available (2KB part);
                                 ; SETUP raises it on 4KB parts

;-------------------------------------------------------------------------
; PROG_WORD - pulse-program one word at E,X
; In:   XK:IX = base, E = offset (sign-extended by the CPU, keep < $8000),
;       SRCWORD = data, TMRCNT = Vpp grace budget (see below)
; Out:  B = 0 success, $01 pulse limit exhausted, $80 no Vpp (grace expired)
;
; TMS28F010A algorithm: $40 setup, data (starts the pulse), 10us,
; $C0 program-verify (ends the pulse), 6us, read back and compare.
; Max 25 pulses per datasheet.
;
; Vpp grace: the host switches programming voltage on only after it has
; read the command echo, and this chip has no status register to say
; when it has arrived. Pulses without Vpp do nothing, so until one word
; has been changed by a pulse, "25 pulses exhausted" is taken to mean
; "Vpp not up yet" and the word is retried, bounded by the GPT window
; budget in TMRCNT (TMRSTART at the top of each command, ~31 sec). The
; first word that verifies after pulsing zeroes TMRCNT, and from then on
; the 25-pulse limit is strict.
;
; A word that already reads as the target is not pulsed (as the
; reference erase worker does for $0000) and does not end the grace
; period, since it proves nothing about Vpp.
;-------------------------------------------------------------------------
PROG_WORD:
         clrd
         std     E,X             ; read mode
         ldd     E,X
         cpd     SRCWORD
         beq     PW_SAME
PW_NEW:  ldd     #$0019
         std     PULSES
PW_PULS: ldd     #$4040
         std     E,X
         ldd     SRCWORD
         std     E,X
         ldd     #$0010          ; 10us program pulse
         jsr     DELAY
         ldd     #$C0C0
         std     E,X
         ldd     #$000A          ; 6us verify setup
         jsr     DELAY
         ldd     E,X
         cpd     SRCWORD
         beq     PW_OK
         decw    PULSES
         bne     PW_PULS
         tstw    TMRCNT
         beq     PW_FAIL         ; Vpp known good: real failure
         brclr   $7922,Z,#$10,PW_NEW  ; still in current window
         bsr     TIMEOUT
         decw    TMRCNT
         bne     PW_NEW
         ldab    #$80            ; grace expired, Vpp never arrived
         rts
PW_FAIL: ldab    #$01
         rts
PW_OK:   clrw    TMRCNT          ; a pulse took: Vpp is up
PW_SAME: clrb
         rts
SRCWORD: NOP
         NOP
PULSES:  NOP
         NOP

;-------------------------------------------------------------------------
; GPT helpers. SETUP programs the prescaler (/256, ~65.5 kHz).
;   TMRSTART - load the 31-window Vpp grace budget, open the first window
;   TIMEOUT  - open a new ~1 sec window (OC2F sets when it closes)
;-------------------------------------------------------------------------
TMRSTART:
         ldd     #$001F
         std     TMRCNT
TIMEOUT: ldd     $790A,Z         ; TCNT
         addd    #$F424
         std     $7916,Z         ; TOC2
         bclr    $7922,Z,#$10    ; clear OC2F
         rts
TMRCNT:  NOP
         NOP

; FLBASE - XK:IX = $40000
FLBASE:  ldab    #4
         tbxk
         ldx     #0
         rts

;-------------------------------------------------------------------------
; CMD_40 - write RAM buffer to flash (TI dual-chip)
; Host:  $40 BANK ADRHI ADRLO CNTHI CNTLO
; Reply: $22 success, $01 program failed or a $FFFF word was not erased,
;        $80 programming voltage never arrived
;-------------------------------------------------------------------------
CMD_40:  jsr     PGMADDR         ; XK:IX = address, CNTBYTE = count, E = 0
         ldy     #SETUP
         bsr     TMRSTART        ; Vpp grace budget

WR_LOOP: ldd     E,Y             ; source word
         cpd     #$FFFF
         beq     WR_SKIP
         std     SRCWORD
         jsr     PROG_WORD
         tstb
         bne     FL_END          ; B = $01 or $80
         bra     WR_NEXT

WR_SKIP: clrd                    ; nothing to program: check it is erased
         std     E,X             ; read mode
         ldd     E,X
         cpd     #$FFFF
         bne     WR_ERR          ; erase wasn't clean

WR_NEXT: adde    #2
         cpe     CNTBYTE
         bcs     WR_LOOP         ; unsigned E < count (odd counts terminate)
         ldab    #$22
         bra     FL_END

WR_ERR:  ldab    #$01

; FL_END - common exit for CMD_20/CMD_40. Abort any pending command,
; return both chips to read mode, then send the result byte in B.
; On this chip read is $00 and reset is $FF written twice.
FL_END:  pshb
         bsr     FLBASE
         clrd
         std     0,X
         ldd     #$FFFF
         std     0,X
         std     0,X
         clrd
         std     0,X
         pulb
         jmp     TXBYTE

;-------------------------------------------------------------------------
; CMD_20 - erase whole flash (both chips)
;
; Phase 1: program every word to $0000 via PROG_WORD (which also waits
;          for Vpp, see there)
; Phase 2: erase pulse ($20 setup, $20 confirm, 10 ms), then $A0
;          erase-verify from the current address. On the first word that
;          does not read $FFFF, pulse again and resume verifying there.
;          Shared budget of 3000 pulses.
;
; The address is walked in XK:IX with aix (20-bit carry into XK). E stays
; 0 because E,X offsets are sign-extended.
;
; Reply: $22 success, $01 pre-zero failed, $80 programming voltage never
;        arrived or erase pulse budget exhausted
;-------------------------------------------------------------------------
CMD_20:  jsr     TMRSTART        ; Vpp grace budget
         clrd
         std     SRCWORD
         clre
         bsr     FLBASE
PZ_LOOP: jsr     PROG_WORD
         tstb
         bne     FL_END          ; B = $01 or $80
         aix     #2
         txkb
         cmpb    #8              ; XK=8 means past $7FFFF
         bne     PZ_LOOP

         jsr     FLBASE
         ldd     #$0BB8
         std     CNTBYTE
ER_PULS: ldd     #$2020
         std     0,X             ; erase setup
         std     0,X             ; erase confirm, pulse starts
         ldd     #$3E80          ; 10 ms
         jsr     DELAY
VR_LOOP: ldd     #$A0A0
         std     0,X             ; erase-verify: ends pulse, latches address
         ldd     #$000A          ; 6us
         jsr     DELAY
         ldd     0,X
         cpd     #$FFFF
         beq     VR_NEXT
         decw    CNTBYTE
         bne     ER_PULS
         ldab    #$80
         bra     FL_END

VR_NEXT: aix     #2
         txkb
         cmpb    #8
         bne     VR_LOOP
         ldab    #$22
         jmp     FL_END

;-------------------------------------------------------------------------
; HC11K4 access (hybrid transport)
;
; HC11_SETA - send the address in ADRWORD ($AF hi, $A0 lo)
; HC11_A2   - send $A2; the response is the byte the firmware read after
;             $A0 (or read back after $A1). The SPI response to each
;             transfer arrives during the next one.
; HC11_TX   - one transfer.
;   In:   A = data byte, B = command byte
;   Out:  B = response data byte
;   Preserves: X, Y, E, K
;-------------------------------------------------------------------------
HC11_SETA:
         ldd     ADRWORD
         pshb
         ldab    #$AF
         bsr     HC11_TX
         pula
         ldab    #$A0
         bra     HC11_TX

HC11_A2: clra
         ldab    #$A2
HC11_TX: psha                    ; save data byte
         pshb                    ; save command byte
HC11_W:  ldaa    $7A19,Z         ; PORTF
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
         clrw    $7C1C,Z         ; SPCR2 - 1-word queue
         ldd     #$8404
         std     $7C1A,Z         ; SPCR1 - SPE on, start transfer
HC11_CK: ldaa    $7C1F,Z         ; SPSR
         bpl     HC11_CK         ; wait for SPIF (bit 7)
         clra
         staa    $7C1F,Z         ; clear SPSR
         ldd     $7D00,Z         ; RR -> D (B = response data byte)
         rts

;-------------------------------------------------------------------------
; EE_HDR - read OFFHI OFFLO CNTHI CNTLO for the EEPROM commands, validate,
; and map the offset into HC11K4 space ($0D80 + offset) in ADRWORD.
; Replies with one status byte after the header echo, so the host always
; knows whether data follows: $22 accepted, $84 offset out of range,
; $80 invalid count.
; Out: Z set = accepted. Z clear = rejected.
;-------------------------------------------------------------------------
EE_HDR:  jsr     RXWORD
         std     ADRWORD
         jsr     RDCOUNT
         beq     EE_CNT          ; zero count
         ldd     ADRWORD
         cpd     #$0280
         bcc     EE_OFF
         addd    CNTBYTE
         bcs     EE_CNT          ; wrapped past $FFFF
         cpd     #$0280
         bhi     EE_CNT
         ldd     ADRWORD
         addd    #$0D80
         std     ADRWORD
         ldab    #$22            ; header accepted
         jsr     TXBYTE
         clrb                    ; Z = 1
         rts
EE_CNT:  ldab    #$80
         bra     EE_ERR
EE_OFF:  ldab    #$84
EE_ERR:  jsr     TXBYTE
         tstb                    ; Z = 0
         rts
ADRWORD: NOP
         NOP
SAVDAT:  NOP                     ; +0 data byte being written, +1 write failure flag

;-------------------------------------------------------------------------
; CMD_50 - read EEPROM block via HC11K4
; Host:  $50 OFFHI OFFLO CNTHI CNTLO
; Reply: $22 then COUNT data bytes, or an error byte
;-------------------------------------------------------------------------
CMD_50:  bsr     EE_HDR
         bne     EE_RET
RD_EE_LP:
         jsr     HC11_SETA
         jsr     HC11_A2         ; B = EEPROM byte
         jsr     TXBYTE
         incw    ADRWORD
         decw    CNTBYTE
         bne     RD_EE_LP
EE_RET:  rts

;-------------------------------------------------------------------------
; CMD_55 - write EEPROM block via HC11K4
; Host:  $55 OFFHI OFFLO CNTHI CNTLO <data>
; Reply: an error byte, or $22, then each data byte is echoed as it is
;        received, then $22 success / $01 at least one byte failed verify
;
; The host must wait for each echo before sending the next byte: the
; kernel is not listening while the HC11K4 programs a byte. A failed
; byte does not abort the command; all COUNT bytes are still consumed,
; so the rest of the data is never parsed as commands.
;-------------------------------------------------------------------------
CMD_55:  bsr     EE_HDR
         bne     EE_RET
         clr     SAVDAT+1        ; no failures yet
WR_EE_LP:
         jsr     RXECHO
         stab    SAVDAT
         jsr     HC11_SETA
         ldaa    SAVDAT
         ldab    #$A1            ; write byte
         jsr     HC11_TX
         jsr     HC11_A2         ; B = readback
         cmpb    SAVDAT
         beq     WR_EE_OK
         ldab    #$01
         stab    SAVDAT+1        ; remember the failure, keep going
WR_EE_OK:
         incw    ADRWORD
         decw    CNTBYTE
         bne     WR_EE_LP
         ldab    #$22
         tst     SAVDAT+1
         beq     EE_TX
         ldab    #$01
EE_TX:   jmp     TXBYTE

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
         clrb
         tbek
         tbyk
         ldab    $7A02,Z         ; SIMTR
         cmpb    #$83
         beq     SU_SS
         lds     #$0FF6          ; 4KB part
         ldd     #$0FC6-SETUP
         std     BUFMAX
SU_SS:   ldab    #$04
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

         ; GPT: no output actions, /256 prescaler for the Vpp grace timer
         clr     $791E,Z         ; TCTL1
         ldab    #6
         stab    $7921,Z         ; TMSK2

         bsr     HC11_INIT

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
; HC11K4 firmware bytecode (lifted from Daniel)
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
