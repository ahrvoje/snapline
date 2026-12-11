-- snapline - fast async git status prompt renderer for clink
--         by Hrvoje Abraham ahrvoje@gmail.com

-- Legend:  conflicted=' 󱐋N'      ahead=' ⇡N'   behind=' ⇣N'   diverged=' ⇕⇡A⇣B'   tracked=' ?N'
--            modified=' !N'     staged=' +N'  deleted=' XN'  untracked=' ??N'    stashed=' ≡N'  renamed=' »N'
--          '⇡?' upstream set but ahead/behind unknown (upstream gone or ahead_behind=false)
--          '…' first status for this repo is still collecting     '~Nd' time since last fetch
--          '≥N' status entry limit reached (shown counts are lower bounds)
--          'git?' Git collection failed
--          'async-off' Clink prompt.async is disabled, so blocking Git is suppressed
-- In-progress git state indicator (yellow unicode char): rebase/am/merge/cherry-pick/revert/bisect;
-- rebase/am operations include progress when Git exposes it, e.g. Ri3/12.
-- Repository markers: LOCK=index lock, sh=shallow, sp=sparse, wt=linked worktree, sub=submodule.
-- Exit code marker: red '✗N >' when the last command failed (negative codes shown as hex NTSTATUS)
-- Type 'snapline-legend' at the prompt to print the glyph legend for the active config.
-- Type 'snapline-bench' at the prompt to benchmark Clink git API calls vs snapline alternatives.

-- No-op outside the Clink prompt runtime (Clink 1.7.0 or newer).  Every API
-- used below is checked here once, so the rest of the file needs no guards.
local invocation, probe_key, probe_count = ...
if invocation ~= 'snapline metadata' and not (clink and git and settings and console and io.popenyield and os.findfiles
    and clink.promptfilter and clink.promptcoroutine and clink.refilterprompt and clink.onbeginedit and clink.onendedit
    and clink.onfilterinput and clink.getclinkprompt and clink.runcoroutineuntilcomplete
    and clink.setcoroutineinterval and clink.setcoroutinename and clink.runonmain
    and git.makecommand and path and path.normalise and path.getdirectory and path.join
    and os.isdir and os.getfullpathname and os.getdrivetype and os.geterrorlevel and os.getalias and os.isfile and os.getcwd
    and os.setenv and os.createguid and os.getpid and CLINK_EXE and console.cellcount) then
    return
end

local clock  = os.clock      -- Clink clock returning seconds with us precision
local concat = table.concat
local floor  = math.floor
local format = string.format
local getenv = os.getenv
local date   = os.date

local config = {
    -- Nerd Fonts tables: https://www.nerdfonts.com/cheat-sheet
    --
    -- 30.08.2025. Clink uses Lua 5.2 which doesn't support Unicode literals
    -- It can use UTF-8, so conversion from UTF-16 to UTF-8 is presented
    --
    -- Python convert UTF-16 to UTF-8 and back for branch symbol 
    --     list(''.encode('utf-8'))          >  [238, 130, 160]
    --     bytes([238, 130, 160]).decode('utf-8')  >  ''
    --
    -- For non-BMP glyphs contaning more than 4 unicode digits
    --     list('\U000f140b'.encode('utf-8'))           >  [243, 177, 144, 139]
    --     bytes([243, 177, 144, 139]).decode('utf-8')  >  '\U000f140b'

    branch_symbol = '\238\130\160',  -- UTF-8 code for branch glyph, UTF-16 is 'e0a0'
    error_symbol = '✗',              -- prefix of the nonzero exit code marker in left prompt
    color = {
        -- https://invisible-island.net/xterm/ctlseqs/ctlseqs.html
        -- '\x1b' is hex ASCII 27 for Esc, '[' is Control Sequence Introducer (CSI)
        -- CSI Pm m, Ps = 3 3  =>  Set foreground color to Yellow.
        -- CSI Pm m, Ps = 3 2  =>  Set foreground color to Green.
        venv  = '\x1b[33m',             -- yellow
        state = '\x1b[33m',             -- yellow
        clean = '\x1b[32m',             -- green
        -- Ps = 3 8 : 2 : Pi : Pr : Pg : Pb  =>  Set foreground color
        -- using RGB values. If xterm is not compiled with direct-color
        -- support, it uses the closest match in its palette for the
        -- given RGB Pr/Pg/Pb. The color space identifier Pi is ignored.
        dirty = '\x1b[38;2;200;90;90m', -- red
        -- Ps = 3 8 : 5 : Ps  =>  Set foreground color to Ps, using indexed color.
        took  = '\x1b[38;5;242m',       -- gray (bright black)
        now   = '\x1b[38;5;109m',       -- dim cyan
        -- Ps = 0  =>  Normal (default), VT100.
        reset = '\x1b[0m',
    },
    -- https://chrisant996.github.io/clink/clink.html#git.getstatus
    status_format = {
        diverged   = '⇕',    -- if ahead and behind at the same time
        ahead      = '⇡%d',
        behind     = '⇣%d',
        ab_unknown = '⇡?',   -- upstream configured but counts unknown (gone or ahead_behind=false)
        failed     = 'git?', -- collection failed; the last result is unverified
        pending    = '…',    -- shown while the first status for a repo is still collecting
        truncated  = '≥%d',  -- status entry limit reached; counts are lower bounds
        async_off  = 'async-off', -- prompt.async=false: never block by falling back to io.popen
        fetch_age  = '~%s',  -- time since last fetch, e.g. '~3d'
        conflicted = '\243\177\144\139%d',  -- UTF-8 code for thunder glyph, UTF-16 is 'f140b'
        staged     = '+%d',
        modified   = '!%d',
        renamed    = '»%d',
        deleted    = 'X%d',
        tracked    = '?%d',
        untracked  = '??%d',
        stashed    = '≡%d',
    },
    -- https://github.com/chrisant996/clink/blob/master/clink/app/scripts/git.lua#L732
    -- rebase-i rebase-m rebase am am/rebase merging cherry-picking reverting bisecting
    action_symbol = {
        rebase_i       = 'Ri',
        rebase_m       = 'Rm',
        rebase         = '\239\129\162',      -- UTF-16 is 'f062'
        am             = '\238\172\156',      -- UTF-16 is 'eb1c'
        am_rebase      = 'amR',
        merge          = '\243\176\189\156',  -- documented Clink action name
        merging        = '\243\176\189\156',  -- UTF-16 is 'f0f5c'
        cherry_pick    = '\238\138\155',
        cherry_picking = '\238\138\155',      -- UTF-16 is 'e29b'
        revert         = '\239\129\160',
        reverting      = '\239\129\160',      -- UTF-16 is 'f060'
        bisect         = '\243\176\135\148',
        bisecting      = '\243\176\135\148',  -- UTF-16 is 'f01d4'
        unknown        = '?',
    },
    -- Exceptional repository state.  Empty strings hide individual markers.
    repo_state_symbol = {
        index_lock = 'LOCK',
        shallow    = 'sh',
        sparse     = 'sp',
        worktree   = 'wt',
        submodule  = 'sub',
    },
    -- Seconds between full untracked-file scans.  Between full scans, Snapline
    -- uses "git status -uno" and reuses the last untracked count.  Set to 0 to
    -- scan untracked files every time, or false to disable untracked counts.
    untracked_refresh_interval = 2.0,
    -- Bound parsing work for pathological repositories.  Counts become lower
    -- bounds and the truncated marker is shown after this many changed paths.
    -- Set 0 or false to parse every entry (not recommended for interactive use).
    status_entry_limit = 100000,
    -- False ignores dirt inside submodule worktrees but still reports when a
    -- submodule HEAD differs from the commit recorded by the superproject.
    status_include_submodules = false,
    -- Ahead/behind counts require walking commit history; on long-diverged
    -- branches in big repos this can dominate status time.  Set false to add
    -- --no-ahead-behind: status shows '⇡?' when the branch differs from its
    -- upstream instead of exact counts.
    ahead_behind = true,
    profile = false,
    -- Enter on input that provably can't change git state reuses the last
    -- status without spawning git: a blank line always qualifies, and with
    -- reuse_neutral_commands also read-only commands (cls, dir, git log, ...)
    -- with no redirection.  The status is still refreshed when older than
    -- this many seconds to catch changes made from other terminals.
    -- Set 0 to always refresh.
    blank_input_reuse_age = 10.0,
    reuse_neutral_commands = true,
    -- While idle at the prompt, watch a handful of .git files (HEAD, index,
    -- packed-refs, stash log, FETCH_HEAD, ...) and refresh the status when
    -- they change, so commits made from other terminals or editors show up
    -- without pressing Enter. A periodic full check also catches ordinary
    -- file edits and repositories created in an ancestor directory.
    watch_repo = true,
    watch_interval = 2.0,
    -- Network filesystem metadata calls can block the input thread.  Git
    -- integration is therefore local-only by default; opt in explicitly when
    -- status fidelity on UNC/mapped network drives is worth the latency risk.
    enable_remote_repos = false,
    watch_remote_repo = false,
    -- Preserve high-value Git status on narrow terminals by progressively
    -- dropping ancillary right-prompt fields instead of losing everything.
    adaptive_right_prompt = true,
    right_prompt_min_gap = 4,
    -- Render status glyphs dimmed while an async refresh is pending, so
    -- stale info is visually distinct.  Color is restored when it lands.
    dim_stale_status = true,
    -- Show last exit code in the left prompt when nonzero, e.g. '✗1 >'.
    -- Negative codes are shown as hex NTSTATUS, e.g. '✗0xC0000005 >'.
    -- Requires Clink setting 'cmd.get_errorlevel' (on by default).
    errorlevel_indicator = true,
    -- When the upstream is '<remote>/<current branch>' show only '<remote>',
    -- the full upstream name is shown only when it actually differs.
    abbreviate_upstream = true,
    -- Show a dim '~<age>' after the upstream when FETCH_HEAD is older than
    -- this many seconds - a reminder that ahead/behind counts may be
    -- outdated.  Set false to disable.
    fetch_age_min = 259200,  -- 3 days
    -- Hide last-command durations below this many seconds.  Default 0 shows
    -- every submitted line, including an exact zero as '0ms'.
    min_duration_display = 0.0,
    -- Print a one-time hint when git status is repeatedly slow and
    -- core.fsmonitor is not enabled for the repo.
    fsmonitor_hint = true,
    fsmonitor_hint_threshold = 0.080,  -- seconds; status slower than this is 'slow'
    fsmonitor_hint_count = 5,          -- consecutive slow statuses before hinting
}

