--- Keeps buffers from replacing an Opencode panel buffer.
---
--- Panel windows keep 'winfixbuf' so nothing can silently swap their buffer.
--- Pickers open the selection in the window they were launched from, which
--- fails with E1513 when that window is a panel. The lock is released while
--- the panel does not have focus, so the jump can land there; the buffer is
--- then moved to another window and the panel buffer is restored. The lock
--- comes back once focus returns to the panel and no jump follows.
local state = require('opencode.state')
local log = require('opencode.log')
local config = require('opencode.config')

local M = {}

---@class OpencodePanelWindow
---@field win integer
---@field buf integer

local redirecting = false
local relock_timer = nil ---@type uv.uv_timer_t|nil
local unlocked = {} ---@type table<integer, true>
--- Window created by splitting a panel window, waiting for its buffer to be
--- set (e.g. snacks' `<C-v>`, which runs `vert sbuffer`).
local pending_split = nil ---@type { win: integer, panel: integer }|nil

--- Buffer Opencode keeps in a panel window, recorded by the window setup.
---@param win integer
---@return integer|nil
local function panel_buf_var(win)
  return vim.w[win].opencode_panel_buf
end

---@return OpencodePanelWindow[]
local function panels()
  local result = {}
  local seen = {}

  local function add(win, buf)
    if not win or seen[win] then
      return
    end
    if not vim.api.nvim_win_is_valid(win) then
      return
    end
    if not buf or not vim.api.nvim_buf_is_valid(buf) then
      buf = vim.api.nvim_win_get_buf(win)
    end
    seen[win] = true
    result[#result + 1] = { win = win, buf = buf }
  end

  local windows = state.windows
  if windows then
    add(windows.input_win, windows.input_buf)
    add(windows.output_win, windows.output_buf)
    add(windows.footer_win, windows.footer_buf)
    add(windows.tab_strip_win, windows.tab_strip_buf)
  end

  -- state.windows can lag behind (hidden/restored panels, other tabpages).
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    if not seen[win] then
      local buf = panel_buf_var(win)
      if buf then
        add(win, buf)
      end
    end
  end

  return result
end

---@param win integer|nil
---@return OpencodePanelWindow|nil
local function panel_for(win)
  for _, panel in ipairs(panels()) do
    if panel.win == win then
      return panel
    end
  end
end

---@param win integer|nil
---@return boolean
local function is_panel_window(win)
  return panel_for(win) ~= nil
end

---@param buf integer
---@return boolean
local function is_panel_buffer(buf)
  for _, panel in ipairs(panels()) do
    if panel.buf == buf then
      return true
    end
  end
  return false
end

---@param win integer|nil
---@return boolean
local function is_float(win)
  return win ~= nil and vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_config(win).relative ~= ''
end

--- Windows a picker lives in: floats or scratch-style buffers.
---@param win integer
---@return boolean
local function is_aux_window(win)
  if is_float(win) then
    return true
  end
  return vim.bo[vim.api.nvim_win_get_buf(win)].buftype ~= ''
end

---@param win integer|nil
local function unlock(win)
  if not win or not vim.api.nvim_win_is_valid(win) or not is_panel_window(win) then
    return
  end
  if not vim.api.nvim_get_option_value('winfixbuf', { win = win }) then
    return
  end
  vim.api.nvim_set_option_value('winfixbuf', false, { win = win })
  unlocked[win] = true
  log.debug('panel redirect: released winfixbuf on window %d', win)
end

local function cancel_relock()
  local timer = relock_timer
  relock_timer = nil
  if timer then
    pcall(timer.stop, timer)
    pcall(timer.close, timer)
  end
end

local function relock()
  cancel_relock()
  for win in pairs(unlocked) do
    if vim.api.nvim_win_is_valid(win) then
      pcall(vim.api.nvim_set_option_value, 'winfixbuf', true, { win = win })
      log.debug('panel redirect: restored winfixbuf on window %d', win)
    end
  end
  unlocked = {}
end

--- Re-lock after the panel has been idle for a moment, so a jump that lands
--- right after the panel regains focus still finds the lock released.
local function schedule_relock()
  cancel_relock()
  local timer
  timer = vim.defer_fn(function()
    if relock_timer ~= timer then
      return
    end
    relock_timer = nil
    relock()
  end, 200)
  relock_timer = timer
end

---@param panel OpencodePanelWindow
---@param buf integer
---@return integer|nil target
local function find_target(panel, buf)
  ---@param win integer|nil
  ---@return boolean
  local function usable(win)
    if not win or not vim.api.nvim_win_is_valid(win) then
      return false
    end
    if win == panel.win or is_panel_window(win) or is_float(win) then
      return false
    end
    if vim.api.nvim_win_get_tabpage(win) ~= vim.api.nvim_win_get_tabpage(panel.win) then
      return false
    end
    -- Never take over quickfix/help/terminal windows.
    if vim.bo[vim.api.nvim_win_get_buf(win)].buftype ~= '' then
      return false
    end
    return not vim.api.nvim_get_option_value('winfixbuf', { win = win })
  end

  for _, win in ipairs(vim.fn.win_findbuf(buf)) do
    if usable(win) then
      return win
    end
  end

  if usable(state.last_code_win_before_opencode) then
    return state.last_code_win_before_opencode
  end

  local previous = vim.fn.win_getid(vim.fn.winnr('#'))
  if usable(previous) then
    return previous
  end

  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(vim.api.nvim_win_get_tabpage(panel.win))) do
    if usable(win) then
      return win
    end
  end
end

---Width the panel column should keep in the final layout.
---@param panel_win integer
---@return integer
local function panel_column_width(panel_win)
  local columns = vim.o.columns
  local tabpage = vim.api.nvim_win_get_tabpage(panel_win)
  local width = 0
  for _, panel in ipairs(panels()) do
    if vim.api.nvim_win_get_tabpage(panel.win) == tabpage then
      width = math.max(width, vim.api.nvim_win_get_width(panel.win))
    end
  end
  if width <= 0 then
    width = vim.api.nvim_win_get_width(panel_win)
  end
  -- The panel can cover the whole screen when it is the only thing open; keep
  -- the configured width for it so the file still gets a usable column.
  if width >= columns - 2 then
    width = math.floor(columns * (config.ui.window_width or 0.4))
  end
  return math.max(20, math.min(width, columns - 20))
end

---Move `win` to the far left of the tab and give it the whole height, so it
---spans the stacked output/input rows instead of just the row it was split
---from. The panel keeps its usual column width on the right.
---@param win integer
---@param panel_win integer
local function span_left_of_panel(win, panel_win)
  local file_width = vim.o.columns - panel_column_width(panel_win)
  vim.api.nvim_set_current_win(win)
  vim.cmd('wincmd H')
  vim.api.nvim_set_option_value('winfixbuf', false, { win = win })
  pcall(vim.api.nvim_win_set_width, win, file_width)
end

---Open the buffer in a window of its own beside the whole panel.
---@param panel OpencodePanelWindow
---@param buf integer
---@return integer target
local function open_beside_panel(panel, buf)
  local panel_win = panel.win

  if is_float(panel_win) then
    vim.api.nvim_set_current_win(panel_win)
    vim.cmd('tabnew')
    local target = vim.api.nvim_get_current_win()
    vim.api.nvim_set_option_value('winfixbuf', false, { win = target })
    if vim.api.nvim_win_get_buf(target) ~= buf then
      pcall(vim.api.nvim_win_set_buf, target, buf)
    end
    return target
  end

  vim.api.nvim_set_current_win(panel_win)
  vim.cmd('vsplit')
  local target = vim.api.nvim_get_current_win()
  span_left_of_panel(target, panel_win)

  if vim.api.nvim_win_get_buf(target) ~= buf then
    pcall(vim.api.nvim_win_set_buf, target, buf)
  end

  return target
end

---@param panel OpencodePanelWindow
---@param buf integer
local function redirect(panel, buf)
  local target = find_target(panel, buf)
  if target and vim.api.nvim_win_get_buf(target) ~= buf and not pcall(vim.api.nvim_win_set_buf, target, buf) then
    target = nil
  end

  pcall(vim.api.nvim_win_set_buf, panel.win, panel.buf)

  if not target then
    -- Every other window refuses the buffer: give it its own full-height
    -- column next to the panel.
    target = open_beside_panel(panel, buf)
  end

  vim.api.nvim_set_current_win(target)
  state.ui.set_code_context(target, buf)
  relock()
  log.debug('panel redirect: moved buffer %d from window %d to window %d', buf, panel.win, target)
end

---@param win integer
---@param buf integer
local function handle(win, buf)
  if redirecting then
    return
  end

  local panel = panel_for(win)
  if not panel then
    return
  end

  if buf == panel.buf or is_panel_buffer(buf) then
    return
  end

  redirecting = true
  local ok, err = pcall(redirect, panel, buf)
  redirecting = false
  if not ok then
    log.warn('panel buffer redirect failed: %s', tostring(err))
  end
end

---A window split off a panel window (e.g. `<C-v>` in a picker) only covers the
---panel row it came from. Once its real buffer arrives, stretch it to the full
---height on the left of the panel.
---@param win integer
---@param buf integer
---@return boolean handled
local function settle_pending_split(win, buf)
  local pending = pending_split
  if not pending then
    return false
  end

  if not vim.api.nvim_win_is_valid(pending.win) then
    pending_split = nil
    return false
  end

  if pending.win ~= win then
    return false
  end

  -- Quickfix/help/terminal windows split off the panel are fine where they
  -- are; only regular file buffers should be stretched.
  if is_panel_buffer(buf) or vim.bo[buf].buftype ~= '' then
    pending_split = nil
    return false
  end
  if not vim.api.nvim_win_is_valid(pending.panel) then
    return false
  end

  local ok, err = pcall(function()
    span_left_of_panel(win, pending.panel)
    state.ui.set_code_context(win, buf)
    relock()
  end)
  if not ok then
    log.warn('panel buffer split reposition failed: %s', tostring(err))
  end

  return true
end

function M.setup()
  local group = vim.api.nvim_create_augroup('OpencodePanelBufRedirect', { clear = true })

  vim.api.nvim_create_autocmd('WinLeave', {
    group = group,
    callback = function()
      local win = vim.api.nvim_get_current_win()
      if is_panel_window(win) then
        -- Something else is taking focus; whatever it is may open a buffer in
        -- the panel next (pickers restore focus to the window they started in).
        cancel_relock()
        unlock(win)
      end
    end,
  })

  vim.api.nvim_create_autocmd('WinEnter', {
    group = group,
    callback = function()
      local win = vim.api.nvim_get_current_win()
      if is_panel_window(win) then
        schedule_relock()
      elseif is_aux_window(win) then
        -- Picker/terminal window: keep the panel open until it is done. Some
        -- pickers create their windows with `noautocmd`, so the WinLeave of the
        -- panel may never fire; release every panel here as a fallback.
        cancel_relock()
        for _, panel in ipairs(panels()) do
          unlock(panel.win)
        end
      elseif not is_panel_buffer(vim.api.nvim_win_get_buf(win)) then
        -- A freshly split window still shows the panel buffer; a picker may be
        -- about to set its own buffer there.
        relock()
      end
    end,
  })

  vim.api.nvim_create_autocmd('WinNew', {
    group = group,
    callback = function()
      local win = vim.api.nvim_get_current_win()
      if is_panel_window(win) or is_float(win) then
        return
      end

      pending_split = nil

      local origin = vim.fn.win_getid(vim.fn.winnr('#'))
      if not is_panel_window(origin) then
        return
      end

      -- Only vertical splits leave the file covering a single panel row.
      local positions = { vim.api.nvim_win_get_position(win), vim.api.nvim_win_get_position(origin) }
      if positions[1][2] == positions[2][2] then
        return
      end

      pending_split = { win = win, panel = origin }
    end,
  })

  vim.api.nvim_create_autocmd('CmdlineLeave', {
    group = group,
    callback = function()
      -- A buffer opened from the command line (:edit, :buffer, ...) also has
      -- to land in the panel window before it can be redirected.
      for _, panel in ipairs(panels()) do
        unlock(panel.win)
      end
      schedule_relock()
    end,
  })

  vim.api.nvim_create_autocmd('BufEnter', {
    group = group,
    callback = function(args)
      local win = vim.api.nvim_get_current_win()
      if settle_pending_split(win, args.buf) then
        return
      end
      handle(win, args.buf)
    end,
  })
end

return M
