local M = {}

-- 全局终端实例存储
_G.terminal_instances = _G.terminal_instances or {}

local Terminal = require('toggleterm.terminal').Terminal
local auto_keyboard = require('helper.auto-keyboard-layout')
local ai_cmd = require('helper.constant').ai_cmd
local tmux = require('helper.tmux-client')

local function project_dir()
  local cwd = vim.fn.getcwd()
  local result = vim.fn.systemlist({ 'git', '-C', cwd, 'rev-parse', '--show-toplevel' })

  if vim.v.shell_error == 0 and result[1] and result[1] ~= '' then
    return vim.fn.resolve(result[1])
  end

  return vim.fn.resolve(cwd)
end

local function tmux_session_name(dir)
  local basename = vim.fn.fnamemodify(dir, ':t'):gsub('[^%w_-]', '-')
  return basename .. '-' .. vim.fn.sha256(dir)
end

local function tmux_command()
  local dir = project_dir()
  local session = tmux_session_name(dir)
  return string.format('tmux new-session -A -s %s -c %s', vim.fn.shellescape(session), vim.fn.shellescape(dir))
end

local function is_typing(buf, win)
  return vim.api.nvim_get_current_win() == win and vim.api.nvim_get_current_buf() == buf and vim.fn.mode() == 't'
end

local function switch_tmux_input(buf, win, retried)
  tmux.info(buf, '#{pane_in_mode}:#{pane_current_command}', function(info)
    if not is_typing(buf, win) then
      return
    end
    -- 首次打开时 tmux 客户端可能还没连上已有会话。
    if info == '' and not retried then
      vim.defer_fn(function()
        if is_typing(buf, win) then
          switch_tmux_input(buf, win, true)
        end
      end, 80)
      return
    end

    -- 只看当前分屏的前台命令，排除 tmux 复制模式等不能直接输入的状态。
    local cmd = info:lower():gsub('%.exe$', ''):match('^0:(.+)$')
    if cmd and vim.list_contains(require('helper.chat-history').agents, cmd) then
      auto_keyboard.auto_switch_pinyin()
    else
      auto_keyboard.auto_switch_abc()
    end
  end)
end

-- on_open 可能早于 startinsert 生效，只处理本次展示后第一次进入终端输入模式。
local function on_terminal_input(term, callback)
  local buf, win = term.bufnr, term.window
  vim.api.nvim_create_autocmd('TermEnter', {
    buffer = buf,
    once = true,
    callback = function()
      if is_typing(buf, win) then
        callback(buf, win)
      end
    end,
  })
end

-- LazyGit 复用终端时可能保留横向偏移，只恢复左边界，不移动光标。
local function align_lazygit(win)
  vim.api.nvim_win_call(win, function()
    if vim.fn.winsaveview().leftcol ~= 0 then
      vim.fn.winrestview({ leftcol = 0 })
    end
  end)
end

