# mpv-torrserver-resume

Play `.torrent` and `magnet:` links directly in [mpv](https://mpv.io) through
[TorrServer](https://github.com/YouROK/TorrServer) — and actually continue from
the episode you were watching.

Open a season pack once, watch three episodes, close mpv, double-click the same
`.torrent` tomorrow: it starts on the fourth episode. Not on a random one.

**Русская версия:** [README.ru.md](README.ru.md)

```
┌─────────────┐  .torrent / magnet   ┌────────────┐   HTTP stream    ┌─────┐
│ your file   │ ───────────────────► │ TorrServer │ ───────────────► │ mpv │
│ manager     │                      │  :8090     │  episode list    │     │
└─────────────┘                      └────────────┘                  └─────┘
                                          ▲                              │
                                          └──── resume from episode ─────┘
```

## Features

- **Opens `.torrent`/magnet links from the file manager** — no web UI, no manual
  copy-pasting of stream URLs.
- **Remembers the episode** per torrent (keyed by infohash), so a season pack
  always resumes where you stopped.
- **Resumes inside the episode too** — mpv's watch-later is enabled for torrent
  streams only; ordinary video files no longer leave history entries.
- **Does not skip episodes.** A torrent episode is only handed to mpv after the
  server actually serves bytes for it; if an episode still fails, the same
  episode is replayed instead of silently advancing.
- **Correct episode order** — sorted by episode number parsed from file names,
  not by the order files happen to sit in the torrent (in real season packs
  episode 19 is often the first file).
- **Starts TorrServer automatically** if it is not running.
- **Plain JSON state**, one human-readable file, trivially resettable.

## Why the obvious implementation is broken

Three pitfalls, all of which this script is built around:

1. **`/viewed` is not "watched".** TorrServer marks a file as viewed as soon as
   any client *requests* it — including a request that fails and is abandoned.
   Deriving "last watched episode" from `max(file_index)` of `/viewed`
   therefore drifts to whatever episode was requested last, and stays there. The
   script keeps its own state, updated only after real playback.
2. **mpv silently skips broken playlist entries.** If the server answers with an
   empty body (a cold piece, no peers yet), mpv reports "failed to recognize
   file format" and moves to the *next* playlist entry — walking through half
   the season in seconds and marking each attempt as viewed. The script gates on
   a real `Range` probe before letting mpv open the file, and replays a failed
   episode instead of letting mpv advance.
3. **`?preload` warms the start of the torrent, not the file you picked.**
   Preloading does nothing for episode 16 of a season pack; probing the
   episode's own URL is what pulls its pieces.

A fourth, subtler one: selecting the start position by setting `playlist-pos`
inside an `on_load` hook makes mpv open entry 0 first and abandon it — episode 1
gets requested (and marked viewed) on every launch. Using `playlist-start` with a
`memory://` playlist avoids that entirely.

## Requirements

- **mpv 0.36+** (`playlist-start` as an option; tested on 0.40).
- **TorrServer** — MatriX or AIO build, reachable at `http://127.0.0.1:8090`.
- **curl** in `PATH` (bundled with Windows 10 1803+, present on Linux/macOS).
- Autostart of the server is implemented for **Windows**; on Linux/macOS point
  `exe=` at the binary or set `autostart=no` and run TorrServer as a service.

## Install

1. Copy `torrserver.lua` into mpv's scripts directory:

   | OS      | Path                                             |
   |---------|--------------------------------------------------|
   | Windows | `%APPDATA%\mpv\scripts\torrserver.lua`            |
   | Linux   | `~/.config/mpv/scripts/torrserver.lua`            |
   | macOS   | `~/Library/Application Support/mpv/scripts/torrserver.lua` |

2. (Optional) Copy `script-opts/torrserver.conf` to the same-ish location —
   `<config dir>/script-opts/torrserver.conf` — and adjust paths:

   ```ini
   # Windows example
   exe=C:\Users\me\Desktop\torr_server\TorrServer-windows-amd64.exe
   ```

3. (Optional) Keep watch-later history for torrents only — add to `mpv.conf`:

   ```ini
   save-position-on-quit=no
   write-filename-in-watch-later-config=yes
   ```

   The script turns it back on for torrent streams and off for everything else.

4. Open a `.torrent` file or a `magnet:` link with mpv (drag & drop, "Open
   with", or `mpv file.torrent`).

## Configuration

`script-opts/torrserver.conf`:

| Option           | Default                 | Meaning                                                      |
|------------------|-------------------------|--------------------------------------------------------------|
| `server`         | `http://127.0.0.1:8090` | TorrServer endpoint                                          |
| `exe`            | *(empty)*               | Path to the TorrServer binary; empty = auto-detect           |
| `exe_dir`        | *(empty)*               | Working directory passed as `-d`; empty = the binary's folder |
| `autostart`      | `yes`                   | Start the server when it is not responding                    |
| `gate_timeout`   | `300`                   | Seconds to wait for the first bytes of the episode            |
| `gate_bytes`     | `524288`                | How many bytes count as "ready"                               |
| `remember_after` | `15`                    | Seconds of playback before an episode is remembered           |
| `retries`        | `2`                     | Replays of a failed episode before stopping                   |

Auto-detection looks at `$TORRSERVER_EXE`, then common locations
(`Desktop\torr_server\*.exe`, `%LOCALAPPDATA%\Programs\TorrServer\*.exe`,
`~/torrserver/`, `/usr/local/bin/torrserver`, …).

## State

`torrserver_state.json` in mpv's **state** directory:

| OS      | Path                                               |
|---------|----------------------------------------------------|
| Windows | `%LOCALAPPDATA%\mpv\torrserver_state.json`          |
| Linux   | `~/.local/state/mpv/torrserver_state.json`          |
| macOS   | `~/Library/Application Support/mpv/torrserver_state.json` |

```json
{
  "066cc12b13d99c498b192ae75cbf07c904257283": {
    "index": 12,
    "ep": 12,
    "title": "[Era-raws] ... - 12 [1080p].mkv",
    "updated": 1795175364
  }
}
```

`index` is the file index inside the torrent. Edit it to jump to a specific
episode, or delete the file to forget everything.

## Troubleshooting

| Symptom | Fix |
|---|---|
| `TorrServer not found` OSD | Set `exe=` in `script-opts/torrserver.conf` |
| `TorrServer rejected the torrent` | Server version too old, or the file is not a valid torrent |
| `Buffering …` for minutes | Torrent has few seeders; raise `gate_timeout`, check the server log |
| Starts on the wrong episode | Edit/delete the state file (see above) |
| Episodes still skip | Check the log for `episode failed` lines: `mpv --msg-level=torrserver=debug` |
| No history for ordinary files | Intended: watch-later is enabled for torrent streams only |

## Limitations

- Single-file torrents work; they simply have no episodes to resume.
- Episode detection relies on file names (`S01E05`, `- 05`, `Ep05`); if numbers
  are not parseable, the server's alphabetical order is kept.
- `gate_*` waits block mpv's script thread — the window stays responsive but the
  OSD shows progress instead of a picture.
- Tested on Windows 10 with mpv 0.40 and TorrServer MatriX.134.

## License

MIT — see [LICENSE](LICENSE).

TorrServer is a separate project under its own license; this script only talks to
its HTTP API.
