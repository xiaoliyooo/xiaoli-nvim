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

-- 列号按屏幕字符计算，extmark 的起止位置按字节计算
local function song_row(win, line, lnum, p, title)
  if not line:find(title, 1, true) then
    return
  end
  local first = vim.fn.virtcol2col(win, lnum, p.left + 1)
  if first < 1 then
    return
  end
  local part = line:sub(first)
  local at = part:match('^%s*%d+%. ()') or part:match('^%s*=>%s+%d+%. ()')
  if not at or part:sub(at, at + #title - 1) ~= title then
    return
  end
  if vim.fn.strdisplaywidth(part:sub(1, at + #title - 1)) > p.width then
    return
  end
  local rest = part:sub(at + #title)
  local artist = rest:match('^ (.*)') or rest:match('^(.*)')
  if not artist then
    return
  end
  local col = first + at - 2
  return { row = lnum - 1, col = col, last = col + #title }, vim.trim(artist)
end

local function position(win, lines, top, p)
  if not (lines[p.top + 1] or ''):match('musicfox .- %[%d+/%d+%]') then
    return
  end
  local title, artist = p.title:match('^(.+) %- (.+)$')
  if not title then
    return
  end
  local matches = {}
  for y = p.top + 2, math.min(#lines, p.top + p.height - 2) do
    local hit, after = song_row(win, lines[y], top + y - 1, p, title)
    if hit then
      if vim.startswith(after, artist) then
        return hit
      end
      -- 滚动的歌手名只显示一部分，只接受唯一匹配
      local excerpt = after:match('^(.-)') or after
      local text = vim.trim(excerpt:match('^(.-)  ') or excerpt)
      if #text > 1 and (artist .. '  ·  ' .. artist):find(text, 1, true) then
        matches[#matches + 1] = hit
      end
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
    local count = line:match('musicfox %S+ %[(%d+/%d+)%]')
    if count then
      local titles = {}
      for name in (lines[i - 1] or ''):gmatch(' %[%d+%] (.-) ') do
        titles[#titles + 1] = name
      end
      headers[#headers + 1] = i .. ':' .. count .. ':' .. table.concat(titles, '|') .. ':' .. width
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
  api.nvim_set_hl(0, 'MusicfoxPlaying', { fg = '#70E1B3', bold = true, underline = true, default = true })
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
      signature, cache = key, {}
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
  api.nvim_create_autocmd('BufWinEnter', { buffer = buf, callback = schedule })
  schedule()
end
return M
