local util = require("dbt-nvim.util")

local M = {}
local LIMIT = 10
local MAX_CELL_WIDTH = 32
local MAX_DRAWER_HEIGHT = 12
local preview_win

function M.build_command(model_name)
  return {
    "dbt",
    "show",
    "--select",
    model_name,
    "--limit",
    tostring(LIMIT),
    "--output",
    "json",
    "--quiet",
  }
end

local function object_end(text, start)
  local depth = 0
  local in_string = false
  local escaped = false

  for index = start, #text do
    local char = text:sub(index, index)
    if in_string then
      if escaped then
        escaped = false
      elseif char == "\\" then
        escaped = true
      elseif char == '"' then
        in_string = false
      end
    elseif char == '"' then
      in_string = true
    elseif char == "{" then
      depth = depth + 1
    elseif char == "}" then
      depth = depth - 1
      if depth == 0 then
        return index
      end
    end
  end
end

local function decode_show_payload(stdout)
  local search_from = 1
  while true do
    local start = stdout:find("{", search_from, true)
    if not start then
      return nil
    end
    local finish = object_end(stdout, start)
    if not finish then
      return nil
    end
    local ok, payload = pcall(vim.json.decode, stdout:sub(start, finish))
    if ok and type(payload) == "table" and type(payload.show) == "table" then
      return payload, start, finish
    end
    search_from = start + 1
  end
end

local function ordered_columns(stdout, payload_start, payload_end, row_count)
  if row_count == 0 then
    return {}
  end

  local show_key = stdout:find('"show"%s*:', payload_start)
  local array_start = show_key and stdout:find("%[", show_key)
  local row_start = array_start and stdout:find("{", array_start)
  local row_end = row_start and object_end(stdout, row_start)
  if not row_start or not row_end or row_end > payload_end then
    return {}
  end

  local columns = {}
  local depth = 1
  local index = row_start + 1
  while index < row_end do
    local char = stdout:sub(index, index)
    if char == "{" then
      depth = depth + 1
      index = index + 1
    elseif char == "}" then
      depth = depth - 1
      index = index + 1
    elseif char == '"' then
      local finish = index + 1
      local escaped = false
      while finish <= row_end do
        local current = stdout:sub(finish, finish)
        if escaped then
          escaped = false
        elseif current == "\\" then
          escaped = true
        elseif current == '"' then
          break
        end
        finish = finish + 1
      end

      local next_char = finish + 1
      while next_char <= row_end and stdout:sub(next_char, next_char):match("%s") do
        next_char = next_char + 1
      end
      if depth == 1 and stdout:sub(next_char, next_char) == ":" then
        local ok, key = pcall(vim.json.decode, stdout:sub(index, finish))
        if ok and type(key) == "string" then
          table.insert(columns, key)
        end
      end
      index = finish + 1
    else
      index = index + 1
    end
  end
  return columns
end

function M.parse(stdout)
  stdout = stdout or ""
  local payload, start, finish = decode_show_payload(stdout)
  if not payload then
    local detail = vim.trim(stdout)
    if detail == "" then
      detail = "dbt show returned no output"
    end
    return nil, "Unable to parse dbt show output: " .. detail
  end

  local rows = payload.show
  return {
    columns = ordered_columns(stdout, start, finish, #rows),
    rows = rows,
  }
end

function M.run(root, model_name, callback)
  util.notify("INFO", "Running dbt show for " .. model_name .. "...")
  return vim.system(M.build_command(model_name), { cwd = root, text = true }, function(result)
    vim.schedule(function()
      if result.code ~= 0 then
        local detail = vim.trim(result.stderr or "")
        if detail == "" then
          detail = vim.trim(result.stdout or "")
        end
        callback(nil, detail ~= "" and detail or "dbt show failed with exit code " .. result.code)
        return
      end

      local data, err = M.parse(result.stdout)
      if not data and result.stderr and result.stderr ~= "" then
        err = err .. "\n" .. vim.trim(result.stderr)
      end
      callback(data, err)
    end)
  end)
end

local function cell_text(value)
  if value == nil or value == vim.NIL then
    return "NULL"
  end
  if type(value) == "table" then
    local ok, encoded = pcall(vim.json.encode, value)
    return ok and encoded or vim.inspect(value)
  end
  return tostring(value)
end

local function truncate(value, max_width)
  if vim.fn.strdisplaywidth(value) <= max_width then
    return value
  end

  local shortened = ""
  for index = 0, vim.fn.strchars(value) - 1 do
    local char = vim.fn.strcharpart(value, index, 1)
    if vim.fn.strdisplaywidth(shortened .. char .. "…") > max_width then
      break
    end
    shortened = shortened .. char
  end
  return shortened .. "…"
end

function M.render(result)
  if #result.columns == 0 then
    return { "No rows returned (0 rows)" }
  end

  local columns = result.columns
  local rows = {}
  for index = 1, math.min(#result.rows, LIMIT) do
    rows[index] = result.rows[index]
  end

  local widths = {}
  for index, column in ipairs(columns) do
    widths[index] = math.min(vim.fn.strdisplaywidth(column), MAX_CELL_WIDTH)
    for _, row in ipairs(rows) do
      widths[index] = math.min(
        MAX_CELL_WIDTH,
        math.max(widths[index], vim.fn.strdisplaywidth(cell_text(row[column])))
      )
    end
  end

  local function border()
    local pieces = { "+" }
    for _, width in ipairs(widths) do
      table.insert(pieces, string.rep("-", width + 2))
      table.insert(pieces, "+")
    end
    return table.concat(pieces)
  end

  local function format_row(values, is_header)
    local pieces = { "|" }
    for index, column in ipairs(columns) do
      local value = truncate(cell_text(is_header and values[index] or values[column]), widths[index])
      local padding = widths[index] - vim.fn.strdisplaywidth(value)
      table.insert(pieces, " " .. value .. string.rep(" ", padding + 1) .. "|")
    end
    return table.concat(pieces)
  end

  local lines = { border(), format_row(columns, true), border() }
  for _, row in ipairs(rows) do
    table.insert(lines, format_row(row))
  end
  table.insert(lines, border())
  table.insert(lines, string.format("%d rows", #rows))
  return lines
end

function M.open_drawer(lines, model_name)
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.api.nvim_buf_set_name(buf, "dbt://preview/" .. model_name)
  vim.api.nvim_set_option_value("buftype", "nofile", { buf = buf })
  vim.api.nvim_set_option_value("bufhidden", "wipe", { buf = buf })
  vim.api.nvim_set_option_value("swapfile", false, { buf = buf })
  vim.api.nvim_set_option_value("modifiable", false, { buf = buf })

  local height = math.min(math.max(#lines, 4), MAX_DRAWER_HEIGHT, math.floor(vim.o.lines * 0.4))
  if preview_win and vim.api.nvim_win_is_valid(preview_win) then
    vim.api.nvim_win_set_buf(preview_win, buf)
    vim.api.nvim_win_set_height(preview_win, height)
  else
    vim.cmd("botright " .. height .. "split")
    preview_win = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_buf(preview_win, buf)
  end

  vim.api.nvim_set_option_value("winfixheight", true, { win = preview_win })
  vim.keymap.set("n", "q", function()
    if preview_win and vim.api.nvim_win_is_valid(preview_win) then
      vim.api.nvim_win_close(preview_win, true)
    end
    preview_win = nil
  end, { buffer = buf, silent = true, desc = "Close dbt preview" })
  return preview_win
end

return M
