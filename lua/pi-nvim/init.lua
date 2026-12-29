local M = {}

--- Directory holding the .info manifests / socket files. Must match the pi
--- extension's SOCKETS_DIR (/tmp/pi-nvim-sockets); overridable for tests.
--- @return string
local function sockets_dir()
  return M.config.sockets_dir or "/tmp/pi-nvim-sockets"
end

--- True if the session described by an .info manifest is actually reachable.
--- A stale unix socket file survives process death, so fs_stat alone is not a
--- liveness check. kill -0 verifies the PID recorded in the .info manifest.
--- pid < 1 rejects pid 0 (kill -0 0 signals the caller's whole process group
--- and always succeeds) and malformed manifests; negative pids are impossible.
--- @param info table Decoded .info manifest
--- @return boolean
local function session_alive(info)
  if type(info.pid) ~= "number" or info.pid < 1 then return false end
  vim.fn.system({ "kill", "-0", tostring(info.pid) })
  return vim.v.shell_error == 0
end

--- Format an ISO-8601 UTC timestamp for display in local time.
--- "2026-12-29T13:30:13.584Z" -> "10:30" if today, "Dec 28 20:39" otherwise.
--- @param iso string ISO-8601 timestamp with UTC designator
--- @return string
local function format_started(iso)
  local y, mo, d, h, mi, s = iso:match("(%d+)-(%d+)-(%d+)T(%d+):(%d+):(%d+)")
  if not y then return iso end
  -- os.time() reads the table as local time; feed it the UTC fields and correct
  -- by the current UTC offset to recover the true epoch.
  local as_local = os.time({
    year = tonumber(y), month = tonumber(mo), day = tonumber(d),
    hour = tonumber(h), min = tonumber(mi), sec = tonumber(s) or 0,
  })
  local utc_offset = os.time() - os.time(os.date("!*t"))
  local epoch = as_local + utc_offset
  if os.date("%Y-%m-%d", epoch) == os.date("%Y-%m-%d") then
    return os.date("%H:%M", epoch)
  end
  return os.date("%b %d %H:%M", epoch)
end

--- @class pi_nvim.Config
--- @field socket_path string|nil  Override socket path (default: auto-discover)
--- @field sockets_dir string|nil  Override sockets directory (default: /tmp/pi-nvim-sockets)
--- @field latest_link string|nil  Override latest-session symlink (default: /tmp/pi-nvim-latest.sock)
--- @field set_default_keymaps boolean|nil  Whether to create the default <leader>p mappings (default: true)
M.config = {
  socket_path = nil,
  sockets_dir = nil,
  latest_link = nil,
  set_default_keymaps = true,
}

