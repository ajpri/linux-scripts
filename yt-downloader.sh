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
#   URL|type|output directory|sync
#   type is "video", "audio", or "music". Music downloads MP3s with
#   embedded tags. Lines starting with # and blank lines are skipped.
#   The optional fourth field is "sync" for a dedicated YouTube playlist
#   folder, or blank for downloads only.
#   Use an absolute path for the output directory.
#   Default location: ~/.config/yt-downloader-definitions.txt
#   A command line argument, if given, replaces that default.
#
# Example rows, placeholders only:
#   https://www.youtube.com/playlist?list=EXAMPLE_PLAYLIST_ID|video|/home/you/Videos/YoutubeDownload/video
#   https://www.youtube.com/playlist?list=EXAMPLE_PLAYLIST_ID|audio|/home/you/Videos/YoutubeDownload/audio
#   https://music.youtube.com/playlist?list=MUSIC_PLAYLIST_ID|music|/home/you/Music/YoutubeDownload|sync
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

download_row() {
    local url="$1" type="$2" path="$3" archive="$4" sync="$5"
    local -a options
    case "$type" in
        video) options=(-f mp4) ;;
        audio) options=(-f ba -x --audio-format mp3) ;;
        music) options=(-f ba -x --audio-format mp3 --embed-metadata
            --parse-metadata '%(release_date,upload_date|)s:%(meta_date)s') ;;
        *) log "ERROR: unknown type '$type' for $url"; return 1 ;;
    esac
    options+=(--download-archive "$archive" -P "$path")

    if [ "$sync" = sync ]; then
        if ! command -v python3 >/dev/null || ! command -v gio >/dev/null; then
            log "ERROR: sync requires python3 and gio"
            return 1
        fi
        run_playlist "$url" "$type" "$path" "$archive" "$sync" "${options[@]}" \
            -o '%(title)s [%(id)s].%(ext)s' --playlist-items 1: --no-match-filters \
            --no-break-on-existing --no-abort-on-error
        return
    fi

    if [ "$type" = music ]; then
        options+=(--no-abort-on-error)
        case "$url" in
            https://music.youtube.com/*[?\&]list=*|http://music.youtube.com/*[?\&]list=*)
                if command -v python3 >/dev/null; then
                    run_playlist "$url" "$type" "$path" "$archive" "$sync" "${options[@]}"
                    return
                fi
                log "WARNING: python3 is needed to retry unavailable YouTube Music tracks"
                ;;
        esac
    else
        options+=(-i)
    fi

    yt-dlp "${options[@]}" --yes-playlist -- "$url"
}

