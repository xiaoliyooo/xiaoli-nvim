-- ToggleTerm → Kitty。Unicode 占位符由终端网格定位，普通内联图按浮窗位置绘制
local api = vim.api
local kitty = require('helper.kitty-images')
local tmux = require('helper.tmux-client')
local M = {}
local buffers = {}
local serial = 0
local function image_id()
  serial = (serial + 1) % 0xffffff
  return 0x56000000 + serial
end

-- Yazi 在 tmux 中重新探测外层终端时，libvterm 报告的型号会覆盖 Kitty
-- 仅回应发出指定探测的 Yazi，不把终端输出当成命令执行
local function yazi_probe(buf)
  local job = vim.b[buf].terminal_job_id
  if not job then
    return
  end
  local reply = '\27P>|kitty\27\\\27_Gi=278941603;OK\27\\' .. kitty.cell_report(kitty.cell_size())
  local argv = api.nvim_get_chan_info(job).argv
  if argv and argv[1] and vim.fs.basename(argv[1]) == 'yazi' then
    api.nvim_chan_send(job, reply)
  else
    tmux.info(buf, '#{pane_id}', function(id)
      tmux.reply(id, 'yazi', reply)
    end)
  end
end

-- 仅解码指定的光栅格式。Sixel 读取器需要能定位的普通文件
local converting = 0
local function convert(data, format, done)
  if converting >= 4 or vim.fn.executable('magick') ~= 1 or #data > 8 * 1024 * 1024 then
    return
  end
  local input = '-'
  if format == 'sixel' then
    local fd, path = vim.uv.fs_mkstemp(vim.fn.tempname() .. '.XXXXXX')
    if not fd then
      return
    end
    local written = vim.uv.fs_write(fd, data, 0)
    vim.uv.fs_close(fd)
    if written ~= #data then
      vim.uv.fs_unlink(path)
      return
    end
    input = path
  end
  local cmd = { 'magick', '-limit', 'memory', '96MiB', '-limit', 'map', '96MiB', '-limit', 'disk', '0' }
  vim.list_extend(cmd, { '-limit', 'width', '8192', '-limit', 'height', '8192', '-limit', 'time', '5' })
  vim.list_extend(
    cmd,
    { format .. ':' .. input .. '[0]', '-thumbnail', '1800x1200>', '-depth', '8', '-strip', 'png:-' }
  )
  converting = converting + 1
  vim.system(
    cmd,
    { stdin = input == '-' and data or nil, timeout = 6000 },
    vim.schedule_wrap(function(res)
      converting = converting - 1
      if input ~= '-' then
        vim.uv.fs_unlink(input)
      end
      if res.code == 0 and res.stdout and vim.startswith(res.stdout, '\137PNG') then
        done(res.stdout)
      end
    end)
  )
end

