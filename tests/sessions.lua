-- Run from the repository: nvim --headless -u NONE -l tests/sessions.lua
-- Session discovery: liveness filtering, stale-file cleanup, local-time display.
-- All sockets/manifests live in a temp dir; the real /tmp/pi-nvim-sockets and
-- /tmp/pi-nvim-latest.sock are never touched.
vim.opt.runtimepath:prepend(vim.fn.getcwd())
local pi = require("pi-nvim")

local tmp = vim.fn.tempname()
vim.fn.mkdir(tmp, "p")
local latest_link = tmp .. "/latest.sock"
pi.setup({
  set_default_keymaps = false,
  sockets_dir = tmp,
  latest_link = latest_link,
})

-- The real-world paths must survive the whole test untouched.
local real_dir_before = vim.uv.fs_stat("/tmp/pi-nvim-sockets")
local real_latest_before = vim.uv.fs_stat("/tmp/pi-nvim-latest.sock")

-- Manifests are named "<socket path>.info" (extension: markerFile .. ".info"),
-- so the plugin derives the socket path by stripping the ".info" suffix.
local function write_info(sock_path, fields)
  vim.fn.writefile({ vim.json.encode(fields) }, sock_path .. ".info")
end

-- Capture vim.ui.select items instead of showing the picker.
local selected_items
vim.ui.select = function(items) selected_items = items end

-- Above pid_max on Linux/macOS, so kill -0 always fails: a deterministic dead
-- PID without spawning anything (no zombie/ESRCH flakiness).
local DEAD_PID = 2147483647

-- Phase 1: only a dead session, no latest symlink -> get_socket_path() == nil.
local dead_sock = tmp .. "/dead.sock"
vim.fn.writefile({ "" }, dead_sock)
write_info(dead_sock, {
  socket = dead_sock,
  cwd = "/tmp/irrelevant",
  pid = DEAD_PID,
  startedAt = "2026-12-28T20:39:00.000Z",
})
assert(pi.get_socket_path() == nil)

-- Phase 2: live + dead sessions; latest symlink points at the dead socket.
local alive_sock = tmp .. "/alive.sock"
local server = vim.uv.new_pipe(false)
assert(server, "failed to create pipe")
-- Neovim's uv handle methods return 0 on success.
assert(server:bind(alive_sock) == 0)
assert(server:listen(1, function() end) == 0)
write_info(alive_sock, {
  socket = alive_sock,
  cwd = vim.uv.cwd(),
  pid = vim.fn.getpid(),
  startedAt = os.date("!%Y-%m-%dT%H:%M:%S.000Z"),
})
assert(vim.fn.system({ "ln", "-sf", dead_sock, latest_link }) == "")

pi.list_sessions()
assert(#selected_items == 1, "expected 1 live session, got " .. tostring(selected_items and #selected_items))
local item = selected_items[1]
assert(item:find("●", 1, true), "current session should be marked: " .. item)
assert(item:find(vim.uv.cwd(), 1, true), "item should contain the cwd: " .. item)
assert(item:match("started %d%d:%d%d"), "expected local HH:MM for today: " .. item)
-- Stale files removed; live files kept.
assert(vim.uv.fs_stat(dead_sock) == nil, "dead socket should be deleted")
assert(vim.uv.fs_stat(dead_sock .. ".info") == nil, "dead manifest should be deleted")
assert(vim.uv.fs_lstat(latest_link) == nil, "latest symlink pointing at dead session should be deleted")
assert(vim.uv.fs_stat(alive_sock) ~= nil, "live socket should survive")
assert(vim.uv.fs_stat(alive_sock .. ".info") ~= nil, "live manifest should survive")

-- Phase 2b: a latest symlink pointing at a LIVE session must survive cleanup
-- even while a stale manifest is present.
local dead2_sock = tmp .. "/dead2.sock"
vim.fn.writefile({ "" }, dead2_sock)
write_info(dead2_sock, {
  socket = dead2_sock,
  cwd = "/tmp/irrelevant",
  pid = DEAD_PID,
  startedAt = "2026-12-28T20:39:00.000Z",
})
assert(vim.fn.system({ "ln", "-sf", alive_sock, latest_link }) == "")

pi.list_sessions()
assert(#selected_items == 1, "expected 1 live session, got " .. tostring(selected_items and #selected_items))
assert(vim.uv.fs_lstat(latest_link) ~= nil, "latest symlink pointing at a live session must survive")
local link_target = vim.uv.fs_readlink(latest_link)
assert(link_target == alive_sock, "link target should be unchanged: " .. tostring(link_target))
assert(vim.uv.fs_stat(dead2_sock) == nil, "second stale socket should be deleted")
assert(vim.uv.fs_stat(dead2_sock .. ".info") == nil, "second stale manifest should be deleted")

-- Phase 3: start time rendering is timezone-correct. A session started 90
-- minutes ago must display the local-time rendering of that true epoch
-- (computed independently of format_started's conversion logic).
vim.fn.delete(alive_sock)
vim.fn.delete(alive_sock .. ".info")
local e = os.time() - 90 * 60
local fmt = os.date("%Y-%m-%d", e) == os.date("%Y-%m-%d") and "%H:%M" or "%b %d %H:%M"
local expected = os.date(fmt, e)
local time_sock = tmp .. "/time.sock"
local server2 = vim.uv.new_pipe(false)
assert(server2, "failed to create pipe")
assert(server2:bind(time_sock) == 0)
assert(server2:listen(1, function() end) == 0)
write_info(time_sock, {
  socket = time_sock,
  cwd = vim.uv.cwd(),
  pid = vim.fn.getpid(),
  startedAt = os.date("!%Y-%m-%dT%H:%M:%S.000Z", e),
})

pi.list_sessions()
assert(#selected_items == 1, "expected 1 session, got " .. tostring(selected_items and #selected_items))
assert(selected_items[1]:find(" started " .. expected, 1, true),
  ("expected start time %q in item: %s"):format(expected, selected_items[1]))

-- Cleanup and safety assertions.
server:close()
server2:close()
vim.fn.delete(tmp, "rf")
local real_dir_after = vim.uv.fs_stat("/tmp/pi-nvim-sockets")
local real_latest_after = vim.uv.fs_stat("/tmp/pi-nvim-latest.sock")
assert((real_dir_before == nil) == (real_dir_after == nil), "real sockets dir must be untouched")
assert((real_latest_before == nil) == (real_latest_after == nil), "real latest symlink must be untouched")

print("Neovim session tests passed")
vim.cmd("qa!")