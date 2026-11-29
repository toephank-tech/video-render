# video-render

Repo render untuk produksi video faceless (1 akun utama + 5 akun worker).

Repo ini hanya berisi kode — tidak ada video, klip, naskah, token, password,
atau rahasia apa pun. Semua bahan video disimpan di Google Drive, dan video
jadi juga kembali ke Drive.

## Cara kerja satu render

1. Worker membuat klip AI (10 detik per scene), narasi, dan subtitle,
   lalu membungkusnya jadi satu zip bahan (`config.json` di root zip,
   `subs.ass`, `audio/final_mix.wav`, `clips/s1.mp4` …) dan meng-upload
   zip itu ke folder Drive yang sudah dishare Anyone with the link.
2. Worker menjalankan workflow `render-video.yml` di repo ini lewat
   GitHub Actions (dispatch), dengan `materials_file_id` = ID file zip
   di Drive dan nilai `slug`, `comp`, `duration`, `width`, `height`,
   `mode` yang sama persis dengan `config.json`.
3. Runner GitHub mengunduh zip dari Drive (gdown), lalu menjalankan
   `render/render_video.sh`: pre-convert klip, sambung scene dengan
   ffmpeg concat filter, bakar subtitle ASS, campur audio final,
   lalu QC dengan ffprobe.
4. Hasilnya (MP4 + `qc_report.txt`) di-upload sebagai artifact
   (disimpan 7 hari). Worker segera mengunduhnya, memeriksa, membuat
   thumbnail, lalu meng-upload MP4 + JPG ke Drive dan melapor selesai.

Untuk format atau komposisi baru, jalankan dulu mode `smoke`
(hanya 2 scene pertama, 20 detik). Smoke yang lolos hanya membuktikan
pipeline bekerja; render penuh (`mode: full`) baru dijalankan setelah
smoke lolos QC.

## Daftar isi

- `.github/workflows/render-video.yml` — resep render GitHub Actions
  (workflow_dispatch, timeout 180 menit, unduh bahan dari Drive,
  jalankan `render_video.sh`, upload artifact 7 hari).
- `render/render_video.sh` — skrip render utama: cocokkan config
  dengan dispatch, periksa subtitle, pre-convert + concat filter,
  bakar subtitle + audio, QC ffprobe, tulis `qc_report.txt`.
- `README.md` — file ini.
- `.gitignore` — yang tidak boleh masuk repo.

## Yang tidak pernah ada di repo

Video, klip, naskah, token, password, atau rahasia apa pun.
