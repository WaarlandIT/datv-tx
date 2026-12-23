# datv-tx

Live DATV transmit chain on Linux: OBS Studio -> OBS Virtual Camera
(v4l2loopback) -> FFmpeg (constant-bitrate MPEG-TS over UDP) -> SDRangel
DATV Modulator -> ADALM-Pluto TX (70 cm).

Files:

- `MANUAL.md` — step-by-step manual: why FFmpeg, v4l2loopback + Secure Boot,
  SDRangel Pluto TX and DATV Modulator settings, bitrate sizing, Pluto advice,
  70 cm notes, troubleshooting table, checklist, references.
- `datv-tx.sh` — the FFmpeg bridge. Edit the Parameters block at the top
  (`VIDEO_DEV`, `AUDIO_SRC`, `AVAIL_BPS`, `WIDTH`, `HEIGHT`, `FPS`,
  `CALLSIGN`, …), then run it. `./datv-tx.sh --print` shows the computed
  rates without starting FFmpeg.

Quick check:

    bash -n datv-tx.sh
    ./datv-tx.sh --print

Tested here: `bash -n`, `--print`, and the exact FFmpeg argument set against
lavfi test sources (x264 CBR + AAC -> MPEG-TS over UDP, measured ~323.5 kbit/s
for a 322 704 bit/s muxrate, PCR/PSI/PIDs verified with ffprobe). Not tested:
v4l2loopback, OBS, PulseAudio capture and an actual Pluto/SDRangel run.

Licence: AGPL-3.0 (see `LICENSE`).
