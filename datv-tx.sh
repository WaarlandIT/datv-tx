#!/usr/bin/env bash
#
# datv-tx.sh - FFmpeg bridge: OBS Virtual Camera (v4l2loopback) + PulseAudio
#              -> constant-bitrate MPEG-TS -> UDP -> SDRangel DATV Modulator
#
# Chain: OBS Studio -> OBS Virtual Camera (/dev/videoN) -> ffmpeg -> udp://HOST:PORT
#        -> SDRangel "DATV Modulator" channel -> ADALM-Pluto TX (e.g. 437 MHz, 70cm)
#
# Usage:  ./datv-tx.sh            (edit the Parameters block, then run)
#         ./datv-tx.sh --print    (only print the computed rates, do not start ffmpeg)
#
set -euo pipefail

usage() {
    cat <<'USAGE'
datv-tx.sh - OBS Virtual Camera + PulseAudio -> constant-bitrate MPEG-TS -> UDP -> SDRangel

Usage:
  ./datv-tx.sh            start the FFmpeg bridge
  ./datv-tx.sh --print    print the computed rates and exit (no ffmpeg)
  ./datv-tx.sh --help     this text

All settings can be overridden from the environment, e.g.:
  VIDEO_DEV=/dev/video10 AVAIL_BPS=440310 CALLSIGN=PA0XYZ ./datv-tx.sh
USAGE
}

case "${1:-}" in
    --help|-h) usage; exit 0 ;;
    --print)   ;;
    "")        ;;
    *)         echo "datv-tx.sh: unknown argument: $1 (try --help)" >&2; exit 2 ;;
esac

# Remember which parameters the caller supplied AND their raw values, BEFORE the
# parameter block below defaults them with ${VAR:-default}. Without this an
# explicit empty value (FPS= ./datv-tx.sh) would silently become the default.
PROVIDED=()
ORIG_VALS=()
for v in VIDEO_DEV AUDIO_SRC AVAIL_BPS MUX_PERCENT PAYLOAD_PERCENT AUDIO_BPS \
         AUDIO_RATE AUDIO_CHANNELS WIDTH HEIGHT FPS GOP_SECONDS SERVICE_ID \
         NETWORK_ID TS_ID PMT_PID VIDEO_STREAM_ID AUDIO_STREAM_ID HOST PORT \
         PKT_SIZE X264_PRESET THREAD_QUEUE_SIZE UDP_BUFSIZE CALLSIGN; do
    if [[ -n "${!v+set}" ]]; then
        PROVIDED+=("$v")
        ORIG_VALS+=("${!v}")
    fi
done

# ---------------------------------------------------------------- Parameters
# -- Inputs -------------------------------------------------------------------
VIDEO_DEV="${VIDEO_DEV:-/dev/video2}"          # v4l2loopback device of the OBS Virtual Camera
AUDIO_SRC="${AUDIO_SRC:-OBS_MONITOR}"          # PulseAudio/PipeWire source: name, or "default"
                                               #   list with: pactl list short sources
                                               #   (e.g. "OBS_MONITOR", "alsa_input.usb-...", "default")
VIDEO_INPUT_FORMAT="${VIDEO_INPUT_FORMAT:-}"   # optional, e.g. "yuyv422" or "nv12"; empty = let ffmpeg probe
AUDIO_RATE="${AUDIO_RATE:-48000}"
AUDIO_CHANNELS="${AUDIO_CHANNELS:-1}"          # mono

# -- Rate budget (values from SDRangel: DATV Modulator "Data rate" field) -----
AVAIL_BPS="${AVAIL_BPS:-329290}"               # "Data rate" SDRangel shows for your symbol rate/FEC/modulation
                                               #   e.g. DVB-S2 QPSK 1/2 @ 333 kS/s -> ~329290 bit/s
MUX_PERCENT="${MUX_PERCENT:-98}"               # muxrate = AVAIL_BPS * 98% (leave 2% headroom for clock slip)
PAYLOAD_PERCENT="${PAYLOAD_PERCENT:-78}"       # video+audio = muxrate * 78% (rest is TS overhead + null packets)
AUDIO_BPS="${AUDIO_BPS:-32000}"                # AAC audio bitrate (32k mono is plenty at this total budget)

# -- Video --------------------------------------------------------------------
WIDTH="${WIDTH:-1280}"                         # OBS base/output canvas should be set to the same aspect
HEIGHT="${HEIGHT:-720}"
FPS="${FPS:-15}"                               # MUST equal the OBS output (virtual camera) fps
GOP_SECONDS="${GOP_SECONDS:-2}"                # keyframe interval in seconds (keyint = FPS * GOP_SECONDS)

