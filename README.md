# Video Archive Disc Prep

## Description

A macOS app for preparing one video or a folder of videos for CD-R, DVD-R, or DVD-DL. Its Swift interface selects the source, media, overhead reserve, destination, and XML presets; the existing Bash workflow performs media inspection, bitrate planning, ETA benchmarks, and encoding. It leaves source files untouched and checks the finished output against the selected disc capacity before publishing it.

## Requirements

- macOS with Bash and standard command-line tools (`find`, `awk`, `stat`, and `sysctl`).
- `ffprobe`, provided by FFmpeg, to inspect input files. Install with Homebrew: `brew install ffmpeg`.
- `HandBrakeCLI` is required for ETA benchmarks and encoding. If it is missing, the app offers to install it when encoding is requested; Terminal mode offers installation after media selection.
- Xcode Command Line Tools (`swiftc`) to build the native app.
- Homebrew is needed only for the script's optional HandBrake installation; it is not required if HandBrakeCLI is already installed and on `PATH`.

## Instructions

1. Keep `video_archiving_app.swift`, `video_archiving_app-Info.plist`, `build_video_archiving_app.sh`, and `video_archiving.sh` together.
2. Build the app once in Terminal:

   ```sh
   bash /Users/jnelson/Movies/build_video_archiving_app.sh
   ```

3. Open `Video Archive Disc Prep.app` from Finder.
4. Choose one supported video file or a folder of videos. The app scans its size, recommends the nearest nominal media capacity, and lets you select CD-R, DVD-R, or DVD-DL.
5. Set the overhead reserve with the slider (0–30%, default 15%). The planned video bitrate uses the remaining percentage of nominal capacity.
6. Choose a destination parent folder. The app creates a named output folder inside it. Output files use the selected MKV or MP4 file type; folder runs preserve relative subfolders. Existing destinations are never overwritten.
7. Choose an output file type. It defaults to the majority container family in the source (MKV versus MP4/M4V/MOV); other supported source extensions count toward MKV. Subtitle tracks are included by default. The analysis estimates their packet data, adds a 25% allowance for changes during muxing, and reserves 3% of the planned target for container overhead before calculating video bitrate. Uncheck subtitle inclusion if the selected media is reported as infeasible. Import or save an XML preset to keep the selected source, destination, overhead percentage, media choice, output file type, subtitle choice, and log folder.
8. After source inspection, the app immediately runs short sample benchmarks for media options that need compression and shows each applicable ETA beside its media button, along with an approximate resulting-size range. The nearest-capacity media remains selected by default; you can override it. Changing the overhead reserve, output file type, or subtitle setting reruns analysis. Results are cached for the selected source, overhead, output type, and subtitle setting; selecting another source clears the prior results and benchmarks the new source using its default output type. If the source already fits the selected media's overhead-adjusted target, the app explains that encoding is unnecessary and asks before proceeding anyway.

The app shows current-file and whole-job progress and ETA, run output, and a cancel control. On cancellation or failure, it offers to remove partial output; the app waits for the encoder cleanup and keeps the prompt available until you choose whether to remove or keep it. Run logs are written to the selected log folder.

Folder outputs are named `<source-name>_<disc-type>_disc_ready`, such as `Season 01_DVD-R_disc_ready`. Output files use the selected `.mkv` or `.mp4` extension, and colliding names receive a numeric suffix.

Each run writes a separate, timestamped log. Benchmark sample files are removed automatically after their estimates are collected.

The Bash script remains usable directly from Terminal for the original prompt-based workflow.

## Notes

- Progress and ETA are estimates from HandBrake's JSON output. Until one file finishes, ETA uses the current file's measured speed or the initial benchmark estimate; after that, remaining-time estimates use the average encoding speed of completed files and update as more files finish. If either ETA increases, the UI marks it "(Calculating...)" and keeps that marker until the estimate has continuously decreased for at least 10 seconds. Subtitle packet size and container overhead are estimates; the 25% subtitle margin and 3% container reserve reduce risk but cannot guarantee the output will fit. The resulting-size range is approximate: it spans 90–110% of the overhead-adjusted bitrate target, capped at nominal media capacity.
- Terminal messages, prompts, and HandBrake output use color coding when run interactively. Set `NO_COLOR` or redirect output to disable ANSI colors.
- Video is encoded as H.264. Selected audio tracks are re-encoded as lossy AAC, which can reduce audio quality or change channel layouts. Subtitle selection and playback compatibility vary by source format and player.
- Encoded output may exceed the reserved target and still be accepted if it is within the selected disc's nominal capacity. The final measured-size check applies to encoded files only; check the disc image size and filesystem overhead before burning.
- A fitting source size is only a size check; it does not verify that the existing files are playable on a particular device.

## Changelog

- **2026-10-25:** Added a native macOS app for single-file or folder input, media selection, adjustable overhead reserve, destination selection, XML presets, progress monitoring, and cancellation. Source selection now triggers media ETA benchmarks, with the nearest-capacity option selected by default.
- Added approximate size ranges beside each media ETA, destination-default/custom log-folder selection, and a reliable partial-output cleanup prompt after cancellation.
- Subtitle packet estimates, a 25% subtitle allowance, and a 3% container reserve are included in bitrate planning; subtitle inclusion can be disabled when a disc option is infeasible.
- **2026-10-24:** Added nearest-disc recommendation with manual override, reserved-capacity budgeting, size validation, and a no-change exit when the source already fits.
- Added automatic per-disc sample benchmarks and a native macOS popup for current-file and total-job progress/ETA.
- Added safe output naming and relative folder preservation, drag-and-drop path normalization, conditional HandBrake installation, confirmed cleanup of temporary outputs, per-run timestamped logging, and color-coded output.
