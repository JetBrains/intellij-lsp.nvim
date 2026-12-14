--- Laying out hover markdown for Neovim's float, where it is shown as written (NVIMLSP-27).
---
--- A markdown renderer joins the lines of a paragraph and shows a link as its text. Neovim does
--- neither: it shows the lines as the server sent them and conceals a link's brackets and
--- destination. With 'wrap' on, concealed text still takes its width on screen, so the text after a
--- link moves down by as many rows as the destination is long. The servers' links are long: the
--- Java provider points every `{@link}` at `command:jetbrains.navigateToLocation?<encoded JSON>`,
--- some 200 characters, the Kotlin provider at `jar:///.../x-sources.jar!/...#773,42`, and a
--- package link comes as `null`. Javadoc's own line breaks come through as soft breaks. Together,
--- "behaves as though it invokes print(String) and then println()." showed as four rows with
--- blank rows between them.
---
--- So a destination Neovim cannot open is dropped and its link text kept, the lines of a paragraph
--- are joined, and each paragraph is wrapped at word boundaries to the width the float can have.
--- Neovim 0.11 wraps a float's lines in the middle of a word ('linebreak' is off there), so joining
--- alone would have broken words instead. Code blocks, HTML blocks, headings, rules, tables and
--- blank lines are left as they are, and a hard break (two trailing spaces, or a backslash) stays a
--- line break.

local M = {}

--- Link destinations with these schemes stay: `gx` in the focused float opens them.
local OPENABLE = { http = true, https = true, file = true, mailto = true }

--- End of the code span that opens with the backtick run `text[s..e]`, or nil if the run has no
--- partner: a span closes at the next run of exactly as many backticks.
--- @param text string
--- @param s integer
--- @param e integer
--- @return integer?
local function code_span_end(text, s, e)
  local from = e + 1
  while true do
    local cs, ce = text:find('`+', from)
    if not cs then return nil end
    if ce - cs == e - s then return ce end
    from = ce + 1
  end
end

--- Position of the `]` that closes the link text opened by the `[` at `i`, or nil. Brackets nest,
--- as in `` [`toArray(T[])`] ``, and do not count inside code spans or when escaped.
--- @param text string
--- @param i integer
--- @return integer?
local function link_text_end(text, i)
  local depth, pos = 0, i
  while pos <= #text do
    local c = text:sub(pos, pos)
    if c == '`' then
      local s, e = text:find('`+', pos)
      pos = (code_span_end(text, s, e) or e) + 1
    else
      if c == '\\' then
        pos = pos + 1
      elseif c == '[' then
        depth = depth + 1
      elseif c == ']' then
        depth = depth - 1
        if depth == 0 then return pos end
      end
      pos = pos + 1
    end
  end
end

--- The `)` that closes the inline link destination opened by the `(` at `i`, and the destination,
--- or nil when what follows is not one: `(dest)` with balanced parentheses and no spaces, or
--- `(<dest>)`. A destination followed by a title is not recognised, so its link stays as written.
--- @param text string
--- @param i integer
--- @return integer?, string?
local function link_dest_end(text, i)
  if text:sub(i + 1, i + 1) == '<' then
    local close = text:find('>', i + 2, true)
    if close and text:sub(close + 1, close + 1) == ')' and not text:sub(i + 2, close - 1):find('<', 1, true) then
      return close + 1, text:sub(i + 2, close - 1)
    end
    return nil
  end
  local depth, pos = 0, i + 1
  while pos <= #text do
    local c = text:sub(pos, pos)
    if c:match('%s') then return nil end
    if c == '\\' then
      pos = pos + 1
    elseif c == '(' then
      depth = depth + 1
    elseif c == ')' then
      if depth == 0 then return pos, text:sub(i + 1, pos - 1) end
      depth = depth - 1
    end
    pos = pos + 1
  end
end

