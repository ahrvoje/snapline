-- snapline test harness: stubs clink/git/popenyield and drives full edit
-- sessions against the shipped snapline.lua using clink's own Lua runtime
--
--     clink lua test\harness.lua        (from the repo root)
--
-- Each run owns a new temporary tree, including when two suites run at once.
local script_dir = debug.getinfo(1, 'S').source:match('^@(.*[\\/])') or '.\\'
local SNAPLINE = script_dir .. '..\\snapline.lua'
local fixture_name = 'snapline-harness-' .. os.createguid()
local fixture_dir = path.join(os.gettemppath(), fixture_name)
assert(not os.isdir(fixture_dir) and os.mkdir(fixture_dir))
local HERE = fixture_dir .. '\\'
local REPO_GD  = HERE .. 'fakerepo\\.git'

local function write_fixture(path, content)
    local f = assert(io.open(path, 'wb'))
    f:write(content)
    f:close()
end

-- fixture tree with real files: stash reflog with 2 entries, FETCH_HEAD
-- 5 days old, index/HEAD/refs for the watcher
do
    assert(os.mkdir(REPO_GD .. '\\logs\\refs'))
    assert(os.mkdir(REPO_GD .. '\\refs\\heads'))
    write_fixture(REPO_GD .. '\\index', 'DIRC fake index content')
    write_fixture(REPO_GD .. '\\HEAD', 'ref: refs/heads/main\n')
    write_fixture(REPO_GD .. '\\FETCH_HEAD', 'abc123 def456 fetched\n')
    write_fixture(REPO_GD .. '\\logs\\refs\\stash', 'l1 stash@{0}\nl2 stash@{1}\n')
    write_fixture(REPO_GD .. '\\refs\\heads\\main', 'abc123\n')
    assert(os.touch(REPO_GD .. '\\FETCH_HEAD', os.time() - 5 * 86400))
end

local DIRTY_SGR = '\27[38;2;200;90;90m'
local CLEAN_SGR = '\27[32m'
local DIM_SGR   = '\27[38;5;242m'
local REAL_CONSOLE = console
local REAL_CLOCK = os.clock

local tests, fails = 0, 0
local function check(cond, name)
    tests = tests + 1
    if cond then
        print('ok   ' .. name)
    else
        fails = fails + 1
        print('FAIL ' .. name)
    end
end

-- strip OSC/SGR/EL escapes for content matching
local function plain(s)
    s = s or ''
    s = s:gsub('\27%][^\27]*\27\\', '')
    s = s:gsub('\27%[[%d;:]*m', '')
    s = s:gsub('\27%[2K', '')
    return s
end

-- the SGR code in effect where glyph starts (color correctness checks)
local function color_at(s, glyph)
    local i = s:find(glyph, 1, true)
    if not i then return nil end
    local seg, last = s:sub(1, i - 1), nil
    for code in seg:gmatch('(\27%[[%d;:]*m)') do last = code end
    return last
end

if rawget(_G, 'NONL') == nil then
    rawset(_G, 'NONL', '\1NONL\1')
end

-- ===== stubs =====
local H  -- per-suite harness state
local G = {}  -- git repo state
local P = { calls = 0, lastcmd = '', porcelain = '', fail = false, slow = false,
            raise = false, stash_count = 2,
            errorlevel = 0, aliases = {}, env = {}, async = true,
            remote = false, remote_path = nil, clock_step = 0,
            registration_fail = false, close_hook = nil,
            chdir_fail = false, lastcwd = nil }
local CWD = { path = 'C:\\work\\proj' }
local NOW = 1000

