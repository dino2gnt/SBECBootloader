; bootloader-jtecplus.asm
;
; SBECBootloader extension (https://github.com/dino2gnt/SBECBootloader)
; Copyright (C) 2022-2025, Dino Yancey
;
; PCM: JTEC+
; MCU: 68HC16Z
; Flash: ST M28F220 (256KB, CSM protocol) at $40000-$5FFFF
;   Sectors: $40000 (16KB boot), $44000 (8KB), $46000 (8KB),
;            $48000 (96KB), $60000 (128KB)
; EEPROM: 640 bytes, accessed via 68HC11K4 co-processor at $20000
;
; Host-facing commands:
;   $10                                  alive check        -> $11
;   $20                                  erase all sectors  -> $21 echo, $22/err
;   $30 CNTHI CNTLO <data>               RAM upload         -> $31 echo, $22 done
;   $40 BANK ADRHI ADRLO CNTHI CNTLO     flash write        -> $41 echo, $22/err
;   $45 BANK ADRHI ADRLO CNTHI CNTLO     memory dump        -> $46 echo, <bytes>
;   $50 OFFHI OFFLO CNTHI CNTLO          EEPROM block read  -> $51 echo, <bytes>
;   $55 OFFHI OFFLO CNTHI CNTLO <data>   EEPROM block write -> $56 echo, $22/err
;
; EEPROM error codes: $01 generic, $80 invalid count, $84 offset out of range

         ORG     $0100
         LBRA    SETUP

;-------------------------------------------------------------------------
; Main dispatcher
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

;-------------------------------------------------------------------------
; CMD_10 - alive check
;-------------------------------------------------------------------------
CMD_10:  ldab    #$11
         jsr     TXBYTE
         bra     START

;-------------------------------------------------------------------------
; SCI primitives
;-------------------------------------------------------------------------
TXBYTE:  ldaa    $7C0C,Z        ; SCSR hi - TDRE in bit 0
         anda    #$01
         beq     TXBYTE
         stab    $7C0F,Z        ; SCDR lo
         ldd     #$0190         ; inter-byte delay (~0.25 ms)
         jsr     DELAY
         rts

RXBYTE:  ldaa    $7C0D,Z        ; SCSR lo - RDRF / FE
         anda    #$42
         cmpa    #$40           ; RDRF=1, FE=0
         bne     RXBYTE
         ldab    $7C0F,Z
         rts

DELAY:   subd    #$0001
         bne     DELAY
         rts

;-------------------------------------------------------------------------
; CMD_45 - memory dump
; Host: $45 BANK ADRHI ADRLO CNTHI CNTLO
; Reply: $46, echo each, then COUNT bytes from XK:ADR
;-------------------------------------------------------------------------
CMD_45:  ldab    #$46
         jsr     TXBYTE
         jsr     RXBYTE          ; bank
         tbxk
         jsr     TXBYTE
         jsr     RXBYTE          ; addr hi
         stab    ADRWORD
         jsr     TXBYTE
         jsr     RXBYTE          ; addr lo
         stab    ADRWORD+1
         ldx     ADRWORD
         jsr     TXBYTE
         jsr     RXBYTE          ; count hi
         stab    DUMPCNT
         jsr     TXBYTE
         jsr     RXBYTE          ; count lo
         stab    DUMPCNT+1
         jsr     TXBYTE
DUMPLP:  ldab    0,X
         jsr     TXBYTE
         aix     #1
         decw    DUMPCNT
         bne     DUMPLP
         lbra    START
ADRWORD: NOP                    ; in-line scratch (address word)
         NOP
DUMPCNT: NOP                    ; in-line storage for dump counter
         NOP

;-------------------------------------------------------------------------
; CMD_20 - erase all 5 flash sectors
;
; M28F220 boot-bottom sector layout:
;   $40000  16KB boot     | $44000   8KB param  | $46000   8KB param
;   $48000  96KB main     | $60000  128KB main
;
; Host:  $20
; Reply: $21 echo, then $22 success or status-byte error from first
;        sector that failed (with $80 forced on for guaranteed non-zero).
;
; Iterates SECTBL: each entry is [bank, addrHi, addrLo]; a zero bank
; terminates. Each sector is GPT-bounded (~31 second cap).
;-------------------------------------------------------------------------
CMD_20:  ldab    #$21
         jsr     TXBYTE
         clrb
         tbyk
         ldy     #SECTBL

ER_NEXT: ldab    0,Y             ; bank
         beq     ER_DONE         ; sentinel = end of table
         tbxk
         ldd     1,Y
         xgdx                    ; IX = sector address
         jsr     ER_ONE
         tstb
         bne     ER_FAIL
         aiy     #3
         bra     ER_NEXT

ER_DONE: ldab    #$22
         jsr     TXBYTE
         lbra    START

ER_FAIL: jsr     TXBYTE          ; B already has error status
         lbra    START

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
;-------------------------------------------------------------------------
ER_ONE:  jsr     CLRSTAT
         jsr     ERASE           ; issue $20, $D0
         jsr     INITGPT
         jsr     TIMEOUT         ; ~1 sec window
         ldd     #$001F          ; up to 31 windows (~31 sec total)
         std     CNTBYTE

ER_POLL: jsr     RD_STAT
         andd    #$80
         bne     ER_RDY
         brclr   $7922,Z,#$10,ER_POLL  ; still in current window
         jsr     TIMEOUT
         decw    CNTBYTE
         bne     ER_POLL
         ; window budget exhausted
         jsr     RD_STAT
         orab    #$80            ; force non-zero
         jsr     RDARRAY
         rts

ER_RDY:  jsr     RD_STAT
         andd    #$78
         beq     ER_OK
         orab    #$80            ; non-zero error code
         jsr     RDARRAY
         rts

ER_OK:   jsr     RDARRAY
         clrb
         rts

;-------------------------------------------------------------------------
; CSM helpers
;-------------------------------------------------------------------------
RD_STAT: ldd     #$70
         std     0,X
         ldd     0,X
         rts

CLRSTAT: ldd     #$50
         std     0,X
         rts

ERASE:   ldd     #$20
         std     0,X
         ldd     #$D0
         std     0,X
         rts

RDARRAY: ldd     #$FF
         std     E,X
         rts

;-------------------------------------------------------------------------
; GPT helpers
;-------------------------------------------------------------------------
TIMEOUT: ldd     $790A,Z         ; TCNT
         addd    #$F424
         std     $7916,Z         ; TOC2
         bclr    $7922,Z,#$10    ; clear OC2F
         rts

INITGPT: clr     $791E,Z         ; TCTL1
         ldab    #6              ; 256 prescaler
         stab    $7921,Z         ; TMSK2
         rts

;-------------------------------------------------------------------------
; CMD_30 - RAM upload (overwrites SETUP region)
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
; CMD_40 - write RAM buffer to flash (CSM, with GPT timeout)
;-------------------------------------------------------------------------
CMD_40:  ldab    #$41
         jsr     TXBYTE
         jsr     PGMADDR
         jsr     LOADY
         jsr     CLRSTAT

WR_LOOP: jsr     INITGPT
         jsr     TIMEOUT
         ldd     #$001F          ; ~31 sec total budget per word
         std     RETRIES

WR_POLL: brclr   $7922,Z,#$10,WR_RDY
         jsr     TIMEOUT
         jsr     CLRSTAT
         decw    RETRIES
         beq     WR_TMO

WR_RDY:  jsr     RD_STAT
         andd    #$80
         beq     WR_POLL
         ldd     E,Y             ; source word
         cpd     #$FFFF
         beq     WR_EFFS
         ldd     #$40
         std     E,X
         ldd     E,Y
         std     E,X
         jsr     RD_STAT
         andd    #$78
         bne     WR_POLL

WR_NEXT: adde    #2
         cpe     CNTBYTE
         bne     WR_LOOP
         jsr     RDARRAY
         ldab    #$22
         bra     WR_TX

WR_EFFS: jsr     RDARRAY
         ldd     E,X
         subd    E,Y
         bne     WR_ERR
         bra     WR_NEXT

WR_ERR:  jsr     RDARRAY
         ldab    #$01
         bra     WR_TX

WR_TMO:  ldab    #$80
WR_TX:   jsr     TXBYTE
         lbra    START
RETRIES: NOP
         NOP

PGMADDR: jsr     RXBYTE          ; bank
         tbxk
         jsr     TXBYTE
         jsr     RXBYTE          ; addr hi
         stab    ADRWORD
         jsr     TXBYTE
         jsr     RXBYTE          ; addr lo
         stab    ADRWORD+1
         jsr     TXBYTE
         jsr     RDCOUNT
         ldx     ADRWORD
         clre
         rts

;-------------------------------------------------------------------------
; HC11K4 transport (memory-mapped at $20000)
;
; Layout (HC16 view, XK=2):
;   $20000   command byte
;   $2000A   16-bit parameter
;   $20028   response status byte
;   $20029   ready flag (bit 7)
;   $20032   16-bit response data
;
; HC11_TX - issue one HC11K4 command, return status + data.
; In:   IX = 16-bit parameter, B = command byte
; Out:  IX = 16-bit response data, B = response status
; Preserves: Y, K (banks except XK temporarily), Z
;-------------------------------------------------------------------------
HC11_TX:
         pshm    Y,K            ; save Y and all bank regs (XK,YK,ZK,EK)
         pshb                    ; save command byte
         ldab    #2
         tbxk                    ; XK = 2
         tbyk                    ; YK = 2
         xgdx                    ; D = param (was in IX), X = old D garbage
         ldx     #0              ; X -> $20000
         ldy     #$28            ; Y -> $20028
         std     $A,X            ; param  -> $2000A
         pulb                    ; B = command
         stab    0,X             ; command -> $20000
HC11_W:  brclr   1,Y,#$80,HC11_W ; wait for ready bit
         ldab    0,Y             ; B = status
         ldx     $A,Y            ; X = response data (at $20032)
         pulm    K,Y             ; restore banks (XK back to caller's) and Y
         rts

;-------------------------------------------------------------------------
; HC11_RDBYTE - read one byte from HC11K4 memory
; In:   D = HC11K4 16-bit address
; Out:  B = byte value (high byte of D preserved? No - clobbered)
;
; Note: HC11K4 firmware places the data byte in the HIGH byte of the
; 16-bit param word at $2000A. So we set up IX with the byte in the
; high half and 0 in the low half before calling HC11_TX.
;-------------------------------------------------------------------------
HC11_RDBYTE:
         pshm    E,X
         std     SAVADR          ; save target address (HB at SAVADR, LB at SAVADR+1)
         ; --- set offset high byte ---
         ldaa    SAVADR          ; A = addr HB (goes in high byte of param)
         clrb                    ; low byte of param = 0
         xgdx                    ; IX = AddrHB:00
         ldab    #$AF            ; cmd: set offset HB
         jsr     HC11_TX
         ; --- set offset low byte ---
         ldaa    SAVADR+1        ; A = addr LB
         clrb
         xgdx                    ; IX = AddrLB:00
         ldab    #$A0            ; cmd: set offset LB
         jsr     HC11_TX
         ; --- read byte ---
         clrd
         xgdx                    ; IX = 0000 (param unused for read)
         ldab    #$A2            ; cmd: read byte
         jsr     HC11_TX
         ; HC11_TX returned: IX = response word (data byte in high byte)
         xgdx                    ; D = response, A = data byte
         tab                     ; B = A (the EEPROM byte)
         pulm    X,E
         rts
SAVADR:  NOP
         NOP

;-------------------------------------------------------------------------
; HC11_WRBYTE - write one byte to HC11K4 memory, verify by readback
; In:   IX = HC11K4 16-bit address, A = byte to write
; Out:  B = 0 success, B != 0 mismatch
;-------------------------------------------------------------------------
HC11_WRBYTE:
         pshm    E
         stx     SAVADR          ; save target address
         staa    SAVDAT          ; save byte to write
         ; --- set offset HB ---
         ldaa    SAVADR
         clrb
         xgdx
         ldab    #$AF
         jsr     HC11_TX
         ; --- set offset LB ---
         ldaa    SAVADR+1
         clrb
         xgdx
         ldab    #$A0
         jsr     HC11_TX
         ; --- write byte (data in high byte of param) ---
         ldaa    SAVDAT
         clrb
         xgdx
         ldab    #$A1
         jsr     HC11_TX
         ; --- read back to verify ---
         clrd
         xgdx
         ldab    #$A2
         jsr     HC11_TX
         xgdx                    ; D = response
         tab                     ; B = high byte = readback value
         cmpb    SAVDAT
         beq     HC11_WROK
         ldab    #$FF            ; mismatch
         bra     HC11_WRX
HC11_WROK:
         clrb                    ; success
HC11_WRX:
         pulm    E
         rts
SAVDAT:  NOP

;-------------------------------------------------------------------------
; CMD_50 - read EEPROM block via HC11K4
;-------------------------------------------------------------------------
CMD_50:  ldab    #$51
         jsr     TXBYTE
         jsr     RXBYTE          ; off hi
         stab    ADRWORD
         jsr     TXBYTE
         jsr     RXBYTE          ; off lo
         stab    ADRWORD+1
         jsr     TXBYTE
         jsr     RDCOUNT
         ; --- validate ---
         ldd     ADRWORD
         cpd     #$0280
         lbcc    EE_OFF
         addd    CNTBYTE
         cpd     #$0280
         lbhi    EE_CNT
         ldd     CNTBYTE
         lbeq    EE_CNT
         ; --- map to HC11K4 space ($0D80 + user offset) ---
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
         jsr     RXBYTE          ; off hi
         stab    ADRWORD
         jsr     TXBYTE
         jsr     RXBYTE          ; off lo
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
         jsr     RXBYTE          ; B = next byte
         jsr     TXBYTE          ; echo it
         tba                     ; A = B (data byte for HC11_WRBYTE)
         ldd     ADRWORD
         xgdx                    ; IX = HC11K4 address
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
; SETUP - runs once at boot, then overwritable by CMD_30 payload.
;
; 1. Set up CCR, banks, stack pointer (with SIMTR-based RAM size detect).
; 2. Configure SIM and chip selects (from JTECPLUS_Bootloader.asm).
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
         ldab    $7A02,Z         ; SIMTR
         cmpb    #$83
         beq     SU_SS
         lds     #$0FF6          ; 4KB part: stack near 4KB end
SU_SS:   clrb
         tbek
         tbyk
         ldab    #$04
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

         ; --- Upload HC11K4 firmware and start it ---
         jsr     HC11_INIT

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

HC11_UP: pshm    E
         ldd     0,Y             ; next word of bytecode
         xgdx                    ; IX = word (param), D = junk
         ldab    #$10            ; cmd: upload word
         jsr     HC11_TX
         pulm    E
         aiy     #2
         sube    #2
         bne     HC11_UP

         ; --- Run at $0095 ---
         ldx     #$0095
         ldab    #$11            ; cmd: run at address
         jsr     HC11_TX
         rts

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
