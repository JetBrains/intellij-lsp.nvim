--- LSP position -> byte column, on every supported Neovim.
---
--- Neovim had this as `vim.lsp.util._get_line_byte_from_position`, a private function that 0.13
--- removed in favour of `vim.pos.lsp`, which 0.11 does not have. Calling the private one crashed
--- `:IntellijLspCompilationErrors` and snippet edits on 0.13. `vim.str_byteindex` with the
--- `(s, encoding, index, strict_indexing)` signature is public and the same from 0.11 on, so this is
--- the old function's body over it.

local M = {}

--- The 0-based byte column of an LSP position in a loaded buffer.
---
--- Not strict: a `character` past the end of the line, which a server may send for a range that
--- ends at the line break, clamps to the line length instead of throwing.
--- @param bufnr integer
--- @param position { line: integer, character: integer } lsp.Position
--- @param encoding 'utf-8'|'utf-16'|'utf-32'
--- @return integer
function M.byte_col(bufnr, position, encoding)
  local col = position.character
  if col <= 0 then return col end
  local line = vim.api.nvim_buf_get_lines(bufnr, position.line, position.line + 1, false)[1] or ''
  return vim.str_byteindex(line, encoding, col, false)
end

return M
