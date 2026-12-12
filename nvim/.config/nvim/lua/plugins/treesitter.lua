-- nvim-treesitter `main` branch: it only installs parsers/queries; highlighting
-- is started with nvim's built-in vim.treesitter.start(). Needs the
-- tree-sitter CLI (brew install tree-sitter-cli).
local parsers = {
    "gitignore", "c", "cpp", "html", "css", "scss", "javascript", "typescript",
    "tsx", "json", "latex", "xml", "yaml", "glsl", "lua", "ssh_config", "vim",
    "vimdoc", "query", "markdown", "markdown_inline",
}

local max_filesize = 100 * 1024 -- 100 KB: skip treesitter on large files

return {
    {
        "nvim-treesitter/nvim-treesitter",
        branch = "main",
        lazy = false,
        build = ":TSUpdate",
        config = function()
            local ts = require("nvim-treesitter")
            ts.install(parsers)

            vim.api.nvim_create_autocmd("FileType", {
                group = vim.api.nvim_create_augroup("TreesitterStart", {}),
                callback = function(args)
                    local ok, stats = pcall(vim.uv.fs_stat, vim.api.nvim_buf_get_name(args.buf))
                    if ok and stats and stats.size > max_filesize then
                        return
                    end
                    local lang = vim.treesitter.language.get_lang(args.match)
                    if not lang then
                        return
                    end
                    -- Install missing parsers on demand (replaces auto_install).
                    if not vim.list_contains(ts.get_installed(), lang)
                        and vim.list_contains(ts.get_available(), lang) then
                        ts.install(lang)
                        return
                    end
                    pcall(vim.treesitter.start, args.buf, lang)
                end,
            })
        end,
    },
}