# -- MPEG-TS / PSI --------------------------------------------------------------
CALLSIGN="${CALLSIGN:-PA0XYZ}"                 # your amateur callsign (service name + provider)
SERVICE_ID="${SERVICE_ID:-1}"
NETWORK_ID="${NETWORK_ID:-1}"
TS_ID="${TS_ID:-1}"
PMT_PID="${PMT_PID:-4096}"
VIDEO_STREAM_ID="${VIDEO_STREAM_ID:-289}"      # packed into the PMT (PID 0x100 + stream_id 0x21)
AUDIO_STREAM_ID="${AUDIO_STREAM_ID:-337}"      # packed into the PMT (PID 0x100 + stream_id 0x51)

# -- UDP output ----------------------------------------------------------------
HOST="${HOST:-127.0.0.1}"                      # SDRangel DATV Modulator UDP bind address
PORT="${PORT:-5004}"                           # SDRangel DATV Modulator UDP port
PKT_SIZE="${PKT_SIZE:-1316}"                   # 7 * 188 (MPEG-TS packets per UDP datagram)

# -- x264 ----------------------------------------------------------------------
X264_PRESET="${X264_PRESET:-veryfast}"
THREAD_QUEUE_SIZE="${THREAD_QUEUE_SIZE:-512}"  # input thread queue (raise if "Thread message queue blocking")
UDP_BUFSIZE="${UDP_BUFSIZE:-8388608}"          # UDP socket send buffer in BYTES (8 MiB); plain integer only,
                                               #   ffmpeg's ?buffer_size= does NOT understand 8M/8k suffixes

# ---------------------------------------------------------------- Validation
is_uint() { [[ "$1" =~ ^[0-9]+$ ]]; }
die() { echo "datv-tx.sh: $*" >&2; exit 2; }

# Any parameter that was supplied by the caller with an empty value is an error,
# not a request for the default.
for i in "${!PROVIDED[@]}"; do
    [[ -n "${ORIG_VALS[$i]}" ]] || die "${PROVIDED[$i]} is set but empty - remove it or give it a value"
done

for v in AVAIL_BPS MUX_PERCENT PAYLOAD_PERCENT AUDIO_BPS AUDIO_RATE AUDIO_CHANNELS \
         WIDTH HEIGHT FPS GOP_SECONDS SERVICE_ID NETWORK_ID TS_ID PMT_PID \
         VIDEO_STREAM_ID AUDIO_STREAM_ID PKT_SIZE THREAD_QUEUE_SIZE UDP_BUFSIZE; do
    is_uint "${!v}" || die "$v='${!v}' is not a non-negative integer"
done
(( MUX_PERCENT > 0 && MUX_PERCENT <= 100 ))   || die "MUX_PERCENT must be 1..100 (got ${MUX_PERCENT})"
(( PAYLOAD_PERCENT > 0 && PAYLOAD_PERCENT <= 100 )) || die "PAYLOAD_PERCENT must be 1..100 (got ${PAYLOAD_PERCENT})"
(( WIDTH >= 16 && HEIGHT >= 16 ))             || die "WIDTH/HEIGHT too small: ${WIDTH}x${HEIGHT}"
(( WIDTH % 2 == 0 && HEIGHT % 2 == 0 ))       || die "WIDTH/HEIGHT must be even (yuv420p): ${WIDTH}x${HEIGHT}"
(( FPS >= 1 && FPS <= 120 ))                  || die "FPS out of range (1..120): ${FPS}"
(( GOP_SECONDS >= 1 ))                        || die "GOP_SECONDS must be >= 1"
is_uint "${PORT}" || die "PORT='${PORT}' is not a non-negative integer"
(( PORT >= 1 && PORT <= 65535 ))              || die "PORT out of range (1..65535): ${PORT}"
(( PMT_PID >= 16 && PMT_PID <= 8190 ))        || die "PMT_PID out of range (16..8190): ${PMT_PID}"
[[ "${HOST}" =~ ^[A-Za-z0-9._:-]+$ ]]         || die "HOST='${HOST}' is not a plain host name or IP"
[[ "${CALLSIGN}" =~ ^[A-Za-z0-9./_-]+$ ]]     || die "CALLSIGN='${CALLSIGN}' contains spaces or other invalid characters"
(( UDP_BUFSIZE >= 0 ))                        || die "UDP_BUFSIZE is not a number of bytes: ${UDP_BUFSIZE}"

# ---------------------------------------------------------------- Derived rates
MUXRATE=$(( AVAIL_BPS * MUX_PERCENT / 100 ))
PAYLOAD_BPS=$(( MUXRATE * PAYLOAD_PERCENT / 100 ))
VIDEO_BPS=$(( PAYLOAD_BPS - AUDIO_BPS ))

if (( VIDEO_BPS < 50000 )); then
    echo "datv-tx.sh: video bitrate would be ${VIDEO_BPS} bit/s - AVAIL_BPS too low or AUDIO_BPS too high" >&2
    exit 1
fi

