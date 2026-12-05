#!/usr/bin/env bash
# render_video.sh — render utama untuk pipeline video faceless.
#
# Dibuat sekali di awal mengikuti spesifikasi Bagian 5.4 panduan, lalu
# dipakai terus tanpa diubah. Argumen diterima persis seperti yang dikirim
# workflow render-video.yml (dispatch) dan harus cocok dengan config.json
# di dalam zip bahan. Kode keluar: 0 = render + QC lolos; 1 = ada langkah
# atau QC yang gagal.
#
# Enam langkah, berurutan:
#   1. Remotion (dilewati bila comp=none).
#   2. Baca config.json, cocokkan dengan nilai dispatch; periksa scene 1..N,
#      fps 30, tiap scene 10 detik.
#   3. Periksa subtitle ASS (PlayResX/PlayResY, tanpa \\N ganda).
#   4. Pre-convert tiap klip AI ke resolusi target 30 fps; Pass 1 sambung
#      semua scene dengan ffmpeg concat FILTER (re-encode).
#   5. Pass 2 bakar subtitle ASS dengan filter `ass`, campur audio final.
#   6. QC dengan ffprobe; tulis qc_report.txt di samping MP4 final.
# Mode smoke: hanya 2 scene AI pertama (20 detik).
#
# Penggunaan:
#   bash render/render_video.sh --workdir <dir-bahan> --remotion-dir <dir> \
#     --comp none --slug <slug> --duration 90 --width 1080 --height 1920 \
#     --mode full --output "" --outdir <dir-keluar>

set -uo pipefail

WORKDIR=""
REMOTION_DIR=""
COMP="none"
SLUG=""
DURATION=""
WIDTH=""
HEIGHT=""
MODE="full"
OUTPUT=""
OUTDIR=""

log()  { echo "[render] $*"; }
fail() { echo "[render] ERROR: $*" >&2; exit 1; }

# ---------- Parse argumen ----------
while [[ $# -gt 0 ]]; do
  case "$1" in
    --workdir)      WORKDIR="$2"; shift 2 ;;
    --remotion-dir) REMOTION_DIR="$2"; shift 2 ;;
    --comp)         COMP="$2"; shift 2 ;;
    --slug)         SLUG="$2"; shift 2 ;;
    --duration)     DURATION="$2"; shift 2 ;;
    --width)        WIDTH="$2"; shift 2 ;;
    --height)       HEIGHT="$2"; shift 2 ;;
    --mode)         MODE="$2"; shift 2 ;;
    --output)       OUTPUT="$2"; shift 2 ;;
    --outdir)       OUTDIR="$2"; shift 2 ;;
    *) fail "argumen tidak dikenal: $1" ;;
  esac
done

[[ -n "$WORKDIR" ]]  || fail "--workdir wajib diisi"
[[ -n "$SLUG" ]]     || fail "--slug wajib diisi"
[[ -n "$DURATION" ]] || fail "--duration wajib diisi"
[[ -n "$WIDTH" ]]    || fail "--width wajib diisi"
[[ -n "$HEIGHT" ]]   || fail "--height wajib diisi"
[[ -n "$OUTDIR" ]]   || fail "--outdir wajib diisi"
[[ "$MODE" == "full" || "$MODE" == "smoke" ]] || fail "--mode harus full atau smoke"
[[ -d "$WORKDIR" ]]  || fail "workdir tidak ditemukan: $WORKDIR"

command -v ffmpeg >/dev/null 2>&1  || fail "ffmpeg tidak ditemukan"
command -v ffprobe >/dev/null 2>&1 || fail "ffprobe tidak ditemukan"
command -v python3 >/dev/null 2>&1 || fail "python3 tidak ditemukan"

mkdir -p "$OUTDIR"
TMPDIR_WORK="$(mktemp -d)"
trap 'rm -rf "$TMPDIR_WORK"' EXIT

CONFIG="$WORKDIR/config.json"
[[ -f "$CONFIG" ]] || fail "config.json tidak ditemukan di $WORKDIR"

