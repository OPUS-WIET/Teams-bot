#!/usr/bin/env bash
# run_script.sh — Play a script.md "scene" on the active Teams call.
#
# Reads script.md in this directory. Each entry has:
#   - TFS: <minutes>     # Time From Start (minutes since script began)
#   - TEXT: <text>       # Passed to `tool stream --speak <TEXT>`
#
# At each TFS time, the script runs `tool stream --speak <TEXT>` in the
# background so the next cue can be scheduled on time. The script as a
# whole exits when the last cue has fired (and its background job has
# returned), or immediately on Ctrl+C / SIGTERM.
#
# Usage:
#   ./run_script.sh                              # play ./script.md
#   ./run_script.sh path/to/other_script.md      # play a custom file
#   SCRIPT_MD=path/to/script.md ./run_script.sh  # same, via env
#   ./run_script.sh --dry-run                    # parse + print timeline, no audio
#   ./run_script.sh --dry-run path/to/script.md  # same, with a custom file
#
# Requirements:
#   - `tool` must be on PATH (source ./env.bash first, or run from a shell
#     that already has the dispatcher). Not required for --dry-run.

set -euo pipefail

# -------- args ----------------------------------------------------------------
DRY_RUN=0
SCRIPT_MD=""
for arg in "$@"; do
    case "$arg" in
        -h|--help)
            # Print just the contiguous leading comment block at the top of
            # the file (lines 2..N where N is the last '#'-prefixed line).
            self="$0"
            awk -v file="$self" '
                BEGIN { n = 0 }
                NR == 1 { next }
                NR > 1 && /^[^#]/ { exit }
                { lines[++n] = $0 }
                END {
                    for (i = 1; i <= n; i++) {
                        sub(/^# ?/, "", lines[i])
                        print lines[i]
                    }
                }
            ' "$self"
            exit 0
            ;;
        --dry-run|-n)
            DRY_RUN=1
            ;;
        -*)
            echo "Error: unknown flag '$arg'" >&2
            exit 2
            ;;
        *)
            SCRIPT_MD="$arg"
            ;;
    esac
done

# -------- locate project root & source env -----------------------------------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Source env.bash always — it sets up paths and (best effort) the venv.
# We do this even in --dry-run so the script-without-tool sanity check below
# gives a useful error.
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/env.bash"

# -------- pick the script.md file --------------------------------------------
: "${SCRIPT_MD:=${SCRIPT_MD:-${SCRIPT_DIR}/script.md}}"
if [ -z "${SCRIPT_MD}" ]; then
    SCRIPT_MD="${SCRIPT_DIR}/script.md"
fi

if [ ! -f "$SCRIPT_MD" ]; then
    echo "Error: script file not found: $SCRIPT_MD" >&2
    exit 1
fi

# -------- sanity check: `tool` is available (unless dry-run) -----------------
if [ "$DRY_RUN" -eq 0 ] && ! command -v tool >/dev/null 2>&1; then
    echo "Error: 'tool' dispatcher not found on PATH." >&2
    echo "Hint: run 'source env.bash' first, or invoke this script with bash." >&2
    exit 1
fi

# -------- parse script.md ----------------------------------------------------
# awk-based parser. Each cue is a - TFS: and - TEXT: bullet pair.
# Output: ONE line per cue: "<tfs_minutes>\t<text>" (tab-separated).
# We sort entries by TFS so the timeline is monotonic even if the file is not.

ENTRIES=$(mktemp)

# Track background PIDs so we can clean them up on Ctrl+C without re-entering
# the trap handler (which would happen if we used `kill 0`).
PIDS=()
cleanup() {
    local rc=$?
    # kill background TTS jobs, ignore "no such process" / "not a child"
    for pid in "${PIDS[@]:-}"; do
        kill "$pid" 2>/dev/null || true
    done
    rm -f "$ENTRIES"
    exit "$rc"
}
trap cleanup INT TERM EXIT

