-- 仅处理 ToggleTerm 中的 Musicfox 封面，播放行颜色由播放器渲染。
local M = {}
local tmux = require('helper.tmux-client')
local kitty = require('helper.kitty-images')
local api = vim.api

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

function M.attach(buf)
  if vim.b[buf].musicfox_cover_attached or not require('helper.terminal-images').attach(buf, image_slot) then
    return
  end
  vim.b[buf].musicfox_cover_attached = true
  -- 只在终端首次连接时检查一次，正常切歌、暂停和重开浮窗都由通用渲染器处理
  vim.defer_fn(function()
    recover_cover(buf)
  end, 600)
end
return M
