# yt-downloader.sh

[Back to script index](../README.md) · [Script source](../yt-downloader.sh)

Daily YouTube / YouTube Music downloads, definitions-driven, using yt-dlp.

Reads a definitions file, one row per download, and runs yt-dlp for
each row. Use `video` for MP4, `audio` for MP3, or `music` for MP3
with embedded tags. The `music` mode embeds the song title, artist,
album, album artist, genre, and track number when yt-dlp can extract
them. It uses the release date when available and otherwise uses the
upload date. For entries without song metadata, yt-dlp can fall back
to the video title and uploader.

For `music` rows with a `music.youtube.com` playlist URL, Python 3
enables a retry for tracks that YouTube reports as unavailable. The
script checks the replacement URL supplied by YouTube Music against
the original playlist entry's title, artist or channel, and duration.
It logs `REVIEW` and skips the replacement when those details suggest
a different recording or cannot be confirmed. A replacement that adds
a featured-artist credit can still match when the other details agree.
Private tracks require account access.

Each row gets its own download-archive file, in
`~/Videos/YoutubeDownload/archives/`, named
`<PLAYLIST_ID>-<type>.archive.txt`. Switching a playlist from `audio`
to `music` uses a fresh archive, so the playlist is processed again.
Use a separate output directory if you want to keep both sets of files.
After yt-dlp archives a verified replacement, the script records the
old ID in the same archive so future runs skip it. The archive can
therefore contain more IDs than there are MP3s. Review entries and
failed retries remain eligible for future runs.

Progress and failures go to
`~/Videos/YoutubeDownload/yt-downloader.log`. The script exits
non-zero if any row failed, and continues to the next row after a
failure. No yt-dlp upgrade step, no mail step, and no chown step;
run it as the user who owns the downloads.

Definitions file: create your own, do not commit your real one.

Default location: `~/.config/yt-downloader-definitions.txt`
Or pass a different file as the first argument:
`yt-downloader.sh /path/to/definitions.txt`

Use one pipe-separated row per download with an absolute output directory
and no header.

```
URL|type|output directory
```

To use `music` for an existing YouTube Music playlist, change the middle
field of its definitions row from `audio` to `music`.

```
https://www.youtube.com/playlist?list=EXAMPLE_PLAYLIST_ID|video|/home/you/Videos/YoutubeDownload/video
https://www.youtube.com/playlist?list=EXAMPLE_PLAYLIST_ID|audio|/home/you/Videos/YoutubeDownload/audio
https://music.youtube.com/playlist?list=MUSIC_PLAYLIST_ID|music|/home/you/Music/YoutubeDownload
```

Install: copy `yt-downloader.sh` to `~/bin/yt-downloader.sh`,
`chmod +x ~/bin/yt-downloader.sh`, save your definitions file to
`~/.config/yt-downloader-definitions.txt`, and add a daily crontab
entry, for example `25 6 * * * ~/bin/yt-downloader.sh`.

Download it with:

```bash
curl -fL -o yt-downloader.sh https://raw.githubusercontent.com/ajpri/linux-scripts/main/yt-downloader.sh
chmod +x yt-downloader.sh
```
