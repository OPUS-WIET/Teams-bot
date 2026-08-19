#!/usr/bin/env bash
# run_script.sh — Play a script.yaml "scene" on the active Teams call.
#
# Reads script.yaml in this directory. Each cue has:
#   - tfs:     <minutes>            # Time From Start (minutes since script began)
#   - type:    TEXT | VIDEO         # What kind of input this cue carries.
#   - source:  <path>               # Meaning depends on `type`.
#
# Currently only `type: TEXT` is supported. For TEXT cues, `source` is a
# path to a text file; one RANDOM non-blank line is picked at runtime and
# passed to `tool stream --speak <line>`. VIDEO cues cause the script to
# abort with a clear "not yet implemented" error.
#
# At each cue's TFS time, the script runs `tool stream --speak <TEXT>` in
# the background so the next cue can be scheduled on time. The script as a
# whole exits when the last cue has fired (and its background job has
# returned), or immediately on Ctrl+C / SIGTERM.
#
# Usage:
#   ./run_script.sh                              # play ./script.yaml
#   ./run_script.sh path/to/other_script.yaml    # play a custom file
#   SCRIPT_YAML=path/to/script.yaml ./run_script.sh  # same, via env
#   ./run_script.sh --dry-run                    # parse + print timeline, no audio
#   ./run_script.sh --dry-run path/to/script.yaml  # same, with a custom file
#   ./run_script.sh --log-file PATH              # override audio-injection log path
#   ./run_script.sh --no-log                     # disable audio-injection logging
#
# Audio-injection log:
#   For each cue, the script records to a JSON-Lines file:
#     - timestamp (UTC ISO 8601 with ms) when the audio was injected
#     - duration of the audio (from `tool stream --speak` -> audio_duration_s)
#     - the cue's TFS, type, source, picked text preview, status, and other
#       tool-reported fields
#   Default log path: logs/audio_injections-YYYYMMDD-HHMMSS.jsonl (one file per run).
#   Override with --log-file PATH or disable with --no-log. Requires `jq` for
#   parsing; missing jq is reported but does not abort the playback.
#
# Requirements:
#   - `tool` must be on PATH (source ./env.bash first, or run from a shell
#     that already has the dispatcher). Not required for --dry-run.
#   - `shuf` (GNU coreutils) is preferred for random-line selection; if
#     missing, the script falls back to an awk-based reservoir sampler.
#   - `jq` is required for the audio-injection log. Missing jq is reported
#     but does not abort the playback. Not required for --dry-run.

set -euo pipefail

# -------- args ----------------------------------------------------------------
DRY_RUN=0
SCRIPT_YAML=""
LOG_FILE="__DEFAULT__"   # unset => use the timestamped default
LOG_ENABLED=1
# Index-based loop so `--log-file PATH` can consume the next positional.
# Start at 1 because bash positional params are $1, $2, ... (not $0).
i=1
while [ "$i" -le "$#" ]; do
    arg="${!i}"    # indirect expansion: get the i-th positional arg
    i=$((i + 1))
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
        --no-log)
            LOG_ENABLED=0
            ;;
        --log-file)
            # Consume the next positional as the value.
            # Valid indices are 1..$# inclusive, so i > $# means "no more".
            if [ "$i" -gt "$#" ]; then
                echo "Error: --log-file requires a PATH argument" >&2
                exit 2
            fi
            next="${!i}"
            i=$((i + 1))
            case "$next" in
                -*) echo "Error: --log-file requires a PATH argument, got '$next'" >&2
                     exit 2 ;;
            esac
            LOG_FILE="$next"
            ;;
        --log-file=*)
            LOG_FILE="${arg#--log-file=}"
            ;;
        -*)
            echo "Error: unknown flag '$arg'" >&2
            exit 2
            ;;
        *)
            SCRIPT_YAML="$arg"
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

# -------- pick the script.yaml file ------------------------------------------
: "${SCRIPT_YAML:=${SCRIPT_DIR}/script.yaml}"
if [ -z "${SCRIPT_YAML}" ]; then
    SCRIPT_YAML="${SCRIPT_DIR}/script.yaml"
