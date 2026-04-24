local lazy = require("diffview.lazy")

local config = lazy.require("diffview.config") ---@module "diffview.config"
local lib = lazy.require("diffview.lib") ---@module "diffview.lib"
local utils = lazy.require("diffview.utils") ---@module "diffview.utils"

local DiffView = lazy.access("diffview.scene.views.diff.diff_view", "DiffView") ---@type DiffView|LazyModule
local FileHistoryView = lazy.access("diffview.scene.views.file_history.file_history_view", "FileHistoryView") ---@type FileHistoryView|LazyModule
local StandardView = lazy.access("diffview.scene.views.standard.standard_view", "StandardView") ---@type StandardView|LazyModule

local api = vim.api
local pl = lazy.access(utils, "path") ---@type PathLib

local M = {}

---@class diffview.review.Comment
---@field path string
---@field ref  string
---@field text string

---@type diffview.review.Comment[]
M.comments = {}

---@type table<string, table<integer, integer>>
M.store = {}

---@type integer?
M.ns = nil

---@type string?
M._loaded_storage = nil

---@return string?
local function get_repo_toplevel()
  local view = lib.get_current_view()
  if view and view.adapter and view.adapter.ctx and view.adapter.ctx.toplevel then
    return view.adapter.ctx.toplevel
  end

  local git_cmd = config.get_config().git_cmd
  local cmd = vim.list_extend(vim.list_extend({}, git_cmd), {
    "-C",
    vim.fn.getcwd(0),
    "rev-parse",
    "--path-format=absolute",
    "--show-toplevel",
  })
  local out = vim.fn.system(cmd)
  if vim.v.shell_error ~= 0 then
    return nil
  end
  return vim.trim(out)
end

---@return string?
local function storage_file()
  local tl = get_repo_toplevel()
  if not tl then
    return nil
  end
  local slug = vim.fn.fnamemodify(tl, ":t"):gsub("[^%w%-_.]", "_")
  return vim.fn.stdpath("data") .. "/diffview/" .. slug .. ".json"
end