# ---------- Langkah 2: baca config.json dan cocokkan dengan dispatch ----------
# Ambil nilai dari config.json lewat python3 (jq tidak dijamin ada di runner).
read_config() {
  python3 - "$CONFIG" <<'PY'
import json, sys
with open(sys.argv[1]) as f:
    cfg = json.load(f)
# Cetak nilai kunci satu per baris: key=value
for k in ("slug", "comp", "duration", "fps", "width", "height",
          "scene_count", "scene_seconds", "output", "audio", "subs"):
    print(f"{k}={cfg.get(k, '')}")
# Daftar scene: "n|file|type" satu per baris, diurutkan menurut n.
for s in sorted(cfg.get("scenes", []), key=lambda x: x.get("n", 0)):
    print(f"SCENE|{s.get('n', '')}|{s.get('file', '')}|{s.get('type', '')}")
PY
}

CONFIG_DUMP="$TMPDIR_WORK/config.txt"
read_config > "$CONFIG_DUMP" || fail "config.json tidak bisa dibaca sebagai JSON"

cfg_val() { grep -m1 "^$1=" "$CONFIG_DUMP" | cut -d= -f2-; }

CFG_SLUG="$(cfg_val slug)"
CFG_COMP="$(cfg_val comp)"
CFG_DURATION="$(cfg_val duration)"
CFG_FPS="$(cfg_val fps)"
CFG_WIDTH="$(cfg_val width)"
CFG_HEIGHT="$(cfg_val height)"
CFG_SCENE_COUNT="$(cfg_val scene_count)"
CFG_SCENE_SECONDS="$(cfg_val scene_seconds)"
CFG_OUTPUT="$(cfg_val output)"
CFG_AUDIO="$(cfg_val audio)"
CFG_SUBS="$(cfg_val subs)"

[[ "$CFG_SLUG" == "$SLUG" ]] \
  || fail "slug tidak cocok: dispatch=$SLUG config=$CFG_SLUG"
[[ "$CFG_COMP" == "$COMP" ]] \
  || fail "comp tidak cocok: dispatch=$COMP config=$CFG_COMP"
[[ "$CFG_DURATION" == "$DURATION" ]] \
  || fail "duration tidak cocok: dispatch=$DURATION config=$CFG_DURATION"
[[ "$CFG_WIDTH" == "$WIDTH" ]] \
  || fail "width tidak cocok: dispatch=$WIDTH config=$CFG_WIDTH"
[[ "$CFG_HEIGHT" == "$HEIGHT" ]] \
  || fail "height tidak cocok: dispatch=$HEIGHT config=$CFG_HEIGHT"
[[ "$CFG_FPS" == "30" ]] \
  || fail "fps di config harus 30, didapat: $CFG_FPS"
[[ "$CFG_SCENE_SECONDS" == "10" ]] \
  || fail "scene_seconds di config harus 10, didapat: $CFG_SCENE_SECONDS"

# Scene harus menutup nomor 1..N tepat satu kali.
SCENE_LIST="$TMPDIR_WORK/scenes.txt"
grep '^SCENE|' "$CONFIG_DUMP" | cut -d'|' -f2- > "$SCENE_LIST" || true
SCENE_N="$(wc -l < "$SCENE_LIST" | tr -d ' ')"
[[ "$SCENE_N" == "$CFG_SCENE_COUNT" ]] \
  || fail "jumlah scene di config ($SCENE_N) tidak sama dengan scene_count ($CFG_SCENE_COUNT)"
python3 - "$SCENE_LIST" "$CFG_SCENE_COUNT" <<'PY' || exit 1
import sys
path, n = sys.argv[1], int(sys.argv[2])
seen = []
with open(path) as f:
    for line in f:
        parts = line.strip().split("|")
        if len(parts) < 3:
            print("baris scene tidak lengkap: " + line.strip(), file=sys.stderr)
            sys.exit(1)
        seen.append(int(parts[0]))
if sorted(seen) != list(range(1, n + 1)):
    print(f"scene harus menutup 1..{n} tepat satu kali, didapat: {sorted(seen)}", file=sys.stderr)
    sys.exit(1)
