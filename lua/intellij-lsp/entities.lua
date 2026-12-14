--- Decoding the HTML entities in the markdown the server sends, which Neovim shows as written.
---
--- Hover text from the Java provider is Javadoc turned into markdown, and entities come through it
--- unconverted: IntelliJ puts ` &ndash; ` after every `@param` and `@throws` name, and passes on
--- whatever the Javadoc author wrote (`&mdash;`, `&eacute;`, `&#8212;`). A markdown renderer decodes
--- them. Neovim does not render the markdown in a hover; it conceals a few entities and shows the
--- rest raw (NVIMLSP-17).

local M = {}

--- The HTML 4 entities for non-ASCII characters, from Python's `html.entities.name2codepoint`.
--- The four for ASCII characters (`&quot;`, `&amp;`, `&lt;`, `&gt;`) are left out on purpose; see
--- `decode_ref`.
local NAMED = {
  nbsp = 0xA0, iexcl = 0xA1, cent = 0xA2, pound = 0xA3, curren = 0xA4, yen = 0xA5, brvbar = 0xA6,
  sect = 0xA7, uml = 0xA8, copy = 0xA9, ordf = 0xAA, laquo = 0xAB, ['not'] = 0xAC, shy = 0xAD,
  reg = 0xAE, macr = 0xAF, deg = 0xB0, plusmn = 0xB1, sup2 = 0xB2, sup3 = 0xB3, acute = 0xB4,
  micro = 0xB5, para = 0xB6, middot = 0xB7, cedil = 0xB8, sup1 = 0xB9, ordm = 0xBA, raquo = 0xBB,
  frac14 = 0xBC, frac12 = 0xBD, frac34 = 0xBE, iquest = 0xBF, Agrave = 0xC0, Aacute = 0xC1,
  Acirc = 0xC2, Atilde = 0xC3, Auml = 0xC4, Aring = 0xC5, AElig = 0xC6, Ccedil = 0xC7,
  Egrave = 0xC8, Eacute = 0xC9, Ecirc = 0xCA, Euml = 0xCB, Igrave = 0xCC, Iacute = 0xCD,
  Icirc = 0xCE, Iuml = 0xCF, ETH = 0xD0, Ntilde = 0xD1, Ograve = 0xD2, Oacute = 0xD3, Ocirc = 0xD4,
  Otilde = 0xD5, Ouml = 0xD6, times = 0xD7, Oslash = 0xD8, Ugrave = 0xD9, Uacute = 0xDA,
  Ucirc = 0xDB, Uuml = 0xDC, Yacute = 0xDD, THORN = 0xDE, szlig = 0xDF, agrave = 0xE0,
  aacute = 0xE1, acirc = 0xE2, atilde = 0xE3, auml = 0xE4, aring = 0xE5, aelig = 0xE6,
  ccedil = 0xE7, egrave = 0xE8, eacute = 0xE9, ecirc = 0xEA, euml = 0xEB, igrave = 0xEC,
  iacute = 0xED, icirc = 0xEE, iuml = 0xEF, eth = 0xF0, ntilde = 0xF1, ograve = 0xF2, oacute = 0xF3,
  ocirc = 0xF4, otilde = 0xF5, ouml = 0xF6, divide = 0xF7, oslash = 0xF8, ugrave = 0xF9,
  uacute = 0xFA, ucirc = 0xFB, uuml = 0xFC, yacute = 0xFD, thorn = 0xFE, yuml = 0xFF, OElig = 0x152,
  oelig = 0x153, Scaron = 0x160, scaron = 0x161, Yuml = 0x178, fnof = 0x192, circ = 0x2C6,
  tilde = 0x2DC, Alpha = 0x391, Beta = 0x392, Gamma = 0x393, Delta = 0x394, Epsilon = 0x395,
  Zeta = 0x396, Eta = 0x397, Theta = 0x398, Iota = 0x399, Kappa = 0x39A, Lambda = 0x39B, Mu = 0x39C,
  Nu = 0x39D, Xi = 0x39E, Omicron = 0x39F, Pi = 0x3A0, Rho = 0x3A1, Sigma = 0x3A3, Tau = 0x3A4,
  Upsilon = 0x3A5, Phi = 0x3A6, Chi = 0x3A7, Psi = 0x3A8, Omega = 0x3A9, alpha = 0x3B1,
  beta = 0x3B2, gamma = 0x3B3, delta = 0x3B4, epsilon = 0x3B5, zeta = 0x3B6, eta = 0x3B7,
  theta = 0x3B8, iota = 0x3B9, kappa = 0x3BA, lambda = 0x3BB, mu = 0x3BC, nu = 0x3BD, xi = 0x3BE,
  omicron = 0x3BF, pi = 0x3C0, rho = 0x3C1, sigmaf = 0x3C2, sigma = 0x3C3, tau = 0x3C4,
  upsilon = 0x3C5, phi = 0x3C6, chi = 0x3C7, psi = 0x3C8, omega = 0x3C9, thetasym = 0x3D1,
  upsih = 0x3D2, piv = 0x3D6, ensp = 0x2002, emsp = 0x2003, thinsp = 0x2009, zwnj = 0x200C,
  zwj = 0x200D, lrm = 0x200E, rlm = 0x200F, ndash = 0x2013, mdash = 0x2014, lsquo = 0x2018,
  rsquo = 0x2019, sbquo = 0x201A, ldquo = 0x201C, rdquo = 0x201D, bdquo = 0x201E, dagger = 0x2020,
  Dagger = 0x2021, bull = 0x2022, hellip = 0x2026, permil = 0x2030, prime = 0x2032, Prime = 0x2033,
  lsaquo = 0x2039, rsaquo = 0x203A, oline = 0x203E, frasl = 0x2044, euro = 0x20AC, image = 0x2111,
  weierp = 0x2118, real = 0x211C, trade = 0x2122, alefsym = 0x2135, larr = 0x2190, uarr = 0x2191,
  rarr = 0x2192, darr = 0x2193, harr = 0x2194, crarr = 0x21B5, lArr = 0x21D0, uArr = 0x21D1,
  rArr = 0x21D2, dArr = 0x21D3, hArr = 0x21D4, forall = 0x2200, part = 0x2202, exist = 0x2203,
  empty = 0x2205, nabla = 0x2207, isin = 0x2208, notin = 0x2209, ni = 0x220B, prod = 0x220F,
  sum = 0x2211, minus = 0x2212, lowast = 0x2217, radic = 0x221A, prop = 0x221D, infin = 0x221E,
  ang = 0x2220, ['and'] = 0x2227, ['or'] = 0x2228, cap = 0x2229, cup = 0x222A, int = 0x222B,
  there4 = 0x2234, sim = 0x223C, cong = 0x2245, asymp = 0x2248, ne = 0x2260, equiv = 0x2261,
  le = 0x2264, ge = 0x2265, sub = 0x2282, sup = 0x2283, nsub = 0x2284, sube = 0x2286, supe = 0x2287,
  oplus = 0x2295, otimes = 0x2297, perp = 0x22A5, sdot = 0x22C5, lceil = 0x2308, rceil = 0x2309,
  lfloor = 0x230A, rfloor = 0x230B, lang = 0x2329, rang = 0x232A, loz = 0x25CA, spades = 0x2660,
  clubs = 0x2663, hearts = 0x2665, diams = 0x2666,
}

