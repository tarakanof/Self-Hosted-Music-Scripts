#!/bin/bash
# music-pipeline.sh — Automated torrent post-processing for Unraid.
# Flow: Transmission finished → classify → Music via Beets (FLAC→ALAC + tag + art),
# Video auto-moved to Media/{Movies,Series,Anime}, unmatched music → review quarantine.
# beets is pointed at the release Lidarr grabbed when it can be identified;
# imports that hit MusicBrainz errors wait in PIPELINE_RETRY_DIR and are retried
# hourly, and review items are re-tried on a schedule (or with --retry-review).
#
# Runs hourly from /etc/cron.d/root via /boot/config/plugins/dynamix/music-pipeline.cron

set -uo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
# shellcheck disable=SC1091
. "$SCRIPT_DIR/lib/config.sh"

# --- Configuration ---
LOG="${LOG:-$PIPELINE_LOG}"
LOCKFILE="${LOCKFILE:-$PIPELINE_LOCKFILE}"
DRY_RUN="${DRY_RUN:-0}"    # DRY_RUN=1 logs actions without performing them
FORCE_REVIEW_RETRY=0       # --retry-review: retry review items now, not on schedule
case "${1:-}" in
    --retry-review) FORCE_REVIEW_RETRY=1 ;;
    "") ;;
    *) echo "usage: $0 [--retry-review]" >&2; exit 2 ;;
esac

# --- Helpers ---
log() {
    printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >> "$LOG"
}

rotate_log() {
    if [ -f "$LOG" ] && [ "$(stat -c%s "$LOG")" -gt 10485760 ]; then
        mv -f "$LOG" "$LOG.1"
    fi
}

ntfy() {
    local title="$1" body="$2" prio="${3:-default}" tags="${4:-musical_note}"
    local token=""
    [ -r "$NTFY_TOKEN_FILE" ] && token=$(head -1 "$NTFY_TOKEN_FILE")
    curl -s -m 5 \
        ${token:+-H "Authorization: Bearer $token"} \
        -H "Title: $title" \
        -H "Priority: $prio" \
        -H "Tags: $tags" \
        --data-binary "$body" \
        "$NTFY_URL" >/dev/null 2>&1 || log "ntfy send failed: $title"
}

lidarr_notify_artist() {
    # Best-effort: look up artistId by exact name, fire RefreshArtist.
    # Never fails the pipeline — logs and returns on any error.
    local artist="$1"
    [ -z "$artist" ] && return 0
    [ ! -r "$LIDARR_KEY_FILE" ] && { log "lidarr: key file unreadable, skip notify for $artist"; return 0; }
    local key
    key=$(head -1 "$LIDARR_KEY_FILE")
    [ -z "$key" ] && { log "lidarr: empty key, skip notify for $artist"; return 0; }

    local artists_json
    artists_json=$(curl -s -m 10 -H "X-Api-Key: $key" "$LIDARR_URL/api/v1/artist" 2>/dev/null)
    if [ -z "$artists_json" ]; then
        log "lidarr: artist list fetch failed for '$artist'"
        return 0
    fi

    local aid
    aid=$(printf '%s' "$artists_json" | jq -r --arg name "$artist" '.[] | select(.artistName == $name) | .id' 2>/dev/null | head -1)
    if [ -z "$aid" ]; then
        log "lidarr: artist '$artist' not found in Lidarr catalog"
        return 0
    fi

    local resp
    resp=$(curl -s -m 10 -X POST \
        -H "X-Api-Key: $key" \
        -H "Content-Type: application/json" \
        -d "{\"name\":\"RefreshArtist\",\"artistId\":$aid}" \
        "$LIDARR_URL/api/v1/command" 2>/dev/null)
    if printf '%s' "$resp" | jq -e '.id' >/dev/null 2>&1; then
        log "lidarr: RefreshArtist queued for '$artist' (artistId=$aid)"
    else
        log "lidarr: RefreshArtist failed for '$artist' (artistId=$aid): $resp"
    fi
}

tr_field() {
    # $1 = full -i output, $2 = field name (e.g. "Name")
    printf '%s\n' "$1" | sed -n "s/^  $2: //p" | head -1
}

ensure_beets_running() {
    if ! docker ps --format '{{.Names}}' | grep -q "^${BEETS_CONTAINER}$"; then
        log "Starting $BEETS_CONTAINER container..."
        docker start "$BEETS_CONTAINER" >/dev/null 2>&1 || {
            log "FATAL: failed to start $BEETS_CONTAINER container"
            ntfy "Pipeline error" "Failed to start $BEETS_CONTAINER container" high "x,musical_note"
            exit 1
        }
        sleep 4
    fi
}

# Count audio files under a directory, recursively. Mirrors how MUSIC_COUNT is
# computed for the download side so the two are directly comparable.
album_audio_count() {
    find "$1" -type f 2>/dev/null | grep -ciE "$MUSIC_RE"
}

get_tr_password() {
    if [ -n "$TRANSMISSION_RPC_PASSWORD_FILE" ] && [ -r "$TRANSMISSION_RPC_PASSWORD_FILE" ]; then
        head -1 "$TRANSMISSION_RPC_PASSWORD_FILE"
        return
    fi
    if [ -n "$TRANSMISSION_RPC_PASSWORD" ]; then
        printf '%s\n' "$TRANSMISSION_RPC_PASSWORD"
        return
    fi
    docker inspect "$TRANSMISSION_CONTAINER" --format '{{range .Config.Env}}{{println .}}{{end}}' 2>/dev/null \
        | sed -n "s/^${TRANSMISSION_PASSWORD_ENV}=//p" | head -1
}

# Beets output that means MusicBrainz itself failed (503s, timeouts, refused
# connections) rather than "no good match". Such imports are retried later.
MB_ERROR_RE="Error searching MusicBrainz|Error in .MusicBrainz|host='musicbrainz\.org'"

