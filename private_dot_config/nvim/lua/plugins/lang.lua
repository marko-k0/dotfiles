-- Language tweaks.
--
-- LazyVim's lang.go and lang.rust extras already provide gopls, goimports,
-- gofumpt, delve/DAP, neotest, rustaceanvim and crates.nvim, so only the local
-- differences are declared here.
return {
  -- gopls: build with the wire injection tag used in this codebase
  {
    "neovim/nvim-lspconfig",
    opts = {
      servers = {
        gopls = {
          settings = {
            gopls = {
              buildFlags = { "-tags=wireinject" },
            },
          },
        },
      },
    },
  },

  -- rustaceanvim: keep rust-analyzer's checks scoped to the current crate.
  -- rustaceanvim v9 no longer reads .vscode/settings.json, so server.settings
  -- is the knob. settings may be a function; we use that to derive
  -- cachePriming.numThreads from the machine (half the logical cores), so a
  -- big-compile box stays responsive during startup priming.
  {
    "mrcjkb/rustaceanvim",
    opts = {
      server = {
        settings = function()
          local cores = #vim.loop.cpu_info()
          local half = math.max(1, math.floor(cores / 2))
          return {
            ["rust-analyzer"] = {
              cargo = {
                features = "all",
                buildScripts = { enable = true },
                -- Separate RA target dir: flycheck no longer contends with CLI
                -- cargo for Cargo.lock/target artifacts (duplicates ~disk usage).
                targetDir = true,
              },
              check = {
                command = "check",
                workspace = false,
              },
              -- Default (=0) picks all cores at startup; half keeps priming
              -- from drowning the VM.
              cachePriming = { numThreads = half },
            },
          }
        end,
      },
    },
  },
}
