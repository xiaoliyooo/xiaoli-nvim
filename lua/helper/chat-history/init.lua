local M = {}

M.agents = { 'claude', 'codex', 'opencode', 'agy' }

local root = vim.fn.stdpath('cache') .. '/chat-history'
local script = vim.fs.joinpath(vim.fs.dirname(debug.getinfo(1, 'S').source:sub(2)), 'export.lua')
local syncing = false

local function open_picker(agent)
  require('telescope.builtin').live_grep({
    prompt_title = 'AI 对话' .. (agent and ('（' .. agent .. '）') or ''),
    cwd = root,
    search_dirs = agent and { agent } or nil,
    glob_pattern = '*.md',
    -- 对话里常有超长的单行（粘贴的 JSON、日志），截断后列表更清爽
    additional_args = { '--max-columns=300', '--max-columns-preview' },
    -- 文件名末尾的 __<会话 id>.md 不显示
    path_display = function(_, path)
      return (path:gsub('__[^/]*%.md$', ''))
    end,
  })
  return require('telescope.actions.state').get_current_picker(vim.api.nvim_get_current_buf())
end

function M.search(agent)
  if agent and not vim.list_contains(M.agents, agent) then
    vim.notify('不支持的 agent：' .. agent, vim.log.levels.ERROR)
    return
  end
  if syncing then
    return
  end
  vim.fn.mkdir(agent and (root .. '/' .. agent) or root, 'p')
  local picker = open_picker(agent)
  if not picker then
    return
  end
  syncing = true

  -- 增量同步通常很快，超过 0.5 秒才提示（首次全量导出可能需要一分钟）
  vim.defer_fn(function()
    if syncing and vim.api.nvim_buf_is_valid(picker.prompt_bufnr) then
      vim.notify('正在同步 AI 对话记录…')
    end
  end, 500)

  vim.system(
    { vim.v.progpath, '-l', script, root, agent },
    { text = true },
    vim.schedule_wrap(function(res)
      syncing = false
      if res.code ~= 0 or res.stderr ~= '' then
        vim.notify('同步 AI 对话记录出错：\n' .. res.stderr, vim.log.levels.WARN)
      end
      -- 导出有变化时重跑当前查询，保留已输入的关键词。
      if res.stdout ~= '' and vim.api.nvim_buf_is_valid(picker.prompt_bufnr) then
        picker:refresh()
      end
    end)
  )
end

return M
