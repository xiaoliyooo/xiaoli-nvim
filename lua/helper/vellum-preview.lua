local api = vim.api
local ns = api.nvim_create_namespace('telescope-vellum-preview')
local context = 100

local function render(buf, width)
  local max_width = require('vellum').config.max_width
  local theme = require('vellum.theme')
  if not theme.signature then
    theme.apply()
  end

  -- 预览不触发图片加载。
  local image = require('vellum.image')
  local renderer = require('vellum.render')
  local supported = image.supported
  image.supported = false
  local ok, lines, rows, margin, anchors = pcall(renderer.render, buf, width, max_width)
  image.supported = supported
  if not ok then
    return
  end

  api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  for row, marks in ipairs(rows) do
    for _, mark in ipairs(marks) do
      api.nvim_buf_set_extmark(buf, ns, row - 1, margin + mark[1], {
        end_col = margin + mark[2],
        hl_group = mark[3],
        priority = mark[4],
      })
    end
  end
  return lines, anchors
end

-- 按 Vellum 的块映射估算位置，折行后取块内最近的匹配。
local function target_row(lines, anchors, row, query)
  local target = 0
  for _, anchor in ipairs(anchors) do
    local src, src_count, dst, dst_count = unpack(anchor)
    if row < src then
      break
    end
    if row < src + src_count then
      local estimate = dst + math.floor((row - src) * dst_count / src_count)
      local best, distance = estimate, math.huge
      for pos = dst, math.min(dst + dst_count, #lines) - 1 do
        local delta = math.abs(pos - estimate)
        if delta < distance and lines[pos + 1]:lower():find(query, 1, true) then
          best, distance = pos, delta
        end
      end
      return best
    end
    target = dst + dst_count
  end
  return target
end

local function preview(buf, win, entry, query)
  local first = math.max(1, entry.lnum - context)
  local ok, lines = pcall(vim.fn.readfile, entry.path, '', entry.lnum + context)
  lines = ok and vim.list_slice(lines, first) or {}
  api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  if #lines == 0 then
    return
  end

  query = query:lower()
  local target = entry.lnum - first
  if api.nvim_buf_get_offset(buf, #lines) <= 64 * 1024 then
    local success, rendered, anchors = pcall(render, buf, api.nvim_win_get_width(win))
    if success and rendered and anchors then
      lines = rendered
      target = target_row(lines, anchors, target, query)
    end
  end
  target = math.min(target, #lines - 1)
  api.nvim_buf_set_extmark(buf, ns, target, 0, { line_hl_group = 'TelescopePreviewLine' })
  local start, stop = lines[target + 1]:lower():find(query, 1, true)
  if start and query ~= '' then
    local match = { end_col = stop, hl_group = 'TelescopeMatching', priority = 200 }
    api.nvim_buf_set_extmark(buf, ns, target, start - 1, match)
  end
  api.nvim_win_set_cursor(win, { target + 1, (start or 1) - 1 })
  api.nvim_win_call(win, function()
    vim.cmd('normal! zz')
  end)
end

return function(opts)
  local pending
  local get_query = opts.get_query or require('telescope.actions.state').get_current_line
  return require('telescope.previewers').new_buffer_previewer({
    title = opts.title,
    get_buffer_by_name = function()
      return 'vellum-preview'
    end,
    define_preview = function(self, entry)
      pending = entry
      local buf, win = self.state.bufnr, self.state.winid
      vim.defer_fn(function()
        if pending == entry and api.nvim_win_is_valid(win) and api.nvim_win_get_buf(win) == buf then
          preview(buf, win, entry, get_query())
        end
      end, 40)
    end,
  })
end