# Find the Lidarr album behind a download and set LIDARR_ARTIST, LIDARR_ALBUM
# and LIDARR_IDS (MusicBrainz release IDs: Lidarr's monitored release first,
# then other releases with the same track count). Matches by torrent hash in
# Lidarr's grab history, then by Lidarr's title parser. Best-effort: on any
# failure all three stay empty and beets searches on its own.
# LIDARR_ARTIST_DIR is the artist folder name Lidarr uses under
# LIDARR_MUSIC_ROOT and LIDARR_RGID its MusicBrainz release group; both are
# used to catch imports that split an artist folder.
lidarr_lookup_release() {
    local hash="$1" title="$2" tracks="$3" key album_id="" album_json
    LIDARR_ARTIST=""
    LIDARR_ALBUM=""
    LIDARR_ARTIST_DIR=""
    LIDARR_RGID=""
    LIDARR_IDS=()
    [ -r "$LIDARR_KEY_FILE" ] || return 0
    key=$(head -1 "$LIDARR_KEY_FILE")
    [ -n "$key" ] || return 0
    if [ -n "$hash" ]; then
        album_id=$(curl -s -m 10 -G -H "X-Api-Key: $key" \
            --data-urlencode "downloadId=${hash^^}" --data-urlencode "eventType=1" \
            --data-urlencode "pageSize=1" "$LIDARR_URL/api/v1/history" 2>/dev/null \
            | jq -r '.records[0].albumId // empty' 2>/dev/null)
    fi
    if ! [[ "$album_id" =~ ^[1-9][0-9]*$ ]] && [ -n "$title" ]; then
        album_id=$(curl -s -m 10 -G -H "X-Api-Key: $key" --data-urlencode "title=$title" \
            "$LIDARR_URL/api/v1/parse" 2>/dev/null \
            | jq -r '.albums[0].id // empty' 2>/dev/null)
    fi
    [[ "$album_id" =~ ^[1-9][0-9]*$ ]] || return 0
    album_json=$(curl -s -m 10 -H "X-Api-Key: $key" "$LIDARR_URL/api/v1/album/$album_id" 2>/dev/null)
    mapfile -t LIDARR_IDS < <(printf '%s' "$album_json" | jq -r \
        --argjson n "${tracks:-0}" --argjson max "$LIDARR_ID_MAX_CANDIDATES" '
        [(.releases[]? | select(.monitored)),
         (.releases[]? | select((.monitored | not) and .trackCount == $n))]
        | map(.foreignReleaseId)
        | reduce .[] as $id ([]; if any(.[]; . == $id) then . else . + [$id] end)
        | .[:$max] | .[]' 2>/dev/null \
        | grep -E '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$')
    [ "${#LIDARR_IDS[@]}" -gt 0 ] || return 0
    LIDARR_ARTIST=$(printf '%s' "$album_json" | jq -r '.artist.artistName // empty' 2>/dev/null)
    LIDARR_ALBUM=$(printf '%s' "$album_json" | jq -r '.title // empty' 2>/dev/null)
    LIDARR_RGID=$(printf '%s' "$album_json" | jq -r '.foreignAlbumId // empty' 2>/dev/null)
    local artist_path
    artist_path=$(printf '%s' "$album_json" | jq -r '.artist.path // empty' 2>/dev/null)
    artist_path="${artist_path%/}"
    if [ "${artist_path%/*}" = "${LIDARR_MUSIC_ROOT%/}" ] && [ -n "${artist_path##*/}" ]; then
        LIDARR_ARTIST_DIR="${artist_path##*/}"
    fi
}

# Run one quiet beets import of a container path; sets BEETS_OUT and BEETS_RC.
# Extra arguments are MusicBrainz release IDs: beets then only considers those
# releases and accepts a match at BEETS_LIDARR_ID_THRESH instead of the
# stricter global threshold, because Lidarr has already identified the album.
run_beets_import() {
    local path="$1"
    shift
    BEETS_OUT=$(docker exec -i -u "$BEETS_USER" "$BEETS_CONTAINER" bash -s \
        "$BEETS_IMPORT_TIMEOUT" "$path" "$BEETS_LIDARR_ID_THRESH" "$@" <<'IMPORT_SH'
timeout_s="$1"; path="$2"; thresh="$3"; shift 3
if [ "$#" -eq 0 ]; then
    timeout "$timeout_s" beet import -q -I -R "$path" 2>&1 </dev/null
    exit $?
fi
overlay=$(mktemp /tmp/pipeline-beets-XXXXXX.yaml) || exit 1
printf 'match:\n  strong_rec_thresh: %s\n' "$thresh" > "$overlay"
args=()
for id in "$@"; do args+=(--search-id "$id"); done
timeout "$timeout_s" beet -c "$overlay" import -q -I -R "${args[@]}" "$path" 2>&1 </dev/null
rc=$?
rm -f "$overlay"
exit $rc
IMPORT_SH
    )
    BEETS_RC=$?
    log "beets output (rc=$BEETS_RC${1:+, search-id x$#}): $BEETS_OUT"
    if [ "$BEETS_RC" -eq 124 ]; then
        log "WARN: beets import timed out after ${BEETS_IMPORT_TIMEOUT}s: $path"
    elif [ "$BEETS_RC" -ne 0 ]; then
        log "WARN: beets import exited with rc=$BEETS_RC: $path"
    fi
}

# Move a folder to review with a reason. The torrent hash is kept so a later
# review retry can still ask Lidarr which release it is.
send_to_review() {
    local src="$1" reason="$2" hash="$3" dest
    mkdir -p "$REVIEW_DIR"
    printf '%s\n' "$reason" > "$src/.review-reason" 2>/dev/null || true
    [ -n "$hash" ] && printf '%s\n' "$hash" > "$src/.pipeline-hash" 2>/dev/null
    rm -f "$src/.pipeline-attempts"
    dest="$REVIEW_DIR/${src##*/}"
    [ -e "$dest" ] && dest="$dest.$(date +%Y%m%d%H%M%S)"
    if mv -f "$src" "$dest" 2>/dev/null; then
        REVIEWED=$((REVIEWED + 1))
    else
        log "ERROR: could not move $src to review"
        FAILED=$((FAILED + 1))
    fi
}

# Park a folder in the retry dir (unless it is already there) and record the
# attempt count; the next runs pick it up again.
defer_to_retry() {
    local src="$1" hash="$2" attempts="$3" dest
    dest="$PIPELINE_RETRY_DIR/${src##*/}"
    if [ "${src%/*}" != "$PIPELINE_RETRY_DIR" ]; then
        mkdir -p "$PIPELINE_RETRY_DIR"
        [ -e "$dest" ] && dest="$dest.$(date +%Y%m%d%H%M%S)"
        if ! mv -f "$src" "$dest" 2>/dev/null; then
            log "ERROR: could not move $src to retry dir — sending to review"
            send_to_review "$src" "beets import failed on MusicBrainz errors" "$hash"
            return
        fi
    fi
    [ -n "$hash" ] && printf '%s\n' "$hash" > "$dest/.pipeline-hash" 2>/dev/null
    printf '%s\n' "$attempts" > "$dest/.pipeline-attempts"
    RETRY_SKIP_THIS_RUN["${dest##*/}"]=1
    DEFERRED=$((DEFERRED + 1))
}

beet_exec() {
    docker exec -u "$BEETS_USER" "$BEETS_CONTAINER" beet "$@" 2>/dev/null
}

# Highest beets album id; albums above it after an import are the new ones.
beets_max_album_id() {
    beet_exec ls -a -f '$id' | sort -n | tail -1
}

# Track count and best quality (bitdepth * 10^6 + samplerate) of one album.
beets_album_shape() {
    beet_exec ls -f '$bitdepth $samplerate' "album_id::^$1\$" \
        | awk '{ n++; q = $1 * 1000000 + $2; if (q > best) best = q } END { printf "%d %d\n", n, best }'
}

# True when every track of a beets album exists on disk.
beets_album_files_present() {
    local p missing=0 any=0
    while IFS= read -r p; do
        any=1
        [ -f "$(container_music_to_host_path "$p")" ] || { missing=1; break; }
    done < <(beet_exec ls -f '$path' "album_id::^$1\$")
    [ "$any" -eq 1 ] && [ "$missing" -eq 0 ]
}

# If a new album landed in a different artist folder than the one Lidarr uses
# for that artist (MusicBrainz credits like "X & Y", or a native-script name),
# retag it with the albumartist the albums already in Lidarr's folder use, so
# beets moves it there. Only when beets matched the same release group Lidarr
# grabbed, Lidarr's folder already holds beets albums, and original_year is
# set (the path template drops the year suffix otherwise).
fix_split_artist() {
    local id="$1" row aa year rgid path artist_dir canonical
    [ "$PIPELINE_FIX_SPLIT_ARTIST" = "1" ] || return 0
    [ -n "$LIDARR_ARTIST_DIR" ] && [ -n "$LIDARR_RGID" ] || return 0
    row=$(beet_exec ls -a -f $'$albumartist\t$original_year\t$mb_releasegroupid\t$path' "id:$id")
    IFS=$'\t' read -r aa year rgid path <<< "$row"
    [ "$rgid" = "$LIDARR_RGID" ] || return 0
    case "$path" in "${CONTAINER_MUSIC_ROOT%/}"/*/*) ;; *) return 0 ;; esac
    artist_dir="${path#"${CONTAINER_MUSIC_ROOT%/}"/}"
    artist_dir="${artist_dir%%/*}"
    [ "$artist_dir" = "$LIDARR_ARTIST_DIR" ] && return 0
    case "$artist_dir" in Compilations|Soundtracks|Non-Album) return 0 ;; esac
    canonical=$(beet_exec ls -a -f '$albumartist' "path:${CONTAINER_MUSIC_ROOT%/}/$LIDARR_ARTIST_DIR" \
        | sort | uniq -c | sort -rn | head -1 | sed -E 's/^ *[0-9]+ //')
    if [ -z "$canonical" ]; then
        log "split artist: '$aa' (id:$id) is not in Lidarr's folder '$LIDARR_ARTIST_DIR', which has no beets albums — left as is"
        return 0
    fi
    # beet modify expands $ and % as template syntax; leave such names alone.
    case "$canonical" in
        *'$'*|*%*)
            log "split artist: '$canonical' has template characters — not retagging id:$id"
            return 0 ;;
    esac
    if ! [[ "$year" =~ ^[1-9][0-9]{3}$ ]]; then
        log "split artist: id:$id has no original_year — not retagging '$aa' → '$canonical'"
        return 0
    fi
    if beet_exec modify -a -y "id:$id" "albumartist=$canonical" "original_year=$year" >/dev/null; then
        log "split artist: id:$id albumartist '$aa' → '$canonical' (moved into $LIDARR_ARTIST_DIR/)"
    else
        log "WARN: split artist: retag of id:$id to '$canonical' failed"
    fi
}

# Track titles of one album, normalized (lowercase, letters/digits only; any
# script, so cron must run with a UTF-8 locale, which lib/config.sh sets).
beets_album_titles() {
    beet_exec ls -f '$title' "album_id::^$1\$" \
        | awk '{ s = tolower($0); gsub(/[^[:alnum:]]/, "", s); if (s != "") print s }' | sort -u
}

# Percentage of album $1's track titles that also appear on album $2.
beets_title_overlap() {
    local new old total common
    new=$(beets_album_titles "$1")
    old=$(beets_album_titles "$2")
    total=$(grep -c . <<< "$new")
    [ "$total" -gt 0 ] || { echo 0; return; }
    common=$(comm -12 <(printf '%s\n' "$new") <(printf '%s\n' "$old") | grep -c .)
    echo $((common * 100 / total))
}

# If another beets album has the same MusicBrainz release group and nearly
# the same track titles, the import was a second copy whose album title
# differed (beets' own check needs an exact title match). A release group also
# holds remix albums, separate discs and anniversary editions, hence the title
# check. Keep the new copy when it has more tracks or better quality, and say
# so; otherwise remove it, but only if the old one is complete on disk.
# Returns 1 when the new album was removed.
check_release_group_duplicate() {
    local id="$1" rgid other best="" best_pct=-1 pct new_n new_q old_n old_q
    [ "$PIPELINE_RG_DUPLICATES" = "remove" ] || [ "$PIPELINE_RG_DUPLICATES" = "keep" ] || return 0
    rgid=$(beet_exec ls -a -f '$mb_releasegroupid' "id:$id")
    [[ "$rgid" =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ ]] || return 0
    while IFS= read -r other; do
        [[ "$other" =~ ^[0-9]+$ ]] && [ "$other" != "$id" ] || continue
        pct=$(beets_title_overlap "$id" "$other")
        [ "$pct" -gt "$best_pct" ] && { best="$other"; best_pct="$pct"; }
    done < <(beet_exec ls -a -f '$id' "mb_releasegroupid:$rgid")
    [ -n "$best" ] || return 0
    if [ "$best_pct" -lt "$PIPELINE_RG_DUP_MIN_OVERLAP" ]; then
        log "release-group match: id:$id shares a release group with id:$best but only $best_pct% of its track titles — kept (different edition)"
        return 0
    fi
    read -r new_n new_q <<< "$(beets_album_shape "$id")"
    read -r old_n old_q <<< "$(beets_album_shape "$best")"
    if [ "$new_n" -gt "$old_n" ] || [ "$new_q" -gt "$old_q" ]; then
        log "release-group match: id:$id ($new_n tracks) vs existing id:$best ($old_n tracks, $best_pct% same titles) — kept both, new copy is bigger or better"
        ntfy "Possible upgrade" "$NAME: beets album id:$id vs existing id:$best — both kept" default "mag,musical_note"
        return 0
    fi
    if [ "$PIPELINE_RG_DUPLICATES" != "remove" ]; then
        log "release-group duplicate: id:$id duplicates id:$best ($best_pct% same titles) — kept (PIPELINE_RG_DUPLICATES=keep)"
        ntfy "Duplicate imported" "$NAME: beets album id:$id duplicates id:$best" default "recycle,musical_note"
        return 0
    fi
    if ! beets_album_files_present "$best"; then
        log "release-group duplicate: id:$id duplicates id:$best, but id:$best has files missing — kept both"
        ntfy "Duplicate imported" "$NAME: id:$id duplicates id:$best (old copy has missing files)" default "warning,musical_note"
        return 0
    fi
    if beet_exec remove -a -d -f "id:$id" >/dev/null; then
        log "release-group duplicate: removed new id:$id ($new_n tracks), library already has id:$best ($old_n tracks, $best_pct% same titles)"
        return 1
    fi
    log "WARN: could not remove duplicate album id:$id"
    return 0
}

# Convert, sanitize and import one music folder, then route it: imported or
# duplicate (source removed), deferred to the retry dir (MusicBrainz errors),
# or review. $1 host folder under HOST_COMPLETE, $2 name (for logs and the
# Lidarr title lookup), $3 torrent hash or "", $4 audio file count, $5 artist
# hint for the Lidarr refresh.
import_music() {
    local SRC="$1" NAME="$2" HASH="$3" MUSIC_COUNT="$4" ARTIST_HINT="$5"
    local REL="${SRC#"$HOST_COMPLETE"/}"
    local CONT_PATH="$CONTAINER_DOWNLOADS_ROOT/$REL"
    local CONV_OUT CONV_RC SANITIZE_OUT SANITIZE_RC ALL_OUT
    local audio_left is_duplicate attempts artist before_max kept new_id

    # Pre-convert FLAC → ALAC (all-or-nothing)
    CONV_OUT=$(docker exec -i -u "$BEETS_USER" "$BEETS_CONTAINER" bash -s "$REL" "$CONTAINER_DOWNLOADS_ROOT" <<'CONVERT_SH'
set -uo pipefail
NAME="$1"
DOWNLOADS_ROOT="$2"
SRCDIR="$DOWNLOADS_ROOT/$NAME"
FAIL=0
CONVERTED=0
while IFS= read -r -d '' f; do
    tmp="${f%.flac}.m4a.tmp"
    out="${f%.flac}.m4a"
    if ffmpeg -nostdin -hide_banner -loglevel error -i "$f" -c:a alac -vn -f ipod "$tmp" </dev/null; then
        codec=$(ffprobe -v error -select_streams a:0 -show_entries stream=codec_name -of default=nw=1:nk=1 "$tmp" 2>/dev/null)
        if [ "$codec" = "alac" ]; then
            mv -f "$tmp" "$out"
            rm -f "$f"
            CONVERTED=$((CONVERTED + 1))
        else
            rm -f "$tmp"
            echo "VERIFY_FAIL: $f" >&2
            FAIL=1
        fi
    else
        rm -f "$tmp"
        echo "CONVERT_FAIL: $f" >&2
        FAIL=1
    fi
done < <(find "$SRCDIR" -type f -iname '*.flac' -print0)
echo "CONVERTED=$CONVERTED"
exit $FAIL
CONVERT_SH
    )
    CONV_RC=$?

    if [ $CONV_RC -ne 0 ]; then
        log "FLAC conversion failed for $NAME: $CONV_OUT"
        send_to_review "$SRC" "FLAC conversion failed" "$HASH"
        ntfy "Review needed" "${NAME}: FLAC conversion failed" default "warning,musical_note"
        return
    fi

    log "pre-conversion OK: $CONV_OUT"

    # Pre-sanitize m4a chapter atoms. Mac/Quicktime-ripped ALAC sometimes
    # has malformed `chpl` atoms that make mutagen (beets' metadata lib)
    # mark the file as "unreadable" — beets silently skips it and the
    # import sees a partial album. Lossless remux with ffmpeg fixes it.
    # See CLAUDE.md § "unreadable file ... MP4 chapter atoms".
    SANITIZE_OUT=$(docker exec -i -u "$BEETS_USER" "$BEETS_CONTAINER" bash -s "$REL" "$CONTAINER_DOWNLOADS_ROOT" <<'SANITIZE_SH'
set -uo pipefail
NAME="$1"
DOWNLOADS_ROOT="$2"
SRCDIR="$DOWNLOADS_ROOT/$NAME"
FIXED=0
FAILED=0
while IFS= read -r -d '' f; do
    if python3 -c "from mutagen import File; File(\"$f\")" 2>/dev/null; then
        continue  # readable; leave alone
    fi
    tmp="${f%.m4a}.sanitize.m4a"
    if ffmpeg -nostdin -hide_banner -loglevel error -i "$f" -map_chapters -1 -c copy -f ipod "$tmp" </dev/null; then
        mv -f "$tmp" "$f"
        FIXED=$((FIXED + 1))
    else
        rm -f "$tmp"
        FAILED=$((FAILED + 1))
        echo "SANITIZE_FAIL: $f" >&2
    fi
done < <(find "$SRCDIR" -type f -iname '*.m4a' -print0)
echo "FIXED=$FIXED FAILED=$FAILED"
SANITIZE_SH
    )
    SANITIZE_RC=$?
    if [ "$SANITIZE_RC" -ne 0 ]; then
        log "WARN: m4a sanitize had failures for $NAME: $SANITIZE_OUT"
    elif [ -n "$SANITIZE_OUT" ] && ! [[ "$SANITIZE_OUT" =~ ^FIXED=0[[:space:]]FAILED=0$ ]]; then
        log "m4a sanitize: $SANITIZE_OUT"
    fi

    # Import with beets. First against the release(s) Lidarr grabbed, if
    # known; if that leaves audio behind, fall back to beets' own search.
    ALL_OUT=""
    before_max=$(beets_max_album_id)
    lidarr_lookup_release "$HASH" "$NAME" "$MUSIC_COUNT"
    if [ "${#LIDARR_IDS[@]}" -gt 0 ]; then
        log "lidarr: $NAME is '$LIDARR_ARTIST - $LIDARR_ALBUM' (${#LIDARR_IDS[@]} release id(s))"
        run_beets_import "$CONT_PATH" "${LIDARR_IDS[@]}"
        ALL_OUT="$BEETS_OUT"
    fi
    audio_left=$(album_audio_count "$SRC")
    if [ "$audio_left" -gt 0 ] && ! grep -q "already in the library" <<< "$ALL_OUT"; then
        run_beets_import "$CONT_PATH"
        ALL_OUT="$ALL_OUT"$'\n'"$BEETS_OUT"
        audio_left=$(album_audio_count "$SRC")
    fi

    is_duplicate=0
    if grep -q "already in the library" <<< "$ALL_OUT"; then
        is_duplicate=1
    fi

    if [ "$audio_left" -eq 0 ]; then
        # Success — clean up remaining non-audio files
        log "beets import successful: $NAME"
        rm -rf "$SRC"
        # Post-import checks on the album(s) this import created. Skipped if
        # the pre-import max id is unknown: "id:1.." would select everything.
        kept=1
        if [[ "$before_max" =~ ^[0-9]+$ ]]; then
            while IFS= read -r new_id; do
                [[ "$new_id" =~ ^[0-9]+$ ]] && [ "$new_id" -gt "$before_max" ] || continue
                if check_release_group_duplicate "$new_id"; then
                    fix_split_artist "$new_id"
                else
                    kept=0
                fi
            done < <(beet_exec ls -a -f '$id' "id:$((before_max + 1)).." | sort -n)
        else
            log "WARN: could not read beets max album id — post-import checks skipped for $NAME"
        fi
        if [ "$kept" -eq 1 ]; then
            IMPORTED=$((IMPORTED + 1))
            ntfy "Imported" "${NAME}" low "white_check_mark,musical_note"
            artist="${LIDARR_ARTIST:-$ARTIST_HINT}"
            [ -n "$artist" ] && LIDARR_NOTIFY_ARTISTS["$artist"]=1
        else
            DUPLICATES=$((DUPLICATES + 1))
            ntfy "Duplicate skipped" "${NAME} (same release group already in library)" low "recycle,musical_note"
        fi
    elif [ "$is_duplicate" -eq 1 ]; then
        # Beets says it's already in the library — delete source, don't review
        log "duplicate (already in library): $NAME — deleting source"
        rm -rf "$SRC"
        DUPLICATES=$((DUPLICATES + 1))
        ntfy "Duplicate skipped" "${NAME}" low "recycle,musical_note"
    elif grep -qE "$MB_ERROR_RE" <<< "$ALL_OUT"; then
        # MusicBrainz was failing, so "skipped" says nothing about the match.
        attempts=$(head -1 "$SRC/.pipeline-attempts" 2>/dev/null)
        [[ "$attempts" =~ ^[0-9]+$ ]] || attempts=0
        attempts=$((attempts + 1))
        if [ "$attempts" -lt "$PIPELINE_MB_RETRY_MAX" ]; then
            log "MusicBrainz errors during import of $NAME — retry $attempts/$PIPELINE_MB_RETRY_MAX next run"
            defer_to_retry "$SRC" "$HASH" "$attempts"
        else
            log "beets skipped/failed after $attempts tries with MusicBrainz errors ($audio_left audio files remain): $NAME"
            send_to_review "$SRC" "beets import skipped or failed (MusicBrainz errors on $attempts tries)" "$HASH"
            ntfy "Review needed" "${NAME}: MusicBrainz kept failing" default "warning,musical_note"
        fi
    else
        # Skipped or failed — move to review
        log "beets skipped/failed ($audio_left audio files remain): $NAME"
        send_to_review "$SRC" "beets import skipped or failed (no strong MB match)" "$HASH"
        ntfy "Review needed" "${NAME}: no strong MusicBrainz match" default "warning,musical_note"
    fi
}

# Every PIPELINE_REVIEW_RETRY_DAYS days (or with --retry-review), move review
# folders the importer put there back into the retry dir for another attempt.
# Skips folders without a .review-reason (human-placed or upgrade candidates),
# with a .no-retry marker, or already tried PIPELINE_REVIEW_RETRY_MAX times.
queue_review_retries() {
    local d n dest queued=0
    if [ "$FORCE_REVIEW_RETRY" -ne 1 ] && [ -f "$PIPELINE_REVIEW_RETRY_STAMP" ] \
        && [ -z "$(find "$PIPELINE_REVIEW_RETRY_STAMP" -mtime +"$((PIPELINE_REVIEW_RETRY_DAYS - 1))" 2>/dev/null)" ]; then
        return 0
    fi
    [ -d "$REVIEW_DIR" ] || return 0
    for d in "$REVIEW_DIR"/*/; do
        d="${d%/}"
        [ -f "$d/.review-reason" ] || continue
        [ -e "$d/.no-retry" ] && continue
        n=$(head -1 "$d/.review-retries" 2>/dev/null)
        [[ "$n" =~ ^[0-9]+$ ]] || n=0
        [ "$n" -ge "$PIPELINE_REVIEW_RETRY_MAX" ] && continue
        [ "$(album_audio_count "$d")" -gt 0 ] || continue
        if [ "$DRY_RUN" = "1" ]; then
            log "  DRY_RUN: would retry review item ${d##*/}"
            continue
        fi
        mkdir -p "$PIPELINE_RETRY_DIR"
        dest="$PIPELINE_RETRY_DIR/${d##*/}"
        [ -e "$dest" ] && continue
        printf '%s\n' "$((n + 1))" > "$d/.review-retries"
        if mv -f "$d" "$dest" 2>/dev/null; then
            log "review retry $((n + 1))/$PIPELINE_REVIEW_RETRY_MAX queued: ${d##*/}"
            queued=$((queued + 1))
        else
            log "ERROR: could not move review item ${d##*/} to retry dir"
        fi
    done
    [ "$DRY_RUN" = "1" ] || { mkdir -p "$(dirname "$PIPELINE_REVIEW_RETRY_STAMP")"; touch "$PIPELINE_REVIEW_RETRY_STAMP"; }
    log "review retry: queued $queued item(s)"
}

# Re-import everything waiting in the retry dir, except folders parked there
# during this same run.
process_retry_dir() {
    local d base count hash
    [ -d "$PIPELINE_RETRY_DIR" ] || return 0
    for d in "$PIPELINE_RETRY_DIR"/*/; do
        [ -d "$d" ] || continue
        d="${d%/}"
        base="${d##*/}"
        [ -n "${RETRY_SKIP_THIS_RUN[$base]:-}" ] && continue
        count=$(album_audio_count "$d")
        if [ "$count" -eq 0 ]; then
            log "retry: no audio files left in $base — moving to review"
            [ "$DRY_RUN" = "1" ] || send_to_review "$d" "retry folder had no audio files" ""
            continue
        fi
        hash=$(head -1 "$d/.pipeline-hash" 2>/dev/null)
        log "retrying: $base ($count audio files)"
        if [ "$DRY_RUN" = "1" ]; then
            log "  DRY_RUN: would import $d"
            continue
        fi
        import_music "$d" "$base" "$hash" "$count" ""
    done
}

