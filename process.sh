#!/usr/bin/env bash
#
# Watch an inbox for Sony .ARW files and develop them to JPEG with RawTherapee.
# The filesystem is the state:  in/<name>.ARW -> out/<name>.jpg.  Existing
# outputs are never overwritten; the script never moves, uploads or deletes
# inputs or outputs.  Delete a JPEG to force it to be rendered again.

set -uo pipefail

DATA_DIR="${DATA_DIR:-/data}"
IN_DIR="$DATA_DIR/in"
OUT_DIR="$DATA_DIR/out"
WORK_DIR="$DATA_DIR/.work"
RENDER_DIR="$WORK_DIR/render"
LOG_DIR="$WORK_DIR/logs"

PROFILE="${RT_PROFILE:-/app/profiles/look.pp3}"
RT_CLI="${RT_CLI:-rawtherapee-cli}"
POLL_INTERVAL="${POLL_INTERVAL:-15}"
STABLE_POLLS="${STABLE_POLLS:-2}"
JPEG_QUALITY="${JPEG_QUALITY:-92}"
TIMEOUT_SECONDS="${TIMEOUT_SECONDS:-900}"

ts() { date '+%Y-%m-%d %H:%M:%S'; }
log() { printf '%s %s\n' "$(ts)" "$*"; }
err() { printf '%s ERROR: %s\n' "$(ts)" "$*" >&2; }
die() { err "$*"; exit 1; }

# --- configuration checks ---------------------------------------------------
case "$POLL_INTERVAL" in ''|*[!0-9]*) die "POLL_INTERVAL must be a positive integer" ;; esac
[ "$POLL_INTERVAL" -ge 1 ] 2>/dev/null || die "POLL_INTERVAL must be a positive integer"
case "$STABLE_POLLS" in ''|*[!0-9]*) die "STABLE_POLLS must be an integer >= 2" ;; esac
[ "$STABLE_POLLS" -ge 2 ] 2>/dev/null || die "STABLE_POLLS must be an integer >= 2"
case "$JPEG_QUALITY" in ''|*[!0-9]*) die "JPEG_QUALITY must be an integer from 1 to 100" ;; esac
[ "$JPEG_QUALITY" -ge 1 ] 2>/dev/null && [ "$JPEG_QUALITY" -le 100 ] || die "JPEG_QUALITY must be an integer from 1 to 100"
case "$TIMEOUT_SECONDS" in ''|*[!0-9]*) die "TIMEOUT_SECONDS must be a positive integer" ;; esac
[ "$TIMEOUT_SECONDS" -ge 1 ] 2>/dev/null || die "TIMEOUT_SECONDS must be a positive integer"

[ -r "$PROFILE" ] || die "RawTherapee profile is not readable: $PROFILE"
command -v "$RT_CLI" >/dev/null 2>&1 || die "RawTherapee CLI not found: $RT_CLI"
command -v timeout >/dev/null 2>&1 || die "timeout is required (coreutils)"
command -v flock >/dev/null 2>&1 || die "flock is required (util-linux)"

umask 022
for dir in "$IN_DIR" "$OUT_DIR" "$RENDER_DIR" "$LOG_DIR" "$WORK_DIR/home" "$WORK_DIR/rt-settings"; do
    mkdir -p -- "$dir" || die "cannot create directory: $dir"
done

# RawTherapee writes its settings under $HOME (and honours RT_SETTINGS when
# present).  Keep both on the data volume so it works for any container uid
# and survives restarts.
export HOME="$WORK_DIR/home"
export RT_SETTINGS="$WORK_DIR/rt-settings"

# Only one watcher per data directory.
exec 9>"$WORK_DIR/lock" || die "cannot open lock file"
if ! flock -n 9; then
    die "another watcher is already running in $WORK_DIR"
fi

# Anything left in render/ is from a previous, interrupted run.
find "$RENDER_DIR" -mindepth 1 -maxdepth 1 -exec rm -rf -- {} + 2>/dev/null || true

trap 'log "Received stop signal"; exit 0' INT TERM

rt_version="$("$RT_CLI" -h 2>&1 | head -n 1 || true)"
log "Starting RawTherapee watcher"
log "RawTherapee: ${rt_version:-unknown}"
log "Profile: $PROFILE"
log "Inbox: $IN_DIR -> Outbox: $OUT_DIR (case-insensitive *.ARW)"
log "Poll interval: ${POLL_INTERVAL}s; stable polls: $STABLE_POLLS; JPEG quality: $JPEG_QUALITY; render timeout: ${TIMEOUT_SECONDS}s"

