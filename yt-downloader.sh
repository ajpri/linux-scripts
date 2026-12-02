#!/bin/bash
# yt-downloader v1 - daily YouTube / YouTube Music downloads, definitions-driven
#
# How to use on the machine:
#   1. Save this file as yt-downloader.sh in ~/bin/.
#   2. Save the definitions file as ~/.config/yt-downloader-definitions.txt
#      (in the root of .config, no subfolder).
#   3. chmod +x ~/bin/yt-downloader.sh
#   4. Run it from your own crontab, daily, for example:
#      25 6 * * * ~/bin/yt-downloader.sh
#      Running as the user who owns the downloads means they are owned
#      by that user from the start, so there is no chown step.
#
# Definitions lookup, in order:
#   1. First command line argument, if given: the definitions file.
#      Example: yt-downloader.sh /path/to/other-definitions.txt
#   2. ~/.config/yt-downloader-definitions.txt
#   If the chosen file is missing, the script errors out and does not
#   fall back to the other location.
#
# v1 scope:
#   - No yt-dlp upgrade step. Upgrades move to a separate script.
#   - No mail step. A smarter mail step will be added later.
#   - Progress and failures go to the log file below, and the script
#     exits non-zero if any row failed.
#
# Definitions file: create your own, do not commit your real one.
# Format, one row per download, pipe-separated, no header:
#   URL|type|output directory
#   type is "video", "audio", or "music". Music downloads MP3s with
#   embedded tags. Lines starting with # and blank lines are skipped.
#   Use an absolute path for the output directory.
#   Default location: ~/.config/yt-downloader-definitions.txt
#   A command line argument, if given, replaces that default.
#
# Example rows, placeholders only:
#   https://www.youtube.com/playlist?list=EXAMPLE_PLAYLIST_ID|video|/home/you/Videos/YoutubeDownload/video
#   https://www.youtube.com/playlist?list=EXAMPLE_PLAYLIST_ID|audio|/home/you/Videos/YoutubeDownload/audio
#   https://music.youtube.com/playlist?list=MUSIC_PLAYLIST_ID|music|/home/you/Music/YoutubeDownload
#
# Archive files:
#   One archive per row, in $YTDL_ARCHIVE_DIR (default below), named
#   after the playlist ID and type, so rows with different types for
#   the same playlist keep separate archives. Examples:
#     EXAMPLE_PLAYLIST_ID-video.archive.txt
#     EXAMPLE_PLAYLIST_ID-audio.archive.txt
#     MUSIC_PLAYLIST_ID-music.archive.txt
#   v1 starts with fresh archives. The first v1 run will re-download
#   everything. Old archives are not transferred.

set -u

