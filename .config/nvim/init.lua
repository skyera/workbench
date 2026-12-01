-- bootstrap lazy.nvim
local lazypath = vim.fn.stdpath("data") .. "/lazy/lazy.nvim"
local LAZY_REPO_URL = "https://github.com/folke/lazy.nvim.git"

-- Clones lazy.nvim into `lazypath`. On failure, shows git's own output and
-- exits nvim: every later step needs lazy.nvim, so continuing would only end
-- in an unclear "module 'lazy' not found" error.
local function clone_lazy_or_exit()
  local git_output = vim.fn.system({
    "git",
    "clone",
    "--filter=blob:none",
    "--branch=stable", -- latest stable release
    LAZY_REPO_URL,
    lazypath,
  })
  if vim.v.shell_error == 0 then
    return
  end

  vim.api.nvim_echo({
    { "Failed to clone lazy.nvim from " .. LAZY_REPO_URL .. ":\n", "ErrorMsg" },
    { git_output, "WarningMsg" },
    { "\nCheck your network and that git works, then restart nvim.\n" },
  }, true, {})

  -- Keep the message on screen until a key press; headless runs have no
  -- screen and nobody to press a key, so they exit at once.
  local has_ui = #vim.api.nvim_list_uis() > 0
  if has_ui then
    vim.api.nvim_echo({ { "Press any key to exit..." } }, false, {})
    vim.fn.getchar()
  end
  os.exit(1)
end

if not vim.uv.fs_stat(lazypath) then
  clone_lazy_or_exit()
end
vim.opt.rtp:prepend(lazypath)

-- Load options, keymaps, and plugins
require("config.options")
require("config.keymaps")
require("lazy").setup("plugins")
