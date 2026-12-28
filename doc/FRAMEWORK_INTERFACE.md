# The interface our own framework has to meet

What MiSTer's main program (the ARM side, which players already have) and
the DE10-Nano expect of a core, described as behaviour: signals, commands,
their order and meaning. This is the only source the new implementation
under `fpga/own/` is written from (see CLAUDE.md in this folder). It is
written by sessions that work in the other folder; it contains no code and
no names of the existing framework's internals.

Status: **all six parts, part 7 from the first questions** (2026-11-11),
**and the answers to both rounds of the implementation's questions**
(sections 15 and 16, 2026-11-12 and 13); section 17 and 18, waiting for
a frame (2026-11-14); section 19, colour for composite and S-Video
(2026-11-15). Part 1: the word bus
between main and the FPGA, the commands the system part answers, the
commands the core part answers. Part 2: the OSD overlay, the configuration
string and the option word. Part 3: the HDMI pixel clock, a change of
mode, and the HDMI output. Part 4: audio. Part 5: analog video. Part 6:
the board. Part 7: the HPS component and the glue around the core.
Section 14 lists the few things not described.
Where a meaning is not known yet it says so; do not guess, ask.

Conventions: bit 0 is the least significant. "Main" is MiSTer's main
program. "Word" is 16 bits unless said otherwise.

## 1. The word bus

