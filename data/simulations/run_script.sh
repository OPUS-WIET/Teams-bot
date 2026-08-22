#!/bin/bash
#
# run_script.sh — Play a script.yaml "scene" on the active Teams call.
#
# Reads script.yaml in this directory. Each cue has:
#   - tfs:     <minutes>            # Time From Start (minutes since script began)
#   - type:    TEXT | VIDEO         # What kind of input this cue carries.
#   - source:  <path>               # Meaning depends on `type`.
#   - toggle:  enable_only | skip   # Optional. Overrides per-cue mute behavior
#                                     # (see "Per-cue toggle" below).
#
# For TEXT cues, `source` is a path to a text file; one RANDOM non-blank
# line is picked at runtime and passed to `tool stream --speak <line>`.
# For VIDEO cues, `source` is a path to an .mp4 or .webm file which is
# injected into the active call via `tool video_stream --inject-video`.
#
# Per-cue toggle (the natural meeting pattern):
#   By default, for each cue the script:
#     1. enables the relevant toggle (mic for TEXT, camera for VIDEO)
#     2. fires the injection in the background
#     3. once the injection finishes, disables the toggle again
#   This keeps Teams from sending dummy audio or dummy video between
#   cues. The "off" step matters in particular for the camera: with the
#   camera ON and no real video flowing, Teams renders a placeholder
#   camera tile for the agent and the call participant sees a black /
#   placeholder frame. Toggling the camera OFF between VIDEO cues
#   replaces the agent's camera tile with an avatar / no-tile.
#   The "on" + "off" steps are both idempotent (no-op when the toggle
#   is already in the desired state) and soft-fail (warn-and-continue
#   if the toolbar is not visible).
#
# Per-cue toggle overrides:
#   toggle: enable_only   skip the OFF step (leave the device ON after the cue)
#   toggle: skip          skip BOTH the ON and the OFF step (don't touch the toggle)
#   (no field)            full default: ON before, OFF after
#
# Script-level flags (apply to every cue of the matching type):
#   --keep-mic-after      equivalent to `toggle: enable_only` on every TEXT cue
#   --keep-camera-after   equivalent to `toggle: enable_only` on every VIDEO cue
#
# Pre-flight (one-time, before the first cue fires):
#   In addition to the per-cue toggles, the script also performs a
#   one-time enable of mic and/or camera right after the timeline
#   starts. This is mostly for the operator's visibility — they can
#   verify the toggles are ON before any cue fires — but it also
#   covers the edge case where the operator joined the call with mic
#   muted and the very first cue is a TEXT cue whose before-toggle
#   would otherwise have to fire at TFS rather than at script start.
#   Disable with --skip-mic-preflight / --skip-camera-preflight.
#
# At each cue's TFS time, the script runs the corresponding `tool`
# command in the background (so the timing loop is not blocked by TTS
# or video playback). When the injection finishes, a small background
# waiter turns the toggle OFF again. The script as a whole exits when
# the last cue has fired and its background jobs have returned, or
# immediately on Ctrl+C / SIGTERM.
#
# Usage:
#   ./run_script.sh                              # play ./script.yaml
#   ./run_script.sh path/to/other_script.yaml    # play a custom file
#   SCRIPT_YAML=path/to/script.yaml ./run_script.sh  # same, via env
#   ./run_script.sh --dry-run                    # parse + print timeline, no audio/video
#   ./run_script.sh --dry-run path/to/script.yaml  # same, with a custom file
#   ./run_script.sh --log-file PATH              # override media-injection log path
#   ./run_script.sh --no-log                     # disable media-injection logging
#   ./run_script.sh --skip-mic-preflight         # don't click the mic toggle before cues
#   ./run_script.sh --skip-camera-preflight      # don't click the camera toggle before cues
#   ./run_script.sh --keep-mic-after             # never mute mic after TEXT cues
#   ./run_script.sh --keep-camera-after          # never turn camera off after VIDEO cues
#   ./run_script.sh --mic-locator SEL            # override the "turn mic on" CSS selector
#   ./run_script.sh --mic-off-locator SEL        # override the "turn mic off" CSS selector
#   ./run_script.sh --camera-locator SEL         # override the "turn camera on" CSS selector
#   ./run_script.sh --camera-off-locator SEL     # override the "turn camera off" CSS selector
#   ./run_script.sh --no-locator-fallback        # don't fall back to coordinate-based clicks
#
# Media-injection log:
#   For each cue, the script records to a JSON-Lines file:
#     - timestamp (UTC ISO 8601 with ms) when the injection started
#     - duration of the injected media (audio_duration_s for TEXT, played_ms
#       for VIDEO) and other tool-reported fields
#     - the cue's TFS, type, source, picked text / source path preview,
#       status, media_kind ("audio"|"video") and tool_cmd (which tool ran)
#   Default log path: logs/audio_injections-YYYYMMDD-HHMMSS.jsonl (one file
#   per run; filename kept for backwards compatibility with downstream
#   consumers even though it now covers both TEXT and VIDEO cues).
#   Override with --log-file PATH or disable with --no-log. Requires `jq`
#   for parsing; missing jq is reported but does not abort playback.
#
# Requirements:
#   - `tool` must be on PATH (source ./env.bash first, or run from a shell
#     that already has the dispatcher). Not required for --dry-run.
#   - `shuf` (GNU coreutils) is preferred for random-line selection; if
#     missing, the script falls back to an awk-based reservoir sampler.
#   - `jq` is required for the media-injection log. Missing jq is reported
#     but does not abort the playback. Not required for --dry-run.