PY

# Durasi efektif: smoke hanya 2 scene pertama (20 detik).
EFFECTIVE_DURATION="$DURATION"
EFFECTIVE_SCENES="$CFG_SCENE_COUNT"
if [[ "$MODE" == "smoke" ]]; then
  EFFECTIVE_DURATION=20
  EFFECTIVE_SCENES=2
  if [[ "$CFG_SCENE_COUNT" -lt 2 ]]; then
    fail "mode smoke butuh minimal 2 scene, config hanya punya $CFG_SCENE_COUNT"
  fi
fi

# Nama file hasil: --output bila diisi, kalau kosong ambil dari config.json.
if [[ -z "$OUTPUT" ]]; then
  OUTPUT="$CFG_OUTPUT"
fi
[[ -n "$OUTPUT" ]] || fail "nama output kosong (tidak ada --output maupun output di config.json)"
case "$OUTPUT" in
  *.mp4) ;;
  *) OUTPUT="${OUTPUT}.mp4" ;;
esac
# Di mode smoke, bedakan nama file supaya tidak menimpa hasil full.
if [[ "$MODE" == "smoke" ]]; then
  OUTPUT="${OUTPUT%.mp4}-smoke.mp4"
fi
FINAL_MP4="$OUTDIR/$OUTPUT"
QC_REPORT="$OUTDIR/qc_report.txt"

SUBS_FILE="$WORKDIR/${CFG_SUBS:-subs.ass}"
AUDIO_FILE="$WORKDIR/${CFG_AUDIO:-audio/final_mix.wav}"
[[ -f "$SUBS_FILE" ]]  || fail "file subtitle tidak ditemukan: $SUBS_FILE"
[[ -f "$AUDIO_FILE" ]] || fail "file audio tidak ditemukan: $AUDIO_FILE"

# ---------- Langkah 1: Remotion (dilewati bila comp=none) ----------
# Dikerjakan sebelum Pass 1 karena segmen motion dipakai sebagai scene.
MOTION_DIR="$TMPDIR_WORK/motion"
mkdir -p "$MOTION_DIR"
if [[ "$COMP" == "none" ]]; then
  log "comp=none — Remotion dilewati (video full-AI)"
else
  log "Remotion comp=$COMP — render motion per potongan 900 frame"
  [[ -d "$REMOTION_DIR" ]] || fail "remotion-dir tidak ditemukan: $REMOTION_DIR"
  command -v npx >/dev/null 2>&1 || fail "npx tidak ditemukan untuk Remotion"
  TOTAL_FRAMES=$(( EFFECTIVE_DURATION * 30 ))
  CHUNK_FRAMES=900
  CHUNK_INDEX=0
  START=0
  MOTION_PARTS=()
  while [[ "$START" -lt "$TOTAL_FRAMES" ]]; do
    END=$(( START + CHUNK_FRAMES - 1 ))
    if [[ "$END" -ge "$TOTAL_FRAMES" ]]; then END=$(( TOTAL_FRAMES - 1 )); fi
    PART="$MOTION_DIR/part-${CHUNK_INDEX}.mp4"
    log "  chunk $CHUNK_INDEX frame $START-$END"
    (cd "$REMOTION_DIR" && npx remotion render \
      --frames="$START-$END" --concurrency=1 \
      "$COMP" "$PART") || fail "Remotion render chunk $CHUNK_INDEX gagal"
    MOTION_PARTS+=("$PART")
    CHUNK_INDEX=$(( CHUNK_INDEX + 1 ))
    START=$(( END + 1 ))
  done
  # Sambung potongan motion menjadi satu file motion utuh.
  MOTION_FULL="$MOTION_DIR/motion-full.mp4"
  if [[ "${#MOTION_PARTS[@]}" -eq 1 ]]; then
    cp "${MOTION_PARTS[0]}" "$MOTION_FULL"
  else
    LIST="$MOTION_DIR/concat.txt"
    : > "$LIST"
    for p in "${MOTION_PARTS[@]}"; do echo "file '$p'" >> "$LIST"; done
    ffmpeg -nostdin -y -f concat -safe 0 -i "$LIST" -c copy "$MOTION_FULL" \
      || fail "penyambungan potongan motion gagal"
  fi
  # Potong satu segmen 10 detik per scene motion dari file motion utuh.
  # Scene bertipe motion memakai segmen ini; scene AI memakai klip AI.
  SCENE_IDX=0
  while IFS='|' read -r N FILE TYPE; do
    SCENE_IDX=$(( SCENE_IDX + 1 ))
    if [[ "$SCENE_IDX" -gt "$EFFECTIVE_SCENES" ]]; then break; fi
    if [[ "$TYPE" == "motion" ]]; then
      SEG_START=$(( (N - 1) * 10 ))
      ffmpeg -nostdin -y -ss "$SEG_START" -i "$MOTION_FULL" -t 10 \
        -c:v libx264 -pix_fmt yuv420p -an "$MOTION_DIR/s${N}.mp4" \
        || fail "pemotongan segmen motion scene $N gagal"
    fi
  done < "$SCENE_LIST"
