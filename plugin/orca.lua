-- Loaded by Neovim at startup. The plugin itself (lua/orca) loads on first use.
vim.api.nvim_create_user_command('Orca', function() require('orca').open() end, { desc = 'Browse Orca bots, worktrees and agent sessions' })
vim.keymap.set('n', '<leader>o', '<cmd>Orca<CR>', { desc = '[O]rca bots, worktrees and agents' })
