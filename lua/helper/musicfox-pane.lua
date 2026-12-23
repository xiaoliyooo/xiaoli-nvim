-- 只装饰 ToggleTerm 的 musicfox 窗格。保留官方播放器、播放队列和按键
local M = {}
local tmux = require('helper.tmux-client')
local kitty = require('helper.kitty-images')
local api = vim.api
local ns = api.nvim_create_namespace('musicfox-playing')

local function panes(buf, callback)
  tmux.panes(buf, function(list)
    callback(vim.tbl_filter(function(p)
      return p.cmd == 'musicfox'
    end, list))
  end)
end

-- musicfox 会在切歌和退出播放页时发送删除全部的请求
-- 只让这类请求与封面共享一个槽位，其他程序的图片不受影响
local cover = {}
local function image_slot(opts)
  if opts.a == 'd' and opts.d == 'a' and opts.q == 2 and not opts.i then
    return cover
  end
  if opts.a ~= 'T' or opts.f ~= 100 or opts.t ~= 'd' or opts.q ~= 2 then
    return
  end
  if not opts.i or not opts.z or opts.r or opts.U or opts.s ~= 320 or opts.v ~= 320 then
    return
  end
  if opts.c and opts.c > 0 and opts.c <= 320 then
    return cover
  end
end

local function report_cell(p, w, h)
  tmux.reply(p.id, 'musicfox', kitty.cell_report(w, h))
end

-- 用播放页独有的音量标签区分歌单，避免匹配相邻窗格里的文本
local function playback_visible(buf, top, p)
  if p.width < 76 or p.height < 16 or (p.cell_w or 0) <= 0 or (p.cell_h or 0) <= 0 then
    return false
  end
  local start = top + p.top
  for _, line in ipairs(api.nvim_buf_get_lines(buf, start, start + p.height, false)) do
    local index = line:find('音量%s+%d+%%') or line:find('Volume%s+%d+%%')
    if index then
      local col = vim.fn.strdisplaywidth(line:sub(1, index - 1))
      if col >= p.left and col < p.left + p.width then
        return true
      end
    end
  end
  return false
end

-- 重连只恢复网格文字。先报告 tmux 的字符格触发重绘，再恢复 Kitty 实际尺寸
local function recover_cover(buf)
  if not api.nvim_buf_is_loaded(buf) or vim.fn.bufwinid(buf) < 0 or vim.b[buf].musicfox_cover_received then
    return
  end
  panes(buf, function(list)
    local win = vim.fn.bufwinid(buf)
    if win < 0 or vim.b[buf].musicfox_cover_received or #list == 0 then
      return
    end
    local w, h = kitty.cell_size()
    if not w then
      return
    end
    local top = vim.fn.getwininfo(win)[1].topline - 1
    for _, p in ipairs(list) do
      if playback_visible(buf, top, p) then
        report_cell(p, p.cell_w, p.cell_h)
        vim.defer_fn(function()
          -- 收到封面时 prepare 已负责校正，超时或断开时才补发
          if not api.nvim_buf_is_loaded(buf) or not vim.b[buf].musicfox_cover_received then
            report_cell(p, w, h)
          end
        end, 350)
        return
      end
    end
  end)
end

-- 图片按列缩放，最后一行空余的像素上下平分
function cover.prepare(buf, row, col, opts, w, h)
  vim.b[buf].musicfox_cover_received = true
  if not w or not h then
    return
  end
  local width = opts.c
  opts.Y = math.floor((-(width * w) % h) / 2)
  panes(buf, function(list)
    for _, p in ipairs(list) do
      if row >= p.top and row < p.top + p.height and col >= p.left and col + width <= p.left + p.width then
        report_cell(p, w, h)
      end
    end
  end)
end

local queue_pattern = 'musicfox %S+ %[(%d+)/(%d+)%]'

-- tmux 按屏幕列定位，extmark 按字节定位
local function pane_text(win, line, lnum, p)
  local first = p.left == 0 and 1 or vim.fn.virtcol2col(win, lnum, p.left + 1)
  if first < 1 then
    return '', 0
  end
  local right = p.left + p.width
  local last = vim.fn.strdisplaywidth(line) > right and vim.fn.virtcol2col(win, lnum, right + 1) - 1 or #line
  return line:sub(first, last), first - 1
end

local function matches_text(full, visible, allow_partial)
  return full == visible or (allow_partial and (full .. '  ·  ' .. full):find(visible, 1, true))