--- @param opts pi_nvim.Config|nil
function M.setup(opts)
  M.config = vim.tbl_deep_extend("force", M.config, opts or {})

  -- Auto-reload buffers when files are changed externally (e.g. by pi agent).
  -- Only polls when a pi session is reachable. Respects existing autoread setting.
  if not vim.o.autoread then
    vim.o.autoread = true
  end
  local reload_timer = vim.uv.new_timer()
  reload_timer:start(0, 1000, vim.schedule_wrap(function()
    if M.get_socket_path() then
      pcall(vim.cmd, "silent! checktime")
    end
  end))

  -- Commands
  vim.api.nvim_create_user_command("PiSend", function()
    M.prompt()
  end, { desc = "Send a prompt to pi" })

  vim.api.nvim_create_user_command("PiSendFile", function()
    M.send_file()
  end, { desc = "Send current file to pi with a prompt" })

  vim.api.nvim_create_user_command("PiSendSelection", function()
    M.send_selection()
  end, { range = true, desc = "Send visual selection to pi with a prompt" })

  vim.api.nvim_create_user_command("PiSendBuffer", function()
    M.send_buffer()
  end, { desc = "Send entire buffer to pi with a prompt" })

  vim.api.nvim_create_user_command("PiAppendSelection", function(args)
    M.append_selection(args)
  end, { range = true, desc = "Append selected code to pi's draft without submitting" })

  vim.api.nvim_create_user_command("PiAppendSelectionPrompt", function(args)
    M.append_selection_prompt(args)
  end, { range = true, desc = "Append selected code with a prompt to pi's draft without submitting" })

  vim.api.nvim_create_user_command("PiAppendFile", function()
    M.append_file()
  end, { desc = "Append current file reference to pi's draft" })

  vim.api.nvim_create_user_command("PiAppendBuffer", function()
    M.append_buffer()
  end, { desc = "Append entire buffer to pi's draft" })

  vim.api.nvim_create_user_command("Pi", function(args)
    local ui = require("pi-nvim.ui")
    local selection = nil
    if args.range == 2 then
      selection = ui.capture_selection()
    end
    ui.open({ selection = selection })
  end, { range = true, desc = "Open pi send dialog" })

  if M.config.set_default_keymaps then
    -- Default keymap: <leader>p in normal and visual mode
    vim.keymap.set("n", "<leader>p", ":Pi<CR>", { silent = true, desc = "Send to pi" })
    vim.keymap.set("v", "<leader>p", ":Pi<CR>", { silent = true, desc = "Send selection to pi" })
  end

  vim.api.nvim_create_user_command("PiPing", function()
    M.ping()
  end, { desc = "Ping the pi session" })

  vim.api.nvim_create_user_command("PiSessions", function()
    M.list_sessions()
  end, { desc = "List running pi sessions" })
end

--- Resolve the socket path to use.
--- Priority: config override > cwd-based > latest symlink
--- @return string|nil
function M.get_socket_path()
  if M.config.socket_path then
    return M.config.socket_path
  end

  local sd = sockets_dir()
  if not sd then return nil end
  local cwd = vim.uv.cwd()

  -- Scan the sockets directory for .info files
  local ok, files = pcall(vim.fn.glob, sd .. "/*.info", false, true)
  if ok and files then
    -- Collect live sessions. The connect address always comes from the
    -- manifest's "socket" field (falls back to the file-derived path).
    local best_sock, best_mtime = nil, 0
    local any_sock, any_mtime = nil, 0
    for _, info_path in ipairs(files) do
      local content_ok, content = pcall(vim.fn.readfile, info_path)
      if content_ok and content and content[1] then
        local parsed_ok, info = pcall(vim.json.decode, content[1])
        if parsed_ok and info then
          local sock_file = info_path:sub(1, -6) -- strip ".info"
          local stat = vim.uv.fs_stat(sock_file)
          local addr = info.socket or sock_file
          if stat and session_alive(info) then
            if stat.mtime.sec > any_mtime then
              any_mtime = stat.mtime.sec
              any_sock = addr
            end
            if info.cwd == cwd and stat.mtime.sec > best_mtime then
              best_mtime = stat.mtime.sec
              best_sock = addr
            end
          end
        end
      end
    end
    if best_sock then return best_sock end
    if any_sock then return any_sock end
  end

  -- Fall back to latest symlink
  local latest = M.config.latest_link or "/tmp/pi-nvim-latest.sock"
  if vim.uv.fs_stat(latest) then
    return latest
  end

  return nil
end