fi

# ---------- Langkah 3: periksa subtitle ----------
log "Periksa subtitle $SUBS_FILE"
PLAYRES_X="$(grep -m1 '^PlayResX:' "$SUBS_FILE" | awk -F: '{gsub(/ /,"",$2); print $2}')"
PLAYRES_Y="$(grep -m1 '^PlayResY:' "$SUBS_FILE" | awk -F: '{gsub(/ /,"",$2); print $2}')"
[[ "$PLAYRES_X" == "$WIDTH" ]] \
  || fail "PlayResX subtitle ($PLAYRES_X) tidak sama dengan width target ($WIDTH)"
[[ "$PLAYRES_Y" == "$HEIGHT" ]] \
  || fail "PlayResY subtitle ($PLAYRES_Y) tidak sama dengan height target ($HEIGHT)"
# Backslash ganda (\\N) akan tampil sebagai karakter berlebih di layar.
if grep -qF '\\N' "$SUBS_FILE"; then
  fail "subs.ass mengandung backslash ganda (\\\\N); perbaiki menjadi \\N tunggal di sumbernya"
fi

# ---------- Langkah 3b: generate Ken Burns clips from still images (on the runner) ----------
# Materials for 12-min videos ship stills (stills/v01.jpg ...) instead of 72 pre-rendered
# 10-second clips, so the heavy clip rendering happens on the GitHub runner, never locally.
# Each visual covers 3 consecutive scenes (30 s): k=0 zoom-in, k=1 pan, k=2 zoom-out.
log "Generate Ken Burns clips from stills (runner only)"
GEN_DIR="$TMPDIR_WORK/genclips"
mkdir -p "$GEN_DIR"
while IFS='|' read -r N FILE TYPE; do
  if [[ "$TYPE" == "still" ]]; then
    STILL="$WORKDIR/$FILE"
    [[ -f "$STILL" ]] || fail "still scene $N tidak ditemukan: $STILL"
    NORM="$GEN_DIR/norm-${N}.jpg"
    ffmpeg -nostdin -y -v error -i "$STILL" -vf "scale=1920:1080:force_original_aspect_ratio=increase,crop=1920:1080,format=yuv420p" "$NORM" || fail "normalisasi still scene $N gagal"
    K=$(( (N - 1) % 3 ))
    VNUM=$(( (N - 1) / 3 + 1 ))
    if [[ "$K" == "0" ]]; then
      VF="scale=1920+288*t/10:1080+162*t/10:eval=frame,crop=1920:1080:x='(in_w-out_w)/2':y='(in_h-out_h)/2',fps=30,format=yuv420p"
    elif [[ "$K" == "1" ]]; then
      if [[ $(( VNUM % 2 )) -eq 0 ]]; then
        VF="scale=2208:1242,crop=1920:1080:x='(in_w-out_w)*t/10':y='(in_h-out_h)/2',fps=30,format=yuv420p"
      else
        VF="scale=2208:1242,crop=1920:1080:x='(in_w-out_w)*(1-t/10)':y='(in_h-out_h)/2',fps=30,format=yuv420p"
      fi
    else
      VF="scale=2208-288*t/10:1242-162*t/10:eval=frame,crop=1920:1080:x='(in_w-out_w)/2':y='(in_h-out_h)/2',fps=30,format=yuv420p"
    fi
    ffmpeg -nostdin -y -v error -loop 1 -t 10 -i "$NORM" -vf "$VF" -c:v libx264 -preset veryfast -crf 20 -an "$GEN_DIR/s${N}.mp4" || fail "Ken Burns clip scene $N gagal"
    log "  still scene $N -> $GEN_DIR/s${N}.mp4 (k=$K)"
  fi
