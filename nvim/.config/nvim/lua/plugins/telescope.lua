return {
    {
        "BurntSushi/ripgrep",
    },
    {
        "sharkdp/fd",
    },
    {
        "nvim-telescope/telescope.nvim",
        tag = "v0.2.2",
        dependencies = "nvim-lua/plenary.nvim",
        config = function()
            local telescope = require('telescope')
            telescope.setup({
                defaults = {
                    -- Search hidden files (e.g. .github/) with grep pickers, but skip .git/
                    vimgrep_arguments = {
                        "rg", "--color=never", "--no-heading", "--with-filename",
                        "--line-number", "--column", "--smart-case",
                        "--hidden", "--glob", "!**/.git/*",
                    },
                },
                pickers = {
                    find_files = {
                        hidden = true
                    },
                },
            })

            local builtin = require('telescope.builtin')
            vim.keymap.set('n', '<leader>pf', builtin.find_files, {})
            vim.keymap.set('n', '<leader>pp', builtin.git_files, {})
            vim.keymap.set('n', '<leader>ps', function()
                builtin.grep_string({ search = vim.fn.input("Grep > ") })
            end)
        end,
    },
}
