#!/usr/bin/env python3.13

import argparse
import os
from functools import partial
import signal
import serial
import time

parser = argparse.ArgumentParser(description='A basic ECU reader & writer for the SBEC3, JTEC and JTEC+')
parser.add_argument('--device','-d', dest='serialDevice', action='store', default='/dev/ttyUSB0', help='The serial device to use (default: /dev/ttyUSB0)')
parser.add_argument('--baud', '-b', dest='Baud', action='store', default=62500, type=float, help='Connection baud rate (default: 62500)')
parser.add_argument('--ecu', '-e', dest='ecu', action='store', choices=['sbec3-128', 'sbec3-256', 'jtec', 'jtecplus'], default='sbec3-256', help='ECU type. MOST early (-97) SBEC3 ECUs are 128K, most late (98-) are 256K (default: sbec3-256)')
parser.add_argument('--bootloader', '-l', dest='bootloader', action='store', default=None, help='Bootloader image to use (default: the reflash kernel for the selected --ecu)')
parser.add_argument('--skip-bootstrap', '-s', dest='readyBS', action='store_const', const=True, default=False, help='If the ECU is already in bootstrap with a running bootloader, use this to skip handshake and upload (default: False)')
parser.add_argument('--write','-w', dest='binFile', action='store', help='The path and filename of the binary file to write to the ECU')
parser.add_argument('--writebuffer','-u', dest='bufferSize', action='store', type=int, default=2048,  help='The amount of ECU RAM to use for write buffer. (default: 2048)')
parser.add_argument('--read','-r', dest='dumpFile', action='store', default=None, help='Read the ECU flash and store it as DUMPFILE')
parser.add_argument('--read-partnum','-p', dest='rpartNum', action='store_const', const=True, default=None, help='Read and print the part number stored in the ECU EEPROM')
parser.add_argument('--write-partnum','-n', dest='wpartNum', action='store_const', const=True, default=None, help='Write a part number stored to the ECU EEPROM')
parser.add_argument('--read-vin','-v', dest='rvin', action='store_const', const=True, default=None, help='Read and print the VIN stored in the ECU EEPROM')
parser.add_argument('--write-vin','-i', dest='wvin', action='store_const', const=True, default=None, help='Write a VIN to the ECU EEPROM')
parser.add_argument('--read-eeprom', dest='reeprom', action='store', default=None, help='Read the entire EEPROM and store it as REEPROM (JTEC and JTEC+ only)')
parser.add_argument('--write-eeprom', dest='weeprom', action='store', default=None, help='Write the EEPROM image WEEPROM to the ECU, changed bytes only. The current contents are backed up first (JTEC and JTEC+ only)')
parser.add_argument('--erase', dest='erase', action='store_const', const=True, default=False, help='Erase the entire flash, required prior to reprogramming (default: False)')
parser.add_argument('--read-serial', dest='readserial', action='store', default=None, type=int, help='Read READSERIAL bytes of data from the buffer and exit, used to read the output of raw commands.')
parser.add_argument('--send-serial', dest='sendserial', action='store', default=None, help='Write serial data to the device. Used to send raw commands. Follow with --read-serial # to read # bytes of the response')
parser.add_argument('--invert-rts', dest='invert_rts', action='store_const', const=True, default=False, help='Swap RTS hi / low if you are defaulting to RTS hi for some reason (default: False)')
parser.add_argument('--debug', dest='debug', action='store_const', const=True, default=False, help='Show lots of debug output')
args = parser.parse_args()

