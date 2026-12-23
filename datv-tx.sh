#!/usr/bin/env bash
#
# datv-tx.sh - FFmpeg bridge: OBS Virtual Camera (v4l2loopback) + PulseAudio
#              -> constant-bitrate MPEG-TS -> UDP -> SDRangel DATV Modulator
#
# Chain: OBS Studio -> OBS Virtual Camera (/dev/videoN) -> ffmpeg -> udp://HOST:PORT
#        -> SDRangel "DATV Modulator" channel -> ADALM-Pluto TX (e.g. 437 MHz, 70cm)
#
# Usage:  ./datv-tx.sh            (edit the Instellingen block, then run)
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
USAGE
}

case "${1:-}" in
    --help|-h) usage; exit 0 ;;
    --print)   ;;
    "")        ;;
    *)         echo "datv-tx.sh: unknown argument: $1 (try --help)" >&2; exit 2 ;;
esac

# ---------------------------------------------------------------- Instellingen
# Verander hieronder alleen de waarden (tussen de aanhalingstekens).
# Niets anders in dit bestand aanpassen.

CALLSIGN="PA0XYZ"              # je roepnaam, verschijnt in beeld bij de ontvanger
VIDEO_DEV="/dev/video2"        # videobron (OBS Virtual Camera); controleer met v4l2-ctl --list-devices
AUDIO_SRC="OBS_MONITOR"        # geluidsbron; lijst met: pactl list short sources
AVAIL_BPS="329290"             # "Data rate" die SDRangel toont bij jouw symboolrate/FEC (bit/s)
WIDTH="1280"                   # beeldbreedte (OBS op dezelfde verhouding zetten)
HEIGHT="720"                   # beeldhoogte
FPS="15"                       # beelden per seconde, gelijk aan OBS Virtual Camera
AUDIO_BPS="32000"              # audiobitsnelheid (bit/s)

# --- vaste instellingen (niet aanpassen) --------------------------------------
VIDEO_INPUT_FORMAT=""
AUDIO_RATE="48000"
AUDIO_CHANNELS="1"
MUX_PERCENT="98"
PAYLOAD_PERCENT="78"
GOP_SECONDS="2"
SERVICE_ID="1"
NETWORK_ID="1"
TS_ID="1"
PMT_PID="4096"
VIDEO_STREAM_ID="289"
AUDIO_STREAM_ID="337"
HOST="127.0.0.1"
PORT="5004"
PKT_SIZE="1316"
X264_PRESET="veryfast"
THREAD_QUEUE_SIZE="512"
UDP_BUFSIZE="8388608"

# ---------------------------------------------------------------- Controle

is_uint() { [[ "$1" =~ ^[0-9]+$ ]]; }
die() { echo "datv-tx.sh: $*" >&2; exit 2; }

for v in CALLSIGN VIDEO_DEV AUDIO_SRC; do
    [[ -n "${!v}" ]] || die "$v is leeg - vul een waarde in"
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