declare -A LAST_SIG=()
declare -A STABLE_COUNT=()
declare -A FAILED_SIG=()

# Develop one input and atomically publish it as out/<stem>.jpg.
# Returns 0 on success (or benign skip), 1 on failure.  Output from RawTherapee
# only reaches out/ after a successful render.
render_one() {
    local input="$1"
    local base stem dest tmpdir logf rc
    local -a produced=()

    base="${input##*/}"
    stem="${base%.*}"

    [ -e "$OUT_DIR/$stem.jpg" ] && return 0
    [ -f "$input" ] || return 0

    tmpdir="$(mktemp -d "$RENDER_DIR/run.XXXXXX")" || {
        err "cannot create render directory in $RENDER_DIR"
        return 1
    }
    logf="$LOG_DIR/$base.log"
    dest="$OUT_DIR/$stem.jpg"

    log "Developing $base -> out/$stem.jpg"
    if timeout --kill-after=10 "${TIMEOUT_SECONDS}s" \
        "$RT_CLI" -p "$PROFILE" -j"$JPEG_QUALITY" -Y -o "$tmpdir" -c "$input" \
        >"$logf" 2>&1; then
        mapfile -d '' -t produced < <(find "$tmpdir" -maxdepth 1 -type f -name '*.jpg' -print0 2>/dev/null)

        if [ "${#produced[@]}" -ne 1 ] || [ ! -s "${produced[0]}" ]; then
            err "RawTherapee returned success but $base did not produce exactly one non-empty JPEG"
            [ -s "$logf" ] && tail -n 15 -- "$logf" >&2
            rm -rf -- "$tmpdir"
            return 1
        fi

        if [ -e "$dest" ]; then
            log "out/$stem.jpg appeared while rendering; not overwriting it"
            rm -rf -- "$tmpdir"
            return 0
        fi
        if mv -n -- "${produced[0]}" "$dest"; then
            if [ -e "${produced[0]}" ]; then
                log "out/$stem.jpg appeared while rendering; not overwriting it"
                rm -rf -- "$tmpdir"
                return 0
            fi
            log "Done: out/$stem.jpg ($(stat -c '%s' -- "$dest") bytes)"
            rm -rf -- "$tmpdir" "$logf"
            return 0
        fi
        err "cannot move rendered file into place: $dest"
        rm -rf -- "$tmpdir"
        return 1
    else
        rc=$?
        err "RawTherapee failed for $base (exit $rc); log: $logf"
        [ -s "$logf" ] && tail -n 15 -- "$logf" >&2
        rm -rf -- "$tmpdir"
        return 1
    fi
}

log "Watching for ARW files..."

while true; do
    for input in "$IN_DIR"/*; do
        [ -f "$input" ] || continue
        case "${input,,}" in
            *.arw) ;;
            *) continue ;;
        esac

        base="${input##*/}"
        stem="${base%.*}"

        # Filesystem is the state.  If the output exists, this input is done.
        [ -e "$OUT_DIR/$stem.jpg" ] && continue

        # Size + modification time (seconds) identify this version of the input.
        sig="$(stat -c '%s:%Y' -- "$input" 2>/dev/null)" || continue

        # A rejected input is retried only when its contents change (or after a
        # container restart) so it cannot hot-loop the watcher.
        if [ "${FAILED_SIG[$base]:-}" = "$sig" ]; then
            continue
        fi

        # Wait until the signature has been stable for STABLE_POLLS consecutive
        # polls before touching the file; this protects against half-copied
        # files arriving over SMB.
        if [ "${LAST_SIG[$base]:-}" != "$sig" ]; then
            LAST_SIG["$base"]="$sig"
            STABLE_COUNT["$base"]=1
            continue
        fi

        STABLE_COUNT["$base"]=$(( ${STABLE_COUNT[$base]:-1} + 1 ))
        if [ "${STABLE_COUNT[$base]}" -lt "$STABLE_POLLS" ]; then
            continue
        fi

        if render_one "$input"; then
            log "Finished $base"
        else
            FAILED_SIG["$base"]="$sig"
            err "Giving up on $base for now; it will be retried after the file changes or the container restarts"
        fi
        unset 'LAST_SIG[$base]' 'STABLE_COUNT[$base]'
    done

    sleep "$POLL_INTERVAL" &
    wait $! || true
done