# Per-ECU settings.
#  bootloader:   default reflash kernel image
#  flashSize:    flash size in bytes, mapped at 0x40000
#  eraseCmds:    command 20 requests that together erase the whole chip. The SBEC3 kernels
#                take a 20 bit address inside the bank to erase; the JTEC kernels take no
#                address and always erase everything.
#  eraseTimeout: seconds to wait for the result of one erase request (longer than the kernel's own timeout)
#  writeTimeout: seconds to wait for the result of one command 40
ECUS = {
   'sbec3-128': { 'bootloader': 'bootloader-128K.bin', 'flashSize': 131072,
                  'eraseCmds': ['20040000'],
                  'eraseTimeout': 330, 'writeTimeout': 330 }, # the janky-ass 128K chips can sit and spin a really long time
   'sbec3-256': { 'bootloader': 'bootloader-256K.bin', 'flashSize': 262144,
                  'eraseCmds': ['20040000', '20044000', '20046000', '20048000', '20060000'],
                  'eraseTimeout': 40, 'writeTimeout': 60 },
   'jtec':      { 'bootloader': 'bootloader-jtec.bin', 'flashSize': 262144,
                  'eraseCmds': ['20'],
                  'eraseTimeout': 120, 'writeTimeout': 60 },  # 31s Vpp grace + pre-zero + up to 30s of erase pulses
   'jtecplus':  { 'bootloader': 'bootloader-jtecplus.bin', 'flashSize': 262144,
                  'eraseCmds': ['20'],
                  'eraseTimeout': 180, 'writeTimeout': 60 },  # 5 sectors, up to 31s each
}
ecu = ECUS[args.ecu]
if args.bootloader is None:
   args.bootloader = ecu['bootloader']

# The JTEC kernels use block EEPROM commands (50/55 OFFHI OFFLO CNTHI CNTLO), the SBEC3 kernels
# work a word at a time, and the part number / VIN offsets below are only known for the SBEC3.
isJtec = args.ecu in ('jtec', 'jtecplus')
if isJtec and (args.rpartNum or args.wpartNum or args.rvin or args.wvin):
   print("The part number and VIN options are not supported on", args.ecu, "(EEPROM offsets unknown). Use --read-eeprom / --write-eeprom.")
   exit(1)
if not isJtec and (args.reeprom is not None or args.weeprom is not None):
   print("--read-eeprom and --write-eeprom are only supported on jtec and jtecplus.")
   exit(1)
EEPROM_SIZE = 640   # JTEC / JTEC+ EEPROM, offsets 0x0000 - 0x027F
EEPROM_CHUNK = 64   # bytes per EEPROM command
if args.weeprom is not None:
   if not os.path.isfile(args.weeprom):
      print(args.weeprom, "does not exist!")
      exit(1)
   if os.path.getsize(args.weeprom) != EEPROM_SIZE:
      print(args.weeprom, "must be exactly", EEPROM_SIZE, "bytes.")
      exit(1)

#Python sucks ass for bitwise math on bytes :-/
def solveSeed(seed):
   constVal = 9340
   seed = ((seed + constVal) | 5)
   if seed > 65536:
      seed = seed - 65536
   shiftcount = seed.to_bytes(2, 'big') # :-/
   i = shiftcount[1] & 15
   while i > 0:
      if (seed & 1):   
         seed = ((seed >> 1) | 32768)
      else:
         seed = seed >> 1;
      i = i - 1
   seed = seed | constVal
   return seed.to_bytes(2, 'big')

def checksum(message):
   csum = 0
   for bite in message:
     csum += bite
     if csum > 256:
        csum = csum - 256
   return csum

EEPROM_ERRORS = { 0x80: "invalid count", 0x84: "offset out of range" }

# Send a JTEC EEPROM command header and check the echo and the kernel's accept byte.
# The kernel answers <cmd+1> <header echoed> then 22 if data will follow, or an error byte.
def eepromHeader(cmd, offset, count):
   header = bytes([cmd]) + offset.to_bytes(2, 'big') + count.to_bytes(2, 'big')
   ser.write(header)
   response = ser.read(6)
   if args.debug:
      print("EEPROM command :", header.hex())
      print("EEPROM response:", response.hex())
   if len(response) != 6 or response[0] != cmd + 1 or response[1:5] != header[1:]:
      print("Unexpected response to EEPROM command", header.hex() + ":", response.hex())
      exit(1)
   if response[5] != 0x22:
      print("EEPROM command", header.hex(), "rejected:", EEPROM_ERRORS.get(response[5], response[5:6].hex()))
      exit(1)

# Read count bytes of JTEC EEPROM starting at offset.
def eepromRead(offset, count):
   data = bytearray()
   while count > 0:
      n = min(count, EEPROM_CHUNK)
      eepromHeader(0x50, offset, n)
      ser.timeout = 10
      chunk = ser.read(n)
      ser.timeout = 3
      if len(chunk) != n:
         print("EEPROM read at offset", hex(offset), "returned", len(chunk), "of", n, "bytes")
         exit(1)
      data += chunk
      offset += n
      count -= n
   return data