-- Clink gives every coroutine its own working directory: captured at
-- creation, restored on each resume, saved again at each yield.  A long-lived
-- coroutine therefore never follows the prompt's cwd by itself.
local co_cwd = setmetatable({}, { __mode = 'k' })
local real_create, real_resume = coroutine.create, coroutine.resume
local creates_inside_co = 0
coroutine.create = function (f)
    local _, is_main = coroutine.running()
    if not is_main then creates_inside_co = creates_inside_co + 1 end
    local co = real_create(f)
    co_cwd[co] = CWD.path
    if H then H.cos[#H.cos + 1] = co end
    return co
end
coroutine.resume = function (co, ...)
    local outer = CWD.path
    CWD.path = co_cwd[co] or outer
    local result = table.pack(real_resume(co, ...))
    co_cwd[co], CWD.path = CWD.path, outer
    return table.unpack(result, 1, result.n)
end

-- G.repos, when set, maps a worktree root to { gitdir, branch, porcelain } and
-- makes the git stub resolve the repository from the current directory, like
-- real git does.  Otherwise the single G.gitdir repo answers everywhere.
local function repo_at(dir)
    while dir do
        if G.repos[dir] then return G.repos[dir], dir end
        dir = dir:match('^(.*)\\[^\\]+$')
    end
end

local function make_clink_stub()
    return {
        promptfilter = function () H.pf = {}; return H.pf end,
        promptcoroutine = function (f, cookie)
            if not H.prompt_jobs[cookie] then
                -- Clink runs the filters again when a prompt coroutine completes.
                H.prompt_jobs[cookie] = coroutine.create(function ()
                    f(true)
                    H.refilter_pending = true
                end)
            end
        end,
        onbeginedit = function (f) H.beginedit[#H.beginedit + 1] = f end,
        onendedit = function (f) H.endedit[#H.endedit + 1] = f end,
        onfilterinput = function (f) H.filterinput[#H.filterinput + 1] = f end,
        -- From a coroutine, Clink runs the filters again as soon as control
        -- returns to the main thread.
        refilterprompt = function ()
            H.refilters = H.refilters + 1
            H.refilter_pending = true
        end,
        runcoroutineuntilcomplete = function (co)
            if P.registration_fail then error('simulated coroutine registration failure') end
            H.keep[co] = true
        end,
        runonmain = function (f)
            if select(2, coroutine.running()) then f() else H.onmain[#H.onmain + 1] = f end
        end,
        setcoroutineinterval = function () end,
        setcoroutinename = function () end,
        getclinkprompt = function () return H.active_prompt end,
        print = function (...)
            local parts = {}
            local args = {...}
            for i = 1, #args do
                if args[i] ~= NONL then parts[#parts + 1] = tostring(args[i]) end
            end
            H.printed[#H.printed + 1] = table.concat(parts, ' ')
        end,
    }
end

local function make_console_stub()
    return {
        cellcount = function (text)
            local cells = REAL_CONSOLE and REAL_CONSOLE.cellcount and REAL_CONSOLE.cellcount(text)
            return cells or #plain(text)
        end,
    }
end

local function make_git_stub()
    return {
        getgitdir = function ()
            G.gitdir_calls = (G.gitdir_calls or 0) + 1
            if G.repos then
                local repo, root = repo_at(CWD.path)
                if repo then return repo.gitdir, repo.gitdir, root end
                return nil
            end
            return G.gitdir, G.workspace_dir or G.gitdir, G.root or CWD.path
        end,
        getcommondir = function ()
            if G.repos then
                local repo = repo_at(CWD.path)
                return repo and repo.gitdir
            end
            return G.commondir or G.gitdir
        end,
        getbranch = function (git_dir, fast)
            G.branch_git_dir, G.branch_fast = git_dir, fast
            if G.repos then
                local repo = repo_at(CWD.path)
                return repo and repo.branch
            end
            return G.branch
        end,
        getaction = function () return G.action, G.action_step, G.action_total end,
        makecommand = function (cmd) return 'git --no-optional-locks ' .. cmd .. ' 2>nul' end,
        getremote = function () return 'origin' end,
        isgitdir = function (dir)
            if G.repos then
                local r = G.repos[dir]
                return r and r.gitdir
            end
            local root = G.root or 'C:\\work\\proj'
            if dir == root then return G.gitdir end
            -- Like Clink, answer with the drive letter the caller used.
            if G.gitdir and dir and dir:sub(2) == root:sub(2) and dir:lower() == root:lower() then
                return dir:sub(1, 1) .. G.gitdir:sub(2)
            end
        end,
        getsystemname = function () return 'git' end,
        hasstash = function () return false end,
        getstashcount = function () return 0 end,
        getaheadbehind = function () return '0', '0' end,
        getstatus = function () return {} end,
        getconflictstatus = function () return false end,
    }
end

io.popenyield = function (cmd, mode)
    local out = ''
    -- A cmd AutoRun command prints before every child. Text mode drops its CR.
    local autorun = P.autorun and (mode == 'rb' and P.autorun or P.autorun:gsub('\r\n', '\n')) or ''
    if cmd:find('mode.com" con', 1, true) then
        P.width_reads = P.width_reads + 1
        while P.hold_width do coroutine.yield() end
        local output = 'Rows:  30\r\nColumns:   ' .. H.console_width .. '\r\nPage:  852\r\n'
        -- With a cmd AutoRun command, answer in the layout of the real tool.
        if P.autorun then
            output = autorun .. '\nStatus for device CON:\n----------------------\n' ..
                '    Lines:          30\n    Columns:        ' .. H.console_width .. '\n    Code page:      852\n\n'
        end
        return {read = function () return output end}, function () return true end
    end
    if cmd:find('snapline metadata', 1, true) then
        local key = assert(cmd:match("local k='(SNAPLINE_PROBE_%x+_%d+_)'"))
        local count = tonumber(assert(cmd:match(',k,(%d+)%)')))
        P.probes = P.probes + 1
        if P.hold_probe and not P.held_key and P.env[key .. '1'] == 'snapshot' then
            P.held_key = key
            while P.hold_probe do coroutine.yield() end
        end
        -- Exercise the shipped child entry point and the Windows CRT's
        -- stdout LF translation, including inside binary fingerprints.
        local child = assert(loadfile(assert(P.env[key .. '0'])))
        local reply = assert(cmd:match("io%.write%('([^']+)',"))
        local bytes = (P.autorun or '') .. reply .. child('snapline metadata', key, count):gsub('\n', '\r\n')
        return {read = function () return bytes end}, function () return true end
    end
    P.spawns = P.spawns + 1
    if P.nogit and cmd:find('git --no-optional-locks', 1, true) then
        -- cmd reports a missing program in the display language and exits with 1
        return { read = function () return "Der Befehl \"git\" ist entweder falsch geschrieben oder\n" end },
            function () return nil, 'exit', 1 end
    end
    if cmd:find('config --includes', 1, true) then P.config_reads = P.config_reads + 1 end
    if cmd:find('rev-parse --path-format', 1, true) then P.discoveries = P.discoveries + 1 end
    if cmd:find('/pyvenv.cfg', 1, true) then
        P.venv_probes = P.venv_probes + 1
        local f = io.open(P.env.VIRTUAL_ENV .. '\\pyvenv.cfg', 'rb')
        if f then out = f:read(8192) or ''; f:close() end
    elseif cmd:find('status --porcelain', 1, true) then
        P.calls = P.calls + 1
        P.lastcmd, P.lastcwd = cmd, CWD.path
        local lines = {}
        local repo = G.repos and repo_at(CWD.path)
        for line in (repo and repo.porcelain or P.porcelain):gmatch('[^\r\n]+') do
            if not (cmd:find('--untracked-files=no ', 1, true) and line:sub(1, 1) == '?') then
                lines[#lines + 1] = line
            end
        end
        if P.stash_count and P.stash_count > 0 then
            lines[#lines + 1] = '# stash ' .. P.stash_count
        end
        out = table.concat(lines, '\n')
    elseif cmd:find('rev-parse --path-format', 1, true) then
        local gd, workspace, root = git.getgitdir()
        if not gd then
            return { read = function () return autorun .. 'fatal: not a git repository (or any of the parent directories): .git\n' end },
                function () return nil, 'exit', 128 end
        end
        local common = git.getcommondir() or gd
        root = G.root or (not G.repos and 'C:\\work\\proj') or root
        out = table.concat({'true', gd, common, root, gd .. '\\index'}, '\n') .. '\n'
        if gd == common and workspace ~= gd then out = out .. 'C:\\super\n' end
    elseif cmd:find('rev-parse --symbolic', 1, true) then
        out = (P.upstream_ref or 'refs/remotes/origin/main') .. '\n'
    elseif cmd:find('config --includes', 1, true) then
        out = P.config_output or 'command line:\0branch.main.merge\nrefs/heads/main\0'
        if P.sparse then out = out .. 'command line:\0core.sparsecheckout\ntrue\0' end
    end
    out = autorun .. out
    local yielded = false
    local pos = 1
    local file = {
        read = function (_, mode)
            if cmd:find('status --porcelain', 1, true) then
                P.status_read_size = math.max(P.status_read_size, type(mode) == 'number' and mode or math.huge)
            end
            if P.raise and cmd:find('status --porcelain', 1, true) then error('simulated popen read failure') end
            while P.blocked and P.blocked[CWD.path] and cmd:find('status --porcelain', 1, true) do
                coroutine.yield()
            end
            if P.slow and not yielded and cmd:find('status --porcelain', 1, true) then
                yielded = true
                coroutine.yield()
            end
            if type(mode) == 'number' then
                if pos > #out then return nil end
                local chunk = out:sub(pos, pos + mode - 1)
                pos = pos + #chunk
                if cmd:find('status --porcelain', 1, true) then
                    P.status_bytes = P.status_bytes + #chunk
                    NOW = NOW + P.status_read_cost
                end
                return chunk
            end
            if mode == '*l' then
                if pos > #out then return nil end
                local nl = out:find('\n', pos, true)
                local line
                if nl then
                    line, pos = out:sub(pos, nl - 1), nl + 1
                else
                    line, pos = out:sub(pos), #out + 1
                end
                return line
            end
            return out
        end,
        close = function () return not P.fail end,
        seek = function () return 0 end,
    }
    return file, function ()
        -- close_hook mutates the repo the instant git exits, before snapline
        -- can take its after-signature
        if P.close_hook and cmd:find('status --porcelain', 1, true) then
            local hook = P.close_hook
            P.close_hook = nil
            hook()
        end
        return not (P.fail and cmd:find('status --porcelain', 1, true))
    end
end

-- The root of every fake repository holds a .git entry, as on a real disk.
local real_isdir = os.isdir
os.isdir = function (p)
    local root = G.repos and p and p:match('^(.*)\\%.git$')
    return root and G.repos[root] and true or real_isdir(p)
end
os.getcwd = function ()
    if P.chdir_fail and not select(2, coroutine.running()) then return nil end
    return CWD.path
end
os.getenv = function (name)
    if name == 'COLUMNS' then return P.env.COLUMNS or tostring(H.console_width) end
    return P.env[name]
end
os.setenv = function (name, value) P.env[name] = value; return true end
os.geterrorlevel = function () return P.errorlevel end
os.getaliases = function () return P.aliases end
os.getalias = function (name)
    for i = 1, #P.aliases do
        if P.aliases[i]:lower() == name:lower() then return 'replacement' end
    end
end
os.getdrivetype = function (path)
    -- Like the real API, classify only a UNC path or a volume root.
    if not (path:match('^[\\/][\\/]') or path:match('^%a:[\\/]?$')) then return 'invalid' end
    return (P.remote or (P.remote_path and path and
        path:lower():find(P.remote_path:lower(), 1, true))) and 'remote' or 'fixed'
end
os.clock = function ()
    local value = NOW
    NOW = NOW + P.clock_step
    return value
end

-- ===== session simulation =====
local function beginedit()
    H.prompt_jobs = {}
    for i = 1, #H.beginedit do H.beginedit[i]() end
end

local function endedit(line)
    for i = 1, #H.endedit do H.endedit[i](line) end
    local replaced, filtered = nil, line
    H.filter_stopped = false
    for i = 1, #H.filterinput do
        local r, continue = H.filterinput[i](filtered)
        if r ~= nil then replaced, filtered = r, r end
        if continue == false then
            H.filter_stopped = true
            break
        end
    end
    -- clink cancels coroutines at session end unless runcoroutineuntilcomplete
    local alive = {}
    for i = 1, #H.cos do
        local co = H.cos[i]
        if H.keep[co] and coroutine.status(co) ~= 'dead' then
            alive[#alive + 1] = co
        end
    end
    H.cos = alive
    return replaced
end

-- one scheduler pass: resume every alive coroutine once
local function tick()
    local snapshot = {}
    for i = 1, #H.cos do snapshot[i] = H.cos[i] end
    for i = 1, #snapshot do
        if coroutine.status(snapshot[i]) == 'suspended' then
            local ok, err = coroutine.resume(snapshot[i])
            if not ok then
                fails = fails + 1
                print('COROUTINE ERROR: ' .. tostring(err))
            end
            if H.refilter_pending then
                H.refilter_pending = false
                H.pf:filter()
                H.pf:rightfilter()
            end
        end
    end
    local callbacks = H.onmain
    H.onmain = {}
    for _, callback in ipairs(callbacks) do callback() end
end

local function load_snapline(overrides)
    H = { cos = {}, keep = {}, onmain = {}, beginedit = {}, endedit = {}, filterinput = {},
          refilters = 0, printed = {}, pf = nil, active_prompt = '', console_width = 200 }
    rawset(_G, 'snapline_config', overrides)
    rawset(_G, 'clink', make_clink_stub())
    rawset(_G, 'git', make_git_stub())
    rawset(_G, 'console', make_console_stub())
    rawset(_G, 'settings', { get = function (name)
        if name == 'prompt.async' then return P.async end
    end })
    G.gitdir, G.branch, G.action, G.commondir = nil, nil, nil, nil
    G.workspace_dir, G.root, G.repos = nil, nil, nil
    G.action_step, G.action_total = nil, nil
    G.branch_git_dir, G.branch_fast = nil, nil
    G.gitdir_calls = 0
    P.config_reads, P.status_read_size, P.discoveries = 0, 0, 0
    P.status_bytes, P.status_read_cost = 0, 0
    P.venv_probes = 0
    P.width_reads = 0
    P.hold_width = false
    P.probes, P.held_key, P.hold_probe = 0, nil, false
    P.calls, P.spawns, P.lastcmd, P.porcelain, P.config_output = 0, 0, '', '', nil
    P.fail, P.slow, P.raise, P.stash_count = false, false, false, 2
    P.blocked = nil
    P.errorlevel, P.aliases, P.env, P.sparse = 0, {}, {}, false
    P.async, P.remote, P.remote_path, P.clock_step = true, false, nil, 0
    P.registration_fail, P.close_hook = false, nil
    P.autorun, P.nogit = nil, false
    P.chdir_fail, P.lastcwd = false, nil
    CWD.path = 'C:\\work\\proj'
    NOW = 1000
    dofile(SNAPLINE)
end

-- ===== porcelain fixtures =====
local PORC_DIRTY = table.concat({
    '# branch.oid 1234567890abcdef',
    '# branch.head main',
    '# branch.upstream origin/main',
    '# branch.ab +1 -2',
    '1 .M N... 100644 100644 100644 aaa bbb file1.txt',
    '1 M. N... 100644 100644 100644 aaa bbb file0.txt',
    '? newfile.txt',
}, '\n')
local PORC_STAGED = table.concat({
    '# branch.oid 1234567890abcdef',
    '# branch.head main',
    '# branch.upstream origin/main',
    '# branch.ab +0 -0',
    '1 M. N... 100644 100644 100644 aaa bbb file0.txt',
}, '\n')
local PORC_CLEAN = table.concat({
    '# branch.oid 1234567890abcdef',
    '# branch.head main',
    '# branch.upstream origin/main',
    '# branch.ab +0 -0',
}, '\n')
local PORC_AHEAD = table.concat({
    '# branch.oid 1234567890abcdef',
    '# branch.head main',
    '# branch.upstream origin/main',
    '# branch.ab +1 -0',
}, '\n')
local PORC_AB_UNKNOWN = table.concat({
    '# branch.oid 1234567890abcdef',
    '# branch.head main',
    '# branch.upstream origin/main',
    '# branch.ab +? -?',
}, '\n')
local PORC_COMBINED = table.concat({
    '# branch.oid 1234567890abcdef',
    '# branch.head main',
    '# branch.upstream origin/main',
    '# branch.ab +0 -0',
    '1 AM N... 000000 100644 100644 aaa bbb added-then-modified.txt',
    '1 MM N... 100644 100644 100644 aaa bbb staged-and-modified.txt',
    '2 RM N... 100644 100644 100644 aaa bbb R100 renamed-and-modified.txt\toriginal.txt',
}, '\n')

-- =====================================================================
print('===== suite 1: default config =====')
local create_guid = os.createguid
os.createguid = function () return nil end
load_snapline(nil)
os.createguid = create_guid
check(H.pf ~= nil and H.pf.filter ~= nil, 'snapline still registers the prompt if Windows cannot create a GUID')

-- T1 outside a repo
beginedit()
local left  = H.pf:filter()
local right = H.pf:rightfilter()
check(left ~= nil, 'empty getclinkprompt value keeps snapline active')
check(plain(left):find('proj > ', 1, true) ~= nil, 'non-repo left prompt shows dir and marker')
check(plain(right):match('%d%d:%d%d:%d%d') ~= nil, 'right prompt shows clock')
check(P.spawns == 0 and P.probes == 0, 'outside discovery starts no subprocess on the input thread')
tick() -- the first background discovery confirms this is an ordinary folder

-- Last-command duration is content-width, not padded to a fixed field.
endedit('echo duration')
NOW = NOW + 0.007
beginedit()
right = plain(H.pf:rightfilter())
check(right:match('^7ms %d%d:%d%d:%d%d$') ~= nil,
    'single-digit duration has no leading empty space')

endedit('echo zero duration')
beginedit()
right = plain(H.pf:rightfilter())
check(right:match('^0ms %d%d:%d%d:%d%d$') ~= nil,
    'exact-zero command duration is always rendered as 0ms')

-- T2 first status in a repo
G.gitdir, G.branch = REPO_GD, 'main'
local progress_dir = REPO_GD .. '\\rebase-merge'
os.mkdir(progress_dir)
write_fixture(progress_dir .. '\\interactive', '')
write_fixture(progress_dir .. '\\msgnum', '3\n')
write_fixture(progress_dir .. '\\end', '12\n')
P.porcelain = PORC_DIRTY
endedit('git checkout main')
beginedit()
left  = H.pf:filter()
right = H.pf:rightfilter()
check(not plain(left):find('', 1, true), 'the first render waits for evidence before showing a branch')
check(plain(right):find('…', 1, true) ~= nil, 'placeholder … while first status collects')
check(color_at(right, '…') == DIM_SGR, 'placeholder is dimmed')
check(P.calls == 0, 'prompt render spawned nothing synchronously')
local cold_refilters = H.refilters
tick()
left = plain(H.pf:filter())
check(left:find('main', 1, true) ~= nil and G.branch_git_dir == nil,
    'background collection shows the branch without calling Clink’s unbounded HEAD reader')
check(left:find('Ri3/12', 1, true) ~= nil, 'the confirmed snapshot shows the action and step/total progress')
check(P.calls == 1, 'exactly one git status ran')
check(P.lastcmd:find('--show-stash', 1, true) ~= nil, 'status command collects stash count')
check(P.lastcmd:find('--ignore-submodules=dirty', 1, true) ~= nil and
      P.lastcmd:find('--ignore-submodules=all', 1, true) == nil,
    'status preserves changed submodule commits without scanning nested dirt')
check(H.refilters == cold_refilters + 2, 'entry shows counts first, then confirmed action and fetch age')
left  = H.pf:filter()
right = H.pf:rightfilter()
check(P.calls == 1, 'refilter did not spawn another git (session gate)')
local pright = plain(right)
check(pright:find('⇕⇡1⇣2', 1, true) ~= nil, 'diverged ahead/behind rendered')
check(pright:find('!1', 1, true) and pright:find('+1', 1, true) and pright:find('??1', 1, true),
    'modified/staged/untracked counts rendered')
check(color_at(right, '⇕⇡1⇣2') == DIRTY_SGR, 'dirty status rendered red')
check(color_at(left, 'main') == DIRTY_SGR, 'dirty branch rendered red')
check(pright:find('≡2', 1, true) ~= nil, 'stash count parsed from porcelain status')
check(pright:find('~5d', 1, true) ~= nil, 'fetch age shown for old FETCH_HEAD')
check(pright:find('origin', 1, true) ~= nil and pright:find('origin/main', 1, true) == nil,
    'upstream abbreviated to remote name')

-- T3 blank Enter reuse
G.action, G.action_step, G.action_total = nil, nil, nil
local cached_identity_calls = G.gitdir_calls
endedit('')
beginedit()
H.pf:filter()
right = H.pf:rightfilter()
tick()
check(P.calls == 1, 'blank Enter reused status without spawning git')
check(G.gitdir_calls == cached_identity_calls,
    'blank Enter reused repository identity without a synchronous discovery probe')
check(color_at(right, '⇕⇡1⇣2') == DIRTY_SGR, 'reused status rendered undimmed')

-- T4 neutral command reuse
endedit('git log -3')
beginedit(); H.pf:filter(); tick()
check(P.calls == 1, 'git log reused status without spawning git')
endedit('dir *.lua')
beginedit(); H.pf:filter(); tick()
check(P.calls == 1, 'dir reused status without spawning git')

-- T5 non-neutral input refreshes, dims while pending
P.porcelain = PORC_STAGED
local c5 = P.calls
endedit('git add .')
beginedit(); H.pf:filter()
right = H.pf:rightfilter()
check(color_at(right, '⇕⇡1⇣2') == DIM_SGR, 'stale glyphs dimmed while refresh pending')
tick()
check(P.calls == c5 + 1, 'git add triggered a refresh')
H.pf:filter()
right = H.pf:rightfilter()
pright = plain(right)
check(pright:find('+1', 1, true) ~= nil and pright:find('!1', 1, true) == nil, 'new status applied')
check(color_at(right, '+1') == DIRTY_SGR, 'applied status recolored')
endedit('git log > out.txt')
beginedit(); H.pf:filter(); tick()
check(P.calls == c5 + 2, 'redirection forces a refresh')
H.pf:filter()
P.aliases = { 'dir' }
endedit('dir')
beginedit(); H.pf:filter(); tick()
check(P.calls == c5 + 3, 'doskey-shadowed neutral command forces a refresh')
H.pf:filter()
P.aliases = {}

-- A potentially mutating command must force a full untracked scan even when
-- the previous full scan was less than two seconds ago.
local cu = P.calls
P.porcelain = PORC_DIRTY
P.stash_count = 0
endedit('echo x > newfile.txt')
beginedit(); H.pf:filter(); tick(); H.pf:filter()
check(P.calls == cu + 1, 'mutating command triggered status immediately')
check(P.lastcmd:find('--untracked-files=all', 1, true) ~= nil,
    'mutating command invalidated throttled untracked count')
right = H.pf:rightfilter()
check(plain(right):find('??1', 1, true) ~= nil, 'new untracked entry shown immediately')
check(plain(right):find('≡', 1, true) == nil, 'zero porcelain stash count clears cached stash')
P.porcelain = PORC_STAGED

-- T6 in-flight refresh crossing sessions: abandoned on mutation
P.slow = true
local c6 = P.calls
endedit('git add a')
beginedit(); H.pf:filter()
tick()  -- collection A starts its popen and yields mid-read
check(P.calls == c6 + 1, 'slow refresh started')
local r0 = H.refilters
endedit('git add b')
beginedit(); H.pf:filter()
tick()  -- A completes stale and is dropped; collection B starts and yields
check(P.calls == c6 + 2, 'in-flight refresh abandoned after mutating input, new one started')
tick()  -- B completes and applies
check(H.refilters == r0 + 1, 'abandoned refresh did not apply or refilter')
P.slow = false
H.pf:filter()

-- T7 failed refresh keeps status visibly stale
P.fail = true
endedit('git add c')
beginedit(); H.pf:filter(); tick()
H.pf:filter()
right = H.pf:rightfilter()
check(color_at(right, '+1') == DIM_SGR, 'failed refresh leaves status dimmed')
P.fail = false
local failed_calls = P.calls
endedit('')
beginedit(); H.pf:filter(); tick()
check(P.calls == failed_calls + 1, 'blank Enter retries a failed refresh despite fresh old cache')
H.pf:filter()
right = H.pf:rightfilter()
check(color_at(right, '+1') == DIRTY_SGR, 'status recovers after blank-Enter retry')

-- Exceptions inside collection must clear the collecting marker and permit
-- the following session to retry normally.
P.raise = true
endedit('git add throws')
beginedit(); H.pf:filter(); tick(); H.pf:filter()
right = H.pf:rightfilter()
check(color_at(right, '+1') == DIM_SGR, 'collection exception leaves cached status visibly stale')
P.raise = false
local raised_calls = P.calls
endedit('')
beginedit(); H.pf:filter(); tick(); H.pf:filter()
check(P.calls == raised_calls + 1, 'collection exception cleaned up and retried next session')
check(color_at(H.pf:rightfilter(), '+1') == DIRTY_SGR, 'status recovers after collection exception')

-- T8 upstream with unknown ahead/behind
P.porcelain = PORC_AB_UNKNOWN
endedit('git add e')
beginedit(); H.pf:filter(); tick(); H.pf:filter()
right = H.pf:rightfilter()
check(plain(right):find('⇡?', 1, true) ~= nil, 'ab_unknown glyph rendered for +? -?')

-- X (index) and Y (worktree) are independent dimensions.  A single path can
-- therefore contribute to both staged/renamed and modified counters.
P.porcelain = PORC_COMBINED
endedit('git add combined')
beginedit(); H.pf:filter(); tick(); H.pf:filter()
pright = plain(H.pf:rightfilter())
check(pright:find('+2', 1, true) ~= nil and pright:find('!3', 1, true) ~= nil and
      pright:find('»1', 1, true) ~= nil,
    'combined AM/MM/RM states count staged, modified, and renamed independently')
P.porcelain = PORC_AB_UNKNOWN
endedit('git reset combined fixture')
beginedit(); H.pf:filter(); tick(); H.pf:filter()

-- T9 cd within the same repo carries the status
CWD.path = 'C:\\work\\proj\\sub'
local c9 = P.calls
endedit('cd sub')
beginedit(); H.pf:filter(); tick()
check(P.calls == c9, 'cd within repo reused status without spawning git')
right = H.pf:rightfilter()
check(plain(right):find('⇡?', 1, true) ~= nil, 'status carried across cd within repo')
check(plain(H.pf:filter()):find('sub > ', 1, true) ~= nil, 'left prompt shows new dir')

-- T10 leaving the repo clears the status
CWD.path = 'C:\\elsewhere'
G.gitdir, G.branch = nil, nil
local c10 = P.calls
endedit('cd C:\\elsewhere')
beginedit(); H.pf:filter(); tick()
right = H.pf:rightfilter()
check(plain(right):find('⇡?', 1, true) == nil and plain(right):find('≡', 1, true) == nil,
    'status cleared outside repo')
check(P.calls == c10, 'no spawn outside repo')

os.remove(progress_dir .. '\\msgnum')
os.remove(progress_dir .. '\\end')
os.remove(progress_dir .. '\\interactive')
os.rmdir(progress_dir)

-- T11 repo watcher: external change refreshes without Enter
CWD.path = 'C:\\work\\proj'
G.gitdir, G.branch = REPO_GD, 'main'
P.porcelain = PORC_DIRTY
endedit('cd C:\\work\\proj')
beginedit(); H.pf:filter(); tick(); H.pf:filter()
local calls0, ref1 = P.calls, H.refilters
local fh = io.open(REPO_GD .. '\\index', 'ab')
fh:write('x'); fh:close()
tick()
check(H.refilters == ref1 + 1, 'watcher detects external change while idle')
tick()
check(P.calls == calls0 + 1, 'watcher-triggered status ran')
check(H.refilters == ref1 + 2, 'watcher-triggered status applied and refiltered')
tick()
check(P.calls == calls0 + 1, 'watcher stable after refresh (no spawn loop)')

-- T11b push from another terminal: only the remote-tracking ref moves,
-- ahead count must clear without Enter
assert(os.mkdir(REPO_GD .. '\\refs\\remotes\\origin'))
fh = io.open(REPO_GD .. '\\refs\\remotes\\origin\\main', 'wb')
fh:write('abc123\n'); fh:close()
P.porcelain = PORC_STAGED
tick()
check(H.refilters == ref1 + 3, 'watcher detected remote-tracking ref update (push)')
tick()
check(P.calls == calls0 + 2, 'push-triggered status ran')
check(P.lastcmd:find('--untracked-files=no', 1, true) ~= nil,
    'ref-only watcher change preserves throttled untracked cache')
right = H.pf:rightfilter()
pright = plain(right)
check(pright:find('⇡', 1, true) == nil and pright:find('+1', 1, true) ~= nil,
    'ahead count cleared after push, status neutral')
tick()
check(P.calls == calls0 + 2, 'watcher stable after push refresh (no spawn loop)')

-- A ref rewrite normally keeps the same size and can share the same whole-
-- second mtime.  Content fingerprints must still notice it.
local same_size_calls, same_size_refilters = P.calls, H.refilters
fh = io.open(REPO_GD .. '\\refs\\remotes\\origin\\main', 'wb')
fh:write('def456\n'); fh:close()
P.porcelain = PORC_AHEAD
tick()
check(H.refilters == same_size_refilters + 1, 'watcher detects same-size ref rewrite')
tick()
check(P.calls == same_size_calls + 1, 'same-size ref rewrite triggered status')
check(plain(H.pf:rightfilter()):find('⇡1', 1, true) ~= nil,
    'same-size ref rewrite applied updated ahead state')
tick()

-- Reftable stacks change through tables.list rather than loose refs.
assert(os.mkdir(REPO_GD .. '\\reftable'))
fh = io.open(REPO_GD .. '\\reftable\\tables.list', 'wb')
fh:write('one.ref\n'); fh:close()
local reftable_calls = P.calls
tick(); tick()
check(P.calls == reftable_calls + 1, 'watcher detects reftable stack creation')
fh = io.open(REPO_GD .. '\\reftable\\tables.list', 'wb')
fh:write('two.ref\n'); fh:close()
reftable_calls = P.calls
tick(); tick()
check(P.calls == reftable_calls + 1, 'watcher detects same-size reftable stack rewrite')
tick()

-- Rebase progress files are watched by content so progress updates while idle.
assert(os.mkdir(REPO_GD .. '\\rebase-merge'))
fh = io.open(REPO_GD .. '\\rebase-merge\\msgnum', 'wb')
fh:write('1\n'); fh:close()
fh = io.open(REPO_GD .. '\\rebase-merge\\end', 'wb')
fh:write('3\n'); fh:close()
write_fixture(progress_dir .. '\\interactive', '')
local action_calls = P.calls
tick()
check(plain(H.pf:filter()):find('Ri1/3', 1, true) ~= nil,
    'watcher renders newly started action progress immediately')
tick()
check(P.calls == action_calls + 1, 'new action state triggered status')
tick()
fh = io.open(REPO_GD .. '\\rebase-merge\\msgnum', 'wb')
fh:write('2\n'); fh:close()
G.action_step = 2
action_calls = P.calls
tick()
check(plain(H.pf:filter()):find('Ri2/3', 1, true) ~= nil,
    'watcher detects same-size action progress rewrite')
tick()
check(P.calls == action_calls + 1, 'action progress rewrite triggered status')
tick()

-- T11c push lands while a commit-triggered refresh is still collecting:
-- the in-flight (pre-push) data must be abandoned, not deduped against
P.porcelain = PORC_AHEAD
P.slow = true
fh = io.open(REPO_GD .. '\\index', 'ab')
fh:write('y'); fh:close()
tick()  -- watcher detects the commit, starts slow refresh A
tick()  -- A spawns git (captures pre-push ahead output) and yields mid-read
local c11c = P.calls
fh = io.open(REPO_GD .. '\\refs\\remotes\\origin\\main', 'wb')
fh:write('def456def456\n'); fh:close()
P.porcelain = PORC_STAGED
P.slow = false
tick()  -- watcher detects the push mid-flight: A abandoned, B started
tick()  -- B collects post-push state and applies
check(P.calls == c11c + 1, 'mid-flight repo change started a replacement refresh')
right = H.pf:rightfilter()
pright = plain(right)
check(pright:find('⇡', 1, true) == nil and pright:find('+1', 1, true) ~= nil,
    'abandoned pre-push data not applied, status neutral')

-- T11d the first watcher probe of a session sees what the command just run
-- changed, while the refresh requested for that command is already collecting
-- from that same state: superseding it would run git twice
tick()
P.slow = true
fh = io.open(REPO_GD .. '\\index', 'ab')
fh:write('z'); fh:close()
local c11d = P.calls
endedit('git commit -m x')
beginedit(); H.pf:filter()
tick()  -- collection starts and yields mid-read; the new watcher sees the commit
tick()  -- collection completes and applies
tick()
check(P.calls == c11d + 1, 'watcher does not supersede a collection that already covers its change')
H.pf:filter()
check(color_at(H.pf:rightfilter(), '+1') == DIRTY_SGR, 'covered collection applied on its first run')
P.slow = false

-- T12 snapline-bench consumes the input line
local before_bench = #H.printed
local bench_commands, bench_popenyield = {}, io.popenyield
local before_bench_right = H.pf:rightfilter()
io.popenyield = function (cmd)
    bench_commands[#bench_commands + 1] = cmd
    return bench_popenyield(cmd)
end
local replaced = endedit('snapline-bench')
io.popenyield = bench_popenyield
check(replaced == '', 'snapline-bench replaced with empty command line')
check(H.filter_stopped, 'snapline-bench prevents later input filters from rewriting it')
local bench_out = table.concat(H.printed, '\n', before_bench + 1)
check(bench_out:find('snapline bench', 1, true) ~= nil, 'bench printed results')
check(bench_out:find('collect_status', 1, true) ~= nil, 'bench included snapline alternatives')
check(bench_out:find('snapline left + right', 1, true) ~= nil,
    'bench separates cached prompt rendering from status collection')
check(#bench_commands == 52, 'bench runs 25 measured collections plus one warmup per scan mode')
local full_scans, reused_scans = 0, 0
for i = 1, #bench_commands do
    if bench_commands[i]:find('--untracked-files=all ', 1, true) then full_scans = full_scans + 1 end
    if bench_commands[i]:find('--untracked-files=no ', 1, true) then reused_scans = reused_scans + 1 end
end
check(full_scans == 26 and reused_scans == 26, 'bench measures full scans and untracked-count reuse separately')
check(plain(H.pf:rightfilter()):gsub('%d%d:%d%d:%d%d', '') ==
      plain(before_bench_right):gsub('%d%d:%d%d:%d%d', ''),
    'bench does not replace the cached status with measured results')

-- T13 snapline-legend prints the configured glyphs
local before_legend = #H.printed
replaced = endedit('snapline-legend')
check(replaced == '', 'snapline-legend replaced with empty command line')
check(H.filter_stopped, 'snapline-legend prevents later input filters from rewriting it')
local legend_out = table.concat(H.printed, '\n', before_legend + 1)
check(legend_out:find('diverged', 1, true) ~= nil and legend_out:find('⇕⇡A⇣B', 1, true) ~= nil,
    'legend shows composed diverged sample')
check(legend_out:find('untracked', 1, true) ~= nil and legend_out:find('??N', 1, true) ~= nil,
    'legend fills count placeholders')
check(legend_out:find('bisecting', 1, true) ~= nil and legend_out:find('~Nd', 1, true) ~= nil,
    'legend covers actions and fetch age')
check(legend_out:find('RiN/M', 1, true) ~= nil, 'legend explains action progress suffix')
check(legend_out:find('index lock', 1, true) ~= nil and legend_out:find('sparse checkout', 1, true) ~= nil,
    'legend covers exceptional repository states')

-- A regular .lua prompt must stand down while a selected .clinkprompt is active.
H.active_prompt = 'other-prompt'
local inactive_calls = P.calls
beginedit()
check(H.pf:filter() == nil and H.pf:rightfilter() == nil and H.pf:surround() == nil,
    'snapline filters stand down for an active clinkprompt')
tick()
check(P.calls == inactive_calls, 'inactive snapline starts no status work')
H.active_prompt = nil

-- =====================================================================
print('===== suite 2: transient prompt + no-ahead-behind =====')
load_snapline({ ahead_behind = false })
local pre = H.pf:surround()
check(pre:find('\27[2K', 1, true) ~= nil, 'surround prefix has clear-line')

-- transient prompt
P.errorlevel = 0
check(H.pf:transientfilter() == '> ', 'transient prompt collapses to marker')
P.errorlevel = 2
check(plain(H.pf:transientfilter()):find('✗2', 1, true) ~= nil, 'transient keeps exit code marker')
check(plain(H.pf:transientrightfilter()):match('%d%d:%d%d:%d%d') ~= nil, 'transient right shows time')

-- ahead_behind=false adds --no-ahead-behind
P.errorlevel = 0
G.gitdir, G.branch = REPO_GD, 'main'
P.porcelain = PORC_AB_UNKNOWN
beginedit(); H.pf:filter(); tick(); H.pf:filter()
check(P.lastcmd:find('--no-ahead-behind', 1, true) ~= nil, 'status command has --no-ahead-behind')
check(plain(H.pf:rightfilter()):find('⇡?', 1, true) ~= nil, 'ab_unknown rendered with ahead_behind=false')

-- =====================================================================
print('===== suite 3: safe partial configuration =====')
load_snapline({
    status_format = { ahead = 'UP%d', modified = '%' },
    color = { clean = '\27[32m' },
    untracked_refresh_interval = 'invalid',
    not_a_snapline_option = true,
})
G.gitdir, G.branch = REPO_GD, 'main'
P.porcelain = PORC_DIRTY
check(#H.printed == 0, 'config warnings deferred until a real prompt boundary')
beginedit(); H.pf:filter(); tick(); H.pf:filter()
right = H.pf:rightfilter()
check(plain(right):find('UP1', 1, true) ~= nil, 'partial nested format override merged with defaults')
check(plain(right):find('!1', 1, true) ~= nil, 'invalid nested format retained its safe default')
check(plain(right):find('≡2', 1, true) ~= nil, 'unspecified nested stash format retained')
local warning_text = table.concat(H.printed, '\n')
check(warning_text:find('status_format.modified', 1, true) ~= nil and
      warning_text:find('untracked_refresh_interval', 1, true) ~= nil and
      warning_text:find('not_a_snapline_option', 1, true) ~= nil,
    'invalid and unknown config options reported once without crashing')

-- =====================================================================
print('===== suite 4: fsmonitor hint boolean handling =====')
for _, example in ipairs({
    { '\nfalse', true, 'explicit false' }, { '\n', true, 'empty value' }, { '', false, 'valueless key' },
    { '\ntrue', false, 'explicit true' }, { '\nC:/hooks/monitor', false, 'hook path' },
}) do
    load_snapline({ fsmonitor_hint_threshold = 0, fsmonitor_hint_count = 1 })
    G.gitdir, G.branch = REPO_GD, 'main'
    P.porcelain = PORC_STAGED
    P.config_output = 'command line:\0core.fsmonitor' .. example[1] .. '\0'
    beginedit(); H.pf:filter(); tick()
    endedit(''); beginedit()
    local hint = table.concat(H.printed, '\n'):find('core.fsmonitor true', 1, true) ~= nil
    check(hint == example[2], 'fsmonitor hint respects ' .. example[3])
end

-- =====================================================================
print('===== suite 5: adaptive layout + repository states =====')
assert(os.mkdir(REPO_GD .. '\\info'))
write_fixture(REPO_GD .. '\\index.lock', 'owner')
write_fixture(REPO_GD .. '\\shallow', 'abc123\n')
write_fixture(REPO_GD .. '\\info\\sparse-checkout', '/*\n')

load_snapline(nil)
G.gitdir, G.branch, G.root = REPO_GD, 'main', 'C:\\work\\proj'
P.porcelain = PORC_DIRTY
P.sparse = true
P.env.VIRTUAL_ENV = 'C:\\envs\\demo'
endedit('git checkout main')
NOW = NOW + 0.007
beginedit()
left = H.pf:filter()
tick()
left = H.pf:filter()
right = H.pf:rightfilter()
local pleft, full_right = plain(left), plain(right)
check(pleft:find('LOCK', 1, true) ~= nil and pleft:find('sh', 1, true) ~= nil and
      pleft:find('sp', 1, true) ~= nil,
    'index lock, shallow, and sparse states render from file probes')
check(full_right:find('⇕⇡1⇣2', 1, true) ~= nil and full_right:find('origin', 1, true) ~= nil and
      full_right:find('~5d', 1, true) ~= nil and full_right:find('py:venv', 1, true) ~= nil and
      full_right:find('7ms', 1, true) ~= nil and full_right:match('%d%d:%d%d:%d%d') ~= nil,
    'wide right prompt retains every segment')

local essential = '⇕⇡1⇣2 !1 +1 ??1 ≡2'
local left_cells = console.cellcount(left)
H.console_width = left_cells + 4 + console.cellcount(essential)
left = H.pf:filter()
local narrow_right = plain(H.pf:rightfilter())
check(narrow_right == '≡2 7ms',
    'narrow right prompt preserves command timing and remaining high-value state')
H.console_width = left_cells + 4 + console.cellcount('7ms')
left = H.pf:filter()
check(plain(H.pf:rightfilter()) == '7ms',
    'command timing outlives git and stash fields on an extremely narrow prompt')
H.console_width = left_cells + 4 + console.cellcount('7ms') - 1
left = H.pf:filter()
check(H.pf:rightfilter() == '', 'right prompt hides only when command timing cannot fit')
H.console_width = 200
P.env.COLUMNS = '17'
endedit(''); beginedit(); H.pf:filter(); tick()
check(plain(H.pf:rightfilter()):find('origin', 1, true) ~= nil,
    'background measurement corrects an explicitly wrong COLUMNS')
local width_reads = P.width_reads
endedit(''); beginedit(); H.pf:filter(); tick()
check(P.width_reads == width_reads, 'a fresh width is reused across Enter')
P.env.COLUMNS = ''
H.console_width = left_cells + 4 + console.cellcount('0ms')
endedit(''); beginedit(); H.pf:filter(); tick()
check(plain(H.pf:rightfilter()) == '0ms', 'missing COLUMNS still fits a narrow console')
H.console_width = 200
NOW = NOW + 2
H.pf:filter(); tick()
check(plain(H.pf:rightfilter()):find('origin', 1, true) ~= nil,
    'a resize refilter remeasures the console without a COLUMNS hint')
P.env.COLUMNS = nil
P.hold_width = true
NOW = NOW + 2
H.pf:filter(); tick()
local held_reads = P.width_reads
for _ = 1, 3 do endedit(''); beginedit(); H.pf:filter(); tick() end
P.hold_width = false
tick()
check(P.width_reads == held_reads, 'a pending console query survives rapid Enter without duplicate children')

P.porcelain = PORC_CLEAN
P.stash_count = 0
endedit('git reset --hard')
beginedit(); H.pf:filter(); tick(); H.pf:filter()
local clean_right = plain(H.pf:rightfilter())
check(clean_right:sub(1, 1) ~= ' ' and clean_right:match('^origin'),
    'zero-width clean status adds no leading separator')

local state_refilters = H.refilters
os.remove(REPO_GD .. '\\index.lock')
tick()
check(H.refilters == state_refilters + 1 and plain(H.pf:filter()):find('LOCK', 1, true) == nil,
    'watcher removes index-lock marker without Enter')
os.remove(REPO_GD .. '\\shallow')
os.remove(REPO_GD .. '\\info\\sparse-checkout')

load_snapline(nil)
G.gitdir, G.branch = REPO_GD, 'main'
G.commondir = REPO_GD .. '\\common'
G.workspace_dir = 'C:\\work\\linked\\.git'
CWD.path = 'C:\\work\\linked'
G.root = CWD.path
P.porcelain = PORC_CLEAN
beginedit(); H.pf:filter(); tick()
check(plain(H.pf:filter()):find(' wt ', 1, true) ~= nil,
    'linked worktree marker derives from git/common directory identity')

load_snapline(nil)
G.gitdir, G.branch = REPO_GD, 'main'
G.workspace_dir = 'C:\\work\\super\\.git'
G.root = 'C:\\work\\super\\sub'
P.porcelain = PORC_CLEAN
CWD.path = G.root
beginedit(); H.pf:filter(); tick()
check(plain(H.pf:filter()):find(' sub ', 1, true) ~= nil,
    'submodule marker derives from git workspace identity')

-- =====================================================================
print('===== suite 6: bounded and time-sliced status parsing =====')
load_snapline({ status_entry_limit = 2 })
G.gitdir, G.branch = REPO_GD, 'main'
P.porcelain = PORC_COMBINED
beginedit(); H.pf:filter(); tick(); H.pf:filter()
pright = plain(H.pf:rightfilter())
check(pright:find('+2', 1, true) ~= nil and pright:find('!2', 1, true) ~= nil,
    'entry bound preserves lower-bound counters from parsed records')
check(pright:find('≥2', 1, true) ~= nil,
    'entry bound is explicit rather than presenting partial counts as exact')

load_snapline({ status_entry_limit = false })
G.gitdir, G.branch = REPO_GD, 'main'
local many = {
    '# branch.oid 1234567890abcdef', '# branch.head main',
    '# branch.upstream origin/main', '# branch.ab +0 -0',
}
for i = 1, 160 do
    many[#many + 1] = '1 .M N... 100644 100644 100644 aaa bbb path' .. i
end
P.porcelain = table.concat(many, '\n')
P.clock_step = 0.0006
beginedit(); H.pf:filter(); tick()
check(plain(H.pf:rightfilter()):find('…', 1, true) ~= nil,
    'large parser yields within its time slice while pending remains renderable')
P.clock_step = 0
tick(); H.pf:filter()
check(plain(H.pf:rightfilter()):find('!160', 1, true) ~= nil,
    'time-sliced parser resumes and applies the complete result')

do
    load_snapline({ status_entry_limit = false, watch_repo = false })
    G.gitdir, G.branch, P.stash_count = REPO_GD, 'main', 0
    -- The next record's type and XY straddle a chunk boundary. Its pathname
    -- may be arbitrarily large in an index built via git update-index.
    local header = '# branch.head main\n? '
    P.porcelain = header .. string.rep('x', 16 * 16384 - #header - 3) .. '\n1 MM tail'
    beginedit(); H.pf:filter(); tick(); H.pf:filter()
    right = plain(H.pf:rightfilter())
    check(P.status_read_size <= 16384 and right:find('!1 +1 ??1', 1, true),
        'long index paths use bounded reads and preserve XY split across buffers')

    local bytes = P.status_bytes
    P.status_read_cost = 0.002
    endedit('git add -u'); beginedit(); H.pf:filter(); tick()
    check(P.status_bytes - bytes == 16384, 'a long status record yields after its first slow chunk')
    P.status_read_cost, P.porcelain = 0, PORC_CLEAN
    endedit('git restore .'); beginedit(); H.pf:filter(); tick(); H.pf:filter()
    check(P.status_bytes - bytes < 32768 and not plain(H.pf:rightfilter()):find('??1', 1, true),
        'superseding a scan within a long record closes it without consuming the remaining bytes')

    P.porcelain = PORC_CLEAN:gsub('%+0 %-0', '+2147483648 -0') .. '\n? untouched'
    endedit('git add -u'); beginedit(); H.pf:filter(); tick(); H.pf:filter()
    right = plain(H.pf:rightfilter())
    check(right:find('⇡?', 1, true) and right:find('??1', 1, true),
        'an out-of-range upstream count stays unknown while valid file counts remain visible')

    P.porcelain = '# branch.head ' .. string.rep('a', 132000) .. '\n? unverified'
    endedit('git checkout other'); beginedit(); H.pf:filter(); tick(); H.pf:filter()
    check(plain(H.pf:rightfilter()):find('git?', 1, true) and #H.pf:filter() < 1000,
        'an oversized identity header fails visibly without publishing a partial branch name')
end

-- =====================================================================
print('===== suite 7: overload recovery and nonblocking policy =====')
load_snapline(nil)
G.gitdir, G.branch = REPO_GD, 'main'
P.porcelain, P.slow = PORC_DIRTY, true
beginedit(); H.pf:filter(); tick()  -- collection A starts and yields mid-read
local overload_calls = P.calls
endedit('git add overload-b')
beginedit(); H.pf:filter()          -- newest state marked pending, no extra process
endedit('git add overload-c')
P.porcelain = PORC_AHEAD
beginedit(); H.pf:filter()          -- still coalescing behind the one in-flight process
tick()                              -- A completes stale and is dropped; B starts and yields
tick()                              -- B collects the newest state and applies it
H.pf:filter()
check(P.calls == overload_calls + 1,
    'overload coalesces mutations into one sequential follow-up collection')
check(plain(H.pf:rightfilter()):find('⇡1', 1, true) ~= nil,
    'the worker automatically applies the newest state without another Enter')

load_snapline(nil)
G.gitdir, G.branch = REPO_GD, 'main'
P.async = false
beginedit(); H.pf:filter(); tick()
check(P.calls == 0, 'prompt.async=false never falls back to blocking git status')
check(plain(H.pf:rightfilter()):find('async-off', 1, true) ~= nil,
    'disabled async status is explicit instead of an endless pending glyph')

load_snapline(nil)
G.gitdir, G.branch = REPO_GD, 'main'
P.remote = true
beginedit(); left = H.pf:filter(); tick()
check(P.calls == 0 and plain(left):find('main', 1, true) == nil,
    'remote repositories are skipped by default to preserve bounded prompt latency')

-- =====================================================================
print('===== suite 8: semantic cache lifecycle =====')
load_snapline({ watch_repo = false })
G.gitdir, G.branch = REPO_GD, 'main'
P.porcelain = PORC_DIRTY
beginedit(); H.pf:filter(); tick(); H.pf:filter()
local transactional_calls = P.calls
P.porcelain = PORC_STAGED
endedit('git add transactional')
beginedit(); H.pf:filter()
P.close_hook = function ()
    local f = assert(io.open(REPO_GD .. '\\index', 'ab'))
    f:write('t'); f:close()
end
tick()  -- mutation right after git exits rejects the first result; the worker retries at once
H.pf:filter()
check(P.calls == transactional_calls + 2 and
      plain(H.pf:rightfilter()):find('+1', 1, true) ~= nil,
    'transaction rejection automatically retries and applies a stable snapshot')
tick()
check(P.calls == transactional_calls + 2,
    'a stable snapshot ends the transactional retry loop')

load_snapline({ watch_repo = false, blank_input_reuse_age = 1 })
G.gitdir, G.branch = REPO_GD, 'main'
P.porcelain = PORC_DIRTY
beginedit(); H.pf:filter(); tick(); H.pf:filter()
local PORC_OTHER = PORC_CLEAN:gsub('branch.head main', 'branch.head other')
G.gitdir, G.branch, G.commondir = REPO_GD .. '\\replacement', 'other', nil
P.porcelain = PORC_OTHER
NOW = NOW + 2
endedit(''); beginedit(); H.pf:filter(); tick(); H.pf:filter()
check(plain(H.pf:filter()):find('other', 1, true) ~= nil,
    'same-CWD repository replacement atomically adopts the new identity')

load_snapline(nil)
G.gitdir, G.branch = REPO_GD, 'main'
P.porcelain = PORC_STAGED
beginedit(); H.pf:filter(); tick(); H.pf:filter()
P.async = false
endedit(''); beginedit(); H.pf:filter()
check(plain(H.pf:rightfilter()):find('async-off', 1, true) ~= nil,
    'async disable invalidates a still-fresh status presentation')
local toggle_calls = P.calls
P.async = true
endedit(''); beginedit(); H.pf:filter(); tick(); H.pf:filter()
check(P.calls == toggle_calls + 1 and
      plain(H.pf:rightfilter()):find('async-off', 1, true) == nil,
    'async re-enable immediately refreshes and clears unavailable state')

load_snapline(nil)
G.gitdir, G.branch = 'Z:\\remote-repo\\.git', 'main'
P.remote_path = 'Z:'
beginedit(); left = H.pf:filter(); tick()
check(P.calls == 0 and plain(left):find('main', 1, true) == nil,
    'remote Git metadata is skipped even when the working directory is local')

load_snapline({ enable_remote_repos = true })
G.gitdir, G.branch = 'Z:\\remote-repo\\.git', 'main'
P.remote_path, P.porcelain = 'Z:', PORC_STAGED
beginedit(); H.pf:filter(); tick(); H.pf:filter()
check(P.calls == 1 and plain(H.pf:rightfilter()):find('+1', 1, true) ~= nil,
    'remote opt-in keeps status async without remote watcher probes')

-- A folder below the root of a mapped network drive is remote too.
load_snapline(nil)
G.root, G.gitdir, G.branch = 'Z:\\work\\proj', 'Z:\\work\\proj\\.git', 'main'
CWD.path, P.remote_path = 'Z:\\work\\proj', 'Z:'
beginedit(); left = H.pf:filter(); tick()
check(P.spawns == 0 and plain(left):find('main', 1, true) == nil,
    'a folder on a mapped network drive is skipped without any Git process')
do
    local probes = P.probes
    P.remote_path, P.porcelain = nil, PORC_STAGED
    G.root, G.gitdir = HERE .. 'fakerepo', REPO_GD
    NOW = NOW + 29
    tick(); tick()
    local quiet = P.spawns == 0 and P.probes == probes
    NOW = NOW + 2
    tick(); tick(); tick()
    left = plain(H.pf:filter())
    check(quiet and P.calls == 1 and left:find('main', 1, true) and plain(H.pf:rightfilter()):find('+1', 1, true),
        'a skipped mapped drive remapped local is discovered once at the idle reconciliation deadline')
end

-- cmd keeps the drive letter as typed; Git reports the canonical one.
load_snapline({ watch_repo = false })
G.gitdir, G.branch = 'C:\\work\\proj\\.git', 'main'
CWD.path, P.porcelain = 'c:\\work\\proj', PORC_STAGED
beginedit(); H.pf:filter(); tick(); H.pf:filter()
local case_spawns = P.spawns
endedit('git add case'); beginedit(); H.pf:filter()
check(color_at(H.pf:rightfilter(), '+1') == DIM_SGR,
    'lower-case drive letter keeps the last status visible during a refresh')
tick()
check(P.spawns == case_spawns + 1,
    'lower-case drive letter does not repeat repository discovery')

-- A stalled prompt boundary names its folder, once.
load_snapline({ watch_repo = false })
P.clock_step = 0.06
beginedit()
P.clock_step = 0
endedit(''); beginedit()
check(select(2, table.concat(H.printed, '\n'):gsub('prompt boundary blocked for %S+ in C:\\work\\proj', '')) == 1,
    'a slow prompt boundary is reported with its folder')
P.clock_step = 0.06
endedit(''); beginedit()
P.clock_step = 0
endedit(''); beginedit()
check(select(2, table.concat(H.printed, '\n'):gsub('prompt boundary blocked', '')) == 1,
    'a slow prompt boundary is reported once per folder')

load_snapline({ watch_repo = false })
G.gitdir, G.branch = REPO_GD, 'main'
P.porcelain, P.registration_fail = PORC_STAGED, true
beginedit(); H.pf:filter(); tick(); H.pf:filter()
check(P.calls == 1 and plain(H.pf:rightfilter()):find('+1', 1, true) ~= nil,
    'untilcomplete registration failure degrades to a session-scoped refresh')
P.registration_fail = false
endedit('git add rereg'); beginedit(); H.pf:filter(); tick(); H.pf:filter()
check(P.calls == 2 and plain(H.pf:rightfilter()):find('+1', 1, true) ~= nil,
    'a replacement worker is registered after the failed session ends')

load_snapline({ watch_interval = 0 })
beginedit()
check(table.concat(H.printed, '\n'):find('watch_interval', 1, true) ~= nil,
    'zero watcher interval is rejected instead of creating a hot loop')

local VENV = HERE .. 'fakevenv'
assert(os.mkdir(VENV))
write_fixture(VENV .. '\\pyvenv.cfg', 'version = 3.11.0\n')
load_snapline(nil)
P.env.VIRTUAL_ENV = VENV
P.env.PYTHON_VERSION = '3.10'
beginedit(); H.pf:filter()
check(P.venv_probes == 0 and plain(H.pf:rightfilter()):find('py3.10:venv', 1, true),
    'virtual environment fallback renders before the child reads pyvenv.cfg')
tick()
check(plain(H.pf:rightfilter()):find('py3.11:venv', 1, true) ~= nil,
    'python environment version initializes from bounded config content')
write_fixture(VENV .. '\\pyvenv.cfg', 'version = 3.12.0\n')
NOW = NOW + 6
endedit(''); beginedit(); H.pf:filter(); tick()
check(plain(H.pf:rightfilter()):find('py3.12:venv', 1, true) ~= nil,
    'same-path virtual environment rebuild invalidates after the short TTL')
os.remove(VENV .. '\\pyvenv.cfg')
NOW = NOW + 6
endedit(''); beginedit(); H.pf:filter(); tick()
check(plain(H.pf:rightfilter()):find('py3.10:venv', 1, true) ~= nil,
    'removing pyvenv.cfg restores the environment fallback')
P.env.VIRTUAL_ENV = [[\\.\pipe\unused]]
local probes_before_pipe = P.venv_probes
endedit(''); beginedit(); H.pf:filter(); tick()
check(P.venv_probes == probes_before_pipe and plain(H.pf:rightfilter()):find('py3.10:venv', 1, true),
    'device paths never open a virtual environment config stream')
os.rmdir(VENV)

load_snapline({ watch_repo = false })
G.gitdir, G.branch = REPO_GD, 'main'
P.porcelain = PORC_STAGED
beginedit(); H.pf:filter(); tick(); H.pf:filter()
table.insert(H.filterinput, 1, function (line)
    return line == 'dir' and 'git add rewritten' or nil
end)
local rewritten_calls = P.calls
endedit('dir'); beginedit(); H.pf:filter(); tick()
check(P.calls == rewritten_calls + 1,
    'cache invalidation classifies text rewritten by earlier input filters')

-- Internal errors are never swallowed: the status is marked stale and the
-- error is printed once at the next prompt boundary, never mid-edit.
load_snapline({ watch_repo = false })
G.gitdir, G.branch = REPO_GD, 'main'
P.porcelain = PORC_STAGED
beginedit(); H.pf:filter(); tick(); H.pf:filter()
local real_popen = io.popenyield
io.popenyield = function () error('simulated internal failure') end
local error_printed = #H.printed
endedit('git add boom'); beginedit(); H.pf:filter(); tick(); H.pf:filter()
check(color_at(H.pf:rightfilter(), '+1') == DIM_SGR and #H.printed == error_printed,
    'internal error leaves the status dimmed and prints nothing mid-edit')
io.popenyield = real_popen
endedit(''); beginedit()
local error_text = table.concat(H.printed, '\n', error_printed + 1)
check(error_text:find('simulated internal failure', 1, true) ~= nil,
    'internal error is reported once at the next prompt boundary')
H.pf:filter(); tick(); H.pf:filter()
check(color_at(H.pf:rightfilter(), '+1') == DIRTY_SGR, 'status recovers after an internal error')

load_snapline(nil)
P.env.PYENV_VERSION = 'pypy3.10-7.3.12'
beginedit(); H.pf:filter()
check(plain(H.pf:rightfilter()):find('py3.10:pyenv', 1, true) ~= nil,
    'python version is the first major.minor in a version string')

-- =====================================================================
print('===== suite 9: repository switches and the per-coroutine working directory =====')
-- The status worker is created in the first repository and lives for the
-- whole session.  Clink restores a coroutine's own cwd on every resume, so
-- the worker must follow the prompt or it reports the first repository's
-- status for every other one.
local ONE, TWO, PLAIN = 'C:\\work\\one', 'C:\\work\\two', 'C:\\work\\plain'
local REPO2_GD = HERE .. 'fakerepo\\two\\.git'
assert(os.mkdir(REPO2_GD))
write_fixture(REPO2_GD .. '\\index', 'DIRC second index')
write_fixture(REPO2_GD .. '\\HEAD', 'ref: refs/heads/main\n')
local PORC_BEHIND = (PORC_CLEAN:gsub('%+0 %-0', '+0 -1'))

-- repo one is one commit behind, repo two is up to date, same branch name
local function load_two_repos(overrides)
    load_snapline(overrides)
    G.repos = {
        [ONE] = { gitdir = REPO_GD, branch = 'main', porcelain = PORC_BEHIND },
        [TWO] = { gitdir = REPO2_GD, branch = 'main', porcelain = PORC_CLEAN },
    }
    P.stash_count = 0
    CWD.path = ONE
end
-- submit a line that leaves the shell in cwd, then render the next prompt
local function enter(line, cwd)
    endedit(line)
    CWD.path = cwd or CWD.path
    beginedit()
    H.pf:filter()
    return plain(H.pf:rightfilter())
end
local function settled()
    tick(); tick(); tick()
    H.pf:filter()
    return plain(H.pf:rightfilter())
end
local function has(s, glyph)
    return s:find(glyph, 1, true) ~= nil
end

do
    -- Hold the clock constant to isolate the layout cache from a second rollover.
    local original_date = os.date
    os.date = function () return '12:00:00' end
    load_two_repos({watch_repo = false})
    os.date = original_date
    G.repos[ONE].porcelain = PORC_DIRTY
    beginedit(); H.pf:filter(); settled()
    H.console_width = console.cellcount(H.pf:filter()) + 4 + console.cellcount('+1 0ms')
    local measure, calls = console.cellcount, 0
    console.cellcount = function (s) calls = calls + 1; return measure(s) end
    local narrow = H.pf:rightfilter()
    local first = calls
    check(first > 0 and H.pf:rightfilter() == narrow and calls == first,
        'identical narrow redraw skips all right prompt width measurements')
    console.cellcount = measure
    G.repos[ONE].porcelain = PORC_STAGED
    enter('git add .')
    check(settled() == '+1 0ms', 'shorter Git status reappears at the same width')
end

do
    load_two_repos({watch_repo = false})
    G.repos[ONE].porcelain = PORC_DIRTY
    P.close_hook = function () P.hold_probe = true end
    beginedit(); H.pf:filter(); tick()
    left, right = H.pf:filter(), H.pf:rightfilter()
    check(P.held_key and color_at(left, 'main') == DIRTY_SGR and color_at(right, '!1') == DIRTY_SGR and
        has(plain(right), '??1') and has(plain(right), 'origin') and not has(plain(right), '~5d'),
        'entry renders branch, colors, upstream and counts while metadata validation is blocked')
    right = enter('cd ..\\two', TWO)
    check(has(right, '…') and not has(right, '??1'), 'navigation immediately discards a pending preview')
    P.hold_probe = false
    check(not has(settled(), '??1') and P.lastcwd == TWO, 'late validation cannot restore the old preview')

    load_two_repos({watch_repo = false})
    G.repos[ONE].porcelain = PORC_DIRTY
    P.close_hook = function () P.hold_probe = true end
    beginedit(); H.pf:filter(); tick()
    G.repos[ONE].porcelain = PORC_STAGED
    right = enter('git add .')
    check(has(right, '…') and not has(right, '??1'), 'mutation drops the preview before the new scan')
    P.hold_probe = false
    check(has(settled(), '+1') and not has(plain(H.pf:rightfilter()), '??1'),
        'the replacement scan owns the counts after a mutation')

    load_two_repos({watch_repo = false})
    P.close_hook = function () P.config_output = 'incomplete' end
    beginedit(); H.pf:filter()
    right = settled()
    check(has(right, 'git?') and not has(right, '⇣1') and not has(plain(H.pf:filter()), 'main'),
        'failed validation cannot cache the provisional branch or counts')

    load_two_repos({watch_repo = false, fetch_age_min = false, adaptive_right_prompt = false})
    CWD.path = TWO
    beginedit(); H.pf:filter()
    local redraws = H.refilters
    settled()
    check(P.calls == 1 and H.refilters == redraws + 1,
        'stable entry uses one full status and skips an identical final redraw')

    load_two_repos({watch_repo = false})
    P.upstream_ref = 'refs/remotes/mirror/topic'
    G.repos[ONE].porcelain = PORC_BEHIND:gsub('origin/main', 'mirror/topic')
    P.close_hook = function () G.repos[ONE].porcelain = PORC_CLEAN:gsub('origin/main', 'mirror/topic') end
    beginedit(); H.pf:filter()
    right = settled()
    check(P.calls == 2 and has(right, 'mirror/topic') and not has(right, '⇣1'),
        'a custom upstream missing from the first snapshot gets a verified scan')
    P.upstream_ref = nil

    load_two_repos({watch_repo = false})
    G.repos[ONE].porcelain = PORC_DIRTY
    P.close_hook = function ()
        P.config_output = 'command line:\0core.excludesfile\nother-ignore\0command line:\0branch.main.merge\nrefs/heads/main\0'
        G.repos[ONE].porcelain = PORC_CLEAN
    end
    beginedit(); H.pf:filter()
    right = settled()
    check(P.calls == 2 and not has(right, '??1') and not has(right, 'git?'),
        'changing the excludes path during the preview forces a fresh file count')
end

-- the reported bug: behind arrow of repo one shown in up-to-date repo two
load_two_repos(nil)
beginedit(); H.pf:filter()
check(has(settled(), '⇣1') and P.lastcwd == ONE, 'first repository shows its behind count')
local switch_calls = P.calls
right = enter('cd ..\\two', TWO)
check(not has(right, '⇣') and has(right, '…'),
    'switching repositories carries no status over, the new one is pending')
right = settled()
check(not has(right, '⇣') and not has(right, '…'),
    'up-to-date repository shows no behind arrow after leaving a repository that is behind')
check(P.lastcwd == TWO, 'status of the new repository is collected in its own folder')
check(P.calls == switch_calls + 1, 'a repository switch runs git exactly once')
check(has(plain(H.pf:filter()), 'two > '), 'left prompt shows the new folder')
enter('cd ..\\one', ONE)
check(has(settled(), '⇣1') and P.lastcwd == ONE,
    'returning to the first repository collects its own status again')

-- the worker stays parked while outside any repository
local plain_calls = P.calls
right = enter('cd ..\\plain', PLAIN)
tick()
check(not has(right, '⇣') and P.calls == plain_calls, 'leaving for a plain folder shows no status and runs no git')
enter('cd ..\\two', TWO)
check(not has(settled(), '⇣') and P.lastcwd == TWO,
    'entering another repository from a plain folder collects that repository')

-- external change in the second repository: the watcher triggers a refresh
-- that must also run there
G.repos[TWO].porcelain = PORC_STAGED
fh = io.open(REPO2_GD .. '\\index', 'ab')
fh:write('w'); fh:close()
local watch_calls = P.calls
check(has(settled(), '+1') and P.calls == watch_calls + 1 and P.lastcwd == TWO,
    'watcher-triggered refresh runs in the current repository')

-- a collection still running in repo one when the prompt moves to repo two
load_two_repos(nil)
beginedit(); H.pf:filter(); settled()
P.slow = true
enter('git fetch', ONE)
tick()  -- collection in repo one spawns git and yields mid-read
right = enter('cd ..\\two', TWO)
tick()  -- repo one result completes and is dropped; repo two starts and yields
H.pf:filter()
check(not has(right, '⇣') and not has(plain(H.pf:rightfilter()), '⇣'),
    'in-flight result of the previous repository is never shown in the next one')
P.slow = false
check(not has(settled(), '⇣') and P.lastcwd == TWO,
    'the next repository is collected after the stale in-flight result is dropped')

-- Whichever of two stalled jobs finishes first must release its slot.
do
    local third = 'C:\\work\\third'
    for _, first_free in ipairs({ONE, TWO}) do
        load_two_repos({watch_repo = false})
        G.repos[third] = {gitdir = REPO_GD, branch = 'main', porcelain = PORC_STAGED}
        P.blocked = {[ONE] = true, [TWO] = true}
        beginedit(); H.pf:filter(); settled()
        enter('cd ..\\two', TWO); settled()
        enter('cd ..\\third', third); settled()
        check(P.calls == 2, 'two blocked collectors bound the number of running status processes')
        P.blocked[first_free] = nil
        check(has(settled(), '+1') and P.calls == 3 and P.lastcwd == third,
            'third directory becomes ready without Enter when ' .. first_free .. ' finishes first')
        P.blocked = nil
        settled()
    end
end

-- cd to a subfolder of the same repository while its collection is running:
-- a neutral directory change still has to confirm ownership of the new cwd
load_two_repos(nil)
beginedit(); H.pf:filter(); settled()
P.slow = true
local sub_calls = P.calls
enter('git fetch', ONE)
tick()
enter('cd sub', ONE .. '\\sub')
check(has(settled(), '⇣1') and P.calls == sub_calls + 2,
    'cd during a mutation revalidates ownership and collects the confirmed worktree')
P.slow = false
enter('git fetch')
check(has(settled(), '⇣1') and P.lastcwd == ONE .. '\\sub',
    'the worker follows the prompt into a subfolder')

-- the worker cannot enter the prompt folder: no git in a foreign folder, no
-- foreign status adopted, visible pending state, recovery on the next prompt
load_two_repos(nil)
beginedit(); H.pf:filter(); settled()
P.chdir_fail = true
local stuck_calls = P.calls
enter('cd ..\\two', TWO)
right = settled()
check(P.calls == stuck_calls, 'no git runs when the worker cannot enter the prompt folder')
check(not has(right, '⇣') and has(right, 'git?') and color_at(H.pf:rightfilter(), 'git?') == DIM_SGR,
    'unreachable folder visibly fails instead of adopting another repository')
P.chdir_fail = false
enter('')
right = settled()
check(P.calls == stuck_calls + 1 and P.lastcwd == TWO and not has(right, '⇣') and not has(right, '…'),
    'status recovers on the next prompt once the folder is reachable')

-- Read hook settings together with each repository's effective config.
load_two_repos({ fsmonitor_hint_threshold = 0, fsmonitor_hint_count = 1 })
P.config_output = 'command line:\0core.fsmonitor\ntrue\0'
beginedit(); H.pf:filter(); settled()
P.config_output = 'command line:\0core.fsmonitor\nfalse\0'
enter('cd ..\\two', TWO)
settled()
check(not has(table.concat(H.printed), 'core.fsmonitor true'), 'first repository has its own enabled fsmonitor')
enter('')
check(has(table.concat(H.printed), 'core.fsmonitor true') and P.lastcwd == TWO,
    'second repository has its own disabled fsmonitor')

do
    load_two_repos({watch_repo = false, adaptive_right_prompt = false})
    beginedit(); H.pf:filter(); settled()
    local original_calls = P.calls
    local spaces = (' '):rep(7900)
    local function fastest(f)
        local best = math.huge
        for _ = 1, 3 do
            local start = REAL_CLOCK()
            f()
            best = math.min(best, REAL_CLOCK() - start)
        end
        return best
    end
    check(fastest(function () endedit('git log' .. spaces .. 'x') end) < 0.050,
        'long internal whitespace in a submitted command stays under 50 ms')
    beginedit(); H.pf:filter(); settled()
    check(P.calls == original_calls, 'long neutral command still reuses status')
    P.env.UV_ACTIVE = '1'
    P.env.PYTHON_VERSION = ('1'):rep(8190) .. ' v3.12'
    P.env.CONDA_PROMPT_MODIFIER = ' (a' .. spaces .. 'x) '
    CWD.path = 'C:\\' .. ('z'):rep(8190) .. '\\child\\'
    check(fastest(function () beginedit(); H.pf:filter() end) < 0.050,
        'long environment values and path components stay under 50 ms')
    check(has(plain(H.pf:filter()), '{a' .. spaces .. 'x}') and
        has(plain(H.pf:filter()), 'child > ') and has(plain(H.pf:rightfilter()), 'py3.12:uv'),
        'environment whitespace, embedded version and trailing path separator are parsed correctly')
end

-- =====================================================================
print('===== suite 10: live review regressions =====')
do
    os.remove(progress_dir .. '\\interactive')
    os.remove(progress_dir .. '\\msgnum')
    os.remove(progress_dir .. '\\end')
    os.rmdir(progress_dir)
    load_two_repos({watch_repo = false})
    local tracking = REPO_GD .. '\\refs\\remotes\\origin\\main'
    write_fixture(tracking, 'behind\n')
    P.close_hook = function ()
        write_fixture(tracking, 'synced\n')
        G.repos[ONE].porcelain = PORC_CLEAN
    end
    beginedit(); H.pf:filter()
    right = settled()
    check(P.calls == 2 and not has(right, '⇣') and not has(right, 'git?'),
        'first upstream snapshot rejects a ref move before the status process closes')

    P.close_hook = function ()
        write_fixture(REPO_GD .. '\\index.lock', '')
        write_fixture(REPO_GD .. '\\MERGE_HEAD', 'abc\n')
    end
    enter('git merge companion')
    settled()
    left = plain(H.pf:filter())
    check(has(left, 'LOCK') and has(left, '󰽜'),
        'accepted retry publishes both new operation markers with the counts')
    os.remove(REPO_GD .. '\\index.lock')
    os.remove(REPO_GD .. '\\MERGE_HEAD')

    G.repos[ONE].porcelain = PORC_CLEAN .. '\n2 .R N... 100644 100644 100644 aaa bbb R100 new\told'
    enter('git add -N new')
    check(has(settled(), '»1'), 'worktree-side intent-to-add rename uses the rename count')

    P.fail = true
    enter('git status --output=log')
    right = settled()
    check(has(right, 'git?') and color_at(H.pf:filter(), 'main') ~= CLEAN_SGR,
        'nonzero Git exit exposes uncertainty even after a previously good result')
    P.fail = false
    G.repos[ONE].porcelain = ''
    enter('set INDEX=bad')
    check(has(settled(), 'git?'), 'empty successful output cannot be accepted as a clean snapshot')
    G.repos[ONE].porcelain = PORC_CLEAN
    enter('')
    check(not has(settled(), 'git?'), 'a successful retry clears the failure marker')

    local calls = P.calls
    G.repos[ONE].porcelain = PORC_CLEAN .. '\n? helper.log'
    enter('git diff')
    check(has(settled(), '??1') and P.calls == calls + 1,
        'plain git diff refreshes files created by a configured external helper')

    -- Git confirms that this quoted path belongs to the same worktree; a
    -- second status process would only repeat the accepted scan.
    calls = P.calls
    enter('cd "folder with spaces"', ONE .. '\\folder with spaces')
    check(has(settled(), '??1') and P.calls == calls, 'quoted same-worktree navigation reuses fresh counts')

    enter('cd ..\\two', TWO); settled()
    local config_reads = P.config_reads
    G.repos[ONE].porcelain = PORC_STAGED
    enter('cd ..\\one', ONE)
    right = settled()
    check(P.config_reads == config_reads and has(right, '+1') and not has(right, '??1'),
        'returning to a known root reuses verified config and collects fresh file counts')
    enter('cd ..\\two', TWO); settled()
    write_fixture(REPO_GD .. '\\config', 'changed while away')
    P.sparse = true
    enter('cd ..\\one', ONE); settled()
    check(P.config_reads > config_reads and has(plain(H.pf:filter()), ' sp '),
        'config edited while a different repository is active is reloaded on return')
    os.remove(REPO_GD .. '\\config')

    load_two_repos(nil)
    beginedit(); H.pf:filter(); settled()
    enter('cd ..\\two', TWO)
    enter('echo changed>..\\one\\loose')
    G.repos[ONE].porcelain = PORC_BEHIND .. '\n? loose'
    enter('cd ..\\one', ONE)
    check(has(settled(), '??1'),
        'a mutation during unconfirmed navigation invalidates saved counts in the previous repository')

    load_snapline({ status_entry_limit = 2, untracked_refresh_interval = 60 })
    G.gitdir, G.branch = REPO_GD, 'main'
    P.porcelain = PORC_COMBINED .. '\n? hidden'
    beginedit(); H.pf:filter(); settled()
    check(color_at(H.pf:filter(), 'proj') ~= CLEAN_SGR and has(plain(H.pf:rightfilter()), '≥2'),
        'a truncated tracked prefix leaves the directory color unknown')
    P.porcelain = PORC_CLEAN
    write_fixture(tracking, 'moved-again\n')
    right = settled()
    check(not has(right, '≥') and has(P.lastcmd, '--untracked-files=all'),
        'ref-only refresh after truncation requests complete untracked data')

    load_snapline(nil)
    G.gitdir, G.branch = REPO_GD, 'main'
    P.porcelain, P.sparse = PORC_CLEAN, true
    local cfg = REPO_GD .. '\\config'
    local padding = string.rep('x', 4096)
    write_fixture(cfg, 'a' .. padding)
    beginedit(); H.pf:filter(); settled()
    check(has(plain(H.pf:filter()), ' sp '), 'effective sparse config sets the sparse marker')
    P.sparse = false
    write_fixture(cfg, 'b' .. padding)
    settled()
    check(not has(plain(H.pf:filter()), ' sp '),
        'same-length config edit outside its tail clears the sparse marker')

    -- Same size, timestamp and sampled ends. Common status refreshes inside
    -- the fallback window must not keep extending semantic reconciliation.
    load_snapline(nil)
    G.gitdir, G.branch = REPO_GD, 'main'
    local prefix, tail = string.rep('x', 16500), string.rep('y', 600)
    write_fixture(cfg, prefix .. 'a' .. tail)
    P.porcelain, P.sparse = PORC_CLEAN, true
    beginedit(); H.pf:filter(); settled()
    write_fixture(cfg, prefix .. 'b' .. tail)
    P.sparse = false
    NOW = NOW + 16
    enter('git add -u'); settled()
    NOW = NOW + 16
    settled()
    check(not has(plain(H.pf:filter()), ' sp '), 'large sampled config reconciles despite intervening refreshes')
    os.remove(cfg)

    load_snapline(nil)
    G.gitdir, G.branch = REPO_GD, 'main'
    P.porcelain = PORC_CLEAN
    P.config_output = 'command line:\0irrelevant.big\n' .. string.rep('x', 70000) ..
        '\0command line:\0core.sparsecheckout\nyes\0'
    beginedit(); H.pf:filter(); settled()
    check(has(plain(H.pf:filter()), ' sp '), 'config parser preserves NUL fields after an oversized value')

    load_two_repos(nil)
    beginedit(); H.pf:filter(); settled()
    enter('cd ..\\plain', PLAIN); settled()
    local spawns = P.spawns
    for _ = 1, 5 do enter('ver'); settled() end
    check(P.spawns == spawns, 'neutral input outside Git reuses the negative discovery result')
    G.repos[PLAIN] = { gitdir = REPO2_GD, branch = 'main', porcelain = PORC_STAGED }
    enter('git init')
    check(has(settled(), '+1'), 'git init invalidates the negative discovery cache without waiting for expiry')
end

do
    load_snapline(nil)
    G.gitdir, G.root, G.branch = os.getfullpathname(REPO_GD), os.getfullpathname(HERE .. 'fakerepo'), 'main'
    CWD.path = G.root .. '\\sub'
    local included = G.gitdir .. '\\included.ini'
    write_fixture(included, '[core]\n\tsparseCheckout = false\n')
    P.config_output = 'file:.git/config\0includeif.onbranch:alternate.path\nincluded.ini\0'
    P.porcelain = PORC_CLEAN
    beginedit(); H.pf:filter(); settled()
    P.sparse = true
    P.porcelain = PORC_CLEAN:gsub('branch.head main', 'branch.head alternate')
    enter('git switch alternate'); settled()
    check(has(plain(H.pf:filter()), ' sp '), 'onbranch include changes effective config without a file edit')
    P.sparse = false
    write_fixture(included, '[core]\n\tsparseCheckout = off\n')
    settled()
    check(not has(plain(H.pf:filter()), ' sp '), 'relative config include is watched from a nested cwd')
    os.remove(included)

    local progress = G.gitdir .. '\\rebase-merge'
    os.mkdir(progress)
    write_fixture(progress .. '\\msgnum', '1e99\n')
    write_fixture(progress .. '\\end', '8\n')
    settled()
    local action = plain(H.pf:filter())
    check(has(action, 'Rm') or has(action, 'Ri'), 'damaged progress keeps the action visible without crashing')
    os.remove(progress .. '\\msgnum')
    os.remove(progress .. '\\end')

    load_snapline({watch_repo = false})
    P.env.GIT_CEILING_DIRECTORIES = os.getfullpathname(HERE .. 'fakerepo')
    CWD.path = P.env.GIT_CEILING_DIRECTORIES .. '\\sub'
    beginedit(); H.pf:filter()
    local right = settled()
    check(not has(right, 'git?') and not has(right, '…') and not has(plain(H.pf:filter()), ''),
        'Git discovery ceiling hides a repository above the working directory')
end

-- Nothing in .git changes when an editor writes a working file, and a
-- new repository can appear above or below the last known worktree root.
do
    load_two_repos({ untracked_refresh_interval = 3600 })
    beginedit(); H.pf:filter(); settled()
    local calls = P.calls
    G.repos[ONE].porcelain = PORC_DIRTY
    NOW = NOW + 31
    local right = settled()
    check(has(right, '??1') and has(right, '!1') and P.calls == calls + 1,
        'idle reconciliation sees tracked and untracked edits without any Git metadata write')
    G.repos[ONE].porcelain = PORC_CLEAN
    NOW = NOW + 31
    right = settled()
    check(not has(right, '??1') and not has(right, '!1') and P.calls == calls + 2,
        'idle reconciliation clears vanished working files even with a long untracked throttle')
    settled()
    check(P.calls == calls + 2, 'idle reconciliation parks between full scans')
    P.slow = true
    NOW = NOW + 31
    tick(); tick()  -- periodic status has opened its pipe and yielded
    calls = P.calls
    NOW = NOW + 61
    P.slow = false
    settled()
    check(P.calls == calls, 'a periodic scan slower than its interval still parks after completion')

    local child = ONE .. '\\nested'
    enter('cd nested', child); settled()
    G.repos[child] = { gitdir = REPO2_GD, branch = 'nested', porcelain = PORC_STAGED:gsub('head main', 'head nested') }
    NOW = NOW + 31
    check(has(settled(), '+1') and has(plain(H.pf:filter()), 'nested'),
        'creating a nested repository around the idle prompt replaces its original repository')

    load_two_repos({watch_repo = false})
    CWD.path = child
    beginedit(); H.pf:filter(); settled()
    G.repos[child] = { gitdir = REPO2_GD, branch = 'nested', porcelain = PORC_STAGED:gsub('head main', 'head nested') }
    write_fixture(REPO2_GD .. '\\index.lock', '')
    enter('git init')
    check(has(settled(), '+1') and has(plain(H.pf:filter()), 'LOCK'),
        'creating a nested repo uses its own metadata on the next prompt with the watcher off')
    os.remove(REPO2_GD .. '\\index.lock')

    -- Removing a worktree gitfile leaves its actual Git directory intact.
    load_two_repos({watch_repo = false})
    local marker_temp = os.tmpname()
    local root = marker_temp .. '-worktree'
    assert(os.mkdir(root))
    write_fixture(root .. '\\.git', 'gitdir: ../two/.git\n')
    G.repos[root] = { gitdir = REPO2_GD, branch = 'main', porcelain = PORC_STAGED }
    CWD.path = root
    beginedit(); H.pf:filter(); settled()
    G.repos[root] = nil
    os.remove(root .. '\\.git')
    enter('move .git ..')
    right = settled()
    check(not has(right, 'git?') and not has(plain(H.pf:filter()), ''),
        'removing a gitfile leaves Git immediately even with its former metadata still on disk')
    os.rmdir(root)
    os.remove(marker_temp)

    load_two_repos(nil)
    CWD.path = PLAIN .. '\\child'
    beginedit(); H.pf:filter(); settled()
    G.repos[PLAIN] = { gitdir = REPO2_GD, branch = 'main', porcelain = PORC_STAGED }
    NOW = NOW + 31
    check(has(settled(), '+1'), 'an idle directory discovers a new repository in an ancestor')

    load_two_repos(nil)
    CWD.path, P.registration_fail = PLAIN, true
    beginedit(); H.pf:filter(); settled()
    enter('ver'); settled()
    P.registration_fail = false
    G.repos[PLAIN] = { gitdir = REPO2_GD, branch = 'main', porcelain = PORC_STAGED }
    NOW = NOW + 31
    check(has(settled(), '+1'), 'a session-scoped worker can rediscover Git after neutral input outside a repo')

    load_two_repos(nil)
    P.chdir_fail = true
    beginedit(); H.pf:filter()
    check(has(settled(), 'git?'), 'discovery failure is visible before a retry')
    P.chdir_fail = false
    NOW = NOW + 31
    check(has(settled(), '⇣1'), 'transient discovery failure recovers while idle')
    P.fail = true
    enter('git add -u')
    check(has(settled(), 'git?'), 'status failure is visible before a retry')
    P.fail = false
    NOW = NOW + 31
    right = settled()
    check(has(right, '⇣1') and not has(right, 'git?'), 'transient status failure recovers while idle')
end

do
    load_two_repos(nil)
    beginedit(); H.pf:filter(); settled()
    P.hold_probe = true
    tick()
    local probes = P.probes
    for i = 1, 200 do H.pf:filter(); H.pf:rightfilter() end
    check(P.held_key and P.probes == probes and has(plain(H.pf:rightfilter()), '⇣1'),
        'cached prompts remain available while a metadata child is stalled')
    local refs = H.refilters
    enter('cd ..\\two', TWO)
    check(P.env[P.held_key .. '0'] == nil and P.env[P.held_key .. '1'] == nil,
        'canceling a stalled watch releases its inherited request variables')
    P.hold_probe = false
    check(not has(settled(), '⇣1') and P.lastcwd == TWO and H.refilters == refs + 1,
        'switching repositories during a yielded metadata probe discards the obsolete probe')
end

-- =====================================================================
print('===== suite 11: external review regressions =====')
do
    -- An earlier input filter can replace the line with a table of command
    -- lines. Clink hands that table to the following filters.
    load_two_repos(nil)
    beginedit(); H.pf:filter(); settled()
    local calls = P.calls
    local ok = pcall(enter, {'ver', 'dir'})
    settled()
    check(ok and P.calls == calls, 'a table of neutral command lines reuses the status without an error')
    G.repos[ONE].porcelain = PORC_STAGED
    ok = pcall(enter, {'ver', 'git add .'})
    check(ok and has(settled(), '+1') and P.calls == calls + 1,
        'a table with a mutating command line refreshes the status')
    local replaced
    ok, replaced = pcall(H.filterinput[1], {'snapline-legend'})
    check(ok and replaced == nil, 'a table of command lines is passed on unchanged')

    -- Clink starts every child with "cmd /c", which runs the AutoRun command.
    -- Its output comes before the output of the child.
    local AUTORUN = 'Active code page: 65001\r\n'
    local tracking = REPO_GD .. '\\refs\\remotes\\origin\\main'
    local included = REPO_GD .. '\\autorun.ini'
    write_fixture(tracking, 'behind\n')
    write_fixture(included, 'a')
    load_two_repos(nil)
    P.autorun, P.sparse = AUTORUN, true
    P.config_output = 'file:' .. included .. '\0branch.main.merge\nrefs/heads/main\0'
    P.env.COLUMNS = '17'
    beginedit(); H.pf:filter()
    local right = settled()
    check(has(right, '⇣1') and not has(right, 'git?') and #H.printed == 0,
        'metadata probes read their answer behind cmd AutoRun output')
    check(has(right, 'origin') and right:match('%d%d:%d%d:%d%d') ~= nil,
        'the console width is not taken from a number in cmd AutoRun output')
    G.repos[ONE].porcelain = PORC_CLEAN
    write_fixture(tracking, 'synced\n')
    check(not has(settled(), '⇣'), 'the upstream ref is watched behind cmd AutoRun output')
    P.sparse = false
    write_fixture(included, 'changed')
    settled()
    check(not has(plain(H.pf:filter()), ' sp '), 'the first config origin is watched behind cmd AutoRun output')
    os.remove(included)

    load_two_repos({status_entry_limit = 1})
    P.autorun = 'using local tools\r\n1 file copied\r\n2 jobs\r\n? ready\r\n'
    beginedit(); H.pf:filter()
    right = settled()
    check(has(right, '⇣1') and not has(right, '≥'),
        'cmd AutoRun output cannot consume the status entry limit')

    load_two_repos(nil)
    P.autorun, P.remote = AUTORUN, true
    beginedit(); H.pf:filter(); settled()
    check(P.calls == 0 and not has(plain(H.pf:filter()), 'main'),
        'the network drive guard reads its answer behind cmd AutoRun output')

    local idle = HERE .. 'idle'
    assert(os.mkdir(idle))
    load_two_repos(nil)
    P.autorun, CWD.path = AUTORUN, idle
    beginedit(); H.pf:filter(); settled()
    G.repos[idle] = { gitdir = REPO2_GD, branch = 'main', porcelain = PORC_STAGED }
    assert(os.mkdir(idle .. '\\.git'))
    check(has(settled(), '+1'), 'a repository created while idle is found behind cmd AutoRun output')
    os.rmdir(idle .. '\\.git')
    os.rmdir(idle)

    -- Without a Git program, cmd answers in the display language.
    load_two_repos(nil)
    CWD.path, P.nogit = PLAIN, true
    beginedit(); H.pf:filter()
    right = settled()
    check(not has(right, 'git?') and not has(right, '…'), 'a missing Git program shows no failure in a plain folder')
    local spawns = P.spawns
    enter(''); settled(); enter('ver'); settled()
    check(P.spawns == spawns, 'neutral input does not start a missing Git program again')
    enter('cd ..\\one', ONE)
    right = settled()
    enter('echo x>y'); settled(); enter('')
    local _, notes = table.concat(H.printed, '\n'):gsub('git cannot be run', '')
    check(not has(right, 'git?') and not has(plain(H.pf:filter()), 'main') and notes == 1,
        'a missing Git program is reported once and no repository is shown')
    P.nogit = false
    enter('set PATH=restored')
    check(has(settled(), '⇣1'), 'Git status returns when the program can run again')

    -- A failure whose cause went away must not wait for the next Enter or
    -- for the slow reconciliation timer.
    load_two_repos(nil)
    beginedit(); H.pf:filter(); settled()
    P.fail = true
    enter('git add -u')
    check(has(settled(), 'git?'), 'a status failure is shown')
    calls, P.fail = P.calls, false
    NOW = NOW + 2.1
    right = settled()
    check(has(right, '⇣1') and not has(right, 'git?') and P.calls == calls + 1,
        'a transient status failure recovers after one watch interval')
    P.fail = true
    enter('git add -u'); settled()
    calls = P.calls
    for _ = 1, 3 do
        NOW = NOW + 2.1
        right = settled()
    end
    check(has(right, 'git?') and P.calls == calls + 1, 'a persistent failure gets one early retry only')
    P.fail = false

    -- Git commands that start an editor or an external program on the files.
    load_two_repos(nil)
    beginedit(); H.pf:filter(); settled()
    calls = P.calls
    enter('git grep needle'); settled()
    enter('git grep --only-matching -e needle'); settled()
    check(P.calls == calls, 'git grep without an editor reuses the status')
    for _, line in ipairs({ 'git grep -Ovim needle', 'git grep -nO needle', 'git grep --open-files-in-pager=code needle',
        'git grep --op needle', 'git log -p --ext-diff', 'git show --ext-diff HEAD' }) do
        calls = P.calls
        enter(line); settled()
        check(P.calls == calls + 1, line .. ' refreshes the status')
    end

    -- cmd starts the submitted command before the next edit session begins.
    load_two_repos(nil)
    beginedit(); H.pf:filter(); settled()
    P.hold_probe = true
    tick()
    local held = P.held_key
    endedit('ver')
    check(held and P.env[held .. '0'] == nil and P.env[held .. '1'] == nil,
        'a canceled watch releases its request variables before the submitted command starts')
    P.hold_probe = false
    beginedit(); H.pf:filter(); settled()

    load_two_repos({ fetch_age_min = 600 })
    assert(os.touch(REPO_GD .. '\\FETCH_HEAD', os.time() - 33 * 60))
    beginedit(); H.pf:filter()
    check(has(settled(), '~33m'), 'a fetch age below one hour is shown in minutes')
    assert(os.touch(REPO_GD .. '\\FETCH_HEAD', os.time() - 5 * 86400))

    -- Clink runs the filters again after Snapline's own refilter and after a
    -- prompt coroutine. Neither is a terminal resize.
    local venv = HERE .. 'reviewvenv'
    assert(os.mkdir(venv))
    write_fixture(venv .. '\\pyvenv.cfg', 'version = 3.11.0\n')
    load_two_repos(nil)
    P.env.VIRTUAL_ENV = venv
    beginedit(); H.pf:filter(); settled()
    NOW = NOW + 6
    local reads, venv_probes = P.width_reads, P.venv_probes
    G.repos[ONE].porcelain = PORC_STAGED
    enter('git add .')
    NOW = NOW + 2
    tick(); tick(); tick()
    check(has(plain(H.pf:rightfilter()), '+1') and P.venv_probes == venv_probes + 1 and P.width_reads == reads,
        'a refilter that Snapline caused starts no console query')
    NOW = NOW + 2
    H.pf:filter(); tick()
    check(P.width_reads == reads + 1, 'a refilter that Clink starts by itself still measures the console')
    os.remove(venv .. '\\pyvenv.cfg')
    os.rmdir(venv)

    -- A command in a folder below the worktree root needs no Git discovery
    -- while no level up to the root can hold another repository.
    load_two_repos({watch_repo = false})
    CWD.path = ONE .. '\\src\\deep'
    beginedit(); H.pf:filter(); settled()
    local discoveries = P.discoveries
    G.repos[ONE].porcelain = PORC_STAGED
    enter('git add .')
    check(has(settled(), '+1') and P.discoveries == discoveries, 'a command below the worktree root runs no Git discovery')
    G.repos[ONE .. '\\src'] = { gitdir = REPO2_GD, branch = 'nested', porcelain = PORC_CLEAN:gsub('head main', 'head nested') }
    enter('git init ..')
    check(not has(settled(), '+1') and has(plain(H.pf:filter()), 'nested') and P.discoveries == discoveries + 1,
        'a repository created between the folder and the root is adopted at the next prompt')

    local walk = HERE .. 'walk'
    assert(os.mkdir(walk .. '\\a\\b'))
    load_two_repos({watch_repo = false})
    G.repos[walk] = { gitdir = REPO2_GD, branch = 'main', porcelain = PORC_CLEAN }
    CWD.path = walk .. '\\a\\b'
    beginedit(); H.pf:filter(); settled()
    write_fixture(walk .. '\\a\\HEAD', 'ref: refs/heads/main\n')
    discoveries = P.discoveries
    local probes = P.probes
    enter('git init --bare ..'); settled()
    check(P.discoveries == discoveries + 1, 'a possible Git directory between the folder and the root leaves discovery to Git')
    check(P.probes == probes + 2, 'a confirmed repository costs no metadata read beyond the usual two')
    os.remove(walk .. '\\a\\HEAD')
    enter('echo x>y'); settled()
    check(P.discoveries == discoveries + 1, 'discovery stops again when that level is ordinary')
    os.rmdir(walk .. '\\a\\b'); os.rmdir(walk .. '\\a'); os.rmdir(walk)

    load_two_repos({ watch_repo = false, enable_remote_repos = true })
    CWD.path, P.remote = ONE .. '\\src', true
    beginedit(); H.pf:filter(); settled()
    discoveries = P.discoveries
    enter('git add .'); settled()
    check(P.discoveries == discoveries + 1, 'an unwatched remote repository keeps Git discovery below its root')
    P.sparse = true
    enter('git sparse-checkout init'); settled()
    check(has(plain(H.pf:filter()), ' sp '), 'a mutating command refreshes unwatched remote config')

    load_two_repos({watch_repo = false})
    P.env.GIT_CONFIG_COUNT, P.sparse = '1', true
    P.env.GIT_CONFIG_KEY_0, P.env.GIT_CONFIG_VALUE_0 = 'core.sparseCheckout', 'true'
    beginedit(); H.pf:filter(); settled()
    check(has(plain(H.pf:filter()), ' sp '), 'the environment override enables sparse checkout')
    local reads, discoveries = P.config_reads, P.discoveries
    G.repos[ONE].porcelain = PORC_STAGED
    enter('git add .')
    check(has(settled(), '+1') and P.config_reads == reads and P.discoveries == discoveries,
        'unchanged Git environment overrides need only a verified status refresh')
    P.env.GIT_CONFIG_VALUE_0, P.sparse = 'false', false
    enter('set GIT_CONFIG_VALUE_0=false'); settled()
    check(not has(plain(H.pf:filter()), ' sp '), 'changing an override value reloads config')
    P.env.GIT_CONFIG_KEY_0, P.sparse = 'other.key', true
    enter('set GIT_CONFIG_KEY_0=other.key'); settled()
    check(has(plain(H.pf:filter()), ' sp '), 'changing an override key reloads config')
    P.env.GIT_CONFIG_COUNT, P.sparse = nil, false
    enter('set GIT_CONFIG_COUNT='); settled()
    check(not has(plain(H.pf:filter()), ' sp '), 'removing GIT_CONFIG_COUNT refreshes cached config')

    -- Git names the same system and global config files for most repositories.
    load_two_repos({watch_repo = false})
    P.config_output = 'file:C:\\global\\gitconfig\0branch.main.merge\nrefs/heads/main\0'
    beginedit(); H.pf:filter(); settled()
    local first_reads = P.config_reads
    enter('cd ..\\two', TWO); settled()
    check(first_reads == 2 and P.config_reads == first_reads + 1,
        'a further repository with the same config files reads config once')
end

-- Regression for "coroutine failed: cannot resume dead coroutine": creating
-- a coroutine from inside a scheduled coroutine mutates clink's registry
-- mid-traversal, so clink can resume an already-dead entry.  Every creation
-- across all suites must have happened on the main thread.
check(creates_inside_co == 0,
    'no coroutine is ever created from inside another coroutine')

print('')
print(string.format('%d tests, %d failures', tests, fails))
if fails > 0 then error('FAILURES; fixtures in ' .. fixture_dir) end
assert(path.getdirectory(os.getfullpathname(fixture_dir)) == os.gettemppath():gsub('[\\/]+$', ''))
assert(os.execute([[powershell -NoProfile -Command "Remove-Item -LiteralPath ([IO.Path]::Combine([IO.Path]::GetTempPath(), ']] ..
    fixture_name .. [[')) -Recurse -Force"]]))