Main talks to the FPGA through the HPS's two general-purpose 32-bit ports
(Intel's "MPU general purpose" interface of the Cyclone V HPS): one word
the HPS drives (**OUT**), one it reads (**IN**). They are plain wires, not
clocked by anything the FPGA sees: OUT has to be taken through two
flip-flops into the system clock before use.

### OUT (HPS to FPGA)

| Bits | Meaning |
|---|---|
| 15:0 | data word to the FPGA |
| 17 | clock: a transfer happens on its rising edge |
| 18, 19, 20 | three select lines, here S0, S1, S2 (section 1.2) |
| 29 | an LED request from main (the board's disk LED shows it when nothing else drives that LED) |
| 31:30 | reset request code, and bit 31 alone chooses what IN shows (below) |

Reset request, looking at bits 31:30 after synchronising: the value 1
(binary 01) sets the core's reset request; the value 2 (binary 10) arriving
after the value 0 clears it. Any other sequence changes nothing. This is so
that noise during loading cannot reset or release the core by accident.

### IN (FPGA to HPS)

While OUT bit 31 is 0, IN shows an identity word: the upper 24 bits are
0x5CA623, the low 8 bits the core type, 0xA4 for an ordinary core (0xA8 for
one built for two SDRAM modules). Main does not talk to a core that shows
anything else.

While OUT bit 31 is 1, IN is:

| Bits | Meaning |
|---|---|
| 15:0 | data word from the FPGA: the system part's answer OR the core part's answer (each is 0 when it has nothing to say) |
| 16 | "wide": 1 when the core part transfers file data 16 bits at a time, 0 for 8 |
| 17 | acknowledge (section 1.1) |
| 19:18 | protocol version: 1 |
| 27:20 | 0 |
| 28 | the board's "digital I/O" switch (DIP switch 3, or the I/O expander's mode where one is fitted) |
| 29 | the OSD button (debounced), or the user-I/O board's button 0 |
| 30 | the user button (debounced), or button 1 |
| 31 | 0. (The HPS reads 1 here while the FPGA is not configured; main uses that to tell.) |

### 1.1 One transfer

1. Main puts the data word and the selects on OUT and raises the clock bit.
2. The FPGA sees the rising edge (after synchronising) as a one-cycle
   **strobe**: the word is taken then, and the answer word for it must be on
   IN 15:0 from the cycle after.
3. The FPGA sets acknowledge to 1. It may hold this back: while the core
   part asks for a wait (a slow file transfer), and after the "wait for
   vertical sync" command (2.13) until the HDMI vertical sync next rises.
4. Main sees acknowledge 1, reads IN, lowers the clock; the FPGA lowers
   acknowledge; main sees 0 and may start the next transfer.

Acknowledge follows the clock one system-clock cycle behind the internal
copy that produces the strobe, so every rising edge gives exactly one
strobe however long main keeps the clock high.

### 1.2 Selects and transactions

| S1 | S0 | S2 | Target |
|---|---|---|---|
| 0 | 1 | – | **file**: the core part's file and data channel (not described, section 14) |
| 0 | – | 1 | **control**: commands, to the system part and the core part at once |
| 1 | 0 | – | the OSD overlay on HDMI |
| 1 | – | 0 | the OSD overlay on the analog output |

("–": the line does not matter for that target. S1 = 1 with S0 = 0 and
S2 = 0 addresses both overlays together.)

A **transaction** is everything between a target's select going active and
going inactive. Its first word is the command, the following words are the
command's parameters, counted from 0 in section 2 and from 1 in section 3
(as the two parts count them). Deselecting ends the transaction; some
commands take effect only then.

Every control transaction reaches both parts. Each acts on the commands it
knows and ignores the rest; some command numbers mean something to both
(0x01, 0x20, 0x2B, 0x2F, 0x39, 0x3E). Answers are OR-ed, so a part that
does not know a command must answer 0.

## 2. Control commands the system part answers

The command is the low 8 bits of the first word. "P0, P1, …" are the words
after it. Unless a row says "answers", the answer is 0.

| Cmd | Name here | Parameters and effect |
|---|---|---|
| 0x01 | configuration | P0 = the configuration word (2.1). Also switches the HDMI output to "scaler output" mode (the normal state after main has configured the core). |
| 0x20 | video mode | answers 3 to the command word (MiSTer's framework; **ours answers 1**, and 18.1 says what the two bits mean and why). P0–P7 the HDMI mode's timing, then the pixel clock's PLL settings (2.2). |
| 0x25 | LEDs | P0: bits 15:8 "main takes this LED over", bits 7:0 the LEDs' state, one bit for each of the DE10-Nano's eight LEDs (12.2). |
| 0x26 | volume | P0 bits 4:0: attenuation of the audio output (10.2). 31 at power-up: muted. |
| 0x27 | vertical size | P0 bits 11:0: the picture's height on HDMI in lines; 0 = by the scaler's own rule. |
| 0x2A | scaler coefficients | pairs of words: first the address (12 bits), then a value (10 bits), which is written at that address into the scaler's filter table (layout and use: 24.3, 24.4). |
| 0x2B | scaler filter | P0 bits 2:0: which filter the scaler uses. |
| 0x2F | linear framebuffer | a framebuffer main (Linux) owns, shown instead of the core's picture (2.3). |
| 0x30 | wait for vertical sync | no parameters. Acknowledge of this command word is held back until HDMI's vertical sync next rises. |
| 0x37 | horizontal size | P0 bits 11:0: the picture's width on HDMI in pixels, bit 15: "free scale" (the two sizes are taken as they are, not fitted to the aspect). |
| 0x38 | sync line | P0 bits 11:0: a line number (used with the "vertical sync adjust" feature; exact use not described yet). |
| 0x39 | audio filter | resets the output filter to its defaults at the command word, then P0–P14 set it (2.4). |
| 0x3A | aspect correction | P0–P3, 13 bits each: two aspect ratios x1, y1, x2, y2 the core's OSD options can choose from (use not described yet). |
| 0x3E | shadow mask | each parameter word is written into the shadow mask's table (format: 24.5). |
| 0x40 | framebuffer info | answers a checksum to the command word, then the picture's description, one word a parameter (2.5). |
| 0x41 | composite / S-Video | P0 bit 0: the colour encoder on, bit 1: composite on the green pins, bit 2: PAL; P1–P3: the colour subcarrier's phase increment, 40 bits, low word first; P4, P5: the colour burst's place, 17 bits; P6 bit 0: the subcarrier on the vertical sync pin (section 32). **Section 19.** |
| 0x42 | frame counter | answers, to the command word, 0x100 + an 8-bit counter of the core's vertical syncs. |

### 2.1 The configuration word (command 0x01)

Set from MiSTer.ini by main. Bits not listed are not used by the system
part.

| Bit | Meaning |
|---|---|
| 1:0 | two buttons for the core ("user" and "OSD"; the core part passes them on) |
| 2 | the analog output shows the scaler's picture (`vga_scaler=1`) |
| 3 | composite sync on the analog output |
| 4 | forced scan doubler |
| 5 | YPbPr on the analog output |
| 6 | audio at 96 kHz |
| 9 | sync on green |
| 10 | direct video: the core's own video goes to HDMI untouched, for a DAC |
| 12 | the analog output shows the linear framebuffer |

### 2.2 Video mode (command 0x20)

| Word | Content |
|---|---|
| P0 | bits 11:0 active width; bit 15: pixel repetition (each pixel sent twice, for low-clock modes); bit 14: variable refresh rate mode |
| P1 | horizontal front porch |
| P2 | bits 11:0 horizontal sync width; bit 15: sync polarity |
| P3 | horizontal back porch |
| P4 | active height |
| P5 | vertical front porch |
| P6 | bits 11:0 vertical sync width; bit 15: sync polarity |
| P7 | vertical back porch |
| P8 … | the PLL's settings in groups of three words: a register address (6 bits), then the value's low and high word. Each complete group is one write to the HDMI pixel clock's reconfigurable PLL. |

Bit 15 of P8 (the first group's address word) is "low latency" for the
scaler. Receiving P8 also marks the mode as complete: the output may show
the new mode from then on. Receiving P1 clears the pending PLL write.

The PLL's part: section 8. The polarity bits: 11.2.

### 2.3 Linear framebuffer (command 0x2F)

| Word | Content |
|---|---|
| P0 | bit 15 enable, bit 14 filtered scaling, bits 5:0 pixel format |
| P1, P2 | the buffer's address, low word then high word |
| P3, P4 | width, height |
| P5, P6 | left and right border (the area of the screen it is shown in) |
| P7, P8 | top and bottom border |
| P9 | bytes a row (14 bits) |

Main uses this for its own menus and for Linux's console. Pixel format
codes: not described yet.

### 2.4 Audio filter (command 0x39)

P0 bits 4:0: a shift applied to the first coefficient when the transaction
ends; P1, P2: the sample rate the filter is designed for (32 bits);
P3–P5: gain coefficient (40 bits); P6–P8: three 8-bit coefficients;
P9–P14: three 24-bit coefficients, low word first. The filter is a
third-order IIR low-pass on the core's audio; its exact form is not
described yet. A first version may leave the audio unfiltered and accept
the command.

### 2.5 Framebuffer info (command 0x40)

The answer to the command word is an 8-bit checksum over the values below;
main reads it often and fetches the rest only when it changed.

| Parameter | Answer |
|---|---|
| P0 | aspect ratio x (12 bits), bit 12: "the two are a size in pixels, not a ratio" |
| P1 | aspect ratio y, same bit 12 |
| P2 | bit 7: main's linear framebuffer is enabled; bit 6: the core shows a framebuffer of its own; bits 5:0: that framebuffer's pixel format |
| P3, P4 | the core's framebuffer's width and height |
| P5, P6 | its address, low word then high word |
| P7 | its bytes a row |

The checksum, 8 bits: the exclusive-or of P2's byte, the width's low byte,
the width's bits 11:8 (as a value 0 to 15), the same two of the height, the
same two of each aspect value, and the "size in pixels" bit (as a value 0
or 1). Pinedra's core shows a framebuffer of its own, so main reads these
whenever the checksum changes.

## 3. Control commands the core part answers

Here the whole first word is the command (the low byte, with the high byte
0, except where a row gives a high byte), and parameters are counted from
1: W1 is the word after the command.

Answers given **to the command word itself**:

| Cmd | Answer |
|---|---|
| 0x29 | 0xA0 + a 4-bit counter that goes up each time the core changes its own option word (then main reads the word with this same command, below) |
| 0x2B | 7 in bits 3:0 (features the scaler has; 6 when adaptive filtering is left out), bits 6:4 three option bits from the core |
| 0x2F | 1 (the core can show main's linear framebuffer) |
| 0x32 | 1 if the core's video goes through the gamma table |
| 0x36 | an 8-bit "show info box number n" request from the core, once (0 when none) |
| 0x39 | 1 (the audio filter can be set) |
| 0x3E | 1 (there is a shadow mask) |
| 0x43 | 1 if the core wants F12 only with a modifier key |
| 0x3F | rumble strength for pad n, n in the command's high byte (0–5) |
| 0x16, 0x17, 0x18, 0x3C | disk image and file upload requests: not described yet; a core without them answers 0 |

Commands with parameters:

| Cmd | Parameters and effect |
|---|---|
| 0x01 | W1 = the configuration word (2.1); the core part takes bits 1:0 (buttons), 4 and 10 from it |
| 0x02, 0x03, 0x10, 0x11, 0x12, 0x13 | the buttons of pad 0, 1, 2, 3, 4, 5: W1 the low 16 bits, W2 the high 16 |
| 0x04 | mouse: W1, W2, W3 carry the three bytes of a PS/2 mouse packet in their low bytes (buttons and signs, x, y); the high bytes carry extras (wheel and more buttons: 13.4). A word whose high byte is 0xFF means "ignore this transaction". The packet is complete when the transaction ends. |
| 0x05 | keyboard: each word's low byte is one byte of a PS/2 scan code (set 2) sequence, in order; high byte 0xFF = ignore. When the transaction ends the last bytes form one key event: the code, whether it is a release (preceded by 0xF0) and whether it is extended (0xE0). Print Screen and Pause arrive as their longer sequences. |
| 0x14 | read the core's configuration string: each parameter word answers the next character, 0 after the end. The string names the core and lists its OSD lines (section 7). |
| 0x1A | left stick or paddle: W1 low nibble = pad number (15 = "paddle or spinner", then the next nibble says which), W2 = x in the low byte and y in the high byte, signed |
| 0x3D | right stick: W1 = pad number, W2 as above |
| 0x1F | answers, to each parameter word, the keyboard LEDs the core wants: for each of three LEDs a "the core sets it" bit and a state bit, in bits 5:0 (use at bit 0, 2, 4; state at 1, 3, 5), bits 7:6 = 1, bit 8: the core accepts PS/2 commands. A core that leaves the LEDs alone answers 0x40. |
| 0x22 | real-time clock: W1–W4, 64 bits, BCD (seconds, minutes, hours, day, month, year, weekday); taken when the transaction ends |
| 0x24 | Unix time: W1, W2, 32 bits; taken when the transaction ends |
| 0x23 | video measurements: W1–W18 answer what the core's video looks like, so that main can set the scaler (3.1) |
| 0x29 | W1–W8 answer the core's option word, 128 bits, low word first |
| 0x1E | main sets the core's option word: W1–W8, 128 bits, low word first |
| 0x2E | W1 answers a 16-bit mask that hides OSD lines |
| 0x31 | W1 = the size of the SDRAM module main found |
| 0x32 | W1 bit 0: gamma on |
| 0x33 | gamma table: each word's high byte is an index, its low byte a value, in groups of three for red, green, blue |
| 0x3B | serial port: W1 low byte = mode, W2, W3 = speed (32 bits) |
| 0x1C, 0x1D, 0x21 | disk images, PS/2 commands to the devices: not described yet |

### 3.1 Video measurements (command 0x23)

Main reads these whenever the core's video changes (it polls W1's counter)
and from them sets the scaler and reports the mode.

| Word | Answer |
|---|---|
| W1 | bits 7:0 a counter that goes up once the measured width or height (or the core's "new mode" signal) has changed and then stayed the same for 15 frames; bit 8: interlaced (one of the last two fields was an odd one); bit 9: the picture is rotated |
| W2, W3 | active pixels a line, counted in the core's pixel-clock enables on the frame's first active line (32 bits, low word first) |
| W4, W5 | active lines a frame (lines with data enable outside vertical sync; of both fields when interlaced) |
| W6, W7 | the time from one horizontal sync to the next, in cycles of a 100 MHz clock |
| W8, W9 | the time from one vertical sync to the next, in the same cycles |
| W10, W11 | the first active line's active time, in the same 100 MHz cycles (with W2 this gives main the pixel rate) |
| W12, W13 | the time of one HDMI frame, in the same 100 MHz cycles |
| W14, W15 | the first active line's active time in cycles of the core's video clock (not its enables) |
| W16 | video-clock cycles a pixel (the distance between two pixel-clock enables) |
| W17 | video-clock cycles from horizontal sync's end to the start of the active part |
| W18 | lines from the frame's start to the first active line (8 bits) |
| W19, W20 | **0.** Main reads two more words here (a count of video-clock cycles a frame, 24 bits) and, when they are 0, takes the video clock for command 0x41 from W14 and W10 instead: section 19.2 says why ours must stay 0. |


## 4. Other lines between the FPGA and the HPS

- **Interrupts to the HPS:** line 0 is HDMI's vertical sync, line 1 the
  core's video sync. Linux's drivers for the framebuffer use them.
- **Serial port:** one of the HPS's UARTs is routed into the FPGA and on
  to the core, not to pins (13.1).
- **Memory:** the FPGA reads and writes the HPS's DDR3 through the
  FPGA-to-SDRAM ports. Pinedra's own use of them is described in
  [`doc/CORE.md`](CORE.md); the video port's in 9.3, the audio ring's in 10.3.

## 5. What Pinedra needs of all this

A first working core needs far less than the whole:

- the word bus, the identity word, the reset request;
- 0x01, 0x20 (with the PLL), 0x27, 0x37, 0x40, 0x42 and 0x30 of section 2,
  and the rest accepted and ignored;
- of section 3: the configuration string, the option word both ways, the
  pads, sticks, mouse and keyboard (they feed the input bridge,
  [`doc/CORE.md`](CORE.md) §6), the video measurements, and the fixed answers;
- the OSD overlay on both outputs;
- HDMI output of the core's framebuffer at the mode main sets, and the
  analog output with direct video and 15 kHz (required: never dropped).

Not needed: disk images, file upload, SDRAM, gamma, shadow masks,
composite/S-Video, the serial port, the real-time clock.

## 6. The OSD overlay

Main draws its menu (and its info boxes) itself, as a 1-bit picture, and
sends it to the FPGA, which lays it over the video. There are two overlays
with the same behaviour, one on the HDMI path and one on the analog path,
each with its own target (1.2); main usually addresses both at once. The
FPGA never interprets the picture.

### 6.1 The picture

- 256 pixels wide. 64 pixels high (8 text rows of 8 pixels) in the ordinary
  form, 128 high (16 rows) in the "tall" form.
- Stored as 4096 bytes: byte number `row * 256 + x` holds the 8 pixels of
  column x in text row `row` (row 0 at the top), **bit 0 the topmost
  pixel**, a 1 bit a lit pixel.

### 6.2 Commands

The command is the low byte of the transaction's first word; the following
words carry one byte each in their low byte.

| Command | Meaning |
|---|---|
| 0x20 – 0x3F (bits 7:5 = 001) | **write**: bits 4:0 are a text row; the following bytes go into the picture from that row's first byte on, one after another (256 a row; main may run on into the next rows). If bit 3 is set (rows 8 to 15 and up), the overlay is in the tall form from then on. |
| 0x40 – 0x4F (bits 7:4 = 0100) | **show or hide**, bit 0: 1 = show, 0 = hide. Takes effect when the transaction ends. Hide also ends the tall form. With show, bit 2 = "info box": a small box at a given place instead of the centred menu (parameters below). |

Parameters of show (words after the command; only needed for an info box):
P0 x position, P1 y position (12 bits each, in overlay pixels from the
picture's top left), P2 width and P3 height in units of 8 pixels (6 bits
each), P4 the turn for a screen that stands on its side (2 bits, sent with
every show: bit 0 = the overlay is turned by a quarter, bit 1 = which way.
Main sends 3 for `osd_rotate=1`, 1 for `osd_rotate=2` and 0 for none;
section 31).

**"The menu is open"**: the FPGA tells the core whether the menu is shown,
so that a core may pause. It is 1 after a show command with bits 2 and 3
both 0, and 0 after hide (an info box does not count). Pinedra's core gets
this signal; it currently has no use for it beyond what [`doc/CORE.md`](CORE.md)
says.

### 6.3 Where and how large it is shown

This is what players are used to; it is not checked by main, so the new
overlay may differ where that is an improvement.

- **Horizontally:** an overlay pixel is 1/512 of the active width (rounded
  down to whole output pixels, at least 1), so the 256-pixel menu takes
  about half the screen's width, centred.
- **Vertically:** an overlay pixel is n output lines, n chosen by the
  active height: fewer than 320 lines 1, fewer than 640 2, fewer than 960
  3, fewer than 1280 4, more 5; on a picture of 128 lines or fewer the
  menu is shown at half height (every second row). Centred.
- **An info box** is placed at (x, y) times the same pixel size from the
  top left, with the width and height given.
- **On a turned screen** (the show command's P4) the overlay is turned with
  it: section 31.
- **Look:** inside the overlay's area the video is dimmed to an eighth and
  tinted; lit pixels are bright. The colours are the core's own choice
  (Pinedra: free, `doc/BRANDING.md` applies).
- Showing and hiding change at a frame's start, not in the middle of one.
  With interlaced video the overlay is updated every second field only.

## 7. The configuration string and the option word

The FPGA only stores the string (command 0x14, section 3) and holds the
option word; **main interprets both**. So this part needs a ROM, a 128-bit
register main writes (0x1E), and the path for the core to change it
(0x29). The string's content stays ours: `fpga/confstr/*.txt` and
`fpga/mkconfstr.py`, which are our own files and are kept.

What the string looks like (the form main documents for core authors; ASCII,
entries separated by `;`, ended by a zero byte, at most 1024 bytes here):

| Entry | Meaning |
|---|---|
| first field | the core's name: main shows it and names the core's settings files after it |
| second field (empty in ours) | options for the core as a whole |
| `-` | a separator line in the menu |
| `O[h:l],Label,Choice 0,Choice 1,…` | a menu line that sets bits h..l of the option word to the choice's number; `O[n],…` for one bit |
| `J,name,name,…` | the names of the pad's buttons, in the order of the bits main sends (section 3, pad commands; the first four bits are right, left, down, up, then the buttons in this order) |
| `jn,name,…` | which button names of a standard pad the first ones map to by default |
| `I,text,…` | texts of info boxes the core can ask for (0x36); none in ours |
| `V,text` | a version text shown in the menu's footer |

From the core's identity level 22 the string's memory has a write port
(`fpga/own/conf_rom.sv`: `we`, `wa`, `wd`, through `ctl_core.sv`'s
`str_we`, `str_wa`, `str_wd`): the core writes a program's own menu lines
over the string from character 96 on, and the port takes nothing below
that address, where the core's name and its own first lines stand
(`fpga/mkconfstr.py` lays the string out so, at the line `@lines` of the
text file). Main reads the string again each time it builds the menu, so
the lines show without anything new on main's side. Main finds the item of
a chosen line by counting every item that begins with a letter, drawn or
not: the items it does not draw (`J`, `jn`, `V`) stand at the string's end,
behind every line, or each choice would land on another item
([`doc/CORE.md`](CORE.md) section 6).
The memory is the same block as before, initialized from the same file, and
`quartus_cdb --update_mif` still swaps the string of a finished compile.
[`doc/CORE.md`](CORE.md) §6, "A program's own OSD lines".

The option word: 128 bits, 0 after power-up; main loads the saved value
when the core starts and writes the whole word after every change in the
menu. Bit 0 is by convention "reset" (main pulses it for a reset entry;
ours has none). Pinedra uses bits 6:1 for its video options and passes
bits 63:0 on to the ARM side ([`doc/CORE.md`](CORE.md) §6, control block 0x2010);
which bit means what is in `fpga/confstr/pinedra.txt`.

## 8. The HDMI pixel clock and a change of mode

The HDMI pixel clock comes from a PLL of its own, fed by the board's 50 MHz
clock (`FPGA_CLK1_50`), whose counters main sets for every mode through
Intel's **PLL Reconfig** block (the IP "Altera PLL Reconfig" for Cyclone V,
in its default "waitrequest" mode; a fractional PLL, since most pixel
clocks need a fractional multiplier). Both blocks are generated from
Intel's IP catalogue; nothing of them needs writing.

- The groups of three words of command 0x20 (2.2) are single writes to that
  block's Avalon port: a 6-bit address and 32 bits of data. Main sends
  Intel's register numbers and values as that IP documents them (the M, N
  and C counters, the fractional part, bandwidth and charge pump). The
  FPGA passes them on unchanged, one at a time, each as it arrives.
- The FPGA itself adds the last write, which starts the reconfiguration:
  **address 2 ("start"), data 0**. It is issued once the mode is complete
  and main has sent the configuration word (0x01) after it: at once if no
  mode was running before, otherwise at HDMI's next vertical sync, so the
  old picture ends on a frame boundary.
- When the block's wait signal falls after that write, the PLL has the new
  clock; from then on the new timing (P0–P7) applies.
- Power-up default, before main says anything: 1920 × 1080 at 60 Hz
  (148.5 MHz). Main always sends its own mode soon after the core starts.

So the order of a mode change as main does it: command 0x20 with the
timing and the PLL values, then command 0x01. Until 0x01 arrives the
output keeps running on the old clock.

"Low latency" (bit 15 of P8) asks the FPGA to trim the pixel clock
continuously so that HDMI's frame rate follows the core's (MiSTer.ini's
`vsync_adjust=2`). Pinedra does not use it (its HDMI path shows a
framebuffer; [`doc/CORE.md`](CORE.md) §5): accept the bit and ignore it.

To be confirmed on the device before relying on it: the exact register
numbers main writes (a capture of one mode change settles it).


## 9. HDMI output

### 9.1 The pins

The DE10-Nano's HDMI transmitter (an ADV7513) takes parallel video: 24 data
lines (R 23:16, G 15:8, B 7:0), horizontal sync, vertical sync, data
enable and the pixel clock. The clock pin is driven through a DDR output
cell so that it is the **inverse** of the clock the data is registered
with: the transmitter then samples in the middle of a pixel.

The transmitter is set up **by main alone**, over I2C: the HPS's I2C
controller is routed through the FPGA to the two HDMI I2C pins. The FPGA
only wires it: each line is pulled low when the controller's output-enable
for it is active and left floating otherwise, and the pin is fed back as
the controller's input. The transmitter's interrupt pin is an input the
framework does not use.

(HDMI audio: section 10.)

### 9.2 What is shown

Three sources, by the configuration word (2.1) and command 0x2F:

1. **Main's linear framebuffer**, when 0x2F enabled it. (Linux's console
   and main's own full-screen pictures. A game core is rarely asked for
   it; a first version may leave it out and answer 0 to the core-part
   command 0x2F, which is expected to tell main it is not there: to be
   confirmed on the device.)
2. **Direct video**, when configuration bit 10 is set and bit 12 is not:
   9.4.
3. Otherwise **the core's picture, scaled into the mode main set**. For
   Pinedra that is always the core's framebuffer in DDR3 (it does not send
   its 15 kHz video through a scaler).

### 9.3 The core's framebuffer on HDMI

The core gives: enable, width, height, the address in DDR3, the bytes a
row, and a format. Pinedra's is fixed: 32 bits a pixel, bytes B, G, R, x in
memory (the little-endian word 0x00RRGGBB), any width and height up to
1920 × 1080, rows `stride` bytes apart. Other formats (8 bits with a
palette, 16 bits, 24 bits, the red-blue order the other way) exist in the
interface (2.5's format field) and are not needed.

**Where on the screen.** With W × H the mode's active size (P0, P4), and
the sizes main may have set (0x27 height, 0x37 width; each only counts when
it is not 0 and smaller than the mode's):

- the area to fill is `aw × ah`, the set sizes or else W × H;
- with "free scale" (0x37 bit 15), or when the core gives no aspect ratio,
  the picture fills `aw × ah`;
- when the core gives a size in pixels instead of a ratio (2.5, bit 12),
  the picture has that size, cut down to `aw × ah` where larger;
- otherwise, with the core's ratio `ax : ay`: the picture is as large as
  fits into `aw × ah` with that ratio (width `ah * ax / ay` if that fits,
  else height `aw * ay / ax`), integer division;
- the picture is centred in W × H; everything around it is black.
- With pixel repetition (P0 bit 15) every horizontal figure of the picture
  counts double pixels.

Pinedra gives its framebuffer's own width and height as the ratio, so with
main's defaults a 640 × 480 picture fills a 4:3 area of the screen.

**How it is scaled.** Command 0x2B's value 0 asks for nearest-neighbour
pixels, anything else for a filtered picture (for main's linear
framebuffer its own "filtered" bit decides instead), whose filter main
loads with 0x2A (a table for a polyphase filter; its layout is not described yet).
Since 2026-11-24 section 24 asks for that table and for the shadow mask.
What players choose in MiSTer.ini (`vscale_mode`, the filter files) acts
through these two. A new scaler may offer nearest and one good filter of
its own and ignore the table; say so in the release notes if it does.

**When the address is taken.** The framebuffer's address, size and format
are sampled once a frame, in the vertical blank, and that framebuffer is
read for the whole frame. The core is told when the output is in its
vertical blank (a level, high during the blank; its exact edges are not
described yet), and Pinedra's core relies on both: it changes the address
only outside that blank's sampling point and does not draw into the
framebuffer the output reads ([`doc/CORE.md`](CORE.md) §5, "Framebuffers on screen").
A new output stage may define this handshake more simply (for example:
"the address is sampled at the start of the blank; `taken` pulses with the
address that was sampled"), as long as CORE.md is changed with it.

**Reading the memory.** Through the FPGA-to-SDRAM port for video (128 bits
wide, addresses in 16-byte words, bursts). The GPU uses the other ports
heavily: the existing scaler had to read in bursts of 2 KB to keep up at
1280 and 1920 pixels a line (with 256-byte bursts HDMI tore while the GPU
was busy). Plan the line buffers for that.

**Black-out and freeze.** The core can ask for a black picture (Pinedra:
until its first frame is finished) and, in the interface, for a frozen
one (not used).

### 9.4 Direct video

For a DAC on the HDMI socket that turns the digital signal into analog
video for a CRT. With configuration bit 10 set (and bit 12 not):

- the HDMI pixel clock is **the core's video clock**, not the HDMI PLL's
  (switched with a glitch-free clock multiplexer);
- data and syncs are the analog output's, after its OSD overlay: the
  core's own video, 15 kHz included, untouched by any scaler;
- horizontal sync is composite sync when configuration bit 3 is set;
- data enable is made up, since the core's blanking need not suit a
  transmitter: low during horizontal sync and for four pixels after it,
  and vertically high from the first line after vertical sync's end until
  three lines before the next vertical sync starts (the distance measured
  on the frames before).

Main is expected to set the transmitter up for this mode by itself (it
owns the I2C); to be confirmed on the device.

## 10. Audio

### 10.1 What has to come out

A stereo stream of 16-bit signed samples at 48 kHz (96 kHz when
configuration bit 6 is set), on three outputs at once:

- **HDMI:** I2S to the transmitter. Standard I2S: 16 bits a channel, most
  significant bit first, 32 bit clocks a frame (1.536 MHz at 48 kHz), the
  word-select line low for the left channel, each word starting one bit
  clock after the word-select edge. Data and word select change one
  audio clock (40.7 ns) before the bit clock's falling edge, as in MiSTer's
  framework, never on the same clock: from core 1.6.2, after I/O boards
  with their own DAC (MiSTer Pi's AV board, the A/V Pro 9.2) played static
  with the sound when the three adjacent pins switched at once (1.6.1)
  and nothing at all (1.6.0). The transmitter also gets a master
  clock: the audio clock itself, 24.576 MHz, from a PLL of its own fed by
  the board's third 50 MHz clock (`FPGA_CLK3_50`; a fixed Intel PLL).
- **S/PDIF** (the optical/coaxial output of the I/O board): the standard
  consumer format, same samples.
- **Analog** (the I/O board's 3.5 mm jack): one pin a channel, a 1-bit
  sigma-delta stream of the sample (made unsigned by inverting its top
  bit), which the board low-passes.

On boards with the "digital I/O" switch set differently the three audio
pins carry the I2S lines instead (word select on the S/PDIF pin, data on
the right pin, bit clock on the left pin): 12.2 and 12.4.

The three pins come from registers on the audio clock placed in the pins'
I/O cells (from core 1.6.1, as MiSTer's framework since 2026-10-16): driven
through logic alone, their timing changed with each placement of the core,
which made the analog jack crackle there, and they carry the I2S of an
expander board's DAC (the A/V Pro 9.2's).

### 10.2 Where the samples come from

Two sources, added together with saturation:

1. **The core's own audio.** Pinedra's core has none (the existing build
   leaves that path out), so the filter of command 0x39 and the core's
   "mix" request have nothing to act on. Accept 0x39; build no filter.
2. **Linux's audio**: the ring below. This is all of Pinedra's sound: the
   games play through SDL's "mraudio" driver or ALSA, both of which end in
   this ring (`ports/README.md`).

Then the volume of command 0x26: bit 4 set = mute; otherwise the sum is
shifted right by bits 3:0 (each step halves the level).

### 10.3 The ring Linux writes

Linux's sound driver keeps a ring of samples in the HPS's memory and tells
the FPGA where it is and how far it has written, over the **HPS's SPI
master**, whose lines are routed into the FPGA (clock, data out, data in,
one select; the FPGA is the slave).

**One SPI message** (select low for its length): 128 bits (16 bytes),
bytes in order, each byte most significant bit first. The first 12 bytes
from the driver form three little-endian 32-bit numbers; the last 4 carry
nothing the FPGA uses:

| Number | Meaning |
|---|---|
| 1 | the ring's address in memory, in bytes |
| 2 | the ring's length in bytes (at most 512 KB) |
| 3 | the write position: a byte offset into the ring, behind the last sample written |

All three are multiples of 8; the low three bits are not used. The values
are taken when the 128th bit has arrived; a shorter message changes
nothing. (The three values cross into the
audio clock: take them only when two samples of them agree.)

During the same message the FPGA answers, 32 bits repeated for as long as
the driver clocks, bytes in order, most significant bit first, of one
little-endian number captured while the select was high: bits 7:0 zero,
bits 10:8 the "hurry" code (below), bits 26:11 the FPGA's **read
position** in units of 8 bytes. So the number shifted right by 8 is the
read position in bytes with the hurry code in its low three bits.

**The ring's content:** entries of 8 bytes, each two stereo frames: bits
15:0 the first frame's left sample, 31:16 its right sample, 47:32 and
63:48 the second frame's. The FPGA reads one entry at a time through an
FPGA-to-SDRAM port (a single 64-bit read at address + read position) and
plays its two frames, then advances the read position by one entry,
wrapping at the length.

**Behaviour:**

- When the read position equals the write position there is nothing to
  play: the output stays at the last sample, and the fill estimate and
  hurry code go to 0.
- The first time data appears after a reset the read position jumps to the
  write position (what was in the ring before is not played).
- **Rate matching.** The FPGA's 48 kHz comes from its own clock, the
  driver's pace from Linux's. The FPGA plays slightly faster the fuller
  the ring is: 48,000 Hz plus 64 Hz times the hurry code, which is 0, 1, 2
  or 4. Rising: 1 from 16 KB of unplayed data, 2 from 64 KB, 4 from
  128 KB. Falling: back to at most 2 below 32 KB, at most 1 below 8 KB, 0
  below 1 KB. The driver reads the code back and may use it; Pinedra's
  SDL driver paces itself by the read position (`ports/README.md`,
  "mraudio").

## 11. Analog video output

The I/O board's VGA socket: 6 bits each of red, green and blue (the top 6
of 8), horizontal sync, vertical sync. Analog video must keep working in
every release, 15 kHz included ([`doc/CORE.md`](CORE.md) §7 has Pinedra's own
scanout, which produces the video described here as "the core's").

### 11.1 What is shown

| Configuration (2.1) | Picture | Clock |
|---|---|---|
| neither bit 2 nor bit 12 | the core's own video, after its OSD overlay | the core's video clock |
| bit 2 (`vga_scaler=1`) or bit 12 | the HDMI path's picture, after its OSD overlay | the HDMI pixel clock |

The core can also ask for the analog output to be switched off (black, the
sync pins high): Pinedra never does.

### 11.2 Signals at the pins

- **Sync pins are active low** for the core's own video: the pin is the
  inverse of the core's positive sync pulse. When the scaler's picture is
  shown, the mode's polarity bits (2.2: bit 15 of P2 and of P6) invert
  that: bit set = positive pulses at the pin. (As far as read, this is the
  only place those two bits act; the HDMI transmitter gets positive
  pulses.)
- **Composite sync** (configuration bit 3): the horizontal sync pin
  carries composite sync and the vertical sync pin stays high. Composite
  sync is horizontal sync with its sense reversed during vertical sync, so
  that a pulse edge still comes once a line there (a TV's line oscillator
  keeps its lock). A plain exclusive-or of the two syncs is the simple
  form; the existing output additionally keeps the pulses' timing even
  through the vertical sync, and a CRT is the judge of a new one.
- **YPbPr** (configuration bit 5): the three colour outputs carry Pr on
  the red pins, Y on the green pins, Pb on the blue pins, from the usual
  standard-definition matrix: Y = 0.299 R + 0.587 G + 0.114 B,
  Pb = 128 − 0.169 R − 0.331 G + 0.5 B, Pr = 128 + 0.5 R − 0.419 G −
  0.081 B, each limited to 0–255. Sync as above (a TV takes it from Y's
  cable through sync on green, or from composite sync, depending on the
  board and cable).
- **Sync on green** (configuration bit 9) and the **pixel clock pin** some
  I/O boards have depend on the board's generation: 12.3, 12.4, 12.6.
- **Everything analog goes high-impedance** when the board's "digital I/O"
  switch is set (IN bit 28) or the I/O board signals that it is absent:
  those pins then belong to a second SD card or other hardware.

### 11.3 What Pinedra needs of it

RGB with separate or composite sync and YPbPr, from the core's own video,
at 31 kHz and 15 kHz, with the OSD on it; and the scaler's picture on the
analog output for `vga_scaler=1` (players with a VGA monitor use it; its
loss would need a decision). Since 2026-11-15 also colour for composite
and S-Video screens (command 0x41, section 19: a player's CRT showed our
picture in black and white). Since 2026-12-27 also the subcarrier output,
for boards with an encoder chip of their own (section 32). Not needed:
scanline and shadow-mask effects.

A second interrupt line to the HPS (section 4) pulses once a frame of the
core's video, a settable number of lines (command 0x38) before the frame's
first line; main uses it for a feature Pinedra dropped (`vsync_adjust`).
Drive it once a frame at the vertical sync.

## 12. The board

The DE10-Nano (FPGA: Cyclone V SE, 5CSEBA6U23I7) with MiSTer's add-on
boards. Pin locations are the hardware's (Terasic's board, the MiSTer I/O
boards' published schematics). All of them are 3.3 V LVTTL.

### 12.1 Pins

| Function | Signal: pin |
|---|---|
| Clocks, 50 MHz | CLK1 V11 (HDMI PLL's reference, PLL reconfiguration), CLK2 Y13 (system: buttons, reset timing, the core's PLL), CLK3 E11 (audio PLL) |
| HDMI video | clock AG5, data enable AD19, hsync T8, vsync V13, interrupt (input) AF11; data 0–23: AD12 AE12 W8 Y8 AD11 AD10 AE11 Y5 AF10 Y4 AE9 AB4 AE7 AF6 AF8 AF5 AE4 AH2 AH4 AH5 AH6 AG6 AF9 AE8 (0–7 blue, 8–15 green, 16–23 red). Use the pins' output registers for data, enable, syncs and clock. |
| HDMI control and audio | I2C clock U10, I2C data AA4; I2S data T13, word select T11, bit clock T12, master clock U11 |
| Analog video (I/O board) | red 0–5: AE17 AE20 AF20 AH18 AH19 AF21; green 0–5: AE19 AG15 AF18 AG18 AG19 AG20; blue 0–5: AG21 AA20 AE22 AF22 AH23 AH21; hsync AH22, vsync AG24; "board enable" (input, active low, pull-up) AH27. 8 mA drive. |
| Analog audio (I/O board) | left AC24, right AE25, S/PDIF AG26. 8 mA drive. |
| I/O board LEDs and buttons | LED user Y15, LED disk AA15, LED power AG28; button user AH24, OSD AG25, reset AG23 (inputs, pull-ups) |
| Second SD card / shared pins | data 0–3: AF25 AF23 AD26 AF28; command AF27; clock AH26 (pull-ups on data and command, maximum drive) |
| "Alternative" I/O | SD chip select AE15, SD data in AH8, SD clock AG8, SD data out U13; card detect / S/PDIF AH7; expander I2C clock U14, data AG9 (pull-ups, maximum drive) |
| User port (the USB-3-style socket) | lines 0–6: AG11 AH9 AH12 AH11 AG16 AF15 AF17 (pull-ups, maximum drive) |
| ADC (I/O board) | convert U9, clock V10, data to ADC AC4, data from ADC AD4 |
| DE10-Nano's own | keys 0, 1: AH17 AH16; switches 0–3: Y24 W24 W21 W20; LEDs 0–7: W15 AA24 V16 V15 AF26 AE26 Y16 AA23 |
| SDRAM module (not used by Pinedra) | address 0–12: Y11 AA26 AA13 AA11 W11 Y19 AB23 AC23 AC22 C12 AB26 AD17 D12; bank 0, 1: Y17 AB25; data 0–15: V12 E8 D11 W12 AH13 D8 AH14 AF7 AE24 AD23 AE6 AE23 AG14 AD5 AF4 AH3; byte masks low AG13, high AF13; clock AD20, clock enable AG10; write enable AA19, CAS AA18, chip select Y18, RAS W14 |

Pins Pinedra does not use, and what to drive on them (as its core does
today): SDRAM chip select, RAS, CAS, write enable and both byte masks
high, clock, clock enable, address and bank low, data lines released; the
ADC's four lines released; the user port's seven lines released.

The HPS's own pins (its DDR3, SD card, Ethernet, USB) are not the FPGA's
concern; the HPS component (Intel's, generated for this board) brings the
FPGA-side ports: the two general-purpose words (section 1), the
FPGA-to-SDRAM ports, the interrupts, and the peripherals routed into the
FPGA (the I2C for HDMI, the SPI for audio, one UART).

### 12.2 The DE10-Nano's own keys, switches and LEDs

- **Key 0** acts as the OSD button, **key 1** as the user button (both low
  when pressed), together with the I/O board's buttons.
- **Switch 0:** the analog audio pins carry I2S instead (10.1).
- **Switch 1:** the user port's lines 2, 4 and 5 carry I2S data, bit clock
  and word select (for an I2S DAC there) instead of the core's lines.
- **Switch 2:** "there is no card in the second SD slot" whatever its
  detect line says (for boards without that line).
- **Switch 3:** "digital I/O": no analog video and audio on the I/O
  board's pins (IN bit 28, section 1; 11.2).
- **LEDs:** bit 0 the core's "user" LED, bit 2 the disk LED (the core's, or
  main's request on OUT bit 29), bit 4 the power LED, bit 6 "the HDMI
  clock is locked"; the others dark. Main can take any of the eight over:
  command 0x25's high byte says which, its low byte gives their state.
  Pinedra lights "user" and "disk" while it renders.

### 12.3 The I/O board's buttons and LEDs

Two generations of I/O boards exist; the FPGA finds out which it has by
whether the expander of 12.4 answers.

**Without an expander (older boards):**

- The three button pins are low when pressed. They are ignored when the
  board-enable pin says no board is there, while switch 3 is set, and
  after the FPGA is loaded until all three have been up for about 1.3 s.
- The LED pins are driven low to light an LED and released otherwise,
  the "user" LED's too. (It is with an expander that this pin carries the
  analog pixel clock instead: section 15, 14 and section 16, 2. An earlier
  version of this sentence had it the other way round.)

**Both:** the user and OSD buttons (from either source, or the board's own
keys) are debounced: sampled every 2 ms, a new state counts after eight
equal samples. They go to main (IN bits 30 and 29) and to nothing else;
main opens the menu. The **reset button**: section 12.5.

### 12.4 The I/O expander (newer boards)

An MCP23009 on the expander I2C pins, address 0x20, driven by the FPGA
itself at about 500 kHz. After power-up (a wait of about 1.3 ms) the FPGA
writes its registers once: direction 0xF8 (bits 2:0 outputs, 7:3 inputs),
input polarity 0x38 (bits 5:3 inverted), configuration register 0x24,
pull-ups 0xFF, everything else 0. Then, for ever, alternately:

- write the port register (0x09): bits 2:0 = the power, disk and user LED,
  0 = lit;
- read the port register: bit 7 = "no card in the second SD slot", bit 6 =
  the board's mode switch ("digital I/O", in place of switch 3), bit 5 the
  OSD button, bit 4 the reset button, bit 3 the user button (1 = pressed).
  The mode switch is taken only when two reads in a row agree (from core
  1.6.1, as MiSTer's framework since 2026-10-16): one misread "digital I/O"
  takes the analog picture and sound off.

Once a read has been answered the expander counts as present; until then
the older board's pins are used. With an expander present:

- the old LED pins have other jobs: the power LED's pin carries the analog
  output's data enable, the disk LED's pin carries the sync-on-green
  signal (composite sync, when configuration bit 9 is set), the user LED's
  pin the pixel clock as before;
- the analog audio pins always carry I2S (as with switch 0);
- the second SD card is on the "alternative" SD pins.

### 12.5 Reset

The reset button (I/O board pin or expander bit) resets the **HPS** (a
cold reset; the DE10-Nano has no other reset line the add-on boards can
reach), through the HPS component's cold-reset request.

Pinedra's rule, which stays: a core that is writing to DDR3 when the HPS
resets leaves the FPGA-to-SDRAM port broken until power is cut. So once
the button has been down for 10 µs the core is reset first (its bursts
end properly, the video output stops reading), and the HPS gets its reset
request 1 ms later, held while the button is down and for at least
100 ms. (`fpga/own/` must do this itself; the reasoning is in the
existing top level's Pinedra comment and in the project's notes of
2026-11-07, both ours.)

The core's own reset is the request main makes (section 1, OUT bits
31:30), or the button's, passed through the HPS component, which answers
with the reset the core and the memory ports use.

### 12.6 Pins with two uses on the older boards

The six second-SD pins: when there is no card in the second slot (its
detect line, or switch 2) or an expander is present, they carry the **two
low bits of each colour** for boards with 8-bit video DACs: clock and
command = green 1, 0; data 3, 2 = red 1, 0; data 1, 0 = blue 1, 0.
Otherwise they belong to the SD card (Pinedra has no use for it: leave
them released then). The card-detect / S/PDIF pin is an input for the
detect line on older boards; with an expander it carries S/PDIF, driven
low for a 0 and released for a 1.

The "alternative" SD chip-select pin, without an expander, is driven high
while sync on green is on and composite sync is low (older boards build
sync on green from it); released otherwise.

Whenever "digital I/O" is set or no I/O board answers, every pin of the
analog video, analog audio, I/O-board LED and second-SD groups is
released.

## 13. The HPS component and the glue around the core

Answers to the implementing session's questions of 2026-11-11. Of the
files in `fpga/` outside `sys/`: `files.qip` and `build.sh` are ours from
the first line and may be read (they only name framework files as paths,
and need rewriting for the new file set). `Pinedra_MiSTer.sv`,
`Pinedra.qsf` and `Pinedra.sdc` began as the framework's project skeleton
(the first has the framework's port list for a core, the others name its
internals): **leave them unopened**; this section says what they do.
`rtl/` (the core, the scanout, the input bridge, `fpga/rtl/pll/`) is ours
and read freely.

### 13.1 The HPS component

Intel's Cyclone V HPS, FPGA-side interfaces only (the HPS's own pins and
its boot are the board's and Linux's business). What is switched on:

| Interface | Setting and use |
|---|---|
| General-purpose words | both (section 1) |
| HPS-to-FPGA user clock 0 | on: 100 MHz from the HPS's PLL. Clocks the video memory port and the time measurements of 3.1. |
| HPS-to-FPGA reset | on (active low): the HPS holds it while it resets |
| FPGA-to-HPS cold reset request | on (active low): 12.5. The warm request is not used. |
| FPGA-to-HPS interrupts | on: line 0 and line 1 used (section 4) |
| FPGA-to-SDRAM | three Avalon-MM ports, each read and write, 8-bit burst count (below) |
| I2C routed to the FPGA | one controller: the HDMI transmitter's (9.1). Quartus placement `HPSINTERFACEPERIPHERALI2C_X52_Y60_N111`. |
| SPI master routed to the FPGA | one: the audio ring's (10.3). Placement `HPSINTERFACEPERIPHERALSPIMASTER_X52_Y72_N111`. |
| UART routed to the FPGA | one: placement `HPSINTERFACEPERIPHERALUART_X52_Y67_N111`. Its lines go **to the core**, crossed (the HPS's transmit to the core's receive, RTS to CTS, DTR to DSR), not to board pins; a core may bring them out on the user port. Pinedra does not use it: today the three lines toward the HPS (its receive, CTS, DSR) are simply held at 0, and nothing on the HPS uses that port; keep that. |
| The HPS-to-FPGA bridges (AXI) | not used |

(Section 4 said the UART is wired to the user port; that was wrong and is
corrected there.)

**The three memory ports:**

| Port | Width | Address counts | Clock | User |
|---|---|---|---|---|
| 0 | 128 bits | 16-byte words, 28 bits | the HPS's 100 MHz user clock | the video output's framebuffer reads (9.3) |
| 1 | 64 bits | 8-byte words, 29 bits | the core's 100 MHz clock | the GPU core, all of it (`rtl/core/ddr_arb.sv`: our own arbiter in front) |
| 2 | 64 bits | 8-byte words, 29 bits | the audio clock, 24.576 MHz | the audio ring's reads (10.3) |

Addresses are of the whole SDRAM from 0; the FPGA's half is 0x2000_0000 to
0x3FFF_FFFF in bytes ([`doc/CORE.md`](CORE.md) §5), and the audio ring lies where
Linux's driver says.

**Reset and the ports.** After the FPGA is loaded, everything is held in
reset for 2,000,000 cycles of the user clock (20 ms). The reset the core
and the ports' users see is: that start-up time, or the HPS's reset, or
the core reset request (section 1, and 12.5's button).

A port must never be left in the middle of a burst: if its user is reset
while a write burst is under way, or with read data still to come, the
port stops answering until power is cut (seen on the device, 12.5). So
between each user and its port sits a small stage that, when the reset
arrives, finishes what is under way by itself (the remaining beats of a
write burst written with no byte enabled, outstanding read data taken and
dropped) and only then lets the user side be reset. Write this stage from
this paragraph; a bench that resets at every point of a burst is its test.

### 13.2 The core's clocks and reset

- One integer PLL from the board's 50 MHz (CLK2): **100 MHz** (the design
  clock, SPEC D16) and **25 MHz**, phase-aligned (in our own framework
  Intel's generator's block from these settings, `fpga/own/ip/core_pll_u.v`,
  since 2026-11-14; the old framework's build keeps `fpga/rtl/pll/`). In our
  own framework it has a third output since 2026-11-17, 200 MHz for the
  core's `clk_2x`: section 22.
  The 25 MHz is the analog video clock; the scanout's outputs are 100 MHz
  registers that change every 4th clock (every 8th at 15 kHz), sampled by
  the 25 MHz clock with a pixel enable that is always 1 at 31 kHz and
  every second cycle at 15 kHz: from core 1.6.3 the cycle the core names
  (`vid_pe`, section 28), before it a clock that ran free.
- The core's reset: synchronous in the 100 MHz domain, three flip-flops
  from "reset from 13.1, or the PLL not locked".
- The system clock of section 1's word bus is this 100 MHz clock (both
  command parts run on it).

### 13.3 What is connected to `core_top`

Read `rtl/core/core_top.sv` for the ports; this is what the glue gives and
takes today.

| `core_top` | Connected to |
|---|---|
| memory port | port 1 of 13.1 |
| framebuffer address, width, height, bytes a row | the video output (9.3); format fixed (9.3); always enabled |
| "shown" (a first frame has finished) | the video output's black-out: black until it is 1 |
| HDMI vertical blank (input) | the video output's blank level (9.3) |
| "rendering" | the user LED and the disk LED (12.2) |
| analog video: 8-bit R, G, B, syncs, data enable, field, "15 kHz" | the analog output (section 11) and direct video (9.4) |
| "31 kHz" (input) | option bits 2:1 = 1, or bits 2:1 not 2 and configuration bit 4 (forced scan doubler) set: so "Auto" follows MiSTer.ini |
| "50 Hz", "lines", "vertical sync follows analog" (inputs) | option bits 5, 4:3, 6 |
| keyboard, mouse, mouse extras, pad 0's buttons and both sticks | the core part's inputs (section 3), in the forms of 13.4 |
| `pad_ev` (37 bits) | pads 1 to 5 (MiSTer's players 2 to 6) as events (section 27) |
| option word (input) | bits 63:0 of the option word (section 7) |
| `osd_hide` (output, 16 bits) | the answer to 0x2E (section 23) |
| `opt_set`, `opt_new` (outputs) | the core setting the option word's bits 63:0 (section 23) |
| `pic_fill` (output) | no aspect ratio reported for the picture: "Full screen" (section 26) |

Also in the glue:

- **The aspect ratio** given to the video output is the framebuffer's own
  width and height (square pixels), with the "size in pixels" bit 0. One
  exception since 2026-11-15, section 20: a framebuffer more than twice as
  wide as tall has pixels twice as tall, and the ratio is its width to
  twice its height.
- **A change of the framebuffer's width or height** toggles the "new
  mode" signal of the video measurements (3.1), so main picks the HDMI
  mode again. Since 2026-11-24 the core's `vid_retimed` pulse toggles it too
  (section 25). (Main's checksum of 2.5 cannot see such a change here: with
  the aspect equal to the size, the two cancel in the exclusive-or.)
- The core asks for no info box: answer 0 to 0x36. The menu lines it hides
  (0x2E) and the option word it may set come from `core_top` since
  2026-11-21: section 23.

### 13.4 The inputs' forms, as the input bridge takes them

(`rtl/core/input_bridge.sv` is ours; this is what feeds it.)

- **Keyboard**, 11 bits: bits 7:0 the scan code, bit 8 "extended" (the
  code came with 0xE0), bit 9 pressed (1) or released (0), bit 10 toggles
  with every event.
- **Mouse**, 25 bits: bits 7:0, 15:8, 23:16 the PS/2 packet's three bytes
  (buttons and signs, x, y), bit 24 toggles with every packet.
- **Mouse extras**, 16 bits: bits 7:0 the wheel's movement, signed; bits
  15:8 further buttons. In command 0x04 they arrive in the words' high
  bytes: W1's bits 14:8 are the wheel (7 bits, sign-extended to 8), W2's
  bits 11:8 the extras' bits 11:8, W3's bits 11:8 their bits 15:12.
- **Pad buttons**, 32 bits as main sends them (bit 0 right, 1 left, 2
  down, 3 up, then the buttons in the configuration string's order).
- **Sticks**, 16 bits each: x in the low byte, y in the high byte, signed.

### 13.5 The smaller questions

- **The audio SPI's clock:** both sides sample on the clock's **rising**
  edge. The FPGA's first answer bit is on the line from the moment the
  select goes low and each next one follows a rising edge; the select
  going high ends and resets the message. That serves SPI mode 0 and
  mode 3 alike; which idle level Linux's driver uses is not known here
  and does not matter to a slave built this way.
- **0x2B's answer** today is **0x46**: bits 3:0 = 6 (the existing scaler
  is built without its adaptive filter; with it the nibble is 7: bit 0 is
  that filter, the meaning of bits 1 and 2 is not known here), bit 6 = 1
  ("the core shows a framebuffer"), bits 5:4 = 0 (a scanline setting,
  forced to 0 while a framebuffer is shown). Answer 0x46 until the new
  video output is known to differ. (Since 2026-11-24: 0x42, section 24.2.)
- **0x2E** (menu mask): 0. **0x43** (F12 with a modifier): 0.
  **0x36** (info box): 0. **0x1F** (keyboard LEDs): 0x40.
- **0x2F to the core part:** today 1. See 9.2 before answering 0.

### 13.6 Quartus settings that are ours

The project's timing rules are in [`doc/TIMING.md`](TIMING.md) (ours). The settings
that carry them, to be set again in the new project file: device
5CSEBA6U23I7; optimisation for speed, "high performance effort", standard
fit, placement effort multiplier 2, router timing optimisation maximum;
**no register retiming and no combinational physical synthesis** (register
duplication on); no merging of shift registers across hierarchies; seed 4
for core 0.10.0 (a new top level needs its own sweep); a raw binary file
(`.rbf`) as output. Timing constraints: derive the PLL clocks and their
uncertainty; the core's two clocks (three with section 22's) are one related group, and
asynchronous to each of: the HDMI pixel clock, the audio clock, the audio
SPI clock, the HDMI I2C clock, the HPS's user clock, and the three 50 MHz
inputs; the video measurements read by main are quasi-static and not
timed. Constrain what the new top level adds in the same spirit, and say
in `doc/TIMING_LOG.md` what was cut and why.

## 14. Not described yet

In the order they will be written:

1. **The file channel** and disk images (only if a later need appears).
2. Variable refresh rate (the filter table: section 24), and every
   "not described yet" above.

## 15. Answers to the implementation's questions (2026-11-12)

To the seventeen questions of [`fpga/own/README.md`](../fpga/own/README.md), in its order, and the
open point of section 8. From the old framework's behaviour and from what
MiSTer's main program (its public source, the current master) sends. Where
the implementation's choice differs from the old behaviour it says
**differs**.

1. **The reset request after loading: set (differs).** The old framework
   holds its own start-up reset for about 20 ms after configuration, and the
   reset request is set by the start of any reset (the start-up one, or the
   HPS's reset output going active). So the core is held in reset from the
   first clocks until main releases it. Main releases it once, when it
   starts: it writes OUT as all zeros, reads the identity word with bit 31
   clear, then sets bit 31, which is code 2 after code 0. Afterwards main
   only ever sets code 1 (before it loads another core or restarts itself);
   it never writes code 2 from code 1. Each later identity read clears bit
   31 and sets it again, keeping bit 30: from code 2 that is 0 then 2 (the
   request stays clear), from code 1 it is 1 then 3 (it stays set).
2. **Keyboard, a word with the high byte 0xFF: the whole transaction is
   void.** That word and every later word of the transaction are not taken,
   and no key is handed over when the select falls. Main sends such a word
   alone, as a transaction of its own (a command to the keyboard, not a
   key). The same holds for the mouse: no packet is signalled.
3. **Print Screen and Pause (differs).** Main sends each key event's bytes
   in one transaction. When the select falls the old framework hands over
   one key: the last byte as its code; "released" when the byte before the
   last is 0xF0; "extended" when the byte before that pair (released) or
   the byte before the last (pressed) is 0xE0. Three exceptions, by the last
   four bytes of the transaction:
   - E0 12 E0 7C: code 0x7C, extended, **pressed** (Print Screen down);
   - 7C E0 F0 12: code 0x7C, extended, **released** (Print Screen up; main
     sends E0 F0 7C E0 F0 12);
   - F0 14 F0 77: code 0x77, extended, **pressed** (Pause; main sends E1 14
     77 E1 F0 14 F0 77 at the press and nothing at the release, so Pause is
     only ever pressed).
   The programs on the ARM get exactly these today.
4. **Mouse and pad with fewer words.** Mouse: the old framework takes the
   words that came (only the first three count) and signals a packet at the
   select's fall whatever their number, the bytes not sent keeping their
   last values; main always sends three words to a core like ours, so "no
   packet" for fewer cannot be told apart. Pad (0x02 and the other pads):
   one word changes the low 16 bits and leaves the high 16; main sends one
   word until a button above the sixteenth has been used once, and two words
   from then on.
5. **Right stick (0x3D): yes**, the pad's number is W1's low four bits and W2
   the value (low byte X, high byte Y, signed), as for 0x1A; W1's upper bits
   mean nothing here (in 0x1A they choose a paddle or spinner when the low
   nibble is 15).
6. **0x32 (gamma): 0 today.** The answer is 1 only with the framework's gamma
   block in the core, and Pinedra's core has none. With 0 main sends no gamma
   table and offers none.
7. **0x39 and 0x3E: 0 is the better answer while their data is ignored.**
   - 0x39: with a non-zero answer main sends the core's own volume as the
     first word of 0x39 (five bits, which the old framework's audio stage
     applies as an attenuation) and then an audio filter; bit 1 of
     the answer would offer a volume boost (not set today). With 0 main
     sends nothing by 0x39 and folds the core's volume into the master
     volume it sends by 0x26, so the menu's "core volume" keeps working
     without the filter stage. Answering 1 and ignoring the data loses the
     core's volume.
   - 0x3E: with 0 main offers no shadow masks and sends none. Answering 1
     keeps a menu entry that does nothing. (Since 2026-11-24 the mask is
     built and the answer is 1: section 24.)
8. **The framebuffer's format: 0x16 (binary 10110), as chosen.** 32 bits a
   pixel, blue in the lowest byte.
9. **Pixel repetition (differs): the FPGA's timing is not doubled.** With P0
   bit 15 set, P0 to P3 are still in pixels of one pixel clock each, and the
   PLL runs at the clock main names; main tells the HDMI transmitter to
   repeat every pixel itself and to double the clock (its mode 2560 × 1440 is
   1280 pixels a line at 120.75 MHz from the FPGA). The one thing the old
   framework does with the bit: it counts the screen as twice as wide when it
   fits the picture's aspect ratio into it, and halves the picture width it
   gets from that.
10. **96 kHz: as chosen.** The ring's data is always at 48 kHz (the Linux
    driver's rate; the reader's pace does not depend on the bit). The bit
    only makes the framework's audio outputs run at 96 kHz, each sample
    twice.
11. **The audio SPI.** The HPS is the master; the MiSTer's device tree gives
    the device at most 10 MHz, SPI mode 3 (the clock idles high, data is
    taken on its rising edges). The old framework takes the incoming bits
    with the SPI clock itself and has no demand on its rate; its answer is
    latched while the select is high. The time from the select's fall to the
    first edge is the HPS controller's, about half a clock period; not
    measured. The driver reads the position in a message of four bytes of
    its own and writes its numbers in another, of sixteen bytes (section 16,
    1; "twelve" in this place before 2026-11-13 was wrong).
12. **0x2B's answer, the low seven bits.** Bits 1:0: the filter table's
    protocol (2: the current one; 3: with a second, adaptive table; 1: an
    old one); bit 2: coefficients in full precision; bits 5:4: the core's
    scanline setting, with which main picks its "scanlines" vertical filter;
    bit 6: the core shows a framebuffer (main does not use it here). An
    answer of 0 makes main send neither the filter's number nor a table: so
    it has to stay non-zero for the number (which chooses nearest pixels
    here) to arrive. Today 0x46: protocol 2, full precision, no scanlines,
    a framebuffer. The tables then come by 0x2A and may be ignored.
    (Since 2026-11-24: 0x42, and the tables are used: section 24.)
13. **The core file: the old project sets nothing about it** but "write an
    .rbf": no compression setting, no configuration scheme, no other device
    option; the assembler's report lists no changed setting. The files are
    what Quartus 17.0 makes by default for this device, and they are
    compressed (their sizes differ from build to build). Main sets the
    FPGA manager up by the board's MSEL switches, which it reads; the
    existing compressed files load, so a compressed file with Quartus'
    default scheme is right.
14. **The pixel clock on the user LED's pin: as chosen.** The pin is the
    inverse of the clock the pixels change on: it rises in the middle of a
    pixel. Without an expander the pin is not a clock: it is pulled low
    while the user LED is to light and released otherwise; with the analog
    output switched off it is released.
15. **Sync on green (differs in both).**
    - With an expander, the disk LED's pin: with configuration bit 9 set it
      is the inverse of the composite sync, low during sync and high
      between; with the bit clear it is **low all the time**, not high.
    - Without an expander, the SD card's chip select pin: with bit 9 set
      (and the analog output on) the pin is driven **high outside the sync**
      and **released during the sync**; with the bit clear it is always
      released. It is never driven low.
    The composite sync meant here is the one of the picture the analog pins
    show (the scaled one with `vga_scaler` or the framebuffer on the analog
    output).
16. **W18 (differs): counted from the vertical sync's end.** The count is
    cleared when the vertical sync ends, goes up at every end of a
    horizontal sync, and is taken when the first active pixel after that
    comes. The line whose sync end comes just before the first active
    pixel is counted.
17. **The UART's other inputs.** Today carrier detect is tied to the same
    signal as "data set ready" (the core's DTR output), ring is not
    connected, and Pinedra's core drives its three outputs low: the HPS sees
    clear-to-send, data-set-ready and carrier detect at 0 (asserted) and
    its receive line at 0 too (a constant break). Nothing on the MiSTer uses
    that port with Pinedra. A receive line at 1 (idle) is the sane value;
    the rest may be held either way.

**Section 8's open point, the PLL's registers.** Main sends six writes with
every mode, as groups of three words (the address word has bit 14 set, and
the first one bit 15 when it asks for low latency; only the low six bits are
the address): address 4, the M counter; 3, the N counter, always 0x10000
(bypassed); 5, the C counter; 9, the charge pump, 2; 8, the bandwidth, 7;
7, the fraction (32 bits). A counter's value is its high and low counts in
bits 15:8 and 7:0, with bit 17 set for an odd division. One write is not in
section 8: **the old framework itself writes address 0, data 0 (the reconfig
block's mode register: "waitrequest" mode) when a mode's first timing words
arrive**, before main's six; then main's six as they come; then its own
start write (address 2, data 0) as section 8 says.

## 16. Answers to the five points left open (2026-11-13)

To "What the answers leave open" in [`fpga/own/README.md`](../fpga/own/README.md), in its order.
From the old framework's behaviour and the Linux sound driver's source
(MiSTer's kernel, public). All five confirm the implementation's choice.

1. **The sound driver's SPI messages: as chosen; section 15, 11 named the
   wrong length.** The driver's write is one message of **sixteen** bytes:
   the three numbers of section 10.3 and a fourth 32-bit word it leaves at
   zero. Its read of the position is a message of its own, four bytes, in
   which it sends nothing of meaning. The old framework counts the bits of
   one message only: the count starts again whenever the select is high,
   never across messages. It takes the three numbers at a message's 128th
   bit, from the message's first twelve bytes, so only the write message
   ever sets them; the read message's 32 bits end far short of that and
   change nothing. Taking the numbers at the 96th bit gives the same three
   numbers from the same bytes, and nothing from the read message either.
   The one case that would differ, a message of twelve to fifteen bytes,
   the driver never sends. The answer on the data-in line is the 32-bit
   number of section 10.3 repeated every 32 bits for as long as the driver
   clocks, in the write message too (where the driver does not look at it).
2. **The user LED's pin: section 15, 14 is right, and section 12.3's
   sentence in brackets was wrong** (corrected there now). With the analog
   output switched off the pin is released, with or without an expander.
   With it on:
   - with an expander the pin is a clock all the time: the inverse of the
     clock the analog pins' pixels change on (it rises in the middle of a
     pixel), whatever the user LED is meant to show;
   - without an expander the pin is never a clock: it is held low while the
     user LED is to light and released otherwise.
3. **W18, a horizontal sync that ends on the very clock the vertical sync
   ends: not counted, as chosen.** In the old framework the clearing wins
   on that clock: the count is 0 after it, and the next horizontal sync's
   end makes it 1. Two things that go with it, as the old one has them: the
   horizontal sync's end, the vertical sync's end and the first active pixel
   are all looked at on the core's pixel-clock enables, not on every clock
   of the video clock; and the count (like the other measurements of a
   frame) starts anew only at the end of a vertical sync whose field is not
   the second one (the field signal low there): with the scanout's
   interlaced modes once a frame, not once a field.
4. **A width main has set (0x37) with pixel repetition: in the mode's
   pixels, as chosen.** The old framework compares the value with the mode's
   active width as main sent it (one pixel clock a pixel) and, when it is
   not zero and smaller, uses it in the mode's place as the width the
   picture may take. With pixel repetition that width is then doubled for
   the fit of the aspect ratio, exactly as the mode's own width would be,
   and the width that comes out of the fit is halved again; the picture is
   centred in the mode's width. The height (0x27) works the same way without
   any doubling: lines, used when not zero and smaller than the mode's.
5. **Main's start within the first 20 ms: as the old one.** The old
   framework's start-up reset lasts 2,000,000 cycles of the HPS's 100 MHz
   clock from the load (20 ms) whatever main does. The reset request is set
   by the beginning of a reset (an edge, so once for the start-up reset) and
   by code 1, and cleared by code 2 right after code 0, at any time, also
   while the start-up reset still lasts; the core then leaves reset when
   that is over, and nothing sets the request again on the way. The codes
   are sampled with a 50 MHz clock, and "2 after 0" means two samples one
   after the other, so main has to hold each for more than 20 ns (it holds
   them for the time of a bus access, far longer). Should the release and a
   reset's beginning fall on the same sample, the release wins; a press of
   the reset button (section 12.5) wins over both.

## 17. Waiting for a frame (variable refresh), 2026-11-14

A new ability of our own output stage; nothing of it is in the old
framework's interface, and main is not involved. The core tells the output
stage "do not begin the next frame yet", and the stage lengthens the
frame's vertical front porch, line by line, until the core lets go. A TV
with variable refresh shows each game frame when it is finished instead of
at the next fixed refresh.

What an LG C1 showed on 2026-11-14, with frames lengthened
this way by hand (the mode sent again through main with a longer front
porch): a picture at every frame rate from 48 to 100 a second on the
mode `960,4,22,74,1080,4,5,36` at 119.25 MHz with pixel repetition (1080p
at 100 Hz to the TV), once it had first seen the mode with its plain
frames; frames lengthened from the first one after a mode change stayed
black. So the stage must run the mode exactly as main set it whenever the
core does not ask to wait, and the core asks only later. The packets that
tell the TV about it (FreeSync, game mode) are written to the HDMI
transmitter from the ARM side over I2C, by our own software: nothing of
that passes through the FPGA.

### 17.1 The signal

`core_top` gets two ports (the other session adds them; until its change
is merged here, connect them in the glue as written and expect the port in
`rtl/core/core_top.sv`):

| `core_top` | Meaning |
|---|---|
| `hdmi_wait` (output) | a level in the core's clock (100 MHz); 1: do not end the frame's front porch. It may rise and fall at any time and bears no relation to the HDMI pixel clock: take it through a synchroniser. It is 0 after reset and stays 0 unless the ARM side switches the ability on. |
| `hdmi_waits` (input) | a constant: 1 when the output stage obeys `hdmi_wait` (this framework), 0 where it does not (the glue for the old framework). The core only passes it on to the ARM side. |

### 17.2 What the output stage does

A frame of the HDMI mode is, as main's numbers say (2.2): P4 active lines,
P5 lines of front porch, P6 lines of vertical sync, P7 lines of back porch.

- Once in every line of the front porch's end the stage looks at the
  (synchronised) `hdmi_wait`: at the point of the last front porch line
  where the vertical sync's first line would begin (the same point of each
  further line while it waits).
- If it is 0 there, the frame goes on as always: vertical sync, back porch,
  active lines. With `hdmi_wait` at 0 all the time the output is the mode
  exactly as before, line for line and pixel for pixel.
- If it is 1 there, one more line of front porch follows, a blank line like
  the others (horizontal sync as in every line, no vertical sync, data
  enable low, the same blank colour), and the stage looks again at the same
  point of that line. Whole lines only: the horizontal timing never changes.
- So the vertical sync, the back porch and the active lines always have the
  mode's lengths; only the front porch grows, by a whole number of lines,
  and it is never shorter than P5.
- A limit of its own, so that a core that never lets go cannot stop the
  picture: after 4,095 lines of front porch in one frame the frame goes on
  whatever `hdmi_wait` says. (The core ends every wait long before: its
  longest is about 21 ms, 2,400 lines of the mode above.)
- `hdmi_wait` is ignored (taken as 0) in direct video (9.4) and while main's
  linear framebuffer is shown instead of the core's (2.3).
- Main's own variable-refresh bit (P0 bit 14) stays ignored, as today, and a
  front porch main has lengthened itself is played in full, as today.

The overlay (section 6), the audio (section 10) and the frame interrupt to
the HPS (section 4) go on as in any frame: the overlay is drawn on every
frame shown, the interrupt comes once a frame whatever its length. When the
analog output shows the HDMI path's picture (11.1), it shows these frames
with their longer front porch.

### 17.3 When the framebuffer is taken, and the blank level

This replaces "When the address is taken" of 9.3 for our stage, in both
kinds of operation (waiting or not).

- The framebuffer's address, size and bytes a row are taken **when the
  front porch ends**: at the point of 17.2 where `hdmi_wait` is found 0 (or
  the limit ends the wait). Not at the start of the blank: a frame that
  becomes ready during the wait is the one shown next.
- The blank level the core gets (`hdmi_vbl` of `core_top`) **rises at that
  moment and falls with the first active line**. It is low during the
  active lines and during the whole front porch, however long.
- The core changes the framebuffer's address only while it sees the level
  low. It sees the level through its own synchroniser, three of its clocks
  late, so the address may still change up to 40 ns after the level rose
  and is still from then until the level falls: **take the address no
  earlier than 100 ns after raising the level** (the core then knows the
  same address as the taken one: the one it holds when it sees the rise).
- From the take to the first active line the stage has the sync and the
  back porch (P6 + P7 lines; 41 in the mode above, 35 in a standard
  640 × 480, about 14 to 28 in reduced-blanking modes) to have the
  picture's first lines ready. If
  that is too short for some mode, say for which and what you do then; do
  not take the address earlier for it.
- The rising edge is also what the core counts as a refresh (the games'
  vertical sync), so it must come exactly once a frame.

### 17.4 What to show in simulation

- With `hdmi_wait` at 0: the timing at the pins as before this change, for
  the modes the benches already use (the framebuffer's later sampling point
  is the only difference, and the picture is the same).
- `hdmi_wait` high for the time of N lines beyond the front porch, for a
  few N including 1 and more than 2,048: the frame is longer by exactly the
  lines the rule of 17.2 gives, the vertical sync and the back porch keep
  their place relative to the next active lines, no line differs in length.
- `hdmi_wait` falling at any point of a line: the frame goes on at the next
  point of 17.2, never in the middle of a line.
- `hdmi_wait` never falling: the frame goes on after 4,095 lines of front
  porch.
- A framebuffer address that changes while the stage waits: the frame after
  the wait shows the new one; the blank level's rising edge comes once a
  frame, at the take, and the address is sampled 100 ns or more after it.
- The overlay on a frame after a wait; pixel repetition (the mode above).

### 17.5 What the core does with it (for information)

A register of the control block switches the ability on and holds the
longest time from one take to the end of the next wait (the ARM side's
choice, about 20.5 ms for the TV above). `hdmi_wait` is 1 while the
ability is on, no frame has been finished since the last take, and that
time has not passed; so a game that is slower gets its last frame shown
again, and with the ability off the level is 0. The ARM side switches it
on only after the mode has run plain for a while.

## 18. After the waiting's first runs on the device (2026-11-14)

The stage of section 17 ran on a MiSTer the day it was written:
the core's refreshes followed a game's frames (78 refreshes a second for 78
new frames, each shown once), and the plain mode's picture was as before.
What follows came out of those runs.

### 18.1 The answer to the video mode command: 1, not 3

Section 2's table says "answers 3 to the command word" of 0x20. The two bits
mean, as main uses them: bit 0, the output stage does pixel repetition
(main then accepts modes wider than 2,048 pixels and halves them); bit 1,
the output stage does **main's own** variable refresh.

What main does when bit 1 is set and MiSTer.ini switches its variable
refresh on for the core (`vrr_mode`): it sets the pixel clock so that the
mode's own frame has the highest rate it was given, lengthens P5 until
the whole frame lasts as long as the lowest rate's, sets P0 bit 14, and
expects the output stage to end that long front porch early, at the core's
own vertical sync. Our stage plays P5 in full (17.2), so with such a
setting every frame came at the lowest rate from the first one on, and the
TV showed nothing. With bit 1 clear main sends the mode as it is, leaves
P0 bit 14 clear, and still tells the TV with its own packet, which is what
we want of it.

So: **answer 1** (pixel repetition, not main's variable refresh). P0 bit 14
stays ignored. Nothing else of section 17 changes: our waiting is asked for
by the core (`hdmi_wait`), never by main.

### 18.2 The eight points the README left open

1. *The level's lead (25 pixel clocks and up to 10 ns before the sync's
   first pixel at the pins).* Fine as it is: the core takes the rising edge
   as the take and counts the refresh there; nothing depends on how long
   before the sync it comes.
2. *A wait at the first front porch after a mode change is obeyed.* Keep
   it so. The ARM side asks only after the mode has run plain for some
   seconds; the stage refuses nothing.
3. *A mode change during a wait starts at the next vertical sync or after
   84 ms.* Fine as it is.
4. *The HDMI frame time main can read (W12/W13) now varies.* No effect:
   main reads the video measurements only when the core's "new mode" count
   changes, and uses the HDMI frame time for nothing but the base rate of
   one of its own packets.
5. *With P5 = 0 the added lines follow the last active line.* As meant.
6. *Direct video: the scaler's frames, the level and the interrupt keep
   the mode's rate.* As meant.
7. *The level still falls 14 clocks (21 at the pins) before the first
   active pixel.* Does not matter: the core only may change the address
   again from then on, and the stage took it long before.
8. *Section 13.2 named `fpga/rtl/pll/`.* Corrected there.

## 19. Colour for composite and S-Video screens (2026-11-15)

A player wrote that our games are black and white on his CRT. He is right:
a TV with a composite or S-Video input takes the colour from a carrier,
which MiSTer's cores put on the analog pins themselves when MiSTer.ini
says `vga_mode=svideo` or `vga_mode=cvbs`, and neither of our frameworks
does (the old one's build leaves that part out, ours never had it). Players
wire the VGA socket's red and green lines to such a TV through small
adapters, passive or with an amplifier; our output has to be what those
adapters expect, described here. Main works the numbers out for any core
and sends them with command 0x41; nothing on the ARM side changes.

Decided: build it into our own framework.

### 19.1 What main sends (command 0x41)

After every reading of the video measurements (3.1) that has changed, and
once at the core's start:

- with `vga_mode=svideo` or `cvbs`: P0 to P6;
- with `vga_mode=subcarrier`: P0 to P6 with the encoder off in P0
  (section 32);
- with any other `vga_mode` (the default, `rgb`, and `ypbpr`): **P0 = 0
  and nothing after it**. The encoder is off then, and the other values
  may keep what they were.

| Word | Meaning |
|---|---|
| P0 bit 0 | the colour encoder is on (19.3) |
| P0 bit 1 | composite: the green pins carry luma and colour together (19.5). Main sets it only together with bit 0 (`cvbs`: P0 = 3 or 7; `svideo`: 1 or 5) |
| P0 bit 2 | PAL's rules for the colour (19.4), otherwise NTSC's. Main sets it when the core's field rate (from W8, W9) is under 55 a second, or when MiSTer.ini's `ntsc_mode` is 1 (PAL at 60 Hz) or 2 (PAL-M, Brazil's) |
| P1, P2, P3 | the phase increment, 40 bits: P1 = bits 15:0, P2 = bits 31:16, P3 bits 7:0 = bits 39:32 |
| P4, P5 | where the colour burst sits, 17 bits: P4 = bits 15:0, P5 bit 0 = bit 16. Bits 16:10 = START, bits 9:0 = END (19.4) |
| P6 bit 0 | a subcarrier on a pin for boards with their own encoder chip (`vga_mode=subcarrier`; P0 bits 1:0 are 0 then): section 32 |

The **phase increment** is the colour carrier's frequency as a fraction of
the core's video clock: carrier = increment / 2^40 × video clock. The
video clock is the one W14 to W17 count in: 25 MHz, every fourth cycle of
the 100 MHz clock in our framework (a pixel is two of them at 15 kHz).

### 19.2 The numbers main will send to us, and why W19 and W20 stay 0

Main computes the video clock as W14/W15 × 100 / (W10/W11) MHz when W19
and W20 are 0: with our counts (W14 a quarter of W10, section 3.1) that is
exactly 25. It then sends, for the modes our core has:

| Colour | Carrier | Phase increment | START, END |
|---|---|---|---|
| NTSC (the 60 Hz modes) | 3.579545 MHz | 157,430,054,912 (0x24A7900000) | 25, 87 |
| PAL (the 50 Hz modes, or `ntsc_mode=1`) | 4.43361875 MHz | 194,992,605,757 (0x2D66770A3D) | 20, 70 |
| PAL-M (`ntsc_mode=2`) | 3.575611 MHz | 157,257,039,872 (0x249D400000) | 25, 87 |

(Computed here as main does it, single-precision constants included; the
carriers come out within 0.3 Hz of their nominal values. START is 3.7
carrier cycles in video clocks, END nine cycles more.) Take whatever comes:
a player's file can override the increment, and another clock would give
other numbers.

**W19 and W20 must answer 0** (3.1). With a count there, main works the
carrier out another way, from W8/W9 doubled as the time of an interlaced
frame, and rounds it to a whole number of carrier cycles a frame: nothing
we need, since our video clock is an exact quarter of the clock the times
are counted in, and one more thing that could go wrong. If the framework
answers anything but 0 after W18 today, that has to change; a bench should
hold it.

### 19.3 What the pins carry with the encoder on

Write R, G, B for the picture's colours after the OSD overlay, 0 to 255 (0
wherever data enable is low), and

    Y = 0.299 R + 0.587 G + 0.114 B          (0 to 255; the luma)
    U = 0.492 (B − Y)        V = 0.877 (R − Y)

and θ for the carrier's phase, which goes on by increment / 2^40 of a cycle
with every video clock, **always**: it is never set back at a line, a field
or a change of P0, since the TV's colour oscillator follows the bursts from
line to line and takes seconds to lock again. (Computing it at the 100 MHz
clock with a quarter of the increment a clock gives the same carrier with a
finer wave; either is right. A new increment takes effect at once.)

**S-Video (P0 bit 0 set, bit 1 clear):**

| Pins | Carry |
|---|---|
| green | Y. No sync in it: the board or the adapter adds the sync below it from the sync pins, as for YPbPr (11.2, 12.6) |
| red | the colour signal: 128 + k · c in the picture, 128 + the burst in the burst's place (19.4), 128 everywhere else; c is the line's chroma (19.4) |
| blue | 0 |
| sync | as in 11.2 (separate, or composite sync with configuration bit 3, which such players set), in step with the picture as before: if the encoder takes longer than today's path, the syncs wait with it |

k is one factor for chroma and burst alike. The colour signal has to fit
around 128, and the strongest colours (full red and cyan) have an amplitude
of 0.632 × 255 = 161 before scaling: k may be 0.788 at most. **Use k near
3/4** (0.70 to 0.78): MiSTer's cores come out at 0.76, which is what the
adapters and their users' TVs are used to; a TV sets its colour gain by the
burst's height, so the picture's colours come out right as long as burst
and chroma share the factor. Keep k and the burst's height as constants in
one place: nobody here has such a TV, a player will try it, and these are
the first things a second round would change.

Luma and colour of a pixel leave the pins together (within a video clock).
Values are rounded to the nearest and kept within 0 to 255, never wrapped.
All eight bits are produced; older boards show the top six (section 11).

**The encoder is on only for the core's own video** (11.1's first row:
neither configuration bit 2 nor 12). The scaler's picture and the linear
framebuffer on the analog output stay as they are whatever P0 says: an
HDMI mode is no TV signal. With **direct video** (configuration bit 10,
9.4) the HDMI pins carry the same encoded values in place of R, G, B (a DAC
on the HDMI socket with such an adapter behind it; main's documentation
names the setting for both), syncs and data enable by 9.4's rules.
Configuration bit 5 (YPbPr) is never set together with P0 bit 0 (one line
of MiSTer.ini chooses between them); should it be, the encoder wins. The
OSD is encoded with the picture (it is in R, G, B already).

**Off (P0 bit 0 clear): every pin exactly as before this section, value
for value and clock for clock.** Players with RGB, YPbPr and VGA screens
must see no difference; show it against the old module in a bench.

### 19.4 The chroma and the burst

**NTSC (P0 bit 2 clear):**

    c     = U · sin θ + V · cos θ
    burst = −k · 51 · sin θ          (phase 180°: against the U axis)

51 is the standard's burst, 40 % of white from peak to peak, as an
amplitude with white at 255 (no black pedestal: black is the blank level,
as in the RGB picture).

**PAL (P0 bit 2 set; the same for PAL at 60 Hz and PAL-M, which differ in
the increment only):** the V part changes its sign with every line, and the
burst swings with it:

    lines with +:   c = U · sin θ + V · cos θ,   burst = k · 55 · sin(θ + 135°)
    lines with −:   c = U · sin θ − V · cos θ,   burst = k · 55 · sin(θ + 225°)

55 is PAL's burst (300 mV peak to peak with white at 700 mV) as an
amplitude with white at 255. The sign changes at every horizontal sync,
through the vertical sync's lines too and from field to field without a
restart (the standard's sequence over four fields comes of itself with an
odd number of lines a frame; which line starts with + does not matter, the
TV learns it from the burst).

**The burst's place.** Count n in video clocks from the end of the
horizontal sync pulse, as the pulse leaves on the pins (n = 0 in the first
video clock after it): the burst is there while START ≤ n ≤ END, on every
line. A clock either way does not matter; what does:

- the burst is the carrier itself at a fixed phase, not a wave started at
  START: it is cut out of the running carrier;
- **never in the picture**: where data enable is high the pins carry the
  picture, and a burst still running is cut off there. This happens: the
  core's analog position (CORE.md §7, "Position") moves the sync against
  the picture, and at the far end the blank part after the sync is 80
  video clocks long (144 in the middle) for an END of 87. Seven or eight
  cycles of burst are enough for a TV;
- the horizontal sync is meant even when the pin carries composite sync.
  In the lines of the vertical sync the burst may stay or go (the standards
  leave it out there; a TV does not look).

The core's 15 kHz lines, for the benches (CORE.md §7; at 12.5 MHz a
pixel): 480i has 794 pixels a line, sync from pixel 664 to 722 with the
position in the middle, 263 and 262 lines a field; 576i 800 pixels, sync
666 to 725, 313 and 312 lines; 240p 796 and 288p 801 pixels with the same
syncs. The position moves the sync by up to 30 pixels earlier and 32 later
(later: nearer to the next line's picture).
At 31 kHz (a VGA monitor) nobody sets `vga_mode=svideo`; the encoder needs
no rule for it and may encode as it would.

### 19.5 Composite (P0 bits 0 and 1 set)

| Pins | Carry |
|---|---|
| green | the mean of the two S-Video signals: (Y + the colour signal of 19.3) / 2. Blank and black are 64, white 191 or 192, the burst's amplitude half of S-Video's |
| red | 0 |
| blue | 0 |

That is what joining the two S-Video lines of a passive adapter gives, and
what MiSTer's cores put out for `cvbs`. The sync comes from outside again.
Red must be still: there are adapters that add the red line to the green
one themselves.

### 19.6 What to show in simulation

A bench decodes what the pins carry the way a TV does, in floating point
and from this section's formulas alone (not from the encoder's own
arithmetic): it finds the carrier's phase from the bursts, multiplies the
colour signal by sine and cosine of it, averages over whole cycles, and
gets R, G, B back from Y, U and V. Pictures that hold a colour for at least
a dozen carrier cycles (bars at 100 % and 75 %, a grey stair, single
strong colours on black and on white) must come back within 2 % of full
scale, in NTSC and PAL, as S-Video and as composite (there the bench also
has to tell luma from chroma: average the green pins over whole cycles for
Y). And:

1. **The carrier's frequency**: over a frame or more, the phase at the pins
   against increment × video clocks / 2^40, for the three increments of
   19.2 and a few arbitrary ones: no drift at all, and no jump at a line,
   a field, or when P0 or the picture's mode changes.
2. **The burst**: where it starts and ends against the pins' sync, its
   height and its phase (180°; 135° and 225° in turn), on lines of both
   fields; none in the picture; cut at data enable with the sync moved to
   the far end (19.4).
3. **PAL's line switch**: every line the other sign, through the vertical
   sync and over several fields, the burst's swing always the sign's.
4. **Off**: bit for bit and clock for clock the old output, for RGB and
   YPbPr, separate and composite sync, the scaler's picture; also after the
   encoder was on and went off again; and with P0 = 1 while the scaler's
   picture is shown.
5. **The command**: all seven words, the one-word form (P0 = 0 alone)
   keeping the rest, P3's and P5's unused bits ignored (P6: section 32); the
   values of 19.2 arrive whole. W19 and W20 answer 0.
6. **Direct video** carries the same values as the analog pins.
7. **Limits**: full red, cyan, yellow and blue next to each other and
   single-pixel stripes of them (the worst changes from pixel to pixel)
   never wrap; composite never leaves 0 to 255.
8. As in the rounds before: faults put into copies of the sources, one at
   a time (a wrong sign of V, the burst a quarter cycle off, the switch
   every second line, the phase set back at the sync, k for the burst but
   not the chroma, red and green swapped, and whatever else the design
   invites), each caught by a bench.

So that the other session can check the result with a decoder of its own:
the bench should be able to write what the pins carry to a text file, one
line a video clock (or a 100 MHz clock, said in the first line): red,
green, blue, the two sync pins and data enable, for two whole frames of
480i in NTSC and of 576i in PAL with colour bars, as S-Video and as
composite.

### 19.7 What it may cost, and what is open

The compile stands at 86 % of the chip's logic with 25 DSP blocks and some
70 memory blocks free; the core's 100 MHz clock is met by a few tenths of
a nanosecond at best. The encoder is in that clock's domain (not so: the
analog path's clock is the PLL's 25 MHz one, see 19.8, point 1): register
every step (a sample is due only every fourth clock), use DSP blocks or
memory for the sine and the products, and add nothing to a path that
exists. The other session runs the full compiles.

Open, for the player's TV to answer: k and the bursts' heights; whether
the colour should be smoothed before it goes onto the carrier (the
standards limit U and V to about 1.3 MHz, our pixels change at 12.5 MHz,
and a composite input cannot tell fine luma from colour: MiSTer's own
documentation calls rainbows and dot crawl on composite expected). A
smoothing of U and V over a few pixels is allowed in this first build if
it is simple, says so in the README, and can be switched off by a
parameter; it is not required. Nothing is known yet about how a TV takes
our line lengths (794 pixels: 227.37 NTSC carrier cycles a line where the
standard has 227.5), which is the core's side.

### 19.8 The implementation's ten points, answered (2026-11-15)

The encoder is built (`fpga/own/yc_enc.sv`; the README's "Questions for
the description" lists the points). All stay as the implementation chose
them; none changes code.

1. **The clock.** 19.7 was wrong about this framework: the analog path is
   on the PLL's 25 MHz clock, and the encoder belongs there, one sample a
   video clock, as 19.3 allows. A carrier of 3.58 MHz has seven samples a
   cycle then, one of 4.43 MHz five and a half; what a DAC's steps add lies
   above 20 MHz, far outside what a TV's inputs pass. A finer wave is not
   wanted.
2. **Command 0x41's words taken as they come.** As meant. Main sends the
   command when the video measurement changes, a TV has lost its lock
   anyway then.
3. **Direct video while the analog pins show the HDMI path's picture**
   (configuration bits 10 and 2 both set): off, as built. The HDMI path's
   picture is no TV signal on either set of pins.
4. **The burst's place to the clock** (0 is the first video clock in which
   the sync pin is back; START and END both inside): fine, and the bench
   may hold it. The burst in the vertical sync's lines may stay: a TV
   keeps its lock through lines without one and is not disturbed by one.
5. **PAL's sign turns with the horizontal sync's first clock.** Fine: any
   place in the blank before the burst is right.
6. **END 70 for PAL** is main's number; the stage takes what is sent.
7. **Composite's mean before rounding and limiting, white 192.** Fine.
8. **Direct video and the burst** (none from three lines before the
   vertical sync to the first after it, where the made-up data enable is
   low): enough. A broadcast signal carries no burst in the nine lines of
   its vertical interval either, and a TV's carrier runs through them.
9. **The count behind the sync stops at 2,047.** Fine.
10. **One logic cell before the first registers of the two output stages
    with the encoder off.** Accepted in place of 19.7's "add nothing to a
    path that exists": the paths are the 25 MHz clock's, and the full
    compiles decide.

Checked from the description's side (this session, outside the
implementation's own benches): a second decoder of its own, written from
the video standards, on the four pin dumps (two frames each of 480i NTSC
and 576i PAL colour bars, S-Video and composite): the bars back within
0.64, 0.82, 0.75 and 1.53 % of full scale, the burst from 25 to 87 and
from 20 to 70 video clocks after the sync, the carrier within one degree
of increment x clocks / 2^40 over both frames, PAL's bursts 90 degrees
apart from line to line, blue 0 throughout, and nothing but the blank
level outside the picture and the burst's place. The implementation's
bench run again here: its comparison of 28.7 million clocks of the pins
with the output stages of commit 89175a2, encoder off, passes.

Full compiles (2026-11-15, core 0.12.0, nine seeds): the encoder is
113 logic cells, two memory blocks and four DSP blocks; the whole design
36,349 to 36,418 logic cells (87 %), 485 memory blocks, 91 DSP blocks.
Five seeds meet every clock: 2 (worst slack +0.246 ns, the build taken),
3 (+0.073), 4 (+0.049), 6 (+0.041) and 1 (+0.035); four miss: 5 (-0.122),
7 (-0.098), 9 (-0.051) and 8 (-0.011). Before the encoder seeds 5, 2 and
7 were all clean (0.12.0), and eight of eight at 0.10.1. Looked at: seed
5's two failing paths are in the HDMI clock's domain, in the stages that
existed (the HDMI path's picture on its way to the analog pins, and the
HDMI data enable's register), seed 7's two on the 100 MHz clock inside
the core's tile renderer (the record fetch's queue count to its result
register, at -40 C): none in the encoder or in the command's registers.
Seeds 8 and 9 were not looked at.

On the device (the dev card, seed 2's cores, the encoder off as MiSTer.ini
there asks for no such screen): the core is found, version 12; Quake II,
Quake and Quake III run their timedemos; the HDMI transmitter locked at
1080p60. No screen on composite or S-Video has shown it yet.

Still open, for a TV to answer: k, the bursts' heights, whether a TV
locks to our line lengths, and the smoothing of U and V (none is built).

## 20. A framebuffer of half the lines (2026-11-15)

The driver has a switch for 15 kHz CRTs (its 0.5.15, Pinedra Collection's
"640 x 240" in a game's Resolution row): the game's 640 x 480 picture is
drawn into a framebuffer of 640 x 240, every line standing for two. The
core's own analog output shows such a framebuffer as 240p, without
interlace, and the core draws half the pixels. That part needs nothing
from the framework.

The HDMI path is wrong with it. The glue gives the framebuffer's own width
and height as the picture's ratio (13.3), so 640 x 240 goes out as a
picture 8 wide and 3 tall: on a TV stretched out horizontally, with
big black bars at the top and at the bottom. The
same picture is on the analog pins when they show the HDMI path's picture
(configuration bit 2 or 12).

### 20.1 The rule

The picture's ratio `ax : ay` is the framebuffer's width to its height,
`w : h`. **When `w > 2 * h`, it is `w : 2 * h`.** Nothing says so but the
shape: no size a game or the driver uses with square pixels is more than
twice as wide as tall (the widest are 16 : 9), and a framebuffer of half
the lines always is (640 x 240, 640 x 288, and those of 640 x 480 reduced
for a CRT's visible area and halved by the driver, which stay 640 x 240).

The ratio is used in two places, and both take the same one:

- the answer to main's request for the video information (2.5): P0 is
  `ax`, P1 is `ay`, the "size in pixels" bit stays 0. For 640 x 240 main
  reads 640 and 480;
- the fit of the picture into the HDMI screen's area (9.3, "Where on the
  screen": "with the core's ratio `ax : ay`"), with everything that
  follows from the picture's size there (the steps across and down, the
  filters, pixel repetition, main's set sizes, "free scale", which fits
  nothing and so ignores the ratio as before).

Nothing else changes. The framebuffer is fetched as it is, `w` pixels and
`h` lines; P3 and P4 of 2.5 stay its real width and height; the "new mode"
toggle at a change of the width or the height stays (13.3); the core's own
analog video and direct video have nothing to do with it. `w` is at most
2,048, so `2 * h` is below 2,048 wherever the rule applies and fits the 12
bits of the ratio. (Main's checksum of 2.5 now sees a change of the size
where the ratio is not the size; nothing depends on that.)

By the rule:

| Framebuffer | Ratio | Picture on 1920 x 1080 | on 1280 x 720 |
|---|---|---|---|
| 640 x 240 | 640 : 480 | 1440 x 1080, as 640 x 480 gets | 960 x 720 |
| 640 x 288 | 640 : 576 | 1200 x 1080 | 800 x 720 |
| 640 x 319 | 640 : 638 | 1083 x 1080 | 722 x 720 |
| 640 x 320 | 640 : 320, as before | 1920 x 960 | 1280 x 640 |
| 2048 x 1024 | 2048 : 1024, as before | 1920 x 960 | 1280 x 640 |
| 640 x 480, 1280 x 720, 1920 x 1080, any `w <= 2 * h` | as before | as before | as before |

(The picture sizes by 9.3's integer divisions, without main's set sizes.)

### 20.2 What to show in simulation

- The answers to 2.5 for the table's framebuffers, and that they change
  with the framebuffer (640 x 480, then 640 x 240, then 640 x 480 again).
- The picture's place and size on the HDMI pins for the table's rows, in
  the two modes named and in one mode with pixel repetition; with main's
  set sizes smaller than the mode; with "free scale" (the area filled,
  whatever the ratio).
- The picture itself: with the nearest filter a framebuffer of 640 x 240
  must give, pixel for pixel on the HDMI pins, what a framebuffer of
  640 x 480 gives that holds every one of those lines twice (the source
  line of a picture line is the same line either way). With the other
  filters a check of your own choosing that the lines are stepped through
  at half the pace and none is left out.
- The analog pins with the HDMI path's picture on them follow (one case).
- Everything for framebuffers with `w <= 2 * h` exactly as it was: the
  existing benches pass unchanged, and for a few sizes the HDMI pins are
  compared, clock for clock, with the stages as they stand before this
  change.
- Faults put in on purpose, each caught: the limit one off either way
  (`w >= 2 * h`, `w > 2 * h + 1`), the ratio changed in only one of the two
  places, the width doubled instead of the height, the fetch taking the
  doubled height for the framebuffer's.

### 20.3 Cost

A comparison and a choice of two values; put them where the ratio is
taken for a frame (a few hundred clocks are there for the fit already).
No path of the 100 MHz clock may get longer by it: the last compiles close
with tenths of a nanosecond (19.8). This session runs the full compiles.

### 20.4 The implementation's points, answered (2026-11-15)

The rule is built (`vid_ratio` in `vid_geom.sv`, taken by the fit and by
the top level's answer to main; bench `sim/own_ar`). Its report's points:

1. **"The existing benches pass unchanged" could not hold, and 20.2 was
   wrong to ask it.** `sim/own_vid` had framebuffers more than twice as
   wide as tall (400 x 120, 321 x 120, 320 x 120 under pixel repetition,
   random sizes), whose picture has another shape by the rule itself. The
   reference fit of `tb_own_vid.sv` now has the rule, and the one such
   framebuffer of `tb_own_vid_before.sv` (which compares with the stages
   of an older commit) is 240 x 120. Agreed. What 20.2 meant stands and is
   shown: for `w <= 2 * h` the pins are, clock for clock, those of the
   stages before the change.
2. **The `hold_swap` scene of `tb_own_vid.sv`** let the wait fall at any
   pixel of the picture's width, also behind the point of the line where
   the stage looks (17.2), after which one more line is added, as the
   scene `hold` already expects. A fault of the bench, there since section
   17 was built (seeds 8 and 9 fail on the sources of 89175a2); the fall
   is now kept in front of the look. Agreed: the stage's behaviour is the
   one described.
3. **One rule, two takings.** The fit takes the ratio of the size it took
   for the frame; the answer to main is made of the core's size as it is
   when main asks, two clocks behind the core. Right: these were two
   takings before the rule too (9.3 and 13.3), and main asks at times of
   its own.
4. **641 x 320 beside the table's rows**, since 640 x 319 does not tell
   `w > 2 * h` from `w > 2 * h + 1`. Right; by the rule its ratio is
   641 : 640.
5. **A height of 0**: main reads `w : 0` as before and no picture is shown
   either way. Nothing is asked for it.
6. **The copies of the core's size in front of the comparison** (`q_w`,
   `q_h`): right, by 20.3; no path that starts in a core register got
   logic.

**This session's own checks.** `make -C sim/own_ar` from a clean build:
both parts pass with 0 errors (the stages: 24 frames with nearest pixels
as a framebuffer of twice the lines shows them, 21,425,160 pixels; the
whole framework: main asked 21 times, 9 frames measured on the HDMI pins,
2 on the analog pins).

**The full compiles** (the worktree's `fpga/` and
`rtl/` over the tree of 89175a2; core 0.12.0, the colour encoder, the
rule), nine seeds, 36,350 to 36,520 ALMs (87 %), 485 memory blocks, 91
DSP blocks:

| Seed | Worst slack | Where it fails |
|---|---|---|
| 4 | +0.065 | |
| 7 | +0.059 | |
| 6 | +0.058 | |
| 3 | +0.047 | |
| 8 | -0.019 | hold, the 100 MHz clock |
| 9 | -0.025 | hold, the 100 MHz and the 25 MHz clock |
| 5 | -0.087 | setup, the HDMI clock |
| 1 | -0.096 | setup, the HDMI clock |
| 2 | -0.277 | setup, the HDMI clock: the HDMI overlay's colour to the output registers |

Four of nine, where the tree with the encoder alone had five of nine
(19.8) and the one before it eleven of eleven: no failing path looked at
has the rule in it (seed 2's were looked at), but the margin is used up,
and the next addition should come with area or a path given back. Seed 4
is the build: `Pinedra.rbf` `73efb485…`, with it the 24 game cores, on
the dev card since 2026-11-15 15:17.

**On the device** (the plain core of seed 4): Quake II's benchmark at
640 x 480 102.1 and 104.4 frames a second, with the driver's half lines
119.1 and 121.3; Quake 91.1 and 118.6; the core's time a frame as with
the build before (4.70 against 4.68 ms with half the lines in Quake II);
the HDMI transmitter's check OK at 59.96 Hz. The picture's shape on a
screen is for a person to see: nothing on the device reads the fit back.

## 21. Screenshots (2026-11-16)

Nothing to build; this section says what the framework does not have and who covers it.

MiSTer's main program takes a screenshot (Win + Print Screen on a keyboard, or the line
`screenshot` written to `/dev/MiSTer_cmd`) by reading memory, not by asking the FPGA: it
expects, at 0x2000_0000, sixteen bytes that begin 01 01 and give a picture's size and line
length, and the picture behind them. Those are a scaler's own working buffers in the framework
main was written for. Pinedra's framework scales out of the core's framebuffer as the lines go
out (section 9) and keeps no copy anywhere, so there is nothing at that address but what an
earlier core left, and main saves that under the Pinedra core's name: seen on 2026-11-16, a
game's screenshot that was the menu core's noise. True of every core of this framework, the
released ones of 20261115 included.

It stays that way in the FPGA. A copy of every frame at that address would be memory traffic
for each frame and logic for something a player does now and then. The picture is in the
core's memory already (the framebuffer the screen took last, [`doc/CORE.md`](CORE.md) section 5: control
block 0x2008 [63:32], and its size in the last frame's descriptor at 0x180), and the daemon
that starts the games puts it in place of main's file (`ports/launcher/pinedrad.sh`,
`pinedra_shot.py`): it watches main's screenshots folder, and a file that appears in the folder
of the loaded core, when that core is one of Pinedra's, is replaced by the core's picture, taken
the moment the file appears. The picture is the game's as it drew it (its own size, not the
scaled output; the 240 lines of section 20 written twice). Main names that folder after the core
file it loaded, not after the name a shortcut gives the core, so since the games share one core
file the daemon takes that folder too and moves a game's picture to a folder of the game's name
(2026-11-25).

## 22. Twice the core clock (2026-11-17)

The core asks for a second clock: exactly twice its own, 200 MHz, made by the same PLL as the
core's 100 MHz (13, "One integer PLL from the board's 50 MHz"), with no phase shift between the
two, so that every rising edge of the 100 MHz falls on a rising edge of the 200 MHz. It runs
whenever the 100 MHz runs; it is never stopped or switched on its own.

Why: the core's texture cache is to read its RAM blocks twice in each of the core's clocks, at
200 MHz, so that one copy of the cache serves two lookups a clock (doc/BUDGET.md, "Sprite
trimming, and two textures a clock by double pumping"). First as a trial of whether that closes
timing in the whole chip; if it does, for good. The core is to be as fast as possible, with
long seed sweeps where needed (doc/TIMING.md, section 5, "Speed first").

What changes at the boundary:

- `core_top` has a new input, `clk_2x`: this clock. The framework connects it. No other port of
  the core changes. The core uses it only when built with the define `PND_TEX_DP`
  (`rtl/texture/tex_cache.sv`; not set by default: then the input is not used at all).
- The core's 100 MHz, its 25 MHz for the analog video and the new 200 MHz stay one group of
  related clocks: every path between the 100 and the 200 MHz is timed by their edges (a
  transfer from a 100 MHz flip-flop to a 200 MHz one gets 5 ns, and back). The core asks for
  no exception of its own for now. Should it bring constraints later, they will be a file of
  the core's, `rtl/core/core.sdc`, to be read after the framework's.
- The 100 MHz and the 25 MHz are as before (frequency, phase, which PLL output feeds what).
- The PLL stays an integer PLL from the board's 50 MHz input that also makes the 25 MHz; its
  VCO is then one that 25, 100 and 200 MHz all divide.

Nothing in the framework uses the 200 MHz itself.

## 23. Hidden menu lines and options the core sets (2026-11-21)

Why: the analog video options (the four lines of `fpga/confstr/pinedra.txt`,
option bits 6:1) are saved by main per core name, and since one core file
serves every game of Pinedra's under the game's own name, a player who sets
them in one place finds them unset in the next game. Pinedra Collection now
keeps them, once for all of Pinedra's games; for those the lines leave the
menu, and the ARM tells the core which values to keep. A program of
someone else on the same core keeps the lines and its own saved values.
Both halves of this are in the core (`rtl/core/core_top.sv`, the control
block's 0x60 and 0x68 in [`doc/CORE.md`](CORE.md) §6); the framework passes two things
on.

### 23.1 The mask of hidden lines (command 0x2E)

Main asks for it with command 0x2E and reads one parameter word, W1: a
16-bit mask. A line of the configuration string with the prefix `H` and a
bit number (`H0O[2:1],…`, `H0-;`) is left out of the menu while that bit of
the mask is 1; with `h` it is left out while the bit is 0. Main asks again
while its menu is open and redraws the menu when the answer changes, so
the answer may change at any time.

- W1 (and any further parameter word of the same command) answers
  `core_top`'s `osd_hide`, 16 bits, as it is at that moment. The command
  word itself is answered as other commands without an answer of their own.
- `osd_hide` is a plain level in the 100 MHz domain (the same clock as the
  word bus, 13.2). It is 0 after reset and while nothing is hidden.

### 23.2 The core setting its option word

The option word's register (section 7) can already be set by the core,
which raises the counter in the answer to 0x29 (section 3); until now the
core never did, and the glue gave it nothing to do so. Now:

- `core_top` has the outputs `opt_set` (one clock high for one request) and
  `opt_new` (64 bits, valid in that clock, steady after it until the next
  request).
- When `opt_set` is 1, the option word's bits 63:0 become `opt_new`;
  bits 127:64 keep their value. The counter in the answer to 0x29's command
  word goes up by one, as for any change the core makes, so main reads the
  word back (0x29, W1–W8) and takes it as its own.
- Main's own writes (0x1E) stay as they are: the last write wins, whoever
  made it. A write of main's and a request in the same clock may end either
  way: the core asks again when the word it gets back differs from the
  values it keeps, and main reads back whatever the word then is.
- The inputs `core_top` gets from the option word (13.3: "31 kHz", "50 Hz",
  "lines", "vertical sync follows analog", and the word's bits 63:0) follow
  the register as before, so a change the core makes reaches them as one
  of main's does.
- All of it in the 100 MHz domain. A request comes at most every 41 us.

### 23.3 What to show in simulation

- 0x2E: W1 answers the mask `core_top` gives, before and after it changes;
  0 after reset.
- A request: bits 63:0 of the option word become `opt_new`, bits 127:64
  stay; the 0x29 counter goes up by one per request, and main's read of
  0x29 W1–W8 afterwards answers the new word.
- Main's write after a request replaces the word as before.
- The core's stubs of the framework's benches (`sim/own_ar`, `sim/own_top`)
  get the three new outputs.

## 24. Filter files and shadow masks on HDMI (2026-11-24)

Why: players ask for the picture looks MiSTer's main program offers on HDMI,
its filter files (sharp, soft, scanlines and the like) and its shadow masks,
and with arcade games on the core a CRT look on HDMI is worth having. Today
the scaler takes main's filter table and ignores it (9.3), and 0x3E is
answered 0 (15, point 7), so main offers no masks. This section asks for
both. The analog output stays as it is: it goes to real CRTs.

### 24.1 What main does (for information)

- **Filter files.** A filter file is text: a list of phases, each four whole
  numbers, the weights of four neighbouring pixels for one position between
  two pixels. A phase's weights add up to 128 (256 in a file whose first line
  is `10bit`), and some are negative (sharpening filters). Main expands a
  file to 256 phases and keeps two tables: the horizontal one (the player's
  filter) and the vertical one (the player's vertical filter when one is
  chosen, otherwise the horizontal one again). It sends both by 0x2A after
  asking 0x2B, and only when 0x2B's question is answered non-zero; after
  that it sends a table again only when it changed. A file it cannot read
  becomes a nearest-pixel table.
- **The filter's number.** With 0x2B main also sends one parameter word: 0
  when the player chose nearest pixels, 1 when the player chose a filter file.
- **Shadow mask files.** A mask is a cell of up to 16 x 16 entries that is
  repeated over the screen; a file can hold several cells for different
  output heights, and main picks one. Main sends it by 0x3E, and only when
  0x3E's question is answered non-zero. Each entry says which colours pass
  at that spot and how bright the passing and the blocked colours are.
- Where the player chooses: the OSD's video processing page (horizontal and
  vertical filter, shadow mask and its mode) and `MiSTer.ini`
  (`vfilter_default`, `vfilter_vertical_default`, `shmask_default`,
  `shmask_mode_default`), per core name as main saves everything else.

### 24.2 The answers that change

- **0x2B's answer: 0x42** (today 0x46). Bits 1:0 = 2: the table comes as
  address and value pairs. Bit 2 = 0: main then sends 64 phases per table,
  every fourth of its 256, with weights in 128ths (bit 2 = 1 would bring all
  256 phases in 256ths: four times the table for no visible gain). Bits 5:4
  = 0: the core has no scanline setting, so main never switches to its
  separate "scanlines" vertical filter (a scanline look is chosen as the
  vertical filter file). Bit 6 = 1 as before.
- **0x3E's answer: 1** (today 0). Main then shows its shadow mask entries
  and sends a mask.

### 24.3 The filter table (command 0x2A)

The parameter words come in pairs, an address word and then a value word.

- Address bits 8:0 name the entry: bit 8 the table (0 horizontal, 1
  vertical), bits 7:2 the phase (0 to 63), bits 1:0 the tap (0 to 3). An
  address of 512 or more is ignored (main sends none with the answer above).
- Value bits 9:0: the weight, a signed number (two's complement) in 128ths.
- At power-up both tables hold nearest-pixel weights: phases 0 to 31 have 128
  at tap 1, phases 32 to 63 have 128 at tap 2, every other weight is 0.
- A write may take effect at once. A frame that goes out while a table is
  being written may show old and new weights mixed; that is acceptable.

### 24.4 How a picture is filtered

With 0x2B's number 0 the picture is made of nearest pixels, as today. With
any other number the tables are used, each direction separately, wherever
the picture is at least as large as the framebuffer in that direction:

- A picture `D` pixels long showing `S` framebuffer pixels in one direction:
  for the picture's pixel `i` (from 0), `u = (i + 1/2) * S / D - 1/2`,
  `k = floor(u)` and the phase is `floor(64 * (u - k))`, 0 to 63.
- The result is `sum over t = 0..3 of w[phase][t] * p[k - 1 + t]`, where `p` is
  the framebuffer's pixels along that direction and an index below 0 or above
  `S - 1` takes the pixel at the edge.
- Each colour on its own. The sum is divided by 128 rounded to the nearest
  (add 64, then shift right by 7 keeping the sign) and kept within 0 to 255.
- Vertical first: the four framebuffer lines are weighed with the vertical
  table at each framebuffer column, each result kept within 0 to 255; then
  those values are weighed along the line with the horizontal table.
- At `S = D` the phase is always 0, and the table's phase 0 decides (in most
  files the pixel itself).
- Where the picture is smaller than the framebuffer in a direction, that
  direction may keep today's rule or use the table at those positions (the
  four taps then skip framebuffer pixels). Either is fine; the framework's
  README says which.
- A framebuffer of half the lines (20) is filtered on its own lines, so a
  scanline filter darkens between the game's lines.
- Everything else of 9.3 stays: where the picture sits, the black around it,
  pixel repetition, when the framebuffer is taken.

### 24.5 The shadow mask (command 0x3E)

Each parameter word of the transaction stands on its own; bits 15:13 say
what it is:

| Bits 15:13 | Meaning |
|---|---|
| 0 | settings: bit 3 the mask is on, bit 2 turned (for screens on their side), bit 1 doubled (each entry covers 2 x 2 screen pixels) |
| 1 | the cell's last row: bits 3:0 = its height minus 1 |
| 2 | the cell's last column: bits 3:0 = its width minus 1 |
| 3 | an entry: bits 10:0 |
| other | ignored |

- Entries fill the cell in the order they come, sixteen a row: the transaction's
  `n`-th entry word (from 0, counted from the start of each transaction) is
  row `n / 16`, column `n mod 16`. Main sends sixteen a row whatever the
  width; only the first `width` of them are used.
- Main sends the settings first, then the entries, then the two sizes. When
  it cannot use the file it sends a settings word of 0 at the end. The mask
  follows the last settings word received. At power-up it is off.
- An entry: bits 10:8 the colours that pass (bit 10 red, bit 9 green, bit 8
  blue), bits 7:4 the level `A` of the passing ones, bits 3:0 the level `B`
  of the blocked ones. A passing colour value `c` becomes `c * (16 + A) / 16`,
  a blocked one `c * B / 16`, rounded down and kept within 0 to 255.
- Which entry: the screen pixel `(x, y)`, counted from the first active pixel
  of the line and the first active line of the frame (the whole screen, the
  black around the picture included). Doubled: `x` and `y` are halved
  (rounded down) first. Then column `x mod width` and row `y mod height`;
  turned: column `y mod width` and row `x mod height`.
- On the HDMI output only, applied to the scaler's picture before the OSD is
  laid over it (the OSD is never masked). The analog output and direct video
  get no mask.

### 24.6 Room for it, and what to show

The release core of 2026-11-21 (core 1.3.0, seed 8 of its sweep) uses 40,977 of 41,910 ALMs, all 553 RAM blocks
and 103 of 112 DSP blocks; the scaler `vid_scale.sv` has 897 ALMs, 24 RAM
blocks and 9 DSP blocks of that.

- **No new RAM blocks.** The filter tables (512 x 10 bits) and the mask's
  cell (256 x 11 bits) fit in logic memory or registers. The scaler's own
  line memory stays as it is.
- **DSP blocks:** at most the 9 that are free, on top of the scaler's own.
- **ALMs:** as few as possible. The whole design has to fit and meet both the
  core's 100 MHz and the HDMI clock; the README gives the scaler's and the
  mask's ALMs.
- **In simulation:** bit-exact against a model of 24.4 and 24.5 written for
  the bench. Tables: the power-up table gives today's nearest picture; a sharp
  table with negative weights (clamping at 0 and 255); a soft one; a scanline
  table in the vertical direction only. Sizes: 640 x 480 to 1920 x 1080
  (2.25 times), 1280 x 720 to 1920 x 1080 (1.5), 1024 x 768 to 1440 x 1080
  (1.40625), 1920 x 1080 to 1920 x 1080 (1), 640 x 240 to 1440 x 1080, with
  the picture's edges. Table writes through 0x2A as main sends them. Mask:
  off, on, doubled, turned, cells from 1 x 1 to 16 x 16, a mask with all
  levels at their ends; the OSD over a masked picture unmasked. With number 0
  and the mask off, the output is bit for bit today's.

## 25. The core's video retimed (2026-11-24)

Why: since core 1.4.0 a program may set the analog output's refresh (the scanout's lines a little
longer or shorter, its fields a few lines more or fewer; [`doc/CORE.md`](CORE.md) section 7, "Refresh set by
a program"), and HDMI is to follow it where MiSTer.ini has `vsync_adjust=1` or `2`. Main sets the
HDMI clock from the video measurements (3.1, W8/W9 the time from one vertical sync to the next),
but it reads them only when W1's counter goes up, and today that happens only when the measured
width or height or the framebuffer's size changes (13.3). A change of the refresh changes neither:
seen on the dev card on 2026-11-24, a program asking for 54.7 a second left HDMI at 59.94 while the
scanout ran at 54.7 (HDMI followed only where the program's start changed the framebuffer's
description at the right moment).

### 25.1 The signal

`core_top` has a new output, `vid_retimed`, in the core's clock: high for one clock at the end of a
field's active lines when the field that follows has another line length or field length than the
one before (a change of the analog mode or of a program's refresh), at most once a field.

### 25.2 What the framework does with it

- `vid_retimed` toggles the "new mode" signal of the video measurements exactly as a change of the
  framebuffer's width or height does (13.3): W1's counter goes up once the measured video has
  then stayed the same for 15 frames, and main reads the measurements again (and with
  `vsync_adjust` sets the HDMI clock by the new W8/W9).
- It is a pulse in the core's clock domain; the "new mode" signal's own domain takes it as the
  size change's toggle is taken today (one toggle per pulse; two pulses close together may give
  one toggle).
- Nothing else changes; without pulses everything is as before.

### 25.3 What to show in simulation

- A pulse of `vid_retimed` alone (width, height and framebuffer unchanged) makes W1's counter go up
  once, after the 15 frames, as a size change does.
- No pulse, no change: the counter stays as today.
- The benches' core stubs (`sim/own_ar`, `sim/own_top` and any other) get the new output.

## 26. Full screen: no aspect ratio reported (2026-11-30)

Why: a player whose CRT shows MiSTer's scaled picture (`vga_scaler=1` with a 16:9 HDMI mode) saw a
4:3 game squeezed between black bars; other cores offer "Full screen" in their OSD, which stretches
the picture over the whole mode. Pinedra's core gets the same line (option bit 7, on the OSD's Video
page, `fpga/confstr/pinedra.txt` and `sdk.txt`); the core decides it and tells the glue by one level.

- `core_top` has a new output, `pic_fill`: one bit, a level in the 100 MHz domain (the same clock as
  the word bus, 13.2), 0 after reset and while the option is off. The glue does not decode option
  bit 7 itself: `core_top` may later set `pic_fill` for other reasons.
- While `pic_fill` is 1 the glue reports no aspect ratio for the picture: in the framebuffer info
  (2.5) P0 and P1 answer 0 and their "size in pixels" bit (bit 12) is 0, instead of the framebuffer's
  own width and height (13.3) or the ratio of section 20 (a framebuffer more than twice as wide as
  tall). The placement of 9.3 then gives the picture the whole area to fill (`aw × ah`: the mode's
  active size, or the sizes main has set), as it does for a core that gives no ratio. P2 to P7 stay
  as they are (the real width, height, address and row length). The checksum of 2.5 is over the
  values as answered, so it changes with them.
- The framework's own fit of the picture (9.3) does not read the ratio it answers in 2.5: it works
  the ratio out of the framebuffer's size. So `pic_fill` reaches the fit too and makes it fill the
  area, as "free scale" does (as built, 2026-11-30: `vid_geom`'s `fill`).
- A change of `pic_fill` (either way) toggles the "new mode" signal of the video measurements (3.1),
  as a change of the framebuffer's width or height does (13.3), so that main reads the framebuffer
  info again and fits the picture anew. A level that goes on and off again within one field is no
  change, as two size changes within one field are not.
- While `pic_fill` is 1, 13.3's note that main's checksum cannot see a size change does not hold:
  the ratio no longer equals the size, so the checksum changes with it. Nothing depends on that.
- Nothing else changes: the core's own analog video (section 11, neither configuration bit 2 nor
  12) shows the framebuffer as before; with `vga_scaler=1` the analog output shows the HDMI path's
  picture, stretched like HDMI's. Filters, the shadow mask and pixel repetition act on the picture as
  placed.

### 26.1 What to show in simulation

- 0x40's answer with `pic_fill` 0: P0 and P1 as before (the framebuffer's width and height, and
  section 20's case); with `pic_fill` 1: both 0, bit 12 clear; the checksum each time over the
  answered values; P2 to P7 the same both ways.
- The placement (9.3) with `pic_fill` 1: the picture fills `aw × ah`, for a 640 × 480 framebuffer in
  a 1920 × 1080 mode and for a 640 × 240 one.
- A change of `pic_fill` makes W1's counter of 3.1 go up once, after the 15 frames, as a size change
  does; no change, no count.
- The benches' core stubs (`sim/own_ar`, `sim/own_top` and any other) get the new output.

## 27. Pads 1 to 5 (2026-12-04)

Why: games for two to six players (a second Lara in OpenLara, a port that needs four controllers).
Main sends every player's pad, the buttons by 0x03 and 0x10 to 0x13 for pads 1 to 5 and the sticks by
0x1A and 0x3D with the pad's number in W1's low nibble; until core 1.6.0 the framework passed on
pad 0's only.

### 27.1 The signal

`pad_ev`, 37 bits, from the control part to the core: [36] toggles once per event, [35:32] the
event's type, [31:0] its payload, held until the next event. No state is kept per pad:

- a pad's buttons (0x03: pad 1, 0x10 to 0x13: pads 2 to 5): one event when the transaction ends, type
  3 + 2 p (5, 7, 9, 11, 13), the payload W2 W1 (W2 0 when main sent W1 alone: main sends one word
  until any pad has used a button above the sixteenth, and two from then on, 15);
- a stick of pads 1 to 5 (0x1A left, 0x3D right): one event with W2, type 4 + 2 p (6 to 14), the
  payload [7:0] x, [15:8] y, [16] 1 for the right stick;
- other pad numbers (main's paddles and spinners: the low nibble 15) make none;
- a word whose high byte is 0xFF does not hold back a pad's event (a stick's y of -1 is such a byte):
  only the mouse and the keyboard know "ignore".

Pad 0 stays as it was (levels, 13.4). The types are those of the core's input ring ([`doc/CORE.md`](CORE.md)
section 6): the core writes an event into it as it comes. Two events are a transaction apart at the
least, which the core takes within a few clocks.