# Write data to JTEC EEPROM starting at offset. Returns True if the kernel verified every byte.
# The kernel is deaf while the co-processor programs a byte, so every byte waits for its echo.
def eepromWrite(offset, data):
   ok = True
   pos = 0
   while pos < len(data):
      chunk = data[pos:pos+EEPROM_CHUNK]
      eepromHeader(0x55, offset + pos, len(chunk))
      for bite in chunk:
         ser.write(bytes([bite]))
         echo = ser.read(1)
         if echo != bytes([bite]):
            print("EEPROM write at offset", hex(offset + pos), "lost sync: sent", bytes([bite]).hex(), "got", echo.hex())
            exit(1)
      ser.timeout = 10
      result = ser.read(1)
      ser.timeout = 3
      if result == b'\x01':
         print("EEPROM write at offset", hex(offset + pos), "failed verification in the ECU")
         ok = False
      elif result != b'\x22':
         print("Unexpected result for EEPROM write at offset", hex(offset + pos) + ":", result.hex())
         exit(1)
      pos += len(chunk)
   return ok

def handler(signum, frame):
    print("Exiting on ^C, cleaning up...") 
    ser.close()
    exit(1)

if args.invert_rts:
   rts_on = False
   rts_off = True
else:
   rts_on = True
   rts_off = False

signal.signal(signal.SIGINT, handler)

#loader = bytearray.fromhex("""4c010005DF""")
      
ser = serial.serial_for_url(args.serialDevice, do_not_open=True)
ser.rts = rts_off
ser.timeout = 3
ser.baudrate = args.Baud

try:
   ser.rts = rts_off
   ser.open()
except serial.SerialException as e:
   print('Could not open serial port {}: {}\n'.format(ser.name, e))
   exit(1)

print('Using device ' + ser.name + ' at', args.Baud, 'baud, 8N1')

if args.readyBS == False:  #the user says we're already bootstrapped, so skip the handshake and bootloader upload

   yn = input("Will apply 20V+ to SCI RX for bootstrap.  Ready? y/n/s(kip): ")
   if yn != 'n' and yn != 'y' and yn != 's':
      print("Expecting one of y, n, or s!  Exiting.")
      exit(1)
   elif yn == 'n':
      print("OK.  Exiting...")
      exit(0)
   elif yn == 's':
      print("Skipping bootstrap!")
      pass
   elif yn == 'y':
      ser.rts = rts_on
      print ("20V+ ON for 5 seconds. Turn key on now!")
      time.sleep(5)
      ser.rts = rts_off
      print ("20V+ OFF! Trying Magic Byte...")
      ser.read(4) #read until timeout to clear the buffer of bootup output

      # Handshake ?
      magicByte = bytes.fromhex('7f')
      ser.write(magicByte)
      response = ser.read(1)
      if response == b'':
         print("No response to Magic Byte.")
         exit(1)
      elif response.count(b'\x06') == 1:
         print(response.hex(), "Synced at", args.Baud, "baud")
      else:
         print("Unexpected response to Magic Byte: ", response.hex())
         exit(1)
      
      #Security seed
      seedReq = bytes.fromhex('24d027c1dc')
      seedResp = bytearray.fromhex('24d027c2')
      ser.write(seedReq)
      response = ser.read(7) #or timeout
      if response == b'':
         print("No response to seed request")
      elif response.count(b'\x26\xD0\x67\xC1') == 1: #hurrah.
         if args.debug:
            print(response.hex())
         seed = int.from_bytes(response[4:6], 'big')
         solution = solveSeed(seed=seed)
         print('Seed:', seed.to_bytes(2, 'big').hex())
         print('Solution:', solution.hex())
         seedResp.append(solution[0])
         seedResp.append(solution[1])
         csbyte = checksum(seedResp)
         seedResp.append(csbyte) #the entire response message with solved seed and checksum
         if args.debug:
            print(seedResp.hex())
         ser.write(seedResp)
         response = ser.read(5)
         if response.count(b'\x26\xd0\x67\xc2\x1f') == 1: #fuck yeah, bitches!
            print(response.hex(), "Solution accepted!!!")
         else:
            print("Unexpected seed solution response: ", response.hex())
            exit(1)
      
      # Send reflash kernel
      bootloaderName = args.bootloader
      if not os.path.isfile(bootloaderName):
         print(bootloaderName, "does not exist!")
         exit(1)
      blSize = os.path.getsize(bootloaderName)
      preamble = bytearray.fromhex('4c0100')
      blSizeOffset = blSize + 255
      blSizeOffset = blSizeOffset.to_bytes(2, 'big')
      preamble.append(blSizeOffset[0])
      preamble.append(blSizeOffset[1])
      ser.write(preamble)
      response = ser.read(len(preamble))
      print("Uploading reflash kernel", bootloaderName, "...")
      if args.debug:
         print("Sent     ", preamble.hex()) 
         print("Received ", response.hex())
      x = 0
      y = 64
      z = 64 #32 byte chunks
      with open(bootloaderName, 'rb') as f:
         for block in iter(partial(f.read, 64), b''): #block is a 64byte chunk of $file
           if args.debug:
              print("X",x, "Y",y, "Z",z)
           ser.write(block)
           response = ser.read(z)
           if args.debug:
              print("Sent     ", block.hex()) 
              print("Received ", response.hex())
           x += z
           y += z
           if y >= blSize:  # Don't run off the end
              y = blSize 
      print("Booting reflash kernel...")
      bootcmd = bytes.fromhex('470100')
      ser.write(bootcmd)
      response = ser.read(4)
      if response.count(b'\x47\x01\x00\x22') == 1:  #Success!
         print(response.hex(), " Kernel running!")
         ser.write(b'\x10')
         response = ser.read(1)
         if response == b'\x11':
            print(response.hex(), " Kernel alive!")
      else:
         print("Kernel boot failed, response: ",response.hex())

