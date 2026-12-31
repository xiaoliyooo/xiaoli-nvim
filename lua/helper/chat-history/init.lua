local tabs = { '全部', 'Claude', 'Codex', 'OpenCode', 'Agy' }
local M = { agents = vim.tbl_map(string.lower, vim.list_slice(tabs, 2)) }

local api = vim.api
local root = vim.fn.stdpath('cache') .. '/chat-history'
local script = vim.fs.joinpath(vim.fs.dirname(debug.getinfo(1, 'S').source:sub(2)), 'export.lua')
local tab_height = 3
local ns = api.nvim_create_namespace('chat-history-tabs')
local syncing

local function sync(picker, dirs, synced)
  local agent = dirs[1]
  local source = agent or 'all'
  if syncing or synced.all or synced[source] then
    return
  end
  syncing = source
  local prompt = picker.prompt_bufnr
  vim.defer_fn(function()
    if syncing == source and api.nvim_buf_is_valid(prompt) then
      vim.notify('正在同步 AI 对话记录…')
    end
  end, 500)

  local function on_exit(res)
    syncing = nil
    synced[source] = true
    if res.code ~= 0 or res.stderr ~= '' then
      vim.notify('同步 AI 对话记录出错：\n' .. res.stderr, vim.log.levels.WARN)
    end
    if not api.nvim_buf_is_valid(prompt) then
      return
    end
    if res.stdout ~= '' and (not dirs[1] or res.stdout:find(dirs[1], 1, true)) then
      picker:refresh()
    end
    if agent and agent ~= dirs[1] then
      sync(picker, dirs, synced)
    end
  end
  vim.system({ vim.v.progpath, '-l', script, root, agent }, { text = true }, vim.schedule_wrap(on_exit))
end

local function set_tab_colors()
  local bg = api.nvim_get_hl(0, { name = 'Normal', link = false }).bg or 0x111111
  local silver = api.nvim_get_hl(0, { name = 'Comment', link = false }).fg or 0xb0b1b0
  local function set(name, fg, fill, bold)
    api.nvim_set_hl(0, name, { fg = fg, bg = fill, bold = bold, default = true })
    api.nvim_set_hl(0, name .. 'Fill', { fg = fill, bg = bg, default = true })
  end
  set('ChatHistoryTab', silver, '#242424', false)
  set('ChatHistoryTabActive', bg, silver, true)
end

local function attach_tabs(prompt, map, dirs)
  set_tab_colors()
  local picker = require('telescope.actions.state').get_current_picker(prompt)
  local current = vim.fn.index(M.agents, dirs[1] or '') + 2
  local synced = {}
  local buf = api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = 'wipe'
  api.nvim_buf_set_lines(buf, 0, -1, false, { '', '', '' })
  local border = picker.prompt_border.winid
  local win = api.nvim_open_win(buf, false, {
    relative = 'win',
    win = border,
    row = api.nvim_win_get_height(border),
    col = 0,
    width = api.nvim_win_get_width(border),
    height = tab_height,
    style = 'minimal',
    border = 'none',
    focusable = false,
    mouse = true,
    noautocmd = true,
  })
  local step, offset
  local function draw_tab(i)
    local size = step - 1
    local hl = i == current and 'ChatHistoryTabActive' or 'ChatHistoryTab'
    local name = tabs[i]
    local label = vim.fn.strdisplaywidth(name) > size and vim.fn.strcharpart(name, 0, 2) or name
    local pad = size - vim.fn.strdisplaywidth(label)
    local left = math.floor(pad / 2)
    local function put(row, text, group)
      api.nvim_buf_set_extmark(buf, ns, row, 0, {
        id = (i - 1) * tab_height + row + 1,
        virt_text = { { text, group } },
        virt_text_win_col = offset + (i - 1) * step,
      })
    end
    put(0, ('▁'):rep(size), hl .. 'Fill')
    put(1, (' '):rep(left) .. label .. (' '):rep(pad - left), hl)
    put(2, ('▔'):rep(size), hl .. 'Fill')
  end

  local function layout()
    if not api.nvim_win_is_valid(win) or not api.nvim_win_is_valid(border) then
      return
    end
    local width = api.nvim_win_get_width(border)
    api.nvim_win_set_width(win, width)
    step = math.max(5, math.min(13, math.floor((width + 1) / #tabs)))
    offset = math.max(0, math.floor((width + 1 - step * #tabs) / 2))
    for i = 1, #tabs do
      draw_tab(i)
    end
  end

  local function select_tab(index)
    index = (index - 1) % #tabs + 1
    if index == current then
      return
    end
    local previous = current
    current, dirs[1] = index, M.agents[index - 1]
    draw_tab(previous)
    draw_tab(current)
    picker:refresh()
    sync(picker, dirs, synced)
  end

  map({ 'i', 'n' }, '<Tab>', function()
    select_tab(current + 1)
  end)
  map({ 'i', 'n' }, '<S-Tab>', function()
    select_tab(current - 1)
  end)
  map({ 'i', 'n' }, '<LeftMouse>', function()
    local pos = vim.fn.getmousepos()
    local x = pos.wincol - 1 - offset
    if pos.winid == win and x >= 0 and x < step * #tabs and x % step < step - 1 then
      return select_tab(math.floor(x / step) + 1)
    end
    require('telescope.actions').mouse_click(prompt)
  end)
  api.nvim_create_autocmd('VimResized', { buffer = prompt, callback = vim.schedule_wrap(layout) })
  api.nvim_create_autocmd('BufWipeout', {
    buffer = prompt,
    callback = function()
      pcall(api.nvim_win_close, win, true)
    end,
  })
  layout()
  sync(picker, dirs, synced)
  return true
end

function M.search(agent)
  if agent and not vim.list_contains(M.agents, agent) then
    return vim.notify('不支持的 agent：' .. agent, vim.log.levels.ERROR)
  end
  if syncing then
    return
  end
  vim.fn.mkdir(agent and (root .. '/' .. agent) or root, 'p')
  local dirs = { agent }
  require('telescope.builtin').live_grep({
    prompt_title = 'AI 对话',
    get_window_options = function(picker, columns, lines)
      return require('telescope.pickers.window').get_window_options(picker, columns, lines - tab_height)
    end,
    layout_config = {
      vertical = {
        preview_cutoff = 12,
        preview_height = function(_, _, height)
          -- 减去三组边框、输入框和三行搜索结果。
          return math.max(1, math.min(math.floor(height / 2), height - 10))
        end,
      },
    },
    cwd = root,
    search_dirs = dirs,
    glob_pattern = '*.md',
    previewer = require('helper.vellum-preview')({ title = '会话预览' }),
    attach_mappings = function(prompt, map)
      return attach_tabs(prompt, map, dirs)
    end,
    additional_args = { '--fixed-strings', '--max-columns=300', '--max-columns-preview' },
    path_display = function(_, path)
      return (path:gsub('__[^/]*%.md$', ''))
    end,
  })
end

return M