-- 终端配置表
local terminal_configs = {
  lazygit = {
    count = 1,
    cmd = 'lazygit',
    extra_opts = {
      dir = 'git_dir',
      float_opts = {
        width = function()
          return math.max(vim.o.columns - 2, 1)
        end,
        height = function()
          return math.max(vim.o.lines - 2, 1)
        end,
      },
      env = {
        LG_CONFIG_FILE = os.getenv('HOME') .. '/.config/lazygit/config.yml',
      },
      close_on_exit = true,
      on_open = function(term)
        vim.schedule(function()
          if vim.api.nvim_get_current_win() ~= term.window then
            return
          end
          align_lazygit(term.window)
          if vim.api.nvim_get_mode().mode ~= 't' then
            vim.cmd('startinsert')
          end
        end)
      end,
    },
  },
  normal = {
    count = 2,
    cmd = tmux_command,
    extra_opts = {
      auto_scroll = false, -- 减少 tmux 分屏刷新时的光标闪烁
      float_opts = {
        width = function()
          return math.max(math.floor(vim.o.columns * 0.99), 1)
        end,
        height = function()
          return math.max(vim.o.lines - 2, 1)
        end,
      },
      on_open = function(term)
        on_terminal_input(term, switch_tmux_input)
        require('helper.musicfox-pane').attach(term.bufnr)
        local function bmap(lhs, rhs, desc)
          vim.keymap.set({ 't', 'n' }, lhs, rhs, { buf = term.bufnr, noremap = true, silent = true, desc = desc })
        end
        bmap('<C-f>', [[<C-\><C-n><cmd>lua require('helper.tmux-flash').flash_pick()<CR>]], 'Tmux Flash 字符跳转')
        bmap('<C-g>', [[<C-\><C-n><cmd>lua require('helper.tmux-flash').flash_line()<CR>]], 'Tmux Flash 行首跳转')
        bmap(
          '<C-\'>',
          [[<cmd>lua require('helper.tmux-flash').open_pane_scrollback()<CR>]],
          'Tmux 分屏会话热交换'
        )
        bmap('<C-;>', [[<cmd>lua require('helper.tmux-flash').focus_pane()<CR>]], 'Tmux 分屏标签聚焦')
        -- 向前台 Yazi 转发完整键码
        local function yazi_key(lhs, seq, desc)
          vim.keymap.set('t', lhs, function()
            local info = tmux.info(term.bufnr, '#{pane_current_command}:#{pane_in_mode}:#{pane_id}')
            local pane = info and info:match('^yazi:0:(%%%d+)$')
            if not pane then
              return lhs
            end
            tmux.reply(pane, 'yazi', seq)
            return ''
          end, { buf = term.bufnr, expr = true, desc = desc })
        end
        yazi_key('<D-p>', '\27[112;9u', 'Yazi 按名称搜索')
        yazi_key('<D-S-f>', '\27[102:70;10u', 'Yazi 按内容搜索')
        yazi_key('<C-S-t>', '\27[116:84;6u', 'Yazi 用 fzf 跳转目录')
        for _, lhs in ipairs({ '<D-u>', '<D-d>' }) do
          vim.keymap.set('t', lhs, function()
            require('helper.tmux-flash').scroll_app(lhs)
          end, { buf = term.bufnr, desc = 'Tmux 当前分屏滚动' })
        end
      end,
    },
  },
  opencode = {
    count = 4,
    cmd = 'opencode',
    extra_opts = {
      float_opts = {
        width = function()
          -- return math.floor(vim.o.columns * 0.9)
          return math.floor(vim.o.columns * 0.9)
        end,
        height = function()
          return math.floor(vim.o.lines * 0.9)
        end,
      },
      close_on_exit = true,
      on_open = function(term)
        on_terminal_input(term, auto_keyboard.auto_switch_pinyin)
        local opts = { buf = term.bufnr, noremap = true, silent = true }
        vim.keymap.set('n', '<C-e>', function()
          vim.api.nvim_chan_send(term.job_id, '\x1b[48;5u') -- Ctrl+0
        end, opts)
        vim.keymap.set('n', '<C-y>', function()
          vim.api.nvim_chan_send(term.job_id, '\x1b[57;5u') -- Ctrl+9
        end, opts)
      end,
    },
  },
}

local function close_all_float_terminals(exclude_key)
  for key, terminal in pairs(_G.terminal_instances) do
    if key == exclude_key then
      goto continue
    end

    if terminal and terminal:is_open() then
      local config = terminal_configs[key]
      local direction = config and config.extra_opts and config.extra_opts.direction or 'float'
      if direction == 'float' then
        terminal:close()
      end
    end

    ::continue::
  end
end

terminal_configs.normal.before_toggle = function()
  close_all_float_terminals('normal')
end

terminal_configs.lazygit.before_toggle = function()
  close_all_float_terminals('lazygit')
end

terminal_configs[ai_cmd].before_toggle = function()
  close_all_float_terminals(ai_cmd)
end

-- 动态创建终端的函数
local function create_terminal(count, cmd, extra_opts)
  local border = require('core.custom-style').border

  local opts = {
    count = count,
    direction = 'float',
    float_opts = {
      border = border,
    },
  }

  if cmd then
    opts.cmd = cmd
  end

  if extra_opts then
    opts = vim.tbl_deep_extend('force', opts, extra_opts)
  end

  local existing_on_open = opts.on_open
  local existing_on_close = opts.on_close

  opts.on_open = function(term)
    vim.diagnostic.enable(false, { bufnr = term.bufnr })
    vim.api.nvim_win_call(term.window, function()
      vim.wo.spell = false
      vim.wo.signcolumn = 'no'
      vim.api.nvim_win_set_cursor(term.window, { 1, 0 }) -- 重置终端左上角, 避免内容偏移
      pcall(vim.cmd, 'ColorizerDetachFromBuffer')
    end)

    local keymap_opts = { buf = term.bufnr, noremap = true, silent = true }
    local kitty_directions = {
      ['<S-Left>'] = 'left',
      ['<S-Down>'] = 'bottom',
      ['<S-Up>'] = 'top',
      ['<S-Right>'] = 'right',
    }
    for key, direction in pairs(kitty_directions) do
      local neighbor = 'neighbor:' .. direction
      vim.keymap.set('t', key, function()
        vim.system({ 'kitten', '@', 'focus-window', '--match', neighbor })
      end, keymap_opts)
    end

    if existing_on_open then
      existing_on_open(term)
    end
  end

  opts.on_close = function(term)
    if existing_on_close then
      existing_on_close(term)
    end
  end

  return Terminal:new(opts)