set -euo pipefail

# --- Constants ---
readonly SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# --- Globals (configuration) ---
DRY_RUN=0
SCRIPT_YAML=""
LOG_FILE="__DEFAULT__"
LOG_ENABLED=1
MIC_PREFLIGHT=1
CAMERA_PREFLIGHT=0
LOCATOR_FALLBACK=1
MIC_LOCATOR='[aria-label="Unmute mic"]'
CAMERA_LOCATOR='[aria-label="Turn camera on"]'
MIC_OFF_LOCATOR='[aria-label="Mute mic"]'
CAMERA_OFF_LOCATOR='[aria-label="Turn camera off"]'
KEEP_MIC_AFTER=0
KEEP_CAMERA_AFTER=0

# --- Globals (runtime state) ---
SCRIPT_FILE_DIR=""
ENTRIES=""
CUE_COUNT=0
CUE_ABS_SOURCE_ARR=()
CUE_TOGGLE_ARR=()
PIDS=()
RESULT_FILES=()
CUE_TS=()
CUE_TFS_ARR=()
CUE_TYPE_ARR=()
CUE_SOURCE_ARR=()
CUE_TEXT_ARR=()
CUE_MEDIA_KIND_ARR=()
CUE_TOOL_CMD_ARR=()
CUE_TOGGLE_PLAN_ARR=()
START_EPOCH=0

#######################################
# Print usage from header comments.
#######################################
print_usage() {
    local self="$0"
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
}

#######################################
# Parse command line arguments.
#######################################
parse_args() {
    local i=1
    while [[ ${i} -le $# ]]; do
        local arg="${!i}"
        ((i++))

        case "${arg}" in
            -h|--help)
                print_usage
                exit 0
                ;;
            --dry-run|-n)
                DRY_RUN=1
                ;;
            --no-log)
                LOG_ENABLED=0
                ;;
            --log-file)
                if [[ ${i} -gt $# ]]; then
                    echo "Error: --log-file requires a PATH argument" >&2
                    exit 2
                fi
                local next="${!i}"
                ((i++))
                if [[ "${next}" == -* ]]; then
                    echo "Error: --log-file requires a PATH argument, got '${next}'" >&2
                    exit 2
                fi
                LOG_FILE="${next}"
                ;;
            --log-file=*)
                LOG_FILE="${arg#--log-file=}"
                ;;
            --skip-mic-preflight)
                MIC_PREFLIGHT=0
                ;;
            --skip-camera-preflight)
                CAMERA_PREFLIGHT=0
                ;;
            --no-locator-fallback)
                LOCATOR_FALLBACK=0
                ;;
            --mic-locator)
                if [[ ${i} -gt $# ]]; then
                    echo "Error: --mic-locator requires a SEL argument" >&2
                    exit 2
                fi
                local next="${!i}"
                ((i++))
                if [[ "${next}" == -* ]]; then
                    echo "Error: --mic-locator requires a SEL argument, got '${next}'" >&2
                    exit 2
                fi
                MIC_LOCATOR="${next}"
                ;;
            --mic-locator=*)
                MIC_LOCATOR="${arg#--mic-locator=}"
                ;;
            --mic-off-locator)
                if [[ ${i} -gt $# ]]; then
                    echo "Error: --mic-off-locator requires a SEL argument" >&2
                    exit 2
                fi
                local next="${!i}"
                ((i++))
                if [[ "${next}" == -* ]]; then
                    echo "Error: --mic-off-locator requires a SEL argument, got '${next}'" >&2
                    exit 2
                fi
                MIC_OFF_LOCATOR="${next}"
                ;;
            --mic-off-locator=*)
                MIC_OFF_LOCATOR="${arg#--mic-off-locator=}"
                ;;
            --camera-locator)
                if [[ ${i} -gt $# ]]; then
                    echo "Error: --camera-locator requires a SEL argument" >&2
                    exit 2
                fi
                local next="${!i}"
                ((i++))
                if [[ "${next}" == -* ]]; then
                    echo "Error: --camera-locator requires a SEL argument, got '${next}'" >&2
                    exit 2
                fi
                CAMERA_LOCATOR="${next}"
                ;;
            --camera-locator=*)
                CAMERA_LOCATOR="${arg#--camera-locator=}"
                ;;
            --camera-off-locator)
                if [[ ${i} -gt $# ]]; then
                    echo "Error: --camera-off-locator requires a SEL argument" >&2
                    exit 2
                fi
                local next="${!i}"
                ((i++))
                if [[ "${next}" == -* ]]; then
                    echo "Error: --camera-off-locator requires a SEL argument, got '${next}'" >&2
                    exit 2
                fi
                CAMERA_OFF_LOCATOR="${next}"
                ;;
            --camera-off-locator=*)
                CAMERA_OFF_LOCATOR="${arg#--camera-off-locator=}"
                ;;
            --keep-mic-after)
                KEEP_MIC_AFTER=1
                ;;
            --keep-camera-after)
                KEEP_CAMERA_AFTER=1
                ;;
            -*)
                echo "Error: unknown flag '${arg}'" >&2
                exit 2
                ;;
            *)
                SCRIPT_YAML="${arg}"
                ;;
        esac
    done
}