done < "$SCENE_LIST"

# ---------- Langkah 4: pre-convert klip AI + Pass 1 concat FILTER ----------
log "Pre-convert klip AI ke ${WIDTH}x${HEIGHT} 30fps, lalu Pass 1 (concat filter)"
CONV_DIR="$TMPDIR_WORK/conv"
mkdir -p "$CONV_DIR"
SEGMENTS=()
SCENE_IDX=0
while IFS='|' read -r N FILE TYPE; do
  SCENE_IDX=$(( SCENE_IDX + 1 ))
  if [[ "$SCENE_IDX" -gt "$EFFECTIVE_SCENES" ]]; then break; fi
  if [[ "$TYPE" == "motion" && "$COMP" != "none" ]]; then
    SRC="$MOTION_DIR/s${N}.mp4"
  elif [[ "$TYPE" == "still" ]]; then
    SRC="$GEN_DIR/s${N}.mp4"
  else
    SRC="$WORKDIR/$FILE"
  fi
  [[ -f "$SRC" ]] || fail "klip scene $N tidak ditemukan: $SRC"
  # Tiap klip sumber harus ~10 detik (toleransi 0,5 detik, sesuai Bagian 8.4).
  CLIP_DUR="$(ffprobe -v error -show_entries format=duration \
    -of csv=p=0 "$SRC")"
  python3 - "$CLIP_DUR" <<'PY' || exit 1
import sys
try:
    d = float(sys.argv[1])
except ValueError:
    print("durasi klip tidak bisa dibaca", file=sys.stderr)
    sys.exit(1)
if abs(d - 10.0) > 0.5:
    print(f"durasi klip {d:.2f} detik, meleset lebih dari 0,5 detik dari 10 detik", file=sys.stderr)
    sys.exit(1)
PY
  OUT_CLIP="$CONV_DIR/s${N}.mp4"
  ffmpeg -nostdin -y -v error -i "$SRC" \
    -vf "scale=${WIDTH}:${HEIGHT},fps=30,format=yuv420p" \
    -c:v libx264 -preset medium -crf 18 -an "$OUT_CLIP" \
    || fail "pre-convert klip scene $N gagal"
  SEGMENTS+=("$OUT_CLIP")
done < "$SCENE_LIST"

[[ "${#SEGMENTS[@]}" -eq "$EFFECTIVE_SCENES" ]] \
  || fail "jumlah segmen (${#SEGMENTS[@]}) tidak sama dengan scene efektif ($EFFECTIVE_SCENES)"

# Pass 1: sambung semua scene dengan ffmpeg concat FILTER (re-encode).
# Jangan pernah memakai concat demuxer + copy untuk rakitan akhir.
PASS1="$TMPDIR_WORK/pass1.mp4"
FILTER_INPUTS=""
FILTER_CHAIN=""
i=0
for seg in "${SEGMENTS[@]}"; do
  FILTER_INPUTS="$FILTER_INPUTS -i $seg"
  FILTER_CHAIN="${FILTER_CHAIN}[${i}:v]"
  i=$(( i + 1 ))
