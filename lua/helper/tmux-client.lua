-- 用 Neovim 终端的 PTY 区分连接到同一 tmux 服务的多个客户端
local M = {}

-- 交互命令同步取值，图片和播放状态通过回调异步获取
function M.info(buf, format, callback)
  local job = vim.b[buf].terminal_job_id
  local tty = job and vim.api.nvim_get_chan_info(job).pty
  if not tty or tty == '' then
    return
  end
  tty = '/dev/' .. tty:gsub('^/dev/', '')
  if not tty:match('^/dev/[%w/]+$') then
    return
  end

  local cmd = { 'tmux', 'list-clients', '-f', '#{==:#{client_tty},' .. tty .. '}', '-F', format }
  local opts = { text = true, timeout = 1000 }
  local function output(res)
    if res.code == 0 and res.stdout ~= '' then
      return (res.stdout:gsub('[\r\n]+$', ''))
    end
  end
  if not callback then
    return output(vim.system(cmd, opts):wait())
  end
  local function done(result)
    if vim.api.nvim_buf_is_loaded(buf) and vim.b[buf].terminal_job_id == job then
      callback(output(result) or '')
    end
  end
  vim.system(cmd, opts, vim.schedule_wrap(done))
end

-- 声明一次字段名及类型，用同一顺序生成并解析 tmux 输出
local function number(s)
  return tonumber(s) or 0
end
local function flag(s)
  return number(s) > 0
end
local fields = {
  { 'id', 'pane_id' },
  { 'index', 'pane_index', number },
  { 'active', 'pane_active', flag },
  { 'left', 'pane_left', number },
  { 'top', 'pane_top', number },
  { 'width', 'pane_width', number },
  { 'height', 'pane_height', number },
  { 'status', 'status' },
  { 'status_pos', 'status-position' },
  { 'win_offset_x', 'window_offset_x', number },
  { 'win_offset_y', 'window_offset_y', number },
  { 'in_mode', 'pane_in_mode', flag },
  { 'scroll_pos', 'scroll_position', number },
  { 'cmd', 'pane_current_command' },
  { 'cwd', 'pane_current_path' },
  { 'session', 'session_name' },
  { 'origin_pane', '@origin_pane' },
  { 'view_tmpfile', '@view_tmpfile' },
  { 'cell_w', 'window_cell_width', number },
  { 'cell_h', 'window_cell_height', number },
  { 'zoomed', 'window_zoomed_flag', flag },
  { 'dead', 'pane_dead', flag },
  { 'input_off', 'pane_input_off', flag },
  { 'synchronized', 'pane_synchronized', flag },
  { 'title', 'pane_title' },
}
local names = {}
for i, field in ipairs(fields) do
  names[i] = field[2]
end
local pane_format = '#{P:#{' .. table.concat(names, '}\t#{') .. '}\n}'

local function parse_panes(raw)
  local list, active = {}, nil
  for line in raw:gmatch('[^\r\n]+') do
    local values = vim.split(line, '\t', { plain = true })
    if #values >= #fields and values[1]:match('^%%%d+$') then
      local pane = {}
      -- 最后一个字段是标题，保留其中的制表符
      values[#fields] = table.concat(values, '\t', #fields)
      for i, field in ipairs(fields) do
        local key, _, parse = unpack(field)
        pane[key] = values[i]
        if parse then
          pane[key] = parse(values[i])
        end
      end
      list[#list + 1] = pane
      if pane.active then
        active = pane
      end
    end
  end
  -- #{P:...} 按创建顺序遍历，按编号排序才能保留原有的跳转标签
  table.sort(list, function(a, b)
    return a.index < b.index
  end)
  return list, active or list[1]
end

function M.panes(buf, callback)
  if callback then
    return M.info(buf, pane_format, function(raw)
      callback(parse_panes(raw))
    end)
  end
  return parse_panes(M.info(buf, pane_format) or '')
end

-- 查询和发送之间进程可能已经退出。让 tmux 再次检查前台程序和复制模式
function M.reply(id, app, data, pane)
  if not id:match('^%%%d+$') or not app:match('^%w+$') then
    return
  end
  local condition = '#{&&:#{==:#{pane_current_command},' .. app .. '},#{==:#{pane_in_mode},0}}'
  if pane then
    local size = ('#{==:#{pane_width}x#{pane_height}/#{pane_synchronized},%dx%d/0}'):format(pane.width, pane.height)
    condition = '#{&&:' .. condition .. ',' .. size .. '}'
  end
  local bytes = data:gsub('.', function(c)
    return (' %02x'):format(c:byte())
  end)
  vim.system({ 'tmux', 'if-shell', '-F', '-t', id, condition, 'send-keys -t ' .. id .. ' -H' .. bytes })
end

return M
