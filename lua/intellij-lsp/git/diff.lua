--- Two-pane diff of the current file against the index or a revision.
---
--- Distinct from the panel's preview, which renders unified `git diff` text. This uses Neovim's own
--- 'diff' mode, so the two panes scroll together, changed regions are highlighted per-line, and `]c`
--- / `[c` / `do` / `dp` all work -- the closest thing Neovim has to the IDE's side-by-side viewer.
---
--- The revision side is a scratch buffer holding `git show`'s output, never a file on disk: writing a
--- temp file would leave it behind and make the pane look editable when writing to it is meaningless.
--- 'modifiable' is off for the same reason, and `dp` (diff put) into a read-only buffer fails loudly
--- rather than silently discarding work.

local cmd = require('intellij-lsp.git.cmd')

local M = {}

--- Explains why a write into the revision pane cannot work, in place of `E21`.
---
--- Neovim's diff mode offers two symmetric transfers, but only one of them means anything here:
---
---   * `do` ("diff obtain") pulls the revision's version of a hunk into the working file. Against the
---     index that *is* "revert this hunk", which is the operation wanted almost every time.
---   * `dp` ("diff put") would write into a `git show` snapshot. There is nothing to write to -- the
---     buffer is a rendering of an object that already exists -- so it is off.
---
--- Left to itself that asymmetry surfaces as a bare `E21: Cannot make changes, 'modifiable' is off`
--- on a pane that looks exactly like the other one, which reads as the diff view being broken. The
--- same applies to `do` pressed *in* the revision pane, where the target is the read-only side.
---
--- Staging a single hunk -- the direction `dp` looks like it should serve -- is deliberately not
--- mapped to something approximate. It writes to the index rather than to either buffer, so it needs a
--- synthesized patch through `git apply --cached`; that is Phase 2 work and doing it badly corrupts
--- the index.
--- @param what string the key the user pressed
local function explain_readonly(what)
  vim.notify(
    ('IntelliJ git: `%s` would write to the %s pane, which is a read-only snapshot. '
      .. 'Use `do` in the working-tree pane to take the other side of a hunk; staging individual '
      .. 'hunks is not implemented yet.'):format(what, 'revision'),
    vim.log.levels.WARN
  )
end

--- Maps the diff-transfer keys in both panes so neither direction fails with a bare `E21`.
---
--- Buffer-local, so diff mode elsewhere (a `:diffsplit` of two ordinary files, where `dp` is perfectly
--- valid) keeps its normal behaviour.
--- @param work_buf integer the working-tree buffer
--- @param rev_buf integer the read-only revision buffer
local function map_transfer_keys(work_buf, rev_buf)
  -- Working pane: `do` is genuinely useful and left alone; only `dp` is intercepted.
  vim.keymap.set('n', 'dp', function() explain_readonly('dp') end, {
    buffer = work_buf,
    desc = 'IntelliJ git: diff put is unavailable (revision pane is read-only)',
  })

  -- Revision pane: both directions target the read-only buffer, so both are intercepted.
  for _, key in ipairs({ 'do', 'dp' }) do
    vim.keymap.set('n', key, function() explain_readonly(key) end, {
      buffer = rev_buf,
      desc = 'IntelliJ git: this pane is a read-only snapshot',
    })
  end
end

--- Window options that `style_panes` changes. Saved per window, so `unstyle_pane` can put the user's
--- own values back on a window the plugin did not create.
---
--- 'foldcolumn' is not here: `:diffthis` sets it and `:diffoff` restores it.
local PANE_OPTIONS = { 'winhighlight', 'fillchars', 'foldtext', 'winbar' }

--- The keys of IntelliJ's next and previous difference.
local NAV_KEYS = { ['<F7>'] = ']c', ['<S-F7>'] = '[c' }

--- The highlight remap of both panes.
---
--- The filler lines get a dim colour. The folds of unchanged lines get the diff separator colour.
--- The pane header gets its own group, because `WinBar` in most schemes does not match the editor.
local PANE_HL = 'DiffDelete:IntellijDiffFiller,Folded:IntellijDiffFold,'
  .. 'WinBar:IntellijDiffTitle,WinBarNC:IntellijDiffTitle'

--- The extra highlight remap of the old pane.
---
--- Neovim paints a line that only one side has as DiffAdd, on whichever side has it. In the old pane
--- that line is a deletion, which IntelliJ paints grey. The same applies to a deleted word, which
--- Neovim paints as DiffTextAdd.
local OLD_PANE_HL = 'DiffAdd:IntellijDiffDeleted,DiffTextAdd:IntellijDiffDeletedText'

