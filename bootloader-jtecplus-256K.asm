; bootloader-jtecplus-256K.asm
;
; SBECBootloader (https://github.com/dino2gnt/SBECBootloader)
; Copyright (C) 2022, Dino Yancey
;
; MCU: 68HC16Z
; For 256KB Flash chip M28F200 or compatible
;
; A feature-rich monolithic kernel for interacting with
; 60HC16Z based Chrysler JTEC+ (1999+) engine management units.
;
         ORG     $0100
         LBRA    SETUP          ; initialization is at the very end, so it can be run once and overwritten
START:   jsr     RXBYTE
         cmpb    #$10           ; cmd 10 will echo 11 (are you alive?)
         beq     CMD_10
         cmpb    #$20           ; cmd 20 is bank erase
         lbeq    CMD_20
         cmpb    #$30           ; cmd 30 is write flash chunk to mem
         lbeq    CMD_30
         cmpb    #$40           ; cmd 40 is read from mem and write to flash
         lbeq    CMD_40
         cmpb    #$45           ; cmd 45 is bulk memory dump
         lbeq    CMD_45
         cmpb    #$50           ; cmd 50 is read word from EEPROM offset
         lbeq    CMD_50
         cmpb    #$55           ; cmd 55 is write word to EEPROM offset
         lbeq    CMD_55
         bne     START

CMD_10:  ldab    #$11
         jsr     TXBYTE
         beq     START

TXBYTE:  
         LDAA    $7C0C,Z        ; TX function
         ANDA    #$01
         BEQ     TXBYTE
         STAB    $7C0F,Z
         LDD     #$0043         ; this is the TX delay interval
         JSR     DELAY
         RTS
RXBYTE:  
         LDAA    $7C0D,Z        ; RX function
         ANDA    #$42
         CMPA    #$40
         BNE     RXBYTE
         LDAB    $7C0F,Z
         RTS

DELAY:   
         SUBD    #$0001         ; Delay function
         BNE     DELAY
         RTS

RDR_X:   NOP                    ; Reader X byte
;  Command 45 / Memory dump:
CMD_45:  ldab    #$46            ; sequence will be:
                                 ; 0x45 0x07 0xFF 0xBF 0x00 0x40 request
                                 ; 0x46 0x07 0xFF 0xBF 0x00 0x40 response 
                                 ; and should return (in this example) 64 bytes from 0x7FFBF to 0x7FFFF
         jsr     TXBYTE          ; TX 0x46 as 0x45 acknowledge
         jsr     RXBYTE          ; RX
         tbxk                    ; RX Byte0 bank / XK e.g. 0x07
         jsr     TXBYTE          ; echo B0
         jsr     RXBYTE          ; RX Byte1 IX high byte, e.g. 0xFF
         stab    ADRWORD
         jsr     TXBYTE          ; echo B1
         jsr     RXBYTE          ; RX Byte2 IX low , e.g. 0xBF
         stab    ADRWORD+1     
         ldx     ADRWORD         ; X is now XK:FFBF - we go up from here
         jsr     TXBYTE          ; echo B2 
         jsr     RXBYTE          ; RX Byte3 counter high byte, e.g. 0x00
         stab    RDR_X
         jsr     TXBYTE          ; echo B3
         jsr     RXBYTE          ; RX Byte4 counter low byte, e.g. 0x40
         stab    RDR_X+1
         jsr     TXBYTE          ; echo B4
RDRLOOP: ldab    0,X
         jsr     TXBYTE          ; Echo byte at address X
         aix     #$01            ; increment the address counter 
         decw    RDR_X
         bne     RDRLOOP
         lbra    START
ADRWORD: NOP                     ; this is the memory word we pull E from

CMD_20:  ldab    #$21            ; echo 21 for 20 acknowledge
         jsr     TXBYTE
         jsr     RXBYTE          ; read memorybank for xk
         tbxk                    ; B -> XK
         jsr     TXBYTE 
         jsr     RXBYTE          ; read address high byte
         stab    ADRWORD         
         jsr     TXBYTE
         jsr     RXBYTE          ; read address low byte
         stab    ADRWORD+1       ; XK:IX is the address in the flash bank to erase  
         jsr     TXBYTE
         ldx     ADRWORD         ; 0x40000 bank 0
                                 ; 0x44000 bank 1
                                 ; 0x46000 bank 2
                                 ; 0x48000 bank 3
                                 ; 0x60000 bank 4
ERLOOP:  jsr     INITGPT         ; init GPT
         jsr     TIMEOUT         ; set timeout
         ldd     #$1F            ; set retries
         std     CNTBYTE         ; store retries

TMRLOOP: brclr   $7922,Z,#$10,TMRGOOD
         jsr     TIMEOUT         ; Reset timeout until retries=0
         decw    CNTBYTE         ; 256 divider with 15 retries should be over 10 clock seconds?
         beq     ER_TMOUT

TMRGOOD:
         jsr     CLRSTAT
         jsr     ERASE           ; if WSM is ready, send erase commands
         jsr     RD_STAT         ; Fetch status
         andd    #$80            ; check ready bit
         beq     TMRLOOP         ; bit 8 = 0, busy / not ready
         jsr     RD_STAT         ; Fetch status
         andd    #$78            ; Erase suspended / Vpp range error &tc
         bne     TMRLOOP         ; Erase failed, retry
         ldab    #$22            ; no errors, we're good?
         bra     TX_RTN

ER_TMOUT: jsr     RD_STAT        ; return failure status code
TX_RTN:  jsr     TXBYTE          ; B will contain error or success
         jsr     CLRSTAT         ; put us back in read-array
         lbra    START           ; if no match, bail out

RD_STAT: ldd     #$70            ; CMD Read Status Register
         std     0,X
         ldd     0,X             ; Read Status register
         rts                     ; Status register in D

CLRSTAT: ldd     #$50
         std     0,X             ; Clear CSM status register
         rts

ERASE:   ldd     #$20            ; CMD erase
         std     0,X             ; Bank address
         ldd     #$D0            ; CMD erase confirm
         std     0,X
         rts

; Set timeout
TIMEOUT: ldd     $790A,Z         ; Timer Counter Register (TCNT)
         addd    #$0F424
         std     $7916,Z         ; Timer Output Compare Register 2 (TOC2)
         ldab    $7922,Z         ; Timer Flag Register 1 (TFLG1)
         bclr    $7922,Z,#$10
         rts
; Init GPT
INITGPT: clr     $791E,Z         ; Timer Control Register 1 (TCTL1)
         ldab    #6              ; 256 divider
         stab    $7921,Z         ; Timer Mask Register 2 (TMSK2)
         rts
CMD_30:  ldab    #$31            ; request 0x30, 0xFF: upload 255 bytes
         jsr     TXBYTE          ; Send 0x31 acknowledge
         jsr     RDCOUNT         ; broke this out into a sub to reduce size
         jsr     LOADY
         clre                    ; Clear E
RD_STOR: jsr     RXBYTE          ; Read a byte
         stab    E,Y             ; Store it starting at E = 0 and Y = #START
         adde    #1
         cpe     CNTBYTE         ; if E - CNTBYTE == 0
         bne     RD_STOR         ; Not there yet, keep reading
         clre                    ; Clear E
         ldab    #$22
         jsr     TXBYTE          ; Everything's cool
         lbra    START
CNTBYTE: NOP                     ; count of bytes in buffer

RDCOUNT: jsr     RXBYTE          ; tell us how many bytes you're sending
         stab    CNTBYTE         ; size high bye
         jsr     TXBYTE
         jsr     RXBYTE          ; get low byte
         stab    CNTBYTE+1
         jsr     TXBYTE
         rts

CMD_40:  ldab    #$41
         jsr     TXBYTE          ; Send 0x41 acknowledge
         jsr     PGMADDR         ; get the byte count and starting address for write
         jsr     LOADY
         jsr     CLRSTAT

WR_LOOP: jsr     INITGPT         ; init GPT
         jsr     TIMEOUT         ; set timeout
         ldd     #$1F            ; set a lot of retries cuz i'm slow.
         std     ADRWORD         ; store retries
WTMRLOOP: brclr   $7922,Z,#$10,WTMRGOOD
         jsr     TIMEOUT         ; Reset timeout until retries=0
         jsr     CLRSTAT
         decw    ADRWORD         ; 256 divider should be slightly less than a second per retry?
         beq     TMOUTERR        ; Timeout error

WTMRGOOD: jsr     RD_STAT         ; Fetch status
         andd    #$80            ; check ready bit
         beq     WTMRLOOP        ; bit 8 = 0, busy / not ready
         ldd     E,Y             ; Read a memory word stored by command 30
         cpd     #0FFFFh         ; Flash program can only write zeros; an erased flash is all ones (0xFFFF)
         beq     EFFS            ; if it's all 0xFFFF, we don't write it
         ldd     #$40            ; CSM 0x40 program setup command
         std     E,X             ; Send program setup command
         ldd     E,Y             ; load D with saved flash word at Y + value
         std     E,X             ; Write word from Y+count to flash memory at X+count
         jsr     RD_STAT         ; Fetch status
         andd    #$78            ; vpp low & program word errors
         bne     WTMRLOOP        ; Write failed, retry

WRINCLP: adde    #2              ; We're good, move to the next word
         cpe     CNTBYTE         ; if E - $count == 0
         bne     WR_LOOP         ; if it's not zero we still have more to go
         jsr     RDARRAY
         ldab    #$22            ; 22 seems to generally be "success"
         bra     ECHOXIT

EFFS:    jsr     RDARRAY 
         ldd     E,X             ; Read word from flash @ X+count
         subd    E,Y             ; Subtract Memory Effs from Flash Effs
         bne     WR_ERR          ; If one of those wasn't 0xFFFF, we fucked up.
         ldd     E,X             ; Read the word at X+count from flash (again)
         bra     WRINCLP         ; go back into the loop and increment

WR_ERR:  jsr     RDARRAY
         ldab    #1              ; load B with value (error writing flash)
         bra     ECHOXIT

TMOUTERR: ldab    #$80            ; i guess.
ECHOXIT: jsr     TXBYTE
         lbra    START           

RDARRAY: ldd     #0FFh           ; CSM Read Array command
         std     E,X             ; Send CSM Read Array
         rts
         
PGMADDR: jsr     RXBYTE          ; Read BANK byte
         tbxk                    ; XK is now Byte
         jsr     TXBYTE          ; Echo the byte back
         jsr     RXBYTE          ; read a new byte
         stab    ADRWORD         ; Store byte to RAM
         jsr     TXBYTE          ; echo it
         jsr     RXBYTE          ; read the next byte
         stab    ADRWORD+1       ; Store it to RAM
         jsr     TXBYTE          ; echo it
         jsr     RDCOUNT         ;  broke this out into a sub to reduce size
         ldx     ADRWORD         ; XK = Byte0
                                 ; X = Byte1 : Byte2
         clre                    ; E = 0x0
         rts

LOADY:   ldab    #0
         tbyk                    ; YK:IY = 0x00XXX
         ldy     #SETUP          ; Use the memory location for the start of SETUP so we overwrite it
         rts                     

; CMD 50 / 55 read & write EEPROM 
CMD_50:  ldab    #$51
         jsr     TXBYTE          ; echo 51 
         lbra    START           ; TODO

CMD_55:  ldab    #$56
         jsr     TXBYTE          ; echo 56
         lbra    START           ; TODO

; SETUP SECTION - everything past this point is overwritten by CMD30 payload
SETUP:   orp     #$E0            ; set S, MV, H flags in CCR register
         ldab    #$F             ; B = $0F
         tbzk                    ; ZK = B = $F
         ldz     #$8000          ; Z = $8000
         ldab    #0              ; B = 0
         tbsk                    ; SK = B = 0
         lds     #$7F6           ; S = $7F6 = lowest RAM word offset for Stack Pointer
         clrb                    ; B = 0
         tbek                    ; EK = B = 0
         tbyk                    ; YK = B = 0
         ldab    #4              ; B = 4
         tbxk                    ; XK = B = 4
         ldx     #$8000          ; XK:IX = $48000
         ldd     #$148
         std     SIMCR, Z        ; save D to Module Configuration Register
         bclr    SYPCR, Z, #$80  ; clear SWE flag (software watchdog disabled) in System Protection Control Register
         lde     #$7130          ; E = value
         ste     CSOR1, Z        ; store E
         lde     #$405           ; E = value (flash size = 256 kB)
         ste     CSBAR1, Z       ; store E
         ste     CSBAR10, Z      ; store E
         lde     #$6930          ; E = value
         ste     CSOR10, Z       ; store E
         ldd     #$200           ; D = value
         lde     #$7C70          ; E = value
         std     CSBAR0, Z       ; store E
         ste     CSOR0, Z        ; store E
         ldab    #$22            ; bootloader is ready to accept instructions
         jsr     TXBYTE          ; write SCI-bus byte from B (echo)
         jmp     START           ; jump to the command byte reader loop
