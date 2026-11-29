# Experimental SBEC3 reflashing kernels
---------
I use this script with the embedded reflash kernels and a [CP2102](https://www.amazon.com/gp/product/B07R3388DW) connected to ground, SCI TX (pin 6 in the OBD2 connector) and SCI RX (pin 25 in the 12-pin diag connector next to the OBD2 connector).  +20V programming voltage is supplied by a 24V PoE adapter I had laying around, turned down to 20V with a [buck converter](https://www.amazon.com/dp/B07VVXF7YX) and switched on and off via the CP2102's RTS output and a cheapy mechanical [relay board](https://www.amazon.com/gp/product/B08C71QL65).  For the 2GNT (and probably Avenger, Sebring, Neon, Cloud cars) there is an [annotated excerpt from the FSM](https://github.com/dino2gnt/SBECBootLoader/blob/master/connections.png) illustrating these connections.  I run everything in Linux. It probably won't work under Windows (and I don't care).

If you connect directly to the ECU on a bench, the pins you need are:

 * Pin 10: Ground
 * Pin 20: Switched 12V+ (Run)
 * Pin 46: Constant 12V+ (Battery)
 * Pin 47: Ground
 * Pin 65: SCI TX
 * Pin 75: SCI RX

In my experience, these connections are universal across the entire SBEC3 family.  If you know of one that is different, please let me know.

12V+ power is supplied by a 12V wall-wart from the box of random power supplies and cables in the back of the closet (you know the box I mean).

For the CP2102:

 * Pin TX connects to Normally Open (NO) on the relay board
 * Pin RX connects to Pin 65 on the ECU (SCI TX)
 * Pin RTS connects to IN on the relay board
 * Pin 5V+ connects to DC+ on the relay board
 * Pin GND to DC- on the relay board
 * Connect the other ground pin to a common ground shared by the ECU power supply

On the relay board:

 * Connect 20V+ to Normally Closed (NC)

The ecuwriter script toggles the CP2102's RTS pin in order to switch the 20V+ programming voltage on and off.

NB: Different Linux kernel versions may have different defaults for the cp2102; I have had RTS default to high in some environments, and others default to RTS low.  Be aware you may need to swap the connections on NC and NO depending on what your system does with the UART.

## Commands
---------

### Erase:
---------
  * Request: ````20 0X XX XX````
     * 0X XX XX can be any 20 bit address inside the target bank, e.g. Bank 0 is ````04 00 00````
  * Response: ````21 0X XX XX````
     * After the response, we enter a timer-loop that counts down approximately 15 seconds, attempting the block-erase command each iteration until time runs out or it succeeds.  SCI RX must be +20V for the delete to succeed.
    * Success: ````22````
    * Failure: The content of the flash chip's Command State Register containing error bit values

#### Bank base addresses for M28F200 (256KB) and compatible flash chips:
---------
   * Bank 0: ````0x40000```` (16K)
   * Bank 1: ````0x44000```` (8k)
   * Bank 2: ````0x46000```` (8K)
   * Bank 3: ````0x48000```` (96K)
   * Bank 4: ````0x60000```` (128K)
  
#### Bank addresses for TMS28F210 (128KB) and compatible flash chips:
---------
   * Bank 0: ````0x40000```` (128K)
   * These chips should be byte-addressable and do not require  (or provide) per-bank erasure capabilities
   * The erase always starts from address `0x40000`

#### JTEC and JTEC+:
---------
   * Request: ````20```` with no address. The kernel always erases the entire flash.
   * Response: ````21````, then ````22```` on success or an error byte.

`ecuwriter.py --erase` always erases the entire flash: it sends one request per bank on a 256KB SBEC3, and a single request on the others.

### Write:
---------

#### Write to buffer:
  * Request: ````30 0Y YY````
    * `YY YY` is the count of bytes to write to RAM buffer, zero indexed, ````0x0000```` to ````0xFFFF````. Writes from Command 30 populate a RAM buffer starting at the end of functional code (the `#SETUP` marker in the assembly).
    * Response: ````31 YY YY````
       * Follow the response with ````0xYYYY```` bytes of data to be written to RAM buffer
       * Bytes are not echoed
       * SCI RX does NOT have to be +20V
   * Success: ````22```` is echoed when YYYY bytes have been received.
   * **Note**: The RAM buffer size is limited to the amount of available RAM, see below.
##### Kernel size versus buffer RAM:

The kernel loads at ````0x00100```` and the write buffer starts where its one-time setup code begins, so a smaller kernel leaves a larger buffer. The stack sits at the top of RAM (````0x007F6```` with 2KB, ````0x00FF6```` with 4KB). The largest value that fits is the upper limit for `ecuwriter.py`'s `--writebuffer` option:

| Kernel image | ECU | Resident kernel (bytes) | Buffer starts at | Max `--writebuffer`, 2KB RAM | Max `--writebuffer`, 4KB RAM | Limit enforced by kernel |
|---|---|---|---|---|---|---|
| `bootloader-128K.bin` | SBEC3, 128KB flash | 922 | ````0x0049A```` | 812 | 2860 | No |
| `bootloader-256K.bin` | SBEC3, 256KB flash | 908 | ````0x0048C```` | 826 | 2874 | No |
| `bootloader-jtec.bin` | JTEC | 818 | ````0x00432```` | 916 | 2964 | Yes, replies ````80```` |
| `bootloader-jtecplus.bin` | JTEC+ | 682 | ````0x003AA```` | 1052 | 3072 | Yes, replies ````80```` |

   * The maximums leave 48 bytes below the initial stack pointer for the stack.
   * `--writebuffer` defaults to 2048, which only fits an ECU with 4KB of RAM. On a 2KB ECU, pass a value at or below the 2KB column, e.g. `--writebuffer 768`.
   * `ecuwriter.py` rounds odd values up to a whole word and refuses anything above 3072. The JTEC+ kernel itself has room for 3100 bytes with 4KB.
   * The SBEC3 kernels do not check the count, so a value above these limits overwrites the stack. The JTEC and JTEC+ kernels still consume an oversized upload, store nothing past the buffer, and reply ````80```` in place of ````22````.
   * A larger buffer means fewer stage/program round trips: a 256KB image takes 342 blocks at 768 bytes and 128 blocks at 2048 bytes.

#### Write to flash:
   * Request: ````40 0X XX XX 0Y YY````
       * 0X XX XX is the starting address in flash memory for the write
       * YYYY is the count of bytes to write from the RAM buffer to flash and should match the YYYY used to stage data to RAM.
   * Response: ````41 0X XX XX YY YY````
      * After sending the response, we enter a timer-loop that counts down approximately 15 seconds, attempting a write each iteration until time runs out or it succeeds. SCI RX must be +20V for the write to succeed.
   * Success: ````22```` is echoed when YY bytes have been successfully written to flash memory
   * Failure:
      * Write error: ````0x01````
      * Timeout: ````0x80````
* **Note**:The expectation is a pattern of ````30 0Y YY <bytes>```` to stage data to RAM, followed by a ````40 0X XX XX 0Y YY```` and a switch to +20V on SCI RX (switched off on 22/success) to write staged data to flash, followed by another 30, then 40, etc, etc.

### Bulk Read:
---------
   * Request: ````45 0X XX XX YY YY````
       * 0X XX XX is a 20 bit address start address for the read
       * YY YY is a 16 bit count of bytes to return
   * Response: ````46 0X XX XX YY YY````
       * Response will be followed by ````YY YY```` count of bytes starting from ````0X XX XX````
   * Success: ````22````
   * **Note**: Too large of a ````YY YY```` value can cause unexpected problems on your receiving device.  Be cautious with large values. 00 40 (64 bytes) is generally safe.

### EEPROM read:
---------
   * Request: ````50 0X XX````
      * 0X XX represents an EEPROM offset.  For example, the ECU part number is offset 0x01F0 to 0x01F2
   * Response: ````51 0X XX YY YY````
      * This command works in full word widths (16 bits) and thus always returns two bytes `YY YY`.
   * Failure:
      * ````51 0X XX 01```` if the EEPROM read fails.

### EEPROM write:
---------
   * Request: ````55 0X XX YY YY````
      * 0X XX represents an EEPROM offset.
      * YY YY is the 16 bit word to write starting at offset 0X XX
      * SCI RX does _not_ have to be +20V.
   * Response: ````56 0X XX YY YY YY YY````
      * The complete command is echoed with a 56 acknowledge, with the addition of the contents of the EEPROM offset after writing.
      * No error checking is done with these values in the reflash kernel. If they don't match, the write did not succeed.
   * Failure:
      * ````56 0X XX YY YY 01```` if the EEPROM write fails. (probably?)

### JTEC and JTEC+ EEPROM read and write:
---------
The JTEC and JTEC+ kernels use block commands in place of the word-at-a-time commands above. The EEPROM is 640 bytes, offsets ````0x0000```` to ````0x027F````.

   * Read request: ````50 XX XX YY YY````
      * XX XX is the EEPROM offset, YY YY is the count of bytes to read.
   * Read response: ````51 XX XX YY YY````, then one status byte:
      * ````22````: accepted, followed by YY YY bytes of EEPROM data
      * ````84````: offset out of range
      * ````80````: invalid count (zero, or runs past the end of the EEPROM)
   * Write request: ````55 XX XX YY YY````
   * Write response: ````56 XX XX YY YY````, then the same status byte as for a read.
      * After ````22````, send the YY YY data bytes **one at a time**, waiting for each byte to be echoed before sending the next. The kernel is not listening while a byte is being programmed.
      * After the last byte: ````22```` if every byte read back correctly, ````01```` if at least one did not. A failed byte does not abort the command; all YY YY bytes are always consumed.
      * SCI RX does _not_ have to be +20V.

`ecuwriter.py --read-eeprom FILE` dumps all 640 bytes. `--write-eeprom FILE` saves the current contents to `eeprom-backup-<date>-<time>.bin`, writes only the bytes that differ, and reads everything back to verify. The part number and VIN offsets are not known for these ECUs, so the `--read-partnum`, `--write-partnum`, `--read-vin` and `--write-vin` options are SBEC3 only.

# ECUWriter script
---------
Shows off the basic functions of the reflash kernel. I'm not fluent in Python, so be warned. Requires argparse, signal, time, and pyserial.
```
$ ./ecuwriter.py --help
usage: ecuwriter.py [-h] [--device SERIALDEVICE] [--baud BAUD] [--ecu {sbec3-128,sbec3-256,jtec,jtecplus}] [--bootloader BOOTLOADER] [--skip-bootstrap] [--write BINFILE] [--writebuffer BUFFERSIZE]
                    [--read DUMPFILE] [--read-partnum] [--write-partnum] [--read-vin] [--write-vin] [--read-eeprom REEPROM] [--write-eeprom WEEPROM] [--erase] [--read-serial READSERIAL]
                    [--send-serial SENDSERIAL] [--invert-rts] [--debug]

A basic ECU reader & writer for the SBEC3, JTEC and JTEC+

options:
  -h, --help            show this help message and exit
  --device, -d SERIALDEVICE
                        The serial device to use (default: /dev/ttyUSB0)
  --baud, -b BAUD       Connection baud rate (default: 62500)
  --ecu, -e {sbec3-128,sbec3-256,jtec,jtecplus}
                        ECU type. MOST early (-97) SBEC3 ECUs are 128K, most late (98-) are 256K (default: sbec3-256)
  --bootloader, -l BOOTLOADER
                        Bootloader image to use (default: the reflash kernel for the selected --ecu)
  --skip-bootstrap, -s  If the ECU is already in bootstrap with a running bootloader, use this to skip handshake and upload (default: False)
  --write, -w BINFILE   The path and filename of the binary file to write to the ECU
  --writebuffer, -u BUFFERSIZE
                        The amount of ECU RAM to use for write buffer. (default: 2048)
  --read, -r DUMPFILE   Read the ECU flash and store it as DUMPFILE
  --read-partnum, -p    Read and print the part number stored in the ECU EEPROM
  --write-partnum, -n   Write a part number stored to the ECU EEPROM
  --read-vin, -v        Read and print the VIN stored in the ECU EEPROM
  --write-vin, -i       Write a VIN to the ECU EEPROM
  --read-eeprom REEPROM
                        Read the entire EEPROM and store it as REEPROM (JTEC and JTEC+ only)
  --write-eeprom WEEPROM
                        Write the EEPROM image WEEPROM to the ECU, changed bytes only. The current contents are backed up first (JTEC and JTEC+ only)
  --erase               Erase the entire flash, required prior to reprogramming (default: False)
  --read-serial READSERIAL
                        Read READSERIAL bytes of data from the buffer and exit, used to read the output of raw commands.
  --send-serial SENDSERIAL
                        Write serial data to the device. Used to send raw commands. Follow with --read-serial # to read # bytes of the response
  --invert-rts          Swap RTS hi / low if you are defaulting to RTS hi for some reason (default: False)
  --debug               Show lots of debug output
  ```

# Checksum script
---------
For writing updated checksums to modified firmware images. Again, not fluent in Python, so Don't Blame Dino™. Requires argparse, signal.
```
$ ./checksum.py --help
usage: checksum.py [-h] --binfile BINFILE [--write-checksum WRITE] [--debug DEBUG]

Calculate and optionally store checksum for an SBEC3 firmware image

optional arguments:
  -h, --help            show this help message and exit
  --binfile BINFILE, -b BINFILE
                        The firmware image to work on
  --write-checksum WRITE, -w WRITE
                        Write the checksum to the firmware image. (default False)
  --debug DEBUG         Show lots of debug output
```

# Examples
----

```
(08:23PM) dino@yourmomshouse SBECBootLoader $ ./ecuwriter.py --ecu sbec3-128 --read-vin
Using device /dev/ttyUSB0 at 62500 baud, 8N1
Will apply 20V+ to SCI RX for bootstrap.  Ready? y/n/s(kip): y
20V+ ON for 10 seconds. Turn key on now!
20V+ OFF! Trying Magic Byte...
06 Synced at 62500 baud
Seed: 582d
Solution: e57f
26d067c21f Solution accepted!!!
Uploading reflash kernel bootloader-128K.bin ...
Booting reflash kernel...
47010022  Kernel running!
11  Kernel alive!
Vehicle Identification Number from EEPROM:  4A3AK44Y0VE097567
(08:23PM) dino@yourmomshouse SBECBootLoader $ ./ecuwriter.py --ecu sbec3-128 --read-partnum
Using device /dev/ttyUSB0 at 62500 baud, 8N1
Will apply 20V+ to SCI RX for bootstrap.  Ready? y/n/s(kip): s
Skipping bootstrap!
Part number from EEPROM:  05293014
```