fi

if [ ! -f "$SCRIPT_YAML" ]; then
    echo "Error: script file not found: $SCRIPT_YAML" >&2
    exit 1
fi

# Directory the script.yaml lives in. Used to resolve relative `source:`
# paths in cues (e.g. "source: Lorem.md" → "$SCRIPT_FILE_DIR/Lorem.md").
SCRIPT_FILE_DIR="$(cd "$(dirname "$SCRIPT_YAML")" && pwd)"

# -------- sanity check: `tool` is available (unless dry-run) -----------------
if [ "$DRY_RUN" -eq 0 ] && ! command -v tool >/dev/null 2>&1; then
    echo "Error: 'tool' dispatcher not found on PATH." >&2
    echo "Hint: run 'source env.bash' first, or invoke this script with bash." >&2
    exit 1
fi

# -------- parse script.yaml --------------------------------------------------
# awk-based parser for a flat (non-nested) YAML document. Recognised schema:
#
#   cues:
#     - tfs: <integer>
#       type: <TEXT|VIDEO>
#       source: <path>
#
# Output: ONE line per cue: "<tfs>\t<type>\t<source>" (tab-separated).
# We sort entries by TFS so the timeline is monotonic even if the file is not.

ENTRIES=$(mktemp)

# Track background PIDs so we can clean them up on Ctrl+C without re-entering
# the trap handler (which would happen if we used `kill 0`).
PIDS=()
# Per-cue temp files capturing `tool stream --speak` JSON output. Indexed in
# parallel with PIDS[] so we can parse them after `wait` completes.
RESULT_FILES=()
# Per-cue metadata captured at the moment of injection (for the audio log).
CUE_TS=()          # UTC ISO 8601 timestamp with ms (injection start time)
CUE_TFS_ARR=()     # TFS in minutes for this cue
CUE_TYPE_ARR=()    # type for this cue
CUE_SOURCE_ARR=()  # source path for this cue
CUE_TEXT_ARR=()    # the actual text spoken (random pick for TEXT cues)
cleanup() {
    local rc=$?
    # kill background TTS jobs, ignore "no such process" / "not a child"
    for pid in "${PIDS[@]:-}"; do
        kill "$pid" 2>/dev/null || true
    done
    # remove per-cue temp outputs
    for rf in "${RESULT_FILES[@]:-}"; do
        [ -n "$rf" ] && rm -f "$rf" 2>/dev/null || true
    done
    rm -f "$ENTRIES"
    exit "$rc"
}
trap cleanup INT TERM EXIT

awk '
    # Drop comment lines (anywhere in the file).
    /^[[:space:]]*#/ { next }

    # We are only interested in content under the top-level "cues:" key.
    # Strip any trailing YAML value marker (none expected for a key) and
    # match exactly.
    /^cues:[[:space:]]*$/ { in_cues = 1; next }
    in_cues == 0 { next }

    # New cue: a list item whose first key is "tfs:". The dash may sit at
    # column 0 or be indented (typical YAML list under `cues:`). Reset
    # type/source; they will be filled in by the next two non-comment lines.
    /^[[:space:]]*-[[:space:]]+tfs:[[:space:]]*/ {
        v = $0
        sub(/^[[:space:]]*-[[:space:]]+tfs:[[:space:]]*/, "", v)
        cur_tfs = v + 0
        cur_type = ""
        cur_source = ""
        next
    }

    # Two-space indented "type:" inside a cue.
    /^[[:space:]]+type:[[:space:]]*/ {
        v = $0
        sub(/^[[:space:]]+type:[[:space:]]*/, "", v)
        cur_type = v
        next
    }

    # Two-space indented "source:" is the LAST field of each cue, so we
    # emit one TSV row here and reset. (Source values may contain spaces
    # but never tabs — that is the YAML convention.)
    /^[[:space:]]+source:[[:space:]]*/ {
        v = $0
        sub(/^[[:space:]]+source:[[:space:]]*/, "", v)
        # strip optional surrounding quotes (single or double)
        if (v ~ /^".*"$/ || v ~ /^'\''.*'\''$/) {
            v = substr(v, 2, length(v) - 2)
        }
        cur_source = v
        printf "%s\t%s\t%s\n", cur_tfs, cur_type, cur_source
        next
    }