end

-- 创建或获取终端实例
function M.get_or_create_terminal(key, count, cmd, extra_opts)
  local current_dir
  if key == 'normal' or (key == 'lazygit' and extra_opts and extra_opts.dir == 'git_dir') then
    current_dir = project_dir()
  else
    current_dir = vim.fn.resolve(vim.fn.getcwd())
  end

  if _G.terminal_instances[key] and _G.terminal_instances[key].dir == current_dir then
    return _G.terminal_instances[key]
  end

  if _G.terminal_instances[key] then
    _G.terminal_instances[key]:shutdown()
  end

  local terminal_opts = vim.deepcopy(extra_opts or {})
  if key == 'normal' then
    terminal_opts.dir = current_dir
  end

  -- 创建新的终端实例
  local terminal_cmd = type(cmd) == 'function' and cmd() or cmd
  local terminal = create_terminal(count, terminal_cmd, terminal_opts)
  _G.terminal_instances[key] = terminal

  return terminal
end

function M.recreate_all_terminals()
  for key, terminal in pairs(_G.terminal_instances) do
    if terminal then
      if terminal:is_open() then
        terminal:close()
      end

      -- 销毁终端实例
      if terminal.shutdown then
        terminal:shutdown()
      end
    end
  end

  _G.terminal_instances = {}
end

function M.setup_resize_autocmd()
  local group = vim.api.nvim_create_augroup('ToggleTermResize', { clear = true })

  -- PTY 异步重绘可能发生在 on_open 之后，只校正 LazyGit 终端模式下的横向滚动。
  vim.api.nvim_create_autocmd('WinScrolled', {
    group = group,
    callback = function()
      local term = _G.terminal_instances.lazygit
      if not term or term.window ~= vim.api.nvim_get_current_win() or vim.fn.mode() ~= 't' then
        return
      end
      local delta = vim.v.event[tostring(term.window)]
      if delta and delta.leftcol > 0 then
        align_lazygit(term.window)
      end
    end,
  })

  vim.api.nvim_create_autocmd('VimResized', {
    group = group,
    callback = function()
      local ui = require('toggleterm.ui')
      for key, term in pairs(_G.terminal_instances or {}) do
        if term and term:is_open() and term:is_float() then
          ui.update_float(term)

          if key == 'lazygit' and term.job_id then
            local width = vim.api.nvim_win_get_width(term.window)
            local height = vim.api.nvim_win_get_height(term.window)
            pcall(vim.fn.jobresize, term.job_id, width, height)
            pcall(vim.api.nvim_chan_send, term.job_id, 'R')
            align_lazygit(term.window)
          end
        end
      end
      vim.cmd('redraw!')
    end,
    desc = 'Resize toggleterm floats after Kitty window resize',
  })
end

-- 通用终端切换函数
local function toggle_terminal(key)
  local config = terminal_configs[key]
  if not config then
    vim.notify('终端配置 \'' .. key .. '\' 不存在', vim.log.levels.ERROR)
    return
  end

  if config.before_toggle then
    config.before_toggle()
  end

  local term = M.get_or_create_terminal(key, config.count, config.cmd, config.extra_opts)
  if key == 'lazygit' or term:is_open() then
    auto_keyboard.auto_switch_abc()
  end
  term:toggle()
end

-- 普通终端
function M.toggle_normal_term()
  toggle_terminal('normal')
end

-- Lazygit 终端
function M.toggle_lazygit()
  local result = vim.fn.systemlist('git rev-parse --is-inside-work-tree')
  local in_git = vim.v.shell_error == 0 and result[1] == 'true'
  terminal_configs.lazygit.extra_opts.dir = in_git and 'git_dir' or vim.fn.getcwd()
  toggle_terminal('lazygit')
end

-- Ai 终端
function M.toggle_ai()
  toggle_terminal(ai_cmd)
end

-- 设置全局函数
function M.setup_global_functions()
  M.recreate_all_terminals()
  _G._NORMAL_TERM_TOGGLE = M.toggle_normal_term
  _G._LAZYGIT_TOGGLE = M.toggle_lazygit
  _G._AI_TOGGLE = M.toggle_ai
end

-- 初始化
function M.init_and_warmup()
  M.setup_global_functions()
  M.setup_resize_autocmd()
end

return M