if [ $# -ge 1 ] && [ -n "$1" ]; then
    DEFINITIONS_FILE="$1"
else
    DEFINITIONS_FILE="$HOME/.config/yt-downloader-definitions.txt"
fi
ARCHIVE_DIR="${YTDL_ARCHIVE_DIR:-$HOME/Videos/YoutubeDownload/archives}"
LOG_FILE="${YTDL_LOG:-$HOME/Videos/YoutubeDownload/yt-downloader.log}"

mkdir -p "$ARCHIVE_DIR" "$(dirname "$LOG_FILE")"

log() {
    printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" | tee -a "$LOG_FILE"
}

download_music() {
    local url="$1" path="$2" archive="$3"
    local -a options=(-f ba --no-abort-on-error --download-archive "$archive"
        -x --audio-format mp3 --embed-metadata
        --parse-metadata '%(release_date,upload_date|)s:%(meta_date)s' -P "$path")

    case "$url" in
        https://music.youtube.com/*[?\&]list=*|http://music.youtube.com/*[?\&]list=*)
            if command -v python3 >/dev/null; then
                download_music_playlist "$url" "$archive" "${options[@]}"
                return
            fi
            log "WARNING: python3 is needed to retry unavailable YouTube Music tracks"
            ;;
    esac

    yt-dlp "${options[@]}" --yes-playlist -- "$url"
}

download_music_playlist() {
    python3 - "$LOG_FILE" "$@" <<'PY'
import fcntl
import json
import re
import subprocess
import sys
from datetime import datetime
from urllib.request import Request, urlopen


log_file, playlist_url, archive_path, *options = sys.argv[1:]
video_id = r"[A-Za-z0-9_-]{11}"
unavailable = re.compile(
    rf"^ERROR: \[youtube\] ({video_id}): (?:Video unavailable|This video is not available)\b"
)
endpoint = re.compile(r'"INITIAL_ENDPOINT"\s*:\s*')
decoder = json.JSONDecoder()


def log(message):
    line = f"{datetime.now():%Y-%m-%d %H:%M:%S} {message}"
    print(line, flush=True)
    with open(log_file, "a", encoding="utf-8") as out:
        print(line, file=out)


def watch_url(track_id):
    return f"https://music.youtube.com/watch?v={track_id}"


def replacement_id(original_id):
    request = Request(watch_url(original_id), headers={
        "User-Agent": "Mozilla/5.0 (X11; Linux x86_64; rv:144.0) Gecko/20100101 Firefox/144.0",
    })
    with urlopen(request, timeout=10) as response:
        page = response.read(4_000_000).decode("utf-8", errors="replace")
    match = endpoint.search(page)
    if not match:
        return None
    data, _ = decoder.raw_decode(page, match.end())
    # YouTube Music can put the endpoint in either a JSON string or an object.
    if isinstance(data, str):
        data = json.loads(data)
    target = data.get("watchEndpoint", {}).get("videoId", "")
    if re.fullmatch(video_id, target) and target != original_id:
        return target
    return None


def song_title(info):
    return info.get("track") or info.get("title") or ""


def normalized(text):
    return "".join(char for char in text.casefold().replace("&", "and") if char.isalnum())


def artist_names(info):
    return {normalized(name) for name in info.get("artists") or [info.get("artist")] if name}


def channel_name(info):
    return normalized(re.sub(r"\s*-\s*Topic$", "", info.get("channel") or "", flags=re.I))


def recording_difference(original, replacement):
    title = normalized(song_title(original))
    other_title = song_title(replacement)
    # A newly displayed guest credit may describe the same recording. A
    # guest credit on the original must also be present on the replacement.
    base_title = re.sub(r"\s*\((?:feat\.?|ft\.?|featuring)\s+[^)]+\)$", "", other_title, flags=re.I)
    if not title or title not in (normalized(other_title), normalized(base_title)):
        return "title or version differs"
    original_artists, replacement_artists = artist_names(original), artist_names(replacement)
    if original_artists and replacement_artists and not (original_artists & replacement_artists):
        return "credited artists differ"
    same_channel = original.get("channel_id") and original["channel_id"] == replacement.get("channel_id")
    original_names = original_artists | {channel_name(original)}
    replacement_names = replacement_artists | {channel_name(replacement)}
    if not same_channel and not ((original_names & replacement_names) - {""}):
        return "could not match the artist or channel"
    original_duration, replacement_duration = original.get("duration"), replacement.get("duration")
    if original_duration is None or replacement_duration is None:
        return "duration unavailable"
    if abs(original_duration - replacement_duration) > 3:
        return f"duration differs ({original_duration}s vs {replacement_duration}s)"
    return None


def record_aliases(replacements):
    # Use the same file lock as yt-dlp. A replacement that failed to finish
    # stays out of the archive, so the next run can retry the original ID.
    with open(archive_path, "a+", encoding="utf-8") as archive:
        fcntl.flock(archive, fcntl.LOCK_EX)
        archive.seek(0)
        contents = archive.read()
        archived = set(contents.splitlines())
        resolved = {old: new for old, new in replacements.items() if f"youtube {new}" in archived}
        aliases = [f"youtube {old}" for old in resolved if f"youtube {old}" not in archived]
        if aliases:
            separator = "\n" if contents and not contents.endswith("\n") else ""
            archive.write(separator + "\n".join(aliases) + "\n")
    return resolved


def download_playlist():
    errors = []
    with subprocess.Popen(
        ["yt-dlp", *options, "--yes-playlist", "--color", "stderr:never", "--", playlist_url],
        stderr=subprocess.PIPE, text=True, errors="replace",
    ) as process:
        for line in process.stderr:
            print(line, file=sys.stderr, end="", flush=True)
            if line.startswith("ERROR:"):
                errors.append(line)
        status = process.wait()

    failures = [unavailable.match(error) for error in errors]
    failed_ids = list(dict.fromkeys(match[1] for match in failures if match))
    if status == 0 or not failed_ids:
        return status

    listing = subprocess.run([
        "yt-dlp", "--simulate", "--yes-playlist", "--flat-playlist", "--dump-single-json",
        "--no-lazy-playlist", "--no-download-archive", "--", playlist_url,
    ], stdout=subprocess.PIPE, text=True, errors="replace", check=True)
    originals = {entry["id"]: entry for entry in json.loads(listing.stdout)["entries"] if entry and entry.get("id")}
    candidates = {}
    for old in failed_ids:
        if old not in originals:
            log(f"REVIEW: could not read original playlist metadata for {watch_url(old)}")
            continue
        try:
            new = replacement_id(old)
        except (OSError, ValueError, AttributeError, TypeError) as error:
            log(f"WARNING: could not look up {watch_url(old)} ({error})")
            continue
        if new:
            candidates[old] = new
        else:
            log(f"Unavailable: no YouTube Music replacement for {watch_url(old)}")
    if not candidates:
        return status

    metadata = subprocess.run([
        "yt-dlp", "-f", "ba", "--simulate", "--no-playlist", "--no-download-archive",
        "--no-abort-on-error", "--print", "%(.{id,track,title,artist,artists,channel,channel_id,duration})j",
        "--", *(watch_url(track_id) for track_id in dict.fromkeys(candidates.values())),
    ], stdout=subprocess.PIPE, text=True, errors="replace")
    details = {entry["id"]: entry for entry in map(json.loads, metadata.stdout.splitlines())}
    confirmed = {}
    for old, new in candidates.items():
        if new not in details:
            log(f"Unavailable: could not check audio for {watch_url(old)} -> {watch_url(new)}")
            continue
        reason = recording_difference(originals[old], details[new])
        if reason:
            log(f"REVIEW: {song_title(originals[old])!r} -> {song_title(details[new])!r} ({reason}) "
                f"{watch_url(old)} -> {watch_url(new)}")
        else:
            confirmed[old] = new
    if not confirmed:
        return status

    retry = subprocess.run([
        "yt-dlp", *options, "--no-playlist", "--",
        *(watch_url(track_id) for track_id in dict.fromkeys(confirmed.values())),
    ])
    resolved = record_aliases(confirmed)
    for old, new in resolved.items():
        log(f"Resolved YouTube Music redirect: {song_title(originals[old])!r} ({old} -> {new})")
    log(f"Resolved {len(resolved)} of {len(failed_ids)} unavailable YouTube Music entries")
    if status == 1 and all(failures) and len(resolved) == len(failed_ids) and retry.returncode == 0:
        return 0
    return status


try:
    sys.exit(download_playlist())
except (OSError, ValueError, KeyError, subprocess.CalledProcessError) as error:
    log(f"WARNING: YouTube Music redirect lookup failed: {error}")
    sys.exit(1)
PY
}

if [ ! -f "$DEFINITIONS_FILE" ]; then
    log "ERROR: definitions file not found: $DEFINITIONS_FILE"
    exit 1
fi

failures=0

while IFS='|' read -r url type path || [ -n "$url" ]; do
    # Trim leading/trailing whitespace from each field.
    url="$(printf '%s' "$url" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
    type="$(printf '%s' "$type" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
    path="$(printf '%s' "$path" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"

    # Skip blank lines and comment lines.
    case "$url" in
        ''|'#'*) continue ;;
    esac

    if [ -z "$type" ] || [ -z "$path" ]; then
        log "ERROR: bad definitions row, skipping: $url"
        failures=$((failures + 1))
        continue
    fi

    # Playlist ID from the URL (?list=... or &list=...). Fall back to
    # the output folder name if the URL has no list parameter, so the
    # archive name is never empty.
    playlist_id="$(printf '%s' "$url" | sed -n 's/.*[?&]list=\([^&]*\).*/\1/p')"
    if [ -z "$playlist_id" ]; then
        playlist_id="$(basename "$path")"
    fi
    archive="$ARCHIVE_DIR/$playlist_id-$type.archive.txt"
    mkdir -p "$path" "$ARCHIVE_DIR"

    log "Starting $type: $url -> $path (archive: $archive)"

    case "$type" in
        video)
            yt-dlp -f mp4 -i --yes-playlist --download-archive "$archive" -P "$path" "$url"
            ;;
        audio)
            yt-dlp -f 'ba' -i --yes-playlist --download-archive "$archive" -x --audio-format mp3 -P "$path" "$url"
            ;;
        music)
            download_music "$url" "$path" "$archive"
            ;;
        *)
            log "ERROR: unknown type '$type' for $url, skipping"
            failures=$((failures + 1))
            continue
            ;;
    esac

    status=$?
    if [ "$status" -ne 0 ]; then
        log "FAILED ($status): $type $url"
        failures=$((failures + 1))
    else
        log "Done: $type $url"
    fi
done < "$DEFINITIONS_FILE"

log "Finished with $failures failure(s)"

if [ "$failures" -gt 0 ]; then
    exit 1
fi
exit 0
