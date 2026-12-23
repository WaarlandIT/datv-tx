# DATV transmit manual: OBS → FFmpeg → SDRangel → ADALM-Pluto (70 cm)

Step-by-step manual for transmitting live digital amateur television on Linux.

    OBS Studio -> OBS Virtual Camera (v4l2loopback, /dev/videoN)
               -> FFmpeg (datv-tx.sh) -> MPEG-TS over UDP 127.0.0.1:5004
               -> SDRangel "DATV Modulator" channel (DVB-S2/DVB-S, QPSK)
               -> ADALM-Pluto TX, 70 cm band (e.g. 437 MHz)

Target setup used throughout this manual:

| Item        | Value |
|-------------|-------|
| OS          | Kubuntu 26.04, Wayland session |
| TX hardware | ADALM-Pluto (PlutoSDR / AD9363) |
| Band        | 70 cm, TX on 437 MHz |
| Mode        | DVB-S2 or DVB-S, QPSK, 333-500 kS/s, FEC 1/2 or 2/3 |
| Video in    | OBS Virtual Camera + PulseAudio/PipeWire source |
| Audio       | AAC mono, 32 kbit/s (MP2 is an alternative) |

Notes on certainty: menu and field names in SDRangel change between versions.
Where this manual names a menu, button or field, it is based on the SDRangel
source tree / plugin readmes at the time of writing; **exact wording in your
installed version may differ**. Such spots are marked "(wording may differ by
version)". Everything marked "not verified here" was not tested on the target
hardware for this manual.

---

## 1. Why FFmpeg between OBS and SDRangel

SDRangel's DATV Modulator does **only** channel coding and modulation of an
existing MPEG transport stream (TS). It does not encode video. Its manual says
explicitly that the transport stream must be made outside SDRangel, e.g. with
FFmpeg, and that the TS should have a **constant rate** set with `-muxrate`.

Why that matters, in the modulator's own words:

- Without `-muxrate`, FFmpeg makes a **variable** rate stream. Over a few seconds
  it can be several times higher or lower than its average, even with `-maxrate`.
  That causes choppy audio or video on the receiver.
- The modulator transmits at the fixed DVB data rate of your symbol rate / FEC /
  modulation. If the TS is slower, it sends null packets (padding) to fill the
  time. If the TS is faster than the modulator's data rate, the excess is lost
  or the buffer overflows: the picture stutters or breaks up.
- With UDP input, SDRangel's sender and the Pluto's DAC run on two different
  clocks. If FFmpeg sends at exactly 100 % of the DVB data rate, any tiny
  difference accumulates as a backlog in the modulator, or as underruns.
  Sending about **2 % below** the available data rate gives the system slack:
  every now and then a null packet goes out instead of buffered data.
- The UDP `bitrate=` option paces FFmpeg's packets in time; `-muxrate` only
  sets the average. Both are needed for a truly constant-rate stream.

So: OBS makes pictures and sound; FFmpeg encodes H.264 + AAC, packs them into a
**strictly constant-bitrate** MPEG-TS padded with null packets, and paces it to
UDP; SDRangel adds DVB-S/S2 coding and modulation; the Pluto turns that into RF.

---

## 2. Requirements

Packages (names for Ubuntu 26.04 / Debian-based Kubuntu; exact availability not
verified on 26.04 here):

    sudo apt install ffmpeg v4l2loopback-dkms v4l2loopback-utils v4l-utils \
                     libiio-utils pulseaudio-utils

- `ffmpeg` must have libx264 and the AAC encoder (the Ubuntu package does).
- `v4l2loopback-dkms` + `v4l2loopback-utils`: the virtual camera device.
- `libiio-utils`: provides `iio_info`, `iio_attr` for the Pluto.
- **SDRangel**: not verified how it is packaged on Kubuntu 26.04. Options are a
  Snap (`sudo snap install sdrangel`), a Flatpak, a distribution package, or a
  build from source. If you use the Snap, see 4.4.
- OBS Studio with the Virtual Camera feature (standard in recent OBS).
- Hardware: ADALM-Pluto, a 70 cm antenna or dummy load, a 70 cm bandpass/LO
  filter, and for on-air use a licensed amateur callsign.
- A receiver to check the result: SDRangel's own DATV Demodulator (RTL-SDR,
  Pluto RX, etc. + a second SDR, or a Pluto in loopback via attenuator) or a
  MiniTiouner, or an old DVB-S set-top box (DVB-S only, MPEG-2 only).