-- iTerm2 的分段协议用多个 OSC 1337 传输一张图，tmux 下尤其常见
local function iterm_stream()
  local current
  return function(seq, cursor)
    if vim.startswith(seq, '\27]1337;File=') then
      return seq, cursor
    end
    local header = seq:match('^\27%]1337;MultipartFile=(.*)$')
    if header then
      current = nil
      if #header < 4096 and (';' .. header .. ';'):find(';inline=1;', 1, true) then
        current = { meta = header, parts = {}, bytes = 0, cursor = cursor }
      end
      return
    end
    if not current then
      return
    end
    if seq == '\27]1337;FileEnd' then
      local complete = current
      current = nil
      return '\27]1337;File=' .. complete.meta .. ':' .. table.concat(complete.parts), complete.cursor
    end
    local part = seq:match('^\27%]1337;FilePart=([A-Za-z0-9+/=]+)$')
    if not part or current.bytes + #part > 10 * 1024 * 1024 or #current.parts >= 8192 then
      current = nil
      return
    end
    current.bytes = current.bytes + #part
    current.parts[#current.parts + 1] = part
  end
end

local function raster(seq, cursor, emit)
  local format, data, width
  if seq:match('^\27P[%d;]*q') and #seq < 8 * 1024 * 1024 then
    format, data = 'sixel', seq .. '\27\\'
  else
    local meta, b64 = seq:match('^\27%]1337;File=([^:]+):(.+)$')
    if not meta or #b64 > 10 * 1024 * 1024 or not (';' .. meta .. ';'):find(';inline=1;', 1, true) then
      return
    end
    local ok, bytes = pcall(vim.base64.decode, b64)
    if not ok then
      return
    end
    data = bytes
    width = tonumber((meta .. ';'):match('width=(%d+);'))
    if vim.startswith(data, '\137PNG\r\n\26\n') then
      format = 'png'
    elseif vim.startswith(data, '\255\216\255') then
      format = 'jpeg'
    elseif data:match('^GIF8[79]a') then
      format = 'gif'
    elseif data:match('^RIFF....WEBP') then
      format = 'webp'
    else
      return
    end
  end
  convert(data, format, function(png)
    local w, h = kitty.png_size(png)
    if w then
      emit({ f = 100, c = width, s = w, v = h }, vim.base64.encode(png), cursor)
    end
  end)
end

-- on_create 绑定通用渲染器。on_open 可补充一个识别函数，返回需要独立替换和清理的图片槽位
function M.attach(buf, classify)
  if not api.nvim_ui_send or not vim.env.KITTY_WINDOW_ID or vim.env.TMUX then
    return false
  end
  local state = buffers[buf]
  if state then
    state.classify = classify or state.classify
    return true
  end
  state = { classify = classify }
  buffers[buf] = state
  local images, used, order = {}, 0, 0
  local yazi, fallback
  local function alive()
    return buffers[buf] == state and api.nvim_buf_is_loaded(buf)
  end

  local function drop(key)
    local img = images[key]
    if not img then
      return
    end
    api.nvim_ui_send(kitty.delete(img.id))
    used = used - img.bytes
    images[key] = nil
    if img.slot then
      img.slot.current = nil
    end
    if key == fallback then
      fallback = nil
    end
  end

  local function hide(img)
    if img.placed then
      -- Yazi 补画的图片只撤销放置，保留占位符要用的数据
      api.nvim_ui_send(kitty.delete(img.id, img.opts.a == 'p'))
      img.placed = nil
    end
  end

  local function render(img)
    local win = vim.fn.bufwinid(buf)
    if win < 0 or not img.line then
      return hide(img)
    end
    local info = vim.fn.getwininfo(win)[1]
    -- screenpos 包含浮窗边框。TermRequest 的行从 1 开始、列从 0 开始
    local top = vim.fn.screenpos(win, info.topline, 1)
    local row, col = img.line - info.topline, img.col
    if top.row == 0 or row < 0 or row >= info.height or col < 0 or col >= info.width then
      return hide(img)
    end
    local opts = vim.deepcopy(img.opts)
    local cw, ch = kitty.cell_size()
    local w, h = cw or 8, ch or 16
    local ratio = opts.s and opts.v and opts.s / opts.v or 1
    local room = math.max(1, math.floor((info.height - row) * h * ratio / w))
    local width = opts.c or (opts.r and math.ceil(opts.r * h * ratio / w)) or (opts.s and math.ceil(opts.s / w)) or 48
    opts.c = math.max(1, math.min(width, info.width - col, room))
    if opts.r then
      opts.r = math.max(1, math.min(opts.r, info.height - row))
    end
    local pos = ('\27[%d;%dH'):format(top.row + row, top.col + col)
    local geometry = table.concat({ pos, opts.c, opts.r or 0, w, h }, ':')
    if img.placed == geometry then
      return
    end
    hide(img)
    if img.slot then
      img.slot.prepare(opts, cw, ch)
    end
    api.nvim_ui_send('\0277' .. pos .. kitty.packet(opts, img.id, img.data) .. '\0278')
    img.placed = geometry
  end

  -- 合并同一轮更新，等待 Neovim 算好浮窗位置。已替换或清除的图片不会被旧回调重新画出来
  local scheduled = false
  local function draw_visible()
    scheduled = false
    if not alive() then
      return
    end
    for _, img in pairs(images) do
      if not img.virtual then
        render(img)
      end
    end
  end
  local function redraw()
    if not scheduled then
      scheduled = true
      vim.schedule(draw_visible)
    end
  end

  -- Yazi 初次绘图时，有时 tmux 重绘会擦除首张预览的占位符
  -- 仅当预览框仍在且对应位置空白时，按同一张图片的 ID 补一个实体放置
  local function blank_preview(img)
    local win = vim.fn.bufwinid(buf)
    if win < 0 or img.line < 1 or img.col < 1 then
      return false
    end
    local l = api.nvim_buf_get_lines(buf, img.line - 1, img.line, false)[1]
    if not l then
      return false
    end
    local at = vim.fn.virtcol2col(win, img.line, img.col)
    return at > 0 and l:sub(at):match('^│ +│') ~= nil
  end
  local function check_preview(key, img)
    if images[key] ~= img or not blank_preview(img) then
      return
    end
    fallback = key
    img.virtual = false
    img.opts = { a = 'p', s = img.opts.s, v = img.opts.v }
    img.data = nil
    redraw()
  end
  local checking = false
  api.nvim_buf_attach(buf, false, {
    on_lines = function()
      if not fallback or checking then
        return
      end
      checking = true
      vim.defer_fn(function()
        checking = false
        if fallback and not blank_preview(images[fallback]) then
          drop(fallback)
        end
      end, 100)
    end,
  })

  local function emit(opts, data, cursor)
    if not alive() then
      return
    end
    local slot = state.classify and state.classify(opts)
    local key = slot or opts.i or ('%d,%d'):format(cursor[1], cursor[2])
    if opts.a == 'd' then
      if slot or (opts.i and (opts.d == 'i' or opts.d == 'I')) then
        drop(key)
      end
      -- 不把“删除全部”传出，以免清掉其他窗格及 image.nvim 的图片
      if fallback and opts.d == 'A' then
        drop(fallback)
      end
      return
    end
    if opts.a == 'p' then
      local source = images[key]
      if not source then
        return
      end
      if opts.U == 1 then
        api.nvim_ui_send(kitty.packet(opts, source.id))
        return
      end
      opts = vim.tbl_extend('force', source.opts, opts, { a = 'T' })
      data = source.data
    end
    if not data then
      return
    end
    drop(key)
    -- 占位符颜色编码了原始 ID，须保留。普通图片使用独立的 ID
    local virtual = opts.U == 1 or opts.a == 't'
    local id = virtual and opts.i or image_id()
    if not id or id == 0 then
      return
    end
    order = order + 1
    local img = {
      id = id,
      opts = opts,
      slot = slot,
      data = data,
      bytes = #data,
      order = order,
      virtual = virtual,
    }
    images[key] = img
    used = used + img.bytes
    while used > 32 * 1024 * 1024 or vim.tbl_count(images) > 48 do
      local oldest = key
      for k, v in pairs(images) do
        if v.order < images[oldest].order then
          oldest = k
        end
      end
      drop(oldest)
    end
    if slot then
      slot.current = { line = cursor[1], col = cursor[2], width = opts.c }
      function slot.current.move(line, col)
        if images[key] == img and (img.line ~= line or img.col ~= col) then
          img.line, img.col = line, col
          redraw()
        end
      end
      return slot.locate()
    end
    img.line, img.col = cursor[1], cursor[2]
    if not virtual then
      return redraw()
    end
    api.nvim_ui_send(kitty.packet(opts, id, data))
    if opts.U == 1 then
      img.data = nil
      if yazi and opts.C == 1 and not opts.c and opts.s and opts.v then
        vim.defer_fn(function()
          check_preview(key, img)
        end, 180)
      end
    end
  end
  -- 每次清空都重建解码器。异步转换只允许写回发起它的那一批图片
  local receive, stream
  local function clear()
    receive, stream = kitty.decoder(emit), iterm_stream()
    for key in pairs(images) do
      drop(key)
    end
  end

  clear()

  local function request(ev)
    local seq, cursor = ev.data.sequence, ev.data.cursor
    if seq == '\27_Gi=278941603,s=1,v=1,a=q,t=d,f=24;AAAA' then
      yazi = true
      return yazi_probe(buf)
    elseif vim.startswith(seq, '\27_G') then
      return receive(seq, cursor)
    elseif vim.startswith(seq, '\27]1337;') then
      seq, cursor = stream(seq, cursor)
    elseif not vim.startswith(seq, '\27P') then
      return
    end
    if seq then
      local started = receive
      raster(seq, cursor, function(...)
        if started == receive then
          emit(...)
        end
      end)
    end
  end

  api.nvim_create_autocmd('TermRequest', { buf = buf, callback = request })
  api.nvim_create_autocmd('BufWinLeave', {
    buf = buf,
    callback = function()
      for _, img in pairs(images) do
        hide(img)
        if img.slot then
          img.line, img.col = nil, nil
        end
      end
    end,
  })
  api.nvim_create_autocmd({ 'BufWinEnter', 'WinScrolled', 'VimResized' }, { buf = buf, callback = redraw })
  api.nvim_create_autocmd({ 'TermClose', 'BufWipeout' }, {
    buf = buf,
    callback = function()
      buffers[buf] = nil
      clear()
    end,
  })
  api.nvim_buf_create_user_command(buf, 'TermImagesClear', clear, { desc = '清除此终端的内联图片' })
  return true
end
return M