--- The fill characters of the panes. Neovim's default `-` on a filler line reads as text, and
--- IntelliJ draws no text there. A fold line has no fill, so it reads as one separator bar.
local FILLCHARS = 'diff:╱,fold: '

--- @param base string
--- @param extra string
--- @return string
local function join_option(base, extra)
  if base == '' then return extra end
  return base .. ',' .. extra
end

--- Whether 'diffopt' takes an `inline:` item, which arrived in Neovim 0.12.
local HAS_INLINE_DIFFOPT = vim.fn.has('nvim-0.12') == 1

--- Switches the inline diff from characters to words, as IntelliJ highlights by words.
---
--- 'diffopt' is global. It changes only while the user has not set it, so a deliberate choice in
--- the user's config always wins.
---
--- Neovim 0.11 has no `inline:` item and rejects `inline:word` with E474. The error stopped the diff
--- view half-way through opening: the cursor stayed in the read-only pane, and `do` and `dp` were not
--- intercepted. 0.11 has nothing to switch to, as it always highlights from the first changed
--- character to the last, so there 'diffopt' stays as it is.
local function prefer_word_diff()
  if not HAS_INLINE_DIFFOPT then return end
  if vim.api.nvim_get_option_info2('diffopt', {}).was_set then return end
  vim.opt.diffopt:remove('inline:char')
  vim.opt.diffopt:append('inline:word')
end

--- The text of a fold of unchanged lines. Called by 'foldtext'.
--- @return string
function M.foldtext()
  local count = vim.v.foldend - vim.v.foldstart + 1
  return ('  ⋯ %d unchanged %s'):format(count, count == 1 and 'line' or 'lines')
end

--- The 'winbar' value of a pane header.
--- @param title { name: string, readonly?: boolean }
--- @return string
function M.winbar(title)
  -- `%` starts an item in 'winbar', so a path that holds one must escape it.
  local text = '%#IntellijDiffTitle# ' .. title.name:gsub('%%', '%%%%')
  if title.readonly then
    text = text .. ' %#IntellijDiffTitleMeta#(read-only)'
  end
  return text
end

