-- Kitty 图形协议的内联静态图片。只传输像素数据，不接受路径、共享内存或任意控制序列
local M = {}
local start, finish = '\27_G', '\27\\'
local max_bytes = 12 * 1024 * 1024
local fields = { 'f', 's', 'v', 'c', 'r', 'X', 'Y', 'x', 'y', 'w', 'h', 'p', 'U', 'o' }

-- 读取外层 Kitty 的实际像素，内层 PTY 只能提供 tmux 的默认比例
function M.cell_size()
  local ok, ffi = pcall(require, 'ffi')
  if not ok then
    return
  end
  local request = ({ OSX = 0x40087468, Linux = 0x5413 })[ffi.os]
  if not request then
    return
  end
  pcall(ffi.cdef, 'int ioctl(int, unsigned long, ...);')
  local size = ffi.new('unsigned short[4]')
  if ffi.C.ioctl(1, request, size) ~= 0 or size[0] == 0 or size[1] == 0 then
    return
  end
  local w, h = math.floor(size[2] / size[1] + 0.5), math.floor(size[3] / size[0] + 0.5)
  if w > 0 and h > 0 then
    return w, h
  end
end

-- CSI 6 ; 高 ; 宽 t，报告终端字符格尺寸
function M.cell_report(w, h)
  return w and h and ('\27[6;%d;%dt'):format(h, w) or ''
end

function M.png_size(prefix)
  if #prefix < 24 or prefix:sub(1, 8) ~= '\137PNG\r\n\26\n' or prefix:sub(13, 16) ~= 'IHDR' then
    return
  end
  local function dimension(i)
    local a, b, c, d = prefix:byte(i, i + 3)
    return ((a * 256 + b) * 256 + c) * 256 + d
  end
  local w, h = dimension(17), dimension(21)
  if w > 0 and h > 0 and w <= 16384 and h <= 16384 and w * h <= 32000000 then
    return w, h
  end
end

local function parse(header)
  if #header > 512 then
    return
  end
  local opts = {}
  for item in header:gmatch('[^,]+') do
    local key, value = item:match('^(%a)=(%-?%d+)$')
    if key then
      value = tonumber(value)
      if value < 0 and key ~= 'z' or value > 4294967295 then
        return
      end
    else
      key, value = item:match('^(%a)=(%a)$')
      if not key or not ('atod'):find(key, 1, true) then
        return
      end
    end
    opts[key] = value
  end
  if (opts.t and opts.t ~= 'd') or (opts.o and opts.o ~= 'z') then
    return
  end
  if opts.U and opts.U > 1 then
    return
  end
  if opts.f and opts.f ~= 24 and opts.f ~= 32 and opts.f ~= 100 then
    return
  end
  if (opts.c or 0) > 4096 or (opts.r or 0) > 4096 or (opts.s or 0) > 16384 or (opts.v or 0) > 16384 then
    return
  end
  if (opts.s or 0) * (opts.v or 0) > 32000000 then
    return
  end
  return opts
end

function M.delete(id, keep_data)
  return start .. ('a=d,d=%s,i=%d,q=2'):format(keep_data and 'i' or 'I', id) .. finish
end

-- 统一分块。新版本 icat 会发送超过 4096 字节的块
function M.packet(opts, id, data)
  local args = { 'a=' .. (opts.a or 'T'), 'q=2', 'i=' .. id, 'C=1' }
  if opts.U ~= 1 then
    args[#args + 1] = 'z=-1'
  end
  for _, k in ipairs(fields) do
    if opts[k] then
      args[#args + 1] = k .. '=' .. opts[k]
    end
  end
  local head = table.concat(args, ',')
  if not data then
    return start .. head .. finish
  end
  local parts = {}
  for pos = 1, #data, 4096 do
    local prefix = pos == 1 and head .. ',' or ''
    local more = pos + 4095 < #data and '1' or '0'
    parts[#parts + 1] = start .. prefix .. 'm=' .. more .. ';' .. data:sub(pos, pos + 4095) .. finish
  end
  return table.concat(parts)
end

-- 一个终端缓冲区只维护一个未完成的分块传输，完整校验后一次性写给 Kitty
function M.decoder(emit)
  local pending
  return function(seq, cursor)
    local header, data = seq:match('^\27_G([^;]*);?(.*)$')
    if not header then
      return
    end
    local opts = parse(header)
    if not opts or #data > max_bytes or data:find('[^A-Za-z0-9+/=]') then
      pending = nil
      return
    end
    if opts.a == 'd' or opts.a == 'p' then
      pending = nil
      emit(opts, nil, cursor)
      return
    end
    if
      pending
      and not (opts.i or opts.f or opts.s or opts.v or opts.t or opts.U)
      and (not opts.a or opts.a == pending.opts.a)
    then
      pending.len = pending.len + #data
      if pending.len > max_bytes or #pending.chunks >= 4096 then
        pending = nil
        return
      end
      table.insert(pending.chunks, data)
    else
      pending = nil
      if opts.a ~= 'T' and opts.a ~= 't' then
        return
      end
      if (opts.U == 1 or opts.a == 't') and (not opts.i or opts.i == 0) then
        return
      end
      if opts.f == 100 then
        if not vim.startswith(data, 'iVBORw0KGgo') then
          return
        end
      elseif not opts.s or not opts.v or opts.s == 0 or opts.v == 0 then
        return
      end
      pending = { opts = opts, chunks = { data }, len = #data, cursor = cursor }
    end
    if opts.m == 1 then
      return
    end
    local full = pending
    pending = nil
    -- kitten icat 可省略末尾填充
    if full.len == 0 or full.len % 4 == 1 then
      return
    end
    local payload = table.concat(full.chunks) .. string.rep('=', -full.len % 4)
    if full.opts.f == 100 then
      local ok, prefix = pcall(vim.base64.decode, payload:sub(1, 32))
      if not ok then
        return
      end
      local w, h = M.png_size(prefix)
      if not w then
        return
      end
      full.opts.s, full.opts.v = w, h
    end
    emit(full.opts, payload, full.cursor)
  end
end

return M