# --- Single-instance lock ---
exec 200>"$LOCKFILE"
flock -n 200 || exit 0

rotate_log
log "=== pipeline run start ==="

ensure_beets_running

TR_PASS=$(get_tr_password)
if [ -z "$TR_PASS" ]; then
    log "FATAL: could not retrieve Transmission password"
    ntfy "Pipeline error" "Could not get Transmission password" high "x,musical_note"
    exit 1
fi

TR=(docker exec "$TRANSMISSION_CONTAINER" transmission-remote "$TRANSMISSION_RPC_HOST" -n "${TRANSMISSION_RPC_USER}:${TR_PASS}")

# --- Collect finished torrent IDs (avoid subshell pitfall) ---
mapfile -t ALL_IDS < <("${TR[@]}" -l 2>/dev/null | awk 'NR>1 && $1 ~ /^[0-9]+$/ {print $1}')

log "Found ${#ALL_IDS[@]} torrents in Transmission"

IMPORTED=0
REVIEWED=0
FAILED=0
VIDEO_MOVED=0
SKIPPED_ARR=0
ARR_SKIPPED_NOW=()
ALL_NAMES_NOW=()
TR_INFO_FAILED=0
DUPLICATES=0
DEFERRED=0
STUCK=()
declare -A LIDARR_NOTIFY_ARTISTS=()
declare -A RETRY_SKIP_THIS_RUN=()
LIDARR_IDS=()

