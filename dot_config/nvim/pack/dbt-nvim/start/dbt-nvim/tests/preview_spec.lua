-- Specs for dbt model result preview.

local function load_preview()
  package.loaded["dbt-nvim.preview"] = nil
  return require("dbt-nvim.preview")
end

describe("dbt-nvim.preview", function()
  after_each(function()
    package.loaded["dbt-nvim.preview"] = nil
    package.loaded["dbt-nvim"] = nil
    package.loaded["snacks"] = nil
  end)

  it("builds a dbt show command with a fixed limit of 10 and JSON output", function()
    local preview = load_preview()

    assert.same({
      "dbt",
      "show",
      "--select",
      "stg_orders",
      "--limit",
      "10",
      "--output",
      "json",
      "--quiet",
    }, preview.build_command("stg_orders"))
  end)

  it("parses rows and preserves the column order from dbt JSON output", function()
    local preview = load_preview()
    local result, err = preview.parse([[{
      "show": [
        {"order_id": 42, "status": "open"},
        {"order_id": 43, "status": "closed"}
      ]
    }]])

    assert.is_nil(err)
    assert.same({ "order_id", "status" }, result.columns)
    assert.same({
      { order_id = 42, status = "open" },
      { order_id = 43, status = "closed" },
    }, result.rows)
  end)

  it("runs dbt asynchronously and returns parsed results", function()
    local preview = load_preview()
    local util = require("dbt-nvim.util")
    local previous_notify, previous_system, previous_schedule = util.notify, vim.system, vim.schedule
    local command, options, complete
    util.notify = function() end
    vim.system = function(cmd, opts, callback)
      command, options, complete = cmd, opts, callback
      return { pid = 123 }
    end
    vim.schedule = function(callback)
      callback()
    end

    local data, err
    preview.run("/project", "stg_orders", function(result, failure)
      data, err = result, failure
    end)
    assert.is_nil(data)
    assert.same("/project", options.cwd)
    complete({ code = 0, stdout = '{"show":[{"id":1}]}', stderr = "" })

    util.notify, vim.system, vim.schedule = previous_notify, previous_system, previous_schedule
    assert.is_nil(err)
    assert.same({ "id" }, data.columns)
    assert.same({ { id = 1 } }, data.rows)
    assert.equals("show", command[2])
  end)

  it("returns dbt stderr when the asynchronous command fails", function()
    local preview = load_preview()
    local util = require("dbt-nvim.util")
    local previous_notify, previous_system, previous_schedule = util.notify, vim.system, vim.schedule
    local complete
    util.notify = function() end
    vim.system = function(_, _, callback)
      complete = callback
      return { pid = 123 }
    end
    vim.schedule = function(callback)
      callback()
    end

    local data, err
    preview.run("/project", "stg_orders", function(result, failure)
      data, err = result, failure
    end)
    complete({ code = 1, stdout = "", stderr = "Compilation Error: missing model" })

    util.notify, vim.system, vim.schedule = previous_notify, previous_system, previous_schedule
    assert.is_nil(data)
    assert.matches("Compilation Error", err)
  end)

  it("accepts log noise before the JSON payload", function()
    local preview = load_preview()
    local result, err = preview.parse('dbt starting\n{"show":[{"id":1}]}\n')

    assert.is_nil(err)
    assert.same({ "id" }, result.columns)
    assert.same({ { id = 1 } }, result.rows)
  end)

  it("returns an empty result when dbt show returns zero rows", function()
    local preview = load_preview()
    local result, err = preview.parse('{"show":[]}')

    assert.is_nil(err)
    assert.same({}, result.columns)
    assert.same({}, result.rows)
  end)

  it("returns a readable error when output has no show payload", function()
    local preview = load_preview()
    local result, err = preview.parse("Compilation Error: model not found")

    assert.is_nil(result)
    assert.matches("Compilation Error", err)
  end)

  it("renders an aligned table with a row count", function()
    local preview = load_preview()
    local lines = preview.render({
      columns = { "order_id", "status" },
      rows = {
        { order_id = 1, status = "open" },
        { order_id = 22, status = "closed" },
      },
    })

    assert.same({
      "+----------+--------+",
      "| order_id | status |",
      "+----------+--------+",
      "| 1        | open   |",
      "| 22       | closed |",
      "+----------+--------+",
      "2 rows",
    }, lines)
  end)

  it("renders null and empty-string cells distinctly", function()
    local preview = load_preview()
    local lines = preview.render({
      columns = { "nullable", "empty" },
      rows = { { nullable = vim.NIL, empty = "" } },
    })

    assert.equals("| NULL     |       |", lines[4])
  end)

  it("truncates long cell values to the maximum width", function()
    local preview = load_preview()
    local lines = preview.render({
      columns = { "value" },
      rows = { { value = string.rep("x", 40) } },
    })

    assert.equals(32, vim.fn.strdisplaywidth(lines[4]:match("| (.-) |")))
    assert.matches("…", lines[4])
  end)

  it("renders at most 10 rows even if dbt returns more", function()
    local preview = load_preview()
    local rows = {}
    for index = 1, 12 do
      rows[index] = { id = index }
    end
    local lines = preview.render({ columns = { "id" }, rows = rows })

    assert.equals(15, #lines)
    assert.equals("| 1  |", lines[4])
    assert.equals("| 10 |", lines[13])
    assert.equals("10 rows", lines[#lines])
  end)

  it("renders an empty result without a fabricated column header", function()
    local preview = load_preview()
    local lines = preview.render({ columns = {}, rows = {} })

    assert.same({ "No rows returned (0 rows)" }, lines)
  end)

  it("opens a read-only drawer and closes it with q", function()
    local preview = load_preview()
    local lines = preview.render({ columns = { "id" }, rows = { { id = 1 } } })
    local win = preview.open_drawer(lines, "stg_orders")
    local buf = vim.api.nvim_win_get_buf(win)

    assert.equals("dbt://preview/stg_orders", vim.api.nvim_buf_get_name(buf))
    assert.equals("nofile", vim.bo[buf].buftype)
    assert.is_false(vim.bo[buf].modifiable)
    assert.equals(lines[1], vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1])

    vim.cmd("normal q")
    assert.is_false(vim.api.nvim_win_is_valid(win))
  end)

  it("reuses the existing drawer on a second preview", function()
    local preview = load_preview()
    local first = preview.open_drawer({ "first" }, "stg_orders")
    local second = preview.open_drawer({ "second" }, "fct_orders")

    local buf = vim.api.nvim_win_get_buf(second)
    assert.equals(first, second)
    assert.equals("dbt://preview/fct_orders", vim.api.nvim_buf_get_name(buf))
    assert.equals("second", vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1])

    vim.api.nvim_win_close(second, true)
  end)

  it("registers DbtPreviewRows and opens the drawer after a successful run", function()
    package.loaded["snacks"] = { picker = function() end }
    package.loaded["dbt-nvim"] = nil
    local D = require("dbt-nvim")
    local util = require("dbt-nvim.util")
    local preview = require("dbt-nvim.preview")
    local previous_root, previous_model = util.get_project_root, D.get_model_name
    local previous_run, previous_drawer = preview.run, preview.open_drawer
    local rendered

    util.get_project_root = function()
      return "/project"
    end
    D.get_model_name = function()
      return "stg_orders"
    end
    preview.run = function(root, model, callback)
      assert.equals("/project", root)
      assert.equals("stg_orders", model)
      callback({ columns = { "id" }, rows = { { id = 1 } } })
    end
    preview.render = function()
      return { "rendered result" }
    end
    preview.open_drawer = function(lines, model)
      rendered = { lines = lines, model = model }
    end

    D.setup()
    assert.is_not_nil(vim.api.nvim_get_commands({}).DbtPreviewRows)
    vim.cmd("DbtPreviewRows")

    util.get_project_root, D.get_model_name = previous_root, previous_model
    preview.run, preview.open_drawer = previous_run, previous_drawer
    assert.same({ lines = { "rendered result" }, model = "stg_orders" }, rendered)
  end)

  it("shows dbt errors without opening the drawer", function()
    package.loaded["snacks"] = { picker = function() end }
    package.loaded["dbt-nvim"] = nil
    local D = require("dbt-nvim")
    local util = require("dbt-nvim.util")
    local preview = require("dbt-nvim.preview")
    local previous_root, previous_model = util.get_project_root, D.get_model_name
    local previous_run, previous_drawer, previous_notify = preview.run, preview.open_drawer, vim.notify
    local warnings = {}

    util.get_project_root = function()
      return "/project"
    end
    D.get_model_name = function()
      return "stg_orders"
    end
    preview.run = function(_, _, callback)
      callback(nil, "Trino connection failed")
    end
    preview.open_drawer = function()
      error("drawer should not open after a dbt failure")
    end
    vim.notify = function(message)
      table.insert(warnings, message)
    end

    assert.is_true(D.preview_rows())

    util.get_project_root, D.get_model_name = previous_root, previous_model
    preview.run, preview.open_drawer, vim.notify = previous_run, previous_drawer, previous_notify
    assert.equals(1, #warnings)
    assert.matches("Trino connection failed", warnings[1])
  end)

  it("does not start a preview outside a dbt project or from a non-model buffer", function()
    package.loaded["snacks"] = { picker = function() end }
    package.loaded["dbt-nvim"] = nil
    local D = require("dbt-nvim")
    local util = require("dbt-nvim.util")
    local preview = require("dbt-nvim.preview")
    local previous_root, previous_model = util.get_project_root, D.get_model_name
    local previous_run, previous_notify = preview.run, vim.notify
    local calls, warnings = 0, {}

    preview.run = function()
      calls = calls + 1
    end
    vim.notify = function(message)
      table.insert(warnings, message)
    end

    util.get_project_root = function()
      return nil
    end
    assert.is_false(D.preview_rows())

    util.get_project_root = function()
      return "/project"
    end
    D.get_model_name = function()
      return nil
    end
    assert.is_false(D.preview_rows())

    util.get_project_root, D.get_model_name = previous_root, previous_model
    preview.run, vim.notify = previous_run, previous_notify
    assert.equals(0, calls)
    assert.equals(2, #warnings)
  end)
end)