done
FILTER_CHAIN="${FILTER_CHAIN}concat=n=${EFFECTIVE_SCENES}:v=1:a=0[vout]"
# shellcheck disable=SC2086
ffmpeg -nostdin -y -v error $FILTER_INPUTS \
  -filter_complex "$FILTER_CHAIN" -map "[vout]" \
  -c:v libx264 -preset medium -crf 18 -pix_fmt yuv420p "$PASS1" \
  || fail "Pass 1 (concat filter) gagal"

# ---------- Langkah 5: Pass 2 — bakar subtitle ASS + campur audio ----------
log "Pass 2: bakar subtitle dengan filter ass + campur audio final"
# Escape path subtitle untuk filter ass (titik dua dan koma di path).
ASS_PATH="$(printf '%s' "$SUBS_FILE" | sed "s/\\\\/\\\\\\\\/g; s/:/\\\\:/g; s/'/\\\\'/g")"
ffmpeg -nostdin -y -v error -i "$PASS1" -i "$AUDIO_FILE" \
  -vf "ass='${ASS_PATH}'" \
  -af "apad,atrim=0:$EFFECTIVE_DURATION" \
  -map 0:v -map 1:a \
  -c:v libx264 -preset medium -crf 18 -pix_fmt yuv420p \
  -c:a aac -b:a 192k -t "$EFFECTIVE_DURATION" \
  "$FINAL_MP4" || fail "Pass 2 (burn subtitle + audio) gagal"

[[ -f "$FINAL_MP4" ]] || fail "MP4 final tidak terbentuk: $FINAL_MP4"

# ---------- Langkah 6: QC dengan ffprobe ----------
log "QC ffprobe untuk $FINAL_MP4"
QC_OK=1
QC_LINES=()

probe() { ffprobe -v error -show_entries "$1" -of csv=p=0 "$FINAL_MP4"; }

ACT_DUR="$(probe format=duration)"
ACT_W="$(ffprobe -v error -select_streams v:0 -show_entries stream=width -of csv=p=0 "$FINAL_MP4")"
ACT_H="$(ffprobe -v error -select_streams v:0 -show_entries stream=height -of csv=p=0 "$FINAL_MP4")"
ACT_FPS="$(ffprobe -v error -select_streams v:0 -show_entries stream=r_frame_rate -of csv=p=0 "$FINAL_MP4")"
ACT_FRAMES="$(ffprobe -v error -select_streams v:0 -count_frames -show_entries stream=nb_read_frames -of csv=p=0 "$FINAL_MP4")"
ACT_AUDIO="$(ffprobe -v error -select_streams a:0 -show_entries stream=codec_type -of csv=p=0 "$FINAL_MP4")"

EXP_FRAMES=$(( EFFECTIVE_DURATION * 30 ))

QC_LINES+=("slug: $SLUG")
QC_LINES+=("mode: $MODE")
QC_LINES+=("output: $OUTPUT")
QC_LINES+=("duration: $ACT_DUR (target $EFFECTIVE_DURATION, toleransi 0,15 detik)")
QC_LINES+=("resolution: ${ACT_W}x${ACT_H} (target ${WIDTH}x${HEIGHT})")
QC_LINES+=("fps: $ACT_FPS (target 30/1)")
QC_LINES+=("frames: $ACT_FRAMES (target $EXP_FRAMES, toleransi 5 frame)")
QC_LINES+=("audio: ${ACT_AUDIO:-tidak ada} (target audio)")

# Durasi tepat, toleransi 0,15 detik.
python3 - "$ACT_DUR" "$EFFECTIVE_DURATION" <<'PY' || QC_OK=0
import sys
try:
    d, target = float(sys.argv[1]), float(sys.argv[2])
except ValueError:
    sys.exit(1)
sys.exit(0 if abs(d - target) <= 0.15 else 1)
PY
if [[ "$QC_OK" -eq 1 ]]; then QC_LINES+=("duration check: PASS"); else QC_LINES+=("duration check: FAIL"); fi

# Resolusi tepat.
if [[ "$ACT_W" == "$WIDTH" && "$ACT_H" == "$HEIGHT" ]]; then
  QC_LINES+=("resolution check: PASS")
else
  QC_LINES+=("resolution check: FAIL"); QC_OK=0
fi