# Commands ...!
if args.dumpFile is not None:
   fileName = args.dumpFile 
   print("Running bootloader bulk dump command, saving to " + fileName)
   if os.path.isfile(fileName):
      yn = input("File "+fileName+" already exists. Overwrite? y/n: ")
      if yn == 'y':
         pass
      else:
         exit(1)
   imageSize = ecu['flashSize']
   bytesRead = bytearray()
   #45 0X XX XX YY YY
   y = 0  # start
   z = 64 # bytes per request
   zB = z.to_bytes(2, 'big') # YY YY
   while y < imageSize: 
      offsetY = y + 262144; # "start" is 0, but the firmware is at 0x40000-0x7FFFF (or 0x40000-0x5FFFF for 128K ECUs)
      offsetY = offsetY.to_bytes(3, 'big') # XX XX XX
      if args.debug:
         print("Y",y, "Z",z, "OffsetY",offsetY.hex())
      dumpCmd = bytearray.fromhex('45')
      dumpCmd.append(offsetY[0])
      dumpCmd.append(offsetY[1])
      dumpCmd.append(offsetY[2])
      dumpCmd.append(zB[0])
      dumpCmd.append(zB[1])
      ser.write(dumpCmd)
      response = ser.read(6)
      if args.debug:
         print("Dump command : ",dumpCmd.hex())
         print("Dump response: ",response.hex())
      if response[0] != 70:
         print("Unexpected response to dump command: ", response.hex())
         exit(1) 
      response = ser.read(z)
      if args.debug:
         print(len(response))
         print(response.hex())
      i = 1
      for bite in response:
         bytesRead.append(bite)
      if args.debug:
         print(len(bytesRead))
      y += z
      if y > imageSize: # don't run off the end
         y = imageSize

   # Now we have the flash image in bytesRead, write it to a file dumpFile
   binary_file = open(fileName, "wb") 
   binary_file.write(bytesRead)
   binary_file.close()
   print("Wrote", y, "bytes to " + fileName)
   ser.close()
   exit(0)