awk '
    # drop the "## " section header itself
    /^## / { next }
    # match "- TFS: <number>" (allow whitespace, optional sign)
    /^-[[:space:]]*TFS:[[:space:]]*/ {
        v = $0
        sub(/^-[[:space:]]*TFS:[[:space:]]*/, "", v)
        tfs = v + 0
        next
    }
    # match "- TEXT: <text...>" — possibly spanning the rest of the line
    /^-[[:space:]]*TEXT:[[:space:]]*/ {
        v = $0
        sub(/^-[[:space:]]*TEXT:[[:space:]]*/, "", v)
        # normalise whitespace (single-line text is the common case)
        gsub(/[[:space:]]+/, " ", v)
        # trim leading/trailing whitespace
        sub(/^[[:space:]]+/, "", v)
        sub(/[[:space:]]+$/, "", v)
        printf "%s\t%s\n", tfs, v
        next
    }
' "$SCRIPT_MD" | sort -n -t $'\t' -k1,1 >"$ENTRIES"

CUE_COUNT=$(wc -l <"$ENTRIES" | tr -d ' ')
if [ "$CUE_COUNT" -eq 0 ]; then
    echo "Error: no TFS/TEXT entries found in $SCRIPT_MD" >&2
    exit 1
fi

# -------- preview ------------------------------------------------------------
if [ "$DRY_RUN" -eq 1 ]; then
    echo "[dry-run] Loaded $CUE_COUNT cues from $SCRIPT_MD"
    echo "[dry-run] Timeline (no audio will be sent):"
    echo "--------------------------------------------------------"
    i=0
    LAST_TFS=0
    while IFS=$'\t' read -r tfs text; do
        [ -z "$tfs" ] && continue
        [ -z "$text" ] && continue
        i=$((i + 1))
        # truncate preview to ~80 chars so the listing stays readable
        preview="$text"
        if [ "${#preview}" -gt 80 ]; then
            preview="${preview:0:77}..."
        fi
        printf '  cue %02d  TFS=%2sm  tool stream --speak "%s"\n' \
            "$i" "$tfs" "$preview"
        # safe numeric compare (avoid the bare '0' init corner case)
        if [ "$tfs" -gt "$LAST_TFS" ] 2>/dev/null || [ "$LAST_TFS" -eq 0 ]; then
            LAST_TFS=$tfs
        fi
    done <"$ENTRIES"
    echo "--------------------------------------------------------"
    echo "[dry-run] Total runtime would be: ${LAST_TFS}m"
    exit 0
fi

# -------- run timeline -------------------------------------------------------
echo "Loaded $CUE_COUNT cues from $SCRIPT_MD"
echo "Starting timeline at $(date '+%Y-%m-%d %H:%M:%S')"
echo "--------------------------------------------------------"

START_EPOCH=$(date +%s)
CUE_INDEX=0
LAST_TFS=0

while IFS=$'\t' read -r tfs text; do
    # skip blanks / malformed lines defensively
    [ -z "$tfs" ] && continue
    [ -z "$text" ] && continue

    CUE_INDEX=$((CUE_INDEX + 1))

    # TFS is in minutes → seconds
    target_epoch=$((START_EPOCH + tfs * 60))
    now_epoch=$(date +%s)
    wait_secs=$((target_epoch - now_epoch))

    if [ "$wait_secs" -gt 0 ]; then
        mm=$((wait_secs / 60))
        ss=$((wait_secs % 60))
        printf '  cue %02d (TFS=%sm) — sleeping %dm%02ds until %s\n' \
            "$CUE_INDEX" "$tfs" "$mm" "$ss" \
            "$(date -d "@$target_epoch" '+%H:%M:%S')"
        sleep "$wait_secs"
    else
        printf '  cue %02d (TFS=%sm) — fired %ds late at %s\n' \
            "$CUE_INDEX" "$tfs" "$((-wait_secs))" \
            "$(date '+%H:%M:%S')"
    fi

    # fire the cue in the background so the timing loop is not blocked by TTS
    echo "  cue ${CUE_INDEX} (TFS=${tfs}m) → tool stream --speak \"${text}\""
    tool stream --speak "$text" &
    PIDS+=($!)

    LAST_TFS=$tfs
done <"$ENTRIES"

# -------- wait for trailing TTS to finish -----------------------------------
if [ "${#PIDS[@]}" -gt 0 ]; then
    echo "--------------------------------------------------------"
    echo "All ${CUE_COUNT} cues fired. Waiting for trailing TTS to finish..."
    for pid in "${PIDS[@]}"; do
        wait "$pid" 2>/dev/null || true
    done
fi

END_EPOCH=$(date +%s)
DURATION=$((END_EPOCH - START_EPOCH))
echo "Done. Total runtime: $((DURATION / 60))m$((DURATION % 60))s"