### 27.2 What to show in simulation

Each command's event with its type and payload, the high word 0 after W1 alone, a stick's side, y of
-1 not dropped, no event for other numbers and paddles, pad 0's levels untouched by the others.

## 28. The 15 kHz pixel named by the core (2026-12-09)

Why: since core 1.4.0 a program's refresh (section 25) may make a 15 kHz line an odd number of
25 MHz periods long, half a pixel longer, which the scanout waits at the line's end ([`doc/CORE.md`](CORE.md)
section 7, "Refresh set by a program"). The analog path took a 15 kHz pixel every second cycle of
an enable that ran free, so the half pixel could not show: such lines left the path a period longer
and shorter in turn, the line sync and the picture together. A CRT's line sync averages over many
lines, so it drew every other line half a pixel aside: vertical edges wobbled at 480i (a frame has
an odd number of lines, so the lines swap sides every frame) and stood jagged at 240p. Seen on a CRT
with 59.94 a second at 480i. Lines of whole pixels (every mode's own timing) were never touched.

### 28.1 The signal

`core_top` has a new output, `vid_pe`, in the core's clock. At 15 kHz it is 1 over the four clocks
(five in the 125 MHz core, section 29; a period of the 25 MHz clock) that follow each change of the video outputs, the pixel's first
period, and 0 over the rest of the pixel: the pixel's second period, and the third of the one a
half pixel makes longer at a line's end. At 31 kHz the framework does not use it.

### 28.2 What the framework does with it

- `ce_vid`, the analog path's pixel enable on the 25 MHz clock, is `vid_pe` registered at 15 kHz
  (1 at 31 kHz as before). It is then 1 at one rise of the 25 MHz clock a pixel, the one that
  follows the pixel's first period, at the same place in every pixel: every line leaves the path
  as long as the scanout made it.
- Nothing else changes: the overlay, the colour encoder and direct video take a pixel where
  `ce_vid` is 1, as before, one for each of the scanout's pixels.

### 28.3 What was shown in simulation

- `sim/scanout`: the framework's taking of the line sync modelled at each of the 25 MHz clock's four
  phases against the core clock; in every case the lines so taken are as long as the scanout's, the
  half-pixel cases' too. With the old enable (`+oldce=1`) those cases' lines come out 4 core clocks
  longer and shorter in turn (6,360 and 6,368 clocks for 6,364), the others as they are.
- `sim/own_top`, `sim/own_ar`, `sim/own_yc`, `sim/core_top`: the core stubs give `vid_pe`.

## 29. The 125 MHz core (2026-12-09)

Why: the GPU's speed scales with its clock: the GL core at a faster clock next to today's, as a
second core file a player chooses. Trial compiles with only the core PLL's first
output changed ran on the device: at 133.33 MHz every test frame came out with wrong pixels (small
errors spread over the screen, the pixel colour arithmetic), at 125 and 120 MHz all six bit-exact
and the games 12 to 23 % faster at 1024 x 768. 125 MHz is five periods of the 25 MHz video clock,
so the analog path keeps its timing exactly with a whole number of core clocks a pixel; 120 would
have needed the scanout in a clock domain of its own.

### 29.1 The build

- The Verilog macro `PND_CLK125` (`tools/probe/own_sweep.sh` with `MACROS="PND_CLK125"`, a
  `REMOTE_DIR` of its own): `ip/core_pll_u.v` makes 125 MHz on its first output (250 on the third,
  `clk_2x`, which only `PND_TEX_DP` uses), 25 MHz on the second as always (the VCO 375 MHz: 125 is
  a third of it, 25 a fifteenth, a rise of `clk_vid` on every fifth of `clk`).
- `pinedra_top.sv` gives `core_top` its clock (`CLK_MHZ`, 125): the scanout counts `CLK_MHZ / 25`
  clocks a 25 MHz period (5; 10 a pixel at 15 kHz, 5 for the half pixel), and `vid_pe`
  (section 28) is 1 over the five clocks of a pixel's first period. The 100 MHz core's scanout
  is the same logic as before (its divider of 3 bits as it was).
- The control block's 0x58 says the clock in its top 16 bits, 125 ([`doc/CORE.md`](CORE.md) section 6); every
  100 MHz core writes 0 there, as all before. The driver (0.5.78) turns the core's clock counts into
  time with it: the longest refresh while waiting for a frame (FreeSync's low limit, CTRL + 0x50),
  the frame queue's measure of the core, the overlay's and the statistics' core times.
- `Pinedra.sdc`: where the PLL makes 125 MHz, the core clock is analysed as 100 MHz (the design's
  clock, SPEC D16), generated from the same VCO as the video clock so that both keep their
  latencies: the compile closes as a 100 MHz core does, and the core runs 25 % above that
  analysis. The device's bit-exact frames are what vouch for that margin (`doc/TIMING_LOG.md`).
- `vid_meter.sv` (`CLK_MHZ` from `pinedra_top.sv`) counts the times of the video measurements
  (section 3.1: W6 to W13) in cycles of 10 ns as main takes them: four of every five core clocks
  count (`tk`, in a fixed round of five), and as a line, its parts and a field of this core's video
  all last a whole number of fives, the counts are exact; the words in video clocks and the pixels
  of a line, which it takes from them by a quarter (an eighth at 15 kHz), come out right with them.
  The first test core counted every clock: main read the fields 25 % long and, with MiSTer.ini's
  `vsync_adjust=1`, ran HDMI at 47.9 Hz (and took a line for 800 pixels). The 100 MHz core's meter
  is the same logic as before (`tk` a constant 1).
- Everything else of the framework (the HDMI scaler, sound, the link to main) has clocks of its
  own; its timers in the core clock (ctl_system's wait for the vertical sync, 84 ms; the
  scanout-blank limit in `core_top`) are a fifth shorter, and stay limits.

### 29.2 What was shown in simulation

- `sim/scanout` with `PIX=5` (`make PIX=5`, obj_dir5): all 57 cases, the framework's taking at each
  of the video clock's five phases, the half-pixel cases' lines too, and the refresh of every mode
  as at 100 MHz (59.974, 59.937, 50.000, 50.018 a second). With `PIX=4` everything as before.
- `sim/own_ana` with a 125 MHz clock (`make run125`: the video clock a fifth of it, the scanout's
  registers changing every 5th clock): every word of the video measurements as at 100 MHz, the
  same expected values (a field of 1,667,400 cycles at 480p), two seeds. The meter counting every
  clock fails it (2,084,250). `make run` as before.

## 30. The interlaced modes' field sync (2026-12-10, core 1.6.5)

Why: a report of 480i jumping on an arcade monitor behind a direct video board (the picture a few
lines lower for a field, a few times a second), 240p steady there and other cores' 480i too. The
field timing was right (263 and 262 lines in turn, the syncs 262.5 lines apart) and the
measurements steady, so what was left was where in a line the field sync begins. MiSTer's cores
send their video through its `video_cleaner.sv`, which puts every vertical sync edge on a
horizontal sync's leading edge, except in the second field of an interlaced picture, where the
edge is half a line from one: the two places by which a receiver (or anything else that takes
the syncs as numbers, not as a waveform) tells the fields apart. Pinedra's scanout began its
field syncs where a line begins, 130 pixels (10 µs) after the line sync's leading edge, and the
other field's half a line before that: right against each other, but off those two places in
both fields.

### 30.1 The signal

From core 1.6.5 (`rtl/core/scanout.sv`, [`doc/CORE.md`](CORE.md) section 7) the interlaced modes' field sync
begins and ends with the line sync's beginning in the field of the upper lines (lines 243 and 246
at 480i, 290 and 293 at 576i), and half a line before that place, in the same lines, in the field
of the lower lines. Against before, both fields' syncs come 0.84 lines later: the picture stands
that much higher on a CRT (less than two of 480 lines). The progressive modes are bit for bit as
before.

### 30.2 What follows in the framework

Nothing in `fpga/own` changed. What the new place does there:

- **Composite sync** (`sync_comp.sv`, section 11.2): every leading edge is where a line sync
  begins, and one a frame exactly half a line after one (the shorter field's vertical sync).
  Before, the vertical sync's own edge came 130 pixels after a line sync's in one field and 527
  after in the other.
- **Direct video's data enable** (`dv_out.sv`, section 9.4): the line syncs counted between two
  vertical syncs are 259 in both fields at 480i, as at 240p (a line sync that begins with the
  vertical sync is not counted). Before, they were 259 and 260 in turn, and the data enable,
  made from the last field's count, left the picture's last line out in every other field. Now
  it is the same lines in both, the whole picture among them.
- **The 50 Hz modes** have two blank lines before the field sync where the 60 Hz ones have
  three, and the data enable ends three lines before it: at 576i the picture's last line of
  each field goes without it in direct video, as it does at 288p (before: one or two lines in
  turn).
- **W18** (section 3.1) counts 17 after the longer field's sync and 16 after the shorter one's at
  480i (20 and 19 at 576i); it was 17 (20) after both. Main reads the words once when the core
  starts and puts this one into the description of the picture it sends with direct video, so
  with two values in turn that description was 16 on one load and 17 on the next (seen on the
  transmitter: nine loads, both values). The meter therefore reports the smaller count of the
  last two fields while the video is interlaced (`fpga/own/vid_meter.sv`: 16 at 480i, 19 at
  576i), one number whichever field has just ended. Core 1.7.0, the first release with this
  section's field sync.

### 30.3 What was shown in simulation

- `sim/scanout`: every mode, the positions' ends and the refresh table's entries against the
  reference with the new place, at both clocks (`PIX=4`, `PIX=5`); the field syncs half a line
  apart as before.
- `sim/own_ana`: a true interlaced stimulus (fields of 263 and 262, 313 and 312 lines, the syncs
  as above): the composite sync's edges as said, the data enable in the same lines of both
  fields with every pixel of 480i's picture, at both clocks.

## 31. The overlay on a turned screen (2026-12-25, core 1.7.0)

A player whose screen stands on its side (a vertical game, Pinedra Collection's tate mode) sets
`osd_rotate` in MiSTer.ini, and main then asks for a turned menu. Until core 1.7.0 the overlay
took no notice, and the menu lay on its side. `fpga/own/osd_layer.sv`, both overlays.

### 31.1 What main sends

Main draws the same picture as ever. With every show command (6.2) it sends five words, and the
fifth, P4, is the turn (`osd.cpp`, `osd_enable`: `(rot == 1) ? 3 : (rot == 2) ? 1 : 0`):

| `osd_rotate` in MiSTer.ini | P4 | the player's screen | the overlay in the frame |
|---|---|---|---|
| 0 | 0 | as it stands | as section 6.3 |
| 1 ("rotate right (+90°)") | 3 | turned clockwise | its x runs up the frame, its y from left to right |
| 2 ("rotate left (-90°)") | 1 | turned counter-clockwise | its x runs down the frame, its y from right to left |

Bit 0 is "turned by a quarter", bit 1 the way. A show without the word would not be turned
(main always sends it). With `osd_rotate=3` main takes the turn from an arcade entry's `<rotation>` (cw as
1, ccw as 2) for the analog overlay and none for the HDMI one, which is why each overlay keeps
its own turn. Main sends an info box's place and size as ever, (20, 10) or (20, 30) in overlay
pixels, whatever the turn.

For a picture W wide and H high (the menu: 256 by 64 or 128; an info box: its own size),
overlay pixel (ox, oy) is at window pixel (oy, W - 1 - ox) with P4 = 3 and at
(H - 1 - oy, ox) with P4 = 1. Along a line the overlay's y changes, down the frame its x.

### 31.2 How large, and where

- **The size on the screen stays.** An overlay pixel takes as many pixels along a line as it
  took lines unturned, and as many lines as it took pixels (6.3's two sizes changed over):

  | the frame | unturned (pixels x lines) | turned (pixels x lines) | the menu turned, short and tall form |
  |---|---|---|---|
  | 640 x 480 | 1 x 2 | 2 x 1 | 128 or 256 pixels by 256 lines |
  | 1280 x 720 | 2 x 3 | 3 x 2 | 192 or 384 by 512 |
  | 1920 x 1080 | 3 x 4 | 4 x 3 | 256 or 512 by 768 |
  | 640 x 240 and 640 x 288 (15 kHz, a pixel every second video clock) | 1 x 1 | 4 x 1 | 256 or 512 by 256 |
  | 2560 x 1440 (1280 pixels a line from the FPGA, section 15) | 2 x 5 | 3 x 4 | 192 or 384 (twice that on the screen) by 1024 |

- **Pixels that are not square** are the two last rows. Where a frame has fewer than 320 lines
  (the 15 kHz pictures, whose pixels are half as wide as high: where 6.3 shows the overlay's
  lines once) the turned overlay pixel is 4 pixels by 1 line: a line cannot be halved, so a
  character is twice as large as unturned in both directions and keeps its shape. Where a line
  has fewer pixels than the frame has lines (`aw < ah`: each pixel is sent twice by the
  transmitter) it is half the unturned lines in pixels, rounded up, by twice the unturned
  pixels in lines (7 at most). Everything else counts as square. The overlay tells the kinds
  apart by the counted size alone.
- **The menu is centred.** Its 256 columns are more than a 15 kHz frame's 240 lines: 8 columns
  are cut at each end (at 288 lines it fits). No half height when turned.
- **An info box** stands at its (x, y), times the overlay pixel's size, counted from the corner
  that is the top left for the player: with P4 = 3 from the frame's bottom left (x up the
  frame, y to the right), with P4 = 1 from its top right (x down the frame, y to the left). On
  240 lines a box wider than 220 pixels at x = 20 does not fit: its right end for the player is
  cut (with P4 = 3 that is the part above the frame's first line). A box that begins more than
  512 lines above the frame is not shown, and one that would begin left of the frame (P4 = 1)
  begins at its edge.
- MiSTer's own cores place a turned info box from the frame's top left whatever the turn, and
  size a turned overlay pixel as a 256th of the width by one step fewer lines. Ours differs
  where 6.3 allows it: the same size as unturned, the box where the player's top left is.

### 31.3 How it is built

- The show command's P4 is taken with the other parameters, and the place an info box takes
  from the far edge gets the box's own size added on main's clock.
- On the video's side the two counters of 6.3 stay: the one along a line now counts the
  overlay's lines when turned, the one down the frame its columns. Their steps, first and last
  values are worked out after a frame's start with the place, as before. The part of a turned
  overlay above the frame is gone through one line a clock before the first line comes (at
  most 512 clocks; the shortest vertical blanking is thousands).
- The picture memory's address is a counter of its own in the memory's form (text row, column,
  line in the row). Unturned its column steps along a line, turned its row and line do, by plus
  or minus one; which part steps and which way is in the adders' second number. Where a line's
  window begins is put into the counter while the video is blank (it changes at a line's end;
  the blanking has to be two pixels at least, as every mode's is), so the window's start needs
  no choice in front of the memory: a bit of its address is the counter's bit or the step's, a
  function of three signals where it was one of four, for all 15 address bits where 8 had it
  (the other 7 came straight from a register). No level of logic was added there. The overlay's
  delay (five pixels) and the second picture's lane are as they were.
- The place's arithmetic after a frame's start adds x and y as many times as their step says,
  each by a count of its own that runs down (the step's number compared with the step, which
  the turn chooses, in front of an add or subtract was four levels, the module's longest way).
- Measured in isolation (`dut_own_osd` of `rtl/probe/fmax`, one overlay): 383 ALMs and 706
  registers where it had 262 and 642, and 167.6 MHz where it had 180.8, the worst way the
  memory's address at three levels as before. The core has two overlays (HDMI, analog).

### 31.4 What was shown in simulation

- `sim/own_osd`, four seeds, every pixel of both pictures against the reference. After the
  scenes it had (56,603,280 pixels a seed) come both turns at 640 x 240 and 640 x 288 with a
  pixel every second clock, 640 x 480, 1280 x 720, 1920 x 1080, 1280 x 1440, 300 x 120 and
  200 x 100: the menu in both forms, a frame after a longer front porch, info boxes at main's
  two places, at places and sizes drawn at random, one larger than the picture and one far
  out; the turned menu alone at ten more sizes where the kind of picture changes; commands at
  any time with the turn changing; a show without the word after a turned one. 189,863,700
  pixels a seed, 17 to 18 million places of a turned overlay for each turn, no error.
- Unturned the overlay is what it was: the module as it was before this section and the new
  one side by side on the bench's scenes of before, every output bit at every clock (81
  million clocks a seed, four seeds), no difference.
- `sim/own_flt/faults.py`, numbers 12 to 24: thirteen faults put into copies of the source one
  at a time (the turn's way not taken, the turn kept by a show that does not send it, the lines
  or the columns counted the wrong way, the cut columns not gone through, an info box placed
  without its own width or height, the 15 kHz picture's or the doubled pixels' size as on
  square pixels, the sizes not changed over, the line's start loaded too late, and the two
  older faults of the memory's address), each caught by the bench.
- `sim/own_flt` (the HDMI path with the overlay in it, against its copy of before) and
  `sim/own_top` pass as before; neither turns the overlay.

Not seen on a screen yet: which way each turn looks to a player is taken from main's source
and MiSTer.ini's text, and from MiSTer's own overlay for the directions of the two axes.

## 32. The colour carrier for a board with its own encoder (2026-12-27)

Some boards make composite and S-Video themselves, with an encoder chip behind the VGA pins. The
chip takes R, G, B and composite sync, and needs the colour carrier from outside. MiSTer's cores
put it on the vertical sync pin, which composite sync leaves free (11.2), when MiSTer.ini says
`vga_mode=subcarrier`. Until now this framework ignored that mode, and such a board had no
colour with it.

### 32.1 What main sends

With `vga_mode=subcarrier` main sets composite sync (configuration bit 3) and clears the forced
scan doubler (bit 4) by itself. Command 0x41 then comes with P0 bits 1:0 = 0, so our own encoder
is off, P1 to P5 as for S-Video, and P6 bit 0 = 1. P0 bit 2 still says PAL, but nothing
here needs it: the carrier's rate is in the increment (19.2: NTSC, PAL and PAL-M). With `svideo` and `cvbs` P6 is 0. With any other mode P0 = 0 comes
alone and P6 keeps its value, 0 after a reset, as P1 to P5 keep theirs.

### 32.2 What the pins carry

The carrier is the top bit of the phase of 19.3, a square wave of increment / 2^40 x 25 MHz. It
is on the vertical sync pin while all of these hold:

| Condition | Otherwise |
|---|---|
| P6 bit 0 is set | another `vga_mode` |
| composite sync (bit 3) | the pin carries the vertical sync |
| no YPbPr (bit 5) | no RGB for the chip |
| no forced scan doubler (bit 4) | a 31 kHz picture is no TV signal |
| the core's own video (neither bit 2 nor 12) | the HDMI path's picture is no TV signal |

If one of them does not hold, the pin is what it was before this section: high with composite sync,
the vertical sync without. All other pins never change: R, G, B stay R, G, B, the horizontal sync
pin carries composite sync, and direct video on HDMI knows nothing of the carrier.

These are the conditions of MiSTer's framework. As there, only bit 4 counts for the scan
rate: a player who sets the core's own menu to 31 kHz with this mode still has the carrier on
the pin.

### 32.3 How it is built

`yc_enc.sv` gives the phase's top bit out (the phase runs whether the encoder is on or off).
`ctl_system.sv` takes P6 bit 0. `pinedra_top.sv` has one register on the 25 MHz clock, the bit or 1,
and an AND behind the analog stage's vertical sync. The settings come into that clock from
`ctl_system`'s registers, which `Pinedra.sdc` already excepts from timing.

A video clock is 40 ns, so an edge of the carrier is up to 40 ns from its ideal place. The mean rate
is exact to the increment.

### 32.4 What was shown in simulation

`sim/own_top`, the whole framework, a field of the core's video (416,056 video clocks) each:

| Colour | Rising edges on the pin | By the increment |
|---|---|---|
| NTSC | 59,571 | 59,571.65 |
| PAL | 73,786 | 73,785.34 |
| PAL-M | 59,506 | 59,506.18 |

With the carrier on the pin every other analog output is, clock for clock, that of the path as it was
before the encoder. With separate syncs, with YPbPr, with the forced scan doubler and with P6 clear
the vertical sync pin is too, and with the scaler's picture the pins are as before for 807,402 pixel
clocks. `sim/own_ctl` holds the command's bit. The last ten faults of `sim/own_yc/faults.py`, put into
copies of the sources one at a time, are each caught by one of the two benches.