---@param ref string
---@return string? path
---@return integer? start_lnum
---@return integer? end_lnum # inclusive; equals start for a single-line ref
local function parse_ref(ref)
  local rs, re = ref:match(":(%d+)%-(%d+)$")
  if rs and re then
    local suffix = ":" .. rs .. "-" .. re
    local path = ref:sub(1, #ref - #suffix)
    return path, tonumber(rs), tonumber(re)
  end

  local lnum = ref:match(":(%d+)$")
  if not lnum then
    return nil, nil, nil
  end
  local suffix = ":" .. lnum
  local path = ref:sub(1, #ref - #suffix)
  local n = tonumber(lnum)
  return path, n, n
end

---@param bufnr integer
---@return string?
local function absolute_path_for_buf(bufnr)
  for _, view in ipairs(lib.views) do
    if view:instanceof(StandardView.__get()) then
      ---@cast view StandardView
      for _, file in ipairs(view.cur_entry and view.cur_entry.layout:files() or {}) do
        if file.bufnr == bufnr and file.absolute_path then
          return file.absolute_path
        end
      end
    end
  end
  return nil
end

---@param path string
---@return integer?
local function bufnr_for_path(path)
  for _, view in ipairs(lib.views) do
    if view:instanceof(StandardView.__get()) then
      ---@cast view StandardView
      for _, file in ipairs(view.cur_entry and view.cur_entry.layout:files() or {}) do
        if file.absolute_path == path and file.bufnr and api.nvim_buf_is_loaded(file.bufnr) then
          return file.bufnr
        end
      end
    end
  end
  return nil
end

---@param ref string
---@return integer? sl
---@return integer? el
local function ref_lines_sorted(ref)
  local _, sl, el = parse_ref(ref)
  if not sl or not el then
    return nil, nil
  end
  if el < sl then
    sl, el = el, sl
  end
  return sl, el
end

function M.setup()
  if not M.ns then
    M.ns = api.nvim_create_namespace("diffview.review")
  end
  M.load()
end

---@return string?
function M.get_absolute_path()
  local view = lib.get_current_view()
  if not view or not (view:instanceof(DiffView.__get()) or view:instanceof(FileHistoryView.__get())) then
    return nil
  end

  local file = view:infer_cur_file()
  if not file or type(file.absolute_path) ~= "string" then
    return nil
  end

  return file.absolute_path
end

---@param bufnr integer
---@param path string
---@param lnum integer # first line of the mark (range start)
---@param text string
---@param range_end? integer # when set and different from `lnum`, ref is a visual range
function M.place_mark(bufnr, path, lnum, text, range_end)
  if not M.ns or not api.nvim_buf_is_valid(bufnr) then
    return
  end

  local line = math.max(0, lnum - 1)
  local display = vim.trim(text):gsub("\n", " ")
  if display == "" then
    display = "(empty)"
  end

  local lo, hi = lnum, range_end or lnum
  if hi < lo then
    lo, hi = hi, lo
  end
  local prefix = ""
  if range_end and hi ~= lo then
    prefix = string.format("[L%d–%d] ", lo, hi)
  end

  local id = api.nvim_buf_set_extmark(bufnr, M.ns, line, 0, {
    virt_text = { { "  │ " .. prefix .. display, "Comment" } },
    virt_text_pos = "eol",
  })

  if not M.store[path] then
    M.store[path] = {}
  end
  M.store[path][lnum] = id
end

---@param path string
---@param lnum integer # start line key used in `M.store[path]` (same as `place_mark`)
function M.clear_mark(path, lnum)
  if not M.ns then
    return
  end

  local row = M.store[path]
  if not row then
    return
  end

  local id = row[lnum]
  if id then
    local bufnr = bufnr_for_path(path)
    if bufnr then
      pcall(api.nvim_buf_del_extmark, bufnr, M.ns, id)
    end
    row[lnum] = nil
  end

  if next(row) == nil then
    M.store[path] = nil
  end
end

function M.clear_all_marks()
  if not M.ns then
    M.store = {}
    return
  end

  for _, bufnr in ipairs(api.nvim_list_bufs()) do
    if api.nvim_buf_is_loaded(bufnr) then
      pcall(api.nvim_buf_clear_namespace, bufnr, M.ns, 0, -1)
    end
  end

  M.store = {}
end

---@param comment diffview.review.Comment
local function refresh_comment_mark(comment)
  local sl, el = ref_lines_sorted(comment.ref)
  if not sl then
    return
  end

  M.clear_mark(comment.path, sl)

  local bufnr = bufnr_for_path(comment.path)
  if not bufnr then
    return
  end

  if el ~= sl then
    M.place_mark(bufnr, comment.path, sl, comment.text, el)
  else
    M.place_mark(bufnr, comment.path, sl, comment.text)
  end
end

function M.save()
  local path = storage_file()
  if not path then
    utils.warn("diffview.review: could not resolve repo root; comments not saved.")
    return
  end

  M._loaded_storage = path

  vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p")
  local fd = assert(io.open(path, "w"))
  fd:write(vim.json.encode(M.comments))
  fd:close()
end

function M.load()
  local path = storage_file()
  if not path then
    M.comments = {}
    M._loaded_storage = nil
    return
  end

  if M._loaded_storage == path then
    return
  end

  if M._loaded_storage then
    M.store = {}
  end

  local fd = io.open(path, "r")
  if not fd then
    M.comments = {}
    M._loaded_storage = path
    return
  end

  local raw = fd:read("*a")
  fd:close()

  local ok, data = pcall(vim.json.decode, raw)
  if not ok or type(data) ~= "table" then
    M.comments = {}
    M._loaded_storage = path
    return
  end

  ---@type diffview.review.Comment[]
  local comments = {}
  for _, item in ipairs(data) do
    if type(item) == "table" and type(item.path) == "string" and type(item.ref) == "string" and type(item.text) == "string" then
      comments[#comments + 1] = {
        path = item.path,
        ref = item.ref,
        text = item.text,
      }
    end
  end
  M.comments = comments
  M._loaded_storage = path
end

---Ensure `M.comments` matches the JSON for the current repo (storage path may change across views).
local function ensure_loaded()
  M.load()
end

---@param bufnr integer
function M.replay_for_buf(bufnr)
  if not api.nvim_buf_is_valid(bufnr) then
    return
  end

  if not M.ns then
    M.setup()
  end

  ensure_loaded()

  local abs_path = absolute_path_for_buf(bufnr)
  if not abs_path then
    return
  end

  api.nvim_buf_clear_namespace(bufnr, M.ns, 0, -1)
  if M.store[abs_path] then
    M.store[abs_path] = {}
  end

  for _, c in ipairs(M.comments) do
    if c.path == abs_path then
      local _, sl, el = parse_ref(c.ref)
      if sl and el then
        if el < sl then
          sl, el = el, sl
        end
        if el ~= sl then
          M.place_mark(bufnr, abs_path, sl, c.text, el)
        else
          M.place_mark(bufnr, abs_path, sl, c.text)
        end
      end
    end
  end
end

---@param cfg { input_prompt: string }
function M.add_comment(cfg)
  if not M.ns then
    M.setup()
  end

  ensure_loaded()

  local path = M.get_absolute_path()
  if not path then
    utils.err("Review: not in a diffview file buffer (or could not resolve the current file).")
    return
  end

  local bufnr = api.nvim_get_current_buf()
  local mode = api.nvim_get_mode().mode

  local sl, el
  if mode:match("^[vV]") then
    local sorted = utils.vec_sort({ vim.fn.line("v"), vim.fn.line(".") })
    sl, el = sorted[1], sorted[2]
    api.nvim_feedkeys(utils.t("<esc>"), "n", false)
  else
    sl = vim.fn.line(".")
    el = sl
  end

  vim.schedule(function()
    vim.ui.input({ prompt = cfg.input_prompt }, function(text)
      if text == nil or vim.trim(text) == "" then
        return
      end

      local ref
      if el ~= sl then
        ref = string.format("%s:%d-%d", path, sl, el)
      else
        ref = string.format("%s:%d", path, sl)
      end

      M.comments[#M.comments + 1] = { path = path, ref = ref, text = text }
      if el ~= sl then
        M.place_mark(bufnr, path, sl, text, el)
      else
        M.place_mark(bufnr, path, sl, text)
      end
      M.save()
    end)
  end)
end

---@param cfg { input_prompt: string }
function M.manage_comments(cfg)
  cfg = cfg or {}
  local input_prompt = cfg.input_prompt or "Comment: "

  if not M.ns then
    M.setup()
  end

  ensure_loaded()

  if #M.comments == 0 then
    utils.info("No review comments for this repository.")
    return
  end

  local function format_item(c)
    local short = vim.trim(c.text):gsub("\n", " ")
    if #short > 60 then
      short = short:sub(1, 57) .. "..."
    end
    return ("%s — %s"):format(c.ref, short)
  end

  vim.ui.select(M.comments, {
    prompt = "Review comments",
    format_item = format_item,
  }, function(comment)
    if not comment then
      return
    end

    vim.schedule(function()
      vim.ui.select({ "Jump", "Delete", "Edit" }, { prompt = "Action:" }, function(action)
        if not action then
          return
        end

        if action == "Jump" then
          local sl = ref_lines_sorted(comment.ref)
          if not sl then
            utils.err("Review: invalid comment location.")
            return
          end
          if not pl:readable(comment.path) then
            utils.err(
              string.format("File does not exist on disk: '%s'", pl:relative(comment.path, "."))
            )
            return
          end
          vim.cmd("edit " .. vim.fn.fnameescape(comment.path))
          utils.set_cursor(0, sl, 0)
        elseif action == "Delete" then
          local sl = select(1, ref_lines_sorted(comment.ref))
          if not sl then
            return
          end
          M.clear_mark(comment.path, sl)
          for i = #M.comments, 1, -1 do
            if M.comments[i] == comment then
              table.remove(M.comments, i)
              break
            end
          end
          M.save()
        elseif action == "Edit" then
          local new_text = vim.fn.input({ prompt = input_prompt, default = comment.text })
          if new_text == "" and comment.text ~= "" then
            return
          end
          if new_text == comment.text then
            return
          end
          comment.text = new_text
          refresh_comment_mark(comment)
          M.save()
        end
      end)
    end)
  end)
end

---@param cfg { preamble?: string }
function M.copy_prompt(cfg)
  cfg = cfg or {}
  local preamble = cfg.preamble or "Please address the following code review comments:"

  if not M.ns then
    M.setup()
  end

  ensure_loaded()

  if #M.comments == 0 then
    utils.warn("No review comments to copy.")
    return
  end

  local count = #M.comments
  local lines = { preamble, "" }
  for _, c in ipairs(M.comments) do
    lines[#lines + 1] = c.ref
    lines[#lines + 1] = "Comment: " .. c.text
    lines[#lines + 1] = ""
  end

  local text = table.concat(lines, "\n"):gsub("\n\n$", "\n")

  vim.fn.setreg("+", text)

  M.clear_all_marks()
  M.comments = {}
  M.save()
  utils.info(string.format("%d comment%s copied to clipboard and cleared.", count, count == 1 and "" or "s"))
end

return M
