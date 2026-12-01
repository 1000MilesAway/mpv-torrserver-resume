-- torrserver.lua — play .torrent / magnet links in mpv through TorrServer,
-- continuing from the episode you actually watched.
--
-- Why it is written this way (each point was a real bug in naive versions):
--
--  * Episode memory lives in this script's own state file, not in TorrServer's
--    /viewed list. /viewed records every file the player ever *requested*,
--    including episodes that failed to open and were skipped, so "last watched"
--    derived from it drifts to a random episode and stays there.
--  * A torrent file is only handed to mpv after the server actually returns
--    bytes for it (Range probe). Otherwise mpv gets an empty response, treats
--    the episode as broken, and silently advances to the next playlist entry —
--    a skip cascade through the whole season.
--  * The start entry is selected with `playlist-start`, so mpv never opens
--    entry 0 on its way to the episode you wanted (that stray request used to
--    mark episode 1 as watched on every launch).
--  * If an episode still fails to open, the script replays that same episode
--    instead of letting mpv move on.
--
-- Options: script-opts/torrserver.conf (see opts table below).

local utils = require 'mp.utils'
local msg = require 'mp.msg'

local opts = {
    -- TorrServer HTTP endpoint
    server = 'http://127.0.0.1:8090',
    -- Path to the TorrServer executable (Windows autostart). Leave empty for
    -- auto-detection; set autostart=no if the server runs as a service.
    exe = '',
    -- Working directory for the server (-d); defaults to the exe's folder
    exe_dir = '',
    autostart = true,
    -- Seconds to wait for the first bytes of the target episode
    gate_timeout = 300,
    -- Bytes that count as "the episode is ready"
    gate_bytes = 524288,
    -- Seconds of actual playback before an episode is remembered
    remember_after = 15,
    -- Replays of a failed episode before giving up
    retries = 2,
}
(require 'mp.options').read_options(opts, 'torrserver')

local is_windows = (os.getenv('OS') or ''):lower():find('windows') ~= nil

local function expand(p)
    local ok, r = pcall(function() return mp.command_native({ 'expand-path', p }) end)
    return ok and r or nil
end

local STATE_PATH = expand('~~state/torrserver_state.json') or 'torrserver_state.json'
local LEGACY_STATE_PATH = expand('~~/torrserver_state.json')

-- ───────────────────────────── helpers ─────────────────────────────

local function run(args)
    return mp.command_native({ name = 'subprocess', args = args,
                               capture_stdout = true, capture_stderr = true,
                               playback_only = false })
end

local function sleep_ms(ms)
    if is_windows then
        run({ 'powershell', '-NoProfile', '-Command',
              'Start-Sleep -Milliseconds ' .. tostring(ms) })
    else
        run({ 'sleep', string.format('%.3f', ms / 1000) })
    end
end

local function curl(timeout, ...)
    local r = run({ 'curl', '-s', '-f', '--max-time', tostring(timeout), ... })
    if r.status ~= 0 then return nil end
    return r.stdout
end

local function server_alive()
    return run({ 'curl', '-s', '-f', '--max-time', '3', opts.server .. '/echo' }).status == 0
end

local function find_exe()
    if opts.exe ~= '' then
        local f = io.open(opts.exe, 'r')
        if f then f:close() return opts.exe end
        msg.warn('configured torrserver exe not found: ' .. opts.exe)
    end
    if os.getenv('TORRSERVER_EXE') then
        local f = io.open(os.getenv('TORRSERVER_EXE'), 'r')
        if f then f:close() return os.getenv('TORRSERVER_EXE') end
    end
    local home = os.getenv('USERPROFILE') or os.getenv('HOME') or ''
    local candidates = {
        home .. '\\Desktop\\torr_server\\TorrServer-windows-386.exe',
        home .. '\\Desktop\\torr_server\\TorrServer-windows-amd64.exe',
        home .. '\\torrserver\\TorrServer-windows-386.exe',
        (os.getenv('LOCALAPPDATA') or '') .. '\\Programs\\TorrServer\\TorrServer-windows-386.exe',
        (os.getenv('LOCALAPPDATA') or '') .. '\\TorrServer\\TorrServer-windows-386.exe',
        '/usr/bin/torrserver', '/usr/local/bin/torrserver',
        home .. '/torrserver/TorrServer',
    }
    for _, p in ipairs(candidates) do
        local f = io.open(p, 'r')
        if f then f:close() return p end
    end
    return nil