if args.erase:
   yn = input("Erasing the entire flash (" + args.ecu + "). 'y' to confirm: ")
   if yn != 'y':
      exit(1)
   step = 1
   for cmdHex in ecu['eraseCmds']:
      cmd20 = bytearray.fromhex(cmdHex)   #the command
      cmd20r = bytearray(cmd20)           #the expected response: 21, then any address bytes echoed
      cmd20r[0] = 0x21
      what = "Erase " + str(step) + "/" + str(len(ecu['eraseCmds']))
      if len(cmd20) > 1:
         what += " @" + cmd20[1:].hex()
      step += 1
      ser.write(cmd20)
      response = ser.read(len(cmd20r))
      if args.debug:
         print("Command :", cmd20.hex())
         print("Response:", response.hex())
      if response.count(cmd20r) != 1:
         print(what, "unexpected response to erase command:", response.hex())
         exit(1)
      print(what, "command sent, applying programming voltage...")
      ser.timeout = ecu['eraseTimeout']
      ser.rts = rts_on
      response = ser.read(1)
      ser.timeout = 3
      ser.rts = rts_off
      if response == b'\x22':
         print(what, "successful!")
      elif response == b'':
         print(what, "no response from the kernel after", ecu['eraseTimeout'], "seconds")
         exit(1)
      elif response == b'\x80':
         print(what, "timed out, check programming voltage?")
         exit(1)
      else:
         print(what, "failed, kernel returned:", response.hex())
         exit(1)