for ID in "${ALL_IDS[@]}"; do
    INFO=$("${TR[@]}" -t "$ID" -i 2>/dev/null)
    [ -z "$INFO" ] && { TR_INFO_FAILED=1; continue; }

    NAME=$(tr_field "$INFO" "Name")
    ALL_NAMES_NOW+=("$NAME")
    STATE=$(tr_field "$INFO" "State")
    LOCATION=$(tr_field "$INFO" "Location")
    RATIO=$(tr_field "$INFO" "Ratio")
    PERCENT=$(tr_field "$INFO" "Percent Done")
    HASH=$(tr_field "$INFO" "Hash")
    TORRENT_NAME="$NAME"
    PC_ALBUMARTIST=""

    # Track stuck torrents (for end-of-run report)
    # Truncate to an integer: Transmission reports percentDone as a float
    # (e.g. 99.2), and the `-eq 100` / `= "0"` tests below require integers.
    pct_num=$(printf '%s' "$PERCENT" | tr -d '%' | awk '{printf "%d", $1+0}')
    if [ "$pct_num" = "0" ] && [ "$STATE" != "Downloading" ] && [ "$STATE" != "Queued" ]; then
        STUCK+=("$ID:$NAME")
        continue
    fi

    # Process Finished, or Idle at 100% complete.
    # "Finished" = hit ratio/idle limit, stopped seeding.
    # "Idle" + 100% = downloaded fully but seed-paused; pipeline removes the
    # torrent before processing anyway, so it's safe to treat as ready.
    # 0%-Idle is filtered above as STUCK.
    if [ "$STATE" != "Finished" ]; then
        if ! { [ "$STATE" = "Idle" ] && [ "$pct_num" -eq 100 ]; }; then
            continue
        fi
    fi

    # Skip anything managed by Sonarr/Radarr, plus the books drop-zone.
    # books/ holds audiobooks (single-file .m4a) — they parse as "music" by
    # extension and trigger the wrap-then-fail loop in beets. Not a music
    # pipeline target; user processes them separately.
    if should_skip_download_location "$LOCATION"; then
        # Seeding torrents stay here for weeks; log each one once, not hourly.
        grep -qxF -- "$NAME" "$PIPELINE_ARR_SKIP_SEEN" 2>/dev/null || log "skip arr-managed: $NAME ($LOCATION)"
        ARR_SKIPPED_NOW+=("$NAME")
        SKIPPED_ARR=$((SKIPPED_ARR + 1))
        continue
    fi

    # Map container location to host path
    HOST_LOC=$(container_downloads_to_host_path "$LOCATION")
    SRC="$HOST_LOC/$NAME"

    if [ ! -e "$SRC" ]; then
        # Some torrent creators sanitize filesystem-unsafe chars (", <, >, :,
        # |, ?, *, \) to _ in file paths while leaving the Name header intact.
        # Try a sanitized fallback before giving up.
        NAME_ALT=$(printf '%s' "$NAME" | tr '"<>:|?*\\' '________')
        SRC_ALT="$HOST_LOC/$NAME_ALT"
        if [ "$NAME_ALT" != "$NAME" ] && [ -e "$SRC_ALT" ]; then
            log "source name sanitized on disk: '$NAME' → '$NAME_ALT'"
            SRC="$SRC_ALT"
            NAME="$NAME_ALT"
        else
            log "WARN: source not found: $SRC"
            continue
        fi
    fi

    log "processing: $NAME (id=$ID ratio=$RATIO)"

    if [ "$DRY_RUN" = "1" ]; then
        log "  DRY_RUN: would remove from Transmission + process SRC=$SRC"
        continue
    fi

    # Remove from Transmission (keep data on disk)
    "${TR[@]}" -t "$ID" -r >/dev/null 2>&1 || {
        log "WARN: could not remove torrent $ID from Transmission"
    }

    # Handle ZIP files: extract, then retarget SRC to extracted dir
    if [ -f "$SRC" ] && [[ "$NAME" =~ \.zip$ ]]; then
        EXTRACT_DIR="${SRC%.zip}"
        log "extracting zip: $NAME"
        if unzip -q -o "$SRC" -d "$EXTRACT_DIR" 2>>"$LOG"; then
            rm -f "$SRC"
            SRC="$EXTRACT_DIR"
            NAME="${NAME%.zip}"
        else
            log "ERROR: unzip failed for $NAME"
            FAILED=$((FAILED + 1))
            ntfy "Pipeline error" "unzip failed: $NAME" high "x,musical_note"
            continue
        fi
    fi

    # --- Classify: music vs video vs unknown ---
    if [ -f "$SRC" ]; then
        lower_name=$(printf '%s' "$NAME" | tr '[:upper:]' '[:lower:]')
        if [[ "$lower_name" =~ $MUSIC_RE ]]; then
            MUSIC_COUNT=1; VIDEO_COUNT=0
        elif [[ "$lower_name" =~ $VIDEO_RE ]]; then
            MUSIC_COUNT=0; VIDEO_COUNT=1
        else
            MUSIC_COUNT=0; VIDEO_COUNT=0
        fi
    else
        MUSIC_COUNT=$(find "$SRC" -type f 2>/dev/null | grep -iE "$MUSIC_RE" | wc -l)
        VIDEO_COUNT=$(find "$SRC" -type f 2>/dev/null | grep -iE "$VIDEO_RE" | wc -l)
    fi

    # === MUSIC FLOW ===
    if [ "$MUSIC_COUNT" -gt 0 ]; then
        log "detected music ($MUSIC_COUNT audio files): $NAME"

        # Single-file songs: wrap in a temp subfolder so beets can import
        WRAPPED=0
        if [ -f "$SRC" ]; then
            WRAPPER="$HOST_COMPLETE/.wrap-$ID"
            mkdir -p "$WRAPPER"
            mv "$SRC" "$WRAPPER/"
            SRC="$WRAPPER"
            NAME=".wrap-$ID"
            WRAPPED=1
        fi

        # Pre-check: does this album already exist in /music? (case-insensitive)
        # Beets duplicate detection uses MatchQuery (case-sensitive), so it misses
        # cases like "Master Of Reality" vs "Master of Reality". Catch it here.
        FIRST_AUDIO=$(find "$SRC" -type f 2>/dev/null | grep -iE "$MUSIC_RE" | head -1)
        if [ -n "$FIRST_AUDIO" ]; then
            CONTAINER_AUDIO=$(host_to_container_downloads_path "$FIRST_AUDIO")
            TAGS=$(docker exec -u "$BEETS_USER" "$BEETS_CONTAINER" ffprobe -v error -show_entries format_tags=albumartist,artist,album -of default=nw=1 "$CONTAINER_AUDIO" 2>/dev/null || true)
            # ffprobe tag names vary: FLAC/Vorbis may use ARTIST/ALBUMARTIST/ALBUM ARTIST/album_artist,
            # MP4 uses album_artist. Match case-insensitively and accept underscore/space separators.
            PC_ALBUMARTIST=$(printf '%s\n' "$TAGS" | sed -nE 's/^TAG:album[_ ]?artist=//Ip' | head -1)
            PC_ARTIST=$(printf '%s\n' "$TAGS" | sed -nE 's/^TAG:artist=//Ip' | head -1)
            PC_ALBUM=$(printf '%s\n' "$TAGS" | sed -nE 's/^TAG:album=//Ip' | head -1)
            [ -z "$PC_ALBUMARTIST" ] && PC_ALBUMARTIST="$PC_ARTIST"

            if [ -n "$PC_ALBUMARTIST" ] && [ -n "$PC_ALBUM" ]; then
                # Case-insensitive match on both artist dir and album dir, using
                # find -iname so bracket/bang/star metachars in tags don't break
                # glob parsing. Match exact album name OR "Album (year)" suffix —
                # NOT "Album <anything>" because that wrongly matched
                # "Unleashed" → "Unleashed Beyond" (different album, different
                # year) on 2026-04-24 and rm -rf'd the Skillet/Unleashed source.
                dup_match=""
                while IFS= read -r ad; do
                    [ -d "$ad" ] || continue
                    while IFS= read -r m; do
                        [ -d "$m" ] || continue
                        if [ "$(find "$m" -maxdepth 2 -type f 2>/dev/null | grep -ciE "$MUSIC_RE")" -gt 0 ]; then
                            dup_match="$m"
                            break 2
                        fi
                    done < <(find "$ad" -mindepth 1 -maxdepth 1 -type d \
                        \( -iname "$PC_ALBUM" -o -iname "$PC_ALBUM (*)" -o -iname "$PC_ALBUM \[*\]" \) 2>/dev/null)
                done < <(find "$MUSIC_HOST" -mindepth 1 -maxdepth 1 -type d \
                    -iname "$PC_ALBUMARTIST" 2>/dev/null)
                if [ -n "$dup_match" ]; then
                    # A name match alone does not mean the download is redundant:
                    # it may be a more complete edition of an album we only
                    # partly own (e.g. a 14-track release vs our 13-track rip).
                    # Deleting those is why such gaps could never be filled, so
                    # route them to review for a human decision instead.
                    LIB_COUNT=$(album_audio_count "$dup_match")
                    if [ "$MUSIC_COUNT" -gt "$LIB_COUNT" ]; then
                        log "PRE-CHECK upgrade candidate: $NAME ($MUSIC_COUNT tracks) vs $dup_match ($LIB_COUNT tracks)"
                        mkdir -p "$REVIEW_DIR"
                        if mv -f "$SRC" "$REVIEW_DIR/" 2>/dev/null; then
                            REVIEWED=$((REVIEWED + 1))
                            ntfy "Upgrade candidate" \
                                "${NAME} has $MUSIC_COUNT tracks vs $LIB_COUNT in ${dup_match##*/} — moved to review" \
                                default "mag,musical_note"
                        else
                            log "ERROR: could not move $SRC to review"
                        fi
                        continue
                    fi
                    log "PRE-CHECK duplicate: $NAME matches $dup_match"
                    rm -rf "$SRC"
                    DUPLICATES=$((DUPLICATES + 1))
                    ntfy "Duplicate skipped" "${NAME} (library has: ${dup_match##*/})" low "recycle,musical_note"
                    continue
                fi
            fi
        fi

        import_music "$SRC" "$TORRENT_NAME" "$HASH" "$MUSIC_COUNT" "${PC_ALBUMARTIST:-}"
        continue
    fi

    # === VIDEO FLOW ===
    if [ "$VIDEO_COUNT" -gt 0 ]; then
        lower_name=$(printf '%s' "$NAME" | tr '[:upper:]' '[:lower:]')
        if [[ "$lower_name" =~ $VIDEO_SERIES_RE ]]; then
            DEST="$MEDIA_DIR/Series"
        elif [[ "$lower_name" =~ $VIDEO_ANIME_RE ]]; then
            DEST="$MEDIA_DIR/Anime"
        else
            DEST="$MEDIA_DIR/Movies"
        fi
        log "detected video: $NAME → $DEST/"
        if mv -f "$SRC" "$DEST/" 2>>"$LOG"; then
            VIDEO_MOVED=$((VIDEO_MOVED + 1))
        else
            log "ERROR: mv failed for $NAME"
            FAILED=$((FAILED + 1))
            ntfy "Pipeline error" "mv failed: $NAME" high "x,musical_note"
        fi
        continue
    fi

    # === UNKNOWN ===
    log "UNKNOWN content type: $NAME (music=$MUSIC_COUNT video=$VIDEO_COUNT) — leaving in place"
    ntfy "Review needed" "Unknown content: $NAME" default "warning,musical_note"
