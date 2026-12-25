-- terminal

return {
  {
    'akinsho/toggleterm.nvim',
    version = '*',
    build = 'brew install lazygit',
    event = 'VeryLazy',
    config = function()
      require('toggleterm').setup({
        direction = 'float',
        persist_mode = false,
        on_create = function(term)
          require('helper.terminal-images').attach(term.bufnr)
        end,
        float_opts = {
          border = 'double',
        },
      })

      local terminal_helper = require('helper.toggleterm')

      terminal_helper.init_and_warmup()

      -- vim.keymap.set({ 'n', 'i', 't' }, '<D-a>', '<cmd>lua _AI_TOGGLE()<CR>', {
      --   noremap = true,
      --   silent = true,
      --   desc = '切换 Ai 终端',
      -- })

      local function map_toggle(keys, cmd, desc)
        local opts = { silent = true, desc = desc }
        -- 仅在终端输入模式下先退出，让 TermLeave 在旧终端触发
        local terminal_cmd = [[<C-\><C-n>]] .. cmd
        for _, lhs in ipairs(keys) do
          vim.keymap.set({ 'n', 'i' }, lhs, cmd, opts)
          vim.keymap.set('t', lhs, terminal_cmd, opts)
        end
      end

      map_toggle({ '<D-a>', '<D-j>' }, '<cmd>lua _NORMAL_TERM_TOGGLE()<CR>', '切换普通终端')
      map_toggle({ '<D-S-g>' }, '<cmd>lua _LAZYGIT_TOGGLE()<CR>', '切换 Lazygit')

      local opencode_helper = require('helper.opencode')
      vim.keymap.set('v', 'go', function()
        vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<Esc>', true, false, true), 'x', false)
        opencode_helper.send_selection()
      end, {
        noremap = true,
        silent = true,
        nowait = true,
        desc = '发送选中内容到 opencode',
      })

      vim.keymap.set('n', 'go', function()
        opencode_helper.send_file()
      end, {
        noremap = true,
        silent = true,
        nowait = true,
        desc = '发送当前文件到 opencode',
      })

      vim.keymap.set('v', 'ga', function()
        vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<Esc>', true, false, true), 'x', false)
        opencode_helper.send_selection_with_prompt()
      end, {
        noremap = true,
        silent = true,
        nowait = true,
        desc = '发送选中内容+提示到 opencode',
      })
    end,
  },
}