# Write
bufferSize = args.bufferSize
if args.binFile is not None:
   if not os.path.isfile(args.binFile):
      print(args.binFile, "does not exist!")
      exit(1)
   if os.path.getsize(args.binFile) > ecu['flashSize']:
      print("File size is greater than the", ecu['flashSize'] // 1024, "KB flash of", args.ecu + ", I don't know what to do with that.")
      exit(1)
   if bufferSize > 3072:
      print("Maximum buffer size is 3072 bytes (to leave space for the bootloader and stack)")
      exit(1)
   if bufferSize % 2:
      bufferSize += 1  # needs to be whole words
      print("Adjusting buffersize to",bufferSize)
      
# get the size of the file
# if it's bigger than 262144 say no.
# send 30 08 00 to stage 2048 bytes (the last block may be shorter; the count always matches the bytes sent)
# iterate over the file and send 64byte chunks until we get a 22 back
# repeat
   blkcount = 1
   targetAddr = 262144  #someday I'll try to do this by bank; this is an int so I can do simple addition on it.
   endAddr = 524288   # 0x40000 - 0x80000
   with open(args.binFile, 'rb') as f:
      for block in iter(partial(f.read, bufferSize), b''): #block is a bufferSize chunk of $file, the last one may be shorter
         if len(block) % 2:
            block += b'\xff'  # needs to be whole words; FF leaves the flash byte erased
         blockLen = len(block)
         stageBytes = blockLen.to_bytes(2, 'big')
         cmd30 = bytearray.fromhex('30')
         cmd30r = bytearray.fromhex('31')
         for bite in stageBytes:
            cmd30.append(bite)
            cmd30r.append(bite)
         z = 64 #TX chunk size
         ser.write(cmd30)
         response = ser.read(3)
#         response = cmd30r
         if args.debug:
            print("CMD30 Buffer Size:", bufferSize)
            print("CMD30 Blocklen   :", blockLen)
            print("CMD30 Command    :", cmd30.hex())
            print("CMD30 Response   :", response.hex())
         if response.count(cmd30r) != 1: #we're good, send bufferSize bytes along
            print("Unexpected response to data staging command: ", response.hex())
            exit(1)
         else:
            for x in range(0, blockLen, z):
               chunk = block[x:x+z]
               if args.debug:
                  print("X",x, "Z",z)
               ser.write(chunk)
               if args.debug:
                  print("CHUNKLEN:", len(chunk))
                  print("CMD30 TX:",chunk.hex())
            response = ser.read(1)
#            response = b'\x22'
            if response != b'\x22':
               print("Unexpected response when staging data: ",response.hex())
               exit(1)
            else:
               if args.debug:
                  print("Transferred",blockLen,"bytes to RAM buffer")
                  print("Data staged, attempting to program...")
               cmd40 = bytearray.fromhex('40')
               cmd40r = bytearray.fromhex('41')
               addrBytes = targetAddr.to_bytes(3,'big')   #e.g. "04 00 00"
               sizeBytes = blockLen.to_bytes(2,'big')   #e.g. "08 00"
               for bite in addrBytes:
                  cmd40.append(bite)
                  cmd40r.append(bite)
               for bite in sizeBytes:
                  cmd40.append(bite)
                  cmd40r.append(bite)
               if args.debug:
                  ending = targetAddr + blockLen
                  endByte = ending.to_bytes(3,'big')
                  print("Program starting addr: ",addrBytes.hex())
                  print("Program ending addr  : ",endByte.hex())
                  print("CMD40:",cmd40.hex())
               print("Programming buffer block", blkcount, "@",addrBytes.hex()," ... ", end = '')
               blkcount += 1
               ser.write(cmd40)
               response = ser.read(6)
#               response = cmd40r
               if response.count(cmd40r) != 1:
                  print("Unexpected response to program address command: ", response.hex())
                  exit(1)
               else:
                  ser.timeout = ecu['writeTimeout'] #long enough to catch the bootloader response on timeout
                  ser.rts = rts_on
                  response = ser.read(1)
                  ser.rts = rts_off
                  ser.timeout = 3
#                  response = b'\x22'
                  if response == b'\x80':
                     print("Program addr", addrBytes.hex(), "timed out, check programming voltage?")
                     exit(1)
                  elif response == b'\x22':
                     print("Program addr", addrBytes.hex(), "successful!")
                  else:
                     print("Unexpected response to program command: ", response.hex())
                     exit(1)
                  targetAddr += blockLen #increment targetAddr by the size of the block just written
                  if targetAddr > endAddr:
                     targetAddr = endAddr
                  time.sleep(1)
        
if args.wpartNum is not None:
   pnOne = bytearray.fromhex('5501f0')
   pnTwo = bytearray.fromhex('5501f2')
   askPN = input("Provide a new 4 byte / 8 digit part number and press Enter:")
   if len(askPN) != 8:
      print("Part number must be exactly 8 characters long!")
      exit(1)
   partNumber = bytearray.fromhex(askPN)
   pnOne.append(partNumber[0])
   pnOne.append(partNumber[1])
   pnTwo.append(partNumber[2]) 
   pnTwo.append(partNumber[3]) 
   ser.write(pnOne)
   response = ser.read(7)
   if response.count(b'\x56\x01\xf0') != 1:
      print("Unexpected response to EEPROM write command: ", response.hex())
      exit(1)
   ser.write(pnTwo)
   response = ser.read(7)
   if response.count(b'\x56\x01\xf2') != 1:
      print("Unexpected response to EEPROM write command: ", response.hex())
      exit(1)
   print("Wrote part number to EEPROM: ",partNumber.hex())

if args.rpartNum is not None:
   pnOne = bytes.fromhex('5001f0')
   pnTwo = bytes.fromhex('5001f2')
   partNumber = bytearray()
   ser.write(pnOne)
   response = ser.read(5)
   if response.count(b'\x51\x01\xf0') != 1:
      print("Unexpected response to EEPROM read command: ", response.hex())
      exit(1)
   else:
      partNumber.append(response[3])
      partNumber.append(response[4])
   ser.write(pnTwo)
   response = ser.read(5)
   if response.count(b'\x51\x01\xf2') != 1:
      print("Unexpected response to EEPROM read command: ", response.hex())
      exit(1)
   else:
      partNumber.append(response[3])
      partNumber.append(response[4])
   print("Part number from EEPROM: ",partNumber.hex())
   exit(0)

if args.wvin is not None:
   vinOffsets = bytearray.fromhex('626466686a6c6e7072')
   cmd55 = bytes.fromhex('5500')
   cmd55r = bytes.fromhex('5600')
   askVin = input("Provide a new 17 character VIN and press Enter:")
   if len(askVin) != 17:
      print("VIN must be exactly 17 charaters long!")
      exit(1)
   vinBytes = bytearray(askVin, 'utf8')
   vinBytes.append(255) #padding out to 18 bytes
   thisSlice = 0
   if args.debug:
      print("vinBytes:"+vinBytes.hex())
   for bite in vinOffsets:
      vinWord = vinBytes[thisSlice:(thisSlice+2)]
      thisCommand = bytearray(cmd55)
      thisResponse = bytearray(cmd55r)
      thisCommand.append(bite)
      thisCommand.append(vinWord[0])
      thisCommand.append(vinWord[1])
      thisResponse.append(bite)
      thisResponse.append(vinWord[0])
      thisResponse.append(vinWord[1])
      thisResponse.append(vinWord[0])
      thisResponse.append(vinWord[1])
      ser.write(thisCommand)
      response = ser.read(7)
      if args.debug:
         print("          Command: ",thisCommand.hex())
         print("Expected response: ",thisResponse.hex())
         print("Received response: ",response.hex())
      if response.count(thisResponse) != 1 and response.count(vinWord) != 2:
         print("Unexpected response to EEPROM write command: ", response.hex())
         exit(1)
      thisSlice += 2
   print("Wrote VIN ",askVin,"to EEPROM.  Read VIN back to verify.")

if args.rvin is not None:
   vinOffsets = bytearray.fromhex('626466686a6c6e7072')
   cmd50 = bytes.fromhex('5000')
   cmd50r = bytes.fromhex('5100')
   vin = bytearray()
   for bite in vinOffsets:
      thisCommand = bytearray(cmd50)
      thisResponse = bytearray(cmd50r)
      thisCommand.append(bite)
      thisResponse.append(bite)
      ser.write(thisCommand)
      response = ser.read(5)
      if args.debug:
         print("          Command: ",thisCommand.hex())
         print("Expected response: ",thisResponse.hex())
         print("Received response: ",response.hex())
      if response.count(thisResponse) != 1:
         print("Unexpected response to EEPROM read command: ", response.hex())
         exit(1)
      else:
         vin.append(response[3])
         vin.append(response[4])            
   print("Vehicle Identification Number from EEPROM: ",vin[0:17].decode('utf8', errors='replace')) #chop off the last byte

if args.reeprom is not None:
   fileName = args.reeprom
   if os.path.isfile(fileName):
      yn = input("File "+fileName+" already exists. Overwrite? y/n: ")
      if yn != 'y':
         exit(1)
   print("Reading", EEPROM_SIZE, "bytes of EEPROM...")
   eeprom = eepromRead(0, EEPROM_SIZE)
   with open(fileName, "wb") as f:
      f.write(eeprom)
   print("Wrote", len(eeprom), "bytes to " + fileName)

if args.weeprom is not None:
   with open(args.weeprom, 'rb') as f:
      newData = f.read()
   print("Reading the current EEPROM contents...")
   oldData = eepromRead(0, EEPROM_SIZE)
   backupName = "eeprom-backup-" + time.strftime("%Y%m%d-%H%M%S") + ".bin"
   with open(backupName, "wb") as f:
      f.write(oldData)
   print("Saved the current EEPROM contents to " + backupName)
   # Only write runs of bytes that differ, to spare the EEPROM and the wait.
   runs = []
   i = 0
   while i < EEPROM_SIZE:
      if newData[i] != oldData[i]:
         j = i
         while j < EEPROM_SIZE and newData[j] != oldData[j]:
            j += 1
         runs.append((i, j))
         i = j
      else:
         i += 1
   changed = sum(j - i for i, j in runs)
   if changed == 0:
      print("EEPROM already matches " + args.weeprom + ", nothing to write.")
   else:
      yn = input("Writing " + str(changed) + " changed byte(s) to the EEPROM. 'y' to confirm: ")
      if yn != 'y':
         exit(1)
      allOk = True
      for i, j in runs:
         print("Writing EEPROM offset", hex(i), "-", hex(j - 1), "...")
         if not eepromWrite(i, newData[i:j]):
            allOk = False
      print("Reading the EEPROM back to verify...")
      if eepromRead(0, EEPROM_SIZE) == newData and allOk:
         print("EEPROM written and verified.")
      else:
         print("EEPROM does NOT match " + args.weeprom + " after writing! The previous contents are in " + backupName)
         exit(1)

if args.sendserial is not None:
   time.sleep(1)
   send = bytes.fromhex(str(args.sendserial))
   ser.write(send)
   print("Transmit:", send.hex())

if args.readserial is not None:
   time.sleep(1)
   response = ser.read(args.readserial)
   print("Receive :", response.hex())