--- The character for one reference without its `&` and `;` (`ndash`, `#8212`, `#x2014`), or nil to
--- leave it as written.
---
--- Only non-ASCII characters are decoded. An ASCII one could read as markdown once decoded
--- (`&#42;` as emphasis, `&#96;` as code), and Neovim already conceals the common ones (`&lt;`,
--- `&gt;`, `&amp;`, `&quot;`) itself. Not decoding them also means `&amp;ndash;` stays as written
--- rather than becoming a second entity. C1 controls and surrogates are not characters to show.
--- @param ref string
--- @return string?
local function decode_ref(ref)
  local cp
  if ref:sub(1, 1) ~= '#' then
    cp = NAMED[ref]
  elseif ref:match('^#[xX]%x+$') then
    cp = tonumber(ref:sub(3), 16)
  elseif ref:match('^#%d+$') then
    cp = tonumber(ref:sub(2))
  end
  if not cp or cp < 0xA0 or cp > 0x10FFFF or (cp >= 0xD800 and cp <= 0xDFFF) then return nil end
  return vim.fn.nr2char(cp, true)
end

--- @param text string
--- @return string
local function decode_refs(text)
  return (text:gsub('&(#?%w+);', decode_ref))
end

--- Decodes the references in one paragraph, leaving its code spans as they are.
---
--- A span opens at a run of backticks and closes at the next run of exactly as many; a run without
--- such a partner is plain text. Spans do not cross paragraphs, hence one paragraph at a time.
--- @param text string
--- @return string
local function decode_paragraph(text)
  local out, pos = {}, 1
  while true do
    local s, e = text:find('`+', pos)
    if not s then break end
    local close, from = nil, e + 1
    while true do
      local cs, ce = text:find('`+', from)
      if not cs then break end
      if ce - cs == e - s then
        close = ce
        break
      end
      from = ce + 1
    end
    out[#out + 1] = decode_refs(text:sub(pos, (close and s - 1) or e))
    if close then out[#out + 1] = text:sub(s, close) end
    pos = (close or e) + 1
  end
  out[#out + 1] = decode_refs(text:sub(pos))
  return table.concat(out)
end

--- Decodes the HTML entities in a markdown string's prose, as a CommonMark renderer would.
---
--- Fenced code blocks, indented code blocks and code spans are code, where an entity is literal
--- text, so they are kept as they are: `String literal = "&copy;";` in an indented KDoc example
--- stays as written. So are references this cannot name and ones for ASCII characters (see
--- `decode_ref`). A line indented 4 columns is code only where it continues no paragraph, as
--- `markdown.reflow` reads it.
--- @param markdown string
--- @return string
function M.decode_markdown(markdown)
  if not markdown:find('&', 1, true) then return markdown end
  local out, para = {}, {}
  local fence -- the backticks or tildes that opened the fenced code block the loop is in
  local function flush()
    if #para > 0 then
      out[#out + 1] = decode_paragraph(table.concat(para, '\n'))
      para = {}
    end
  end
  for _, line in ipairs(vim.split(markdown, '\n', { plain = true })) do
    if fence then
      out[#out + 1] = line
      -- Closed by a run of the same character, at least as long, with nothing after it.
      local close = line:match('^ ? ? ?(' .. fence:sub(1, 1) .. '+)%s*$')
      if close and #close >= #fence then fence = nil end
    else
      -- Up to three spaces of indent; four would make the line an indented code block or text.
      fence = line:match('^ ? ? ?(```+)') or line:match('^ ? ? ?(~~~+)')
      if fence or line:match('^%s*$') then
        flush()
        out[#out + 1] = line
      elseif #para == 0 and #(line:match('^[ \t]*'):gsub('\t', '    ')) >= 4 then
        out[#out + 1] = line -- an indented code block
      else
        para[#para + 1] = line
      end
    end
  end
  flush()
  return table.concat(out, '\n')
end

return M