KEYINT=$(( FPS * GOP_SECONDS ))
if (( KEYINT < 1 )); then KEYINT=1; fi

# ---------------------------------------------------------------- Reporting
echo "datv-tx.sh: OBS -> ${VIDEO_DEV} (${WIDTH}x${HEIGHT}@${FPS}) + pulse/${AUDIO_SRC}"
echo "  available (SDRangel Data rate) : ${AVAIL_BPS} bit/s"
echo "  muxrate  (${MUX_PERCENT}% of avail)  : ${MUXRATE} bit/s"
echo "  payload  (${PAYLOAD_PERCENT}% of mux)   : ${PAYLOAD_BPS} bit/s"
echo "  video    (payload - audio)     : ${VIDEO_BPS} bit/s  (audio ${AUDIO_BPS} bit/s)"
echo "  x264     : preset=${X264_PRESET} keyint=${KEYINT} (${GOP_SECONDS}s)"
echo "  output   : udp://${HOST}:${PORT}?pkt_size=${PKT_SIZE}&bitrate=${MUXRATE}"
echo "  callsign : ${CALLSIGN}"

if [[ "${1:-}" == "--print" ]]; then
    exit 0
fi

# ---------------------------------------------------------------- Sanity checks
if ! command -v ffmpeg >/dev/null 2>&1; then
    die "ffmpeg not found in PATH"
fi

if ! command -v pactl >/dev/null 2>&1; then
    echo "datv-tx.sh: warning: pactl not found; cannot check the audio source list" >&2
fi

if [[ ! -c "${VIDEO_DEV}" ]]; then
    echo "datv-tx.sh: ${VIDEO_DEV} is not a video device." >&2
    echo "  Is v4l2loopback loaded and is the OBS Virtual Camera started?" >&2
    echo "  Check: lsmod | grep v4l2loopback ; v4l2-ctl --list-devices" >&2
    if command -v v4l2-ctl >/dev/null 2>&1; then
        echo "  v4l2-ctl reports:" >&2
        v4l2-ctl --list-devices 2>&1 | sed 's/^/    /' >&2
    fi
    exit 1
fi

# ---------------------------------------------------------------- FFmpeg bridge
# -input_format is only added when set
VIDEO_IN_ARGS=(-f v4l2 -thread_queue_size "${THREAD_QUEUE_SIZE}")
if [[ -n "${VIDEO_INPUT_FORMAT}" ]]; then
    VIDEO_IN_ARGS+=(-input_format "${VIDEO_INPUT_FORMAT}")
fi
VIDEO_IN_ARGS+=(-i "${VIDEO_DEV}")

# Constant-bitrate H.264 for a constant-rate MPEG-TS:
#   nal-hrd=cbr + force-cfr  -> x264 keeps the bitrate flat incl. filler/short bits
#   -b:v/-maxrate/-bufsize all equal -> peak == average == VBV buffer (1 s)
# Audio is AAC (MP2 is an alternative; Opus is NOT understood by many receivers).
# The muxer pads to -muxrate with null packets; the UDP sink paces packets at "bitrate".
exec ffmpeg -hide_banner -nostdin \
    "${VIDEO_IN_ARGS[@]}" \
    -thread_queue_size "${THREAD_QUEUE_SIZE}" -f pulse -i "${AUDIO_SRC}" \
    -map 0:v:0 -map 1:a:0 \
    -vf "scale=${WIDTH}:${HEIGHT}:flags=bicubic,format=yuv420p" \
    -r "${FPS}" \
    -c:v libx264 -preset "${X264_PRESET}" -tune zerolatency \
    -x264-params "nal-hrd=cbr:force-cfr=1" \
    -b:v "${VIDEO_BPS}" -maxrate "${VIDEO_BPS}" -bufsize "${VIDEO_BPS}" \
    -g "${KEYINT}" -keyint_min "${KEYINT}" -sc_threshold 0 \
    -c:a aac -b:a "${AUDIO_BPS}" -ac "${AUDIO_CHANNELS}" -ar "${AUDIO_RATE}" \
    -mpegts_flags +resend_headers \
    -muxrate "${MUXRATE}" \
    -pcr_period 40 \
    -mpegts_original_network_id "${NETWORK_ID}" \
    -mpegts_transport_stream_id "${TS_ID}" \
    -mpegts_service_id "${SERVICE_ID}" \
    -mpegts_pmt_start_pid "${PMT_PID}" \
    -streamid "0:${VIDEO_STREAM_ID}" -streamid "1:${AUDIO_STREAM_ID}" \
    -metadata service_name="${CALLSIGN}" \
    -metadata service_provider="${CALLSIGN}" \
    -flush_packets 0 \
    -f mpegts "udp://${HOST}:${PORT}?pkt_size=${PKT_SIZE}&bitrate=${MUXRATE}&buffer_size=${UDP_BUFSIZE}"
