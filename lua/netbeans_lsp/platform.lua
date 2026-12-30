--- Operating-system and CPU architecture detection for managed downloads.

local M = {}

local SUPPORTED_OS = { mac = true, linux = true }
local SUPPORTED_ARCH = { aarch64 = true, x86_64 = true }

--- @param uname table|nil injectable result of `uv.os_uname()`
--- @return { os: string, arch: string, key: string, supported: boolean }
function M.detect(uname)
  uname = uname or vim.uv.os_uname()
  local sysname = tostring(uname.sysname or ''):lower()
  local machine = tostring(uname.machine or ''):lower()
  local os_name
  if sysname == 'darwin' then
    os_name = 'mac'
  elseif sysname == 'linux' then
    os_name = 'linux'
  else
    os_name = sysname
  end
  local arch
  if machine == 'arm64' or machine == 'aarch64' or machine == 'arm64e' then
    arch = 'aarch64'
  elseif machine == 'x86_64' or machine == 'amd64' then
    arch = 'x86_64'
  else
    arch = machine
  end
  return {
    os = os_name,
    arch = arch,
    key = os_name .. '-' .. arch,
    supported = SUPPORTED_OS[os_name] == true and SUPPORTED_ARCH[arch] == true,
  }
end

--- Map the detected platform to Adoptium API parameters.
--- @param info table|nil result of detect()
--- @return table|nil { os = 'mac'|'linux', arch = 'aarch64'|'x64' }
function M.adoptium_params(info)
  info = info or M.detect()
  if not info.supported then
    return nil
  end
  return {
    os = info.os,
    arch = info.arch == 'x86_64' and 'x64' or info.arch,
  }
end

--- @param bytes number
--- @return string
function M.human_bytes(bytes)
  bytes = tonumber(bytes) or 0
  if bytes >= 1024 * 1024 * 1024 then
    return ('%.2f GiB'):format(bytes / (1024 * 1024 * 1024))
  elseif bytes >= 1024 * 1024 then
    return ('%.1f MiB'):format(bytes / (1024 * 1024))
  elseif bytes >= 1024 then
    return ('%.1f KiB'):format(bytes / 1024)
  end
  return ('%d B'):format(bytes)
end

return M
