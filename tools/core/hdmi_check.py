#!/usr/bin/env python3
"""HDMI output check on the MiSTer: what the ADV7513 transmitter sees.

Runs on the MiSTer (python3, standard library only):

    ssh mister-fpga python3 - < tools/core/hdmi_check.py

A build whose placement upsets Main's one-shot reconfiguration of the HDMI
PLL (untimed, sys_top.sdc) sends the right video timing at a wrong pixel
clock, and the TV shows "Invalid Format" (pRDP: 640 x 480 at a 322 Hz
raster). The transmitter counts the timing in its own pixel clocks, so the
detected format looks right; the refresh rate does not. It is measured here
against the HPS clock from the transmitter's vsync flag (0x96 bit 5, set at
every frame whether or not the interrupt is enabled, written 1 to clear).

Prints the registers it reads and one verdict line: HDMI OK or HDMI BAD.
The transmitter's input does not depend on the TV, so the verdict holds with
the TV off or in standby (monitor sense 0, noted beside it). Every transfer
is one SMBus transaction (no other I2C user can come between a register
address and its data).
"""
import ctypes
import fcntl
import os
import sys
import time

BUS = "/dev/i2c-1"
ADDR = 0x39                                  # ADV7513 main map
I2C_SLAVE_FORCE = 0x0706
I2C_SMBUS = 0x0720
SMBUS_READ, SMBUS_WRITE = 1, 0
SMBUS_BYTE_DATA = 2
# what a TV takes; the bad builds were far outside (the 322 Hz above). Up to 101 since the driver's
# fixed frame rates (PND_HZ, driver 0.5.12) set modes of up to 100 Hz: with the old upper end of
# 76 a game at 100 Hz was called bad (2026-11-14)
REFRESH_OK = (23.0, 101.0)


class SmbusData(ctypes.Union):
    _fields_ = [("byte", ctypes.c_uint8), ("word", ctypes.c_uint16), ("block", ctypes.c_uint8 * 34)]


class SmbusIoctl(ctypes.Structure):
    _fields_ = [("read_write", ctypes.c_uint8), ("command", ctypes.c_uint8),
                ("size", ctypes.c_uint32), ("data", ctypes.POINTER(SmbusData))]


class Adv:
    def __init__(self):
        self.fd = os.open(BUS, os.O_RDWR)
        # the kernel has no driver on 0x39 (Main talks to it from user space as well)
        fcntl.ioctl(self.fd, I2C_SLAVE_FORCE, ADDR)

    def _xfer(self, rw, reg, value=0):
        d = SmbusData()
        d.byte = value
        a = SmbusIoctl(rw, reg, SMBUS_BYTE_DATA, ctypes.pointer(d))
        fcntl.ioctl(self.fd, I2C_SMBUS, a)
        return d.byte

    def rd(self, reg):
        return self._xfer(SMBUS_READ, reg)

    def wr(self, reg, value):
        self._xfer(SMBUS_WRITE, reg, value)


def refresh(adv, seconds=1.0):
    """Frames per second from the vsync flag: the time between successive sets, each cleared at once."""
    stamps = []
    adv.wr(0x96, 0x20)
    end = time.monotonic() + seconds
    while time.monotonic() < end and len(stamps) < 2000:
        if adv.rd(0x96) & 0x20:
            stamps.append(time.monotonic())
            adv.wr(0x96, 0x20)
    if len(stamps) < 3:
        return 0.0, len(stamps)
    return (len(stamps) - 1) / (stamps[-1] - stamps[0]), len(stamps)


def main():
    adv = Adv()
    chip = (adv.rd(0xF5) << 8) | adv.rd(0xF6)
    rev = adv.rd(0x00)
    r42, r3e, r9e = adv.rd(0x42), adv.rd(0x3E), adv.rd(0x9E)
    hpd, sense = bool(r42 & 0x40), bool(r42 & 0x20)
    vic = r3e >> 2
    pll = bool(r9e & 0x10)
    hz, n = refresh(adv)
    print("ADV7513 chip %04x rev %02x | hot plug %d, monitor sense %d | detected VIC %d | TMDS PLL lock %d | "
          "refresh %.2f Hz (%d vsyncs)" % (chip, rev, hpd, sense, vic, pll, hz, n))
    bad = []
    if chip != 0x7511:
        bad.append("no ADV7513 at %s 0x%02x" % (BUS, ADDR))
    if not pll:
        bad.append("TMDS PLL not locked")
    if not (REFRESH_OK[0] <= hz <= REFRESH_OK[1]):
        bad.append("refresh %.2f Hz outside %.0f to %.0f Hz" % (hz, REFRESH_OK[0], REFRESH_OK[1]))
    note = "" if hpd and sense else " (no active receiver: TV off, in standby or not connected)"
    print(("HDMI BAD: " + "; ".join(bad) if bad else "HDMI OK") + note)
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
