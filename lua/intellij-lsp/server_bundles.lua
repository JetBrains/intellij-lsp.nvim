--- The published `intellij-server` bundles, one per platform.
---
--- JetBrains publishes one archive per OS and CPU architecture. The x86_64 archive carries no
--- architecture suffix; only the aarch64 one does. The extension names the OS: `.sit` for macOS,
--- `.tar.gz` for Linux, `.win.zip` for Windows. Both `.sit` and `.win.zip` are zip archives.
---
--- To move to a new server version, change `version`, replace every `sha256` value with the
--- content of the `.sha256` file that sits next to each archive on the CDN, and update `size` from
--- the `Content-Length` of each archive.

local M = {}

M.version = '271.4960.0'

M.url_template =
  'https://download.jetbrains.com/language-server/intellij-server/{version}/intellij-server-{version}{arch_suffix}.{ext}'

--- The archive extension per OS.
M.ext = { macos = 'sit', linux = 'tar.gz', windows = 'win.zip' }

--- The archive name suffix per architecture.
M.arch_suffix = { aarch64 = '-aarch64', x86_64 = '' }

--- The size of each archive in bytes, keyed by OS and then by architecture. Drives the progress
--- percentage; a wrong value only skews the percentage, the checksum still guards the content.
M.size = {
  macos = { aarch64 = 393245603, x86_64 = 395199316 },
  linux = { aarch64 = 401576421, x86_64 = 402597563 },
  windows = { aarch64 = 375885544, x86_64 = 396388378 },
}

--- The SHA-256 of each archive, lowercase hex, keyed by OS and then by architecture.
M.sha256 = {
  macos = {
    aarch64 = 'e1607ebb9666c52dcde756b5678ee6e30c6a1c03b9fc2ad38dec7225d2fab6bc',
    x86_64 = 'a75ae3db5d0ce4443c71cf6fcc7fa54ee0b20af17e052f6da19cb02cb11aa3df',
  },
  linux = {
    aarch64 = '18d7661963b7c73c1d21373ddd76f753a8df9a7b7ac24b0b087c140afab0c50b',
    x86_64 = '1560d35861071caaadbed172c6186f7c81c58c2abaf82c21b6e2e3da0ef21840',
  },
  windows = {
    aarch64 = '4d90dc575b3263e0fae0ef320fc8141c2ffd63b4cfcbc1471b763cffe4caaf83',
    x86_64 = '523e3e17272df40b86313a232d40c115442c9cfd2f1a5d22fadbb3001f246a1b',
  },
}

--- The bundle for one platform.
--- @param os 'macos'|'linux'|'windows'
--- @param arch 'aarch64'|'x86_64'
--- @return table|nil bundle {url, version, sha256, size}
--- @return string|nil error
function M.bundle(os, arch)
  local ext = M.ext[os]
  local suffix = M.arch_suffix[arch]
  local sha256 = M.sha256[os] and M.sha256[os][arch]
  if not ext or not suffix or not sha256 then
    return nil, ('no intellij-server bundle for %s/%s'):format(tostring(os), tostring(arch))
  end

  local url = M.url_template
    :gsub('{version}', M.version)
    :gsub('{arch_suffix}', suffix)
    :gsub('{ext}', ext)
  return { url = url, version = M.version, sha256 = sha256, size = M.size[os] and M.size[os][arch] }, nil
end

return M