' "$SCRIPT_YAML" | sort -n -t $'\t' -k1,1 >"$ENTRIES"

CUE_COUNT=$(wc -l <"$ENTRIES" | tr -d ' ')
if [ "$CUE_COUNT" -eq 0 ]; then
    echo "Error: no cues found in $SCRIPT_YAML" >&2
    echo "Hint: expected entries like '  - tfs: 1 / type: TEXT / source: Lorem.md'" >&2
    exit 1
fi

# -------- resolve + validate each cue's source ------------------------------
# Build a parallel set of arrays holding the absolute, validated source path
# for every cue. This is done once, up front, so the timing loop is not
# slowed down by per-cue filesystem checks and so missing files are reported
# BEFORE any audio has been injected.
CUE_ABS_SOURCE_ARR=()
declare -i CUE_VALIDATED=0
while IFS=$'\t' read -r tfs_v type_v source_v; do
    [ -z "$tfs_v" ] && continue
    [ -z "$type_v" ] && continue
    [ -z "$source_v" ] && continue

    case "$type_v" in
        TEXT)
            # Resolve relative source paths against the script.yaml directory.
            abs_source="$source_v"
            case "$abs_source" in
                /*) ;;
                *)  abs_source="${SCRIPT_FILE_DIR}/${abs_source}" ;;
            esac
            if [ ! -r "$abs_source" ]; then
                echo "Error: cue #$((CUE_VALIDATED + 1)) (tfs=${tfs_v}m) source not readable: $abs_source" >&2
                exit 1
            fi
            CUE_ABS_SOURCE_ARR+=("$abs_source")
            ;;
        VIDEO)
            echo "Error: cue #$((CUE_VALIDATED + 1)) (tfs=${tfs_v}m) has type VIDEO." >&2
            echo "       VIDEO inputs are not yet supported by run_script.sh." >&2
            echo "       source was: $source_v" >&2
            exit 1
            ;;
        *)
            echo "Error: cue #$((CUE_VALIDATED + 1)) (tfs=${tfs_v}m) has unknown type '$type_v'." >&2
            echo "       Expected one of: TEXT, VIDEO" >&2
            exit 1
            ;;
    esac
    CUE_VALIDATED=$((CUE_VALIDATED + 1))
done <"$ENTRIES"

# -------- random-line picker (TEXT cues only) -------------------------------
# Prefers `shuf` from GNU coreutils; falls back to a single-pass awk
# reservoir sampler if shuf is missing. Reads the source file fresh on
# every call, so changes on disk between cues are picked up.
pick_random_line() {
    local file="$1"
    if command -v shuf >/dev/null 2>&1; then
        # `shuf -n1` reads the whole file and uniformly samples one line.
        # Filter blank/whitespace-only lines through grep first so we only
        # pick a "real" paragraph (Lorem.md has ~199 blank separators).
        grep -v '^[[:space:]]*$' -- "$file" | shuf -n1
    else
        awk '
            # Only consider non-blank lines.
            NF > 0 {
                n++
                # Reservoir sampling with k=1: keep the current line with
                # probability 1/n. Uniform over all non-blank lines.
                if (rand() * n < 1) picked = $0
            }
            END {
                if (picked != "") print picked
                else exit 1
            }
        ' "$file"
    fi
}

# -------- audio-injection log setup -----------------------------------------
# Each cue will record one JSON line with: timestamp (UTC ISO 8601 with ms),
# tfs_minutes, type, source, picked_text_preview, status, audio_duration_s
# (the actual audio length that was injected), and other tool-reported fields.
if [ "$LOG_ENABLED" -eq 1 ]; then
    if [ "$LOG_FILE" = "__DEFAULT__" ]; then
        START_TS=$(date -u +%Y%m%d-%H%M%S)
        LOG_FILE="${SCRIPT_DIR}/logs/audio_injections-${START_TS}.jsonl"
    fi
    # absolute path (so the user can find it from anywhere)
    case "$LOG_FILE" in
        /*) ;;
        *)  LOG_FILE="${SCRIPT_DIR}/${LOG_FILE}" ;;
    esac
    # Only create the log file when actually running (skip on --dry-run, which
    # doesn't fire any audio). We still want the path printed during dry-run.
    if [ "$DRY_RUN" -eq 0 ]; then
        LOG_DIR="$(dirname "$LOG_FILE")"
        if ! mkdir -p "$LOG_DIR" 2>/dev/null; then
            echo "Warning: could not create log dir '$LOG_DIR'; logging disabled." >&2
            LOG_ENABLED=0
        elif ! ( : >> "$LOG_FILE" ) 2>/dev/null; then
            echo "Warning: log file '$LOG_FILE' is not writable; logging disabled." >&2
            LOG_ENABLED=0
        fi
    fi
    if [ "$LOG_ENABLED" -eq 1 ] && ! command -v jq >/dev/null 2>&1; then
        echo "Warning: 'jq' not found; audio-injection log entries will be skipped." >&2
    fi
fi

# -------- preview ------------------------------------------------------------
if [ "$DRY_RUN" -eq 1 ]; then
    echo "[dry-run] Loaded $CUE_COUNT cues from $SCRIPT_YAML"
    if [ "$LOG_ENABLED" -eq 1 ]; then
        echo "[dry-run] Audio-injection log will be written to: $LOG_FILE"
    else
        echo "[dry-run] Audio-injection logging is disabled."
    fi
    echo "[dry-run] Timeline (no audio will be sent):"
    echo "--------------------------------------------------------"
    i=0
    LAST_TFS=0
    while IFS=$'\t' read -r tfs type source; do
        [ -z "$tfs" ] && continue
        [ -z "$type" ] && continue
        [ -z "$source" ] && continue
        i=$((i + 1))
        # For TEXT cues, show a SAMPLE of what kind of line will be picked.
        # We pick a real random line so the preview is representative, but
        # we mark it clearly as a sample so users don't confuse it with the
        # actual text that will be spoken at runtime.
        sample=""
        if [ "$type" = "TEXT" ]; then
            # Resolve like the runtime path does.
            abs_source="$source"
            case "$abs_source" in
                /*) ;;
                *)  abs_source="${SCRIPT_FILE_DIR}/${abs_source}" ;;
            esac
            if [ -r "$abs_source" ]; then
                sample="$(pick_random_line "$abs_source" 2>/dev/null || true)"
            fi
        fi
        # truncate preview to ~60 chars so the listing stays readable
        sample_preview="$sample"
        if [ "${#sample_preview}" -gt 60 ]; then
            sample_preview="${sample_preview:0:57}..."
        fi
        printf '  cue %02d  TFS=%2sm  type=%-5s  source=%s\n' \
            "$i" "$tfs" "$type" "$source"
        if [ -n "$sample_preview" ]; then
            printf '             sample: "%s"\n' "$sample_preview"
        fi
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
echo "Loaded $CUE_COUNT cues from $SCRIPT_YAML"
echo "Starting timeline at $(date '+%Y-%m-%d %H:%M:%S')"
if [ "$LOG_ENABLED" -eq 1 ]; then
    echo "Audio-injection log: $LOG_FILE"
fi
echo "--------------------------------------------------------"

START_EPOCH=$(date +%s)
CUE_INDEX=0
LAST_TFS=0

# Use a second file descriptor so the while-read over $ENTRIES doesn't
# interfere with stdin. We don't actually need stdin but this keeps the
# script robust to future edits.
while IFS=$'\t' read -r tfs type source <&3; do
    # skip blanks / malformed lines defensively
    [ -z "$tfs" ] && continue
    [ -z "$type" ] && continue
    [ -z "$source" ] && continue

    CUE_INDEX=$((CUE_INDEX + 1))

    # TFS is in minutes → seconds
    target_epoch=$((START_EPOCH + tfs * 60))
    now_epoch=$(date +%s)
    wait_secs=$((target_epoch - now_epoch))

    if [ "$wait_secs" -gt 0 ]; then
        mm=$((wait_secs / 60))
        ss=$((wait_secs % 60))
        printf '  cue %02d (TFS=%sm, type=%s) — sleeping %dm%02ds until %s\n' \
            "$CUE_INDEX" "$tfs" "$type" "$mm" "$ss" \
            "$(date -d "@$target_epoch" '+%H:%M:%S')"
        sleep "$wait_secs"
    else
        printf '  cue %02d (TFS=%sm, type=%s) — fired %ds late at %s\n' \
            "$CUE_INDEX" "$tfs" "$type" "$((-wait_secs))" \
            "$(date '+%H:%M:%S')"
    fi

    # ---- dispatch on type ----------------------------------------------
    case "$type" in
        TEXT)
            # Resolve source path. We already validated it up front, but
            # re-resolve here so this code path is independent of the
            # validation loop (in case the file moves between validation
            # and runtime — extremely unlikely but defensive).
            abs_source="$source"
            case "$abs_source" in
                /*) ;;
                *)  abs_source="${SCRIPT_FILE_DIR}/${abs_source}" ;;
            esac
            if [ ! -r "$abs_source" ]; then
                echo "Error: cue $CUE_INDEX source not readable at runtime: $abs_source" >&2
                exit 1
            fi
            text="$(pick_random_line "$abs_source")"
            if [ -z "$text" ]; then
                echo "Error: cue $CUE_INDEX picked an empty line from $abs_source" >&2
                exit 1
            fi
            ;;
        VIDEO)
            # Should have been caught during validation; defensive guard.
            echo "Error: cue $CUE_INDEX is VIDEO — not yet supported." >&2
            exit 1
            ;;
        *)
            echo "Error: cue $CUE_INDEX has unknown type '$type'." >&2
            exit 1
            ;;
    esac

    # fire the cue in the background so the timing loop is not blocked by TTS.
    # Capture stdout+stderr to a per-cue temp file so we can extract
    # `audio_duration_s` from the JSON response after the run finishes.
    # Record the injection timestamp just before spawning (the moment we
    # actually start injecting audio into the call).
    text_preview="$text"
    if [ "${#text_preview}" -gt 80 ]; then
        text_preview="${text_preview:0:77}..."
    fi
    echo "  cue ${CUE_INDEX} (TFS=${tfs}m, type=${type}) → tool stream --speak \"${text_preview}\""
    INJECT_TS="$(date -u +%Y-%m-%dT%H:%M:%S.%3NZ)"
    RESULT_FILE="$(mktemp -t run_script.XXXXXX.json)"
    tool stream --speak "$text" >"$RESULT_FILE" 2>&1 &
    PIDS+=($!)
    RESULT_FILES+=("$RESULT_FILE")
    CUE_TS+=("$INJECT_TS")
    CUE_TFS_ARR+=("$tfs")
    CUE_TYPE_ARR+=("$type")
    CUE_SOURCE_ARR+=("$source")
    CUE_TEXT_ARR+=("$text")

    LAST_TFS=$tfs
done 3<"$ENTRIES"

# -------- wait for trailing TTS to finish -----------------------------------
if [ "${#PIDS[@]}" -gt 0 ]; then
    echo "--------------------------------------------------------"
    echo "All ${CUE_COUNT} cues fired. Waiting for trailing TTS to finish..."
    for pid in "${PIDS[@]}"; do
        wait "$pid" 2>/dev/null || true
    done
fi

# -------- write audio-injection log ----------------------------------------
# For each cue, parse the per-cue output with jq and append one JSON line to
# the log file. Fields per entry:
#   timestamp          UTC ISO 8601 with ms (when the injection started)
#   tfs_minutes        TFS in minutes for this cue
#   cue_index          1-based cue index
#   type               cue input type (e.g. "TEXT")
#   source             cue source path (as written in script.yaml)
#   picked_text_preview first 80 chars of the actually-spoken text
#   status             "ok" | "error" | "no_output" | "parse_error"
#   audio_duration_s   actual length of the injected audio (from tool output)
#   played_ms          ms of audio actually played in the browser
#   tool_duration_s    wall-clock duration of the `tool stream` call
#   senders_replaced   number of RTCPeerConnection audio senders replaced
#   script_yaml        path to the script.yaml file (absolute)
#   error              error message if status != "ok"
if [ "$LOG_ENABLED" -eq 1 ] && [ "${#PIDS[@]}" -gt 0 ] \
        && command -v jq >/dev/null 2>&1; then
    SCRIPT_YAML_ABS="$(cd "$(dirname "$SCRIPT_YAML")" && pwd)/$(basename "$SCRIPT_YAML")"
    for i in "${!PIDS[@]}"; do
        rfile="${RESULT_FILES[$i]}"
        ts="${CUE_TS[$i]}"
        tfs_v="${CUE_TFS_ARR[$i]}"
        type_v="${CUE_TYPE_ARR[$i]}"
        source_v="${CUE_SOURCE_ARR[$i]}"
        text_v="${CUE_TEXT_ARR[$i]}"
        cue_idx=$((i + 1))

        # Default values if parsing fails
        status="no_output"
        audio_dur=""
        played_ms=""
        tool_dur=""
        senders=""
        err_msg=""

        if [ -s "$rfile" ]; then
            if jq -e . >/dev/null 2>&1 <"$rfile"; then
                status=$(jq -r '.status // "unknown"' "$rfile")
                audio_dur=$(jq -r '.audio_duration_s // empty' "$rfile")
                played_ms=$(jq -r '.played_ms // empty' "$rfile")
                tool_dur=$(jq -r '.duration_s // empty' "$rfile")
                senders=$(jq -r '.senders_replaced // empty' "$rfile")
                err_msg=$(jq -r 'if .status == "ok" then empty
                                 elif .error then .error
                                 elif .js_error then .js_error
                                 else empty end' "$rfile")
            else
                status="parse_error"
                err_msg="tool output was not valid JSON"
            fi
        fi

        # Build the entry with jq so JSON escaping is safe for arbitrary text.
        # `tonumber?` returns null on empty strings, so missing fields stay null.
        if ! jq -c -n \
                --arg     timestamp      "$ts" \
                --argjson tfs_minutes    "$tfs_v" \
                --argjson cue_index      "$cue_idx" \
                --arg     type           "$type_v" \
                --arg     source         "$source_v" \
                --arg     text_preview   "${text_v:0:80}" \
                --arg     status         "$status" \
                --arg     audio_duration_s "$audio_dur" \
                --arg     played_ms      "$played_ms" \
                --arg     tool_duration_s "$tool_dur" \
                --arg     senders_replaced "$senders" \
                --arg     script_yaml    "$SCRIPT_YAML_ABS" \
                --arg     error          "$err_msg" \
                '{
                    timestamp: $timestamp,
                    tfs_minutes: $tfs_minutes,
                    cue_index: $cue_index,
                    type: $type,
                    source: $source,
                    picked_text_preview: $text_preview,
                    status: $status,
                    audio_duration_s: ($audio_duration_s | try tonumber catch null),
                    played_ms: ($played_ms | try tonumber catch null),
                    tool_duration_s: ($tool_duration_s | try tonumber catch null),
                    senders_replaced: ($senders_replaced | try tonumber catch null),
                    script_yaml: $script_yaml,
                    error: (if $error == "" then null else $error end)
                }' >> "$LOG_FILE" 2>/dev/null; then
            echo "Warning: failed to write log entry to $LOG_FILE" >&2
            LOG_ENABLED=0
            break
        fi
    done
    if [ "$LOG_ENABLED" -eq 1 ]; then
        echo "Audio-injection log written: $LOG_FILE ($(wc -l <"$LOG_FILE" | tr -d ' ') entries)"
    fi
fi

END_EPOCH=$(date +%s)
DURATION=$((END_EPOCH - START_EPOCH))
echo "Done. Total runtime: $((DURATION / 60))m$((DURATION % 60))s"