#######################################
# Locate and validate script.yaml file.
#######################################
locate_script_file() {
    : "${SCRIPT_YAML:=${SCRIPT_DIR}/script.yaml}"

    if [[ -z "${SCRIPT_YAML}" ]]; then
        SCRIPT_YAML="${SCRIPT_DIR}/script.yaml"
    fi

    if [[ ! -f "${SCRIPT_YAML}" ]]; then
        echo "Error: script file not found: ${SCRIPT_YAML}" >&2
        exit 1
    fi

    SCRIPT_FILE_DIR="$(cd "$(dirname "${SCRIPT_YAML}")" && pwd)"
}

#######################################
# Check that `tool` dispatcher is available.
#######################################
check_tool_available() {
    if [[ ${DRY_RUN} -eq 0 ]] && ! command -v tool >/dev/null 2>&1; then
        echo "Error: 'tool' dispatcher not found on PATH." >&2
        echo "Hint: run 'source env.bash' first, or invoke this script with bash." >&2
        exit 1
    fi
}

#######################################
# Parse script.yaml into TSV entries.
#######################################
parse_script_yaml() {
    ENTRIES=$(mktemp)

    awk '
        /^[[:space:]]*#/ { next }
        /^cues:[[:space:]]*$/ { in_cues = 1; next }
        in_cues == 0 { next }
        /^[[:space:]]*-[[:space:]]+tfs:[[:space:]]*/ {
            v = $0
            sub(/^[[:space:]]*-[[:space:]]+tfs:[[:space:]]*/, "", v)
            cur_tfs = v + 0
            cur_type = ""
            cur_source = ""
            cur_toggle = ""
            next
        }
        /^[[:space:]]+type:[[:space:]]*/ {
            v = $0
            sub(/^[[:space:]]+type:[[:space:]]*/, "", v)
            cur_type = v
            next
        }
        /^[[:space:]]+toggle:[[:space:]]*/ {
            v = $0
            sub(/^[[:space:]]+toggle:[[:space:]]*/, "", v)
            if (v ~ /^".*"$/ || v ~ /^'"'"'.*'"'"'$/) {
                v = substr(v, 2, length(v) - 2)
            }
            cur_toggle = v
            next
        }
        /^[[:space:]]+source:[[:space:]]*/ {
            v = $0
            sub(/^[[:space:]]+source:[[:space:]]*/, "", v)
            if (v ~ /^".*"$/ || v ~ /^'"'"'.*'"'"'$/) {
                v = substr(v, 2, length(v) - 2)
            }
            cur_source = v
            printf "%s\t%s\t%s\t%s\n", cur_tfs, cur_type, cur_source, cur_toggle
            next
        }
    ' "${SCRIPT_YAML}" | sort -n -t $'\t' -k1,1 >"${ENTRIES}"

    CUE_COUNT=$(wc -l <"${ENTRIES}" | tr -d ' ')
    if [[ ${CUE_COUNT} -eq 0 ]]; then
        echo "Error: no cues found in ${SCRIPT_YAML}" >&2
        echo "Hint: expected entries like '  - tfs: 1 / type: TEXT / source: Lorem.md'" >&2
        exit 1
    fi
}