# fps 30/1.
if [[ "$ACT_FPS" == "30/1" ]]; then
  QC_LINES+=("fps check: PASS")
else
  QC_LINES+=("fps check: FAIL"); QC_OK=0
fi

# Jumlah frame tepat (durasi x 30), toleransi 5 frame.
python3 - "$ACT_FRAMES" "$EXP_FRAMES" <<'PY' || QC_OK=0
import sys
try:
    f, target = int(float(sys.argv[1])), int(sys.argv[2])
except ValueError:
    sys.exit(1)
sys.exit(0 if abs(f - target) <= 5 else 1)
PY
if [[ "$QC_OK" -eq 1 ]]; then QC_LINES+=("frames check: PASS"); else QC_LINES+=("frames check: FAIL"); fi

# Ada stream audio.
if [[ "$ACT_AUDIO" == "audio" ]]; then
  QC_LINES+=("audio check: PASS")
else
  QC_LINES+=("audio check: FAIL"); QC_OK=0
fi

# Pemeriksaan gerakan per scene (warn-only): bandingkan frame detik ke-1
# dan ke-9 tiap scene; bila hampir identik, beri peringatan scene diam.
# Peringatan ini tidak menggagalkan QC.
MOTION_WARNINGS=()
SCENE_IDX=0
while IFS='|' read -r N FILE TYPE; do
  SCENE_IDX=$(( SCENE_IDX + 1 ))
  if [[ "$SCENE_IDX" -gt "$EFFECTIVE_SCENES" ]]; then break; fi
  T1=$(( (N - 1) * 10 + 1 ))
  T2=$(( (N - 1) * 10 + 9 ))
  F1="$TMPDIR_WORK/f${N}a.png"
  F2="$TMPDIR_WORK/f${N}b.png"
  if ffmpeg -nostdin -y -v error -ss "$T1" -i "$FINAL_MP4" -frames:v 1 "$F1" \
     && ffmpeg -nostdin -y -v error -ss "$T2" -i "$FINAL_MP4" -frames:v 1 "$F2"; then
    PSNR_LINE="$(ffmpeg -nostdin -i "$F1" -i "$F2" -filter_complex "[0:v][1:v]psnr" -f null - 2>&1 | grep -o 'average:[0-9.]*' | head -1 || true)"
    PSNR_VAL="${PSNR_LINE#average:}"
    if [[ -n "$PSNR_VAL" ]]; then
      IS_STATIC="$(python3 - "$PSNR_VAL" <<'PY'
import sys
try:
    v = float(sys.argv[1])
except ValueError:
    print("0")
    sys.exit(0)
# PSNR tinggi = kedua frame hampir identik. Ambang 40 dB.
print("1" if v > 40 else "0")
PY
)"
      if [[ "$IS_STATIC" == "1" ]]; then
        MOTION_WARNINGS+=("WARNING: scene $N terlihat diam (PSNR frame detik 1 vs 9 = ${PSNR_VAL} dB)")
      fi
    fi
  fi
done < "$SCENE_LIST"

{
  echo "QC report — $SLUG ($MODE)"
  echo "file: $OUTPUT"
  echo "tanggal: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
  echo ""
  for line in "${QC_LINES[@]}"; do echo "$line"; done
  echo ""
  if [[ "${#MOTION_WARNINGS[@]}" -gt 0 ]]; then
    for w in "${MOTION_WARNINGS[@]}"; do echo "$w"; done
  else
    echo "motion check: tidak ada scene diam yang terdeteksi"
  fi
  echo ""
  if [[ "$QC_OK" -eq 1 ]]; then echo "HASIL: PASS"; else echo "HASIL: FAIL"; fi
} > "$QC_REPORT"

for line in "${QC_LINES[@]}"; do log "$line"; done
for w in "${MOTION_WARNINGS[@]}"; do log "$w"; done

if [[ "$QC_OK" -ne 1 ]]; then
  fail "QC gagal — lihat $QC_REPORT"
fi

log "Render selesai: $FINAL_MP4"
log "QC report: $QC_REPORT"
exit 0
