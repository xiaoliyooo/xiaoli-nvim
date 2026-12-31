local M = {}
local api = vim.api
local tmux = require('helper.tmux-client')
local kitty = require('helper.kitty-images')
local images = require('helper.terminal-images')

local function visible_panes(buf, cover, callback)
  if vim.fn.bufwinid(buf) < 0 then
    return
  end
  local img = cover.current
  tmux.panes(buf, function(list)
    local win = vim.fn.bufwinid(buf)
    if win < 0 or cover.current ~= img then
      return
    end
    local info = vim.fn.getwininfo(win)[1]
    local visible = {}
    for _, p in ipairs(list) do
      if p.cmd == 'musicfox' and not p.dead and (not p.zoomed or p.active) then
        local status = p.status == 'off' and 0 or tonumber(p.status) or 1
        p.line = info.topline + p.top - p.win_offset_y + (p.status_pos == 'top' and status or 0)
        p.col = p.left - p.win_offset_x
        if p.col < info.width and p.line <= info.botline and p.width > 0 and p.height > 0 then
          visible[#visible + 1] = p
        end
      end
    end
    callback(visible)
  end)
end

local function playback_visible(buf, p)
  if p.width < 76 or p.height < 16 or p.cell_w <= 0 or p.cell_h <= 0 then
    return false
  end
  local start = p.line - 1
  for _, line in ipairs(api.nvim_buf_get_lines(buf, start, start + p.height, false)) do
    local index = line:find('音量%s+%d+%%') or line:find('Volume%s+%d+%%')
    if index then
      local col = vim.fn.strdisplaywidth(line:sub(1, index - 1))
      if col >= p.col and col < p.col + p.width then
        return true
      end
    end
  end
  return false
end

-- 重连后，歌单页靠行列数触发重绘，播放页靠字符格比例
local function recover_cover(buf, cover)
  if cover.current then
    return
  end
  visible_panes(buf, cover, function(list)
    for _, p in ipairs(list) do
      if not (p.in_mode or p.input_off or p.synchronized) then
        local report = ('\27[8;%d;%dt'):format(p.height, p.width)
        local w, h = kitty.cell_size()
        if w and h and p.cell_h * w ~= h * p.cell_w and playback_visible(buf, p) then
          report = kitty.cell_report(p.cell_w, p.cell_h) .. kitty.cell_report(w, h)
        end
        return tmux.reply(p.id, 'musicfox', report, p)
      end
    end
  end)
end

-- 用进度时间所在列识别同名窗格互换
local function layout_key(buf, border, footer)
  local title = api.nvim_buf_get_lines(buf, border, border + 1, false)[1] or ''
  local line = api.nvim_buf_get_lines(buf, footer, footer + 1, false)[1] or ''
  local start = line:find('%d+:%d%d%s*/%s*%d+:%d%d')
  return title .. '\n' .. (start and vim.fn.strdisplaywidth(line:sub(1, start - 1)) or -1)
end

local function follow_cover(buf, cover)
  local anchor, border, footer, layout

  function cover.locate(check_layout)
    local img = cover.current
    if not img then
      return
    end
    local key = border and layout_key(buf, border, footer)
    if check_layout and key == layout then
      return
    end
    layout = key
    local request = (img.request or 0) + 1
    img.request = request
    visible_panes(buf, cover, function(list)
      if img.request ~= request then
        return
      end
      for _, p in ipairs(list) do
        local dy, dx = img.line - p.line, img.col - p.col
        local inside = dy >= 0 and dy < p.height and dx >= 0 and dx + img.width <= p.width
        if not img.bound and inside then
          anchor = { id = p.id, dy = dy, dx = dx }
        end
        if anchor and anchor.id == p.id and (img.bound or inside or #list == 1) then
          img.bound = true
          local top, bottom = math.max(0, p.line - 2), p.line + p.height - 2
          if border ~= top or footer ~= bottom then
            border, footer = top, bottom
            layout = layout_key(buf, border, footer)
          end
          if anchor.dy >= p.height or anchor.dx + img.width > p.width then
            return img.move()
          end
          return img.move(p.line + anchor.dy, p.col + anchor.dx)
        end
      end
      img.move()
      if request == 1 then
        vim.defer_fn(function()
          if img == cover.current and img.request == request then
            cover.locate()
          end
        end, 120)
      end
    end)
  end

  function cover.prepare(opts, w, h)
    if not w or not h then
      return
    end
    opts.Y = math.floor((-(opts.c * w) % h) / 2)
    local img = cover.current
    if img.cw ~= w or img.ch ~= h then
      img.cw, img.ch = w, h
      tmux.reply(anchor.id, 'musicfox', kitty.cell_report(w, h))
    end
  end

  local pending
  api.nvim_buf_attach(buf, false, {
    on_lines = function(_, _, _, first, _, last)
      if not pending and cover.current and border and first <= border and border < last then
        pending = vim.defer_fn(function()
          pending = nil
          cover.locate(true)
        end, 50)
      end
    end,
  })
  api.nvim_create_autocmd('BufWinEnter', {
    buf = buf,
    callback = function()
      cover.locate()
    end,
  })
end

function M.attach(buf)
  if vim.b[buf].musicfox_cover_attached then
    return
  end
  local cover = {}
  local function image_slot(opts)
    if opts.q ~= 2 then
      return
    end
    if opts.a == 'd' and opts.d == 'a' and not opts.i then
      return cover
    end
    if opts.a ~= 'T' or opts.f ~= 100 or opts.t ~= 'd' then
      return
    end
    if not opts.i or not opts.z or opts.r or opts.U or opts.s ~= 320 or opts.v ~= 320 then
      return
    end
    if opts.c and opts.c > 0 and opts.c <= 320 then
      return cover
    end
  end
  if images.attach(buf, image_slot) then
    vim.b[buf].musicfox_cover_attached = true
    follow_cover(buf, cover)
    vim.defer_fn(function()
      recover_cover(buf, cover)
    end, 600)
  end
end
return M
