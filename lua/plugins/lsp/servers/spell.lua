return function()
  vim.lsp.config('cspell_ls', {
    -- 只检查有文件名的普通缓冲区，避免终端的拼写诊断导致 lazygit 边框偏移
    -- 复现方式：打开vim后 cmd j 打开normal终端瞬间 cmd shift g 打开lazygit 终端，lazygit边框概率向左偏移
    root_dir = function(buf, on_dir)
      if vim.bo[buf].buftype == '' and vim.api.nvim_buf_get_name(buf) ~= '' then
        on_dir()
      end
    end,
  })
  vim.lsp.enable('cspell_ls')
end
