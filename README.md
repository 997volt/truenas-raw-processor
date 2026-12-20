# truenas-raw-processor

Watches an SMB inbox and develops Sony `.ARW` files to JPEG with **RawTherapee 5.13** — headless, in a container, on TrueNAS SCALE (or any Docker host).

It replaces the LightCraft prototype with RawTherapee because RawTherapee can apply **the lens correction data embedded in the ARW** (Sony's own distortion, vignetting and chromatic-aberration coefficients) instead of relying only on the incomplete Lensfun database. RawTherapee is GPLv3; see [Licensing](#licensing).

```
/mnt/POOL/photos/raw-workflow/    <- mounted at /data in the container
├── in/                           <- copy *.ARW here (over SMB)
├── out/                          <- *.jpg results appear here
└── .work/                        <- private: render temp files, logs, RawTherapee settings
```

The script never uploads, moves or deletes anything. You copy finished JPEGs wherever you want (for example into Immich) and delete the RAW from `in/` yourself.

## Folder rules

For every top-level `in/<name>.ARW`:

- If `out/<name>.jpg` exists, it is skipped.
- A file is processed only after its size and modification time have been unchanged for `STABLE_POLLS` consecutive scans (default 2), which avoids picking up a file that is still being copied over SMB.
- The JPEG is rendered in `.work/render/` and moved into `out/` only after a successful render (`mv` on the same dataset), so a partial or failed render can never appear in `out/`.
- If RawTherapee fails, the error goes to the container log and `in/` still holds the file. That file is not retried on every scan; it is retried after its contents change or after the container restarts.
- The RAW stays in `in/` after a successful render. Delete it when you are done; the JPEG remains. Delete the JPEG if you want it rendered again.

Consequences worth knowing:

- **Reusing filenames.** If you drop a new `IMG_0001.ARW` while an old `out/IMG_0001.jpg` is still there, the new file is skipped. Empty `out/` after copying, or delete the old JPEG first.
- **No ledger.** State is just the two directories plus an in-memory failure list; there is no database, queue or `.done` folder.
- **No recursive inbox.** Put files directly in `in/`; subfolders are ignored.
- **Output naming.** `IMG_0001.ARW` becomes `IMG_0001.jpg`. Only `.ARW` is picked up (any case).
- **Pixel Shift.** Sony `.ARQ` files are not picked up; this pipeline handles the normal ARW files from the A7R III.

## Rendering

- **Output:** full-resolution JPEG, `RTv4_sRGB` output profile, quality `JPEG_QUALITY` (default 92).
- **EXIF:** preserved. The verification run with a Sony ILCE-7RM3 ARW kept `DateTimeOriginal`, camera model and lens model and wrote a 7960×5312 JPEG.
- **Look:** `profiles/look.pp3` is RawTherapee 5.13's default raw profile, so you get RawTherapee's normal rendering. It is **not** a per-photo fit to the camera's JPEG look (the feature LightCraft had). Expect RawTherapee's own colour and tone.
- **Lens correction:** the profile sets

  ```ini
  [LensProfile]
  LcMode=metadata
  UseDistortion=true
  UseVignette=true
  UseCA=true
  ```

  `metadata` reads the lens-correction data Sony stores in the ARW (the same data behind the camera's Lens Compensation setting). `lfauto` would use Lensfun's auto-matched database instead; `lfmanual` plus `LFCameraMake`/`LFCameraModel`/`LFLens` selects a profile manually. If you use third-party lenses whose data is missing from the ARW, try `lfauto` or `lfmanual`. Lensfun itself lists the A7R III body, but lens coverage varies by lens.

  `UseCA=true` is included in the profile; setting it to `false` changes the output on the tested sample, so the metadata path does act on chromatic aberration. If you compare with a camera JPEG, remember the camera may have applied Lens Compensation too; differences at the edges are still possible.

## Quick start on TrueNAS SCALE

Target: TrueNAS SCALE 25.04+ with `Install via YAML` for custom apps. You need the SMB user's numeric UID and GID (`id <username>` in the TrueNAS shell).

1. **Create the dataset and folders.**
   Use or create a dataset, e.g. `/mnt/POOL/photos/raw-workflow`, and create `in/` and `out/` inside it. The container creates them too, but creating them first makes the SMB share setup straightforward. Share `raw-workflow` over SMB, for example `\\TRUENAS\raw-workflow`.

   The container must run as the user that owns this dataset and that you use over SMB. Otherwise it may not be able to write outputs or you may not be able to delete the files over SMB. `.work/` is a normal dot-directory; Samba's default hides it from the share listing, but do not edit its contents.

2. **Make sure the image is pullable.**
   The workflow publishes to `ghcr.io/997volt/truenas-raw-processor`. Packages created by Container Registry pushes can default to private even when the repository is public. On GitHub, open the package's settings and set its visibility to **Public**, or configure a registry login in TrueNAS (`Apps → Docker Registries`). The image contains no secrets.

3. **Install the app.**
   Copy [`examples/truenas-app.yaml`](examples/truenas-app.yaml), replace the host path, `user: "1000:1000"` and, if necessary, the image tag, then use **Apps → Discover Apps → Custom App → ⋯ → Install via YAML**. It mounts the **dataset root** (not `in` and `out` separately) so the final rename is atomic.

4. **Try it.**
   Copy a few `.ARW` files into `in/` over SMB. Within about two poll intervals plus the render time they appear in `out/`; the container logs (`Apps → raw-processor → Logs`) show each file and any error. Remove a RAW once you have verified and copied its JPEG.

On the development machine used to build this, a 42 MP test file rendered in roughly 7 seconds; timing on your TrueNAS hardware will differ. Rendering one file at a time keeps peak memory bounded; 8 GB is a sensible limit.

## Configuration

| Variable | Default | Meaning |
|---|---:|---|
| `POLL_INTERVAL` | `15` | Seconds between inbox scans. |
| `STABLE_POLLS` | `2` | Consecutive scans with unchanged input size/mtime before rendering; must be at least 2. |
| `JPEG_QUALITY` | `92` | RawTherapee `-j` quality, 1–100. |
| `TIMEOUT_SECONDS` | `900` | Per-file render timeout; a timed-out render is a failure. |
| `RT_PROFILE` | `/app/profiles/look.pp3` | Processing profile inside the image. |
| `RT_CLI` | `rawtherapee-cli` | RawTherapee CLI path. |
| `DATA_DIR` | `/data` | Base directory; mostly useful for local tests. |

## Local build and test

```sh
docker build -t truenas-raw-processor:dev .

mkdir -p data/in data/out
cp /path/to/IMG_0001.ARW data/in/

docker run --rm --user "$(id -u):$(id -g)" \
  -v "$PWD/data:/data" -e POLL_INTERVAL=2 \
  truenas-raw-processor:dev
```

`data/out/IMG_0001.jpg` appears when processing finishes; Ctrl-C stops the watcher. The same one-dataset mount layout as on TrueNAS is recommended.

The image is built on Ubuntu 24.04 with the official RawTherapee AppImage extracted at `/opt/rawtherapee`; `libexpat1` is the additional runtime library the CLI needs. The build checks the AppImage's SHA-256 and runs a `rawtherapee-cli` smoke check, so a broken download or missing runtime dependency fails the image build.

## Maintaining it

**Updating RawTherapee.** Update `RAWTHERAPEE_VERSION` and `RAWTHERAPEE_SHA256` in the `Dockerfile`; the workflow reads the version from the Dockerfile for the `rawtherapee-<version>` image tag. Compute the new checksum with:

```sh
curl -L https://github.com/RawTherapee/RawTherapee/releases/download/<version>/RawTherapee_<version>_x86_64_release.AppImage | sha256sum
```

RawTherapee's PP3 format carries a version number, so test the render with the new release and regenerate the profile if it complains. To regenerate a profile from the defaults:

```sh
mkdir -p /tmp/rt-pp3
rawtherapee-cli -d -O /tmp/rt-pp3 -j92 -c sample.ARW
# RawTherapee writes /tmp/rt-pp3/sample.jpg.pp3
# copy it to profiles/look.pp3, then set LcMode=metadata and UseCA=true
```

Deploy a pinned tag (`rawtherapee-5.13`) or the image digest in TrueNAS if you want the renderer to stay fixed; `latest` follows the repository.

**Changing the look.** Edit `profiles/look.pp3` (tone curve, exposure, sharpening, etc.) and rebuild. The profile is plain text. If you no longer want RawTherapee's default processing, replace the profile with your own complete PP3.

## Licensing

RawTherapee is distributed under **GPL-3.0-or-later**; its source is at <https://github.com/RawTherapee/RawTherapee>. The container redistributes the official RawTherapee AppImage, including its licence files under `/opt/rawtherapee`. The glue code in this repository (Dockerfile, shell script, workflow) has no license file yet; add one before redistributing if you want to choose terms for it.
