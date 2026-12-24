local conf = require('telescope.config').values
local finders = require('telescope.finders')
local make_entry = require('telescope.make_entry')
local pickers = require('telescope.pickers')
local sorters = require('telescope.sorters')

local function grep_previewer(opts, get_query)
  local default = conf.grep_previewer(opts)
  local markdown = require('helper.vellum-preview')({ get_query = get_query })
  local active = default
  return require('telescope.previewers').Previewer:new({
    title = default:title(),
    dyn_title = function(_, entry)
      return default:title(entry, true)
    end,
    -- 预览缓冲区异步切换，跳过过期的选中项。
    preview_fn = vim.schedule_wrap(function(_, entry, status)
      local win = status.layout and status.layout.preview
      if not win or not vim.api.nvim_win_is_valid(win.winid) or status.picker:get_selection() ~= entry then
        return
      end
      local ft = vim.filetype.match({ filename = entry.filename:lower() })
      active = ft == 'markdown' and markdown or default
      active:preview(entry, status)
    end),
    scroll_fn = function(_, direction)
      active:scroll_fn(direction)
    end,
    scroll_horizontal_fn = function(_, direction)
      active:scroll_horizontal_fn(direction)
    end,
    teardown = function()
      markdown:teardown()
      default:teardown()
    end,
  })
end

return function(opts)
  opts = opts or {}
  opts.cwd = require('helper.cwd').get_package_json_root()

  opts.shortcuts = opts.shortcuts
    or {
      ['v'] = '*.vue',
      ['vue'] = '*.vue',
      ['t'] = '*.ts',
      ['ts'] = '*.ts',
      ['n'] = '*.{vue,ts,css,scss}',
    }
  opts.pattern = opts.pattern or '%s'

  local query = ''
  local custom_grep = finders.new_async_job({
    command_generator = function(prompt)
      if not prompt or prompt == '' then
        return nil
      end

      local glob
      query, glob = unpack(vim.split(prompt, '  ', { plain = true }))
      local args = { 'rg', '-e', query }
      if glob then
        vim.list_extend(args, { '-g', string.format(opts.pattern, opts.shortcuts[glob] or glob) })
      end

      return vim.list_extend(args, {
        '--fixed-strings',
        '--color=never',
        '--no-heading',
        '--with-filename',
        '--line-number',
        '--column',
        '--ignore-case',
        '--hidden',
        '--no-ignore',
        '--ignore-file',
        vim.fn.stdpath('config') .. '/.rgignore',
      })
    end,
    entry_maker = make_entry.gen_from_vimgrep(opts),
    cwd = opts.cwd,
  })

  pickers
    .new(opts, {
      debounce = 0,
      prompt_title = 'Live Grep (with shortcuts)',
      finder = custom_grep,
      previewer = grep_previewer(opts, function()
        return query
      end),
      sorter = sorters.highlighter_only(opts),
    })
    :find()
end