--- Send a raw JSON message to the pi socket and call cb with the parsed response.
--- @param msg table
--- @param cb fun(err: string|nil, response: table|nil)|nil
function M.send_raw(msg, cb)
  local sock_path = M.get_socket_path()
  if not sock_path then
    local err = "No pi session found. Is pi running with pi-nvim extension?"
    vim.notify(err, vim.log.levels.ERROR)
    if cb then cb(err, nil) end
    return
  end

  local client = vim.uv.new_pipe(false)
  if not client then
    local err = "Failed to create pipe"
    vim.notify(err, vim.log.levels.ERROR)
    if cb then cb(err, nil) end
    return
  end

  client:connect(sock_path, function(err)
    if err then
      vim.schedule(function()
        vim.notify("Failed to connect to pi: " .. err, vim.log.levels.ERROR)
        if cb then cb(err, nil) end
      end)
      return
    end

    local payload = vim.json.encode(msg) .. "\n"
    client:write(payload)

    local buf = ""
    client:read_start(function(read_err, data)
      if read_err then
        client:close()
        vim.schedule(function()
          if cb then cb(read_err, nil) end
        end)
        return
      end
      if data then
        buf = buf .. data
        local nl = buf:find("\n")
        if nl then
          local line = buf:sub(1, nl - 1)
          client:read_stop()
          client:close()
          vim.schedule(function()
            local ok, resp = pcall(vim.json.decode, line)
            if ok and resp then
              if cb then cb(nil, resp) end
            else
              if cb then cb("Invalid response from pi", nil) end
            end
          end)
        end
      else
        -- EOF
        client:close()
      end
    end)
  end)
end

--- Send a prompt string to pi.
--- @param message string|nil  If nil, prompts the user for input
function M.prompt(message)
  if message then
    -- Check for a running pi terminal buffer
    local term_buf = nil
    for _, buf in ipairs(vim.api.nvim_list_bufs()) do
      if vim.api.nvim_buf_is_valid(buf) and vim.api.nvim_buf_is_loaded(buf) and vim.bo[buf].buftype == "terminal" then
        local name = vim.api.nvim_buf_get_name(buf)
        -- Match ":pi" or ":pi " at the end/middle of the term name
        if name:lower():match(":pi$") or name:lower():match(":pi%s") then
          term_buf = buf
          break
        end
      end
    end

    if term_buf then
      local id = vim.b[term_buf].terminal_job_id
      if id then
        -- Focus or open the terminal window
        local win = vim.fn.bufwinid(term_buf)
        if win ~= -1 then
          vim.api.nvim_set_current_win(win)
        else
          vim.cmd("botright split")
          vim.api.nvim_win_set_buf(0, term_buf)
        end

        -- Send via bracketed paste to handle newlines correctly, and append \r to submit
        local payload = "\x1b[200~" .. message .. "\x1b[201~\r"
        vim.api.nvim_chan_send(id, payload)
        vim.cmd("startinsert")
        
        vim.notify("Sent to pi terminal buffer", vim.log.levels.INFO)
        return
      end
    end

    M.send_raw({ type = "prompt", message = message }, function(err, resp)
      if err then return end
      if resp and resp.ok then
        vim.notify("Sent to pi", vim.log.levels.INFO)
      else
        vim.notify("pi error: " .. (resp and resp.error or "unknown"), vim.log.levels.ERROR)
      end
    end)
  else
    vim.ui.input({ prompt = "Pi prompt: " }, function(input)
      if input and input ~= "" then
        M.prompt(input)
      end
    end)
  end
end

--- Send the current file path with optional prompt.
function M.send_file()
  local file = vim.fn.expand("%:p")
  if file == "" then
    vim.notify("No file open", vim.log.levels.WARN)
    return
  end

  vim.ui.input({ prompt = "Pi prompt (file: " .. vim.fn.expand("%:.") .. "): " }, function(input)
    if not input then return end

    local message
    if input == "" then
      message = string.format("Look at this file: %s", file)
    else
      message = string.format("File: %s\n\n%s", file, input)
    end
    M.prompt(message)
  end)
end

--- Send the visual selection with a prompt.
function M.send_selection()
  -- Get the visual selection
  local start_pos = vim.fn.getpos("'<")
  local end_pos = vim.fn.getpos("'>")
  local lines = vim.fn.getregion(start_pos, end_pos, { type = vim.fn.visualmode() })
  local selection = table.concat(lines, "\n")

  if selection == "" then
    vim.notify("Empty selection", vim.log.levels.WARN)
    return
  end

  local file = vim.fn.expand("%:.")
  local start_line = start_pos[2]
  local end_line = end_pos[2]
  local ft = vim.bo.filetype

  vim.ui.input({ prompt = "Pi prompt (selection): " }, function(input)
    if not input then return end

    local header = string.format("%s lines %d-%d", file, start_line, end_line)
    local message
    if input == "" then
      message = string.format("Look at this code from %s:\n\n```%s\n%s\n```", header, ft, selection)
    else
      message = string.format("%s\n\nFrom %s:\n```%s\n%s\n```", input, header, ft, selection)
    end
    M.prompt(message)
  end)