end

local function song_row(win, line, lnum, p, title, artist, current)
  local part, offset = pane_text(win, line, lnum, p)
  local start, index, at = part:match('^%s*()(%d+)%. ()')
  if not at then
    start, index, at = part:match('^%s*()=>%s+(%d+)%. ()')
  end
  if not at then
    return
  end
  local same_index = tonumber(index) == current
  local text = part:sub(at):gsub('%s*$', ''):gsub('%s+$', '')
  if vim.startswith(text, title .. ' ') then
    local name = vim.trim(text:sub(#title + 2))
    if not matches_text(artist, name, #name >= 2) then
      return
    end
  elseif not same_index or not matches_text(title, text, vim.fn.strdisplaywidth(text) >= 8) then
    return
  end
  return { row = lnum - 1, col = offset + start - 1, last = offset + at - 1 + #text }, same_index
end

local function position(win, lines, top, p)
  local status = pane_text(win, lines[p.top + 1] or '', top + p.top, p)
  local count = status:match(queue_pattern)
  local title, artist = p.title:match('^(.+) %- (.+)$')
  if not count or not title then
    return
  end
  -- 浏览其他歌单时编号可能不同，只接受唯一匹配
  local current = tonumber(count) - 1
  local matches = {}
  for y = p.top + 2, math.min(#lines, p.top + p.height - 2) do
    local hit, same_index = song_row(win, lines[y], top + y - 1, p, title, artist, current)
    if same_index then
      return hit
    elseif hit then
      matches[#matches + 1] = hit
    end
  end
  if #matches == 1 then
    return matches[1]
  end
end

-- 只有队列位置、窗格标题或布局变化时才重新查询 tmux
local function menu_key(lines, width)
  local headers = {}
  for i, line in ipairs(lines) do
    local current, total = line:match(queue_pattern)
    if current then
      local titles = {}
      for name in (lines[i - 1] or ''):gmatch(' %[%d+%] (.-) ') do
        titles[#titles + 1] = name
      end
      headers[#headers + 1] = table.concat({ i, current, total, table.concat(titles, '|'), width }, ':')
    end
  end
  if #headers > 0 then
    return table.concat(headers, '\n')
  end
end

function M.attach(buf)
  if not require('helper.terminal-images').attach(buf, image_slot) or vim.b[buf].musicfox_marks then
    return
  end
  vim.b[buf].musicfox_marks = true
  api.nvim_set_hl(0, 'MusicfoxPlaying', { fg = '#EA403F', bold = true, default = true })
  -- 只在终端首次连接时检查一次，正常切歌、暂停和重开浮窗都由通用渲染器处理
  vim.defer_fn(function()
    recover_cover(buf)
  end, 600)
  local pending, old, signature, cache = false, {}, nil, {}
  local function paint(win, lines, top)
    local marks = {}
    for _, p in ipairs(cache) do
      marks[#marks + 1] = position(win, lines, top, p)
    end
    if vim.deep_equal(marks, old) then
      return
    end
    api.nvim_buf_clear_namespace(buf, ns, 0, -1)
    old = marks
    for _, m in ipairs(marks) do
      local style = { end_col = m.last, hl_group = 'MusicfoxPlaying', priority = 210, hl_mode = 'combine' }
      api.nvim_buf_set_extmark(buf, ns, m.row, m.col, style)
    end
  end
  local function refresh()
    pending = false
    if not api.nvim_buf_is_loaded(buf) then
      return
    end
    local win = vim.fn.bufwinid(buf)
    if win < 0 then
      return
    end
    local info = vim.fn.getwininfo(win)[1]
    local lines = api.nvim_buf_get_lines(buf, info.topline - 1, info.botline, false)
    local key = menu_key(lines, info.width)
    if key ~= signature then
      -- 查询期间保留缓存，避免高亮闪烁
      signature, cache = key, key and cache or {}
      if key then
        panes(buf, function(found)
          if signature == key then
            cache = found
            refresh()
          end
        end)
      end
    end
    if key or #old > 0 then
      paint(win, lines, info.topline)
    end
  end
  local function schedule()
    if pending then
      return
    end
    pending = true
    vim.defer_fn(refresh, 150)
  end
  api.nvim_buf_attach(buf, false, { on_lines = schedule })
  api.nvim_create_autocmd('BufWinEnter', { buf = buf, callback = schedule })
  schedule()
end
return M
