--- Phase 2.2 checks: platform, manifest, download, installer, locks, commands.
--- Run with:
---   nvim --headless -u NONE --cmd 'set rtp^=.' -l tests/installer.lua

local failures = 0
local checks = 0

local function check(name, got, want)
  checks = checks + 1
  if got ~= want then
    failures = failures + 1
    io.stdout:write(('FAIL %s: got %s want %s\n'):format(name, vim.inspect(got), vim.inspect(want)))
  end
end

local function write_file(path, lines)
  vim.fn.mkdir(vim.fs.dirname(path), 'p')
  vim.fn.writefile(lines, path)
end

local tmp = vim.fn.tempname()
vim.fn.mkdir(tmp, 'p')
tmp = vim.uv.fs_realpath(tmp) or tmp
local fake_java_home = vim.fs.joinpath(tmp, 'fake-java-home')
write_file(vim.fs.joinpath(fake_java_home, 'release'), {
  'JAVA_VERSION="21.0.2"',
  'IMPLEMENTOR="TestVendor"',
})
write_file(vim.fs.joinpath(fake_java_home, 'bin', 'java'), { '#!/bin/sh', 'exit 0' })
vim.fn.setfperm(vim.fs.joinpath(fake_java_home, 'bin', 'java'), 'rwxr-xr-x')
vim.env.JAVA_HOME = fake_java_home
local this_file = vim.fs.normalize(vim.fn.fnamemodify(debug.getinfo(1, 'S').source:sub(2), ':p'))
local repo_root = vim.fs.dirname(vim.fs.dirname(this_file))

local saved_notify = vim.notify
local state = require('netbeans_lsp.state')
local plugin = require('netbeans_lsp')
local test_launcher = vim.fn.exepath('/bin/sh')
if test_launcher == '' then
  test_launcher = '/bin/sh'
end
require('netbeans_lsp.progress').setup({ progress = false })
plugin.setup({ launcher = test_launcher, progress = false })
vim.notify = function() end

-- Phase 2.2: platform, manifest, download, installer, locks, commands ---------

local platform = require('netbeans_lsp.platform')
local mac_arm = platform.detect({ sysname = 'Darwin', machine = 'arm64' })
check('platform detects macOS arm64', mac_arm.key, 'mac-aarch64')
check('platform macOS arm64 supported', mac_arm.supported, true)
local linux_x64 = platform.detect({ sysname = 'Linux', machine = 'x86_64' })
check('platform detects linux x86_64', linux_x64.key, 'linux-x86_64')
check('platform linux x86_64 supported', linux_x64.supported, true)
local linux_arm = platform.detect({ sysname = 'Linux', machine = 'aarch64' })
check('platform detects linux aarch64', linux_arm.arch, 'aarch64')
check('platform rejects unsupported OS', platform.detect({ sysname = 'Windows_NT', machine = 'x86_64' }).supported, false)
check('platform rejects unsupported arch', platform.detect({ sysname = 'Linux', machine = 'riscv64' }).supported, false)
check('adoptium mac arm64 params', platform.adoptium_params(mac_arm).arch, 'aarch64')
check('adoptium x86_64 maps to x64', platform.adoptium_params(linux_x64).arch, 'x64')
check('adoptium unsupported returns nil', platform.adoptium_params(platform.detect({ sysname = 'Windows_NT', machine = 'x86_64' })), nil)
check('human bytes MiB', platform.human_bytes(1572864), '1.5 MiB')
check('human bytes bytes', platform.human_bytes(512), '512 B')

local old_data_env = vim.env.XDG_DATA_HOME
local data_env_root = vim.fs.joinpath(tmp, 'xdg-data')
vim.env.XDG_DATA_HOME = data_env_root
local data_paths = state.ensure_data_dirs()
check('data dir honours XDG_DATA_HOME', vim.startswith(data_paths.root, data_env_root), true)
check('managed netbeans dir under data root', data_paths.netbeans, data_env_root .. '/nvim/netbeans-lsp.nvim/netbeans')
check('managed downloads dir created', vim.fn.isdirectory(data_paths.downloads), 1)
check('managed locks dir created', vim.fn.isdirectory(data_paths.locks), 1)
check('managed jdks dir created', vim.fn.isdirectory(data_paths.jdks), 1)
check('managed maven dir created', vim.fn.isdirectory(data_paths.maven), 1)

local manifest = require('netbeans_lsp.manifest')
check('manifest path under data root', manifest.path(), data_paths.manifest)
local manifest_data = manifest.empty()
manifest_data.netbeans.current = '32.0.1'
manifest_data.netbeans.installed['32.0.1'] = { launcher = '/fake/nbcode', version = '32.0.1' }
local saved_ok = manifest.save(manifest_data)
check('manifest saves', saved_ok, true)
local loaded_manifest = manifest.load()
check('manifest reloads current', loaded_manifest.netbeans.current, '32.0.1')
local current_entry, current_version = manifest.current_netbeans(loaded_manifest)
check('manifest resolves current entry', current_entry and current_entry.launcher, '/fake/nbcode')
check('manifest resolves current version', current_version, '32.0.1')
local mutated = manifest.mutate(function(d)
  d.netbeans.installed['32.0.0'] = { launcher = '/fake/old-nbcode' }
  d.netbeans.previous = '32.0.0'
end)
check('manifest mutate persists', mutated and manifest.load().netbeans.previous, '32.0.0')
write_file(manifest.path(), { '{ broken json' })
local broken_data, broken_err = manifest.load()
check('corrupt manifest returns empty data', broken_data and broken_data.netbeans.current, nil)
check('corrupt manifest reports error', type(broken_err), 'string')
manifest.mutate(function(d)
  d.netbeans.installed['32.0.1'] = { launcher = '/fake/nbcode' }
  d.netbeans.current = '32.0.1'
end)
check('corrupt manifest is backed up', vim.fn.filereadable(manifest.path() .. '.corrupt'), 1)

-- Manifest validation rejects invalid entries and unsafe version selectors
write_file(manifest.path(), {
  vim.json.encode({
    version = 1,
    netbeans = {
      current = 123,
      previous = '../evil',
      installed = {
        ['../evil'] = { launcher = '/x' },
        bad = 42,
        ['32.1.0'] = { launcher = 123 },
        ['32.2.0'] = { launcher = '/bin/true', path = 5, installed_at = 'bad' },
      },
    },
    jdks = 42,
    maven = { 'not', 'a', 'map' },
  }),
})
local sanitized = manifest.load()
check('manifest drops invalid current type', sanitized.netbeans.current, nil)
check('manifest drops invalid previous', sanitized.netbeans.previous, nil)
check('manifest drops traversal version entry', sanitized.netbeans.installed['../evil'], nil)
check('manifest drops numeric-key entry', sanitized.netbeans.installed.bad, nil)
check('manifest drops entry with non-string launcher', sanitized.netbeans.installed['32.1.0'], nil)
check('manifest keeps valid entry', sanitized.netbeans.installed['32.2.0'] and sanitized.netbeans.installed['32.2.0'].launcher, '/bin/true')
check('manifest sanitizes non-string path', sanitized.netbeans.installed['32.2.0'].path, nil)
check('manifest sanitizes non-number installed_at', sanitized.netbeans.installed['32.2.0'].installed_at, nil)
check('manifest sanitizes jdks shape', type(sanitized.jdks) == 'table' and next(sanitized.jdks), nil)
check('manifest sanitizes maven shape', type(sanitized.maven) == 'table' and next(sanitized.maven), nil)
check('manifest version validator accepts release', manifest.valid_version('32.0.1'), true)
check('manifest version validator accepts suffix', manifest.valid_version('32.0.1-rc1'), true)
check('manifest version validator rejects traversal', manifest.valid_version('../evil'), false)
check('manifest version validator rejects slash', manifest.valid_version('32/0'), false)
check('manifest version validator rejects dotdot', manifest.valid_version('..'), false)
check('manifest version validator rejects number', manifest.valid_version(32), false)
check('manifest version validator rejects empty', manifest.valid_version(''), false)
manifest.mutate(function(d)
  d.netbeans = { installed = {}, current = nil }
end)

-- Real I/O failures during manifest save preserve the old manifest
do
manifest.mutate(function(d)
  d.netbeans.installed['10.0.0'] = { launcher = '/old/nbcode' }
  d.netbeans.current = '10.0.0'
end)
local function read_manifest_raw()
  local fd = io.open(manifest.path(), 'r')
  local text = fd and fd:read('*a') or ''
  if fd then
    fd:close()
  end
  return text
end
local old_manifest_text = read_manifest_raw()
local next_manifest = {
  version = 1,
  netbeans = { installed = { ['11.0.0'] = { launcher = '/new/nbcode' } }, current = '11.0.0' },
}
manifest._fs = {
  fs_open = vim.uv.fs_open,
  fs_write = function()
    return nil, 'ENOSPC'
  end,
  fs_fsync = vim.uv.fs_fsync,
  fs_close = vim.uv.fs_close,
  fs_rename = vim.uv.fs_rename,
}
local write_failed, write_failed_err = manifest.save(next_manifest)
manifest._fs = nil
check('manifest write failure returns error', write_failed, nil)
check(
  'manifest write failure explains error',
  type(write_failed_err) == 'string' and write_failed_err:find('write', 1, true) ~= nil,
  true
)
check('manifest write failure preserves old file', read_manifest_raw(), old_manifest_text)
check('manifest write failure preserves old current', manifest.load().netbeans.current, '10.0.0')
check(
  'manifest write failure removes temp file',
  #vim.fn.globpath(data_paths.root, 'manifest.json.tmp-*', false, true),
  0
)
manifest._fs = {
  fs_open = vim.uv.fs_open,
  fs_write = vim.uv.fs_write,
  fs_fsync = vim.uv.fs_fsync,
  fs_close = function(fd)
    pcall(vim.uv.fs_close, fd)
    return nil, 'EIO'
  end,
  fs_rename = vim.uv.fs_rename,
}
local close_failed, close_failed_err = manifest.save(next_manifest)
manifest._fs = nil
check('manifest close failure returns error', close_failed, nil)
check(
  'manifest close failure explains error',
  type(close_failed_err) == 'string' and close_failed_err:find('close', 1, true) ~= nil,
  true
)
check('manifest close failure preserves old file', read_manifest_raw(), old_manifest_text)
check(
  'manifest close failure removes temp file',
  #vim.fn.globpath(data_paths.root, 'manifest.json.tmp-*', false, true),
  0
)
manifest._fs = {
  fs_open = vim.uv.fs_open,
  fs_write = vim.uv.fs_write,
  fs_fsync = function()
    return nil, 'EIO'
  end,
  fs_close = vim.uv.fs_close,
  fs_rename = vim.uv.fs_rename,
}
local sync_failed, sync_failed_err = manifest.save(next_manifest)
manifest._fs = nil
check('manifest fsync failure returns error', sync_failed, nil)
check(
  'manifest fsync failure explains error',
  type(sync_failed_err) == 'string' and sync_failed_err:find('sync', 1, true) ~= nil,
  true
)
check('manifest fsync failure preserves old file', read_manifest_raw(), old_manifest_text)
end

