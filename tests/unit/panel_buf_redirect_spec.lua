local assert = require('luassert')
local state = require('opencode.state')
local panel_buf_redirect = require('opencode.ui.panel_buf_redirect')

describe('panel buffer redirect', function()
  local original_tab, original_windows, original_last_win, created, test_tab

  local function scratch()
    -- Real file buffers have 'buftype' empty, like the files a picker opens.
    local path = vim.fn.tempname() .. '.lua'
    vim.fn.writefile({ 'line 1', 'line 2' }, path)
    local buf = vim.fn.bufadd(path)
    vim.fn.bufload(buf)
    created[#created + 1] = buf
    return buf
  end

  ---@param win integer
  ---@param buf integer
  local function show(win, buf)
    vim.api.nvim_win_set_buf(win, buf)
  end

  local function panel_window(buf)
    local win = vim.api.nvim_get_current_win()
    show(win, buf)
    vim.api.nvim_set_option_value('winfixbuf', true, { win = win })
    return win
  end

  --- Simulate a picker opening over the current window and jumping to a file.
  ---@param buf integer
  local function picker_jump(buf)
    local float = vim.api.nvim_open_win(scratch(), true, {
      relative = 'editor',
      row = 1,
      col = 1,
      width = 10,
      height = 5,
    })
    vim.api.nvim_win_close(float, true)
    vim.cmd('buffer ' .. buf)
  end

  before_each(function()
    original_tab = vim.api.nvim_get_current_tabpage()
    original_windows = state.windows
    original_last_win = state.last_code_win_before_opencode
    created = {}
    vim.cmd('tabnew')
    test_tab = vim.api.nvim_get_current_tabpage()
    panel_buf_redirect.setup()
  end)

  after_each(function()
    if test_tab and vim.api.nvim_tabpage_is_valid(test_tab) then
      vim.api.nvim_set_current_tabpage(test_tab)
      pcall(vim.cmd, 'tabclose')
    end
    vim.api.nvim_set_current_tabpage(original_tab)
    for _, buf in ipairs(created) do
      if vim.api.nvim_buf_is_valid(buf) then
        pcall(vim.api.nvim_buf_delete, buf, { force = true })
      end
    end
    state.ui.set_windows(original_windows)
    state.ui.set_last_code_window(original_last_win)
  end)

  it('redirects a picker jump to the last code window and restores the panel buffer', function()
    local code_win = vim.api.nvim_get_current_win()
    local code_buf = scratch()
    show(code_win, code_buf)

    vim.cmd('vsplit')
    local output_buf = scratch()
    local output_win = panel_window(output_buf)

    state.ui.set_windows({ output_win = output_win, output_buf = output_buf })
    state.ui.set_last_code_window(code_win)

    local file_buf = scratch()
    picker_jump(file_buf)

    assert.equals(output_buf, vim.api.nvim_win_get_buf(output_win))
    assert.equals(file_buf, vim.api.nvim_win_get_buf(code_win))
    assert.equals(code_win, vim.api.nvim_get_current_win())
    assert.is_true(vim.api.nvim_get_option_value('winfixbuf', { win = output_win }))
  end)

  it('redirects a jump that runs in a scheduled callback', function()
    local code_win = vim.api.nvim_get_current_win()
    local code_buf = scratch()
    show(code_win, code_buf)

    vim.cmd('vsplit')
    local output_buf = scratch()
    local output_win = panel_window(output_buf)

    state.ui.set_windows({ output_win = output_win, output_buf = output_buf })
    state.ui.set_last_code_window(code_win)

    local file_buf = scratch()
    local float = vim.api.nvim_open_win(scratch(), true, {
      relative = 'editor',
      row = 1,
      col = 1,
      width = 10,
      height = 5,
    })
    vim.api.nvim_win_close(float, true)

    -- Same shape as snacks.nvim: the picker closes, then the jump runs later.
    local jump_error
    vim.schedule(function()
      local ok, err = pcall(vim.cmd, 'buffer ' .. file_buf)
      jump_error = not ok and err or nil
    end)

    assert.is_true(vim.wait(500, function()
      return vim.api.nvim_win_get_buf(output_win) == output_buf and vim.api.nvim_win_get_buf(code_win) == file_buf
    end))
    assert.is_nil(jump_error)
  end)

  it('redirects out of an opencode panel window that is missing from state', function()
    local code_win = vim.api.nvim_get_current_win()
    local code_buf = scratch()
    show(code_win, code_buf)

    vim.cmd('vsplit')
    local output_buf = scratch()
    local output_win = panel_window(output_buf)
    -- output_window.setup() marks the window this way
    vim.w[output_win].opencode_panel_buf = output_buf

    -- e.g. a hidden/restored panel: state.windows does not know this window
    state.ui.set_windows({})
    state.ui.set_last_code_window(code_win)

    local file_buf = scratch()
    picker_jump(file_buf)

    assert.equals(output_buf, vim.api.nvim_win_get_buf(output_win))
    assert.equals(file_buf, vim.api.nvim_win_get_buf(code_win))
    assert.is_true(vim.api.nvim_get_option_value('winfixbuf', { win = output_win }))
  end)

  it('redirects a jump from a split-based picker layout', function()
    local code_win = vim.api.nvim_get_current_win()
    local code_buf = scratch()
    show(code_win, code_buf)

    vim.cmd('vsplit')
    local output_buf = scratch()
    local output_win = panel_window(output_buf)

    state.ui.set_windows({ output_win = output_win, output_buf = output_buf })
    state.ui.set_last_code_window(code_win)

    -- A picker that opens in a split: the new window starts with the panel
    -- buffer and gets its scratch buffer right after.
    vim.api.nvim_set_current_win(output_win)
    vim.cmd('split')
    local picker_win = vim.api.nvim_get_current_win()
    local picker_buf = scratch()
    vim.bo[picker_buf].buftype = 'nofile'
    show(picker_win, picker_buf)
    vim.api.nvim_win_close(picker_win, true)
    vim.api.nvim_set_current_win(output_win)

    local file_buf = scratch()
    vim.cmd('buffer ' .. file_buf)

    assert.equals(output_buf, vim.api.nvim_win_get_buf(output_win))
    assert.equals(file_buf, vim.api.nvim_win_get_buf(code_win))
    assert.equals(code_win, vim.api.nvim_get_current_win())
  end)

  it('keeps the file open when the picker is cancelled', function()
    local code_win = vim.api.nvim_get_current_win()
    local code_buf = scratch()
    show(code_win, code_buf)

    vim.cmd('vsplit')
    local output_buf = scratch()
    local output_win = panel_window(output_buf)

    state.ui.set_windows({ output_win = output_win, output_buf = output_buf })

    local float = vim.api.nvim_open_win(scratch(), true, {
      relative = 'editor',
      row = 1,
      col = 1,
      width = 10,
      height = 5,
    })
    vim.api.nvim_win_close(float, true)

    assert.is_true(vim.wait(500, function()
      return vim.api.nvim_get_option_value('winfixbuf', { win = output_win })
    end))
    assert.equals(output_buf, vim.api.nvim_win_get_buf(output_win))
  end)

  it('opens a full-height column when every other window refuses the buffer', function()
    local output_buf = scratch()
    local output_win = panel_window(output_buf)

    state.ui.set_windows({ output_win = output_win, output_buf = output_buf })
    state.ui.set_last_code_window(nil)

    local file_buf = scratch()
    picker_jump(file_buf)

    local target = vim.api.nvim_get_current_win()
    assert.equals(output_buf, vim.api.nvim_win_get_buf(output_win))
    assert.equals(file_buf, vim.api.nvim_win_get_buf(target))
    assert.is_true(vim.api.nvim_get_option_value('winfixbuf', { win = output_win }))
    assert.equals(vim.api.nvim_win_get_position(output_win)[1], vim.api.nvim_win_get_position(target)[1])
    assert.is_true(vim.api.nvim_win_get_height(target) >= vim.api.nvim_win_get_height(output_win))
  end)

  it('spans the output and input rows when the panel is stacked', function()
    vim.cmd('split')
    local output_buf = scratch()
    local output_win = vim.api.nvim_get_current_win()
    show(output_win, output_buf)
    vim.api.nvim_set_option_value('winfixbuf', true, { win = output_win })
    vim.w[output_win].opencode_panel_buf = output_buf

    local input_win = vim.fn.win_getid(vim.fn.winnr('j'))
    local input_buf = scratch()
    show(input_win, input_buf)
    vim.api.nvim_set_option_value('winfixbuf', true, { win = input_win })
    vim.w[input_win].opencode_panel_buf = input_buf

    state.ui.set_windows({
      output_win = output_win,
      output_buf = output_buf,
      input_win = input_win,
      input_buf = input_buf,
    })
    state.ui.set_last_code_window(nil)

    local file_buf = scratch()
    vim.api.nvim_set_current_win(input_win)
    picker_jump(file_buf)

    local target = vim.api.nvim_get_current_win()
    assert.equals(input_buf, vim.api.nvim_win_get_buf(input_win))
    assert.equals(output_buf, vim.api.nvim_win_get_buf(output_win))
    assert.equals(file_buf, vim.api.nvim_win_get_buf(target))
    local top = math.min(vim.api.nvim_win_get_position(output_win)[1], vim.api.nvim_win_get_position(input_win)[1])
    assert.equals(top, vim.api.nvim_win_get_position(target)[1])
    local panel_height = vim.api.nvim_win_get_height(output_win) + vim.api.nvim_win_get_height(input_win)
    assert.is_true(vim.api.nvim_win_get_height(target) >= panel_height)
  end)

  it('keeps the full height when a picker opens the file with a vsplit', function()
    vim.cmd('split')
    local output_buf = scratch()
    local output_win = vim.api.nvim_get_current_win()
    show(output_win, output_buf)
    vim.api.nvim_set_option_value('winfixbuf', true, { win = output_win })
    vim.w[output_win].opencode_panel_buf = output_buf

    local input_win = vim.fn.win_getid(vim.fn.winnr('j'))
    local input_buf = scratch()
    show(input_win, input_buf)
    vim.api.nvim_set_option_value('winfixbuf', true, { win = input_win })
    vim.w[input_win].opencode_panel_buf = input_buf

    state.ui.set_windows({
      output_win = output_win,
      output_buf = output_buf,
      input_win = input_win,
      input_buf = input_buf,
    })
    state.ui.set_last_code_window(nil)

    -- snacks' <C-v> action: vert sbuffer, split off the focused panel window
    local file_buf = scratch()
    vim.api.nvim_set_current_win(input_win)
    vim.cmd('vert sbuffer ' .. file_buf)

    local target = vim.api.nvim_get_current_win()
    assert.equals(file_buf, vim.api.nvim_win_get_buf(target))
    assert.equals(output_buf, vim.api.nvim_win_get_buf(output_win))
    assert.equals(input_buf, vim.api.nvim_win_get_buf(input_win))

    local target_pos = vim.api.nvim_win_get_position(target)
    assert.equals(
      math.min(vim.api.nvim_win_get_position(output_win)[1], vim.api.nvim_win_get_position(input_win)[1]),
      target_pos[1]
    )
    local panel_height = vim.api.nvim_win_get_height(output_win) + vim.api.nvim_win_get_height(input_win)
    assert.is_true(vim.api.nvim_win_get_height(target) >= panel_height)
    assert.is_true(target_pos[2] < vim.api.nvim_win_get_position(output_win)[2])
  end)

  it('leaves a quickfix-style window split off the panel where it is', function()
    local output_buf = scratch()
    local output_win = panel_window(output_buf)

    state.ui.set_windows({ output_win = output_win, output_buf = output_buf })
    state.ui.set_last_code_window(nil)

    vim.api.nvim_set_current_win(output_win)
    vim.cmd('vsplit')
    local qf_win = vim.api.nvim_get_current_win()
    local before = vim.api.nvim_win_get_position(qf_win)

    local qf_buf = scratch()
    vim.bo[qf_buf].buftype = 'quickfix'
    vim.cmd('buffer ' .. qf_buf)

    assert.equals(qf_buf, vim.api.nvim_win_get_buf(qf_win))
    assert.same(before, vim.api.nvim_win_get_position(qf_win))
    assert.is_true(vim.api.nvim_win_get_width(qf_win) < vim.o.columns)
  end)

  it('does not use a quickfix window as the redirect target', function()
    local output_buf = scratch()
    local output_win = panel_window(output_buf)

    state.ui.set_windows({ output_win = output_win, output_buf = output_buf })
    state.ui.set_last_code_window(nil)

    vim.fn.setqflist({ { filename = '/tmp/panel_redirect_target.lua', lnum = 1, text = 'hit' } })
    vim.cmd('botright copen')
    local qf_win = vim.api.nvim_get_current_win()
    local qf_buf = vim.api.nvim_win_get_buf(qf_win)

    local file_buf = scratch()
    vim.api.nvim_set_current_win(output_win)
    picker_jump(file_buf)

    assert.equals(qf_buf, vim.api.nvim_win_get_buf(qf_win))
    assert.equals(file_buf, vim.api.nvim_win_get_buf(vim.api.nvim_get_current_win()))
  end)

  it('redirects a buffer opened with a command-line command', function()
    local code_win = vim.api.nvim_get_current_win()
    local code_buf = scratch()
    show(code_win, code_buf)

    vim.cmd('vsplit')
    local output_buf = scratch()
    local output_win = panel_window(output_buf)

    state.ui.set_windows({ output_win = output_win, output_buf = output_buf })
    state.ui.set_last_code_window(code_win)

    local file_buf = scratch()
    vim.api.nvim_set_current_win(output_win)
    vim.api.nvim_feedkeys(
      vim.api.nvim_replace_termcodes(':buffer ' .. file_buf .. '<CR>', true, false, true),
      'x',
      false
    )

    assert.equals(output_buf, vim.api.nvim_win_get_buf(output_win))
    assert.equals(file_buf, vim.api.nvim_win_get_buf(code_win))
    assert.equals(code_win, vim.api.nvim_get_current_win())
  end)

  it('moves the buffer out of the panel without a prior picker unlock', function()
    local code_win = vim.api.nvim_get_current_win()
    local code_buf = scratch()
    show(code_win, code_buf)

    vim.cmd('vsplit')
    local output_buf = scratch()
    local output_win = panel_window(output_buf)

    state.ui.set_windows({ output_win = output_win, output_buf = output_buf })
    state.ui.set_last_code_window(code_win)

    vim.api.nvim_set_option_value('winfixbuf', false, { win = output_win })
    local file_buf = scratch()
    vim.api.nvim_set_current_win(output_win)
    vim.cmd('buffer ' .. file_buf)

    assert.equals(output_buf, vim.api.nvim_win_get_buf(output_win))
    assert.equals(file_buf, vim.api.nvim_win_get_buf(code_win))
  end)
end)