end

--- Send the entire buffer contents with a prompt.
function M.send_buffer()
  local lines = vim.api.nvim_buf_get_lines(0, 0, -1, false)
  local content = table.concat(lines, "\n")
  local file = vim.fn.expand("%:.")
  local ft = vim.bo.filetype

  vim.ui.input({ prompt = "Pi prompt (buffer): " }, function(input)
    if not input then return end

    local message
    if input == "" then
      message = string.format("Look at this file %s:\n\n```%s\n%s\n```", file, ft, content)
    else
      message = string.format("%s\n\nFile: %s\n```%s\n%s\n```", input, file, ft, content)
    end
    M.prompt(message)
  end)
end

--- Append text to the running Pi TUI's input without submitting or focusing it.
--- @param message string
function M.append_draft(message)
  if type(message) ~= "string" or not message:find("%S") then
    vim.notify("Nothing to append to pi draft", vim.log.levels.WARN)
    return
  end
  M.send_raw({ type = "append_draft", message = message }, function(err, resp)
    if err then
      vim.notify("Could not append to pi draft: " .. err, vim.log.levels.ERROR)
    elseif resp and resp.ok then
      vim.notify("Added to pi draft (not submitted)", vim.log.levels.INFO)
    else
      vim.notify("pi draft error: " .. (resp and resp.error or "unknown"), vim.log.levels.ERROR)
    end
  end)
end

local function draft_file()
  local file = vim.api.nvim_buf_get_name(0)
  return file ~= "" and vim.fn.fnamemodify(file, ":p") or "(unnamed buffer)"
end