local download = require('netbeans_lsp.download')
local abc_path = vim.fs.joinpath(tmp, 'abc.txt')
do
  local fd = io.open(abc_path, 'w')
  fd:write('abc')
  fd:close()
end
local sha256_abc = 'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad'
local sha512_abc = 'ddaf35a193617abacc417349ae20413112e6fa4e89a97ea20a9eeee64b55d39a2192992a274fc1a836ba3c23a3feebbd454d4423643ce80e2a9ac94fa54ca49f'
check('sha256 verify succeeds', download.verify_checksum(abc_path, 'sha256', sha256_abc), true)
check('sha512 verify succeeds', download.verify_checksum(abc_path, 'sha512', sha512_abc .. '  abc.txt'), true)
local bad_verify, bad_verify_err = download.verify_checksum(abc_path, 'sha256', string.rep('0', 64))
check('checksum mismatch returns false', bad_verify, false)
check('checksum mismatch explains', type(bad_verify_err) == 'string' and bad_verify_err:find('mismatch', 1, true) ~= nil, true)
check('missing expected checksum rejected', download.verify_checksum(abc_path, 'sha256', nil), nil)
local bad_len, bad_len_err = download.verify_checksum(abc_path, 'sha256', string.rep('a', 10))
check('wrong-length expected checksum rejected', bad_len, nil)
check('wrong-length checksum explains', type(bad_len_err) == 'string' and bad_len_err:find('64', 1, true) ~= nil, true)

-- OpenSSL-only environment emits "SHA512(file)= digest" lines
local fake_bin = vim.fs.joinpath(tmp, 'fake-openssl-bin')
write_file(vim.fs.joinpath(fake_bin, 'openssl'), {
  '#!/bin/sh',
  'if [ "$2" = "-sha256" ]; then',
  '  echo "SHA256(file)= ' .. sha256_abc .. '"',
  'else',
  '  echo "SHA512(file)= ' .. sha512_abc .. '"',
  'fi',
})
vim.fn.setfperm(vim.fs.joinpath(fake_bin, 'openssl'), 'rwxr-xr-x')
local saved_path = vim.env.PATH
vim.env.PATH = fake_bin
check('openssl-only sha256 parses', download.compute_checksum(abc_path, 'sha256'), sha256_abc)
check('openssl-only sha512 parses', download.compute_checksum(abc_path, 'sha512'), sha512_abc)
check('openssl-only verify succeeds', download.verify_checksum(abc_path, 'sha512', sha512_abc), true)
vim.env.PATH = saved_path

-- Curl transport passes bounded stall options and forwarded opts
local fake_curl_bin = vim.fs.joinpath(tmp, 'fake-curl-bin')
local fake_curl_args_path = vim.fs.joinpath(tmp, 'fake-curl-args.txt')
write_file(vim.fs.joinpath(fake_curl_bin, 'curl'), {
  '#!/bin/sh',
  'printf "%s\\n" "$@" > "$FAKE_CURL_ARGS"',
  'echo "simulated curl failure" >&2',
  'exit 1',
})
vim.fn.setfperm(vim.fs.joinpath(fake_curl_bin, 'curl'), 'rwxr-xr-x')
vim.env.PATH = fake_curl_bin
vim.env.FAKE_CURL_ARGS = fake_curl_args_path
local curl_fail, curl_fail_err = download.download('https://example.test/x.vsix', vim.fs.joinpath(tmp, 'curl-args-dest'), {
  algorithm = 'sha512',
  checksum = string.rep('a', 128),
  no_head = true,
  stall_timeout = 5,
  retries = 0,
})
vim.env.PATH = saved_path
vim.env.FAKE_CURL_ARGS = nil
check('fake curl download fails', curl_fail, nil)
check(
  'fake curl failure propagated',
  type(curl_fail_err) == 'string' and curl_fail_err:find('curl failed', 1, true) ~= nil,
  true
)
local curl_args_text = table.concat(vim.fn.readfile(fake_curl_args_path), '\n')
check('curl args include no-progress-meter', curl_args_text:find('--no-progress-meter', 1, true) ~= nil, true)
check('curl args bound stall time', curl_args_text:find('--speed%-time\n5') ~= nil, true)
check('curl args set speed limit', curl_args_text:find('--speed%-limit\n1024') ~= nil, true)
check('curl args forward zero retries', curl_args_text:find('--retry\n0') ~= nil, true)