#######################################
# Resolve and validate each cue's source path.
#######################################
resolve_and_validate_sources() {
    local tfs_v type_v source_v toggle_v
    local abs_source
    local -i cue_validated=0

    while IFS=$'\t' read -r tfs_v type_v source_v toggle_v; do
        [[ -z "${tfs_v}" ]] && continue
        [[ -z "${type_v}" ]] && continue
        [[ -z "${source_v}" ]] && continue

        case "${type_v}" in
            TEXT)
                abs_source="${source_v}"
                case "${abs_source}" in
                    /*) ;;
                    *) abs_source="${SCRIPT_FILE_DIR}/${abs_source}" ;;
                esac
                if [[ ! -r "${abs_source}" ]]; then
                    echo "Error: cue #$((cue_validated + 1)) (tfs=${tfs_v}m) source not readable: ${abs_source}" >&2
                    exit 1
                fi
                CUE_ABS_SOURCE_ARR+=("${abs_source}")
                CUE_TOGGLE_ARR+=("${toggle_v:-}")
                ;;
            VIDEO)
                abs_source="${source_v}"
                case "${abs_source}" in
                    /*) ;;
                    *) abs_source="${SCRIPT_FILE_DIR}/${abs_source}" ;;
                esac
                if [[ ! -r "${abs_source}" ]]; then
                    echo "Error: cue #$((cue_validated + 1)) (tfs=${tfs_v}m) source not readable: ${abs_source}" >&2
                    exit 1
                fi
                local ext="${abs_source##*.}"
                case "${ext,,}" in
                    mp4|webm) ;;
                    *)
                        echo "Error: cue #$((cue_validated + 1)) (tfs=${tfs_v}m) VIDEO source has unsupported extension '.${ext}'." >&2
                        echo "       Supported: .mp4, .webm" >&2
                        echo "       To use .y4m or other raw video, convert first:" >&2
                        echo "         ffmpeg -i input.y4m -c:v libx264 -pix_fmt yuv420p out.mp4" >&2
                        echo "       source was: ${abs_source}" >&2
                        exit 1
                        ;;
                esac
                CUE_ABS_SOURCE_ARR+=("${abs_source}")
                CUE_TOGGLE_ARR+=("${toggle_v:-}")
                ;;
            *)
                echo "Error: cue #$((cue_validated + 1)) (tfs=${tfs_v}m) has unknown type '${type_v}'." >&2
                echo "       Expected one of: TEXT, VIDEO" >&2
                exit 1
                ;;
        esac
        cue_validated=$((cue_validated + 1))
    done <"${ENTRIES}"

    # Validate per-cue toggle overrides
    local i tv
    for i in "${!CUE_TOGGLE_ARR[@]}"; do
        tv="${CUE_TOGGLE_ARR[i]}"
        case "${tv}" in
            ""|enable_only|skip) ;;
            *)
                echo "Error: cue #$((i + 1)) toggle override is '${tv}'." >&2
                echo "       Expected one of: enable_only, skip (or omit for default)." >&2
                exit 1
                ;;
        esac
    done
}

#######################################
# Pick a random non-blank line from a file.
# Arguments:
#   File path
# Outputs:
#   Random line to stdout
#######################################
pick_random_line() {
    local file="$1"
    if command -v shuf >/dev/null 2>&1; then
        grep -v '^[[:space:]]*$' -- "${file}" | shuf -n1
    else
        awk '
            NF > 0 {
                n++
                if (rand() * n < 1) picked = $0
            }
            END {
                if (picked != "") print picked
                else exit 1
            }
        ' "${file}"
    fi
}

#######################################
# Setup logging configuration.
#######################################
setup_logging() {
    if [[ ${LOG_ENABLED} -eq 1 ]]; then
        if [[ "${LOG_FILE}" == "__DEFAULT__" ]]; then
            local start_ts
            start_ts=$(date -u +%Y%m%d-%H%M%S)
            LOG_FILE="${SCRIPT_DIR}/logs/audio_injections-${start_ts}.jsonl"
        fi
        case "${LOG_FILE}" in
            /*) ;;
            *) LOG_FILE="${SCRIPT_DIR}/${LOG_FILE}" ;;
        esac
        if [[ ${DRY_RUN} -eq 0 ]]; then
            local log_dir
            log_dir=$(dirname "${LOG_FILE}")
            if ! mkdir -p "${log_dir}" 2>/dev/null; then
                echo "Warning: could not create log dir '${log_dir}'; logging disabled." >&2
                LOG_ENABLED=0
            elif ! ( : >> "${LOG_FILE}" ) 2>/dev/null; then
                echo "Warning: log file '${LOG_FILE}' is not writable; logging disabled." >&2
                LOG_ENABLED=0
            fi
        fi
        if [[ ${LOG_ENABLED} -eq 1 ]] && ! command -v jq >/dev/null 2>&1; then
            echo "Warning: 'jq' not found; audio-injection log entries will be skipped." >&2
        fi
    fi
}

#######################################
# Ensure a toggle is in the desired state (on/off).
# Arguments:
#   state (on|off)
#   label (mic|camera)
#   on_locator
#   on_fallback
#   off_locator
#   off_fallback
#######################################
ensure_toggle_state() {
    local state="$1" label="$2"
    local on_loc="$3" on_fb="$4" off_loc="$5" off_fb="$6"

    local locator="" fallback_label="" audit_event=""

    if [[ "${state}" == "on" ]]; then
        locator="${on_loc}"
        fallback_label="${on_fb}"
        audit_event="toggle_${label}_enabled"
    else
        locator="${off_loc}"
        fallback_label="${off_fb}"
        audit_event="toggle_${label}_disabled"
    fi

    if [[ -z "${locator}" ]]; then
        echo "  toggle: ${label}=${state}: no locator configured; skipping." >&2
        tool audit --event "${audit_event}_skipped" \
                   --detail "no locator for state=${state}" 2>/dev/null || true
        return 0
    fi

    # 1) DOM-first click
    local result
    if result=$(tool click --locator "${locator}" 2>&1); then
        if printf '%s' "${result}" | grep -q '"status": "ok"'; then
            local state_upper
            state_upper=$(printf '%s' "${state}" | tr '[:lower:]' '[:upper:]')
            echo "  toggle: ${label} set to ${state_upper} via locator '${locator}'"
            tool audit --event "${audit_event}" \
                       --detail "locator click ok: ${locator}" 2>/dev/null || true
            return 0
        fi
    fi

    # 2) Coordinate fallback
    if [[ ${LOCATOR_FALLBACK} -eq 1 ]]; then
        local coords cx cy
        if coords=$(tool map --find "${fallback_label}" --first 2>/dev/null) && [[ -n "${coords}" ]]; then
            cx=$(printf '%s' "${coords}" | jq -r '.match.center[0] // empty' 2>/dev/null) || cx=""
            cy=$(printf '%s' "${coords}" | jq -r '.match.center[1] // empty' 2>/dev/null) || cy=""
            if [[ -n "${cx}" && -n "${cy}" ]]; then
                tool click --x "${cx}" --y "${cy}" 2>&1 || true
                local state_upper
                state_upper=$(printf '%s' "${state}" | tr '[:lower:]' '[:upper:]')
                echo "  toggle: ${label} set to ${state_upper} via coordinates [${cx}, ${cy}]"
                tool audit --event "${audit_event}" \
                           --detail "coord click ok: [${cx},${cy}] (label=${fallback_label})" \
                           2>/dev/null || true
                return 0
            fi
        fi
    fi

    # 3) Nothing clicked - warn
    echo "  toggle warning: ${label} ${state}-button not found; continuing without click." >&2
    tool audit --event "${audit_event}_skipped" \
               --detail "locator '${locator}' matched 0 elements and coordinate fallback also failed" \
               2>/dev/null || true
    return 0
}

#######################################
# Ensure microphone is on.
#######################################
ensure_mic_on() {
    ensure_toggle_state on mic "${MIC_LOCATOR}" "Unmute mic" \
                         "${MIC_OFF_LOCATOR}" "Mute mic"
}

#######################################
# Ensure microphone is off.
#######################################
ensure_mic_off() {
    ensure_toggle_state off mic "${MIC_OFF_LOCATOR}" "Mute mic" \
                          "${MIC_LOCATOR}" "Unmute mic"
}

#######################################
# Ensure camera is on.
#######################################
ensure_camera_on() {
    ensure_toggle_state on camera "${CAMERA_LOCATOR}" "Turn camera on" \
                            "${CAMERA_OFF_LOCATOR}" "Turn camera off"
}

#######################################
# Ensure camera is off.
#######################################
ensure_camera_off() {
    ensure_toggle_state off camera "${CAMERA_OFF_LOCATOR}" "Turn camera off" \
                              "${CAMERA_LOCATOR}" "Turn camera on"
}

#######################################
# Print dry-run preview.
#######################################
print_dry_run_preview() {
    echo "[dry-run] Loaded ${CUE_COUNT} cues from ${SCRIPT_YAML}"
    if [[ ${LOG_ENABLED} -eq 1 ]]; then
        echo "[dry-run] Media-injection log will be written to: ${LOG_FILE}"
    else
        echo "[dry-run] Media-injection logging is disabled."
    fi
    if [[ ${MIC_PREFLIGHT} -eq 1 ]]; then
        echo "[dry-run] Pre-flight: mic → will click locator '${MIC_LOCATOR}' (fallback label 'Unmute mic')"
    else
        echo "[dry-run] Pre-flight: mic SKIPPED (--skip-mic-preflight)"
    fi
    if [[ ${CAMERA_PREFLIGHT} -eq 1 ]]; then
        echo "[dry-run] Pre-flight: camera → will click locator '${CAMERA_LOCATOR}' (fallback label 'Turn camera on')"
    else
        echo "[dry-run] Pre-flight: camera SKIPPED (--skip-camera-preflight)"
    fi
    if [[ ${KEEP_MIC_AFTER} -eq 1 ]]; then
        echo "[dry-run] Per-cue: mic OFF-after-text is DISABLED (--keep-mic-after)"
    fi
    if [[ ${KEEP_CAMERA_AFTER} -eq 1 ]]; then
        echo "[dry-run] Per-cue: camera OFF-after-video is DISABLED (--keep-camera-after)"
    fi
    if [[ ${LOCATOR_FALLBACK} -eq 0 ]]; then
        echo "[dry-run] Toggle clicks: coordinate fallback DISABLED (--no-locator-fallback)"
    fi

    echo "[dry-run] Timeline (no media will be injected):"
    echo "--------------------------------------------------------"

    local i=0
    local last_tfs=0
    local tfs type source toggle sample media_kind device before after sample_preview abs_source

    while IFS=$'\t' read -r tfs type source toggle; do
        [[ -z "${tfs}" ]] && continue
        [[ -z "${type}" ]] && continue
        [[ -z "${source}" ]] && continue
        ((i++))

        case "${type}" in
            TEXT) media_kind="audio" ;;
            VIDEO) media_kind="video" ;;
            *) media_kind="?" ;;
        esac

        if [[ "${type}" == "TEXT" ]]; then
            abs_source="${source}"
            case "${abs_source}" in
                /*) ;;
                *) abs_source="${SCRIPT_FILE_DIR}/${abs_source}" ;;
            esac
            if [[ -r "${abs_source}" ]]; then
                sample=$(pick_random_line "${abs_source}" 2>/dev/null || true)
            fi
        fi

        case "${toggle}" in
            skip)         before="none"; after="none" ;;
            enable_only)  before="on";   after="none" ;;
            *)
                case "${type}" in
                    TEXT)
                        before="on"
                        if [[ ${KEEP_MIC_AFTER} -eq 1 ]]; then after="none"; else after="off"; fi
                        ;;
                    VIDEO)
                        before="on"
                        if [[ ${KEEP_CAMERA_AFTER} -eq 1 ]]; then after="none"; else after="off"; fi
                        ;;
                    *) before="?"; after="?" ;;
                esac
                ;;
        esac

        case "${type}" in
            TEXT) device="mic" ;;
            VIDEO) device="camera" ;;
            *) device="?" ;;
        esac

        sample_preview="${sample}"
        if [[ ${#sample_preview} -gt 60 ]]; then
            sample_preview="${sample_preview:0:57}..."
        fi

        printf '  cue %02d  TFS=%2sm  type=%-5s  media=%-5s  toggle %-5s on %s, off %s  source=%s\n' \
            "${i}" "${tfs}" "${type}" "${media_kind}" "${device}" "${before}" "${after}" "${source}"
        if [[ -n "${sample_preview}" ]]; then
            printf '             sample: "%s"\n' "${sample_preview}"
        fi

        if [[ ${tfs} -gt ${last_tfs} ]] 2>/dev/null || [[ ${last_tfs} -eq 0 ]]; then
            last_tfs=${tfs}
        fi
    done <"${ENTRIES}"

    echo "--------------------------------------------------------"
    echo "[dry-run] Total runtime would be: ${last_tfs}m"
    exit 0
}

#######################################
# Run pre-flight checks.
#######################################
run_preflight() {
    if [[ ${MIC_PREFLIGHT} -eq 1 ]]; then
        ensure_mic_on
    else
        echo "  preflight: mic SKIPPED (--skip-mic-preflight)"
        tool audit --event preflight_mic_skipped \
                   --detail "skipped via --skip-mic-preflight" 2>/dev/null || true
    fi
    if [[ ${CAMERA_PREFLIGHT} -eq 1 ]]; then
        ensure_camera_on
    else
        echo "  preflight: camera SKIPPED (--skip-camera-preflight)"
        tool audit --event preflight_camera_skipped \
                   --detail "skipped via --skip-camera-preflight" 2>/dev/null || true
    fi
    echo "--------------------------------------------------------"
}

#######################################
# Determine toggle plan for a cue.
# Arguments:
#   cue index (0-based)
#   cue type (TEXT|VIDEO)
#   toggle override
# Outputs:
#   do_before (0|1)
#   after_action_cmd (function name or empty)
#######################################
determine_toggle_plan() {
    local cue_idx="$1"
    local type="$2"
    local toggle="$3"
    local do_before=0
    local after_action_cmd=""

    case "${toggle}" in
        skip)
            do_before=0
            after_action_cmd=""
            ;;
        enable_only)
            do_before=1
            after_action_cmd=""
            ;;
        *)
            do_before=1
            case "${type}" in
                TEXT)
                    if [[ ${KEEP_MIC_AFTER} -eq 1 ]]; then
                        after_action_cmd=""
                    else
                        after_action_cmd="ensure_mic_off"
                    fi
                    ;;
                VIDEO)
                    if [[ ${KEEP_CAMERA_AFTER} -eq 1 ]]; then
                        after_action_cmd=""
                    else
                        after_action_cmd="ensure_camera_off"
                    fi
                    ;;
                *)
                    after_action_cmd=""
                    ;;
            esac
            ;;
    esac

    echo "${do_before}|${after_action_cmd}"
}

#######################################
# Dispatch a cue based on type.
# Arguments:
#   cue index (0-based)
#   cue type (TEXT|VIDEO)
#   source path (relative from script.yaml)
# Outputs:
#   tool_cmd|tool_args|media_kind|preview (pipe-separated)
#######################################
dispatch_cue() {
    local cue_idx="$1"
    local type="$2"
    local source="$3"
    local abs_source tool_cmd tool_args media_kind preview

    abs_source="${source}"
    case "${abs_source}" in
        /*) ;;
        *) abs_source="${SCRIPT_FILE_DIR}/${abs_source}" ;;
    esac

    if [[ ! -r "${abs_source}" ]]; then
        echo "Error: cue $((cue_idx + 1)) source not readable at runtime: ${abs_source}" >&2
        exit 1
    fi

    case "${type}" in
        TEXT)
            local text
            text=$(pick_random_line "${abs_source}")
            if [[ -z "${text}" ]]; then
                echo "Error: cue $((cue_idx + 1)) picked an empty line from ${abs_source}" >&2
                exit 1
            fi
            tool_cmd="stream"
            tool_args=(--speak "${text}")
            media_kind="audio"
            preview="${text}"
            ;;
        VIDEO)
            local ext mime
            ext="${abs_source##*.}"
            case "${ext,,}" in
                mp4) mime="video/mp4" ;;
                webm) mime="video/webm" ;;
                *) mime="video/webm" ;;
            esac
            tool_cmd="video_stream"
            tool_args=(--inject-video "${abs_source}" --mime "${mime}")
            media_kind="video"
            preview="${abs_source}"
            ;;
        *)
            echo "Error: cue $((cue_idx + 1)) has unknown type '${type}'." >&2
            exit 1
            ;;
    esac

    echo "${tool_cmd}|${tool_args[*]@Q}|${media_kind}|${preview}"
}

#######################################
# Write injection log entries.
#######################################
write_injection_log() {
    [[ ${LOG_ENABLED} -eq 1 ]] || return 0
    [[ ${#PIDS[@]} -gt 0 ]] || return 0
    command -v jq >/dev/null 2>&1 || return 0

    local script_yaml_abs
    script_yaml_abs="$(cd "$(dirname "${SCRIPT_YAML}")" && pwd)/$(basename "${SCRIPT_YAML}")"

    local i
    for i in "${!RESULT_FILES[@]}"; do
        local rfile="${RESULT_FILES[i]}"
        local ts="${CUE_TS[i]}"
        local tfs_v="${CUE_TFS_ARR[i]}"
        local type_v="${CUE_TYPE_ARR[i]}"
        local source_v="${CUE_SOURCE_ARR[i]}"
        local text_v="${CUE_TEXT_ARR[i]}"
        local media_kind_v="${CUE_MEDIA_KIND_ARR[i]:-audio}"
        local tool_cmd_v="${CUE_TOOL_CMD_ARR[i]:-stream}"
        local toggle_plan_v="${CUE_TOGGLE_PLAN_ARR[i]:-}"
        local cue_idx=$((i + 1))

        local status="no_output"
        local audio_dur="" played_ms="" tool_dur="" senders="" err_msg=""

        if [[ -s "${rfile}" ]]; then
            if jq -e . >/dev/null 2>&1 <"${rfile}"; then
                status=$(jq -r '.status // "unknown"' "${rfile}")
                audio_dur=$(jq -r '.audio_duration_s // empty' "${rfile}")
                played_ms=$(jq -r '.played_ms // empty' "${rfile}")
                tool_dur=$(jq -r '.duration_s // empty' "${rfile}")
                senders=$(jq -r '.senders_replaced // empty' "${rfile}")
                err_msg=$(jq -r 'if .status == "ok" then empty
                                 elif .error then .error
                                 elif .js_error then .js_error
                                 else empty end' "${rfile}")
            else
                status="parse_error"
                err_msg="tool output was not valid JSON"
            fi
        fi

        if ! jq -c -n \
                --arg timestamp "${ts}" \
                --argjson tfs_minutes "${tfs_v}" \
                --argjson cue_index "${cue_idx}" \
                --arg type "${type_v}" \
                --arg media_kind "${media_kind_v}" \
                --arg tool_cmd "${tool_cmd_v}" \
                --arg source "${source_v}" \
                --arg toggle_plan "${toggle_plan_v}" \
                --arg text_preview "${text_v:0:80}" \
                --arg status "${status}" \
                --arg audio_duration_s "${audio_dur}" \
                --arg played_ms "${played_ms}" \
                --arg tool_duration_s "${tool_dur}" \
                --arg senders_replaced "${senders}" \
                --arg script_yaml "${script_yaml_abs}" \
                --arg error "${err_msg}" \
                '{
                    timestamp: $timestamp,
                    tfs_minutes: $tfs_minutes,
                    cue_index: $cue_index,
                    type: $type,
                    media_kind: $media_kind,
                    tool_cmd: $tool_cmd,
                    source: $source,
                    toggle_plan: (if $toggle_plan == "" then null else $toggle_plan end),
                    picked_text_preview: $text_preview,
                    status: $status,
                    audio_duration_s: ($audio_duration_s | try tonumber catch null),
                    played_ms: ($played_ms | try tonumber catch null),
                    tool_duration_s: ($tool_duration_s | try tonumber catch null),
                    senders_replaced: ($senders_replaced | try tonumber catch null),
                    script_yaml: $script_yaml,
                    error: (if $error == "" then null else $error end)
                }' >> "${LOG_FILE}" 2>/dev/null; then
            echo "Warning: failed to write log entry to ${LOG_FILE}" >&2
            LOG_ENABLED=0
            break
        fi
    done

    if [[ ${LOG_ENABLED} -eq 1 ]]; then
        echo "Media-injection log written: ${LOG_FILE} ($(wc -l <"${LOG_FILE}" | tr -d ' ') entries)"
    fi
}

#######################################
# Cleanup handler.
#######################################
cleanup() {
    local rc=$?
    for pid in "${PIDS[@]:-}"; do
        kill "${pid}" 2>/dev/null || true
    done
    for rf in "${RESULT_FILES[@]:-}"; do
        [[ -n "${rf}" ]] && rm -f "${rf}" 2>/dev/null || true
    done
    rm -f "${ENTRIES}"
    exit "${rc}"
}
trap cleanup INT TERM EXIT

#######################################
# Main entry point.
#######################################
main() {
    parse_args "$@"

    # Source env.bash for tool dispatcher
    # shellcheck disable=SC1091
    source "${SCRIPT_DIR}/env.bash"

    locate_script_file
    check_tool_available
    parse_script_yaml
    resolve_and_validate_sources
    setup_logging

    if [[ ${DRY_RUN} -eq 1 ]]; then
        print_dry_run_preview
    fi

    echo "Loaded ${CUE_COUNT} cues from ${SCRIPT_YAML}"
    echo "Starting timeline at $(date '+%Y-%m-%d %H:%M:%S')"
    if [[ ${LOG_ENABLED} -eq 1 ]]; then
        echo "Media-injection log: ${LOG_FILE}"
    fi
    echo "--------------------------------------------------------"

    run_preflight

    START_EPOCH=$(date +%s)
    local cue_index=0
    local last_tfs=0

    while IFS=$'\t' read -r tfs type source toggle <&3; do
        [[ -z "${tfs}" ]] && continue
        [[ -z "${type}" ]] && continue
        [[ -z "${source}" ]] && continue

        cue_index=$((cue_index + 1))

        local target_epoch=$((START_EPOCH + tfs * 60))
        local now_epoch
        now_epoch=$(date +%s)
        local wait_secs=$((target_epoch - now_epoch))

        if [[ ${wait_secs} -gt 0 ]]; then
            local mm=$((wait_secs / 60))
            local ss=$((wait_secs % 60))
            printf '  cue %02d (TFS=%sm, type=%s) — sleeping %dm%02ds until %s\n' \
                "${cue_index}" "${tfs}" "${type}" "${mm}" "${ss}" \
                "$(date -d "@${target_epoch}" '+%H:%M:%S')"
            sleep "${wait_secs}"
        else
            printf '  cue %02d (TFS=%sm, type=%s) — fired %ds late at %s\n' \
                "${cue_index}" "${tfs}" "${type}" "$((-wait_secs))" \
                "$(date '+%H:%M:%S')"
        fi

        # Determine toggle plan
        local toggle_plan
        toggle_plan=$(determine_toggle_plan $((cue_index - 1)) "${type}" "${toggle}")
        local do_before
        do_before=$(echo "${toggle_plan}" | cut -d'|' -f1)
        local after_action_cmd
        after_action_cmd=$(echo "${toggle_plan}" | cut -d'|' -f2)

        # Before action
        if [[ ${do_before} -eq 1 ]]; then
            case "${type}" in
                TEXT) ensure_mic_on ;;
                VIDEO) ensure_camera_on ;;
            esac
        fi

        # Dispatch cue
        local dispatch_result
        dispatch_result=$(dispatch_cue $((cue_index - 1)) "${type}" "${source}")
        local tool_cmd tool_args media_kind preview
        tool_cmd=$(echo "${dispatch_result}" | cut -d'|' -f1)
        tool_args=$(echo "${dispatch_result}" | cut -d'|' -f2)
        media_kind=$(echo "${dispatch_result}" | cut -d'|' -f3)
        preview=$(echo "${dispatch_result}" | cut -d'|' -f4)

        if [[ ${#preview} -gt 80 ]]; then
            preview="${preview:0:77}..."
        fi

        echo "  cue ${cue_index} (TFS=${tfs}m, type=${type}, media=${media_kind}) → tool ${tool_cmd} (${preview})"

        local inject_ts
        inject_ts=$(date -u +%Y-%m-%dT%H:%M:%S.%3NZ)
        local result_file
        result_file=$(mktemp -t run_script.XXXXXX.json)

        # shellcheck disable=SC2086
        tool "${tool_cmd}" ${tool_args} >"${result_file}" 2>&1 &
        local inject_pid=$!

        PIDS+=("${inject_pid}")
        RESULT_FILES+=("${result_file}")
        CUE_TS+=("${inject_ts}")
        CUE_TFS_ARR+=("${tfs}")
        CUE_TYPE_ARR+=("${type}")
        CUE_SOURCE_ARR+=("${source}")
        CUE_TEXT_ARR+=("${preview}")
        CUE_MEDIA_KIND_ARR+=("${media_kind}")
        CUE_TOOL_CMD_ARR+=("${tool_cmd}")
        CUE_TOGGLE_PLAN_ARR+=("${toggle}")

        # After action waiter
        if [[ -n "${after_action_cmd}" ]]; then
            (
                wait "${inject_pid}" 2>/dev/null || true
                "${after_action_cmd}"
            ) &
            local waiter_pid=$!
            PIDS+=("${waiter_pid}")
        fi

        last_tfs=${tfs}
    done 3<"${ENTRIES}"

    # Wait for trailing jobs
    if [[ ${#PIDS[@]} -gt 0 ]]; then
        echo "--------------------------------------------------------"
        echo "All ${CUE_COUNT} cues fired. Waiting for trailing injection + toggle jobs..."
        for pid in "${PIDS[@]}"; do
            wait "${pid}" 2>/dev/null || true
        done
    fi

    write_injection_log

    local end_epoch duration
    end_epoch=$(date +%s)
    duration=$((end_epoch - START_EPOCH))
    echo "Done. Total runtime: $((duration / 60))m$((duration % 60))s"
}

main "$@"