> **Linux Mint (and other Ubuntu derivatives)**: Mint is Ubuntu-based, so every
> apt package name above, v4l2loopback/modprobe, Secure Boot/MOK, the OBS
> Virtual Camera and the Pluto udev rule apply unchanged. Mint's default
> desktop is Cinnamon on X11 with PulseAudio (not PipeWire); `pactl list short
> sources` and `-f pulse -i OBS_MONITOR` work exactly the same, and OBS Virtual
> Camera does not depend on Wayland/X11. The only real difference is SDRangel
> packaging: Ubuntu/Mint repositories do not ship it, and Mint enables Flathub
> by default, so a Flatpak install is the common Mint route. A Flatpak
> SDRangel has no `raw-usb` Snap plug; see 4.4 for the sandbox equivalent.

---

## 3. v4l2loopback: the virtual camera device

### 3.1 Install

    sudo apt install v4l2loopback-dkms v4l2loopback-utils v4l-utils

The `-dkms` package rebuilds the module for each new kernel automatically.

### 3.2 Load the module

Load it with a fixed device number and label so OBS, FFmpeg and you agree on
what `/dev/videoN` is:

    sudo modprobe v4l2loopback exclusive_caps=1 card_label="OBS Virtual Camera"

Useful parameters:

| Param | Meaning |
|-------|---------|
| `video_nr=10` | force `/dev/video10` instead of a random free number |
| `card_label="OBS Virtual Camera"` | name OBS looks for and shows in `v4l2-ctl --list-devices` |
| `exclusive_caps=1` | report capture-only to most apps, so FFmpeg will open it as capture |
| `devices=1 max_buffers=2` | one device, two buffers (common values) |

Check:

    lsmod | grep v4l2loopback
    v4l2-ctl --list-devices

Make it load at boot (optional, recommended once it works):

    echo "options v4l2loopback video_nr=10 card_label=\"OBS Virtual Camera\" exclusive_caps=1" \
      | sudo tee /etc/modprobe.d/v4l2loopback.conf
    echo v4l2loopback | sudo tee /etc/modules-load.d/v4l2loopback.conf

Then set `VIDEO_DEV=/dev/video10` in `datv-tx.sh` (or adjust `video_nr` to the
one the script already uses).

### 3.3 Secure Boot: module not signed / "Key was rejected by service"

With Secure Boot enabled the kernel refuses unsigned out-of-tree modules. You
see something like:

    modprobe: ERROR: could not insert 'v4l2loopback': Key was rejected by service

Options, in order of preference for a hobby machine:

1. **Sign the module yourself with a MOK** (keeps Secure Boot on). Typical
   sequence (exact paths depend on your kernel and whether `dkms` already
   generated a keypair; check `/var/lib/dkms/v4l2loopback/`):
   - Create a keypair and sign the `.ko` files with `scripts/sign-file` from
     the kernel headers, or enable DKMS MOK signing.
   - Enroll the public key: `sudo mokutil --import <key>.pub`, then reboot and
     confirm in the blue MOK Manager screen.
   - `sudo modprobe v4l2loopback ...` should now work.
2. **Disable Secure Boot** in the UEFI firmware (simplest, lowers boot
   security). Some distributions ship an Ubuntu-signed `v4l2loopback` in a
   driver package that Open Kernel modules may accept; not verified here for
   Kubuntu 26.04.

Verify with `mokutil --sb-state`.

### 3.4 OBS Virtual Camera