local dl_dest = vim.fs.joinpath(tmp, 'downloads-file', 'archive.bin')
local dl_events = {}
local transport_seen = {}
local dl_result, dl_err = download.download('https://example.test/abc.bin', dl_dest, {
  algorithm = 'sha256',
  checksum = sha256_abc,
  remote_size = function()
    return 3
  end,
  on_progress = function(info)
    dl_events[#dl_events + 1] = info
  end,
  transport = function(url, part_path, ctx)
    transport_seen[#transport_seen + 1] = { url = url, part = part_path, total = ctx.total }
    ctx.on_progress(2)
    local fd = io.open(part_path, 'w')
    fd:write('abc')
    fd:close()
    ctx.on_progress(3)
    return true
  end,
})
check('download succeeds', dl_err, nil)
check('download result path', dl_result and dl_result.path, dl_dest)
check('download not marked cached', dl_result and dl_result.cached, false)
check('download transport received total', transport_seen[1] and transport_seen[1].total, 3)
check('download progress reported bytes', dl_events[1] and dl_events[1].received, 2)
check('download progress computes percent', dl_events[1] and math.floor(dl_events[1].percent), 66)
check('download final progress is 100', dl_events[#dl_events] and math.floor(dl_events[#dl_events].percent), 100)
check('download part moved away', vim.fn.filereadable(dl_dest .. '.part'), 0)
local cached_dl, cached_err = download.download('https://example.test/abc.bin', dl_dest, {
  algorithm = 'sha256',
  checksum = sha256_abc,
  transport = function()
    return nil, 'transport must not run for cached archive'
  end,
})
check('verified cached download skips transport', cached_err, nil)
check('cached download marked cached', cached_dl and cached_dl.cached, true)

local mismatch_dest = vim.fs.joinpath(tmp, 'downloads-file', 'mismatch.bin')
local mismatch_result, mismatch_err = download.download('https://example.test/abd.bin', mismatch_dest, {
  algorithm = 'sha256',
  checksum = sha256_abc,
  no_head = true,
  transport = function(_, part_path)
    local fd = io.open(part_path, 'w')
    fd:write('abd')
    fd:close()
    return true
  end,
})
check('download rejects checksum mismatch', mismatch_result, nil)
check('checksum mismatch error mentions mismatch', type(mismatch_err) == 'string' and mismatch_err:find('mismatch', 1, true) ~= nil, true)
check('mismatched download left no dest', vim.fn.filereadable(mismatch_dest), 0)
check('mismatched download removed part', vim.fn.filereadable(mismatch_dest .. '.part'), 0)

local fetch_dest = vim.fs.joinpath(tmp, 'downloads-file', 'fetched.bin')
local fetch_urls = {}
local fetch_result, fetch_err = download.download('https://example.test/fetched.bin', fetch_dest, {
  algorithm = 'sha256',
  checksum_url = 'https://example.test/fetched.bin.sha256',
  no_head = true,
  http_text = function(url)
    fetch_urls[#fetch_urls + 1] = url
    return sha256_abc .. '  fetched.bin\n'
  end,
  transport = function(_, part_path)
    local fd = io.open(part_path, 'w')
    fd:write('abc')
    fd:close()
    return true
  end,
})
check('download fetches sidecar checksum', fetch_err, nil)
check('sidecar checksum URL requested', fetch_urls[1], 'https://example.test/fetched.bin.sha256')
check('sidecar checksum download succeeds', fetch_result and fetch_result.path, fetch_dest)

local fetch_fail_result, fetch_fail_err = download.download('https://example.test/fail.bin', fetch_dest .. '.fail', {
  checksum_url = 'https://example.test/fail.bin.sha512',
  http_text = function()
    return nil, 'network unavailable'
  end,
})
check('missing checksum blocks download', fetch_fail_result, nil)
check('checksum fetch error propagated', fetch_fail_err, 'network unavailable')

-- Per-attempt partials: quiescent partials are adopted, live-writer partials are not
do
local adopt_dest = vim.fs.joinpath(tmp, 'downloads-file', 'adopt.bin')
local adopt_candidate = adopt_dest .. '.part-999999-1'
write_file(adopt_candidate, {})
do
  local fd = io.open(adopt_candidate, 'wb')
  fd:write('a')
  fd:close()
end
write_file(adopt_candidate .. '.pid', { '999999' })
local adopt_seen_initial
local adopt_result, adopt_err = download.download('https://example.test/adopt.bin', adopt_dest, {
  algorithm = 'sha256',
  checksum = sha256_abc,
  no_head = true,
  transport = function(_, part_path)
    local fd = io.open(part_path, 'rb')
    adopt_seen_initial = fd and fd:read('*a') or nil
    if fd then
      fd:close()
    end
    local out = io.open(part_path, 'ab')
    out:write('bc')
    out:close()
    return true
  end,
})
check('quiescent partial adopted before download', adopt_seen_initial, 'a')
check('adopted partial completes checksum', adopt_err, nil)
check('adopted partial installs destination', adopt_result and adopt_result.path, adopt_dest)
check('adopted partial candidate moved away', vim.fn.filereadable(adopt_candidate), 0)
check('adopted partial pidfile removed', vim.fn.filereadable(adopt_candidate .. '.pid'), 0)

local live_dest = vim.fs.joinpath(tmp, 'downloads-file', 'live.bin')
local live_candidate = live_dest .. '.part-1-live'
write_file(live_candidate, { 'stale-piece' })
write_file(live_candidate .. '.pid', { tostring(vim.uv.os_getpid()) })
local live_seen_part_path
local live_seen_initial
local live_result, live_err = download.download('https://example.test/live.bin', live_dest, {
  algorithm = 'sha256',
  checksum = sha256_abc,
  no_head = true,
  transport = function(_, part_path)
    live_seen_part_path = part_path
    local fd = io.open(part_path, 'rb')
    live_seen_initial = fd and fd:read('*a') or nil
    if fd then
      fd:close()
    end
    local out = io.open(part_path, 'wb')
    out:write('abc')
    out:close()
    return true
  end,
})
check('live-writer partial not adopted', live_seen_initial, nil)
check('live-writer partial uses unique path', live_seen_part_path ~= live_candidate, true)
check('live-writer download succeeds', live_err, nil)
check('live-writer partial left untouched', vim.fn.filereadable(live_candidate), 1)
os.remove(live_candidate)
os.remove(live_candidate .. '.pid')

-- Cancel while HEAD is pending must not start the transfer
local head_callback
local head_transport_started = false
local head_done = false
local head_result, head_err
download.download_async('https://example.test/head.bin', vim.fs.joinpath(tmp, 'downloads-file', 'head.bin'), {
  algorithm = 'sha512',
  checksum = string.rep('a', 128),
  on_progress = function() end,
  remote_size_async = function(_, _, cb)
    head_callback = cb
  end,
  async_transport = function()
    head_transport_started = true
    return nil
  end,
}, function(result, err)
  head_done = true
  head_result = result
  head_err = err
end)
local head_registered = vim.wait(2000, function()
  return head_callback ~= nil
end, 20)
check('HEAD request pending registered', head_registered, true)
download.cancel()
if head_callback then
  head_callback(123)
end
local head_cancelled = vim.wait(2000, function()
  return head_done
end, 20)
check('cancel during HEAD finishes callback', head_cancelled, true)
check('cancel during HEAD prevents transfer', head_transport_started, false)
check('cancel during HEAD returns no result', head_result, nil)
check(
  'cancel during HEAD reports cancellation',
  type(head_err) == 'string' and head_err:find('cancel', 1, true) ~= nil,
  true
)
end

local function make_vsix_fixture(name, marker)
  local src = vim.fs.joinpath(tmp, 'vsix-src-' .. name)
  local bundle = vim.fs.joinpath(src, 'extension', 'nbcode')
  write_file(vim.fs.joinpath(bundle, 'bin', 'nbcode'), { '#!/bin/sh', 'exit 0' })
  write_file(vim.fs.joinpath(bundle, 'platform', 'modules', 'org-netbeans-modules-masterfs.jar'), { 'jar' })
  write_file(vim.fs.joinpath(bundle, 'java', 'modules', 'org-netbeans-modules-java-lsp-server.jar'), { 'jar' })
  write_file(vim.fs.joinpath(bundle, 'extra.txt'), { marker or 'extra' })
  local archive = vim.fs.joinpath(tmp, 'fixtures-' .. name, 'fake.vsix')
  vim.fn.mkdir(vim.fs.dirname(archive), 'p')
  local res = vim.system({ 'zip', '-qr', archive, 'extension' }, { cwd = src, text = true }):wait()
  return archive, res.code
end

local installer = require('netbeans_lsp.installer')
local fixture_archive, zip_code = make_vsix_fixture('nb')
check('fixture vsix archive created', zip_code, 0)
local fixture_checksum = download.compute_checksum(fixture_archive, 'sha512')
check('fixture vsix checksum computed', type(fixture_checksum) == 'string' and #fixture_checksum, 128)
local v2_archive, v2_zip_code = make_vsix_fixture('nb-restore', 'version-two')
check('second fixture vsix archive created', v2_zip_code, 0)
local v2_checksum = download.compute_checksum(v2_archive, 'sha512')

-- Version selectors and release-bound overrides ------------------------------
local custom_bound_cfg = {
  netbeans = {
    version = '32.0.1',
    url = 'https://example.test/custom.vsix',
    sha512 = string.rep('a', 128),
  },
}
local spec_other, spec_other_err = installer.spec_for_version('33.0.0', custom_bound_cfg)
check('other version spec resolves', spec_other_err, nil)
check(
  'custom URL not reused for another version',
  spec_other and spec_other.url:find('netbeans%-vscode%-ext/33%.0%.0/apache%-netbeans%-java%-33%.0%.0%.vsix$') ~= nil,
  true
)
check('custom checksum not reused for another version', spec_other and spec_other.sha512, nil)
check('other version archive filename', spec_other and spec_other.filename, 'apache-netbeans-java-33.0.0.vsix')
local spec_bound, spec_bound_err = installer.spec_for_version('32.0.1', custom_bound_cfg)
check('configured release spec resolves', spec_bound_err, nil)
check('configured release uses custom URL', spec_bound and spec_bound.url, 'https://example.test/custom.vsix')
check('configured release uses custom checksum', spec_bound and spec_bound.sha512, string.rep('a', 128))
local bad_spec, bad_spec_err = installer.spec_for_version('../evil', custom_bound_cfg)
check('spec rejects unsafe version', bad_spec, nil)
check('unsafe spec error mentions invalid', type(bad_spec_err) == 'string' and bad_spec_err:find('invalid', 1, true) ~= nil, true)
local unsafe_ensure, unsafe_ensure_err = installer.ensure_netbeans({ netbeans = { version = '../evil' } }, {
  transport = function()
    return nil, 'must not run'
  end,
})
check('ensure rejects unsafe version', unsafe_ensure, nil)
check('unsafe ensure error mentions invalid', type(unsafe_ensure_err) == 'string' and unsafe_ensure_err:find('invalid', 1, true) ~= nil, true)
local unsafe_install, unsafe_install_err = installer.install_from_archive(fixture_archive, '../evil', {})
check('install rejects unsafe version', unsafe_install, nil)
check('unsafe install error mentions invalid', type(unsafe_install_err) == 'string' and unsafe_install_err:find('invalid', 1, true) ~= nil, true)
local unsafe_update, unsafe_update_err = installer.update(custom_bound_cfg, { version = '../evil' })
check('update rejects unsafe version', unsafe_update, nil)
check('unsafe update error mentions invalid', type(unsafe_update_err) == 'string' and unsafe_update_err:find('invalid', 1, true) ~= nil, true)
local unsafe_repair, unsafe_repair_err = installer.repair(custom_bound_cfg, { version = '../evil' })
check('repair rejects unsafe version', unsafe_repair, nil)
check('unsafe repair error mentions invalid', type(unsafe_repair_err) == 'string' and unsafe_repair_err:find('invalid', 1, true) ~= nil, true)
check('unsafe version created no path', vim.fn.isdirectory(vim.fs.joinpath(data_paths.netbeans, '..', 'evil')), 0)

local extract_dir = vim.fs.joinpath(tmp, 'extract-dir')
local extract_ok, extract_err = download.extract_zip(fixture_archive, extract_dir, { pattern = 'extension/nbcode/*' })
check('zip extraction succeeds', extract_err, nil)
check('zip extraction contains launcher', vim.fn.filereadable(extract_dir .. '/extension/nbcode/bin/nbcode'), 1)
check('zip extraction skips unrelated files', vim.fn.filereadable(extract_dir .. '/other.txt'), 0)

-- Locks (advisory flock, real-process contention and crash recovery) ---------

local lock1, lock1_err = installer.acquire_lock('unit-test', { wait_timeout = 200 })
check('lock acquired', lock1_err, nil)
check('lock file created', lock1 and vim.fn.filereadable(lock1.path), 1)
local lock2, lock2_err = installer.acquire_lock('unit-test', { wait_timeout = 200 })
check('duplicate in-process lock rejected', lock2, nil)
check('duplicate lock explains', type(lock2_err) == 'string' and lock2_err:find('already held', 1, true) ~= nil, true)
installer.release_lock(lock1)
local relock, relock_err = installer.acquire_lock('unit-test', { wait_timeout = 200 })
check('released lock can be reacquired', relock_err, nil)
if relock then
  installer.release_lock(relock)
end
local with_err, with_lock_err = installer.with_lock('with-test', {}, function()
  error('boom inside lock')
end)
check('with_lock propagates errors', with_err, nil)
check('with_lock error mentions failure', type(with_lock_err) == 'string' and with_lock_err:find('boom', 1, true) ~= nil, true)
local after_error_lock, after_error_err = installer.acquire_lock('with-test', { wait_timeout = 200 })
check('with_lock released on error', after_error_err, nil)
if after_error_lock then
  installer.release_lock(after_error_lock)
end

local worker_script = vim.fs.joinpath(tmp, 'lock_worker.lua')
write_file(worker_script, {
  "local installer = require('netbeans_lsp.installer')",
  "local lock, err = installer.acquire_lock(os.getenv('NB_LOCK_NAME') or 'ipc-test', {",
  "  wait_timeout = tonumber(os.getenv('NB_LOCK_TIMEOUT') or '5000'),",
  '})',
  'if not lock then',
  "  vim.fn.writefile({ 'error:' .. tostring(err) }, os.getenv('NB_LOCK_RESULT'))",
  "  vim.cmd('cq!')",
  'else',
  "  vim.fn.writefile({ 'acquired' }, os.getenv('NB_LOCK_READY'))",
  "  local mode = os.getenv('NB_LOCK_MODE') or 'hold'",
  "  if mode == 'until_killed' then",
  '    vim.wait(60000)',
  '  else',
  "    local hold = tonumber(os.getenv('NB_LOCK_HOLD_MS') or '0')",
  '    if hold > 0 then',
  '      vim.wait(hold)',
  '    end',
  '    installer.release_lock(lock)',
  "    vim.fn.writefile({ 'released' }, os.getenv('NB_LOCK_RESULT'))",
  "    vim.cmd('qa!')",
  '  end',
  'end',
})

local function spawn_lock_worker(extra_env, on_exit)
  local env = vim.fn.environ()
  env.XDG_DATA_HOME = data_env_root
  env.XDG_CACHE_HOME = vim.fs.joinpath(tmp, 'lock-worker-cache')
  for key, value in pairs(extra_env) do
    env[key] = value
  end
  local cmd = {
    vim.v.progpath,
    '--headless',
    '-u',
    'NONE',
    '--cmd',
    'set rtp^=' .. repo_root,
    '-l',
    worker_script,
  }
  return vim.system(cmd, { text = true, env = env }, on_exit)
end

local parent_lock, parent_lock_err = installer.acquire_lock('ipc-test', { wait_timeout = 500 })
check('parent acquired IPC lock', parent_lock_err, nil)
local ready_wait = vim.fs.joinpath(tmp, 'ipc-ready-wait')
local result_wait = vim.fs.joinpath(tmp, 'ipc-result-wait')
local wait_done = false
local wait_result
spawn_lock_worker({
  NB_LOCK_NAME = 'ipc-test',
  NB_LOCK_MODE = 'wait',
  NB_LOCK_TIMEOUT = '5000',
  NB_LOCK_READY = ready_wait,
  NB_LOCK_RESULT = result_wait,
}, function(res)
  wait_result = res
  wait_done = true
end)
vim.wait(350, function()
  return wait_done or vim.fn.filereadable(ready_wait) == 1
end, 50)
check('contending process waits while lock held', vim.fn.filereadable(ready_wait), 0)
check('contending process still running', wait_done, false)
installer.release_lock(parent_lock)
local wait_finished = vim.wait(5000, function()
  return wait_done
end, 50)
check('contending process finishes after release', wait_finished, true)
check('contending process exit code', wait_result and wait_result.code, 0)
check('contending process acquired lock', vim.fn.filereadable(ready_wait), 1)
check(
  'contending process released lock',
  vim.fn.filereadable(result_wait) == 1 and table.concat(vim.fn.readfile(result_wait), ''):gsub('\n', ''),
  'released'
)

local ready_kill = vim.fs.joinpath(tmp, 'ipc-ready-kill')
local result_kill = vim.fs.joinpath(tmp, 'ipc-result-kill')
local kill_done = false
local kill_result
local kill_proc = spawn_lock_worker({
  NB_LOCK_NAME = 'ipc-kill',
  NB_LOCK_MODE = 'until_killed',
  NB_LOCK_TIMEOUT = '5000',
  NB_LOCK_READY = ready_kill,
  NB_LOCK_RESULT = result_kill,
}, function(res)
  kill_result = res
  kill_done = true
end)
local kill_ready = vim.wait(4000, function()
  return vim.fn.filereadable(ready_kill) == 1
end, 20)
check('interrupted worker acquired lock', kill_ready, true)
if kill_proc then
  pcall(function()
    kill_proc:kill(9)
  end)
end
local kill_finished = vim.wait(3000, function()
  return kill_done
end, 20)
check('interrupted worker exited', kill_finished, true)
local recover_started = vim.uv.now()
local recovered_lock, recovered_lock_err = installer.acquire_lock('ipc-kill', { wait_timeout = 1500 })
check('lock auto-released after process kill', recovered_lock_err, nil)
check('lock recovery is immediate', vim.uv.now() - recover_started < 1000, true)
if recovered_lock then
  installer.release_lock(recovered_lock)
end
local _ = kill_result

-- Installer fixtures and rollback -------------------------------------------

local saved_installer_notify = vim.notify
vim.notify = function() end
local install_v1, install_v1_err = installer.install_from_archive(fixture_archive, '2.2.0-test', {
  checksum = fixture_checksum,
})
check('install v1 succeeds', install_v1_err, nil)
check('install v1 launcher path', install_v1 and install_v1.launcher, data_paths.netbeans .. '/2.2.0-test/bin/nbcode')
check('install v1 launcher executable', install_v1 and vim.fn.executable(install_v1.launcher), 1)
check('install v1 bundle valid', install_v1 and installer.validate_bundle(install_v1.launcher) ~= nil, true)
local m_after_v1 = manifest.load()
check('manifest current after v1', m_after_v1.netbeans.current, '2.2.0-test')
local install_v1_again = installer.install_from_archive(fixture_archive, '2.2.0-test', {
  checksum = fixture_checksum,
})
check('existing installation reused', install_v1_again and install_v1_again.installed, false)

-- If the manifest commit fails after replacement, the previous bundle is restored
local original_manifest_save = manifest.save
manifest.save = function()
  return nil, 'simulated manifest failure'
end
local failed_commit, failed_commit_err = installer.install_from_archive(v2_archive, '2.2.0-test', {
  force = true,
  checksum = v2_checksum,
})
manifest.save = original_manifest_save
check('failed manifest commit returns error', failed_commit, nil)
check(
  'failed manifest commit reports cause',
  type(failed_commit_err) == 'string' and failed_commit_err:find('simulated', 1, true) ~= nil,
  true
)
check(
  'failed manifest commit restores previous bundle',
  table.concat(vim.fn.readfile(data_paths.netbeans .. '/2.2.0-test/extra.txt'), '\n'),
  'extra'
)
check(
  'failed manifest commit leaves valid launcher',
  vim.fn.executable(data_paths.netbeans .. '/2.2.0-test/bin/nbcode'),
  1
)
check('failed manifest commit leaves no backup', #vim.fn.globpath(data_paths.netbeans, '*.old-*', false, true), 0)

-- Real filesystem write failure during manifest commit also restores the backup
do
manifest._fs = {
  fs_open = vim.uv.fs_open,
  fs_write = function()
    return nil, 'ENOSPC'
  end,
  fs_fsync = vim.uv.fs_fsync,
  fs_close = vim.uv.fs_close,
  fs_rename = vim.uv.fs_rename,
}
local io_failed_install, io_failed_install_err = installer.install_from_archive(v2_archive, '2.2.0-test', {
  force = true,
  checksum = v2_checksum,
})
manifest._fs = nil
check('I/O manifest failure returns install error', io_failed_install, nil)
check(
  'I/O manifest failure explains write failure',
  type(io_failed_install_err) == 'string' and io_failed_install_err:find('write', 1, true) ~= nil,
  true
)
check(
  'I/O manifest failure restores previous bundle',
  table.concat(vim.fn.readfile(data_paths.netbeans .. '/2.2.0-test/extra.txt'), '\n'),
  'extra'
)
check(
  'I/O manifest failure leaves no backup',
  #vim.fn.globpath(data_paths.netbeans, '*.old-*', false, true),
  0
)
check('I/O manifest failure keeps current version', manifest.load().netbeans.current, '2.2.0-test')
end

local install_v2, install_v2_err = installer.install_from_archive(fixture_archive, '2.2.1-test', {
  checksum = fixture_checksum,
})
check('install v2 succeeds', install_v2_err, nil)
local m_after_v2 = manifest.load()
check('manifest current after v2', m_after_v2.netbeans.current, '2.2.1-test')
check('manifest previous after v2', m_after_v2.netbeans.previous, '2.2.0-test')
check('v1 directory kept for rollback', vim.fn.executable(data_paths.netbeans .. '/2.2.0-test/bin/nbcode'), 1)

-- A crash after moving the target aside leaves a `.old-*` backup; repair must
-- restore it offline instead of deleting it.
local target_v2 = data_paths.netbeans .. '/2.2.1-test'
local backup_v2 = target_v2 .. '.old-crash'
local crash_moved = vim.uv.fs_rename(target_v2, backup_v2)
check('simulated crash moved target aside', crash_moved, true)
local restored_repair, restored_repair_err = installer.repair({ netbeans = { version = '2.2.1-test' } }, {
  version = '2.2.1-test',
  transport = function()
    return nil, 'must restore backup without downloading'
  end,
  http_text = function()
    return nil, 'must not need network'
  end,
})
check('repair restores valid backup offline', restored_repair_err, nil)
check('restored backup marked repaired', restored_repair and restored_repair.repaired, true)
check('restored backup launcher exists', vim.fn.executable(target_v2 .. '/bin/nbcode'), 1)
check('restored backup content intact', table.concat(vim.fn.readfile(target_v2 .. '/extra.txt'), '\n'), 'extra')
check('old backup cleaned after recovery', vim.fn.isdirectory(backup_v2), 0)
local managed_found = installer.find_managed({ netbeans = { version = '2.2.1-test' } })
check('find_managed finds current version', managed_found and managed_found.version, '2.2.1-test')
check('find_managed marks managed', managed_found and managed_found.managed, true)
local explicit_found = installer.find_launcher({ launcher = test_launcher }, {})
check('find_launcher honours explicit launcher', explicit_found and explicit_found.source, 'setup({ launcher = ... })')
local bad_explicit, bad_explicit_err = installer.find_launcher({ launcher = '/definitely/missing/nbcode' }, {})
check('find_launcher rejects missing explicit launcher', bad_explicit, nil)
check('missing explicit launcher error', type(bad_explicit_err) == 'string' and bad_explicit_err:find('not found', 1, true) ~= nil, true)
local managed_launcher = installer.find_launcher({ netbeans = { version = '2.2.1-test' } }, {})
check('find_launcher falls back to managed', managed_launcher and managed_launcher.source, 'managed (2.2.1-test)')
local rollback_res, rollback_err = installer.rollback({}, {})
check('rollback succeeds', rollback_err, nil)
check('rollback version', rollback_res and rollback_res.version, '2.2.0-test')
check('rollback marked', rollback_res and rollback_res.rolled_back, true)
local m_after_rollback = manifest.load()
check('manifest current after rollback', m_after_rollback.netbeans.current, '2.2.0-test')
check('manifest previous after rollback', m_after_rollback.netbeans.previous, '2.2.1-test')

-- Offline ensure/update/repair using cached archives --------------------

local custom_cfg = {
  netbeans = {
    version = '2.2.2-test',
    url = 'https://example.test/fake.vsix',
    sha512 = fixture_checksum,
  },
}
local downloads_dir = state.ensure_data_dirs().downloads
local fixture_binary = io.open(fixture_archive, 'rb'):read('*a')
local function copy_transport(_, part_path)
  local fd = io.open(part_path, 'wb')
  fd:write(fixture_binary)
  fd:close()
  return true
end
-- ensure_netbeans with a prepared cached archive and injected transport
local cached_archive = downloads_dir .. '/fake.vsix'
local cache_fd = io.open(cached_archive, 'wb')
cache_fd:write(fixture_binary)
cache_fd:close()
local ensured, ensured_err = installer.ensure_netbeans(custom_cfg, {
  transport = copy_transport,
  total_size = #fixture_binary,
  no_head = true,
})
check('ensure_netbeans installs target version', ensured_err, nil)
check('ensure result version', ensured and ensured.version, '2.2.2-test')
check('ensure result source managed', ensured and ensured.source, 'managed (2.2.2-test)')
check('ensure recorded previous', manifest.load().netbeans.previous, '2.2.0-test')
local ensured_again, ensured_again_err = installer.ensure_netbeans(custom_cfg, {
  transport = function()
    return nil, 'should not download when installed'
  end,
})
check('ensure_netbeans reuses installed', ensured_again_err, nil)
check('ensure cached flag', ensured_again and ensured_again.cached, true)
check('ensure installed flag false', ensured_again and ensured_again.installed, false)

-- update to same version is a no-op
local update_same, update_same_err = installer.update(custom_cfg, {
  version = '2.2.2-test',
  transport = function()
    return nil, 'should not download for up-to-date version'
  end,
})
check('update same version succeeds', update_same_err, nil)
check('update same version up_to_date', update_same and update_same.up_to_date, true)

-- update to a new version via cached fixture archive
local update_cfg = {
  netbeans = {
    version = '2.2.3-test',
    url = 'https://example.test/fake.vsix',
    sha512 = fixture_checksum,
  },
}
local updated, updated_err = installer.update(update_cfg, {
  transport = copy_transport,
  total_size = #fixture_binary,
  no_head = true,
})
check('update installs new version', updated_err, nil)
check('update result updated', updated and updated.updated, true)
check('update result previous', updated and updated.previous, '2.2.2-test')
check('update changes manifest current', manifest.load().netbeans.current, '2.2.3-test')

-- break the current installation and repair from the cached verified archive
local broken_launcher = data_paths.netbeans .. '/2.2.3-test/bin/nbcode'
os.remove(broken_launcher)
local repaired, repaired_err = installer.repair(update_cfg, {
  version = '2.2.3-test',
  transport = function()
    return nil, 'should reuse cached archive for repair'
  end,
  http_text = function()
    return nil, 'should verify cached archive with pinned sha512'
  end,
})
check('repair succeeds from cached archive', repaired_err, nil)
check('repair marked repaired', repaired and repaired.repaired, true)
check('repair restores executable launcher', vim.fn.executable(broken_launcher), 1)
local healthy, healthy_err = installer.repair(update_cfg, { version = '2.2.3-test' })
check('repair healthy installation succeeds', healthy_err, nil)
check('healthy repair reports healthy', healthy and healthy.healthy, true)
check('healthy repair not marked repaired', healthy and healthy.repaired, false)

local status_info = installer.status(update_cfg)
check('status reports current', status_info.current, '2.2.3-test')
check('status lists installed versions', #status_info.installed >= 4, true)
check('status current valid', status_info.current_valid, true)
local ensured_missing, ensured_missing_err = installer.ensure_netbeans(
  { netbeans = { version = '9.9.9-missing', url = 'https://example.test/missing.vsix' } },
  {
    transport = function()
      return nil, 'offline test'
    end,
    http_text = function()
      return nil, 'offline checksum test'
    end,
  }
)
check('ensure missing version reports failure', ensured_missing, nil)
check('ensure missing version error mentions checksum', type(ensured_missing_err) == 'string' and ensured_missing_err:find('offline', 1, true) ~= nil, true)

-- Async background installation and cancellation ---------------------------
local cancel_cfg = {
  netbeans = {
    version = '2.2.4-cancel',
    url = 'https://example.test/cancel.vsix',
    sha512 = fixture_checksum,
  },
}
local async_started = false
local cancel_callback_called = false
local cancel_result
local cancel_error
local cancel_partial_path
installer.ensure_netbeans_async(cancel_cfg, {
  no_head = true,
  total_size = #fixture_binary,
  lock_timeout = 2000,
  async_transport = function(_, part_path, ctx, cb)
    async_started = true
    cancel_partial_path = part_path
    local fd = io.open(part_path, 'wb')
    fd:write(fixture_binary:sub(1, 100))
    fd:close()
    ctx.on_progress(100)
    return {
      kill = function()
        cb(nil, 'download cancelled')
      end,
    }
  end,
}, function(result, err)
  cancel_callback_called = true
  cancel_result = result
  cancel_error = err
end)
local async_start_ok = vim.wait(3000, function()
  return async_started
end, 20)
check('async install starts transport', async_start_ok, true)
check('async install reports active', installer.is_installing(), true)
check('async transport wrote partial', cancel_partial_path ~= nil and vim.fn.filereadable(cancel_partial_path) == 1, true)
installer.cancel()
local cancel_finished = vim.wait(3000, function()
  return cancel_callback_called
end, 20)
check('async cancel completes callback', cancel_finished, true)
check('async cancel returns no result', cancel_result, nil)
check(
  'async cancel error mentions cancel',
  type(cancel_error) == 'string' and cancel_error:find('cancel', 1, true) ~= nil,
  true
)
check(
  'async cancel preserves partial file',
  cancel_partial_path ~= nil and vim.fn.filereadable(cancel_partial_path) == 1,
  true
)
check('async cancel clears installing state', installer.is_installing(), false)
check(
  'async cancel does not install target',
  vim.fn.isdirectory(vim.fs.joinpath(data_paths.netbeans, '2.2.4-cancel')),
  0
)
local probe_lock, probe_lock_err = installer.acquire_lock('netbeans', { wait_timeout = 200 })
check('async cancel releases installation lock', probe_lock_err, nil)
if probe_lock then
  installer.release_lock(probe_lock)
end
if cancel_partial_path then
  os.remove(cancel_partial_path)
end

-- Async filesystem failure still completes, clears state, releases lock; retry works
do
local data_env_err = vim.fs.joinpath(tmp, 'xdg-data-async-error')
vim.env.XDG_DATA_HOME = data_env_err
local err_root = vim.fs.joinpath(data_env_err, 'nvim', 'netbeans-lsp.nvim')
vim.fn.mkdir(err_root, 'p')
write_file(vim.fs.joinpath(err_root, 'downloads'), { 'not a directory' })
local err_cfg = {
  netbeans = {
    version = '2.2.5-err',
    url = 'https://example.test/error.vsix',
    sha512 = fixture_checksum,
  },
}
local err_done = false
local err_result
local err_message
installer.ensure_netbeans_async(err_cfg, { no_head = true }, function(result, err)
  err_done = true
  err_result = result
  err_message = err
end)
local err_finished = vim.wait(3000, function()
  return err_done
end, 20)
check('async fs error completes callback', err_finished, true)
check('async fs error returns no result', err_result, nil)
check('async fs error reports message', type(err_message) == 'string' and #err_message > 0, true)
check('async fs error clears installing state', installer.is_installing(), false)
local err_lock, err_lock_msg = installer.acquire_lock('netbeans', { wait_timeout = 200 })
check('async fs error releases lock', err_lock_msg, nil)
if err_lock then
  installer.release_lock(err_lock)
end
os.remove(vim.fs.joinpath(err_root, 'downloads'))
vim.fn.mkdir(vim.fs.joinpath(err_root, 'downloads'), 'p')
local err_archive = vim.fs.joinpath(err_root, 'downloads', 'error.vsix')
local err_fd = io.open(err_archive, 'wb')
err_fd:write(fixture_binary)
err_fd:close()
local retry_done = false
local retry_result
local retry_error
installer.ensure_netbeans_async(err_cfg, { no_head = true }, function(result, err)
  retry_done = true
  retry_result = result
  retry_error = err
end)
local retry_finished = vim.wait(6000, function()
  return retry_done
end, 20)
check('async retry after path fix completes', retry_finished, true)
check('async retry after path fix succeeds', retry_result ~= nil, true)
check('async retry after path fix has no error', retry_error, nil)
check('async retry installed valid launcher', retry_result and vim.fn.executable(retry_result.launcher), 1)
vim.env.XDG_DATA_HOME = data_env_root
end

-- Commands wiring ------------------------------------------------------------

local commands = require('netbeans_lsp.commands')
check('NbInstall command exists', vim.fn.exists(':NbInstall'), 2)
check('NbUpdate command exists', vim.fn.exists(':NbUpdate'), 2)
check('NbStatus command exists', vim.fn.exists(':NbStatus'), 2)
check('NbRepair command exists', vim.fn.exists(':NbRepair'), 2)
check('NbRollback command exists', vim.fn.exists(':NbRollback'), 2)
check('NbCancel command exists', vim.fn.exists(':NbCancel'), 2)
local saved_update_fn = installer.update
local update_call
installer.update = function(_, opts)
  update_call = opts
  return { version = '9.9.9', up_to_date = true, launcher = '/tmp/nbcode' }, nil
end
local cmd_notes = {}
vim.notify = function(msg)
  cmd_notes[#cmd_notes + 1] = msg
end
vim.cmd('NbUpdate 9.9.9')
check('NbUpdate command passes version', update_call and update_call.version, '9.9.9')
check('NbUpdate command notifies result', #cmd_notes >= 1, true)

local original_refresh = plugin.refresh
local refresh_calls = 0
plugin.refresh = function()
  refresh_calls = refresh_calls + 1
  return plugin.config
end
local saved_get_clients = vim.lsp.get_clients
vim.lsp.get_clients = function(filter)
  if filter and filter.name == 'netbeans' then
    return { { id = 1, name = 'netbeans' } }
  end
  return {}
end
cmd_notes = {}
installer.update = function()
  return { version = '9.9.9', launcher = '/tmp/nbcode', updated = true }, nil
end
vim.cmd('NbUpdate 9.9.9')
check('NbUpdate refreshes plugin runtime', refresh_calls, 1)
check(
  'NbUpdate reports active server restart requirement',
  cmd_notes[1] ~= nil and cmd_notes[1]:find('Active NetBeans server keeps running', 1, true) ~= nil,
  true
)
cmd_notes = {}
local saved_rollback_fn = installer.rollback
installer.rollback = function()
  return { version = '9.9.8', launcher = '/tmp/nbcode', rolled_back = true }, nil
end
vim.cmd('NbRollback')
check('NbRollback refreshes plugin runtime', refresh_calls, 2)
check(
  'NbRollback reports active server restart requirement',
  cmd_notes[1] ~= nil and cmd_notes[1]:find('Active NetBeans server keeps running', 1, true) ~= nil,
  true
)
installer.rollback = saved_rollback_fn
vim.lsp.get_clients = saved_get_clients
plugin.refresh = original_refresh
installer.update = saved_update_fn

-- setup() auto-installs from a verified cached archive and avoids downloads --
local data_env2 = vim.fs.joinpath(tmp, 'xdg-data-setup')
local old_path = vim.env.PATH
local old_netbeans_env = vim.env.NETBEANS_LSP
vim.env.XDG_DATA_HOME = data_env2
vim.env.NETBEANS_LSP = nil
-- hide nbcode from PATH in case a real installation exists on this machine
vim.env.PATH = (vim.fs.dirname(vim.v.progpath) or '/usr/bin') .. ':/usr/bin:/bin:/usr/sbin:/sbin'
local setup_downloads = vim.fs.joinpath(data_env2, 'nvim', 'netbeans-lsp.nvim', 'downloads')
vim.fn.mkdir(setup_downloads, 'p')
local setup_archive = vim.fs.joinpath(setup_downloads, 'fake.vsix')
local setup_fd = io.open(setup_archive, 'wb')
setup_fd:write(fixture_binary)
setup_fd:close()
plugin.setup({
  profile = 'core',
  progress = false,
  netbeans = { url = 'https://example.test/fake.vsix', sha512 = fixture_checksum },
})
check('setup auto-install starts asynchronously', plugin.config.setup_pending, true)
check('setup auto-install pending has no error', plugin.config.setup_error, nil)
local setup_async_done = vim.wait(10000, function()
  return plugin.config ~= nil and not plugin.config.setup_pending
end, 50)
check('setup auto-install completes in background', setup_async_done, true)
check('setup auto-install clears setup error', plugin.config.setup_error, nil)
check('setup auto-install uses managed launcher', plugin.config.launcher_managed, true)
check('setup auto-install launcher source', plugin.config.launcher_source, 'managed (32.0.1)')
check(
  'setup auto-install launcher path',
  plugin.config.launcher,
  vim.fs.joinpath(data_env2, 'nvim', 'netbeans-lsp.nvim', 'netbeans', '32.0.1', 'bin', 'nbcode')
)
check('setup auto-install registers lsp config', vim.lsp.config['netbeans'] ~= nil, true)

-- :NbInstall after auto_install=false enables the runtime and clears setup_error
local data_env4 = vim.fs.joinpath(tmp, 'xdg-data-command-install')
vim.env.XDG_DATA_HOME = data_env4
vim.fn.mkdir(vim.fs.joinpath(data_env4, 'nvim', 'netbeans-lsp.nvim', 'downloads'), 'p')
local command_archive = vim.fs.joinpath(data_env4, 'nvim', 'netbeans-lsp.nvim', 'downloads', 'fake.vsix')
local command_fd = io.open(command_archive, 'wb')
command_fd:write(fixture_binary)
command_fd:close()
plugin.setup({
  profile = 'core',
  auto_install = false,
  progress = false,
  netbeans = { url = 'https://example.test/fake.vsix', sha512 = fixture_checksum },
})
check('setup auto_install=false leaves setup error', type(plugin.config.setup_error), 'string')
vim.cmd('NbInstall')
check('NbInstall clears setup_error after enabling', plugin.config.setup_error, nil)
check('NbInstall selects managed launcher', plugin.config.launcher_managed, true)
check(
  'NbInstall selects managed launcher path',
  plugin.config.launcher,
  vim.fs.joinpath(data_env4, 'nvim', 'netbeans-lsp.nvim', 'netbeans', '32.0.1', 'bin', 'nbcode')
)
check('NbInstall registers lsp config', vim.lsp.config['netbeans'] ~= nil, true)
vim.env.XDG_DATA_HOME = data_env2

-- Async setup generation handling and transfer hard-kill recovery ------------
local function run_setup_async_generation_tests()
  local fake_async_curl_dir = vim.fs.joinpath(tmp, 'fake-async-curl')
  write_file(vim.fs.joinpath(fake_async_curl_dir, 'curl'), {
    '#!/bin/sh',
    'log="${FAKE_CURL_LOG}"',
    'printf "%s\\n" "$*" >> "$log"',
    'head=0',
    'out=""',
    'prev=""',
    'for arg in "$@"; do',
    '  if [ "$prev" = "-o" ]; then out="$arg"; fi',
    '  case "$arg" in -I|-*I*|--head) head=1;; esac',
    '  prev="$arg"',
    'done',
    'if [ "$head" = "1" ]; then',
    '  printf "Content-Length: %s\\n" "${FAKE_CURL_LENGTH:-3}"',
    '  exit 0',
    'fi',
    'if [ -n "$FAKE_CURL_PIDFILE" ]; then printf "%s\\n" "$$" > "$FAKE_CURL_PIDFILE"; fi',
    'if [ -n "$out" ]; then printf "partial-data" > "$out"; fi',
    'if [ -n "$FAKE_CURL_SLEEP" ]; then sleep "$FAKE_CURL_SLEEP"; fi',
    'if [ -n "$FAKE_CURL_SOURCE" ]; then cp "$FAKE_CURL_SOURCE" "$out"; fi',
    'exit 0',
  })
  vim.fn.setfperm(vim.fs.joinpath(fake_async_curl_dir, 'curl'), 'rwxr-xr-x')
  local hidden_path = vim.env.PATH
  vim.env.PATH = fake_async_curl_dir .. ':' .. hidden_path
  vim.env.FAKE_CURL_LENGTH = tostring(#fixture_binary)
  vim.env.FAKE_CURL_SOURCE = fixture_archive
  vim.env.FAKE_CURL_PIDFILE = ''

  local function has_transfer_started(logfile)
    if vim.fn.filereadable(logfile) ~= 1 then
      return false
    end
    for _, line in ipairs(vim.fn.readfile(logfile)) do
      if line:find('%-o ', 1) then
        return true
      end
    end
    return false
  end
  local function count_transfers(logfile)
    if vim.fn.filereadable(logfile) ~= 1 then
      return 0
    end
    local count = 0
    for _, line in ipairs(vim.fn.readfile(logfile)) do
      if line:find('%-o ', 1) then
        count = count + 1
      end
    end
    return count
  end

  -- Older completion must not revert newer explicit setup
  local data_env_gen1 = vim.fs.joinpath(tmp, 'xdg-data-gen1')
  vim.env.XDG_DATA_HOME = data_env_gen1
  local log1 = vim.fs.joinpath(tmp, 'fake-gen1.log')
  vim.env.FAKE_CURL_LOG = log1
  vim.env.FAKE_CURL_SLEEP = '1.0'
  plugin.setup({
    profile = 'full',
    progress = false,
    netbeans = { url = 'https://example.test/slow.vsix', sha512 = fixture_checksum },
  })
  local transfer1 = vim.wait(4000, function()
    return has_transfer_started(log1)
  end, 20)
  check('slow background transfer started', transfer1, true)
  plugin.setup({ profile = 'core', launcher = test_launcher, progress = false })
  check('newer explicit setup applied immediately', plugin.config.profile, 'core')
  check('newer explicit setup keeps launcher', plugin.config.launcher, test_launcher)
  local install_finished = vim.wait(6000, function()
    return not installer.is_installing()
  end, 20)
  check('superseded background install still finishes', install_finished, true)
  vim.wait(100)
  check('older completion does not revert profile', plugin.config.profile, 'core')
  check('older completion does not replace explicit launcher', plugin.config.launcher_source, 'setup({ launcher = ... })')
  check('older completion keeps explicit launcher path', plugin.config.launcher, test_launcher)

  -- Repeat setup needing the same in-flight install refreshes only latest config
  local data_env_gen2 = vim.fs.joinpath(tmp, 'xdg-data-gen2')
  vim.env.XDG_DATA_HOME = data_env_gen2
  local log2 = vim.fs.joinpath(tmp, 'fake-gen2.log')
  vim.env.FAKE_CURL_LOG = log2
  vim.env.FAKE_CURL_SLEEP = '0.8'
  plugin.setup({
    profile = 'full',
    progress = false,
    netbeans = { url = 'https://example.test/slow.vsix', sha512 = fixture_checksum },
  })
  plugin.setup({
    profile = 'core',
    progress = false,
    netbeans = { url = 'https://example.test/slow.vsix', sha512 = fixture_checksum },
  })
  check('repeat pending setup stays pending', plugin.config.setup_pending, true)
  local repeat_done = vim.wait(7000, function()
    return plugin.config ~= nil and not plugin.config.setup_pending
  end, 20)
  check('repeat pending setup completes', repeat_done, true)
  check('repeat pending setup applies latest profile', plugin.config.profile, 'core')
  check('repeat pending setup selects managed launcher', plugin.config.launcher_managed, true)
  check(
    'repeat pending setup launcher path',
    plugin.config.launcher,
    vim.fs.joinpath(data_env_gen2, 'nvim', 'netbeans-lsp.nvim', 'netbeans', '32.0.1', 'bin', 'nbcode')
  )
  check('repeat pending setup used one transfer', count_transfers(log2), 1)

  -- Hard-kill during transfer kills the transfer process and allows recovery
  local data_env_kill = vim.fs.joinpath(tmp, 'xdg-data-kill')
  vim.env.XDG_DATA_HOME = data_env_kill
  local kill_log = vim.fs.joinpath(tmp, 'fake-kill.log')
  local kill_pidfile = vim.fs.joinpath(tmp, 'fake-kill.pid')
  local kill_worker = vim.fs.joinpath(tmp, 'transfer_kill_worker.lua')
  write_file(kill_worker, {
    "local installer = require('netbeans_lsp.installer')",
    'installer.ensure_netbeans_async({',
    "  netbeans = { version = '2.2.6-kill', url = 'https://example.test/kill.vsix', sha512 = os.getenv('NB_TEST_SHA512') },",
    '}, { no_head = true, lock_timeout = 5000 }, function() end)',
    'vim.wait(30000)',
  })
  local kill_env = vim.fn.environ()
  kill_env.XDG_DATA_HOME = data_env_kill
  kill_env.XDG_CACHE_HOME = vim.fs.joinpath(tmp, 'kill-cache')
  kill_env.PATH = fake_async_curl_dir .. ':' .. hidden_path
  kill_env.FAKE_CURL_LOG = kill_log
  kill_env.FAKE_CURL_PIDFILE = kill_pidfile
  kill_env.FAKE_CURL_SLEEP = '30'
  kill_env.FAKE_CURL_SOURCE = fixture_archive
  kill_env.NB_TEST_SHA512 = fixture_checksum
  local kill_worker_done = false
  local kill_worker_proc = vim.system({
    vim.v.progpath,
    '--headless',
    '-u',
    'NONE',
    '--cmd',
    'set rtp^=' .. repo_root,
    '-l',
    kill_worker,
  }, { text = true, env = kill_env }, function()
    kill_worker_done = true
  end)
  local curl_started = vim.wait(5000, function()
    return vim.fn.filereadable(kill_pidfile) == 1
  end, 20)
  check('killed-worker transfer started', curl_started, true)
  local curl_pid = tonumber(vim.trim(table.concat(vim.fn.readfile(kill_pidfile), '')))
  local function pid_running(pid)
    local rc = vim.uv.kill(pid, 0)
    return rc == 0 or rc == true
  end
  check('transfer child process is running', curl_pid ~= nil and pid_running(curl_pid), true)
  local blocked_lock, blocked_lock_err = installer.acquire_lock('netbeans', { wait_timeout = 100 })
  check('running transfer blocks installer lock', blocked_lock, nil)
  check(
    'blocked lock explains timeout',
    type(blocked_lock_err) == 'string' and blocked_lock_err:find('timed out', 1, true) ~= nil,
    true
  )
  if kill_worker_proc then
    pcall(function()
      kill_worker_proc:kill(9)
    end)
  end
  local worker_killed = vim.wait(3000, function()
    return kill_worker_done
  end, 20)
  check('killed Neovim exited', worker_killed, true)
  local transfer_dead = vim.wait(3000, function()
    return curl_pid ~= nil and not pid_running(curl_pid)
  end, 20)
  check('hard kill terminates transfer child process', transfer_dead, true)
  local kill_cfg = {
    netbeans = {
      version = '2.2.6-kill',
      url = 'https://example.test/kill.vsix',
      sha512 = fixture_checksum,
    },
  }
  local old_parts = vim.fn.globpath(vim.fs.joinpath(data_env_kill, 'nvim', 'netbeans-lsp.nvim', 'downloads'), '*.part-*', false, true)
  local orphan_parts = {}
  for _, path in ipairs(old_parts) do
    if not path:match('%.pid$') then
      orphan_parts[#orphan_parts + 1] = path
    end
  end
  check('hard-killed transfer left an orphan partial', #orphan_parts >= 1, true)
  local recovery_done = false
  local recovery_result
  local recovery_error
  local recovery_part_path
  installer.ensure_netbeans_async(kill_cfg, {
    no_head = true,
    async_transport = function(_, part_path, _, cb)
      recovery_part_path = part_path
      local fd = io.open(part_path, 'wb')
      fd:write(fixture_binary)
      fd:close()
      cb(true)
      return nil
    end,
  }, function(result, err)
    recovery_done = true
    recovery_result = result
    recovery_error = err
  end)
  local recovery_finished = vim.wait(6000, function()
    return recovery_done
  end, 20)
  check('recovery after hard kill completes', recovery_finished, true)
  check('recovery after hard kill succeeds', recovery_result ~= nil, true)
  check('recovery after hard kill has no error', recovery_error, nil)
  check(
    'recovery after hard kill installs valid launcher',
    recovery_result and vim.fn.executable(recovery_result.launcher),
    1
  )
  check('recovery used a partial path', recovery_part_path ~= nil, true)
  check('recovery can download again', vim.fn.isdirectory(data_env_kill .. '/nvim/netbeans-lsp.nvim/netbeans/2.2.6-kill'), 1)

  vim.env.FAKE_CURL_LOG = nil
  vim.env.FAKE_CURL_LENGTH = nil
  vim.env.FAKE_CURL_SOURCE = nil
  vim.env.FAKE_CURL_PIDFILE = nil
  vim.env.FAKE_CURL_SLEEP = nil
  vim.env.NB_TEST_SHA512 = nil
  vim.env.PATH = hidden_path
  vim.env.XDG_DATA_HOME = data_env2
end
run_setup_async_generation_tests()

-- Broken manifest selection reconciliation and delayed-termination ownership --
local function run_broken_selection_and_delayed_cancel_tests()
  local hidden_path = vim.env.PATH
  local function pid_running(pid)
    local rc = vim.uv.kill(pid, 0)
    return rc == 0 or rc == true
  end

  -- Broken manifest current (missing 33.0.0) with valid pinned 32.0.1 bundle
  local data_env_broken = vim.fs.joinpath(tmp, 'xdg-data-broken')
  vim.env.XDG_DATA_HOME = data_env_broken
  state.ensure_data_dirs()
  local installed_pinned, installed_pinned_err = installer.install_from_archive(fixture_archive, '32.0.1', {
    checksum = fixture_checksum,
  })
  check('pinned 32.0.1 installed for selection test', installed_pinned_err, nil)
  local missing_33_dir = vim.fs.joinpath(tmp, 'missing-33')
  manifest.mutate(function(d)
    d.netbeans.installed['33.0.0'] = {
      version = '33.0.0',
      path = missing_33_dir,
      launcher = vim.fs.joinpath(missing_33_dir, 'bin', 'nbcode'),
      bundle_root = missing_33_dir,
    }
    d.netbeans.current = '33.0.0'
    d.netbeans.previous = '32.0.1'
  end)
  plugin.setup({
    profile = 'core',
    progress = false,
    netbeans = { version = '32.0.1' },
  })
  local broken_done = vim.wait(6000, function()
    return plugin.config ~= nil and not plugin.config.setup_pending
  end, 20)
  check('broken selection setup finishes without loop', broken_done, true)
  check('broken selection setup has no error', plugin.config and plugin.config.setup_error, nil)
  check(
    'broken selection resolves pinned launcher',
    plugin.config and plugin.config.launcher,
    vim.fs.joinpath(data_env_broken, 'nvim', 'netbeans-lsp.nvim', 'netbeans', '32.0.1', 'bin', 'nbcode')
  )
  check('broken selection reconciled in manifest', manifest.load().netbeans.current, '32.0.1')
  check('broken selection setup not pending', plugin.config and plugin.config.setup_pending, nil)
  check('reconciled previous not equal to current', manifest.load().netbeans.previous, nil)
  local no_rollback, no_rollback_err = installer.rollback({}, {})
  check('rollback unavailable when previous equals current', no_rollback, nil)
  check(
    'rollback error explains no previous',
    type(no_rollback_err) == 'string' and no_rollback_err:find('no previous', 1, true) ~= nil,
    true
  )

  -- Reconciliation persistence failures surface the real write error
  local function reset_broken_selection()
    manifest.mutate(function(d)
      d.netbeans.installed['33.0.0'] = {
        version = '33.0.0',
        path = missing_33_dir,
        launcher = vim.fs.joinpath(missing_33_dir, 'bin', 'nbcode'),
        bundle_root = missing_33_dir,
      }
      d.netbeans.current = '33.0.0'
      d.netbeans.previous = '32.0.1'
    end)
  end
  local broken_cfg = { netbeans = { version = '32.0.1' } }
  reset_broken_selection()
  manifest._fs = {
    fs_open = vim.uv.fs_open,
    fs_write = function()
      return nil, 'ENOSPC'
    end,
    fs_fsync = vim.uv.fs_fsync,
    fs_close = vim.uv.fs_close,
    fs_rename = vim.uv.fs_rename,
  }
  local sync_reconcile, sync_reconcile_err = installer.ensure_netbeans(broken_cfg, {})
  manifest._fs = nil
  check('sync reconcile write failure returns no result', sync_reconcile, nil)
  check(
    'sync reconcile write failure returns save error',
    type(sync_reconcile_err) == 'string' and sync_reconcile_err:find('write', 1, true) ~= nil,
    true
  )
  check('sync reconcile failure leaves manifest unchanged', manifest.load().netbeans.current, '33.0.0')

  reset_broken_selection()
  manifest._fs = {
    fs_open = vim.uv.fs_open,
    fs_write = function()
      return nil, 'ENOSPC'
    end,
    fs_fsync = vim.uv.fs_fsync,
    fs_close = vim.uv.fs_close,
    fs_rename = vim.uv.fs_rename,
  }
  local async_reconcile_done = false
  local async_reconcile_result
  local async_reconcile_err
  installer.ensure_netbeans_async(broken_cfg, {}, function(result, err)
    async_reconcile_done = true
    async_reconcile_result = result
    async_reconcile_err = err
  end)
  local async_reconcile_finished = vim.wait(4000, function()
    return async_reconcile_done
  end, 20)
  manifest._fs = nil
  check('async reconcile write failure completes', async_reconcile_finished, true)
  check('async reconcile write failure returns no result', async_reconcile_result, nil)
  check(
    'async reconcile write failure returns save error',
    type(async_reconcile_err) == 'string' and async_reconcile_err:find('write', 1, true) ~= nil,
    true
  )
  check('async reconcile failure leaves manifest unchanged', manifest.load().netbeans.current, '33.0.0')
  local async_reconcile_lock, async_reconcile_lock_err = installer.acquire_lock('netbeans', { wait_timeout = 200 })
  check('async reconcile failure releases lock', async_reconcile_lock_err, nil)
  if async_reconcile_lock then
    installer.release_lock(async_reconcile_lock)
  end

  -- setup through the failing reconciliation reports the actual save error
  reset_broken_selection()
  manifest._fs = {
    fs_open = vim.uv.fs_open,
    fs_write = function()
      return nil, 'ENOSPC'
    end,
    fs_fsync = vim.uv.fs_fsync,
    fs_close = vim.uv.fs_close,
    fs_rename = vim.uv.fs_rename,
  }
  plugin.setup({
    profile = 'core',
    progress = false,
    netbeans = { version = '32.0.1' },
  })
  local setup_reconcile_done = vim.wait(5000, function()
    return plugin.config ~= nil and not plugin.config.setup_pending
  end, 20)
  manifest._fs = nil
  check('setup reconcile write failure settles', setup_reconcile_done, true)
  check(
    'setup reconcile write failure reports save error',
    plugin.config
      and plugin.config.setup_error
      and plugin.config.setup_error:find('write', 1, true) ~= nil,
    true
  )

  -- Delayed child termination: cancellation removes ownership only after exit
  local delayed_curl_dir = vim.fs.joinpath(tmp, 'fake-delayed-curl')
  write_file(vim.fs.joinpath(delayed_curl_dir, 'curl'), {
    '#!/bin/sh',
    'log="${FAKE_CURL_LOG}"',
    'printf "%s\\n" "$*" >> "$log"',
    'head=0',
    'out=""',
    'prev=""',
    'for arg in "$@"; do',
    '  if [ "$prev" = "-o" ]; then out="$arg"; fi',
    '  case "$arg" in -I|-*I*|--head) head=1;; esac',
    '  prev="$arg"',
    'done',
    'if [ "$head" = "1" ]; then',
    '  printf "Content-Length: %s\\n" "${FAKE_CURL_LENGTH:-3}"',
    '  exit 0',
    'fi',
    'if [ -n "$FAKE_CURL_SLOW_TERM" ]; then',
    '  printf "test" > "$out"',
    '  trap \'sleep 1; printf "old-writer" >> "$out"; exit 0\' TERM INT',
    '  sleep 30 &',
    '  wait $!',
    '  exit 0',
    'fi',
    'if [ -n "$out" ]; then printf "partial-data" > "$out"; fi',
    'if [ -n "$FAKE_CURL_SOURCE" ]; then cp "$FAKE_CURL_SOURCE" "$out"; fi',
    'exit 0',
  })
  vim.fn.setfperm(vim.fs.joinpath(delayed_curl_dir, 'curl'), 'rwxr-xr-x')
  local data_env_delayed = vim.fs.joinpath(tmp, 'xdg-data-delayed')
  local old_delayed_data = vim.env.XDG_DATA_HOME
  vim.env.XDG_DATA_HOME = data_env_delayed
  state.ensure_data_dirs()
  local downloads_delayed = vim.fs.joinpath(data_env_delayed, 'nvim', 'netbeans-lsp.nvim', 'downloads')
  local trigger = vim.fs.joinpath(tmp, 'delayed-cancel-trigger')
  local ack = vim.fs.joinpath(tmp, 'delayed-cancel-ack')
  local delayed_worker = vim.fs.joinpath(tmp, 'delayed_cancel_worker.lua')
  write_file(delayed_worker, {
    "local installer = require('netbeans_lsp.installer')",
    "local trigger = os.getenv('NB_TEST_CANCEL_TRIGGER')",
    "local ack = os.getenv('NB_TEST_CANCEL_ACK')",
    'installer.ensure_netbeans_async({',
    "  netbeans = { version = '2.2.7-slowterm', url = 'https://example.test/slowterm.vsix', sha512 = os.getenv('NB_TEST_SHA') },",
    '}, { no_head = true, lock_timeout = 5000 }, function() end)',
    'local function poll()',
    '  if vim.fn.filereadable(trigger) == 1 then',
    '    installer.cancel()',
    "    vim.fn.writefile({ 'cancelled' }, ack)",
    '  else',
    '    vim.defer_fn(poll, 50)',
    '  end',
    'end',
    'poll()',
    'vim.wait(30000)',
  })
  local delayed_env = vim.fn.environ()
  delayed_env.XDG_DATA_HOME = data_env_delayed
  delayed_env.XDG_CACHE_HOME = vim.fs.joinpath(tmp, 'delayed-cache')
  delayed_env.PATH = delayed_curl_dir .. ':' .. hidden_path
  delayed_env.FAKE_CURL_LOG = vim.fs.joinpath(tmp, 'delayed-curl.log')
  delayed_env.FAKE_CURL_SLOW_TERM = '1'
  delayed_env.FAKE_CURL_SOURCE = fixture_archive
  delayed_env.NB_TEST_SHA = fixture_checksum
  delayed_env.NB_TEST_CANCEL_TRIGGER = trigger
  delayed_env.NB_TEST_CANCEL_ACK = ack
  local delayed_done = false
  local delayed_proc = vim.system({
    vim.v.progpath,
    '--headless',
    '-u',
    'NONE',
    '--cmd',
    'set rtp^=' .. repo_root,
    '-l',
    delayed_worker,
  }, { text = true, env = delayed_env }, function()
    delayed_done = true
  end)
  local old_partial
  local partial_written = vim.wait(5000, function()
    local files = vim.fn.globpath(downloads_delayed, '*.part-*', false, true)
    for _, path in ipairs(files) do
      if not path:match('%.pid$') then
        local fd = io.open(path, 'rb')
        local content = fd and fd:read('*a') or ''
        if fd then
          fd:close()
        end
        if content == 'test' then
          old_partial = path
          return true
        end
      end
    end
    return false
  end, 20)
  check('delayed-transfer partial written', partial_written, true)
  local old_pidfile = old_partial and (old_partial .. '.pid') or nil
  local old_pid = old_pidfile and vim.fn.filereadable(old_pidfile) == 1
      and tonumber(vim.trim(table.concat(vim.fn.readfile(old_pidfile), '')))
    or nil
  check('delayed-transfer child running', old_pid ~= nil and pid_running(old_pid), true)
  write_file(trigger, { 'go' })
  local ack_seen = vim.wait(3000, function()
    return vim.fn.filereadable(ack) == 1
  end, 20)
  check('delayed-transfer cancel requested', ack_seen, true)
  vim.wait(120)
  check('delayed-transfer child still terminating', old_pid ~= nil and pid_running(old_pid), true)
  check(
    'ownership pidfile retained while child alive',
    old_pidfile ~= nil and vim.fn.filereadable(old_pidfile) == 1,
    true
  )
  if delayed_proc then
    pcall(function()
      delayed_proc:kill(9)
    end)
  end
  local owner_gone = vim.wait(3000, function()
    return delayed_done
  end, 20)
  check('delayed-transfer owner killed', owner_gone, true)
  check('delayed-transfer child survives owner briefly', old_pid ~= nil and pid_running(old_pid), true)

  -- A second Neovim can acquire the lock and must not adopt the live partial
  local delayed_cfg = {
    netbeans = {
      version = '2.2.7-slowterm',
      url = 'https://example.test/slowterm.vsix',
      sha512 = fixture_checksum,
    },
  }
  local recovery_done = false
  local recovery_result
  local recovery_error
  local new_part_path
  local new_part_initial
  installer.ensure_netbeans_async(delayed_cfg, {
    no_head = true,
    async_transport = function(_, part_path, _, cb)
      new_part_path = part_path
      local fd = io.open(part_path, 'rb')
      new_part_initial = fd and fd:read('*a') or nil
      if fd then
        fd:close()
      end
      local out = io.open(part_path, 'wb')
      out:write(fixture_binary)
      out:close()
      cb(true)
      return nil
    end,
  }, function(result, err)
    recovery_done = true
    recovery_result = result
    recovery_error = err
  end)
  local recovery_finished = vim.wait(6000, function()
    return recovery_done
  end, 20)
  check('second process after owner kill completes', recovery_finished, true)
  check('second process after owner kill succeeds', recovery_result ~= nil, true)
  check('second process after owner kill has no error', recovery_error, nil)
  check('second process used distinct partial', new_part_path ~= old_partial, true)
  check('second process did not adopt live partial content', new_part_initial, nil)
  check(
    'second process installed valid launcher',
    recovery_result and vim.fn.executable(recovery_result.launcher),
    1
  )
  local old_dead = vim.wait(4000, function()
    return old_pid ~= nil and not pid_running(old_pid)
  end, 20)
  check('delayed transfer child eventually exits', old_dead, true)
  local old_content = ''
  if old_partial and vim.fn.filereadable(old_partial) == 1 then
    local fd = io.open(old_partial, 'rb')
    old_content = fd and fd:read('*a') or ''
    if fd then
      fd:close()
    end
  end
  check('late old-writer append did not corrupt new download', old_content, 'testold-writer')
  check('late old partial left orphaned with dead ownership', old_pidfile and vim.fn.filereadable(old_pidfile), 1)

  vim.env.PATH = hidden_path
  vim.env.XDG_DATA_HOME = old_delayed_data
end
run_broken_selection_and_delayed_cancel_tests()

-- setup with auto_install disabled reports actionable error when no launcher
local data_env3 = vim.fs.joinpath(tmp, 'xdg-data-empty')
vim.env.XDG_DATA_HOME = data_env3
plugin.setup({ profile = 'core', auto_install = false, progress = false })
check('setup without launcher reports setup error', type(plugin.config.setup_error), 'string')
check(
  'setup without launcher error mentions NbInstall',
  type(plugin.config.setup_error) == 'string' and plugin.config.setup_error:find('NbInstall', 1, true) ~= nil,
  true
)
check('commands registered even without launcher', vim.fn.exists(':NbInstall'), 2)

vim.env.PATH = old_path
vim.env.NETBEANS_LSP = old_netbeans_env
vim.env.XDG_DATA_HOME = old_data_env
vim.notify = saved_installer_notify
plugin.setup({ launcher = test_launcher })

vim.fn.delete(tmp, 'rf')

if failures == 0 then
  io.stdout:write(('INSTALLER PASS (%d checks)\n'):format(checks))
  vim.cmd('qa!')
else
  io.stdout:write(('%d/%d installer checks failed\n'):format(failures, checks))
  vim.cmd('cq!')
end