local function draft_code(header, content)
  -- A longer fence keeps Markdown selections containing ``` intact.
  local width = 3
  for ticks in content:gmatch("`+") do
    width = math.max(width, #ticks + 1)
  end
  local fence = string.rep("`", width)
  return header .. "\n" .. fence .. vim.bo.filetype .. "\n" .. content .. "\n" .. fence
end

--- Append a visual selection, or an explicit Ex line range, including unsaved text.
function M.append_selection(args)
  local mode = vim.fn.mode()
  local selection
  if mode == "v" or mode == "V" or mode == "\22" then
    -- Set the visual marks before reading them; do not use a stale selection.
    vim.cmd("normal! \27")
    selection = require("pi-nvim.ui").capture_selection()
  elseif args and args.range and args.range > 0 then
    selection = {
      text = table.concat(vim.api.nvim_buf_get_lines(0, args.line1 - 1, args.line2, false), "\n"),
      start_line = args.line1,
      end_line = args.line2,
    }
  end
  if not selection or selection.text == "" then
    vim.notify("Select code or provide a line range first", vim.log.levels.WARN)
    return
  end
  local header = string.format("From %s, lines %d-%d:", draft_file(), selection.start_line, selection.end_line)
  M.append_draft(draft_code(header, selection.text))
end

--- Append a visual selection, or an explicit Ex line range, with a message prompt to pi's draft.
function M.append_selection_prompt(args)
  local mode = vim.fn.mode()
  local selection
  if mode == "v" or mode == "V" or mode == "\22" then
    -- Set the visual marks before reading them; do not use a stale selection.
    vim.cmd("normal! \27")
    selection = require("pi-nvim.ui").capture_selection()
  elseif args and args.range and args.range > 0 then
    selection = {
      text = table.concat(vim.api.nvim_buf_get_lines(0, args.line1 - 1, args.line2, false), "\n"),
      start_line = args.line1,
      end_line = args.line2,
    }
  else
    selection = require("pi-nvim.ui").capture_selection()
  end
  if not selection or selection.text == "" then
    vim.notify("Select code or provide a line range first", vim.log.levels.WARN)
    return
  end
  local header = string.format("From %s, lines %d-%d:", draft_file(), selection.start_line, selection.end_line)
  local code = draft_code(header, selection.text)

  vim.ui.input({ prompt = "Pi draft message: " }, function(input)
    if not input then return end
    local payload
    if input:match("%S") then
      payload = input .. "\n\n" .. code
    else
      payload = code
    end
    M.append_draft(payload)
  end)
end

--- Append only the absolute file path (the agent can read it when submitted).
function M.append_file()
  if vim.api.nvim_buf_get_name(0) == "" then
    vim.notify("No file open", vim.log.levels.WARN)
    return
  end
  M.append_draft("File: " .. draft_file())
end

--- Append a snapshot of the entire buffer, including unsaved edits.
function M.append_buffer()
  local content = table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n")
  M.append_draft(draft_code("File: " .. draft_file(), content))
end

--- Ping the pi session to check connectivity.
function M.ping()
  M.send_raw({ type = "ping" }, function(err, resp)
    if err then
      vim.notify("Pi not reachable: " .. err, vim.log.levels.ERROR)
    elseif resp and resp.type == "pong" then
      vim.notify("Pi is alive! ✓", vim.log.levels.INFO)
    else
      vim.notify("Unexpected response from pi", vim.log.levels.WARN)
    end
  end)
end

--- List all running pi sessions.
function M.list_sessions()
  local sd = sockets_dir()
  if not sd then
    vim.notify("No pi sessions found", vim.log.levels.INFO)
    return
  end
  local ok, files = pcall(vim.fn.glob, sd .. "/*.info", false, true)
  if not ok or not files or #files == 0 then
    vim.notify("No pi sessions found", vim.log.levels.INFO)
    return
  end

  local sessions = {}
  for _, info_path in ipairs(files) do
    local content_ok, content = pcall(vim.fn.readfile, info_path)
    if content_ok and content and content[1] then
      local parsed_ok, info = pcall(vim.json.decode, content[1])
      if parsed_ok and info then
        local sock_file = info_path:sub(1, -6)
        if session_alive(info) then
          table.insert(sessions, {
            cwd = info.cwd or "?",
            pid = info.pid,
            started = info.startedAt and format_started(info.startedAt) or "",
            socket = info.socket or sock_file,
          })
        elseif type(info.pid) == "number" and info.pid >= 1 then
          -- Stale manifest from a dead session: remove socket + manifest so the
          -- picker self-heals. Never touch entries with missing/invalid pid.
          pcall(vim.uv.fs_unlink, sock_file)
          pcall(vim.uv.fs_unlink, info_path)
          local latest = M.config.latest_link or "/tmp/pi-nvim-latest.sock"
          local ok_link, target = pcall(vim.uv.fs_readlink, latest)
          if ok_link and target == (info.socket or sock_file) then
            pcall(vim.uv.fs_unlink, latest)
          end
        end
      end
    end
  end

  if #sessions == 0 then
    vim.notify("No pi sessions found", vim.log.levels.INFO)
    return
  end

  local items = {}
  local current = M.get_socket_path()
  for _, s in ipairs(sessions) do
    local marker = (current == s.socket) and "●" or "○"
    local time_str = s.started ~= "" and string.format(" started %s", s.started) or ""
    table.insert(items, string.format("%s %s [pid %s%s]", marker, s.cwd, s.pid, time_str))
  end

  vim.ui.select(items, { prompt = "Pi sessions:" }, function(choice, idx)
    if not choice or not idx then return end
    local session = sessions[idx]
    if session then
      M.config.socket_path = session.socket
      vim.notify(string.format("Connected to pi at %s [pid %s]", session.cwd, session.pid), vim.log.levels.INFO)
    end
  end)
end

return M