In OBS: **Start Virtual Camera** (button in the Controls dock, "Start Virtual
Camera" / "Start Virtual Cam"). The Camera selector next to it should list the
v4l2loopback device. If OBS cannot start it:

- The module is not loaded: `lsmod | grep v4l2loopback`.
- Another program holds the device: close it, then retry OBS.
- Wrong label: OBS looks for a device labelled "OBS Virtual Camera" (it can
  also run `modprobe v4l2loopback exclusive_caps=1 card_label='OBS Virtual Camera'`
  itself if allowed; run it manually as root first).

Once started, FFmpeg sees the camera as a capture device, e.g. `/dev/video2`
or `/dev/video10` — check with `v4l2-ctl --list-devices` and put that path in
`VIDEO_DEV`.

### 3.5 Match OBS output fps to the script fps

Set OBS's Settings → Video → **Base (Canvas) Resolution** and **Output
(FPS)** so that the FPS equals `FPS` in `datv-tx.sh` (default 15). Also set
the Common FPS value on the Virtual Camera ("Start Virtual Camera" property /
Setings → Video) to the same number.

Why: FFmpeg is told `-r 15` and a CBR bitrate. If OBS produces 30 fps and
FFmpeg is asked for 15, every second frame is dropped and FFmpeg's `drop`
counter rises; if OBS produces fewer frames than 15, FFmpeg duplicates frames.
A constant mismatch wastes CPU and shows up in FFmpeg's log as `drop=` or
`dup=` counters instead of `drop=0`. Keeping the two equal is the cheap fix.

Set the OBS canvas to the same resolution as `WIDTH`x`HEIGHT` (1280x720 by
default here) so FFmpeg does not have to rescale.

---

## 4. SDRangel with the Pluto as TX device

### 4.1 Add the PlutoSDR output (TX) device

1. Start SDRangel. In the main window's device toolbar, click the **sample sink
   (TX) add** button (the one with the arrow going *into* the radio icon; the
   tooltip says "Add sample sink" or similar — wording may differ by version).
2. Pick **PlutoSDR** from the list, choose the scan entry or device number.
   The device appears in the TX section with frequency, sample rate etc.
3. If the Pluto is found but then fails on start with a "magenta" error icon,
   see 4.3 (permissions) and 4.5 (sample rate).

### 4.2 Finding the libiio URI

SDRangel talks to the Pluto through libiio. Two common transports:

- **USB**: `usb:BUS.DEV.PORT` (older libiio: `usb:BUS.ADDRESS`), e.g.
  `usb:1.3.5`. The Pluto enumerates as a USB device with two interfaces
  (storage mass-storage + IIO). It is discovered automatically by a scan.
- **IP**: `ip:192.168.2.1` (Pluto's default USBD Ethernet gadget address) or
  `ip:pluto.local`. Requires a working `usb0`/network interface; more setup.

Find what libiio sees:

    iio_info -s

It prints one line per context with a URI like `usb:1.3.5` or
`ip:192.168.2.1` and a description containing `serial=...` and `PlutoSDR`.
Use the URI it reports. `iio_attr -u usb:1.3.5 -i` (or with `ip:192.168.2.1`)
should answer if the context is reachable.

In SDRangel the scan usually finds the Pluto by itself; if you need to enter
it by hand (for example an IP Pluto that mDNS does not find), the SDRangel docs
for the Pluto plugins say to create a non-discoverable device reference under
**Preferences → Devices** (user arguments dialog, hardware ID `PlutoSDR`,
argument `uri=ip:192.168.2.1` or `uri=usb:1.3.5`), effective after restart.
"(wording may differ by version)"

### 4.3 udev permissions

As a normal user, the Pluto's USB nodes are root-only unless udev rules are
installed. The Analog Devices `plutosdr-fw`/libiio packages ship
`/etc/udev/rules.d/90-libiio.rules` or `53-adi-plutosdr-usb.rules` with
`SUBSYSTEM=="usb", ATTR{idVendor}=="0456", ATTR{idProduct}=="b673", MODE="0666"`
or GROUP="plugdev". If `iio_info -s` shows the device but opening it fails
with "Permission denied":

    sudo apt install libiio0 libiio-utils      # to get the udev rule
    ls /lib/udev/rules.d/ /etc/udev/rules.d/ | grep -i -E 'iio|pluto|adi'
    sudo udevadm control --reload-rules && sudo udevadm trigger
    # add yourself to the group used in the rule, then re-login
    sudo usermod -aG plugdev "$USER"

Replug the Pluto afterwards. Check with `ls -l /dev/bus/usb/*/*` for the
`0456:b673` device (serial numbers, not needed).

### 4.4 Snap SDRangel and `raw-usb`

If SDRangel is installed as a Snap it is confined and cannot see USB devices
until the interface is connected:

    sudo snap connect sdrangel:raw-usb
    sudo snap connect sdrangel:hardware-observe
    # optional, if you use other devices:
    sudo snap connect sdrangel:camera
    sudo snap connect sdrangel:alsa
    sudo snap connect sdrangel:pulseaudio

`snap connections sdrangel` shows the state. `raw-usb` is the one the Pluto
needs. Also check that `iio_info` (from the Apt `libiio-utils` package) works
outside the snap first: if the host cannot reach the Pluto, the snap won't
either.

**Linux Mint — Flatpak instead of Snap.** Mint enables Flathub by default, so
SDRangel is commonly installed as a Flatpak (`flatpak install flathub
org.sdrangel.SDRangel`; verify the application ID with `flatpak search
sdrangel` — names can differ between builds). A Flatpak is sandboxed like a
Snap but has no `raw-usb` interface, so USB access has to be granted
explicitly. The exact override syntax depends on the Flatpak's permissions;
the usual need is access to `/dev/bus/usb` (and, if the Pluto udev rule creates
a device node under `/dev`, that path too):

    flatpak override --user --device=usb org.sdrangel.SDRangel
    flatpak override --user --filesystem=/dev/bus/usb org.sdrangel.SDRangel

`flatpak info --show-permissions org.sdrangel.SDRangel` shows what the app
already has; `flatpak permissions` lists user overrides. If the Pluto still
does not appear, check the same `iio_info -s` outside the sandbox and confirm
the udev rule (4.3) is in place — the Flatpak inherits the host's udev rules,
not the Snap's plugs. The DATV Modulator settings (4.5) and all FFmpeg/OBS
steps are identical.

### 4.5 DATV Modulator channel settings

1. With the Pluto TX device added and **started** (green square), open the
   **channel add (TX)** menu and add **DATV Modulator** ("DATV Mod" in older
   versions; wording may differ by version).
2. In the channel's window set:

   | Setting | Value for this setup |
   |---------|----------------------|
   | Standard | `DVB-S2` (or `DVB-S` for legacy receivers) |
   | Modulation | `QPSK` |
   | Symbol rate | `333 kS/s` … `500 kS/s` (start at 333) |
   | FEC | `1/2` (or `2/3`) |
   | Roll-off (DVB-S2) | `0.25` or `0.2` (DVB-S: `0.35`) |
   | Transport stream source | `UDP` |
   | UDP IP address | `127.0.0.1` |
   | UDP port | `5004` |
   | Sample rate (top field) | 4x symbol rate or more, multiple of symbol rate (see 5.4) |
   | Channel power | start low — see section 6 |

   The channel's **Data rate** field then shows the bitrate the selected
   standard/FEC/symbol rate can carry. **That is the number you put in
   `AVAIL_BPS`** (read it here, not from a table).
3. The UDP field (label "UDP IP address", plus "UDP port") "(wording may
   differ by version)" is the *bind* address of the socket SDRangel opens;
   FFmpeg sends to the same address and port.

### 4.6 DVB-S2 versus DVB-S

DVB-S has no PL header loss, so SDRangel's data rate is slightly lower for
DVB-S than for DVB-S2 at the same symbol rate and FEC (see the table in
section 5). DVB-S is the safer choice for older receivers and set-top boxes;
DVB-S2 with QPSK is common on 70 cm. Start with DVB-S2 QPSK 1/2 and fall back
to DVB-S if the receiver does not lock.

### 4.7 Pluto TX sample rate

The Pluto's AD9363 DAC wants a sample rate that is a multiple of the symbol
rate and comfortably above it. The DATV Modulator's own sample rate is a
multiple of the symbol rate; the Pluto plugin's baseband sample rate should be
**at least about 4x the symbol rate** (e.g. 1.33 MS/s for 333 kS/s, 2 MS/s for
500 kS/s). The channel Modulator field where the sample rate is set may be
labelled "Sample rate" (wording may differ by version).

---

## 5. Sizing bitrates from SDRangel's "Available Data Rate"

The DATV Modulator shows the transport-stream rate its settings allow. In the
SDRangel source the function is `DATVModSettings::getDVBSDataBitrate()` and the
GUI field is the "Data rate" (the plugin README: "Data rate … supported by the
DVB-S channel"). Your build may call it "Available Data Rate". **Always use
the number shown by SDRangel, do not trust a formula copy.**

For reference, the formula SDRangel uses:

- DVB-S: `rate = SR × bits_per_symbol × (188/204) × conv_fec`
  (QPSK: 2 bits/symbol)
- DVB-S2: `rate = round(SR × bits_per_symbol × FEC × PL)` where the FEC factor
  is `(uncoded − 80)/64800` and the PL factor is `32400/(32400+90)`;
  QPSK: 2 bits/symbol.

Worked values (computed with that formula; check against your SDRangel):

| Mode | SR kS/s | FEC | QPSK data rate | muxrate (98 %) | payload (78 % of mux) | video (payload − 32k audio) |
|------|---------|-----|----------------|--------------|--------------|-----------------------|
| DVB-S2 | 333 | 1/2 | 329 290 | 322 704 | 251 709 | 219 709 |
| DVB-S2 | 333 | 2/3 | 440 310 | 431 504 | 336 573 | 304 573 |
| DVB-S2 | 500 | 1/2 | 494 429 | 484 540 | 377 941 | 345 941 |
| DVB-S2 | 500 | 2/3 | 661 127 | 647 904 | 505 365 | 473 365 |
| DVB-S | 333 | 1/2 | 306 882 | 300 744 | 234 580 | 202 580 |
| DVB-S | 500 | 1/2 | 460 784 | 451 568 | 352 223 | 320 223 |

### The chain of percentages

- **`muxrate` and UDP `bitrate=` ≈ 2 % below the Data rate.**
  `MUXRATE = AVAIL_BPS × MUX_PERCENT / 100` with `MUX_PERCENT=98`. The 2 %
  margin absorbs the clock difference between PC and Pluto, so the modulator
  gets a moment to send null packets instead of building a backlog.
- **Video + audio ≈ 75-80 % of muxrate.** The rest is MPEG-TS packet
  overhead (PAT/PMT/PCR, stuffing, null packets for the 2 % margin) and
  decoder freedom. `PAYLOAD_PERCENT=78` is a good default.
- **`VIDEO_BPS = PAYLOAD_BPS − AUDIO_BPS`.** The script computes all three
  and prints them, then `exec ffmpeg`.

### Worked example (DVB-S2, QPSK, 1/2, 333 kS/s)

1. SDRangel Data rate ≈ **329 290 bit/s** → `AVAIL_BPS=329290`
2. `MUXRATE = 329 290 × 0.98 = 322 704 bit/s`
3. `PAYLOAD = 322 704 × 0.78 = 251 709 bit/s`
4. `AUDIO_BPS = 32 000` (AAC mono) → `VIDEO_BPS = 219 709 bit/s`
5. In FFmpeg: `-b:v 219709 -maxrate 219709 -bufsize 219709 -muxrate 322704`
   and `udp://127.0.0.1:5004?pkt_size=1316&bitrate=322704`

At 333 kS/s DVB-S2 QPSK 1/2 this is a 1280×720 @ 15 fps picture that looks
good, or 640×360 at higher quality. If you go to 500 kS/s or FEC 2/3 you get
more room: raise WIDTH/HEIGHT or FPS first, then the bitrates per 7% of data
rate.

### Bandwidth on the bandplan

Occupied bandwidth ≈ **symbol rate × (1 + roll-off)**. The rule of thumb is
**≈ 1.35 × symbol rate** for DVB-S (roll-off 0.35) and DVB-S2 with roll-off
0.35; DVB-S2 with roll-off 0.25 gives 1.25 ×, with 0.2 gives 1.2 ×. Using the
1.35 figure:

| SR | ≈ bandwidth (×1.35) |
|----|---------------------|
| 333 kS/s | ≈ 450 kHz |
| 400 kS/s | ≈ 540 kHz |
| 500 kS/s | ≈ 675 kHz |

A 500 kS/s signal is therefore about 675 kHz wide; keep it inside a clear
piece of the bandplan.

---

## 6. Pluto-specific advice

- **Clock accuracy and calibration.** The Pluto's 40 MHz reference has a
  tolerance of the order of ±10 ppm (typical TCXO specs; check your board
  revision). At 437 MHz 10 ppm is about ±4.4 kHz — enough to push the signal
  off the receiver's frequency bin. Measure the Pluto's actual frequency error
  (a known carrier with a calibrated receiver, or a GPS-locked reference), then
  set the LO ppm correction in SDRangel's Pluto plugin (the "LO ppm correction"
  slider, range ±20 ppm in 0.1 steps, applied in hardware and shared by RX
  and TX). Re-check after warming up.
- **Cooling.** The AD9363 gets warm; sustained TX at even low power heats the
  board. The Pluto plugin shows **Board temperature** (updated every ~5 s).
  Keep it out of a closed plastic box; a small heatsink or a fan on the
  board is cheap. A hot board drifts.
- **Direct USB port.** Use a direct port on the PC or a powered hub with
  decent power; avoid unpowered hubs and long thin cables. The Pluto draws
  its power from USB and the TX path pulls more than idle. A starved Pluto
  drops USB or resets at the worst moment.
- **Device sample rate ≈ 4× symbol rate or more,** and a multiple of the
  symbol rate (1.33 MS/s at 333 kS/s, 2 MS/s at 500 kS/s). Too close to the
  symbol rate leaves no room for the pulse-shaping filter and the alias
  images.
- **Start with very low TX power** and work up. Use the Pluto plugin's
  attenuation (0 to 89.75 dB in 0.25 dB steps). Overdriving the Pluto creates
  intermodulation and a splattered spectrum, not just "louder". Watch the
  receiver's MER/SNR, not the S-meter: increase power only until the MER
  stops improving.
- **Output filtering.** The AD9363 is a direct-conversion transmitter; its
  output contains harmonics and images (for 437 MHz: the 2nd harmonic at
  874 MHz, 3rd at 1311 MHz, and images around the DAC sample-rate multiples).
  Always put a 70 cm bandpass (or low-pass) filter between the Pluto and an
  antenna or amplifier. The Pluto's output is broadband "dirty"; a filter is
  not optional when you transmit on air.
- **Linear amplifier with back-off.** On 70 cm you will almost always use a
  separate RF amplifier. DATV is sensitive to non-linearity: AM/AM and AM/PM
  distortion spreads the signal and raises the bit error rate. Back the
  amplifier off (e.g. to 20-30 % of its rated output, whatever keeps MER best)
  or use a class-A/linear amp; do not run a class-C stage for DVB-S/S2.

---

## 7. 70 cm band and licensing notes

- **Bandwidth**: see section 5 — occupied bandwidth ≈ 1.35 × symbol rate
  (roll-off 0.35). 333 kS/s ≈ 450 kHz, 500 kS/s ≈ 675 kHz.
- **437 MHz** is inside the 430-440 MHz amateur allocation (Region 1), but the
  **435-438 MHz** part is the **IARU Region 1 amateur-satellite segment**,
  shared with satellites. Check your national bandplan (in the Netherlands:
  VERON) before putting a 450-675 kHz wide DATV signal at 437 MHz:
  437 MHz is the usual 70 cm DATV activity centre, but you must be sure your
  emission fits the bandplan's bandwidth limit and does not sit on top of
  satellite activity. Moving the centre frequency up or down a little, or
  narrowing the symbol rate, may be the fix. (The bandplan is a national
  matter; the IARU Region 1 plan and your national society's plan are the
  authority.)
- **Licence and identification**: transmitting requires an amateur licence
  that permits the mode, frequency and bandwidth. Identify with your callsign
  (the script puts `CALLSIGN` in the MPEG-TS service name and provider, which
  most DATV receivers display, and you should also identify by voice or
  Morse/CW-beacon as your licence requires, at the interval your licence
  specifies). Never transmit without a filter and an antenna/dummy load.

---

## 8. Alternative: Pluto DATV firmware (modulation inside the Pluto)

Instead of SDRangel doing the DVB-S/S2 modulation in software and sending
baseband samples to the Pluto, you can flash the Pluto with a DATV-specific
firmware (F5OEO's PlutoDVB / "DATV firmware" lineage) where the FPGA
implements the DVB-S/S2 modulator (the PlutoDVB2 firmware says it uses the
Open Research Institute `dvb_fpga` DVB-S2 modulator in the FPGA). With that
firmware:

- The Pluto accepts a transport stream (or IP/DVB-GSE) and modulates it
  itself; no SDRangel and no sample-rate bottleneck on the PC.
- Control is via the `pluto.local` web page or MQTT (PlutoDVB2), and it can
  also be used as a standard Pluto again (with a PTT on GPIO).

**Check the project's current status before relying on it.** The firmware
and its tooling have changed hands and names several times (F5OEO's original
"only for the brave" firmware, PlutoDVB, PlutoDVB2 on F5OEO/plutosdr-fw on
GitHub). Release status, supported Pluto revisions, Ethernet vs USB setup and
the matching control software change over time. Look at the current repository
and its latest release, not a blog post or an old CQ-TV article. Nothing in
this section was tested here.

---

## 9. GPU encoding: not worth it at these bitrates

At 220-350 kbit/s for 1280×720 @ 15 fps, **x264 on the CPU (veryfast) is the
right choice**. The load is small (one CPU core handles it easily at
`veryfast`), and x264's rate control and CBR behaviour (`nal-hrd=cbr`,
`force-cfr=1`, exact `-b:v/-maxrate/-bufsize`) is predictable. Hardware
encoders (NVENC, VA-API, QSV) have coarser rate control, worse quality per
bit and, on some drivers, a minimum bitrate or GOP behaviour that fights the
constant-rate MPEG-TS. An NVIDIA GPU buys you nothing here.

If you want to try it anyway — **optional, untested**:

    ffmpeg -hide_banner \
      -f v4l2 -thread_queue_size 512 -i /dev/video2 \
      -f pulse -i OBS_MONITOR \
      -map 0:v:0 -map 1:a:0 \
      -vf "scale=1280:720:flags=bicubic,format=yuv420p" -r 15 \
      -c:v h264_nvenc -preset p1 -tune ll -rc cbr -b:v 220k -maxrate 220k -bufsize 220k \
      -g 30 -bf 0 \
      -c:a aac -b:a 32k -ac 1 -ar 48000 \
      -f mpegts -muxrate 322704 -pcr_period 40 \
      -mpegts_original_network_id 1 -mpegts_transport_stream_id 1 \
      -mpegts_service_id 1 -mpegts_pmt_start_pid 4096 \
      -streamid 0:289 -streamid 1:337 \
      -metadata service_name="PA0XYZ" -metadata service_provider="PA0XYZ" \
      -flush_packets 0 \
      "udp://127.0.0.1:5004?pkt_size=1316&bitrate=322704"

Check the FFmpeg log for `speed=1.0x` or more and `drop=0`; if `speed` is
below 1.0 the GPU rate control is not keeping up and x264 is the better path.

---

## 10. Troubleshooting

Run the script, then look at FFmpeg's status line and SDRangel's fields.

| Symptom | Likely cause | What to do |
|---------|--------------|------------|
| `Thread message queue blocking` / "UDP buffer overflows" in the log | Input burst or the UDP send buffer is too small | Raise `-thread_queue_size` (script: `THREAD_QUEUE_SIZE`) and/or the UDP `buffer_size=` (script: `UDP_BUFSIZE`, a plain byte count such as 8388608 — ffmpeg's URL option does not accept an `8M` suffix); lower CPU load. |
| Stutter, choppy audio or video, periodic artefacts | `muxrate` too high for the modem settings, `speed` < 1.0x, or the receiver drops data | Compare `MUXRATE` with SDRangel's Data rate; lower `WIDTH`/`HEIGHT`/`FPS`; check `speed=`. |
| No `/dev/videoN`, OBS cannot start Virtual Camera | v4l2loopback not loaded or not built (Secure Boot / DKMS) | `lsmod \| grep v4l2loopback`; `sudo modprobe v4l2loopback exclusive_caps=1 card_label="OBS Virtual Camera"`; see 3.3; check DKMS status `dkms status`. |
| No audio on the receiver (video fine) | Audio codec not supported by the receiver: **Opus** is understood by SDRangel's own demodulator but **not by many other / hardware receivers** | Use **AAC** (script default) or **MP2** (`-c:a mp2 -b:a 32000`). AAC-LC is widely supported; for an old DVB-S set-top box use MP2 + MPEG-2 video. |
| FFmpeg `speed=0.87x` (below 1.0x) | CPU cannot encode in real time | Lower resolution/fps, or `X264_PRESET=ultrafast`; close other load. `speed` below 1.0 means the input is being consumed faster than real time is processed and the stream will not keep up with live video. |
| `drop=12` in the FFmpeg status line | Frames discarded because the pipeline fell behind (or OBS fps ≠ requested fps) | Make OBS output FPS equal `FPS` in the script; raise `THREAD_QUEUE_SIZE`; reduce load. `drop=0` is the target. |
| A long fixed or growing delay (e.g. 90 s) between OBS and the receiver | Buffering somewhere in the chain | See the isolation steps below. |
| SDRangel decodes but no picture, audio only, or vice versa | Video codec not supported by receiver (e.g. HEVC/MPEG-4 on an old DVB-S box) | Use H.264 (script) and check the receiver; for an old box use MPEG-2. |
| Pluto not found / `iio_info -s` empty | USB cable, permissions, snap/flatpak confinement | Direct port; udev rule (4.3); `sudo snap connect sdrangel:raw-usb` (4.4); on Mint/Flatpak use `flatpak override --user --device=usb <app-id>` (4.4). |
| "dts < pcr, TS is invalid" (FFmpeg warning) | Video+audio bits are too close to `muxrate` | Lower `PAYLOAD_PERCENT` or `AUDIO_BPS`, or raise `AVAIL_BPS` to match SDRangel. |

### Long fixed or growing delay — isolation procedure

A 90 s delay is nearly always buffering, not "the Pluto is slow". Find the
stage that holds data, one step at a time:

1. **Local `ffplay` test (UDP, different port).** Run `datv-tx.sh` but with
   `PORT=6000` and no SDRangel listening, and in another terminal:

        ffplay -f mpegts "udp://127.0.0.1:6000?fifo_size=2000&overrun_nonfatal=1"

   (or `ffprobe -f mpegts -i udp://127.0.0.1:6000`). If ffplay shows the
   picture with no noticeable delay, the delay is downstream of FFmpeg (steps
   2-4). If ffplay is already a minute behind, the delay is inside FFmpeg or
   OBS (input queues, `THREAD_QUEUE_SIZE`, OBS's own buffering).
2. **Check the SDRangel buffer indicator.** SDRangel's DATV modulator / UDP
   input shows a buffer fill or an "underrun/backlog" counter (the field
   names differ by version). A buffer that sits near full or keeps growing
   means FFmpeg is sending **faster** than the modulator consumes: the
   `muxrate` is above the modulator's data rate (or the 2 % margin is lost).
   Drop `MUX_PERCENT` to 97 and/or make sure `AVAIL_BPS` equals SDRangel's
   Data rate exactly.
3. **Start the TX before FFmpeg.** Start the Pluto TX device and the DATV
   Modulator channel first, then start FFmpeg. If the modulator opens its
   socket after FFmpeg has started, the first seconds of packets go into a
   void or a backlog forms. The modulator should show the UDP bitrate rising steadily once FFmpeg runs.
4. **Receiver-side buffering.** A DVB-S receiver, a set-top box or a VLC /
   ffplay buffer of its own can hold 10-30 s; a hardware DVB-S box can take
   longer to lock and to fill its video buffer. Compare with a second
   receiver or with SDRangel's demodulator, and reset/restart the receiver
   after the signal is stable. A 90 s delay that stays fixed (does not grow)
   is a receiver buffer; one that grows is a source/modulator side mismatch.
5. If the delay grows with the SDRangel buffer indicator also growing, it is
   the clock/rate mismatch of step 2 — not the receiver.

---

## 11. Final checklist

- [ ] v4l2loopback loaded: `lsmod | grep v4l2loopback`, `/dev/videoN` present
- [ ] Secure Boot handled (MOK-signed module or Secure Boot off)
- [ ] OBS Virtual Camera started; device appears in `v4l2-ctl --list-devices`
- [ ] OBS canvas = `WIDTH`x`HEIGHT`, OBS FPS = `FPS` (15)
- [ ] SDRangel Pluto TX device added and started; Data rate noted
- [ ] DATV Modulator: Standard DVB-S2 (or DVB-S), QPSK, SR 333 kS/s, FEC 1/2,
      roll-off 0.25, source UDP, 127.0.0.1, port 5004
- [ ] `AVAIL_BPS` in `datv-tx.sh` = SDRangel's Data rate
- [ ] Bandpass/LO filter between Pluto and antenna/amplifier
- [ ] TX attenuation high at first (low power); amplifier backed off
- [ ] `bash -n datv-tx.sh`, then `./datv-tx.sh` and check `speed >= 1.0x`, `drop=0`
- [ ] Receiver shows picture and audio, service name = callsign
- [ ] Frequency inside the bandplan, callsign identification per licence
- [ ] Board temperature stable; no growing SDRangel buffer

---

## 12. References

SDRangel (source and plugin documentation — checked while writing):
- DATV modulator plugin: https://github.com/f4exb/sdrangel/blob/master/plugins/channeltx/moddatv/readme.md
  (constant `-muxrate`, UDP `bitrate=` 2 % below the data rate, pkt_size 1316,
  ffmpeg example, codec notes)
- Data-rate formula: https://github.com/f4exb/sdrangel/blob/master/plugins/channeltx/moddatv/datvmodsettings.cpp
  (`getDVBSDataBitrate`)
- PlutoSDR output plugin: https://github.com/f4exb/sdrangel/blob/master/plugins/samplesink/plutosdroutput/readme.md
  (LO ppm correction, sample rates, FIR, attenuation, board temperature)
- PlutoSDR scan / URIs: https://github.com/f4exb/sdrangel/blob/master/devices/plutosdr/deviceplutosdrscan.cpp
  (`usb:`/`ip:` prefixes)
- Snap plugs: https://github.com/f4exb/sdrangel/blob/master/snap/snapcraft.yaml
  (`raw-usb`, `hardware-observe`, ...)

FFmpeg:
- mpegts muxer options: https://ffmpeg.org/ffmpeg-formats.html#mpegts
- libx264 / x264-params: https://ffmpeg.org/ffmpeg-codecs.html
- UDP protocol options (`bitrate`, `pkt_size`, `buffer_size`): `ffmpeg -h protocol=udp`

OBS / v4l2loopback / Secure Boot:
- v4l2loopback: https://github.com/umlaeute/v4l2loopback
- Kernel module signing (MOK, sign-file): https://docs.kernel.org/admin-guide/module-signing.html
- OBS Virtual Camera + v4l2loopback module parameters (OBS uses
  `modprobe v4l2loopback exclusive_caps=1 card_label='OBS Virtual Camera'`):
  https://github.com/obsproject/obs-studio/issues/3929

Analog Devices / Pluto / DATV:
- ADALM-Pluto wiki: https://wiki.analog.com/university/tools/pluto
- libiio: https://github.com/analogdevicesinc/libiio  (`iio_info -s`)
- Pluto DATV firmware (PlutoDVB2): https://github.com/F5OEO/plutosdr-fw —
  check current status and releases
- BATC wiki, 70 cm DATV (437 MHz activity centre):
  https://wiki.batc.org.uk/70cm_DATV
- BATC wiki, Adalm Pluto: https://wiki.batc.org.uk/Adalm_Pluto
- IARU Region 1 bandplan / VHF Handbook: https://www.iaru-r1.org/

Amateur radio:
- IARU Region 1 bandplan (430-440 MHz, 435-438 MHz amateur-satellite):
  https://www.iaru-r1.org/reference/band-plans/
- National bandplan: your national society (in the Netherlands: VERON,
  https://www.veron.nl)

Not verified here: the exact SDRangel packaging and menu wording on Kubuntu (and therefore on Mint, which inherits it)
26.04, exact udev rule filename shipped on your system, the current Pluto
DATV firmware release state, the NVENC example.