run_playlist() {
    python3 - "$LOG_FILE" "$DEFINITIONS_FILE" "$@" <<'PY'
import fcntl
import json
import re
import subprocess
import sys
from collections import defaultdict
from contextlib import contextmanager
from datetime import datetime
from pathlib import Path
from urllib.parse import parse_qs, urlsplit
from urllib.request import Request, urlopen


log_file, definitions, playlist_url, media_type, output_path, archive_path, sync, *options = sys.argv[1:]
playlist_host = urlsplit(playlist_url).hostname
redirect_path = Path(f"{archive_path}.redirects")
video_id = r"[A-Za-z0-9_-]{11}"
unavailable = re.compile(
    rf"^ERROR: \[youtube\] ({video_id}): (?:Video unavailable|This video is not available)\b"
)
endpoint = re.compile(r'"INITIAL_ENDPOINT"\s*:\s*')
decoder = json.JSONDecoder()
logged_redirect = re.compile(rf"Resolved YouTube Music redirect: .* \(({video_id}) -> ({video_id})\)$")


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


@contextmanager
def locked_archive():
    # Use the same file lock as yt-dlp without replacing the archive inode.
    with open(archive_path, "a+", encoding="utf-8") as archive:
        fcntl.flock(archive, fcntl.LOCK_EX)
        archive.seek(0)
        yield archive, archive.read()


def redirect_records():
    if not redirect_path.exists():
        return {}
    pairs = (line.split() for line in redirect_path.read_text(encoding="utf-8").splitlines())
    return {old: new for old, new in (pair for pair in pairs if len(pair) == 2)
            if re.fullmatch(video_id, old) and re.fullmatch(video_id, new)}


def save_redirects(records):
    previous = redirect_records()
    changes = [f"{old} {new}\n" for old, new in records.items() if previous.get(old) != new]
    if changes:
        with redirect_path.open("a", encoding="utf-8") as out:
            out.writelines(changes)


def record_aliases(replacements):
    # Record only replacements that yt-dlp successfully archived.
    with locked_archive() as (archive, contents):
        archived = set(contents.splitlines())
        resolved = {old: new for old, new in replacements.items() if f"youtube {new}" in archived}
        if sync:
            save_redirects(resolved)
        aliases = [f"youtube {old}" for old in resolved if f"youtube {old}" not in archived]
        if aliases:
            separator = "\n" if contents and not contents.endswith("\n") else ""
            archive.write(separator + "\n".join(aliases) + "\n")
    return resolved


def playlist_listing():
    args = ["--playlist-items", "1:", "--no-break-on-existing", "--no-match-filters"] if sync else []
    listing = subprocess.run([
        "yt-dlp", "--simulate", "--yes-playlist", "--flat-playlist", "--dump-single-json",
        "--no-lazy-playlist", "--no-download-archive", *args, "--", playlist_url,
    ], stdout=subprocess.PIPE, text=True, errors="replace", check=True)
    return json.loads(listing.stdout)


def download_playlist(listing=None):
    command = ["yt-dlp", *options, "--yes-playlist", "--", playlist_url]
    if media_type != "music" or playlist_host != "music.youtube.com":
        return subprocess.run(command).returncode

    errors = []
    with subprocess.Popen(
        [*command[:-2], "--color", "stderr:never", *command[-2:]],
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

    if listing is None:
        listing = playlist_listing()
    originals = {entry["id"]: entry for entry in listing["entries"] if entry and entry.get("id")}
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


def playlist_ids(listing, playlist_id):
    entries = listing.get("entries")
    if (listing.get("_type") != "playlist" or listing.get("id") != playlist_id
            or not isinstance(entries, list) or listing.get("playlist_count") != len(entries)):
        raise ValueError("could not verify a complete playlist listing")
    ids = set()
    for entry in entries:
        track = (entry or {}).get("id") or ""
        if not re.fullmatch(video_id, track):
            raise ValueError("playlist listing contains an unidentified entry")
        ids.add(track)
    return ids


def sync_location():
    source = urlsplit(playlist_url)
    list_ids = parse_qs(source.query, keep_blank_values=True).get("list", [])
    if (source.scheme not in {"https", "http"}
            or playlist_host not in {"music.youtube.com", "www.youtube.com", "youtube.com", "m.youtube.com", "youtu.be"}
            or len(list_ids) != 1 or not re.fullmatch(r"[A-Za-z0-9_-]+", list_ids[0])):
        raise ValueError("sync needs a YouTube playlist URL with a list ID")
    playlist_id = list_ids[0]
    if Path(archive_path).name != f"{playlist_id}-{media_type}.archive.txt":
        raise ValueError("sync could not match the download archive to the playlist")
    folder = Path(output_path).resolve()
    other_uses = 0
    for line in Path(definitions).read_text(encoding="utf-8").splitlines():
        fields = [field.strip() for field in line.split("|")]
        if len(fields) < 3 or not fields[0] or fields[0].startswith("#") or not fields[2]:
            continue
        row_playlist = parse_qs(urlsplit(fields[0]).query).get("list", [""])[0]
        if Path(fields[2]).resolve() == folder or (row_playlist == playlist_id and fields[1] == media_type):
            other_uses += 1
    if other_uses != 1:
        raise ValueError("sync needs a dedicated output directory and playlist archive")
    return folder, playlist_id


def archived_ids(contents):
    return set(re.findall(rf"^youtube ({video_id})[ \t]*$", contents, re.M))


def sync_redirects(archived):
    # Earlier versions logged verified redirects before storing them beside the archive.
    with open(log_file, encoding="utf-8", errors="replace") as source:
        records = dict(match.groups() for match in map(logged_redirect.search, source) if match)
    records.update(redirect_records())
    resolved = {old: new for old, new in records.items() if old in archived and new in archived}
    save_redirects(resolved)
    return resolved


def managed_files(folder, archived):
    extension = "mp4" if media_type == "video" else "mp3"
    filename = re.compile(rf" \[({video_id})\]\.{extension}$", re.I)
    files = defaultdict(list)
    for path in folder.iterdir():
        match = filename.search(path.name)
        if match and match[1] in archived and not path.is_symlink() and path.is_file():
            files[match[1]].append(path)
    return files


def redirect_chain(track, redirects):
    seen = set()
    while track not in seen:
        seen.add(track)
        if track not in redirects:
            break
        track = redirects[track]
    return seen


def forget_ids(archive, contents, ids):
    if not ids:
        return
    remove = {f"youtube {track}" for track in ids}
    archive.seek(0)
    archive.truncate()
    archive.writelines(line for line in contents.splitlines(keepends=True) if line.strip() not in remove)


def restore_ids(ids):
    if not ids:
        return
    with locked_archive() as (archive, contents):
        missing = ids - archived_ids(contents)
        if missing:
            if contents and not contents.endswith("\n"):
                archive.write("\n")
            archive.writelines(f"youtube {track}\n" for track in sorted(missing))


def prepare_sync_download(folder, ids):
    with locked_archive() as (archive, contents):
        archived = archived_ids(contents)
        redirects = sync_redirects(archived)
        files = managed_files(folder, archived)
        retry = set()
        for track in ids:
            chain = redirect_chain(track, redirects)
            if not chain.intersection(files):
                retry.update(chain.intersection(archived))
        forget_ids(archive, contents, retry)
    return retry


def trash_removed_files(folder, playlist_id, ids):
    with locked_archive() as (archive, contents):
        archived = archived_ids(contents)
        redirects = sync_redirects(archived)
        files = managed_files(folder, archived)
        kept = set()
        for track in ids:
            matches = redirect_chain(track, redirects).intersection(files)
            if not matches:
                raise ValueError(f"could not match playlist entry {track} to a local download")
            kept.update(matches)

        stale = files.keys() - kept
        if stale and playlist_ids(playlist_listing(), playlist_id) != ids:
            raise ValueError("playlist changed during the download")

        removed = set()
        failed = False
        for track in sorted(stale):
            for path in files[track]:
                if path.is_symlink() or not path.is_file():
                    failed = True
                elif subprocess.run(["gio", "trash", "--", str(path)]).returncode == 0:
                    log(f"Sync moved to Trash: {path}")
                else:
                    failed = True
                    log(f"ERROR: sync could not move to Trash: {path}")
            if not any(path.exists() or path.is_symlink() for path in files[track]):
                removed.add(track)

        retired = {old for old in redirects.keys() - ids - (files.keys() - removed)
                   if redirect_chain(old, redirects).intersection(removed)}
        forget_ids(archive, contents, removed | retired)
    return int(failed)


def sync_playlist():
    folder, playlist_id = sync_location()
    with open(f"{archive_path}.sync.lock", "a", encoding="utf-8") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        listing = playlist_listing()
        ids = playlist_ids(listing, playlist_id)
        retry = prepare_sync_download(folder, ids)
        completed = False
        try:
            status = download_playlist(listing)
            if status:
                log("Sync cleanup skipped because downloads failed")
                return status
            status = trash_removed_files(folder, playlist_id, ids)
            completed = True
            return status
        finally:
            if not completed:
                restore_ids(retry)


try:
    sys.exit(sync_playlist() if sync else download_playlist())
except (OSError, ValueError, KeyError, subprocess.CalledProcessError) as error:
    operation = "Sync" if sync else "YouTube Music redirect lookup"
    log(f"WARNING: {operation} failed: {error}")
    sys.exit(1)
PY
}

if [ ! -f "$DEFINITIONS_FILE" ]; then
    log "ERROR: definitions file not found: $DEFINITIONS_FILE"
    exit 1
fi

failures=0

while IFS='|' read -r url type path sync || [ -n "$url" ]; do
    # Trim leading/trailing whitespace from each field.
    url="$(printf '%s' "$url" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
    type="$(printf '%s' "$type" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
    path="$(printf '%s' "$path" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
    sync="$(printf '%s' "$sync" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"

    # Skip blank lines and comment lines.
    case "$url" in
        ''|'#'*) continue ;;
    esac

    if [ -z "$type" ] || [ -z "$path" ]; then
        log "ERROR: bad definitions row, skipping: $url"
        failures=$((failures + 1))
        continue
    fi
    if [ -n "$sync" ] && [ "$sync" != sync ]; then
        log "ERROR: unknown fourth field '$sync' for $url, skipping"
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

    download_row "$url" "$type" "$path" "$archive" "$sync"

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