--- Replaces each inline link whose destination Neovim cannot open with its link text. Links to
--- `http`, `https`, `file` and `mailto` stay, and so do images and anything inside a code span.
--- @param text string one paragraph's text
--- @return string
function M.unlink(text)
  local out, pos, from = {}, 1, 1
  while true do
    local i = text:find('[%[`]', from)
    if not i then break end
    local before = i > 1 and text:sub(i - 1, i - 1) or ''
    if text:sub(i, i) == '`' then
      local s, e = text:find('`+', i)
      from = (code_span_end(text, s, e) or e) + 1
    elseif before == '\\' or before == '!' then
      from = i + 1
    else
      local close = link_text_end(text, i)
      local dest_end, dest
      if close and text:sub(close + 1, close + 1) == '(' then dest_end, dest = link_dest_end(text, close + 1) end
      local scheme = dest and dest:match('^(%a[%w+.-]*):')
      if dest_end and not (scheme and OPENABLE[scheme:lower()]) then
        out[#out + 1] = text:sub(pos, i - 1)
        out[#out + 1] = text:sub(i + 1, close - 1)
        pos, from = dest_end + 1, dest_end + 1
      else
        from = i + 1
      end
    end
  end
  out[#out + 1] = text:sub(pos)
  return table.concat(out)
end

--- The words of a paragraph's text, split at whitespace. A code span is never split, so its spaces
--- stay as they are; elsewhere a run of spaces becomes one, as a renderer shows it.
--- @param text string
--- @return string[]
local function words(text)
  local list, word, i = {}, {}, 1
  while i <= #text do
    local j = text:find('[%s`]', i) or (#text + 1)
    word[#word + 1] = text:sub(i, j - 1)
    if j > #text then break end
    if text:sub(j, j) == '`' then
      local s, e = text:find('`+', j)
      local close = code_span_end(text, s, e) or e
      word[#word + 1] = text:sub(j, close)
      i = close + 1
    else
      if #table.concat(word) > 0 then list[#list + 1] = table.concat(word) end
      word = {}
      i = j + 1
    end
  end
  if #table.concat(word) > 0 then list[#list + 1] = table.concat(word) end
  return list
end

--- Whether a word would start a block if a wrapped line began with it ("- x" a list item, "# x" a
--- heading, "> x" a quote, a fence, "<div" an HTML block), so the line must not break before it.
--- @param word string
--- @return boolean
local function starts_block(word)
  return word:match('^[-+*]$') ~= nil or word:match('^%d+[.)]$') ~= nil or word:match('^#+$') ~= nil
    or word:match('^[-=_*]+$') ~= nil or word:match('^>') ~= nil or word:match('^```') ~= nil
    or word:match('^~~~') ~= nil or word:match('^</?%a') ~= nil or word:match('^|') ~= nil
end

--- Wraps one paragraph line at word boundaries so that no row is wider than `width`, and appends
--- the rows to `out`. Widths count concealed markup as Neovim's float sizing does, so no row is
--- wrapped again on screen. A word wider than `width` gets a row of its own.
--- @param para { prefix: string, cont: string, text: string, hard: string? }
--- @param width integer
--- @param out string[]
local function wrap(para, width, out)
  local rows, row = {}, {}
  local used = vim.fn.strdisplaywidth(para.prefix)
  local cont_w = vim.fn.strdisplaywidth(para.cont)
  for _, w in ipairs(words(M.unlink(para.text))) do
    local ww = vim.fn.strdisplaywidth(w)
    -- A row never starts with a block marker: the word before it comes along, or, when it is the
    -- row's only word, the marker stays on that row although it is then too wide.
    if #row > 0 and used + 1 + ww > width and not (#row == 1 and starts_block(w)) then
      local carry = starts_block(w) and table.remove(row) or nil
      rows[#rows + 1] = row
      row = carry and { carry } or {}
      used = cont_w + (carry and vim.fn.strdisplaywidth(carry) or 0)
    end
    used = used + (#row > 0 and 1 or 0) + ww
    row[#row + 1] = w
  end
  rows[#rows + 1] = row
  for n, r in ipairs(rows) do
    out[#out + 1] = (n == 1 and para.prefix or para.cont) .. table.concat(r, ' ') .. (n == #rows and para.hard or '')
  end
end

--- Whether a line (without its indent) is a block of its own that nothing joins: an ATX heading, a
--- thematic break or setext underline, a table row, or a line that is one strong span, which is how
--- the Java provider writes a section header (`**Params:**`) on the line before its first entry.
--- @param body string
--- @return boolean
local function single_line_block(body)
  return body:match('^#+%s') ~= nil or body:match('^#+$') ~= nil
    or body:gsub('%s', ''):match('^%-%-%-+$') ~= nil or body:gsub('%s', ''):match('^%*%*%*+$') ~= nil
    or body:gsub('%s', ''):match('^___+$') ~= nil or body:match('^=+%s*$') ~= nil or body:match('^%-+%s*$') ~= nil
    or body:match('^|') ~= nil or body:match('^%*%*[^*]+%*%*%s*$') ~= nil
end

--- Whether a line is a table's delimiter row (`--- | :-:`, with or without outer pipes), which makes
--- the line before it the header row of a table.
--- @param body string|nil
--- @return boolean
local function delimiter_row(body)
  local s = (body or ''):gsub('%s', '')
  if not s:find('|', 1, true) then return false end
  s = s:gsub('^|', ''):gsub('|$', '')
  if s == '' then return false end
  for cell in (s .. '|'):gmatch('([^|]*)|') do
    if not cell:match('^:?%-+:?$') then return false end
  end
  return true
end

--- Joins the lines of each paragraph, drops link destinations Neovim cannot open, and wraps the
--- paragraphs at word boundaries to `width`.
---
--- Only prose is joined. Under a list item a block may start up to 4 columns past the item's text,
--- not just the margin: a fence or a nested list there stays a block of its own. A table's rows
--- stay lines of their own, outer pipes or not, from its header row (the line above a delimiter
--- row) to the next blank line.
--- @param markdown string
--- @param width integer the widest a row may be
--- @return string
function M.reflow(markdown, width)
  local out = {}
  local para -- the paragraph line being built
  local open = false -- in a paragraph, where an indented line continues it rather than being code
  local fence -- { chars, indent }: the backticks or tildes that opened the fenced code block the loop is in
  local html -- in an HTML block: true until a blank line, or the closing tag that ends it
  local item -- the column the text of the list item being continued starts at
  local table_rows = false -- in a table, whose rows stay as they are until a blank line
  local function flush()
    if para then wrap(para, width, out) end
    para = nil
  end
  local function close()
    flush()
    open = false
    table_rows = false
  end
  local lines = vim.split(markdown, '\n', { plain = true })
  for i, line in ipairs(lines) do
    local ws = line:match('^[ \t]*')
    local indent = #(ws:gsub('\t', '    '))
    local body = line:sub(#ws + 1)
    -- A line that continues nothing, left of the list item's text, has left the item.
    if not fence and not html and body ~= '' and not open and item and indent < item then item = nil end
    -- Whether a block can start on this line: under 4 columns past the margin, or past the text
    -- of the list item the line continues.
    local block = indent < 4 + (open and item or 0)
    if fence then
      out[#out + 1] = line
      -- Closed by a run of the same character, at least as long, with nothing after it, under 4
      -- columns further in than the fence that opened it.
      local lead, run = line:match('^([ \t]*)(' .. fence.chars:sub(1, 1) .. '+)%s*$')
      if run and #run >= #fence.chars and #(lead:gsub('\t', '    ')) < fence.indent + 4 then fence = nil end
    elseif html then
      out[#out + 1] = line
      if html == true and body == '' then
        html = nil
      elseif html ~= true and line:lower():find(html, 1, true) then
        html = nil
      end
    elseif body == '' then
      close()
      out[#out + 1] = line
    elseif indent >= 4 and not open then
      out[#out + 1] = line -- an indented code block
    elseif block and (body:match('^```+') or body:match('^~~~+')) then
      close()
      fence = { chars = body:match('^```+') or body:match('^~~~+'), indent = indent }
      out[#out + 1] = line
    elseif block and body:match('^<[%a/!?]') then
      close()
      out[#out + 1] = line
      local tag = (body:match('^<(%a+)') or ''):lower()
      if tag == 'pre' or tag == 'script' or tag == 'style' or tag == 'textarea' then
        if not body:lower():find('</' .. tag .. '>', 1, true) then html = '</' .. tag .. '>' end
      else
        html = true
      end
    elseif table_rows or (block and body:find('|', 1, true) and delimiter_row(lines[i + 1])) then
      if not table_rows then close() end
      table_rows = true
      out[#out + 1] = M.unlink(line)
    elseif block and single_line_block(body) then
      close()
      out[#out + 1] = M.unlink(line)
    else
      local hard = (body:match('  +$') and '  ') or (body:match('\\$') and '') or nil
      local text = body:gsub('%s+$', '')
      local marker = block and (body:match('^[-+*]%s+') or body:match('^%d+[.)]%s+') or body:match('^>%s?'))
      if marker then
        flush()
        local prefix = ws .. marker
        para = {
          prefix = prefix,
          cont = marker:sub(1, 1) == '>' and prefix or string.rep(' ', vim.fn.strdisplaywidth(prefix)),
          text = text:sub(#marker + 1),
        }
        if marker:sub(1, 1) ~= '>' then item = vim.fn.strdisplaywidth(prefix) end
      elseif para and not para.hard then
        para.text = para.text .. ' ' .. text
      else
        flush()
        para = { prefix = ws, cont = ws, text = text }
      end
      para.hard = hard
      open = true
    end
  end
  close()
  return table.concat(out, '\n')
end

return M