--- @param win integer
--- @param remap string the 'winhighlight' entries to add
--- @param title { name: string, readonly?: boolean }|nil
local function style_pane(win, remap, title)
  if not vim.api.nvim_win_is_valid(win) then return end
  local opts = { win = win, scope = 'local' }

  -- Saved once. A re-render styles the same window again, and saving then would capture our own
  -- values as the user's.
  local saved = vim.w[win].intellij_diff_saved
  if not saved then
    saved = { options = {} }
    for _, name in ipairs(PANE_OPTIONS) do
      saved.options[name] = vim.api.nvim_get_option_value(name, opts)
    end

    -- The keys are buffer-local, and the working-tree buffer is the user's. A buffer-local mapping
    -- that the user made stays, and `unstyle_pane` removes only the keys mapped here.
    local buf = vim.api.nvim_win_get_buf(win)
    saved.keys = {}
    for key, rhs in pairs(NAV_KEYS) do
      -- `maparg` reads the current buffer, which is not always `buf`.
      local existing = vim.api.nvim_buf_call(buf, function()
        return vim.fn.maparg(key, 'n', false, true)
      end)
      if existing.buffer ~= 1 then
        vim.keymap.set('n', key, rhs,
          { buffer = buf, desc = 'IntelliJ git: go to the next or previous difference' })
        saved.keys[#saved.keys + 1] = key
      end
    end
    saved.keys_buf = buf
    vim.w[win].intellij_diff_saved = saved
  end

  local o = saved.options
  vim.api.nvim_set_option_value('winhighlight', join_option(o.winhighlight, remap), opts)
  -- A local 'fillchars' replaces the global value as a whole. The base is therefore the global value
  -- when the window has no local one, or `eob` and the rest fall back to Neovim's defaults.
  local fill = o.fillchars ~= '' and o.fillchars or vim.go.fillchars
  vim.api.nvim_set_option_value('fillchars', join_option(fill, FILLCHARS), opts)
  -- After `:diffthis`, which sets a fold column of 2. IntelliJ shows no fold column.
  vim.api.nvim_set_option_value('foldcolumn', '0', opts)
  vim.api.nvim_set_option_value('foldtext', "v:lua.require'intellij-lsp.git.diff'.foldtext()", opts)
  if title then
    vim.api.nvim_set_option_value('winbar', M.winbar(title), opts)
  end
end

--- Gives a two-pane diff the look of IntelliJ's diff viewer.
---
--- Safe to call again on the same windows, which the commit detail preview does on every step.
--- @param old_win integer the pane with the older revision, on the left
--- @param new_win integer the pane with the newer revision or the working tree, on the right
--- @param titles { old?: table, new?: table }|nil the pane headers, see `M.winbar`
function M.style_panes(old_win, new_win, titles)
  titles = titles or {}
  prefer_word_diff()
  style_pane(old_win, join_option(PANE_HL, OLD_PANE_HL), titles.old)
  style_pane(new_win, PANE_HL, titles.new)
end

--- Puts back the window options and the keys that `style_panes` changed. Does nothing on a window
--- it did not style.
--- @param win integer
function M.unstyle_pane(win)
  if not vim.api.nvim_win_is_valid(win) then return end
  local saved = vim.w[win].intellij_diff_saved
  if not saved then return end
  for name, value in pairs(saved.options) do
    vim.api.nvim_set_option_value(name, value, { win = win, scope = 'local' })
  end
  if saved.keys_buf and vim.api.nvim_buf_is_valid(saved.keys_buf) then
    for _, key in ipairs(saved.keys or {}) do
      pcall(vim.keymap.del, 'n', key, { buffer = saved.keys_buf })
    end
  end
  vim.w[win].intellij_diff_saved = nil
end

--- Path of `bufnr` relative to the repository root.
---
--- git needs a repo-relative path for `show <rev>:<path>`, and `--show-prefix` is the only correct way
--- to get one: subtracting the root prefix by hand breaks when the buffer is reached through a symlink
--- (on macOS, any file under /tmp) because the buffer name and the root resolve differently.
--- @param root string
--- @param bufnr integer
--- @return string|nil
function M.relative_path(root, bufnr)
  local name = vim.api.nvim_buf_get_name(bufnr)
  if name == '' then return nil end

  local res = cmd.run_sync({ 'ls-files', '--full-name', '--', name }, { cwd = vim.fs.dirname(name) })
  local rel = res.ok and vim.split(res.stdout, '\n', { trimempty = true })[1] or nil
  if rel and rel ~= '' then return rel end

  -- Not tracked (a new file): fall back to a prefix subtraction, which is correct for the common case
  -- of a file opened by a path already under the root.
  local normalized = vim.fs.normalize(name)
  if normalized:sub(1, #root + 1) == root .. '/' then
    return normalized:sub(#root + 2)
  end
  return nil
end

--- Opens a diff of the current file against `rev`.
---
--- `rev` is a git revision or the empty string for the index -- `git show :path` reads the staged
--- copy, which is what "diff against index" means and is not the same as HEAD once something is
--- staged.
--- @param rev string|nil defaults to the index
function M.open(rev)
  local bufnr = vim.api.nvim_get_current_buf()
  local origin_win = vim.api.nvim_get_current_win()
  local root = cmd.root()
  if not root then
    vim.notify('IntelliJ git: not inside a git repository.', vim.log.levels.WARN)
    return
  end

  local rel = M.relative_path(root, bufnr)
  if not rel then
    vim.notify('IntelliJ git: the current buffer has no file in this repository.', vim.log.levels.WARN)
    return
  end

  -- `:<path>` is the index; `<rev>:<path>` is a commit. The empty-string default keeps the common case
  -- ("what have I changed?") a bare `:IntellijGitDiff`.
  local spec = (rev and rev ~= '' and rev or '') .. ':' .. rel
  local label = (rev and rev ~= '' and rev or 'index')

  cmd.run({ 'show', spec }, { cwd = root }, function(res)
    if not res.ok then
      vim.notify(
        ('IntelliJ git: cannot read %s (%s)'):format(spec, cmd.error_message(res)),
        vim.log.levels.ERROR
      )
      return
    end

    -- Guard against the buffer having gone away while git ran.
    if not vim.api.nvim_buf_is_valid(bufnr) then return end

    -- The pane the diff belongs in is wherever the file is shown, not the window that is current now:
    -- the user may have moved on while git ran, and diffing this revision against whatever buffer is
    -- current would let a hunk transfer edit an unrelated file.
    local work_win = origin_win
    if not (vim.api.nvim_win_is_valid(work_win) and vim.api.nvim_win_get_buf(work_win) == bufnr) then
      work_win = vim.tbl_filter(function(w) return vim.api.nvim_win_get_buf(w) == bufnr end,
        vim.api.nvim_tabpage_list_wins(0))[1]
    end
    if not work_win then
      vim.notify('IntelliJ git: the file is no longer shown; diff not opened.', vim.log.levels.WARN)
      return
    end

    local lines = vim.split(res.stdout, '\n', { plain = true })
    -- git's output ends with a newline, which would otherwise show as a spurious trailing blank line
    -- and register as a difference against a file that has none.
    if lines[#lines] == '' then table.remove(lines) end

    local scratch = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_lines(scratch, 0, -1, false, lines)
    vim.bo[scratch].buftype = 'nofile'
    vim.bo[scratch].swapfile = false
    vim.bo[scratch].bufhidden = 'wipe'
    vim.bo[scratch].modifiable = false
    -- Syntax highlighting in the revision pane: copied from the working-tree buffer rather than
    -- re-detected, because detection runs on the *name*, and this buffer's name is a git spec. Applied
    -- without sourcing ftplugins -- see `session.set_scratch_filetype` for why that matters on Java.
    require('intellij-lsp.git.session').set_scratch_filetype(scratch, vim.bo[bufnr].filetype)
    vim.api.nvim_buf_set_name(scratch, ('intellij-git://%s/%s'):format(label, rel))

    -- Diff mode is entered in the working-tree pane first and the revision opens to its left -- older
    -- on the left, matching every other diff tool.
    vim.api.nvim_set_current_win(work_win)
    vim.cmd('diffthis')
    vim.cmd('leftabove vsplit')
    local win = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_buf(win, scratch)
    vim.cmd('diffthis')
    M.style_panes(win, work_win, {
      old = { name = ('%s · %s'):format(rev and rev ~= '' and rev or 'Index', rel), readonly = true },
      -- IntelliJ's own title for the working-tree side.
      new = { name = 'Your version' },
    })

    -- Leaves the cursor in the working-tree pane: that is the side the user can edit, and landing in
    -- a read-only pane makes the first keystroke fail for no visible reason.
    vim.cmd('wincmd p')

    -- `]c` / `[c` / `do` need nothing from us -- they are diff mode's own. Only the transfers that
    -- would target the read-only pane are intercepted, so they explain themselves instead of raising
    -- E21 on a pane that looks identical to the writable one.
    map_transfer_keys(bufnr, scratch)

    -- `:diffoff!` on wipe, so closing the revision pane does not leave the working-tree buffer stuck
    -- in diff mode with 'foldmethod=diff' and its window options rewritten.
    vim.api.nvim_create_autocmd({ 'BufWipeout', 'BufUnload' }, {
      buffer = scratch,
      once = true,
      desc = 'IntelliJ git: leave diff mode when the revision pane closes',
      callback = function()
        -- The working-tree window is the user's own, so it gets its highlights back too.
        M.unstyle_pane(work_win)
        for _, w in ipairs(vim.api.nvim_list_wins()) do
          if vim.api.nvim_win_get_buf(w) == bufnr then
            pcall(vim.api.nvim_win_call, w, function() vim.cmd('diffoff') end)
          end
        end
      end,
    })
  end)
end

--- Builds a read-only scratch buffer holding one revision of a file.
--- @param name string buffer name
--- @param lines string[]
--- @param filetype string
--- @return integer
local function revision_buf(name, lines, filetype)
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].buftype = 'nofile'
  vim.bo[buf].swapfile = false
  vim.bo[buf].bufhidden = 'wipe'
  vim.bo[buf].modifiable = false
  require('intellij-lsp.git.session').set_scratch_filetype(buf, filetype)
  -- A name collision would make the second `nvim_buf_set_name` fail and leave the pane unnamed, which
  -- matters because two panes here often show the same path at different revisions.
  pcall(vim.api.nvim_buf_set_name, buf, name)
  return buf
end

--- Filetype for a path, without needing a real file.
---
--- `filetype.match` on the name alone: the content is a scratch buffer, and running full detection
--- would need the buffer to exist first. Falls back to no filetype rather than guessing wrong.
--- @param path string
--- @return string
function M.filetype_for(path)
  return vim.filetype.match({ filename = path }) or ''
end

--- Reads a file at a revision. Missing is not an error: it is how added and deleted files look.
---
--- Exported because the commit detail view renders the same two sides live as you step through files,
--- and duplicating the "absent means empty side" rule is how the two would come to disagree about
--- added and deleted files.
--- @param root string
--- @param spec string `<rev>:<path>`
--- @param on_done fun(lines: string[]|nil)
function M.read_revision(root, spec, on_done)
  cmd.run({ 'show', spec }, { cwd = root }, function(res)
    if not res.ok then
      -- The file did not exist at that revision -- an addition or a deletion. An empty side is exactly
      -- right for the diff, so this is not reported as a failure.
      on_done(nil)
      return
    end
    local lines = vim.split(res.stdout, '\n', { plain = true })
    if lines[#lines] == '' then table.remove(lines) end
    on_done(lines)
  end)
end

--- Opens a two-pane diff of one file as changed by a single commit.
---
--- The side-by-side equivalent of `:IntellijGitDiff`, but for history: parent on the left, commit on
--- the right, both read-only because neither is a thing you can edit. `]c`, `[c` and the rest of
--- `:h diff` work as they do anywhere else.
---
--- Both `dp` and `do` are intercepted here, unlike in the working-tree diff where `do` is the useful
--- "revert this hunk". Neither pane is writable, so both would raise `E21` on panes that look
--- identical to the editable ones elsewhere in the plugin.
---
--- A merge commit is diffed against its *first* parent. `<hash>^!` would give the combined diff, which
--- has no single "before" side to put in a pane; first-parent is the conventional reading of "what did
--- this merge bring in".
--- @param root string
--- @param hash string
--- @param file table { path, origin?, code }
function M.open_commit_file(root, hash, file)
  local path = file.path
  -- A rename must read the *old* path on the parent side, or the left pane comes up empty and a pure
  -- move renders as a whole-file addition.
  local parent_path = file.origin or path
  local short = hash:sub(1, 7)

  M.read_revision(root, hash .. '^:' .. parent_path, function(before)
    M.read_revision(root, hash .. ':' .. path, function(after)
      if before == nil and after == nil then
        vim.notify(
          ('IntelliJ git: %s is not readable at %s (binary, or a merge resolution).')
            :format(path, short),
          vim.log.levels.WARN
        )
        return
      end

      local ft = M.filetype_for(path)
      -- An empty table, not nil: a deleted file's "after" side must be an empty pane so the diff shows
      -- every line as removed, rather than no pane at all.
      local lbuf = revision_buf(
        ('intellij-git://%s^/%s'):format(short, parent_path), before or {}, ft)
      local rbuf = revision_buf(('intellij-git://%s/%s'):format(short, path), after or {}, ft)

      -- Opened in a new tab so the diff does not fight the log and detail panels for space, and so
      -- `:tabclose` disposes of the whole thing in one keystroke.
      vim.cmd('tabnew')
      local rwin = vim.api.nvim_get_current_win()
      vim.api.nvim_win_set_buf(rwin, rbuf)
      vim.cmd('diffthis')

      vim.cmd('leftabove vsplit')
      local lwin = vim.api.nvim_get_current_win()
      vim.api.nvim_win_set_buf(lwin, lbuf)
      vim.cmd('diffthis')
      M.style_panes(lwin, rwin, {
        old = { name = ('%s^ · %s'):format(short, parent_path), readonly = true },
        new = { name = ('%s · %s'):format(short, path), readonly = true },
      })

      -- Cursor on the right: that is the commit itself, the thing being looked at. Left is context.
      vim.api.nvim_set_current_win(rwin)
      -- First hunk, so the view opens on the change rather than at line 1 of an unchanged preamble.
      pcall(function() vim.cmd('normal! gg]c') end)

      for _, buf in ipairs({ lbuf, rbuf }) do
        for _, key in ipairs({ 'do', 'dp' }) do
          vim.keymap.set('n', key, function()
            vim.notify(
              ('IntelliJ git: both panes are historical revisions of %s and cannot be edited. '
                .. 'Use :IntellijGitDiff on the working tree to change a file.'):format(path),
              vim.log.levels.WARN
            )
          end, { buffer = buf, desc = 'IntelliJ git: historical revisions are read-only' })
        end
        vim.keymap.set('n', 'q', '<Cmd>tabclose<CR>',
          { buffer = buf, nowait = true, desc = 'IntelliJ git: close the diff' })
      end
    end)
  end)
end

M._map_transfer_keys = map_transfer_keys

return M
