local M = {}

local rpc = require("easy-dotnet.rpc.rpc")
local diagnostics = require("easy-dotnet.diagnostics")
local sln_parser = require("easy-dotnet.parsers.sln-parse")
local constants = require("easy-dotnet.constants")
local external_access = require("easy-dotnet.roslyn.lsp.external_access")
local jobs = require("easy-dotnet.ui-modules.jobs")
local logger = require("easy-dotnet.logger")

local function get_default_filter()
  return function(filename) return (filename:match("%.cs$") or filename:match("%.fs$")) and not filename:match("/obj/") and not filename:match("/bin/") end
end

---@param severity_filter "error"|"warning"
local function get_severity_params(severity_filter)
  if severity_filter == "error" then
    return false
  elseif severity_filter == "warning" then
    return true
  else
    error("Invalid severity filter: " .. tostring(severity_filter))
  end
end

local workspace_diagnostics_handler = "EasyDotnet.RoslynLanguageServices.Diagnostics.WorkspaceDiagnosticsMessageHandler"

local function absolute_path(path) return vim.fs.normalize(vim.fn.fnamemodify(path, ":p")) end

---Returns (nil, false) when the easy-dotnet server should handle the target instead
---@return vim.lsp.Client|nil client, boolean skip true when Roslyn has a different solution loaded
local function resolve_roslyn_client(selected_item)
  local target = absolute_path(selected_item.value)
  if target:match("%.fsproj$") then return nil, false end

  local solution_state = require("easy-dotnet.roslyn.lsp").solution_state
  local clients = vim.tbl_filter(function(client)
    local state = solution_state[client.id]
    return state ~= nil and state.file ~= nil and client.root_dir ~= nil and vim.fs.relpath(client.root_dir, target) ~= nil
  end, vim.lsp.get_clients({ name = constants.lsp_client_name }))
  if #clients == 0 then return nil, false end

  local client
  if selected_item.type == "solution" then
    for _, candidate in ipairs(clients) do
      if absolute_path(solution_state[candidate.id].file) == target then client = candidate end
    end
    if not client then return nil, true end
  else
    table.sort(clients, function(a, b) return #a.root_dir > #b.root_dir end)
    client = clients[1]
  end

  if not solution_state[client.id].loaded_at then return nil, false end
  return client, false
end

local function warn_not_loaded(selected_item)
  logger.warn(string.format("[easy-dotnet] %s is not part of the solution loaded in Roslyn, skipping diagnostics", vim.fn.fnamemodify(selected_item.value, ":t")))
end

local function request_from_server(target_path, include_warnings, finish)
  local roslyn = rpc.global_rpc_client.roslyn
  local ok, err = pcall(roslyn.get_workspace_diagnostics, roslyn, target_path, include_warnings, function(response)
    finish(true)
    diagnostics.populate_diagnostics(response, get_default_filter())
  end, {
    job = false,
    on_crash = function(crash) finish(false, { crash and crash.message or "Unknown error" }) end,
  })
  if not ok then finish(false, { tostring(err) }) end
end

local function execute_diagnostics_request(selected_item, include_warnings)
  if not selected_item or not selected_item.value or selected_item.value == "" then
    vim.notify("Invalid project/solution path", vim.log.levels.ERROR)
    return
  end

  local client, skip = nil, false
  if external_access.is_enabled(require("easy-dotnet.options").options.lsp) then
    client, skip = resolve_roslyn_client(selected_item)
  end
  if skip then
    warn_not_loaded(selected_item)
    return
  end

  local finish = jobs.register_job({
    name = "Getting workspace diagnostics...",
    on_error_text = "Failed to get diagnostics",
    on_success_text = "Diagnostics retrieved",
  })

  if not client then
    request_from_server(selected_item.value, include_warnings, finish)
    return
  end

  external_access.dispatch_workspace(client, workspace_diagnostics_handler, {
    targetPath = absolute_path(selected_item.value),
    minimumSeverity = include_warnings and vim.diagnostic.severity.WARN or vim.diagnostic.severity.ERROR,
  }, function(err, response)
    if err or not response then
      if err then logger.warn("[easy-dotnet] Roslyn workspace diagnostics failed, falling back to server: " .. external_access.format_error(err)) end
      request_from_server(selected_item.value, include_warnings, finish)
      return
    end

    if response.projectCount == 0 then
      finish(false)
      warn_not_loaded(selected_item)
      return
    end

    finish(true)
    if type(response.failedProjects) == "table" and #response.failedProjects > 0 then logger.warn("[easy-dotnet] Could not get diagnostics for: " .. table.concat(response.failedProjects, ", ")) end
    diagnostics.populate_diagnostics(response.diagnostics, get_default_filter())
  end)
end

---@param severity_filter? "error"|"warning"
function M.get_workspace_diagnostics(severity_filter)
  -- Use configured default if no severity filter is provided
  if not severity_filter then severity_filter = require("easy-dotnet.options").options.diagnostics.default_severity end

  local include_warnings = get_severity_params(severity_filter)

  rpc.global_rpc_client:initialize(function()
    sln_parser.find_project_files(function(projects)
      sln_parser.get_solutions(function(solutions)
        local all_items = {}

        -- Add solutions first to prioritize them in the picker
        for _, solution in ipairs(solutions) do
          table.insert(all_items, {
            display = "Solution: " .. vim.fn.fnamemodify(solution, ":t"),
            value = solution,
            type = "solution",
          })
        end

        for _, project in ipairs(projects) do
          table.insert(all_items, {
            display = "Project: " .. vim.fn.fnamemodify(project, ":t"),
            value = project,
            type = "project",
          })
        end

        if #all_items == 0 then
          vim.notify("No .csproj or .sln files found in the workspace", vim.log.levels.WARN)
          return
        end

        if #all_items == 1 then
          local selected = all_items[1]
          execute_diagnostics_request(selected, include_warnings)
        else
          local picker = require("easy-dotnet.picker")
          picker.picker(nil, all_items, function(selected)
            if selected then execute_diagnostics_request(selected, include_warnings) end
          end, "Select project or solution for diagnostics:")
        end
      end)
    end)
  end)
end

return M
