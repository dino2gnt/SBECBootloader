; bootloader-jtecplus.asm
;
; SBECBootloader extension (https://github.com/dino2gnt/SBECBootloader)
; Copyright (C) 2022-2025, Dino Yancey
;
; PCM: JTEC+
; MCU: 68HC16Z
; Flash: ST M28F220 (256KB, CSM protocol) at $40000-$7FFFF
;   Sectors: $40000 (16KB boot), $44000 (8KB), $46000 (8KB),
;            $48000 (96KB), $60000 (128KB)
; EEPROM: 640 bytes, accessed via 68HC11K4 co-processor at $20000
;
; Host-facing commands:
;   $10                                  alive check        -> $11
;   $20                                  erase all sectors  -> $21 echo, $22/err
;   $30 CNTHI CNTLO <data>               RAM upload         -> $31 echo, $22 done,
;                                        $80 count zero or larger than buffer
;   $40 BANK ADRHI ADRLO CNTHI CNTLO     flash write        -> $41 echo, $22/err
;   $45 BANK ADRHI ADRLO CNTHI CNTLO     memory dump        -> $46 echo, <bytes>
;   $50 OFFHI OFFLO CNTHI CNTLO          EEPROM block read  -> $51 echo, $22/err, <bytes>
;   $55 OFFHI OFFLO CNTHI CNTLO <data>   EEPROM block write -> $56 echo, $22/err,
;                                        <each data byte echoed>, $22/$01
;
; EEPROM error codes: $01 generic, $80 invalid count, $84 offset out of range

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
; CMD_20 - erase all 5 flash sectors
;
; M28F220 boot-bottom sector layout:
;   $40000  16KB boot     | $44000   8KB param  | $46000   8KB param
;   $48000  96KB main     | $60000  128KB main
;
; Reply: $22 success, or the status byte (bit 7 forced on) of the first
;        sector that failed.
;
; Iterates SECTBL: each entry is [bank, addrHi, addrLo]; a zero bank
; terminates.
;-------------------------------------------------------------------------
CMD_20:  ldy     #SECTBL
ER_NEXT: ldab    0,Y             ; bank
         beq     ER_DONE         ; sentinel = end of table
         tbxk
         ldx     1,Y             ; XK:IX = sector address
         bsr     ER_ONE
         tstb
         bne     ER_FAIL         ; B = error status
         aiy     #3
         bra     ER_NEXT
ER_DONE: ldab    #$22
ER_FAIL: jmp     TXBYTE

SECTBL:  fcb     $04
         fdb     $0000           ; $40000
         fcb     $04
         fdb     $4000           ; $44000
         fcb     $04
         fdb     $6000           ; $46000
         fcb     $04
         fdb     $8000           ; $48000
         fcb     $06
         fdb     $0000           ; $60000
         fcb     $00             ; sentinel

;-------------------------------------------------------------------------
; ER_ONE - erase one CSM sector at XK:IX
; Out:   B = 0 on success, non-zero status byte on failure
;
; The host switches programming voltage on only after it has read the
; command echo, so the first attempt can come back "ready, Vpp low".
; As in the SBEC kernel, clear status and reissue the erase until it
; takes, bounded by 31 GPT windows (~31 sec) per sector.
;-------------------------------------------------------------------------
ER_ONE:  bsr     TMRSTART
ER_ISS:  bsr     CLRSTAT
         ldd     #$20            ; erase setup
         std     0,X
         ldd     #$D0            ; erase confirm
         std     0,X
ER_WAIT: brclr   $7922,Z,#$10,ER_POLL  ; still in current window
         bsr     TIMEOUT
         decw    TMRCNT
         beq     ER_TMO          ; window budget exhausted
ER_POLL: bsr     RD_STAT
         bitb    #$80
         beq     ER_WAIT         ; busy
         bitb    #$78
         bne     ER_ISS          ; ready with error bits: retry
         clrb
         bra     ER_X
ER_TMO:  bsr     RD_STAT
         orab    #$80            ; force non-zero
ER_X:    pshb
         bsr     RDARRAY
         pulb
         rts

;-------------------------------------------------------------------------
; CSM helpers (commands and status are address-independent within the
; chip, so all use 0,X). All clobber D.
;-------------------------------------------------------------------------
RD_STAT: ldd     #$70
         std     0,X
         ldd     0,X
         rts

CLRSTAT: ldd     #$50
         std     0,X
         rts

RDARRAY: ldd     #$FF
         std     0,X
         rts

;-------------------------------------------------------------------------
; GPT helpers. SETUP programs the prescaler (/256, ~65.5 kHz).
;   TMRSTART - load the 31-window budget and open the first window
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

;-------------------------------------------------------------------------
; CMD_40 - write RAM buffer to flash (CSM, with GPT timeout)
; Host:  $40 BANK ADRHI ADRLO CNTHI CNTLO
;
; Per word: clear status, $40 + data, poll status until ready, then check
; error bits. "Ready with error" is expected until the host has switched
; programming voltage on (Vpp-low), so reissue, bounded by 31 GPT windows
; (~31 sec) per word. Each word is then read back in array mode and
; compared, which also covers $FFFF words that are not programmed.
;
; Reply: $22 success, $01 readback mismatch, $80 timeout
;-------------------------------------------------------------------------
CMD_40:  jsr     PGMADDR         ; XK:IX = address, CNTBYTE = count, E = 0
         ldy     #SETUP

WR_LOOP: bsr     TMRSTART
         ldd     E,Y             ; source word
         cpd     #$FFFF
         beq     WR_VFY          ; nothing to program, just verify erased
WR_ISS:  bsr     CLRSTAT
         ldd     #$40            ; program setup
         std     E,X
         ldd     E,Y
         std     E,X
WR_WAIT: brclr   $7922,Z,#$10,WR_POLL  ; still in current window
         bsr     TIMEOUT
         decw    TMRCNT
         beq     WR_TMO
WR_POLL: bsr     RD_STAT
         bitb    #$80
         beq     WR_WAIT         ; busy
         bitb    #$78
         bne     WR_ISS          ; ready with error bits: retry

WR_VFY:  bsr     RDARRAY
         ldd     E,X
         cpd     E,Y
         bne     WR_ERR
         adde    #2
         cpe     CNTBYTE
         bcs     WR_LOOP         ; unsigned E < count (odd counts terminate)
         ldab    #$22
         bra     WR_TX

WR_TMO:  bsr     RDARRAY
         ldab    #$80
         bra     WR_TX
WR_ERR:  ldab    #$01            ; already in read-array mode
WR_TX:   jmp     TXBYTE

;-------------------------------------------------------------------------
; HC11K4 access (memory-mapped mailbox at $20000)
;
; Layout (HC16 view):
;   $20000   command byte
;   $2000A   16-bit parameter (data byte in the high half)
;   $20028   response status byte
;   $20029   ready flag (bit 7)
;   $20032   16-bit response (data byte in the high half)
;
; HC11_SETA - send the address in ADRWORD ($AF hi, $A0 lo).
;             Out: B = byte at that address (the $A0 response)
; HC11_TX   - one command.
;   In:   A = data byte, B = command byte
;   Out:  B = response data byte
;   Preserves: Y, E, K. Clobbers IX.
; HC11_C    - shared tail, entered with Y,K and the command byte pushed
;             and the 16-bit parameter in IX (see HC11_TXW in SETUP).
;-------------------------------------------------------------------------
HC11_SETA:
         ldd     ADRWORD
         pshb
         ldab    #$AF
         bsr     HC11_TX
         pula
         ldab    #$A0
HC11_TX: pshm    Y,K             ; save Y and bank regs
         pshb                    ; save command byte
         clrb
         xgdx                    ; IX = data:00
HC11_C:  ldab    #2
         tbxk                    ; XK = 2
         tbyk                    ; YK = 2
         xgdx                    ; D = parameter
         ldx     #0              ; X -> $20000
         ldy     #$28            ; Y -> $20028
         std     $A,X            ; parameter -> $2000A
         pulb
         stab    0,X             ; command -> $20000
HC11_W:  brclr   1,Y,#$80,HC11_W ; wait for ready bit
         ldd     $A,Y            ; response word at $20032
         tab                     ; B = data byte
         pulm    K,Y             ; restore banks and Y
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
;
; The firmware returns the data byte in the response to $A0. $A2 only
; echoes its parameter, but it is needed to re-arm the firmware's
; $AF/$A0 sequence, so pass the byte through it as the reference does.
;-------------------------------------------------------------------------
CMD_50:  bsr     EE_HDR
         bne     EE_RET
RD_EE_LP:
         jsr     HC11_SETA       ; B = EEPROM byte
         tba
         ldab    #$A2
         jsr     HC11_TX         ; B = same byte echoed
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
;
; The $A1 response carries the firmware's readback of the written byte,
; and $A1 completes the firmware's sequence, so no $A2 follows.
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
         jsr     HC11_TX         ; B = readback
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
; SETUP - runs once at boot, then overwritable by CMD_30 payload.
;
; 1. Set up CCR, banks, stack pointer (with SIMTR-based RAM size detect).
; 2. Configure SIM, chip selects (lifted from Daniel) and GPT.
; 3. Upload HC11K4 firmware bytecode from HC11_BOOT block.
; 4. Tell HC11K4 to execute at $0095.
; 5. Send $22 ready byte and fall into the dispatcher.
;=========================================================================
SETUP:   orp     #$00E0
         ldab    #$0F
         tbzk
         ldz     #$8000          ; ZK:IZ = $0F8000 (control register base)
         ldab    #$00
         tbsk
         lds     #$07F6          ; default: stack near 2KB end
         clrb
         tbek
         tbyk
         ldab    $7A02,Z         ; SIMTR
         cmpb    #$83
         beq     SU_SS
         lds     #$0FF6          ; 4KB part: stack near 4KB end
         ldd     #$0FC6-SETUP
         std     BUFMAX
SU_SS:   ldab    #$04
         tbxk
         ldx     #$8000          ; XK:IX = $48000 (default flash window)

         ; --- SIM / chip selects (JTEC+ bootloader values) ---
         ldd     #$0148
         std     $7A00,Z         ; SIMCR
         bclr    $7A21,Z,#$80    ; clear SWE (disable software watchdog)

         lde     #$7130
         ste     $7A52,Z         ; CSOR1
         lde     #$0405
         ste     $7A50,Z         ; CSBAR1
         ste     $7A74,Z         ; CSBAR10
         lde     #$6930
         ste     $7A76,Z         ; CSOR10
         ldd     #$0200
         lde     #$7C70
         std     $7A4C,Z         ; CSBAR0  -> HC11K4 window at $20000
         ste     $7A4E,Z         ; CSOR0

         ; --- GPT: no output actions, /256 prescaler for the flash timeouts ---
         clr     $791E,Z         ; TCTL1
         ldab    #6
         stab    $7921,Z         ; TMSK2

         ; --- Upload HC11K4 firmware and start it ---
         bsr     HC11_INIT

         ldab    #$22            ; kernel ready
         jsr     TXBYTE
         lbra    START

;-------------------------------------------------------------------------
; HC11_INIT - bring up the HC11K4 co-processor.
;   1. Probe read of $20028 (wakes the HC11K4 / verifies chip-select).
;   2. Upload HC11_BOOT bytecode as 95 16-bit words via cmd $10.
;   3. Cmd $11 with param $0095 jumps to the firmware entry point.
;-------------------------------------------------------------------------
HC11_INIT:
         ; --- Probe read of HC11K4 status area ---
         pshm    K
         ldab    #2
         tbyk                    ; YK = 2 -> $20000 window
         ldy     #$0028
         ldd     0,Y             ; dummy read of $20028 (Setup equivalent)
         pulm    K

         ; --- Upload bytecode ---
         clrb
         tbyk                    ; YK = 0 for BlockData access
         ldy     #HC11_BOOT_SZ
         lde     0,Y             ; E = byte count ($00BE = 190)
         aiy     #2              ; Y -> first data word

HC11_UP: ldx     0,Y             ; IX = next word of bytecode
         ldab    #$10            ; cmd: upload word
         bsr     HC11_TXW        ; preserves E and Y
         aiy     #2
         sube    #2
         bne     HC11_UP

         ; --- Run at $0095 ---
         ldx     #$0095
         ldab    #$11            ; cmd: run at address

; HC11_TXW - send command B with the full 16-bit parameter in IX.
; Only needed here, so it lives in the overwritable region and joins
; the resident transport at HC11_C.
HC11_TXW:
         pshm    Y,K
         pshb
         jmp     HC11_C

;-------------------------------------------------------------------------
; HC11K4 firmware bytecode (lifted from Daniel Laszlo).
;-------------------------------------------------------------------------
HC11_BOOT_SZ:
         fdb     $00BE           ; byte count = 190
HC11_BOOT:
         fcb     $8D,$3B,$81,$AF,$26,$1E,$F7,$01,$58,$53,$8D,$22,$81,$A0,$26,$14
         fcb     $F7,$01,$59,$8D,$13,$8D,$17,$81,$A1,$26,$09,$F7,$01,$5A,$8D,$2B
         fcb     $8D,$06,$20,$00,$8D,$0D,$20,$D8,$FE,$01,$58,$E6,$00,$39,$8D,$03
         fcb     $8D,$0B,$39,$F7,$10,$32,$B6,$10,$00,$B7,$10,$28,$39,$8D,$73,$B6
         fcb     $10,$01,$2A,$F9,$F6,$10,$0A,$B6,$10,$00,$39,$86,$03,$B7,$01,$57
         fcb     $8D,$60,$F6,$01,$5A,$FE,$01,$58,$8D,$13,$F6,$01,$5A,$E1,$00,$27
         fcb     $09,$7A,$01,$57,$26,$EA,$C6,$01,$20,$02,$C6,$22,$39,$E1,$00,$27
         fcb     $36,$37,$A6,$00,$81,$FF,$27,$15,$86,$16,$B7,$00,$3B,$A7,$00,$8A
         fcb     $03,$B7,$00,$3B,$18,$CE,$00,$14,$8D,$1E,$7F,$00,$3B,$33,$C1,$FF
         fcb     $27,$15,$86,$02,$B7,$00,$3B,$E7,$00,$C6,$03,$F7,$00,$3B,$18,$CE
         fcb     $00,$14,$8D,$04,$7F,$00,$3B,$39,$C6,$C8,$5A,$26,$FD,$18,$09,$26
         fcb     $F7,$39,$CC,$55,$AA,$B7,$00,$3A,$F7,$00,$3A,$39
         fcb     $00,$00