done

# --- Retries: review items on schedule, then everything in the retry dir ---
queue_review_retries
process_retry_dir

# --- Report stuck torrents ---
if [ "${#STUCK[@]}" -gt 0 ]; then
    log "Stuck torrents (0% progress): ${#STUCK[@]}"
    for s in "${STUCK[@]}"; do log "  stuck: $s"; done
fi

# --- Notify Lidarr for each imported artist (best-effort, dedup'd) ---
if [ "${#LIDARR_NOTIFY_ARTISTS[@]}" -gt 0 ]; then
    log "lidarr: refreshing ${#LIDARR_NOTIFY_ARTISTS[@]} artist(s)"
    for artist in "${!LIDARR_NOTIFY_ARTISTS[@]}"; do
        lidarr_notify_artist "$artist"
    done
fi

mkdir -p "$(dirname "$PIPELINE_ARR_SKIP_SEEN")"
# Keep a name while its torrent is still in Transmission in any state, not only
# when it was skipped this run: seeding torrents flip between Seeding and
# Finished/Idle, and dropping them on a Seeding run re-logged them next time.
{
    printf '%s\n' "${ARR_SKIPPED_NOW[@]}"
    if [ -f "$PIPELINE_ARR_SKIP_SEEN" ]; then
        # Prune only on a complete listing: a failed or partial Transmission
        # query must not forget names and re-log every seeding torrent.
        if [ "${#ALL_IDS[@]}" -eq 0 ] || [ "$TR_INFO_FAILED" -ne 0 ]; then
            cat "$PIPELINE_ARR_SKIP_SEEN"
        else
            grep -xFf <(printf '%s\n' "${ALL_NAMES_NOW[@]}") "$PIPELINE_ARR_SKIP_SEEN" || true
        fi
    fi
} | sed '/^$/d' | sort -u > "$PIPELINE_ARR_SKIP_SEEN.tmp" \
    && mv "$PIPELINE_ARR_SKIP_SEEN.tmp" "$PIPELINE_ARR_SKIP_SEEN"

# --- Summary + ntfy ---
SUMMARY="imported=$IMPORTED dup=$DUPLICATES review=$REVIEWED deferred=$DEFERRED video_moved=$VIDEO_MOVED failed=$FAILED arr_skipped=$SKIPPED_ARR stuck=${#STUCK[@]} lidarr_notified=${#LIDARR_NOTIFY_ARTISTS[@]}"
log "=== pipeline run end: $SUMMARY ==="

if [ $((IMPORTED + REVIEWED + VIDEO_MOVED + FAILED + DUPLICATES)) -gt 0 ]; then
    ntfy "Pipeline run" "$SUMMARY" low "information_source,musical_note"
fi

exit 0