-- Messages printed once, at the next prompt boundary (never mid-edit, where
-- printing would corrupt the input line): config warnings, the fsmonitor
-- hint, and internal errors that would otherwise fail silently.
local notes = {}
local function note(message)
    notes[#notes + 1] = message
end

-- Optional config overrides from a wrapper script (or test harness) that
-- defines the global 'snapline_config' table before this file loads.  Nested
-- display tables are merged so changing one glyph/color cannot erase all of
-- the other required defaults.
do
    local function warn(message)
        note('snapline config: ' .. message)
    end
    local OPTIONAL_NUMBER = { untracked_refresh_interval = true, status_entry_limit = true, fetch_age_min = true }
    local NESTED = { color = true, status_format = true, action_symbol = true, repo_state_symbol = true }
    local FORMAT_SAMPLE = {
        ahead = 1, behind = 1, conflicted = 1, staged = 1, modified = 1, renamed = 1,
        deleted = 1, tracked = 1, untracked = 1, stashed = 1, fetch_age = '1d', truncated = 1,
    }
    local function expected(key, default)
        if key == 'watch_interval' then return 'a number of at least 0.05 seconds' end
        if OPTIONAL_NUMBER[key] then return 'a non-negative number or false' end
        return type(default) == 'number' and 'a non-negative number' or type(default)
    end
    local function accepts(key, value, default)
        if OPTIONAL_NUMBER[key] and value == false then return true end
        if type(value) ~= type(default) then return false end
        return type(default) ~= 'number' or value >= (key == 'watch_interval' and 0.05 or 0)
    end
    local function merge_nested(key, value)
        local defaults = config[key]
        for nested_key, nested_value in pairs(value) do
            local default = defaults[nested_key]
            if default == nil then
                warn(format('unknown option %s.%s ignored', key, tostring(nested_key)))
            elseif type(nested_value) ~= type(default) then
                warn(format('%s.%s must be %s; override ignored', key, nested_key, type(default)))
            elseif key == 'status_format' and FORMAT_SAMPLE[nested_key] and
                not pcall(format, nested_value, FORMAT_SAMPLE[nested_key]) then
                warn(format('%s.%s is not a valid format string; override ignored', key, nested_key))
            else
                defaults[nested_key] = nested_value
            end
        end
    end

    local overrides = rawget(_G, 'snapline_config')
    if overrides ~= nil and type(overrides) ~= 'table' then
        warn('snapline_config must be a table; overrides ignored')
    elseif overrides then
        for key, value in pairs(overrides) do
            local default = config[key]
            if default == nil then
                warn(format('unknown option %q ignored', tostring(key)))
            elseif NESTED[key] then
                if type(value) == 'table' then
                    merge_nested(key, value)
                else
                    warn(format('%s must be a table; override ignored', key))
                end
            elseif accepts(key, value, default) then
                config[key] = value
            else
                warn(format('%s must be %s; override ignored', key, expected(key, default)))
            end
        end
    end
end

-- ===== small helpers =====

local function trim(s)
    -- Matching a minimal capture before %s*$ retries every suffix of a long
    -- run of internal spaces. Locate each edge independently in linear time.
    local first = s and s:find('%S')
    return first and s:sub(first, s:match('^.*()%S')) or nil
end

local function git_count(s)
    -- Clink's Windows Lua rejects integers outside signed 32-bit range in %d.
    local n = s and #s <= 10 and s:match('^%d+$') and tonumber(s)
    return n and n <= 2147483647 and n or nil
end

local function basename(p)
    -- Matching the final component with an unanchored end pattern retries
    -- every suffix of a long component. Start from the last separator instead.
    return p and (p:match('^.*[/\\]([^/\\]+)') or p:match('^[^/\\]+')) or nil
end

local function join(...)
    return concat({ ... }, '\\')
end

local function path_key(p)
    -- Includes can differ only in case on a case-sensitive NTFS directory.
    return p and path.normalise(p):gsub('^%a:', string.upper) or ''
end

local function repo_key(gd, common, root, index)
    -- Git supplies canonical paths. Preserve case for case-sensitive NTFS directories.
    return table.concat({gd or '', common or gd or '', root or '', index or ''}, '\0')
end

-- true when any given path is on a network drive
-- os.getdrivetype classifies only a UNC path or a volume root: 'Z:\' is
-- 'remote', but 'Z:\work' is 'invalid'.  Always ask about the root.
local probe
local drive_types = {}
local function any_remote(...)
    for i = 1, select('#', ...) do
        local p = select(i, ...)
        if p then
            local full = p:match('^%a:') and p or os.getfullpathname(p) or p
            local drive = full:match('^%a:') or full:match('^[/\\][/\\]%?[/\\](%a:)')
            -- UNC and device namespaces need no network lookup. GetDriveType
            -- itself can touch a volume, so ask the child about drive roots.
            if not drive then return true end
            drive = drive:upper()
            local entry = drive_types[drive]
            if not entry or clock() >= entry.expires then
                entry = {kind = probe({'drive', drive}), expires = clock() + 2}
                drive_types[drive] = entry
            end
            if entry.kind == 'remote' then return true end
        end
    end
    return false
end

-- Exact comparison, except for the drive letter: cmd keeps it as typed
-- ('c:\repo') while Git reports the canonical form ('C:\repo').
local function same_path(a, b)
    return a == b or (type(a) == 'string' and type(b) == 'string' and
        a:sub(2) == b:sub(2) and a:sub(1, 1):lower() == b:sub(1, 1):lower())
end

local function on_main_thread()
    local _, is_main = coroutine.running()
    return is_main
end

-- yield to the coroutine scheduler, but only when actually inside a coroutine
-- (snapline-bench runs the same code paths on the main thread)
local function maybe_yield()
    if not on_main_thread() then coroutine.yield() end
end

local function clink_lua_command(source)
    -- cmd strips an opening quote in /c commands with multiple quoted words.
    -- Lead with stderr redirection so both the executable and -e stay quoted.
    -- Only pass static single-line Lua without cmd expansions (%, ! or ").
    if not CLINK_EXE or source:find('[%%!"\r\n]') then return nil end
    local args = ' lua -E -e "' .. source .. '"'
    if not CLINK_EXE:find('[%%!]') then return '2>nul "' .. CLINK_EXE .. '"' .. args end
    -- Expand the path exactly once, in cmd's last active expansion phase.
    -- The first character of an absolute path is safe to compare in both
    -- modes. Set the value from Clink for every launch, including after set.
    if not os.setenv('SNAPLINE_CLINK_EXE', CLINK_EXE) then return nil end
    return 'if "!SNAPLINE_CLINK_EXE:~0,1!"=="%SNAPLINE_CLINK_EXE:~0,1%" ' ..
        '(2>nul "!SNAPLINE_CLINK_EXE!"' .. args .. ') else (2>nul "%SNAPLINE_CLINK_EXE%"' .. args .. ')'
end

-- The exit-status callback owns the handle in a Clink coroutine. The
-- synchronous benchmark gets a regular file instead. Close exactly once,
-- including when a parser stops at a limit, yields, or raises an error.
local function read_command(cmd, mode, reader)
    local f, close = io.popenyield(cmd, mode)
    if not f then return nil end
    local ok, result
    if type(reader) == 'function' then ok, result = pcall(reader, f)
    else ok, result = pcall(f.read, f, reader) end
    local success, _, code
    if close then success, _, code = close() else success, _, code = f:close() end
    if ok and success then return result end
    return nil, code, ok and result or nil
end

local FIND_FLAGS = { files = true, dirs = true, hidden = true, system = true, dirsuffix = false }
local function file_info(p)
    local ff = os.findfiles(p, 2, FIND_FLAGS)
    if not ff then return nil end
    local item = ff:next()
    ff:close()
    return item
end

-- 'size:mtime' identity stamp for files whose content never needs reading.
-- Clink mtimes have one-second precision, so refs and the index use content
-- fingerprints below instead.
local function file_stamp(p)
    local item = file_info(p)
    return item and ((item.size or 0) .. ':' .. (item.mtime or 0)) or '-'
end

-- Content identity for small Git state files, or '-' when unreadable.  For
-- large files only the tail is needed: Git's index ends in an object
-- checksum, stash updates affect the last reflog entry, and reftable stack
-- updates affect tables.list's tail.
local function file_sample(p, tail_bytes)
    local f = io.open(p, 'rb')
    if not f then return '-' end
    local size = f:seek('end')
    local content = size and f:seek('set', size > tail_bytes and size - tail_bytes or 0) and (f:read(tail_bytes) or '')
    f:close()
    return content and (size .. ':' .. content) or '-'
end

local function fmt_duration(s)
    -- clock precision 1e-6
    if s == nil then return '' end
    if s <= 0 then return '0ms' end

    -- round to the display unit first so rollover can't render '1000µs' or '1m60s'
    if s < 1e-3 then
        local us = floor(s*1000000 + 0.5)
        if us == 0 then return '0ms' end
        if us < 1000 then return format('%dµs', us) end
        s = us * 1e-6
    end
    if s < 1 then
        local ms = floor(s*1000 + 0.5)
        if ms < 1000 then return format('%dms', ms) end
        s = ms * 1e-3
    end
    if s < 60 then
        local sec = format('%.2f', s)
        if sec ~= '60.00' then return sec .. 's' end
        s = 60
    end

    local total = floor(s + 0.5)
    local m, r = floor(total/60), total % 60
    if m < 60 then return format('%dm%ds', m, r) end

    local h = floor(m/60)
    return format('%dh%dm%ds', h, m % 60, r)
end

-- ===== cache =====
-- Everything the prompt renders comes from here, so a render never touches
-- git or the filesystem.  Lifetimes are nested tables rather than lists of
-- fields: cache (per cwd) > repo (per repository identity) > status (per
-- branch).  Replacing a table resets exactly its lifetime, nothing can be
-- forgotten.

local function new_status()
    return {
        text = nil,              -- rendered glyphs; '' when clean, nil before the first status
        dirty_branch = nil, dirty_dir = nil,
        at = nil,                -- clock() when the shown status was collected
        upstream = nil, upstream_prompt = '',
        untracked_at = nil, untracked_count = 0, untracked_truncated = false,
        duration = '',           -- collection time, shown with config.profile
        failed = false,          -- the last refresh did not land; status stays dimmed
        retry = nil,             -- watcher retry of a failure: nil, due clock(), false when used
        unavailable = nil,       -- marker text while prompt.async is off
        baseline = nil,          -- repo signature the shown status corresponds to
    }
end

-- Bumped by anything that may change what git status would report: a
-- mutating input line, a change seen by the watcher, a new repository
-- identity.  A collection result is applied only when the version it
-- started with is still current.
local state_version = 0

local function new_repo(gd, common, root, index, submodule)
    local is_worktree = not same_path(common, gd)
    return {
        git_dir = gd, common_dir = common, root = root, index = index,
        key = repo_key(gd, common, root, index),
        is_worktree = is_worktree,
        is_submodule = submodule,
        remote = false,          -- cwd or git metadata on a network drive
        branch = nil,
        action = nil, action_step = nil, action_total = nil,
        state_prompt = '',       -- LOCK/sh/sp/wt/sub markers
        identity_stale = false,  -- rediscover git/common dir at the next prompt boundary
        stash_prompt = '',
        fetch_age_prompt = '',
        slow_count = 0,          -- consecutive slow statuses, for the fsmonitor hint
        status = new_status(),
    }
end

local function new_cache()
    return { cwd = '', venv = nil, python_prompt = '', repo = nil }
end
local cache = new_cache()
local pyvenv = {}                -- pyvenv.cfg probe cache; survives cache resets

local active = true              -- false while another .clinkprompt is selected
local own_refilter = false       -- Snapline caused the next filter pass; it is not a terminal resize
local session_refresh_started = false  -- one refresh decision per input line session
local last_input_neutral = false -- the last submitted line provably couldn't change git state
local last_start, last_dur_s     -- command duration measurement
local watcher = nil              -- this session's repo watcher coroutine
local SYNC_BUDGET = 0.050        -- seconds; a slower prompt boundary is reported once per folder
local slow_boundary = {}

-- ===== python environment =====

local function extract_python_version(s)
    -- Try each digit run once, even if an environment value has no dot.
    local major, minor = (s or ''):match('%f[%d](%d+)%.(%d+)')
    return major and (major .. '.' .. minor) or nil
end

local function normalize_env_name(s)
    s = trim(s)
    return s and trim(s:match('^%((.+)%)$') or s)
end

local PYVENV_PROBE_INTERVAL = 5.0
-- Read in another process: even an 8 KiB read from a local path can wait on
-- a cloud placeholder or a reparse point. The child inherits VIRTUAL_ENV, so
-- cmd never parses the path. Only ordinary local drive paths can reach open.
local PYVENV_SOURCE =
    "local p=os.getfullpathname(os.getenv('VIRTUAL_ENV') or ''); " ..
    "local d=p and p:match('^([A-Za-z]:)[/\\\\]'); " ..
    "if d and os.getdrivetype(d..'/')~='remote' then " ..
    "local f=io.open(p..'/pyvenv.cfg','rb'); if f then io.write(f:read(8192) or ''); f:close() end end"

-- venv name and python capsule from a single pass over the env vars
local function refresh_python_env()
    local virtual_env = getenv('VIRTUAL_ENV')
    local root = virtual_env and virtual_env ~= '' and os.getfullpathname(virtual_env) or nil
    if pyvenv.root ~= root then pyvenv = { root = root } end
    local conda_env   = normalize_env_name(getenv('CONDA_DEFAULT_ENV'))
    local pyenv       = normalize_env_name(getenv('PYENV_VERSION'))
    local uv_active   = getenv('UV_ACTIVE')

    cache.venv = normalize_env_name(getenv('VIRTUAL_ENV_PROMPT'))
        or basename(virtual_env)
        or normalize_env_name(getenv('CONDA_PROMPT_MODIFIER'))
        or conda_env
        or pyenv

    local source = nil
    local version = extract_python_version(getenv('PYTHON_VERSION')) or extract_python_version(getenv('UV_PYTHON'))
    if virtual_env and #virtual_env > 0 then
        source = uv_active and 'uv' or 'venv'
        version = pyvenv.version or version
    elseif conda_env then
        source = 'conda'
    elseif pyenv then
        source = 'pyenv'
        version = extract_python_version(pyenv) or version
    elseif uv_active then
        source = 'uv'
    end

    cache.python_prompt = source and
        (config.color.venv .. 'py' .. (version or '') .. ':' .. source .. config.color.reset) or ''
end

local function start_pyvenv_probe()
    local job = pyvenv
    if not job.root or not job.root:match('^%a:[/\\]') or
        (job.checked_at and clock() - job.checked_at < PYVENV_PROBE_INTERVAL) or
        not on_main_thread() or settings.get('prompt.async') == false then return end
    clink.promptcoroutine(function (async)
        -- Clink runs the filters again when this function returns. Another
        -- pass can use the mark while the child runs, so set it once more.
        own_refilter = true
        if not async or pyvenv ~= job or settings.get('prompt.async') == false then return end
        local command = clink_lua_command(PYVENV_SOURCE)
        if not command then return end
        local content = read_command(command, 'rb', 8192)
        own_refilter = true
        if pyvenv ~= job then return end
        local lines = '\n' .. (content or '')
        job.version = extract_python_version(lines:match('\n[ \t]*version[ \t]*=[ \t]*([^\r\n]+)') or
            lines:match('\n[ \t]*version_info[ \t]*=[ \t]*([^\r\n]+)'))
        job.checked_at = clock()
        refresh_python_env()
    end, 'snapline venv')
end

-- ===== repository identity, action and state =====

-- Git status supplies the authoritative branch. A small, ordinary HEAD lets
-- us watch its ref before the first status scan. Clink's getbranch reads the
-- entire file, which can stall the editor if HEAD is accidentally very large.
local function head_branch(stamp)
    local size, start = stamp:match('^(%d+):()')
    if not size or tonumber(size) > 1024 then return end
    local head = stamp:sub(start)
    local branch = head:match('^ref: refs/heads/(%S+)%s*$')
    if branch and branch ~= '.invalid' then return branch end
    local oid = head:match('^(%x+)%s*$')
    if oid and (#oid == 40 or #oid == 64) then return oid:sub(1, 7) end
end

-- Read action markers from the very same Git directory as the status.
-- git.getaction() would walk upward again from the coroutine's logical cwd.
local function progress(dir, name)
    local f = io.open(join(dir, name), 'rb')
    if not f then return end
    local digits = (f:read(32) or ''):match('^(%d+)%s*$')
    f:close()
    -- Git writes a positive int. An interrupted or damaged progress file
    -- must not feed an out-of-range value to the prompt's %d formatter.
    local n = tonumber(digits)
    if n and n > 0 and n <= 2147483647 then return n end
end

local function refresh_action(repo)
    local gd = repo.git_dir
    local merge, apply = join(gd, 'rebase-merge'), join(gd, 'rebase-apply')
    local action, step, total
    if os.isdir(merge) then
        action = os.isfile(join(merge, 'interactive')) and 'rebase-i' or 'rebase-m'
        step, total = progress(merge, 'msgnum'), progress(merge, 'end')
    elseif os.isdir(apply) then
        action = os.isfile(join(apply, 'rebasing')) and 'rebase'
            or (os.isfile(join(apply, 'applying')) and 'am' or 'am/rebase')
        step, total = progress(apply, 'next'), progress(apply, 'last')
    elseif os.isfile(join(gd, 'MERGE_HEAD')) then action = 'merging'
    elseif os.isfile(join(gd, 'CHERRY_PICK_HEAD')) then action = 'cherry-picking'
    elseif os.isfile(join(gd, 'REVERT_HEAD')) then action = 'reverting'
    elseif os.isfile(join(gd, 'BISECT_LOG')) then action = 'bisecting' end
    repo.action, repo.action_step, repo.action_total = action, step, total
end

local function refresh_state(repo)
    local symbols, color = config.repo_state_symbol, config.color
    local parts = {}
    local function add(on, symbol, sgr)
        if on and symbol ~= '' then parts[#parts + 1] = sgr .. symbol .. color.reset end
    end
    add(repo.index_lock, symbols.index_lock, color.dirty)
    add(repo.shallow, symbols.shallow, color.state)
    add(repo.sparse, symbols.sparse, color.state)
    add(repo.is_worktree, symbols.worktree, color.state)
    add(repo.is_submodule, symbols.submodule, color.state)
    repo.state_prompt = concat(parts, ' ')
end

-- dim '~3d' reminder that ahead/behind may be outdated when the last fetch
-- (FETCH_HEAD mtime) is older than config.fetch_age_min
local function refresh_fetch_age(repo, mtime)
    repo.fetch_age_prompt = ''
    local min_age = config.fetch_age_min
    if not min_age or min_age <= 0 then return end
    local age = mtime and os.time() - mtime
    if not age or age < min_age then return end
    -- fetch_age_min can be less than an hour: never round a real age to '~0h'.
    local text = age >= 86400 and format('%dd', floor(age / 86400)) or
        age >= 3600 and format('%dh', floor(age / 3600)) or
        age >= 60 and format('%dm', floor(age / 60)) or format('%ds', floor(age))
    repo.fetch_age_prompt = config.color.took .. config.status_format.fetch_age:format(text) .. config.color.reset
end

local function marker_exists(marker)
    return marker and (os.isdir(marker) or os.isfile(marker))
end

local function refresh_runtime_cache()
    local cwd = os.getcwd() or ''
    refresh_python_env()
    local env = table.concat({getenv('GIT_DIR') or '', getenv('GIT_WORK_TREE') or '',
        getenv('GIT_COMMON_DIR') or '', getenv('GIT_INDEX_FILE') or '',
        getenv('GIT_CEILING_DIRECTORIES') or ''}, '\0')
    local repo = cache.repo
    local moved = cwd ~= cache.cwd or env ~= cache.env
    if not moved and repo then return end
    if not moved and last_input_neutral and cache.checked_at and
        clock() - cache.checked_at < config.blank_input_reuse_age then return end
    if moved then
        state_version = state_version + 1
        cache.watch_due = nil
    end
    cache.cwd, cache.env, cache.missing_marker = cwd, env, nil
    cache.previous = repo and not repo.discover and repo or cache.previous
    cache.repo = new_repo()
    cache.repo.discover = true
end

-- ===== git status via a single porcelain=v2 run =====

local function should_scan_untracked(status)
    local interval = config.untracked_refresh_interval
    if interval == false then return false end
    if status.untracked_truncated then return true end
    if interval <= 0 then return true end
    return not status.untracked_at or clock() - status.untracked_at >= interval
end

local status_commands = {}
local function status_command(scan_untracked)
    local cmd = status_commands[scan_untracked]
    if not cmd then
        -- git.makecommand runs git with --no-optional-locks, so the async
        -- status never takes index.lock and can't collide with typed git
        -- commands.  --show-stash folds stash counting into this already
        -- running process, supporting both files and reftable ref storage.
        -- "dirty" ignores expensive nested submodule worktree scans but still
        -- reports a changed submodule commit recorded by the parent.
        cmd = git.makecommand('status --porcelain=v2 --branch --show-stash' ..
            (scan_untracked and ' --untracked-files=all' or ' --untracked-files=no') ..
            (config.status_include_submodules and '' or ' --ignore-submodules=dirty') ..
            (config.ahead_behind and '' or ' --no-ahead-behind'))
        status_commands[scan_untracked] = cmd
    end
    return cmd
end

local B_HASH, B_SPACE, B_DOT, B_QMARK = 35, 32, 46, 63
local B_1, B_2, B_u = 49, 50, 117
local B_A, B_C, B_D, B_M, B_R, B_T, B_U = 65, 67, 68, 77, 82, 84, 85

-- Coroutines execute on Clink's input thread.  Check both record and byte
-- budgets, then yield once a slice consumes about 1ms.  The byte budget also
-- protects responsiveness for unusually long Windows paths.
local STATUS_SLICE_SECONDS = 0.001
local STATUS_SLICE_LINES = 32
local STATUS_SLICE_BYTES = 16384

-- A valid index can name a path far longer than Windows can check out.
-- read('*l') allocated the entire name before Lua could yield. Only XY
-- and the type are needed for paths. Keep complete headers up to 128 KiB,
-- enough for a maximum-length Windows path encoded in UTF-8.
local function status_records(file, version)
    local chunk, pos, lines, started = '', 1, 0, clock()
    return function ()
        local prefix, keep, clipped = '', nil, false
        while version == state_version do
            if pos > #chunk or lines >= STATUS_SLICE_LINES then
                if clock() - started >= STATUS_SLICE_SECONDS then
                    maybe_yield()
                    if version ~= state_version then return end
                    started = clock()
                end
                lines = 0
            end
            if pos > #chunk then
                chunk, pos = file:read(STATUS_SLICE_BYTES) or '', 1
                if chunk == '' then return prefix ~= '' and prefix or nil, 1, clipped end
            end
            local newline = chunk:find('\n', pos, true)
            -- Read ordinary XY records directly from the current buffer.
            -- Only headers and split or short lines need a separate string.
            if not keep and newline and newline - pos >= 4 and chunk:byte(pos) ~= B_HASH then
                local start = pos
                pos, lines = newline + 1, lines + 1
                return chunk, start
            end
            keep = keep or (chunk:byte(pos) == B_HASH and 131072 or 4)
            local last, room = (newline or #chunk + 1) - 1, keep - #prefix
            if last - pos + 1 > room then clipped = true end
            if room > 0 then prefix = prefix .. chunk:sub(pos, math.min(last, pos + room - 1)) end
            if newline then
                pos, lines = newline + 1, lines + 1
                return prefix, 1, clipped
            end
            pos = #chunk + 1
        end
    end
end

-- status byte other than '.' or ' '
local function changed(c)
    return c and c ~= B_DOT and c ~= B_SPACE
end

local function read_git(args, mode, reader, diagnostics)
    local cmd = git.makecommand(args, diagnostics)
    -- Git uses exit 128 for both a normal discovery ceiling and a damaged
    -- repository. Request stable diagnostic text only in this child shell.
    if diagnostics then cmd = 'set "LC_ALL=C"&& ' .. cmd .. ' 2>&1' end
    return read_command(cmd, mode, reader)
end

local function git_output(args, diagnostics)
    -- Five maximum-length Windows paths fit here, including UTF-8 expansion.
    return read_git(args, 'rt', 512 * 1024, diagnostics)
end

-- The answer of a Git command that prints one line. Clink starts children
-- with "cmd /c", so a cmd AutoRun command can print lines before that answer.
local function last_line(s)
    if not s then return nil end
    s = s:gsub('\r?\n$', '', 1)
    return trim(s:match('^.*\n(.*)$') or s)
end

local function read_status_porcelain(info, scan_untracked)
    local oid = nil
    local entries = 0
    local conflicted, deleted, modified, renamed, staged, tracked, untracked = 0, 0, 0, 0, 0, 0, 0
    local limit = config.status_entry_limit
    local parsed = read_command(status_command(scan_untracked), 'rt', function (file)
        local next_record = status_records(file, info.version)
        while info.version == state_version do
            local line, start, clipped = next_record()
            if line == nil then break end

            -- Ignore cmd AutoRun output until Git starts its branch headers.
            local kind = line:byte(start)
            if not info.branch and (kind ~= B_HASH or not line:match('^# branch%.')) then kind = nil end
            if kind == B_HASH then
                local field, value = line:match('^# ([%w%.]+) (.*)$')
                if field == 'branch.head' or field == 'branch.oid' or field == 'branch.upstream' then
                    assert(not clipped, 'Git identity header exceeds 128 KiB')
                end
                if field == 'branch.head' then
                    info.branch = value
                elseif field == 'branch.oid' then
                    oid = value
                elseif field == 'branch.upstream' then
                    info.upstream = trim(value)
                elseif field == 'branch.ab' then
                    -- '+A -B'; --no-ahead-behind prints '+? -?' when the branch differs from upstream
                    local ahead, behind = value:match('^%+(%d+) %-(%d+)$')
                    ahead, behind = git_count(ahead), git_count(behind)
                    if not clipped and ahead and behind then
                        info.has_ab, info.ahead, info.behind = true, ahead, behind
                    end
                elseif field == 'stash' then
                    info.stash_count = assert(git_count(value), 'invalid Git stash count')
                end
            elseif kind == B_QMARK then
                entries = entries + 1
                untracked = untracked + 1
            elseif kind == B_1 or kind == B_2 or kind == B_u then
                entries = entries + 1
                local x, y = line:byte(start + 2, start + 3)
                if kind == B_u or x == B_U or y == B_U or
                    (x == B_A and y == B_A) or (x == B_D and y == B_D) then
                    conflicted = conflicted + 1
                else
                    -- X is the staged/index state and Y is the independent
                    -- worktree state.  A path such as MM, AM, or RM must
                    -- contribute to both relevant prompt categories.
                    if x == B_D or y == B_D then deleted = deleted + 1 end
                    if x == B_R or x == B_C or y == B_R or y == B_C then renamed = renamed + 1 end
                    if changed(x) and x ~= B_D and x ~= B_R and x ~= B_C then
                        staged = staged + 1
                    end
                    if y == B_M or y == B_T then
                        modified = modified + 1
                    elseif changed(y) and y ~= B_D and y ~= B_R and y ~= B_C then
                        tracked = tracked + 1
                    end
                end
            end

            if limit and limit > 0 and entries >= limit then
                info.truncated = true
                break
            end
        end
        return true
    end)
    if info.version ~= state_version or not parsed or not info.branch then return false end

    if info.branch == '(detached)' and oid and oid ~= '(initial)' then
        local head = info.head_branch
        if not head then
            head = last_line(git_output('symbolic-ref --quiet HEAD'))
            head = head and head:match('^refs/heads/(.+)$')
        end
        if head ~= '(detached)' then info.branch = oid:sub(1, 7) end
    end
    info.conflicted, info.deleted, info.modified, info.renamed = conflicted, deleted, modified, renamed
    info.staged, info.tracked, info.untracked = staged, tracked, untracked
    return true
end

-- One status snapshot of the repository under the current cwd.  Returns the
-- info table, or nil when Git did not return a usable status.
-- 'status' supplies the throttled untracked count reused between full scans.
local function collect_status(status, repo, head)
    repo = repo or cache.repo
    if not repo or not repo.git_dir then return nil end
    local info = {
        version = state_version, head_branch = head,
        branch = nil, upstream = nil, has_ab = false, ahead = 0, behind = 0,
        stash_count = 0, truncated = false,
    }
    local scan_untracked = should_scan_untracked(status)
    if not read_status_porcelain(info, scan_untracked) then
        return nil
    end
    if not scan_untracked then
        info.untracked = status.untracked_count
    end
    info.untracked_refreshed = scan_untracked
    info.dirty_dir = info.untracked > 0
    if info.truncated and not info.dirty_dir then info.dirty_dir = nil end
    info.dirty_branch = info.dirty_dir or info.conflicted > 0 or info.modified > 0 or
        info.renamed > 0 or info.deleted > 0 or info.staged > 0 or info.tracked > 0
    return info
end

-- stringify git status info; color is applied at render time so a pending
-- status can be dimmed
local function render_status(info)
    local fmt = config.status_format
    local parts = {}
    if info.upstream and not info.has_ab then
        -- upstream configured but counts unknown: gone upstream or ahead_behind=false
        parts[#parts + 1] = fmt.ab_unknown
    elseif info.ahead > 0 or info.behind > 0 then
        parts[#parts + 1] = (info.ahead > 0 and info.behind > 0 and fmt.diverged or '') ..
            (info.ahead > 0 and fmt.ahead:format(info.ahead) or '') ..
            (info.behind > 0 and fmt.behind:format(info.behind) or '')
    end
    if info.conflicted > 0 then parts[#parts + 1] = fmt.conflicted:format(info.conflicted) end
    if info.modified > 0 then parts[#parts + 1] = fmt.modified:format(info.modified) end
    if info.renamed > 0 then parts[#parts + 1] = fmt.renamed:format(info.renamed) end
    if info.deleted > 0 then parts[#parts + 1] = fmt.deleted:format(info.deleted) end
    if info.staged > 0 then parts[#parts + 1] = fmt.staged:format(info.staged) end
    if info.tracked > 0 then parts[#parts + 1] = fmt.tracked:format(info.tracked) end
    if info.untracked > 0 then parts[#parts + 1] = fmt.untracked:format(info.untracked) end
    if info.truncated then parts[#parts + 1] = fmt.truncated:format(config.status_entry_limit or 0) end
    return concat(parts, ' ')
end

local function upstream_prompt(upstream, branch)
    if not upstream then return '' end
    local display = upstream
    if config.abbreviate_upstream and branch then
        -- 'origin/main' on branch 'main' is the common case: show just 'origin'
        local suffix = '/' .. branch
        if #upstream > #suffix and upstream:sub(-#suffix) == suffix then
            display = upstream:sub(1, #upstream - #suffix)
        end
    end
    return config.color.now .. display .. config.color.reset
end

-- ===== repository signature =====
-- A bounded set of .git file fingerprints describing what git status depends
-- on.  The watcher compares it to notice external changes while idle, and
-- the collector rejects a status whose inputs changed while git was running.
-- Ordinary prompt rendering never computes it.

-- Include all bytes of small mutable metadata. For larger files, bound each
-- probe and arrange a periodic async reconciliation for same-size rewrites.
local function metadata_stamp(p)
    local f = io.open(p, 'rb')
    if not f then return '-' end
    local size = f:seek('end')
    local sample = ''
    if size and f:seek('set', 0) then
        sample = f:read(16384) or ''
        if size > #sample and f:seek('set', size - 512) then
            sample = sample .. (f:read(512) or '')
        end
    end
    f:close()
    local partial = size and size > 16384
    return (partial and file_stamp(p) or tostring(size)) .. ':' .. sample
end

local function pack(parts)
    for i = 1, #parts do parts[i] = #parts[i] .. ':' .. parts[i] end
    return concat(parts)
end

local obsolete_probe = {}
local function read_signature(repo, branch, upstream, full_ref, markers_only, walk, entry)
    local gd, common = repo.git_dir, repo.common_dir
    local stamp, sample, attributes = metadata_stamp, file_sample, file_stamp
    refresh_action(repo)
    local sig = {
        action = repo.action, step = repo.action_step, total = repo.action_total,
        fetch = attributes(join(gd, 'FETCH_HEAD')),
        index_lock = os.isfile(repo.index .. '.lock') and '1' or nil,
        shallow = os.isfile(join(common, 'shallow')) and '1' or nil,
    }
    if markers_only then return sig end
    -- Read HEAD only once. The same bytes establish the initial branch
    -- for the ref fingerprint and participate in the transaction check.
    local head = sample(join(gd, 'HEAD'), 1024)
    sig.head_branch = head_branch(head)
    branch = branch or sig.head_branch
    local cfg = { stamp(join(common, 'config')), stamp(join(gd, 'config.worktree')) }
    for _, name in ipairs(repo.config_files or {}) do cfg[#cfg + 1] = stamp(name) end
    sig.config = pack(cfg)
    local index = sample(repo.index, 64)
    -- index.skipHash writes a zero trailer. There is no checksum to rely on.
    if index:sub(-20) == string.rep('\0', 20) then index = stamp(repo.index) end
    sig.work = pack({ index, stamp(join(gd, 'info', 'sparse-checkout')),
        stamp(join(common, 'info', 'exclude')), repo.exclude_file and stamp(repo.exclude_file) or '-' })
    sig.meta = pack({
        sig.index_lock or '-', sig.shallow or '-', sig.action or '-', tostring(sig.step or '-'), tostring(sig.total or '-'),
        head,
        sample(join(gd, 'MERGE_HEAD'), 256),
        sample(join(gd, 'CHERRY_PICK_HEAD'), 256),
        sample(join(gd, 'REVERT_HEAD'), 256),
        sample(join(gd, 'BISECT_LOG'), 128),
        stamp(join(common, 'packed-refs')),
        sample(join(common, 'logs', 'refs', 'stash'), 256),
        stamp(join(common, 'reftable', 'tables.list')),
        repo.is_worktree and stamp(join(gd, 'reftable', 'tables.list')) or '-',
    })
    local refs = { branch or '-', (full_ref and full_ref ~= '' and full_ref) or upstream or '-' }
    local branch_ref = branch and sample(join(common, 'refs', 'heads', branch), 256)
    if branch_ref then refs[#refs + 1] = branch_ref end
    if full_ref and full_ref ~= '' then refs[#refs + 1] = sample(join(common, full_ref), 256)
    elseif upstream then
        refs[#refs + 1] = sample(join(common, 'refs', 'remotes', upstream), 256)
        refs[#refs + 1] = sample(join(common, 'refs', 'heads', upstream), 256)
    end
    local root_git = join(repo.root, '.git')
    sig.identity = pack({same_path(root_git, gd) and (os.isdir(root_git) and 'dir' or '-') or sample(root_git, 512),
        sample(join(gd, 'commondir'), 256)})
    -- Sample the usual tracking ref on first entry. Git still decides the
    -- actual mapping; only an exact fingerprint match can reuse this scan.
    if entry and branch then
        local origin = 'refs/remotes/origin/' .. branch
        sig.origin_refs = pack({branch, origin, branch_ref, sample(join(common, origin), 256)})
    end
    sig.refs = pack(refs)
    if walk then
        -- From the working directory up, Git stops at the first level that
        -- holds a .git entry or is itself a Git directory, which always has
        -- a HEAD. Report whether a level below the known root can do that.
        local top, dir = #(repo.root:gsub('[/\\]+$', '')), walk
        sig.shadow = '0'
        while #dir > top do
            if marker_exists(dir .. '\\.git') or marker_exists(dir .. '\\HEAD') then
                sig.shadow = '1'
                break
            end
            dir = dir:match('^(.*)[/\\][^/\\]*$') or ''
        end
    end
    return sig
end

-- This entry point runs under "clink lua" in a child. Coroutine yields cannot
-- interrupt a single open on a cloud placeholder, a junction or a slow disk.
if invocation == 'snapline metadata' then
    local a = {}
    for i = 1, probe_count do a[i] = getenv(probe_key .. i) or '' end
    if a[1] == 'drive' then return os.getdrivetype(a[2] .. '\\') end
    if a[1] == 'marker' then return marker_exists(a[2]) and '1' or '0' end
    local repo = {git_dir = a[2], common_dir = a[3], root = a[4], index = a[5],
        is_worktree = not same_path(a[2], a[3]), exclude_file = a[9] ~= '' and a[9] or nil, config_files = {}}
    for i = 11, #a do repo.config_files[#repo.config_files + 1] = a[i] end
    local sig = read_signature(repo, a[6] ~= '' and a[6], a[7] ~= '' and a[7], a[8], a[1] == 'markers',
        a[10] ~= '' and a[10] or nil, a[1] == 'entry')
    local fields = {}
    for name, value in pairs(sig) do
        value = tostring(value)
        fields[#fields + 1] = name .. ' ' .. #value .. ':' .. value
    end
    return concat(fields)
end

local script_path = os.getfullpathname(debug.getinfo(1, 'S').source:sub(2))
-- Nested shells can inherit a parent's pending requests and restart the
-- serial at one. Give each loaded prompt its own environment namespace.
local probe_prefix = 'SNAPLINE_PROBE_' .. (os.createguid() or tostring(os.getpid())):gsub('-', '') .. '_'
local probe_serial, probe_requests = 0, {}
local function release_probe(co)
    local request = probe_requests[co]
    if request then
        for i = 0, request.count do os.setenv(request.key .. i) end
        probe_requests[co] = nil
    end
end

probe = function (args)
    -- Inherit the paths as data. CMD expands even quoted percent signs and
    -- its command line cannot hold an arbitrary set of long config paths.
    -- Clink may queue popenyield before spawning: concurrent requests need
    -- distinct variables until the child exits or the session cancels it.
    local co, version = coroutine.running(), state_version
    probe_serial = probe_serial + 1
    local key = probe_prefix .. probe_serial .. '_'
    -- Clink starts the child with "cmd /c", so a cmd AutoRun command can print
    -- first. The child therefore marks the start of its reply.
    local mark = key .. ':'
    local cmd = clink_lua_command(format("local k='%s'; io.write('%s',assert(loadfile(os.getenv(k..'0')))('snapline metadata',k,%d))", key, mark, #args))
    if not cmd then error('unable to launch Clink metadata reader', 0) end
    probe_requests[co] = {key = key, count = #args}
    local ok, out = pcall(function ()
        assert(os.setenv(key .. '0', script_path))
        for i, value in ipairs(args) do assert(os.setenv(key .. i, value)) end
        local bytes = assert(read_command(cmd, 'rb', '*a'), 'Clink metadata reader failed')
        local _, stop = bytes:find(mark, 1, true)
        -- Windows stdout expands LF to CRLF, including in binary index
        -- fingerprints. Undo that translation exactly once.
        return (bytes:sub(assert(stop, 'Clink metadata reader sent no reply') + 1):gsub('\r\n', '\n'))
    end)
    release_probe(co)
    if version ~= state_version then error(obsolete_probe, 0) end
    if not ok then error(out, 0) end
    return out ~= '' and out or nil
end

local function signature(repo, branch, upstream, full_ref, with_markers, exclude_file, walk, entry)
    local markers_only = repo.remote and not config.watch_remote_repo
    if markers_only and not with_markers then
        return {identity = repo.key, config = '', work = '', meta = '', refs = '', fetch = ''}
    end
    if exclude_file == nil then exclude_file = repo.exclude_file end
    local args = {markers_only and 'markers' or entry and 'entry' or 'snapshot', repo.git_dir, repo.common_dir, repo.root, repo.index,
        branch or '', upstream or '', full_ref or '', exclude_file or '', walk or ''}
    for _, file in ipairs(repo.config_files or {}) do args[#args + 1] = file end
    local data = assert(probe(args), 'empty metadata snapshot')
    local sig, pos = {}, 1
    while pos <= #data do
        local _, stop, name, size = data:find('^([%w_]+) (%d+):', pos)
        assert(stop and stop + tonumber(size) <= #data, 'incomplete metadata snapshot')
        pos = stop + tonumber(size) + 1
        sig[name] = data:sub(stop + 1, pos - 1)
    end
    if markers_only then
        sig.identity, sig.config, sig.work, sig.meta, sig.refs = repo.key, '', '', '', ''
    else
        sig.work = sig.work .. sig.config
    end
    return sig
end

local function apply_markers(repo, sig)
    repo.action, repo.action_step, repo.action_total = sig.action, tonumber(sig.step), tonumber(sig.total)
    repo.index_lock, repo.shallow = sig.index_lock, sig.shallow
    refresh_state(repo)
    refresh_fetch_age(repo, tonumber(sig.fetch:match(':(%d+)$')))
end

local RECONCILE_INTERVAL = 30

local function reconcile_due(repo)
    return not repo.reconcile_at or clock() >= repo.reconcile_at
end

local function same_signature(a, b, alternate_refs)
    return a.identity == b.identity and a.work == b.work and a.meta == b.meta and
        a.fetch == b.fetch and (a.refs == b.refs or (alternate_refs ~= nil and alternate_refs == b.refs))
end

-- Git emits pairs of NUL-terminated origin and key/value fields. Bound both
-- the memory retained for an individual value and the work per scheduler pass.
local function read_config_pairs(f, accept, version)
    local prefix, origin, started = '', nil, clock()
    while version == state_version do
        local chunk = f:read(16384)
        if not chunk then return prefix == '' and origin == nil end
        local pos = 1
        while pos <= #chunk do
            local stop = chunk:find('\0', pos, true)
            if #prefix < 65536 then
                prefix = prefix .. chunk:sub(pos, math.min((stop or #chunk + 1) - 1, pos + 65535 - #prefix))
            end
            if not stop then break end
            if origin then accept(origin, prefix); origin = nil else origin = prefix end
            prefix, pos = '', stop + 1
        end
        if #chunk == 16384 and clock() - started >= STATUS_SLICE_SECONDS then
            maybe_yield()
            started = clock()
        end
    end
end

local function load_config(repo)
    local seen = { [path_key(join(repo.common_dir, 'config'))] = true,
        [path_key(join(repo.git_dir, 'config.worktree'))] = true }
    local files, sparse, tracks, onbranch, excludes, fsmonitor = {}, false, {}, false, nil, false
    local origins = {}
    local function track(name)
        if origins[name] or #files == 12 then return end
        origins[name] = true
        name = os.getfullpathname(path.join(repo.config_base, name))
        local key = path_key(name)
        if name and not seen[key] and (config.enable_remote_repos or not any_remote(name)) then
            seen[key] = true
            files[#files + 1] = name
        end
    end
    local function accept(origin, entry)
        -- The first origin can follow lines printed by a cmd AutoRun command.
        local file = (origin:match('^.*\n(.*)$') or origin):match('^file:(.+)')
        if file then track(file) end
        local key, value = entry:match('^([^\n]+)\n(.*)$')
        key = key or entry
        local tracked_branch = key:match('^branch%.(.+)%.merge$')
        if tracked_branch then tracks[tracked_branch] = true end
        key = key:lower()
        if key:match('^includeif%.onbranch:.*%.path$') then onbranch = true end
        if key == 'core.sparsecheckout' then
            value = value and value:lower()
            sparse = value == nil or value == 'true' or value == 'yes' or value == 'on' or
                (tonumber(value) or 0) ~= 0
        elseif key == 'core.fsmonitor' then
            value = value and value:lower()
            fsmonitor = value ~= '' and value ~= 'false' and value ~= 'off' and value ~= 'no' and value ~= '0'
        elseif key == 'core.excludesfile' then excludes = value
        elseif file and value and (key == 'include.path' or key:match('^includeif%..+%.path$')) then
            if value:match('^~[/\\]') then
                local home = getenv('HOME') or getenv('USERPROFILE')
                if home then track(join(home, value:sub(3))) end
            else track(path.join(path.getdirectory(path.join(repo.config_base, file)), value)) end
        end
    end
    local version = state_version
    if not read_git('config --includes --show-origin --null --list', 'rb', function (f)
        return read_config_pairs(f, accept, version)
    end) then return nil end
    table.sort(files)
    if excludes and (excludes:match('^~') or excludes:match('^%%%(')) then
        excludes = last_line(git_output('config --path --get core.excludesFile'))
    end
    if not excludes then
        local home = getenv('HOME') or getenv('USERPROFILE')
        local base = getenv('XDG_CONFIG_HOME') or (home and join(home, '.config'))
        excludes = base and join(base, 'git', 'ignore')
    elseif excludes ~= '' then
        excludes = path.join(repo.root, excludes)
    end
    if excludes == '' or (not config.enable_remote_repos and any_remote(excludes)) then excludes = nil end
    return files, sparse, tracks, onbranch, excludes, fsmonitor
end

-- Clink's scheduler resumes coroutines from a live pairs() traversal of its
-- private registry, and coroutine.create registers into that same table, so
-- creating a coroutine from inside a scheduled coroutine mutates the table
-- mid-traversal.  That is undefined behavior for next(): a rehash can make
-- Clink revisit an entry that already completed during the pass and resume
-- it dead ("coroutine failed: cannot resume dead coroutine").  Therefore
-- coroutines are only ever created on the main thread: the two creators
-- below no-op in coroutine context (prompt filters can run on a coroutine
-- stack via clink.refilterprompt), and code that runs inside a coroutine
-- communicates through flags instead of creating coroutines.
--
-- The current repository has a persistent worker coroutine marked
-- runcoroutineuntilcomplete, so unlike clink.promptcoroutine a slow
-- collection survives Enter: on a slow repo the status lands on a later
-- prompt instead of being canceled and restarted by every command.  Requests
-- from any context only set a flag and zero the worker's resume interval (a
-- plain field write inside Clink, safe even from coroutine context); the
-- worker coalesces mutations in the same repo. During navigation one obsolete
-- worker may drain alongside it. The result is
-- applied only when the state version it started with is still current.
local worker = nil               -- perpetual collector coroutine, nil until needed
local worker_started, worker_cwd, draining_worker, draining_job
local worker_kept = false        -- registered untilcomplete, so it survives edit-session ends
local inflight = nil             -- { repo, version, before } while a collection runs
local refresh_pending = false    -- newest state still needs a collection
local WORKER_IDLE_INTERVAL = 3600   -- parked; requests wake the worker via interval 0

local function async_enabled()
    return settings.get('prompt.async') ~= false
end

-- internal errors are surfaced once per distinct message, never swallowed
local reported = {}
local function report_error(err)
    err = tostring(err)
    if not reported[err] then
        reported[err] = true
        note('snapline: ' .. err)
    end
end

-- refilterprompt runs the prompt filters, so it is protected like any other
-- callback invoked from a coroutine
local function refilter()
    own_refilter = true
    local ok, err = pcall(clink.refilterprompt)
    if not ok then report_error(err) end
end

-- true while a collection of exactly the current state is running
local function collecting(repo)
    return inflight ~= nil and inflight.repo == repo and inflight.version == state_version
end

local function display_repo(repo)
    if repo and collecting(repo) and not repo.status.unavailable and inflight.preview then return inflight.preview end
    return repo
end

-- Ask for a status refresh of the current state.  Callable from any context:
-- it never creates a coroutine, it only marks work pending and wakes the
-- parked worker.
local function request_refresh()
    local repo = cache.repo
    if not repo then
        refresh_pending = false
        return
    end
    local status = repo.status
    if not async_enabled() then
        refresh_pending = false
        status.unavailable = config.status_format.async_off
        status.failed = false
        return
    end
    status.unavailable = nil
    if collecting(repo) then
        refresh_pending = false
        return
    end
    refresh_pending = true
    if worker then clink.setcoroutineinterval(worker, 0) end
end

local hinted = {}   -- git dirs already given the fsmonitor hint this session
local function check_fsmonitor_hint(repo, duration)
    if not config.fsmonitor_hint or repo.fsmonitor or hinted[repo.git_dir] then return end
    if duration < config.fsmonitor_hint_threshold then
        repo.slow_count = 0
        return
    end
    repo.slow_count = repo.slow_count + 1
    if repo.slow_count < config.fsmonitor_hint_count then return end
    hinted[repo.git_dir] = true
    note(format('snapline: git status took >%.0fms %d times in a row - consider ' ..
        '"git config core.fsmonitor true", "git config core.untrackedCache true" and ' ..
        '"git maintenance start" for this repo',
        config.fsmonitor_hint_threshold * 1000, config.fsmonitor_hint_count))
end

-- Bind the job to the worktree Git sees from this coroutine's cwd. This
-- includes linked worktrees, gitfiles, junctions and environment overrides.
local function discover_repo(job, cwd)
    local out, code, partial = git_output('rev-parse --path-format=absolute --is-inside-work-tree --absolute-git-dir' ..
        ' --git-common-dir --show-toplevel --git-path index --show-superproject-working-tree', true)
    if job.repo ~= cache.repo or job.version ~= state_version then return end
    local output = '\n' .. (out or partial or '')
    if not out then
        if code == 128 then
            if output:find('\nfatal: not a git repository (or any ', 1, true) then return nil, true end
            if output:find('\nfatal: this operation must be run in a work tree', 1, true) then return nil, 'bare' end
        elseif not git_output('--version') then
            -- cmd reports a missing program in the display language. Git that
            -- cannot print its version cannot run: no folder is a repository
            -- here, so do not show a failure in each of them.
            report_error('git cannot be run (is it on PATH?) - Git status is off')
            return nil, 'no git'
        end
        return
    end
    -- Trace or warning lines can accompany a successful rev-parse. The
    -- optional final line names a superproject only when it is a path.
    local inside = output:find('\ntrue\n', 1, true)
    local offset = inside or output:find('\nfalse\n', 1, true)
    if not offset then return end
    local gd, common, root, index, parent = output:match('\n%a+\n([^\n]+)\n([^\n]+)\n([^\n]+)\n([^\n]+)\n([^\n]*)', offset)
    if not gd then return end
    if not (parent:match('^%a:[/\\]') or parent:match('^[/\\]')) then parent = '' end
    gd, common, root, index = path.normalise(gd), path.normalise(common), path.normalise(root), path.normalise(index)
    local remote = any_remote(cwd, gd, common, root, index)
    if remote and not config.enable_remote_repos then return nil, 'remote' end
    local key = repo_key(gd, common, root, index)
    local previous, repo = cache.previous, job.repo
    if previous and previous.key == key then repo = previous
    elseif repo.key ~= key then repo = new_repo(gd, common, root, index, parent ~= '') end
    if previous and previous.key ~= key then
        -- A rapid A/B switch still needs fresh counts, but Git's parsed
        -- config and ref mapping can be reused after signature validation.
        local other = cache.other
        if other and other.key == key then
            repo.config_files, repo.config_branch = other.config_files, other.config_branch
            repo.config_env, repo.config_stamp = other.config_env, other.config_stamp
            repo.config_base = other.config_base
            repo.sparse, repo.tracks, repo.exclude_file = other.sparse, other.tracks, other.exclude_file
            repo.fsmonitor = other.fsmonitor
            repo.ref_branch, repo.ref = other.ref_branch, other.ref
            repo.reconcile_at = other.reconcile_at
        end
        cache.other = previous
    end
    repo.is_submodule, repo.remote = parent ~= '', remote
    -- Git prints local config origins relative to the root even when run
    -- from a subdirectory. Outside an explicitly separate worktree it
    -- reports origins relative to the directory where Git was invoked.
    local base = inside and root or cwd
    local same_base = repo.config_base == base
    if not same_base then repo.config_base, repo.config_stamp, repo.status.untracked_at = base, nil, nil end
    repo.discover, repo.identity_stale = nil, false
    cache.previous, cache.repo, job.repo = nil, repo, repo
    return repo, false, previous == repo and same_base
end

-- True when dir is a folder below root, judged by the path text alone.
local function is_below(dir, root)
    local head = root:find('[/\\]$') and root or root .. '\\'
    return #dir > #head and same_path(dir:sub(1, #head), head)
end

-- Config files that Git named for the last repository of this session. Most
-- repositories read the same system and global files.
local session_config_files, session_excludes

local function set_git_fields(repo, info)
    local status = repo.status
    repo.branch = info.branch
    status.dirty_branch, status.dirty_dir = info.dirty_branch, info.dirty_dir
    status.text = render_status(info)
    status.upstream, status.upstream_prompt = info.upstream, upstream_prompt(info.upstream, info.branch)
    repo.stash_prompt = info.stash_count > 0 and
        (config.color.clean .. config.status_format.stashed:format(info.stash_count) .. config.color.reset) or ''
end

local function show_entry_status(job, info)
    -- This view belongs only to the current job. It never supplies freshness
    -- timestamps, watcher baselines, or counts for the next collection.
    job.preview = new_repo()
    job.preview.info = info
    set_git_fields(job.preview, info)
    refilter()
end

-- A fixed override count can hide changes to either half of a key/value
-- pair. Fall back to reloading for malformed or unusually large lists.
local function config_environment()
    local count = getenv('GIT_CONFIG_COUNT')
    local vars = {getenv('GIT_CONFIG_GLOBAL') or '', getenv('GIT_CONFIG_SYSTEM') or '',
        getenv('GIT_CONFIG_NOSYSTEM') or '', getenv('HOME') or '', getenv('XDG_CONFIG_HOME') or '',
        getenv('GIT_CONFIG_PARAMETERS') or '', count or ''}
    if count then
        local n = git_count(count)
        if not n or n > 32 then return nil end
        for i = 0, n - 1 do
            local key, value = getenv('GIT_CONFIG_KEY_' .. i), getenv('GIT_CONFIG_VALUE_' .. i)
            if not key or not value then return nil end
            vars[#vars + 1], vars[#vars + 2] = key, value
        end
    end
    return concat(vars, '\0')
end

-- Accept porcelain, action and markers only if both metadata observations
-- describe the same snapshot. Retry config, ref and status changes in place.
local function collect_stable(job)
    local repo, version = job.repo, job.version
    local started = clock()
    local response = {}
    local cwd = cache.cwd
    job.reconcile = reconcile_due(repo)
    if not config.enable_remote_repos and any_remote(cwd, getenv('GIT_DIR'), getenv('GIT_COMMON_DIR'),
        getenv('GIT_WORK_TREE'), getenv('GIT_INDEX_FILE')) then
        response.outside = 'remote'
        return response
    end
    -- Clink restores this worker's captured directory before resuming it.
    -- If that directory vanished, never collect from a fallback directory.
    if not same_path(os.getcwd(), cwd) then return response end
    local config_env = config_environment()
    local first, held
    -- At the known worktree root a stable gitfile, commondir and config
    -- still identify the repo. In subdirectories a new .git can shadow it
    -- at any level, even when the previous root has not changed at all, so
    -- the same child also examines each level from a folder inside the
    -- worktree up to the root. Without its confirmation Git decides.
    local walk = repo.root and is_below(cwd, repo.root) and same_path(repo.config_base, repo.root) and cwd or nil
    if not repo.discover and not repo.identity_stale and not job.reconcile and (walk or same_path(cwd, repo.root)) and
        repo.status.baseline and config_env and config_env == repo.config_env then
        first = signature(repo, repo.branch, repo.status.upstream, repo.ref_branch == repo.branch and repo.ref or nil,
            nil, nil, walk)
        if first.identity ~= repo.status.baseline.identity or first.config ~= repo.config_stamp then
            first = nil
        elseif walk and first.shadow ~= '0' then
            first, held = nil, first
        end
    end
    if not first then
        local reused
        local known = repo
        repo, response.outside, reused = discover_repo(job, cwd)
        if not repo then
            if response.outside == true then
                local marker = join(job.repo.root or cwd, '.git')
                -- Git observed an absent repo. A marker created after its
                -- exit must wake the watcher even before this result lands.
                response.marker = marker
            end
            return response
        end
        local st = repo.status
        job.reconcile = reconcile_due(repo)
        if reused and config_env and config_env == repo.config_env and not job.reconcile and
            last_input_neutral and st.at and not st.failed and not st.unavailable and
            clock() - st.at < config.blank_input_reuse_age and st.baseline and
            same_signature(st.baseline, signature(repo, repo.branch, st.upstream, st.full_ref)) then
            response.reused = true
            return response
        end
        -- Git confirmed the repository in spite of that level. The snapshot
        -- taken before its answer still starts the collection.
        if repo == known then first = held end
    end
    local st = repo.status
    if job.reconcile then
        -- A missing config source can appear and a working file can change
        -- without changing any file sampled by the metadata watcher.
        repo.config_stamp, st.untracked_at = nil, nil
    end
    local branch, upstream = repo.branch, st.upstream
    local full_ref = repo.ref_branch == branch and repo.ref or nil
    if not config_env or config_env ~= repo.config_env then
        repo.config_env, repo.config_stamp, st.untracked_at = config_env, nil, nil
    end
    -- Sample the expected config files before Git reads config for a new
    -- repository. When Git names the same files, one read is enough.
    if not repo.config_files then repo.config_files = session_config_files end
    local entry, early_info, early_duration, entry_files, entry_excludes
    if not st.text and not st.failed and not repo.remote and not repo.config_stamp and
        not (draining_job and draining_job.repo.key == repo.key) then
        entry_files, entry_excludes = repo.config_files, repo.exclude_file or session_excludes
        if not entry_files then
            -- Discover the paths before sampling them. The normal config
            -- check below still verifies the contents and the ref mapping.
            local files, _, _, _, excludes = load_config(repo)
            if not files or version ~= state_version or job.repo ~= cache.repo then return response end
            entry_files, entry_excludes, repo.config_files = files, excludes, files
        end
        entry = signature(repo, branch, upstream, full_ref, false, entry_excludes or false, nil, true)
        local t = clock()
        early_info = collect_status(st, repo, entry.head_branch)
        early_duration = clock() - t
        if not early_info or version ~= state_version or job.repo ~= cache.repo then return response end
        show_entry_status(job, early_info)
        first = entry
    end
    for _ = 1, 7 do
        if version ~= state_version or job.repo ~= cache.repo then return response end
        local before = first or signature(repo, branch, upstream, full_ref)
        first = nil
        if entry and before.identity ~= entry.identity then
            repo.identity_stale = true
            state_version = state_version + 1
            request_refresh()
            refilter()
            return response
        end
        branch = branch or before.head_branch
        job.before = before
        if st.baseline and before.work ~= st.baseline.work then st.untracked_at = nil end
        -- An onbranch include can change the effective config on checkout
        -- without changing a single config file on disk.
        if before.config ~= repo.config_stamp or (repo.config_branch and repo.config_branch ~= (branch or '')) then
            local files, sparse, tracks, onbranch, excludes, fsmonitor = load_config(repo)
            if not files or version ~= state_version or job.repo ~= cache.repo then return response end
            -- If Git introduced another config origin, sample it before reading
            -- config again. Never bless an edit made while Git was reading it.
            local same_files = concat(files, '\0') == concat(repo.config_files or {}, '\0')
            repo.config_files, session_config_files = files, files
            -- Validate the proposed excludes path and cleared ref mapping in
            -- the same snapshot that starts the next pass.
            local checked = same_files and signature(repo, branch, upstream, nil, false, excludes or false)
            if checked and checked.config == before.config then
                repo.config_stamp, repo.sparse, repo.tracks = before.config, sparse, tracks
                repo.config_branch = onbranch and (branch or '')
                repo.exclude_file = excludes
                session_excludes = excludes
                repo.fsmonitor = fsmonitor
                repo.ref_branch, repo.ref, full_ref = nil, nil, nil
                first = checked
            end
        elseif branch and repo.tracks[branch] and repo.ref_branch ~= branch then
            local ref = last_line(git_output('rev-parse --symbolic-full-name --verify @{upstream}')) or ''
            if version ~= state_version or job.repo ~= cache.repo then return response end
            repo.ref, full_ref, repo.ref_branch = ref, ref, branch
        else
            -- Returning to the same heavy repo while its old child drains
            -- must not launch a second copy. This wait can be superseded at
            -- any prompt boundary without waiting for the child.
            while draining_job and draining_job ~= job and draining_job.repo.key == repo.key and
                coroutine.status(draining_worker) ~= 'dead' do
                clink.setcoroutineinterval(coroutine.running(), 0.03)
                coroutine.yield()
                clink.setcoroutineinterval(coroutine.running(), 0)
                if version ~= state_version or job.repo ~= cache.repo then return response end
            end
            local info, status_duration
            if early_info and before ~= entry and entry_excludes == repo.exclude_file and
                concat(entry_files, '\0') == concat(repo.config_files, '\0') and
                same_signature(entry, before, entry.origin_refs) then
                info, status_duration = early_info, early_duration
            end
            local preview_accepted = info ~= nil
            early_info = nil
            if not info then
                local status_started = clock()
                info = collect_status(st, repo, before.head_branch)
                status_duration = clock() - status_started
            end
            if not info or version ~= state_version or job.repo ~= cache.repo then return response end
            if not job.preview and not st.text and not st.failed and not repo.remote then
                show_entry_status(job, info)
            end
            -- With remote probes disabled there is no ref fingerprint to
            -- collect on a second pass. Git already returned the counts.
            local check_refs = not repo.remote or config.watch_remote_repo or repo.config_branch
            if check_refs and (info.branch ~= branch or (info.upstream ~= upstream and not (full_ref and full_ref ~= ''))) then
                branch, upstream = info.branch, info.upstream
                repo.ref_branch, repo.ref, full_ref = nil, nil, nil
            else
                -- On first entry this verified snapshot already follows Git's exit.
                local after = preview_accepted and before or signature(repo, branch, info.upstream, full_ref, true)
                if (repo.remote and not config.watch_remote_repo) or same_signature(before, after) then
                    response.info, response.baseline, response.full_ref = info, after, full_ref
                    response.status_duration = status_duration
                    break
                end
                if before.identity ~= after.identity then
                    repo.identity_stale = true
                    state_version = state_version + 1
                    request_refresh()
                    return response
                end
                if before.work ~= after.work then st.untracked_at = nil end
            end
        end
    end
    response.finished_at = clock()
    if config.profile then response.duration = response.finished_at - started end
    return response
end

local function apply_status(repo, response)
    local info = response.info
    if response.outside then
        -- With no local marker to watch, retry policy and discovery on the
        -- slow timer. A mapped drive can become local at the same path.
        cache.missing_marker = response.marker or false
        cache.repo, cache.previous, cache.checked_at = nil, nil, clock()
        return false
    end
    if response.reused then return true end
    if not info then
        repo.status.failed = true
        return false
    end
    apply_markers(repo, response.baseline)
    local status = repo.status
    status.failed, status.unavailable, repo.identity_stale = false, nil, false
    status.retry = nil
    set_git_fields(repo, info)
    status.at = response.finished_at
    status.baseline, status.full_ref = response.baseline, response.full_ref
    if info.untracked_refreshed then
        status.untracked_at = response.finished_at
        status.untracked_count, status.untracked_truncated = info.untracked, info.truncated
    end
    if config.profile then
        status.duration = fmt_duration(response.duration)
    end
    return true
end

local function run_collection()
    local repo, version = cache.repo, state_version
    inflight = { repo = repo, version = version, before = nil }
    local job = inflight
    local ok, response = pcall(collect_stable, job)
    repo = job.repo
    if inflight == job then inflight = nil end
    if version ~= state_version or repo ~= cache.repo or repo.status.unavailable then
        -- Superseded mid-collection: the result describes a state that no
        -- longer exists, and the follow-up collection owns the next refilter.
        return
    end
    -- Arm from completion. A scan that itself takes over 30 seconds must
    -- still leave an idle interval before the next full scan or retry.
    if job.reconcile then repo.reconcile_at = clock() + RECONCILE_INTERVAL end
    local applied = nil
    if ok then ok, applied = pcall(apply_status, repo, response) end
    if not ok then
        -- 'applied' holds the apply error, 'response' the collect error
        repo.status.failed = true
        report_error(applied or response)
    end
    local already_shown = ok and applied and job.preview and job.preview.info == response.info and
        not repo.action and repo.state_prompt == '' and repo.fetch_age_prompt == '' and not config.profile
    if not already_shown then refilter() end
    if ok and applied and response.status_duration then check_fsmonitor_hint(repo, response.status_duration) end
end

local ensure_worker
local function worker_loop()
    local self = coroutine.running()
    while self == worker and worker_cwd == cache.cwd do
        if refresh_pending then
            refresh_pending = false
            if cache.repo and async_enabled() then
                run_collection()
            end
        else
            -- Park until a request zeroes the interval again; without the
            -- large interval an idle worker would busy-wake every pass.  The
            -- interval also paces the yields inside a collection, so it goes
            -- back to 0 before any work.
            clink.setcoroutineinterval(self, WORKER_IDLE_INTERVAL)
            coroutine.yield()
            clink.setcoroutineinterval(self, 0)
        end
    end
    -- Both slots may have been occupied when the shell entered a third
    -- directory. Whichever finishes first lets the main thread create a
    -- worker with the latest cwd, even when the user has not pressed Enter.
    if refresh_pending then clink.runonmain(ensure_worker) end
end

ensure_worker = function ()
    if not on_main_thread() then return end
    if worker and worker_kept and coroutine.status(worker) ~= 'dead' then
        -- At most one obsolete child drains while the current worktree starts.
        -- Never create a coroutine during a scheduler traversal.
        if draining_worker and coroutine.status(draining_worker) == 'dead' then
            draining_worker, draining_job = nil, nil
        end
        if inflight and inflight.repo ~= cache.repo and not draining_worker then
            draining_worker, draining_job = worker, inflight
        elseif not inflight and worker_cwd ~= cache.cwd then
            -- Wake the parked old worker so it exits on its next resume.
            clink.setcoroutineinterval(worker, 0)
        elseif not inflight and clink.version_encoded and clink.version_encoded < 10070017 and
            clock() - worker_started > 20 then
            clink.setcoroutineinterval(worker, 0)
        else
            return
        end
    end
    -- A worker that could not be registered untilcomplete was canceled by
    -- clink at the last edit-session end; either way it is orphaned, so
    -- replace it.
    inflight = nil
    worker_started, worker_cwd = clock(), cache.cwd
    worker = coroutine.create(worker_loop)
    worker_kept = pcall(clink.runcoroutineuntilcomplete, worker)
    clink.setcoroutinename(worker, 'snapline status')
end

-- ===== repo watcher =====
-- The child samples metadata while the user is editing. The generation and
-- baseline checks discard a sample superseded by navigation or later status.
local function watcher_probe()
    local repo = cache.repo
    if not async_enabled() then return end
    if not repo then
        if cache.missing_marker ~= nil and (clock() - cache.checked_at >= RECONCILE_INTERVAL or
            (cache.missing_marker and probe({'marker', cache.missing_marker}) == '1')) and not cache.repo then
            cache.missing_marker = nil
            state_version = state_version + 1
            cache.repo = new_repo()
            cache.repo.discover = true
            request_refresh()
        end
        return
    end
    if repo.remote and not config.watch_remote_repo then return end
    if repo.reconcile_at and reconcile_due(repo) and not collecting(repo) then
        request_refresh()
        return
    end
    local status = repo.status
    -- A failure can be transient, and nothing sampled below has to change when
    -- its cause goes away. Retry once per failure, a full watch interval after
    -- the watcher first sees it. A failure that persists waits for the next
    -- Enter, metadata change or reconciliation.
    if status.failed and status.retry ~= false and not refresh_pending and not collecting(repo) then
        if not status.retry then
            status.retry = clock() + config.watch_interval
        elseif clock() >= status.retry then
            status.retry = false
            request_refresh()
            return
        end
    end
    if repo.discover or not repo.git_dir then return end
    local base = status.baseline
    if not base and not status.failed then return end
    local sig = signature(repo, repo.branch, status.upstream, status.full_ref)
    -- A collector can publish a newer baseline while this probe yields.
    if repo ~= cache.repo or status.baseline ~= base then return end
    if not base then
        status.baseline = sig
        return
    end
    if same_signature(sig, base) then return end
    status.baseline = sig
    -- The first probe of a session usually sees what the command just run
    -- changed, while the refresh requested for that command is already
    -- collecting from this very state.  Superseding it would discard a valid
    -- result and run git a second time.
    if not (collecting(repo) and inflight.before and same_signature(sig, inflight.before)) then
        state_version = state_version + 1
    end
    if sig.identity ~= base.identity then repo.identity_stale = true end
    if sig.work ~= base.work then status.untracked_at = nil end
    status.at = nil
    apply_markers(repo, sig)
    request_refresh()
    refilter()
end

-- One watcher coroutine per input line session, created on the main thread
-- only.  Without runcoroutineuntilcomplete clink cancels it when the edit
-- session ends; the next session's filter starts a fresh one.
-- lua.throttle_interval defaults to 0 since clink 1.7.17, so a sub-five-
-- second loop is not throttled.
local function start_watcher()
    local repo = cache.repo
    if watcher or not config.watch_repo or (not repo and cache.missing_marker == nil) or
        (repo and repo.remote and not config.watch_remote_repo) or not on_main_thread() then
        return
    end
    -- A watcher outside Git can find a repo later in this edit session.
    -- Replace a canceled session-scoped worker while still on the main thread.
    if not repo then ensure_worker() end
    local co
    co = coroutine.create(function ()
        -- Clink starts a new session watcher on each Enter. Keep the next
        -- deadline across sessions so fast neutral commands don't each
        -- launch a metadata reader for the same fresh snapshot.
        local remaining = (cache.watch_due or 0) - clock()
        if remaining > 0 then
            clink.setcoroutineinterval(co, remaining)
            coroutine.yield()
        end
        while co == watcher do
            cache.watch_due = clock() + config.watch_interval
            clink.setcoroutineinterval(co, 0)
            local ok, err = pcall(watcher_probe)
            if not ok and err ~= obsolete_probe then report_error(err) end
            cache.watch_due = clock() + config.watch_interval
            clink.setcoroutineinterval(co, config.watch_interval)
            coroutine.yield()
        end
    end)
    watcher = co
    clink.setcoroutinename(co, 'snapline watch')
    clink.setcoroutineinterval(co, config.watch_interval)
end

-- ===== input classification and command timing =====

-- commands that can't change git state as long as no redirection is involved
local NEUTRAL_CMDS = {
    -- External tools such as WHERE can resolve to a file-writing batch
    -- wrapper on PATH. Only cmd built-ins and our own commands belong here.
    cls = true, dir = true, type = true, echo = true, ver = true, vol = true,
    title = true, rem = true, cd = true, chdir = true, pushd = true,
    popd = true, ['snapline-bench'] = true, ['snapline-legend'] = true,
}
-- read-only git subcommands; fetch/pull/push are excluded on purpose since
-- they move ahead/behind, and branch/tag/remote/config since they can mutate
local NEUTRAL_GIT_SUBS = {
    log = true, show = true, blame = true, shortlog = true,
    describe = true, status = true, grep = true, help = true,
    version = true, ['ls-files'] = true, ['ls-tree'] = true,
    ['ls-remote'] = true, ['rev-parse'] = true, ['rev-list'] = true,
    ['cat-file'] = true, ['count-objects'] = true,
}

local function is_status_neutral_input(line)
    if not config.reuse_neutral_commands then
        return false
    end
    -- redirection creates files, & ^ | chain or escape into arbitrary
    -- commands, % expands env vars into anything, quotes and newlines make
    -- parsing ambiguous: bail out on all of them, a refresh is never wrong
    -- A literal quoted cd/pushd is common on Windows. The next prompt still
    -- verifies the effective worktree before it can reuse any counts.
    if not line:find('[<>|&^%%!\r\n]') then
        local command, args = line:match('^%s*(%a+)%s+(.+)%s*$')
        command = command and command:lower()
        if (command == 'cd' or command == 'chdir' or command == 'pushd') and
            (args:match('^"[^"]+"%s*$') or args:match('^/[dD]%s+"[^"]+"%s*$')) and
            not os.getalias(command) then return true end
    end
    if line:find('[<>|&^%%!"\r\n]') then
        return false
    end
    local first, rest = line:match('^%s*(%S+)%s*(.*)')
    if not first or not first:match('^[%w%.%-_]+$') then
        return false
    end
    first = first:lower()
    -- doskey aliases can remap any name to an arbitrary command line
    if os.getalias(first) then
        return false
    end
    if NEUTRAL_CMDS[first] then
        return true
    end
    if first == 'git' or first == 'git.exe' then
        -- --output-* diff/log flags write files without any shell redirection
        if rest:find('--output', 1, true) then
            return false
        end
        -- --ext-diff runs the configured external diff program on the files
        if rest:find('--ext-diff', 1, true) then
            return false
        end
        local sub, subrest = rest:match('^(%S+)%s*(.*)')
        sub = sub and sub:lower()
        -- grep -O and --open-files-in-pager (or an abbreviation of it) open
        -- the matching files in an editor or pager
        if sub == 'grep' and (subrest:find('--op', 1, true) or (' ' .. subrest):find('%s%-%a*O')) then
            return false
        end
        if NEUTRAL_GIT_SUBS[sub] then
            return true
        end
        if sub == 'stash' then
            local op = subrest:match('^(%S+)')
            return op == 'list' or op == 'show'
        end
    end
    return false
end

local function neutral_line(line)
    return type(line) == 'string' and (not line:find('%S') or is_status_neutral_input(line))
end

-- Called for every submitted line.  A blank line or a neutral command lets
-- the next prompt reuse the cached status; anything else bumps the state
-- version so an in-flight collection is discarded and a fresh one runs.
local function record_input(line)
    -- An earlier input filter can replace the line with a table of command
    -- lines (Clink 1.3.13). cmd runs every one of them.
    if type(line) == 'table' then
        last_input_neutral = true
        for _, command in pairs(line) do
            last_input_neutral = last_input_neutral and neutral_line(command)
        end
    else
        last_input_neutral = neutral_line(line)
    end
    if last_input_neutral then return end
    -- A command in an unconfirmed cwd can still write into the last worktree.
    cache.previous = nil
    state_version = state_version + 1
    local repo = cache.repo
    if repo then
        -- A mutating command can create or remove untracked files.  Never let
        -- the short untracked throttle make the immediately following prompt
        -- reuse a count known to predate that command.
        repo.status.at, repo.status.untracked_at = nil, nil
        -- Without remote probes there is no config fingerprint to compare.
        if repo.remote and not config.watch_remote_repo then repo.config_stamp = nil end
    end
end

-- the cached status can be reused without spawning git when the last input
-- couldn't change git state and the cache is fresh enough
local function status_is_fresh(status)
    if not last_input_neutral or status.failed or status.unavailable then
        return false
    end
    local age = config.blank_input_reuse_age
    return age > 0 and status.at ~= nil and clock() - status.at < age
end

-- ===== prompt filters =====

local function dir_name()
    local cwd = cache.cwd
    -- at drive root give readable name, e.g. for 'C:\' give 'C:'
    return basename(cwd) or cwd:match('^(%a:)') or cwd
end

local function git_left_prompt(repo)
    local color, parts = config.color, {}
    if repo.branch then
        local branch_color = color.reset
        if not repo.status.failed and repo.status.dirty_branch ~= nil then
            branch_color = repo.status.dirty_branch and color.dirty or color.clean
        end
        parts[#parts + 1] = branch_color .. config.branch_symbol .. repo.branch .. color.reset
    end
    if repo.action then
        -- clink action names contain [-/], e.g. 'rebase-i' and 'am/rebase'
        local symbol = config.action_symbol[(repo.action:gsub('[-/]', '_'))] or config.action_symbol.unknown
        local step, total = repo.action_step, repo.action_total
        if step and total and step > 0 and total > 0 then
            symbol = format('%s%d/%d', symbol, step, total)
        end
        parts[#parts + 1] = color.state .. symbol .. color.reset
    end
    if repo.state_prompt ~= '' then
        parts[#parts + 1] = repo.state_prompt
    end
    return concat(parts, ' ')
end

-- '> ' marker carrying the last exit code when nonzero, e.g. '✗1 > '
-- requires Clink setting 'cmd.get_errorlevel' (on by default)
local function errorlevel_prompt_char()
    local code = config.errorlevel_indicator and os.geterrorlevel() or 0
    if code == 0 then return '> ' end
    -- negative codes are NTSTATUS values, e.g. 0xC0000005 access violation
    local shown = code < 0 and format('0x%08X', code + 4294967296) or code
    return config.color.dirty .. config.error_symbol .. shown .. config.color.reset .. ' > '
end

local FILTER_PRIORITY = 100  -- lower priority ids are called first
local pf = clink.promptfilter(FILTER_PRIORITY)
local status_stale = false   -- an async refresh is still pending for the shown status
local left_prompt_cells = nil
local screen = {}

local function width_hint()
    local n = tonumber(getenv('COLUMNS') or '')
    return n and n >= 1 and n <= 32767 and n == floor(n) and n or nil
end

-- The measured width still holds for an unchanged hint that agrees with it.
-- A hint that disagrees is measured again after five seconds.
local function width_is_current(hint)
    return screen.actual and hint == screen.hint and (hint == screen.actual or clock() - screen.started < 5)
end

local function start_width_probe()
    local own = own_refilter
    own_refilter = false
    if not config.adaptive_right_prompt or not async_enabled() or not on_main_thread() then return end
    if screen.worker and coroutine.status(screen.worker) ~= 'dead' then return end
    local first = screen.first
    if not first then
        if clock() - (screen.started or 0) < 1 then return end
        -- Only a pass that Clink starts by itself can be a terminal resize.
        -- A pass that Snapline asked for needs no console query, and no
        -- coroutine, while the measured width holds.
        if own and width_is_current(width_hint()) then return end
    end
    screen.first = false
    screen.worker = coroutine.create(function ()
        if not active or not async_enabled() then return end
        -- Readline can publish COLUMNS after the first filter. A resize also
        -- triggers a main-thread refilter, even if a user overrode the hint.
        local hint = width_hint()
        if first and width_is_current(hint) then return end
        screen.started = clock()
        -- console.getwidth can wait 500 ms for a pseudoterminal. mode.com
        -- opens CON itself; a redirected Clink child instead reports 80.
        local output = read_command('2>nul "%SystemRoot%\\System32\\mode.com" con', 'rt', 2048)
        if not output then return end
        -- The dimensions are the first two numeric lines (rows, columns);
        -- their labels and padding depend on the Windows display language.
        -- They follow a dashed line. A cmd AutoRun command can print lines
        -- that end in a number before it.
        output = output:match('^.*\n%-%-+[ \t]*\r?\n(.*)$') or output
        local numbers = output:gmatch('[ \t]+(%d+)[ \t]*\r?\n')
        numbers()
        local columns = tonumber(numbers() or '')
        if columns and columns > 0 then
            screen.actual, screen.hint = columns, hint
            if screen.rendered ~= columns then refilter() end
        end
    end)
    clink.setcoroutinename(screen.worker, 'snapline width')
    -- One slow console query can span many Enters. Keep the existing child.
    screen.kept = pcall(clink.runcoroutineuntilcomplete, screen.worker)
end

if config.adaptive_right_prompt and clink.refilterafterterminalresize then
    clink.refilterafterterminalresize(true)
end

-- left prompt, first in execution line so it kicks off the async refresh
function pf:filter()
    if not active then
        left_prompt_cells = nil
        return
    end
    local repo = cache.repo
    start_width_probe()
    start_pyvenv_probe()
    -- decide once per input line session; a refilter after an async apply
    -- must not start another refresh or applies would loop forever
    if repo and not session_refresh_started then
        session_refresh_started = true
        ensure_worker()
        -- spawn git only when the cached status isn't provably fresh
        if not async_enabled() or not status_is_fresh(repo.status) then
            request_refresh()
        end
    end
    start_watcher()
    repo = display_repo(repo)
    status_stale = repo ~= nil and
        ((inflight ~= nil and inflight.repo == repo) or refresh_pending or repo.status.failed)

    local color = config.color
    local dir_color = color.reset
    local dirty_dir = repo and repo.status.dirty_dir
    if dirty_dir ~= nil and not repo.status.failed then
        dir_color = dirty_dir and color.dirty or color.clean
    end

    local parts = {}
    if cache.venv then
        parts[#parts + 1] = color.venv .. '{' .. cache.venv .. '}' .. color.reset
    end
    local git_part = repo and git_left_prompt(repo) or ''
    if git_part ~= '' then
        parts[#parts + 1] = git_part
    end
    parts[#parts + 1] = dir_color .. dir_name() .. color.reset
    parts[#parts + 1] = errorlevel_prompt_char()
    local rendered = concat(parts, ' ')
    left_prompt_cells = console.cellcount(rendered)
    return rendered
end

-- Ancillary right-prompt fields are dropped in this order when the terminal
-- is too narrow.  Command duration is the one per-command historical
-- measurement and is never intentionally discarded: on very narrow terminals
-- it outranks cached Git fields, which reappear on the next wider render.
local RIGHT_ORDER = { 'profile_duration', 'git_status', 'upstream', 'fetch_age', 'stash', 'python', 'command_duration', 'clock' }
local RIGHT_DROP_ORDER = { 'fetch_age', 'python', 'upstream', 'profile_duration', 'clock', 'git_status', 'stash' }

local function fit_right_prompt(segments)
    local available
    if config.adaptive_right_prompt and left_prompt_cells then
        local hint = width_hint()
        local width = (hint ~= screen.hint and hint) or screen.actual or hint
        screen.rendered = width
        if width then available = width - left_prompt_cells - config.right_prompt_min_gap end
    end
    -- Refilters often repeat the same text and width. Compare even the
    -- hidden fields so a shorter replacement can bring a segment back.
    local last = screen.segments
    if last and screen.available == available and last.prefix == segments.prefix then
        local same = true
        for i = 1, #RIGHT_ORDER do
            local key = RIGHT_ORDER[i]
            if last[key] ~= segments[key] then same = false; break end
        end
        if same then return screen.right end
    end

    local visible, dropped = {}, {}
    local function render()
        local n = 0
        for i = 1, #RIGHT_ORDER do
            local key = RIGHT_ORDER[i]
            if segments[key] ~= '' and not dropped[key] then
                n = n + 1
                visible[n] = segments[key]
            end
        end
        return (dropped.git_status and '' or segments.prefix) .. concat(visible, ' ', 1, n)
    end
    local rendered = render()
    if available and console.cellcount(rendered) > available then
        rendered = ''
        for i = 1, #RIGHT_DROP_ORDER do
            local key = RIGHT_DROP_ORDER[i]
            dropped[key] = true
            if segments[key] ~= '' then
                local candidate = render()
                if console.cellcount(candidate) <= available then rendered = candidate; break end
            end
        end
    end
    screen.segments, screen.available, screen.right = segments, available, rendered
    return rendered
end

-- right filter, second in execution line, renders only cached values
function pf:rightfilter()
    if not active then return end
    local color, repo = config.color, display_repo(cache.repo)
    local status = repo and repo.status
    -- in a repo the status render must not be an empty string or the right
    -- prompt doesn't get redrawn after async! - with no glyphs still emit colors
    local git_text, git_zero_width = '', false
    if status and status.unavailable then
        git_text = color.took .. status.unavailable .. color.reset
    elseif status and status.failed then
        git_text = color.took .. config.status_format.failed ..
            (status.text and status.text ~= '' and (' ' .. status.text) or '') .. color.reset
    elseif status and status.text then
        local sgr = color.clean
        if config.dim_stale_status and status_stale then
            sgr = color.took
        elseif status.dirty_branch then
            sgr = color.dirty
        end
        git_text = sgr .. status.text .. color.reset
        git_zero_width = status.text == ''
    elseif repo and status_stale then
        -- first status for this repo is still collecting
        git_text = color.took .. config.status_format.pending .. color.reset
    end
    local duration = last_dur_s ~= nil and last_dur_s >= config.min_duration_display and
        (color.took .. fmt_duration(last_dur_s) .. color.reset) or ''

    return fit_right_prompt({
        prefix = git_zero_width and git_text or '',
        profile_duration = status and status.duration or '',
        git_status = git_zero_width and '' or git_text,
        upstream = status and status.upstream_prompt or '',
        fetch_age = repo and repo.fetch_age_prompt or '',
        stash = repo and repo.stash_prompt or '',
        python = cache.python_prompt,
        command_duration = duration,
        clock = color.now .. date('%H:%M:%S') .. color.reset,
    })
end

function pf:surround()
    if not active then return end
    -- clear line code before left prompt to clean entire line (left & right) before prompt render
    -- otherwise stray glyphs can persist if left prompt gets shorter after async call
    -- https://invisible-island.net/xterm/ctlseqs/ctlseqs.html

    -- '\x1b' is hex ASCII 27 for Esc, '[' is Control Sequence Introducer (CSI)
    -- 2K is the parameter + command: K = EL (Erase in Line), 2K = clear the entire line

    -- prefix, suffix, rprefix, rsuffix
    return '\x1b[2K', '', '', ''
end

-- transient prompt (opt-in via 'clink set prompt.transient always'): past
-- prompts collapse to just the exit marker, keeping scrollback compact
function pf:transientfilter()
    if not active then return end
    return errorlevel_prompt_char()
end

function pf:transientrightfilter()
    if not active then return end
    -- time when the command was submitted, replacing the live clock
    return config.color.took .. date('%H:%M:%S') .. config.color.reset
end

-- ===== snapline-bench and snapline-legend commands =====

-- benchmark Clink git API calls and snapline alternatives; typed as the
-- 'snapline-bench' command at the prompt (runs blocking, a few seconds)
local function time_loop(f, n)
    f() -- warm filesystem and command caches before measuring
    local t = clock()
    for _ = 1, n do
        f()
    end
    return (clock() - t) / n
end

local function run_bench()
    clink.print(config.color.took .. 'snapline bench: mean per call after 1 warmup; red >10ms' .. config.color.reset)
    local function measure(title, n, rows)
        clink.print(config.color.took .. format('%s (%d calls)', title, n) .. config.color.reset)
        for i = 1, #rows do
            local name, fn = rows[i][1], rows[i][2]
            if fn then
                local duration = time_loop(fn, n)
                local color = duration > 0.01 and config.color.dirty or config.color.clean
                clink.print(color .. format('%32s', name) .. '   ' .. fmt_duration(duration) .. config.color.reset)
            end
        end
    end
    measure('cached prompt', 1000, {
        {'snapline left + right', function () pf:filter(); pf:rightfilter() end},
    })
    measure('Clink metadata', 1000, {
        {'git.getaction',           git.getaction},
        {'git.getgitdir',           git.getgitdir},
        {'git.getcommondir',        git.getcommondir},
        {'git.getbranch',           git.getbranch},
        {'git.getremote',           git.getremote},
        {'git.isgitdir',            git.isgitdir},
        {'git.getsystemname',       git.getsystemname},
    })
    measure('Clink subprocess calls', 25, {
        {'git.hasstash',            git.hasstash},
        {'git.getstashcount',       git.getstashcount},
        {'git.getaheadbehind',      git.getaheadbehind},
        {'git.getstatus',           git.getstatus},
        {'git.getconflictstatus',   git.getconflictstatus},
    })
    measure('Snapline async collection (timed synchronously here)', 25, {
        {'collect_status (full scan)', function ()
            return collect_status(new_status())
        end},
    })
    if config.untracked_refresh_interval and config.untracked_refresh_interval > 0 then
        local status = new_status()
        measure('Snapline async collection (reuse untracked count)', 25, {
            {'collect_status (reuse count)', function ()
                status.untracked_at = clock()
                return collect_status(status)
            end},
        })
    end
end

-- print the action and status glyph legend built from the active config, so
-- it always shows the configured glyphs; typed as the 'snapline-legend' command
local function run_legend()
    local fmt, act, repo, col = config.status_format, config.action_symbol,
        config.repo_state_symbol, config.color

    -- pad to visible width: nerd glyphs are 3-4 bytes but render as 1-2 cells
    local function pad(s, width)
        local cells = console.cellcount(s)
        return s .. (' '):rep(width > cells and width - cells or 1)
    end
    -- replace the count placeholder in a status format, e.g. '⇡%d' > '⇡N'
    local function sample(f, n)
        return (f:gsub('%%[ds]', n or 'N'))
    end
    local function print_rows(title, color, rows)
        clink.print(col.took .. title .. col.reset)
        for i = 1, #rows do
            local r = rows[i]
            local line = '  ' .. pad(r[1], 16) .. color .. pad(r[2], 10) .. col.reset
            if r[3] then
                line = line .. pad(r[3], 16) .. color .. r[4] .. col.reset
            end
            clink.print(line)
        end
    end

    print_rows('status', col.clean, {
        { 'ahead',          sample(fmt.ahead),          'behind',     sample(fmt.behind) },
        { 'diverged',       fmt.diverged .. sample(fmt.ahead, 'A') .. sample(fmt.behind, 'B'),
                                                        'conflicted', sample(fmt.conflicted) },
        { 'staged',         sample(fmt.staged),         'modified',   sample(fmt.modified) },
        { 'renamed',        sample(fmt.renamed),        'deleted',    sample(fmt.deleted) },
        { 'tracked',        sample(fmt.tracked),        'untracked',  sample(fmt.untracked) },
        { 'stashed',        sample(fmt.stashed),        'ab unknown', fmt.ab_unknown },
        { 'fetch age',      sample(fmt.fetch_age, 'Nd'), 'collecting', fmt.pending },
        { 'entry limit',    sample(fmt.truncated),       'async off',  fmt.async_off },
        { 'Git failed',     fmt.failed },
    })
    print_rows('action', col.state, {
        { 'int rebase',     act.rebase_i,       'rebase merge', act.rebase_m },
        { 'rebase',         act.rebase,         'mail split',   act.am },
        { 'mail s. rebase', act.am_rebase,      'merging',      act.merging },
        { 'cherry-picking', act.cherry_picking, 'reverting',    act.reverting },
        { 'bisecting',      act.bisecting,      'unknown',      act.unknown },
        { 'progress',       act.rebase_i .. 'N/M' },
    })
    print_rows('repository', col.state, {
        { 'index lock',     repo.index_lock, 'shallow',     repo.shallow },
        { 'sparse checkout', repo.sparse,    'linked worktree', repo.worktree },
        { 'submodule',      repo.submodule },
    })
    print_rows('marks', col.reset, {
        { 'branch',         config.branch_symbol, 'exit code',  config.error_symbol .. 'N' },
    })
end

-- ===== events =====

-- onfilterinput sees the text after earlier input filters, which is what cmd
-- will actually run
clink.onfilterinput(function (text)
    if not active then return end
    record_input(text)
    if type(text) ~= 'string' then return end
    if text:match('^%s*snapline%-bench%s*$') then
        run_bench()
        return '', false
    elseif text:match('^%s*snapline%-legend%s*$') then
        run_legend()
        return '', false
    end
end)

-- Blank input is measured too: it shows the real Enter-to-prompt roundtrip
-- (including cmd's hidden errorlevel capture), never a stale reading.
clink.onendedit(function ()
    last_start = clock()
    -- The session-scoped coroutines end with this edit session, and a child
    -- that one of them started has its own copy of the request variables.
    -- Remove the variables before cmd starts the submitted command, which
    -- would otherwise inherit them.
    release_probe(watcher)
    if worker and not worker_kept then release_probe(worker) end
end)

clink.onbeginedit(function ()
    -- capture the command duration first, before the cache refresh below
    -- adds its own microseconds to it
    if last_start then
        last_dur_s = clock() - last_start
        last_start = nil
    end
    -- Clink returns an empty string when no .clinkprompt is selected; when
    -- one is, snapline stands down instead of mixing two prompts.
    local selected = clink.getclinkprompt()
    local enabled = not (type(selected) == 'string' and selected ~= '')
    if active and not enabled then
        -- Kept workers can outlive the selected prompt. Discard in-flight
        -- results and rediscover the cwd when Snapline becomes active again.
        state_version = state_version + 1
        refresh_pending, cache = false, new_cache()
    end
    active = enabled
    release_probe(watcher)  -- Clink canceled the session-scoped coroutine at edit end.
    if worker and not worker_kept then release_probe(worker) end
    watcher = nil
    screen.first = true
    if not screen.kept then screen.worker = nil end
    session_refresh_started = not active
    if not active then return end
    if #notes > 0 then
        for i = 1, #notes do
            clink.print(config.color.took .. notes[i] .. config.color.reset)
        end
        notes = {}
    end
    local started = clock()
    refresh_runtime_cache()
    -- Report an over-budget edit boundary once per folder.
    local spent = clock() - started
    if spent > SYNC_BUDGET and not slow_boundary[cache.cwd] then
        slow_boundary[cache.cwd] = true
        note(format('snapline: prompt boundary blocked for %s in %s', fmt_duration(spent), cache.cwd))
    end
end)
