--- Import and indexing phase, reported in the message area.
---
--- The server reports its startup phases as plain LSP `$/progress`. This module joins each report's
--- `title` and `message` into one line, keeping the server's own wording:
---
---   IntelliJ LSP: Importing: Maven          IntelliJ LSP: Indexing: Invalidating files
---   IntelliJ LSP: Importing: Gradle         IntelliJ LSP: 47% Indexing
---
--- `title` and `message` are reported verbatim, never translated into a local vocabulary.
---
--- These land where progress.lua's closing notification already lands, next to it and in the same
--- voice, rather than in a separate widget. That is `nvim_echo` with `kind='progress'`: it returns
--- a message id, and passing that id back *updates the message in place*. Without it, ten reports a
--- second would scroll the message area and trip the hit-enter prompt; with it there is one line
--- that ticks. Neovim renders `title` as the prefix and `percent` itself, so the message text
--- carries only the phase.
---
--- Two things are deliberately *not* taken from `$/progress`:
---
---   * Completion, during startup. An `Indexing` end event does not mean the index was flushed;
---     only `intellij/ready-for-test` means that, so `progress.lua` owns the final message of the
---     initial import. *After* that signal the rule flips: the server re-runs a short indexing
---     cycle on every file event it sees -- and it watches the project root's ancestors, so a
---     shell writing `~/.zsh_history` is enough -- reporting `Indexing` begin/end even when zero
---     files changed. `ready-for-test` is sent once per session, so those later rounds have to be
---     closed by their own `end` event, or the line reads "Indexing" forever. See `is_idle`.
---   * The percentage digits. The server bakes them into `message` as well, for clients that only
---     concatenate title and message -- but Neovim draws `percent` itself, so repeating them would
---     read "47% Indexing: 47%". They are stripped from the text and passed as the field instead.
---
--- Nothing here calls `vim.lsp.status()`. That function drains the client's progress ring buffer
--- (`for progress in client.progress do`), so a second consumer would race it; the `LspProgress`
--- autocmd carries the same payload without consuming anything.
---
--- Frames without a percentage carry one to three trailing dots, cycling on a timer, because
--- `Importing: Maven` can sit unchanged for minutes while the build tool works and a static line
--- there reads as a hang. The percentage frames are left alone -- a ticking number already says the
--- same thing, and better. The timer runs only while such a frame is on screen; see `sync_dots`.
---
--- Neovim 0.11 has no in-place message: `nvim_echo` rejects `kind = 'progress'` outright ("invalid
--- key: kind"). There the line is a plain `nvim_echo` without history, which overwrites the message
--- area as long as only one lands between redraws -- two in a row stack up and raise the hit-enter
--- prompt. So on 0.11 every echo goes through a short coalescing delay (`legacy_echo`), and Neovim's
--- own rendering of `title` and `percent` is done by hand. See `M._progress_messages`.
---
--- A server without a license parks itself: it loads the workspace model, then sends nothing more
--- until a license is activated, and the phase it stopped in ("Loading workspace model from
--- cache...") would sit there with its dots spinning as though the load were slow. While the server
--- declines features the line says why it is not moving instead (`M.PARKED`), and the server's own
--- text comes back with the license. See `M.text`.
---
--- The server's first progress comes from its `initialize` handler, and it reads `initialize` only
--- after the JVM is up, the bundled plugins are loaded, licensing has started and the IntelliJ
--- application has booted. That is about a second on a laptop and 5-10 seconds on a slow VM or a
--- cold disk, with nothing on screen. So the line opens at the spawn, reading `M.STARTING`, and
--- hands over to whatever the server reports first. See `M.starting`.
---
--- Under `progress = 'auto'`, the default, the running line steps aside when any other plugin
--- displays LSP progress (fidget.nvim and noice.nvim are two examples): such a plugin reads the
--- same `LspProgress` stream, and two renderings of one progress is noise. With such a plugin present
--- the message area shows no progress line at all -- not the `M.STARTING` line either, since someone
--- who chose a progress plugin wants progress there and only there. The one exception is `M.PARKED`:
--- a server waiting on a license sends nothing, so the other plugin would leave its last phase
--- standing as though the work had stalled. The check runs on every report rather than once at
--- `setup()`, since such plugins are commonly lazy-loaded on `LspAttach`, after this plugin is set
--- up. See `M.other_listener`.

local M = {}

--- @class IntellijLspToken
--- @field title   string|nil  server-sent progress title, verbatim
--- @field message string|nil  server-sent message, verbatim
--- @field percent integer|nil 0-100, when the server sent one

--- @class IntellijLspClientStatus
--- @field title   string|nil
--- @field message string|nil
--- @field percent integer|nil
--- @field tokens  table<string|integer, IntellijLspToken>
--- @field rank    integer|nil  highest phase rank reached; startup never moves backwards
--- @field msg_id  integer|true|nil  the in-place progress message being updated; `true` on 0.11,
---                                 where the line is open but has no id

--- @type table<integer, IntellijLspClientStatus>
local by_client = {}

--- Which progress wins the single message line while several run at once. Indexing outranks
--- importing because it is the phase that reports a percentage, and showing the build tool while a
--- percentage ticks would be a downgrade in information. Titles missing from this table still
--- report, at rank 0 -- an unrecognised server title should be shown, not swallowed.
local RANK = {
  ['Starting server'] = 0,
  ['Initializing server'] = 1,
  ['Importing'] = 2,
  ['Indexing'] = 3,
}

--- Matches the prefix on progress.lua's `vim.notify`, so the running report and the final
--- notification read as one conversation rather than two sources talking over each other.
local TITLE = 'IntelliJ LSP'

--- The line while the server is parked. In the same words as licensing.lua's notices, so the line,
--- the buffer hint and the activation float all point at the one command.
M.PARKED = 'Waiting for a license. Run :IntellijLspLicense'

--- The line from the spawn until the server's first progress, which only `M.starting` sets.
M.STARTING = 'Starting server'

--- The key that line is held under. A table, so that no token the server sends can ever be equal to it.
local STARTING_TOKEN = {}

--- The animation: one, two, three dots, then back to one.
---
--- No zero-dot frame. A line that periodically loses its dots looks like it finished and started
--- over, which is the opposite of what the animation is for.
local DOT_FRAMES = 3

--- Slow enough not to pull the eye away from the file being read, fast enough to be legible as
--- motion. Also far slower than the server's report rate, so the animation never competes with a
--- real update for the message line -- a report simply lands on whichever frame is current.
local DOT_INTERVAL_MS = 400

--- Whether `nvim_echo` supports in-place progress messages (`kind = 'progress'`, Neovim 0.12).
---
--- Probed by feature rather than by version, and exported so test/units.lua can drive the 0.11 path
--- on a newer Neovim. Without this check every report on 0.11 fails inside its `pcall`, and the
--- whole import goes by with nothing on screen.
M._progress_messages = vim.fn.has('nvim-0.12') == 1

--- How long 0.11 echoes are held back so that a burst of reports becomes one echo. Short enough that
--- the line still reads as live; long enough that Neovim redraws between two of them.
local LEGACY_COALESCE_MS = 100

-- ---------------------------------------------------------------------------
-- Pure core. No LSP session, no echoing -- all of this is driven directly by
-- test/units.lua.
-- ---------------------------------------------------------------------------

--- @param n any
--- @return integer|nil
local function clamp_percent(n)
  if type(n) ~= 'number' then return nil end
  return math.max(0, math.min(100, math.floor(n)))
end

--- Recomputes the visible fields from whichever live token currently outranks the others.
---
--- Startup only moves forwards. The `Importing` bar outlives `Indexing` -- the server ends them in
--- either order -- so picking the best *live* token alone would drop the line back to
--- "Importing: Maven" once indexing finished, reading as though the import had restarted. A rank
--- already reached is therefore never given up; the line simply holds the last phase until
--- `ready-for-test` closes it.
--- @param st IntellijLspClientStatus
local function recompute(st)
  local best, best_rank = nil, -1
  for _, tok in pairs(st.tokens) do
    local rank = RANK[tok.title] or 0
    if rank > best_rank then
      best, best_rank = tok, rank
    end
  end

  -- No live token, or only ones for phases already passed: keep showing the furthest phase reached.
  if not best or best_rank < (st.rank or -1) then return end

  st.rank = best_rank
  st.title = best.title
  st.message = best.message
  st.percent = best.percent
end

--- @param client_id integer
--- @return IntellijLspClientStatus
local function state_for(client_id)
  local st = by_client[client_id]
  if not st then
    st = { tokens = {} }
    by_client[client_id] = st
  end
  return st
end

--- Folds one `$/progress` notification into the client's state.
---
--- Neovim back-fills `value.title` from the `begin` payload onto later `report` and `end` payloads
--- (`vim/lsp/handlers.lua`), so every kind arrives self-describing and no token->title bookkeeping
--- is needed here.
--- @param client_id integer
--- @param params table `{ token, value }` from `ev.data.params`
function M.on_progress(client_id, params)
  local value = params and params.value
  if type(value) ~= 'table' then return end

  local token = params.token
  if token == nil then return end

  local st = state_for(client_id)
  -- The server is talking, so the line that covered its silent boot has done its job. Dropped on
  -- any kind of report, because a token left over would keep `is_idle` false for the whole session.
  st.tokens[STARTING_TOKEN] = nil

  if value.kind == 'end' then
    st.tokens[token] = nil
    recompute(st)
    return
  end

  -- `begin` and `report` are handled alike: a report for a token we never saw begin (we loaded
  -- mid-session) is complete enough to adopt, thanks to the back-filled title.
  local tok = st.tokens[token]
  if not tok then
    tok = {}
    st.tokens[token] = tok
  end

  tok.title = value.title or tok.title
  -- Only overwrite when the payload actually carries a field: the server sends bare reports, and
  -- blanking a good message on one of those would make the line flicker.
  if value.message ~= nil then tok.message = value.message end
  local pct = clamp_percent(value.percentage)
  if pct ~= nil then tok.percent = pct end

  recompute(st)
end

--- The message text for a phase, without the percentage.
---
--- The server puts the digits in `message` too ("47%"), but Neovim draws the `percent` field itself,
--- so echoing both reads "47% Indexing: 47%". A message that is *only* the percentage collapses to
--- the bare title; anything else is kept, since "Invalidating files" and "Just a few more
--- moments..." carry information the number does not.
--- @param st IntellijLspClientStatus|nil
--- @return string|nil text, integer|nil percent
function M.describe(st)
  if not st or not st.title then return nil, nil end
  local message = st.message
  if message and message:match('^%s*%d+%s*%%%s*$') then message = nil end
  return message and (st.title .. ': ' .. message) or st.title, st.percent
end

--- What the client's line says: `M.describe`, unless the server is parked.
---
--- A parked server reports no percentage and gets no dots: it is waiting on the user, not working,
--- and an animation would say the opposite. `st` still keeps the server's last phase, so the line
--- picks up where it stopped once a license ends the parking.
--- @param client_id integer
--- @param st IntellijLspClientStatus|nil
--- @return string|nil text, integer|nil percent, boolean parked
function M.text(client_id, st)
  local text, percent = M.describe(st)
  if text and require('intellij-lsp.licensing').declined(client_id) then return M.PARKED, nil, true end
  return text, percent, false
end

--- Raw state, for tests.
--- @param client_id integer
--- @return IntellijLspClientStatus|nil
function M.get(client_id)
  return by_client[client_id]
end

--- Whether no progress token is live for the client, i.e. every `begin` has seen its `end`.
---
--- Once `ready-for-test` has arrived this is the completion signal for the server's later refresh
--- rounds: there is no second `ready-for-test`, and holding the line open past the `end` -- right
--- for the startup flush -- would leave a stale "Indexing" on screen indefinitely.
--- @param client_id integer
--- @return boolean
function M.is_idle(client_id)
  local st = by_client[client_id]
  return st ~= nil and next(st.tokens) == nil
end

--- The indexing percentage, for callers who want the number rather than the message.
--- @param client_id integer
--- @return integer|nil
function M.percent(client_id)
  local st = by_client[client_id]
  return st and st.percent or nil
end

--- Adds the animation frame to text that has nothing else to show it is alive.
---
--- Kept out of `M.describe` on purpose. `describe` answers "what phase is this" in the server's own
--- words; the dots are this client's own liveness hint. Folding them together would mean every
--- assertion about the phase text had to know what time it was.
---
--- Pure, and exported, so every frame and the no-dots rule are checked by test/units.lua without an
--- LSP session or a running timer -- the timer is the only part of this that a unit test cannot reach.
--- @param text string|nil from `M.describe`
--- @param percent integer|nil from `M.describe`
--- @param frame integer animation frame; any integer, wrapped into 1..DOT_FRAMES
--- @return string|nil text
function M.animate(text, percent, frame)
  if not text then return nil end
  -- A percentage is its own liveness signal, and a better one. Dotting it as well would say the same
  -- thing twice and shift the text sideways every time a digit changes.
  if percent ~= nil then return text end
  -- Lua's `%` is floor-modulo, so this maps 1,2,3,4 -> 1,2,3,1 and stays in range for a counter that
  -- is never reset.
  local dots = ((frame - 1) % DOT_FRAMES) + 1
  return text .. ' ' .. ('.'):rep(dots)
end

-- ---------------------------------------------------------------------------
-- Session-facing half.
-- ---------------------------------------------------------------------------

--- @type uv.uv_timer_t|nil
local dot_timer = nil

--- Whether the subscriptions are in place, i.e. reporting is on. `M.starting` is called whatever the
--- `progress` setting, and must open no line that nothing will ever update or close.
local enabled = false

--- Whether the running line steps aside for another progress UI (`progress = 'auto'`).
local auto = false

--- The animation frame, shared by every client rather than held per client.
---
--- The dots are a clock, not per-client state. Two attached clients animating on independent timers
--- would drift out of phase, and two adjacent lines dotting out of step reads as a glitch; there is
--- nothing to gain from separate clocks. It is never reset either -- restarting at one dot whenever a
--- phase changes (the server rewrites `message` several times a second during import) would stutter
--- instead of spin.
local dot_frame = 1

--- The 0.11 line: what 0.12 draws from `title`, `percent` and the text, spelled out by hand.
--- @param text string
--- @param percent integer|nil
--- @return string
function M._legacy_line(text, percent)
  return TITLE .. ': ' .. (percent and (percent .. '% ') or '') .. text
end

--- Cuts `text` so the whole line Neovim draws for it fits in `space` cells.
---
--- A line wider than the message area wraps, and two lines in a one-line message area is the
--- hit-enter prompt: Neovim stops and waits for Enter in the middle of the server's boot. The
--- in-place progress message of 0.12 is drawn as `TITLE: [N% ]text`, the same shape as the 0.11
--- line, so both are measured against that. `reserve` keeps room for what is appended after the
--- cut, the animated dots, so the line does not wrap on the third dot either.
--- @param text string
--- @param percent integer|nil
--- @param reserve integer|nil cells appended after `text`
--- @param space integer|nil defaults to `v:echospace`
--- @return string
function M._fit(text, percent, reserve, space)
  space = space or vim.v.echospace
  if space <= 1 then return text end
  local budget = space - 1 - vim.fn.strdisplaywidth(M._legacy_line('', percent)) - (reserve or 0)
  if vim.fn.strdisplaywidth(text) <= budget then return text end
  if budget < 1 then return '' end
  return M._cut_cells(text, budget - 1) .. '…'
end

--- The longest prefix of `text` that fits in `cells` display cells.
---
--- By cells, not characters: a double-width character, CJK in a file path for one, takes two, so
--- `strcharpart` with a cell count would still overflow by up to twice the budget.
--- @param text string
--- @param cells integer
--- @return string
function M._cut_cells(text, cells)
  local out, used = {}, 0
  for _, ch in ipairs(vim.fn.split(text, [[\zs]])) do
    local w = vim.fn.strdisplaywidth(ch, used)
    if used + w > cells then break end
    out[#out + 1] = ch
    used = used + w
  end
  return table.concat(out)
end

--- The line waiting for `legacy_echo`'s timer, or nil when nothing is pending.
--- @type string|nil
local legacy_pending = nil

--- The client `legacy_pending` was queued for.
--- @type integer|nil
local legacy_owner = nil

--- Echoes `line` on 0.11, after `LEGACY_COALESCE_MS`, unless a later line replaces it first.
---
--- Cut to `v:echospace`, because a line that wraps is two lines, and two lines in a one-line message
--- area is the hit-enter prompt this whole path exists to avoid.
---
--- Every client shares the one pending line, since they share the one message area. A cancel that
--- names a client only drops a line queued for that client: a client that stops would otherwise
--- throw away another client's line, and when that line is the closing "Ready" nothing ever
--- replaces the "Indexing" line left on screen.
--- @param line string|nil nil cancels a pending echo
--- @param owner integer|nil the client the line is for, or whose line to cancel; nil cancels any
function M._legacy_echo(line, owner)
  if line == nil and owner ~= nil and owner ~= legacy_owner then return end
  local scheduled = legacy_pending ~= nil
  legacy_pending = line
  legacy_owner = line and owner or nil
  if scheduled or line == nil then return end
  vim.defer_fn(function()
    local text = legacy_pending
    legacy_pending = nil
    legacy_owner = nil
    if not text then return end
    local space = vim.v.echospace
    if space > 1 and vim.fn.strdisplaywidth(text) > space then
      text = M._cut_cells(text, space - 2) .. '…'
    end
    pcall(vim.api.nvim_echo, { { text } }, false, {})
  end, LEGACY_COALESCE_MS)
end

--- Another consumer of LSP progress in the session, described in a few words, or nil if none is seen.
---
--- Two ways in: an `LspProgress` autocmd outside this plugin's own groups (fidget.nvim registers an
--- ungrouped one), and a `$/progress` handler that is no longer Neovim's own (fidget's legacy mode,
--- and other UIs that wrap the handler). Neither can see a statusline that calls `vim.lsp.status()`,
--- which registers nothing; `progress = false` covers that one. A listener that is not a UI at all
--- -- a logging autocmd, say -- is counted too, and `progress = true` overrides it.
---
--- Neovim registers no `LspProgress` autocmd of its own, so anything found here was put there by a
--- plugin or the user. This plugin has more than one of its own -- client.lua watches the init
--- progress for a failed `initialize` -- so every `IntellijLsp*` group is skipped, not just this
--- module's: counting the init watcher made `auto` step aside in every session, fidget or not.
--- @return string|nil
function M.other_listener()
  for _, au in ipairs(vim.api.nvim_get_autocmds({ event = 'LspProgress' })) do
    if not (au.group_name or ''):find('^IntellijLsp') then
      local name = au.group_name or (au.desc ~= '' and au.desc) or nil
      return 'an LspProgress autocmd' .. (name and (' (' .. name .. ')') or '')
    end
  end
  local handler = vim.lsp.handlers['$/progress']
  if type(handler) == 'function' then
    local source = debug.getinfo(handler, 'S').source or ''
    if not source:find('vim[/\\]lsp[/\\]handlers%.lua$') then
      return 'a replaced $/progress handler (' .. source:gsub('^@', '') .. ')'
    end
  end
  return nil
end

--- Creates or updates the client's single in-place progress message.
--- @param client_id integer
local function report(client_id)
  local st = by_client[client_id]
  if not st then return end

  local text, percent, parked = M.text(client_id, st)
  if not text then return end
  local dotted = not parked and percent == nil
  text = M._fit(text, percent, dotted and (1 + DOT_FRAMES) or 0)
  -- Decorated here, at the echo, and nowhere else: `st` keeps the server's own wording, so nothing
  -- that reads the state ever sees a dot.
  if not parked then text = M.animate(text, percent, dot_frame) end

  if not M._progress_messages then
    st.msg_id = true
    M._legacy_echo(M._legacy_line(text, percent), client_id)
    return
  end

  -- Reusing `st.msg_id` is what makes this update one line instead of appending another.
  local opts = {
    id = st.msg_id,
    kind = 'progress',
    source = 'intellij-lsp',
    title = TITLE,
    status = 'running',
    percent = percent,
  }
  -- `false` for the history flag: a per-tick entry in `:messages` would bury everything else.
  local ok, id = pcall(vim.api.nvim_echo, { { text } }, false, opts)
  if ok then st.msg_id = id end
end

--- Whether any client currently shows a line the dots apply to.
---
--- This is the on/off condition for the timer. An idle session -- everything `Ready`, or nothing
--- attached -- must hold no repeating handle at all: a 400ms timer left running for the rest of the
--- session is a real cost that nobody asked for and nobody would notice was there.
---
--- The `msg_id` test is what makes it correct rather than merely plausible. A client whose message
--- `finish` has already closed still carries its `title` and `message`, so asking `describe` alone
--- would keep the timer alive forever after `Ready`. A parked line is not animated either, so a
--- session left waiting on a license holds no timer.
--- @param client_id integer
--- @param st IntellijLspClientStatus
--- @return boolean
local function animates(client_id, st)
  if not st.msg_id then return false end
  local text, percent, parked = M.text(client_id, st)
  return text ~= nil and percent == nil and not parked
end

--- @return boolean
local function any_animating()
  for client_id, st in pairs(by_client) do
    if animates(client_id, st) then return true end
  end
  return false
end

--- Releases the handle.
---
--- Two guards, both load-bearing: `uv` throws when `close()` is called on an already-closed handle,
--- and `is_closing()` is true for the window between a close request and the handle going away. This
--- runs from teardown, from reset, and from the tick itself, so it has to be idempotent.
local function stop_dots()
  local t = dot_timer
  if not t then return end
  -- Dropped before the close, not after: the scheduled tick body below bails when it finds no timer,
  -- so this is what stops an already-queued tick from closing the same handle a second time.
  dot_timer = nil
  t:stop()
  if not t:is_closing() then t:close() end
end

--- Starts or stops the animation to match what is on screen.
---
--- Called after every change that can affect eligibility rather than deciding at each of those sites,
--- so there is exactly one place that answers "should the timer exist". Starting is idempotent:
--- `setup_autocmds` is documented as safe to call twice, and without the check the second call would
--- strand the first handle -- a leaked libuv timer that nothing can ever stop again.
local function sync_dots()
  if not any_animating() then
    stop_dots()
    return
  end
  if dot_timer then return end

  dot_timer = vim.uv.new_timer()
  dot_timer:start(DOT_INTERVAL_MS, DOT_INTERVAL_MS, function()
    -- Runs on the libuv thread, where API calls are illegal.
    vim.schedule(function()
      -- The handle can have been stopped and the client can have gone `Ready` between the timer firing
      -- and this callback running, so nothing captured above is trusted here.
      if not dot_timer then return end
      dot_frame = dot_frame + 1
      -- Only the eligible lines are repainted. The frame changing *is* a change, so a repaint is
      -- required -- but repainting a percentage line here would fight the server's own reports for the
      -- message area several times a second to no visible effect.
      for client_id, st in pairs(by_client) do
        if animates(client_id, st) then report(client_id) end
      end
      -- A client may have finished during that loop; drop the handle rather than tick on emptily.
      sync_dots()
    end)
  end)
end

--- Closes the client's progress message, if one is open.
---
--- No `percent` is passed. Neovim draws that field itself, so including it would render
--- "IntelliJ LSP: 100% Ready" -- and a percentage on the closing frame is noise: the number tracked
--- indexing, which is over by the time this runs. Omitting the key is the way to drop it; passing
--- `vim.NIL` is rejected as a non-number.
--- No dots on the closing frame either, and that holds structurally rather than by a condition: the
--- text comes from `describe` and never passes through `M.animate`. "Ready ..." would claim work is
--- still running after the index was flushed, so a refactor that routes this through the decoration
--- is a bug -- test/units.lua pins it.
---
--- On 0.11 the closing frame is echoed only when it says something nothing else does. A client that
--- stopped has no final text to give, and at `ready-for-test` progress.lua's notification is already
--- the last word; a "Ready" echo right behind it would stack under it and raise the hit-enter prompt.
---
--- `clear` empties the message line instead. That is the close for a line stepping aside for another
--- progress plugin: any text left there, the server's phase or "Ready", is the duplicate the step
--- aside exists to remove. Neovim has no call that deletes a message, but an update with empty text
--- and no `title` draws nothing at all; with the title kept it would leave a bare "IntelliJ LSP:".
--- @param client_id integer
--- @param final string|nil text for the closing frame; omitted leaves the last text in place
--- @param announced boolean|nil another message already reports the completion
--- @param clear boolean|nil leave the message line empty
local function finish(client_id, final, announced, clear)
  local st = by_client[client_id]
  if not st or not st.msg_id then return end

  if clear and M._progress_messages then
    pcall(vim.api.nvim_echo, { { '' } }, false, {
      id = st.msg_id,
      kind = 'progress',
      source = 'intellij-lsp',
      status = 'success',
    })
    st.msg_id = nil
    sync_dots()
    return
  end

  if not M._progress_messages then
    M._legacy_echo(final and not announced and M._legacy_line(final) or nil, client_id)
    st.msg_id = nil
    sync_dots()
    return
  end

  local text = M._fit(final or select(1, M.describe(st)) or '')
  pcall(vim.api.nvim_echo, { { text } }, false, {
    id = st.msg_id,
    kind = 'progress',
    source = 'intellij-lsp',
    title = TITLE,
    status = 'success',
  })
  st.msg_id = nil
  -- If that was the only animating line the timer now has nothing to repaint, and must not keep
  -- ticking for the rest of the session.
  sync_dots()
end

--- Shows the client's current state, or, when another plugin displays LSP progress (`auto`), closes
--- the line instead.
---
--- `M.PARKED` is kept open even then: it is not a server report, and says why nothing moves. A line
--- open when the other plugin turns up -- lazy-loaded after the spawn or the first report -- is closed
--- by the next report, so the session ends up with one rendering either way.
--- @param client_id integer
local function paint(client_id)
  local st = by_client[client_id]
  if not st then return end
  local parked = select(3, M.text(client_id, st))
  if auto and not parked and M.other_listener() then
    finish(client_id, nil, nil, true)
    return
  end
  report(client_id)
end

--- Opens the line for a server that was just spawned, before it has said anything.
---
--- Skipped for a client that already has a line or has finished `initialize`: `vim.lsp.start` hands
--- back the id of a client it reused, and that one's line is already where it should be.
--- @param client_id integer|nil what `vim.lsp.start` returned; nil when the spawn failed
function M.starting(client_id)
  if not enabled or not client_id or by_client[client_id] then return end
  -- Another plugin displays progress, and the user wants it there only; see the module header.
  if auto and M.other_listener() then return end
  local c = vim.lsp.get_client_by_id(client_id)
  if not c or c.initialized then return end

  local st = state_for(client_id)
  st.tokens[STARTING_TOKEN] = { title = M.STARTING }
  recompute(st)
  report(client_id)
  sync_dots()
end

--- Clears state for a client that has stopped, so a restart starts from a clean slate.
---
--- `on_exit` calls this, and Neovim runs `on_exit` in a fast event, where closing the line's
--- `strdisplaywidth` and `nvim_echo` are refused. The error skipped the rest of `on_exit` -- the
--- cache release and the exit-code notices -- and left the dots ticking on a "Starting server" line
--- for a client that was gone. Deferring is safe because client ids are never reused: a restart in
--- the meantime gets a fresh entry, never this one.
--- @param client_id integer
function M.reset(client_id)
  if vim.in_fast_event() then
    return vim.schedule(function() M.reset(client_id) end)
  end
  finish(client_id)
  by_client[client_id] = nil
  -- After the state is dropped, not just after `finish`: that call still saw this client's entry, and
  -- a client dropped without an open message never reaches `finish` at all. This is what actually
  -- releases the handle on a restart.
  sync_dots()
end

--- Removes the subscriptions, for a re-`setup()` that turns reporting off.
function M.teardown_autocmds()
  pcall(vim.api.nvim_del_augroup_by_name, 'IntellijLspStatus')
  enabled = false
  auto = false
  -- With the subscriptions gone nothing will ever repaint again, so a surviving handle would tick
  -- into a loop that finds nothing to do. `progress = false` on a re-`setup()` runs exactly this.
  stop_dots()
end

--- Subscribes to the events that drive the report. Safe to call more than once.
--- @param opts { auto: boolean|nil }|nil `auto`: step aside for another progress UI, see `paint`
function M.setup_autocmds(opts)
  local group = vim.api.nvim_create_augroup('IntellijLspStatus', { clear = true })
  enabled = true
  auto = opts ~= nil and opts.auto == true

  -- Plugin managers re-run specs, so this may well be the second call. The augroup above replaces
  -- itself via `clear = true`, but a libuv handle has no such affordance -- it has to be released
  -- explicitly or it ticks forever with no owner. `sync_dots` brings it back on the next report if
  -- there is still something to animate.
  stop_dots()

  vim.api.nvim_create_autocmd('LspProgress', {
    group = group,
    callback = function(ev)
      local data = ev.data
      if not data or not data.params then return end
      -- `LspProgress` fires for every LSP client in the session; without this check another
      -- server's progress would be reported under the IntelliJ title.
      local c = vim.lsp.get_client_by_id(data.client_id)
      if not c or c.name ~= require('intellij-lsp.client').NAME then return end

      M.on_progress(data.client_id, data.params)

      if require('intellij-lsp.progress').is_ready(data.client_id) and M.is_idle(data.client_id) then
        -- A refresh round after the initial flush has ended. Nothing else will close this line:
        -- `ready-for-test` came and went, so its `end` has to be the closing frame. "Ready" again
        -- rather than the round's last text: what matters is that navigation is complete, and the
        -- text is the same one the startup flush closes with, so the two rounds read alike.
        finish(data.client_id, 'Ready')
      else
        -- During startup, once every token has ended the index is still being flushed, so the line
        -- stays open until `ready-for-test`; closing it here would blank the area during the final
        -- wait. After startup a live token means a real re-index is running, and stays visible.
        paint(data.client_id)
      end

      -- This report may have opened the first line the dots apply to, or moved the last one onto a
      -- percentage; either way the answer to "should the timer exist" just changed.
      sync_dots()
    end,
  })

  -- `ready-for-test` is the real completion signal, and it arrives outside the `$/progress` stream.
  -- Closing the progress line here lets progress.lua's notify land as the last word.
  --
  -- "Ready" rather than a phase name: this signal means the index was *flushed*, so navigation
  -- results are complete from here on. That is the fact worth reporting, and it is not the same as
  -- the indexing bar reaching 100%. It also matches `progress.is_ready`, the name this state
  -- already has in the code.
  require('intellij-lsp.progress').on_ready(function(client_id)
    finish(client_id, 'Ready', true)
  end)

  -- A parked server sends no progress at all, so a license change is the only event that can repaint
  -- an open line: into `M.PARKED` when the parking starts, and back to the server's last phase when a
  -- license ends it. A line already closed stays closed; the notices and the buffer hint cover a
  -- license lost after startup.
  vim.api.nvim_create_autocmd('User', {
    group = group,
    pattern = require('intellij-lsp.licensing').EVENT,
    callback = function(ev)
      local data = ev.data
      if not data or not data.view then return end
      local st = by_client[data.client_id]
      if not st or not st.msg_id then return end
      -- `paint`, not `report`: with another progress UI present, a license ending the parking closes
      -- the line rather than bringing back the server's text, which that UI already shows.
      paint(data.client_id)
      sync_dots()
    end,
  })
end

return M