end

local function server_running()
    if not is_windows then return false end
    local exe = find_exe()
    if not exe then return false end
    local name = exe:match('[^/\\]+$') or exe
    local r = run({ 'tasklist', '/FI', 'IMAGENAME eq ' .. name, '/NH' })
    return r.stdout ~= nil and r.stdout:find(name:sub(1, 12), 1, true) ~= nil
end

local function ensure_server()
    if server_alive() then return true end
    if opts.autostart == false then
        msg.error('TorrServer is not responding at ' .. opts.server)
        return false
    end
    local exe = find_exe()
    if not exe then
        msg.error('TorrServer executable not found — set exe= in script-opts/torrserver.conf')
        mp.osd_message('TorrServer not found.\nSet exe= in script-opts/torrserver.conf', 8)
        return false
    end
    local dir = (opts.exe_dir ~= '') and opts.exe_dir or (exe:match('^(.*)[/\\][^/\\]+$') or '.')
    mp.osd_message('Starting TorrServer...', 10)
    if not server_running() then
        mp.command_native({ name = 'subprocess', args = { exe, '-d', dir },
                            detach = true, playback_only = false })
    end
    for _ = 1, 20 do
        sleep_ms(500)
        if server_alive() then return true end
    end
    return false
end

local function base64(s)
    local b = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/'
    return ((s:gsub('.', function(x)
        local r, byte = '', x:byte()
        for i = 8, 1, -1 do r = r .. (byte % 2 ^ i - byte % 2 ^ (i - 1) > 0 and '1' or '0') end
        return r
    end) .. '0000'):gsub('%d%d%d?%d?%d?%d?', function(x)
        if #x < 6 then return '' end
        local c = 0
        for i = 1, 6 do c = c + (x:sub(i, i) == '1' and 2 ^ (6 - i) or 0) end
        return b:sub(c + 1, c + 1)
    end) .. ({ '', '==', '=' })[#s % 3 + 1])
end

local function add_torrent(path)
    local out
    if path:match('^magnet:') then
        -- body goes through a file: magnet dn= may contain non-ASCII, which
        -- curl mangles when it arrives on the command line
        local tmp = (os.getenv('TEMP') or os.getenv('TMPDIR') or '.') .. '/mpv-torrserver.json'
        local f = io.open(tmp, 'wb')
        if not f then return nil end
        f:write(utils.format_json({ action = 'add', link = path, save_to_db = true }))
        f:close()
        out = curl(60, '-X', 'POST', '-H', 'Content-Type: application/json',
                   '--data-binary', '@' .. tmp, opts.server .. '/torrents')
        os.remove(tmp)
        local info = out and utils.parse_json(out)
        return info and info.hash
    end

    -- upload the .torrent file itself
    out = curl(60, '-F', 'file=@' .. path, '-F', 'save=true', opts.server .. '/torrent/upload')
    if not out and is_windows then
        -- curl cannot always open a path with non-ASCII characters on Windows;
        -- copy it to a plain temp name via PowerShell, then upload that
        local tmp = (os.getenv('TEMP') or '.') .. '\\mpv-torrserver.torrent'
        local src = "[Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('" ..
                    base64(path) .. "'))"
        local r = run({ 'powershell', '-NoProfile', '-Command',
                        'Copy-Item -LiteralPath (' .. src .. ") -Destination '" .. tmp .. "' -Force" })
        if r.status ~= 0 then return nil end
        out = curl(60, '-F', 'file=@' .. tmp, '-F', 'save=true', opts.server .. '/torrent/upload')
        os.remove(tmp)
    end
    local info = out and utils.parse_json(out)
    return info and info.hash
end

-- ────────────────────────────── state ──────────────────────────────

local state = {}

local function load_state(path)
    local f = io.open(path, 'r')
    if not f then return false end
    local txt = f:read('*a')
    f:close()
    local ok, parsed = pcall(utils.parse_json, txt)
    if ok and type(parsed) == 'table' then
        state = parsed
        return true
    end
    return false
end

local function save_state()
    local f = io.open(STATE_PATH, 'w')
    if not f then
        msg.warn('cannot write ' .. STATE_PATH)
        return
    end
    f:write(utils.format_json(state))
    f:close()
end

if not load_state(STATE_PATH) and LEGACY_STATE_PATH then
    if load_state(LEGACY_STATE_PATH) then save_state() end
end

-- ───────────────────── playlist and episode order ─────────────────────

-- episode number from a file name: S01E05, " - 05 ", "05 [1080p]"
local function episode_number(title)
    local n = title:match('%-%s*(%d+)%s*%[')        -- " - 05 [1080p..."
        or title:match('[Ss]%d*[Ee](%d+)')          -- S01E05
        or title:match('[Ee]p?%.?%s*(%d+)')         -- Ep05 / Episode 5
        or title:match('%-%s*(%d+)%s*$')            -- " - 05"
    return tonumber(n)
end

local function parse_playlist(text)
    local items, title = {}, nil
    for line in text:gmatch('[^\r\n]+') do
        if line:match('^#EXTINF') then
            title = line:match(',(.*)$') or ''
        elseif line:match('^https?://') then
            local index = tonumber(line:match('[?&]index=(%d+)'))
            if index then
                items[#items + 1] = {
                    url = line, index = index,
                    title = (title or ('index ' .. index)):gsub('^%s+', ''),
                }
            end
            title = nil
        end
    end
    return items
end

-- TorrServer sorts files by name; re-sort by episode number just in case.
-- If not every file has a recognizable number, keep the server's order.
local function order_episodes(items)
    local ok = true
    for _, it in ipairs(items) do
        if not episode_number(it.title) then ok = false break end
    end
    if not ok then return items end
    local ordered = {}
    for i, it in ipairs(items) do ordered[i] = { it = it, n = episode_number(it.title), i = i } end
    table.sort(ordered, function(a, b)
        if a.n == b.n then return a.i < b.i end
        return a.n < b.n
    end)
    local out = {}
    for i, o in ipairs(ordered) do out[i] = o.it end
    return out
end

local function playlist_text(items)
    local t = { '#EXTM3U' }
    for _, it in ipairs(items) do
        t[#t + 1] = '#EXTINF:0,' .. it.title
        t[#t + 1] = it.url
    end
    return table.concat(t, '\n') .. '\n'
end

-- ───────────── readiness: real bytes, not just a status code ─────────────

local function probe_bytes(url, bytes, timeout)
    local r = run({ 'curl', '-s', '-o', (is_windows and 'NUL' or '/dev/null'),
                    '--max-time', tostring(timeout),
                    '-r', '0-' .. tostring(bytes - 1),
                    '-w', '%{size_download}',
                    '-A', 'mpv 0.40', url })
    return math.floor(tonumber(r.stdout or '0') or 0)
end

-- True once the server serves the beginning of the file. Every probe also
-- keeps the torrent alive and pulls exactly the pieces this episode needs.
local function wait_ready(item, label)
    local deadline = os.time() + opts.gate_timeout
    local need = math.floor(opts.gate_bytes * 0.9)
    local best, started = 0, os.time()
    while os.time() < deadline do
        local got = probe_bytes(item.url, opts.gate_bytes, 45)
        if got > best then best = got end
        if got >= need then return true end
        local pct = math.min(99, math.floor((os.time() - started) /
                          math.max(1, opts.gate_timeout) * 100))
        mp.osd_message(('Buffering %s — %d%%'):format(label, pct), 5)
        sleep_ms(3000)
    end
    msg.warn(('server returned no data for %s (%d bytes)'):format(label, best))
    return false
end

-- ───────────────────────────── main logic ─────────────────────────────

local torr = { active = false, hash = nil, items = nil, saved_at = 0, last_eof = nil }

-- current playlist entry — only while one of our torrent streams is playing
local function current_item()
    if not torr.active or not torr.items then return nil end
    local path = mp.get_property('path', '')
    if not (path:find('/stream/', 1, true) and path:find(torr.hash or '', 1, true)) then
        return nil
    end
    local pos = mp.get_property_number('playlist-pos')
    if not pos or pos < 0 then return nil end
    return torr.items[pos + 1], pos
end

local function remember()
    local it = current_item()
    if not it or not torr.hash then return end
    local prev = state[torr.hash]
    if prev and prev.index == it.index then return end
    state[torr.hash] = {
        index = it.index,
        title = it.title,
        ep = episode_number(it.title),
        updated = os.time(),
    }
    save_state()
    msg.info(('remembered episode for %s: %s'):format(torr.hash:sub(1, 8), it.title))
end

mp.observe_property('time-pos', 'number', function(_, v)
    if not v or not torr.active then return end
    local now = os.time()
    if v >= opts.remember_after and now - torr.saved_at > 30 then
        torr.saved_at = now
        remember()
    end
end)

mp.register_event('shutdown', function()
    if torr.active then remember() end
end)

-- episode finished on its own: treat the next one as current right away
mp.register_event('file-loaded', function()
    local _, pos = current_item()
    if pos and torr.last_eof and pos == torr.last_eof + 1 then
        torr.last_eof = nil
        torr.saved_at = os.time()
        remember()
    end
end)

-- watch-later (resume inside an episode) makes sense for torrent streams only;
-- ordinary files should not leave history entries behind.
mp.register_event('file-loaded', function()
    local path = mp.get_property('path', '')
    local is_torr = path:find('/stream/', 1, true) ~= nil
                  and path:find(opts.server, 1, true) ~= nil
    mp.set_property('save-position-on-quit', is_torr and 'yes' or 'no')
end)

-- mpv silently advances to the next playlist entry when a file fails to open.
-- For a torrent that *is* "it skipped to a random episode", so replay the same
-- episode, and stop once retries are exhausted.
local started_pos, tries = nil, {}

mp.register_event('start-file', function()
    if not torr.active then return end
    local path = mp.get_property('stream-open-filename', '')
    if path:find('/stream/', 1, true) then
        started_pos = mp.get_property_number('playlist-pos')
    end
end)

mp.register_event('end-file', function(e)
    if not torr.active or not e.reason then return end

    if e.reason == 'eof' and started_pos ~= nil and started_pos >= 0 then
        torr.last_eof = started_pos
        return
    end
    if e.reason ~= 'error' then return end

    local pos = started_pos
    if pos == nil or pos < 0 then return end
    local it = torr.items[pos + 1]
    if not it then return end
    tries[pos] = (tries[pos] or 0) + 1
    if tries[pos] <= opts.retries then
        msg.warn(('episode failed (%s), replay %d/%d')
                 :format(tostring(e.error), tries[pos], opts.retries))
        mp.osd_message('Episode did not open, retrying…', 4)
        mp.add_timeout(3, function()
            if torr.active then mp.set_property_number('playlist-pos', pos) end
        end)
    else
        msg.error('episode failed after retries: ' .. it.title)
        mp.osd_message('Could not open: ' .. it.title, 10)
        mp.commandv('stop')
    end
end)

mp.add_hook('on_load', 50, function()
    local path = mp.get_property('stream-open-filename', '')
    if not (path:match('^magnet:') or path:lower():match('%.torrent$')) then return end

    if not ensure_server() then
        mp.osd_message('TorrServer is not running', 5)
        return
    end

    mp.osd_message('Adding torrent...', 60)
    local hash = add_torrent(path)
    if not hash then
        mp.osd_message('TorrServer rejected the torrent', 5)
        return
    end

    mp.osd_message('Fetching file list...', 120)
    local m3u = curl(120, opts.server .. '/stream?link=' .. hash .. '&m3u')
    if not m3u or not m3u:find('&play', 1, true) then
        mp.osd_message('No video in this torrent, or the server did not answer', 5)
        return
    end

    local items = order_episodes(parse_playlist(m3u))
    if #items == 0 then
        mp.osd_message('No video in this torrent', 5)
        return
    end

    -- which episode: from our own state, otherwise the first one
    local saved = state[hash]
    local pos = 1
    if saved and saved.index then
        for i, it in ipairs(items) do
            if it.index == saved.index then pos = i break end
        end
    end
    local item = items[pos]
    local label = item.title:gsub('%s*%[.-%]%s*$', '')

    -- a slow torrent start must not look like a broken file
    mp.set_property_number('network-timeout', 600)
    mp.set_property('cache', 'yes')
    mp.set_property_number('demuxer-readahead-secs', 30)

    if not wait_ready(item, label) then
        mp.osd_message('No data from TorrServer: ' .. label .. '\nStarting anyway', 8)
    end

    torr.active, torr.hash, torr.items = true, hash, items
    tries = {}

    -- playlist-start picks the episode before mpv opens anything, so entry 0
    -- is not loaded "on the way" and does not pollute history
    mp.set_property_number('playlist-start', pos - 1)
    mp.set_property('stream-open-filename', 'memory://' .. playlist_text(items))
end)
