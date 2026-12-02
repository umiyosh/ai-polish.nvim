--- Jev's tentative marks in a buffer (Kotobae src/proofread/ui/tentative.ts): underlines that show
--- where to look while Gemini is still writing. Marks add up as Jev's requests answer and move
--- with edits as extmarks. Gemini writes its fixes in text order, so a mark gives way when a fix
--- lands on it and is dropped once fixes have moved past it; whatever is left goes when the check
--- ends.
---
--- A check of a review may hold marks of two measures (jev_marks): errors, shown by default, and
--- written style, shown instead while the review shows written style (S, issue #16). The marks of
--- the measure not shown live in `held_ns`, without an underline, so they still move with edits.
local text = require("ai-polish.text")

local M = {}

M.ns = vim.api.nvim_create_namespace("ai-polish-tentative")
M.held_ns = vim.api.nvim_create_namespace("ai-polish-tentative-held")

local OTHER = { errors = "written", written = "errors" }

---@type table<integer, AiPolishTentative>
local active = {}

---@class AiPolishTentative
---@field bufnr integer
---@field content string the region text the marks were asked about
---@field row0 integer
---@field col0 integer
---@field tick integer
---@field closed boolean
---@field measure ai_polish.Measure the measure whose marks are underlined
local Tentative = {}
Tentative.__index = Tentative

local function mark_opts(ns, end_row, end_col)
  return {
    end_row = end_row,
    end_col = end_col,
    hl_group = ns == M.ns and "AiPolishTentative" or nil,
    priority = 90, -- below suggestions, which take over the spot
  }
end

function Tentative:ns_of(measure)
  return measure == self.measure and M.ns or M.held_ns
end

---@param ranges { from: integer, to: integer }[] byte ranges in `content`
---@param measure? ai_polish.Measure errors by default
function Tentative:add(ranges, measure)
  -- An answer about a text the user has since edited may point at the wrong characters.
  if self.closed or not vim.api.nvim_buf_is_valid(self.bufnr) then
    return
  end
  if vim.api.nvim_buf_get_changedtick(self.bufnr) ~= self.tick then
    return
  end
  local ns = self:ns_of(measure or "errors")
  for _, r in ipairs(ranges) do
    local row, col = text.pos_at(self.content, r.from, self.row0, self.col0)
    local end_row, end_col = text.pos_at(self.content, r.to, self.row0, self.col0)
    pcall(vim.api.nvim_buf_set_extmark, self.bufnr, ns, row, col, mark_opts(ns, end_row, end_col))
  end
end

---Underline the marks of `measure` instead of the other measure's.
---@param measure ai_polish.Measure
function Tentative:show(measure)
  if self.closed or measure == self.measure or not vim.api.nvim_buf_is_valid(self.bufnr) then
    return
  end
  local shown = vim.api.nvim_buf_get_extmarks(self.bufnr, M.ns, 0, -1, { details = true })
  local held = vim.api.nvim_buf_get_extmarks(self.bufnr, M.held_ns, 0, -1, { details = true })
  vim.api.nvim_buf_clear_namespace(self.bufnr, M.ns, 0, -1)
  vim.api.nvim_buf_clear_namespace(self.bufnr, M.held_ns, 0, -1)
  for _, move in ipairs({ { held, M.ns }, { shown, M.held_ns } }) do
    for _, m in ipairs(move[1]) do
      vim.api.nvim_buf_set_extmark(self.bufnr, move[2], m[2], m[3], mark_opts(move[2], m[4].end_row, m[4].end_col))
    end
  end
  self.measure = measure
end

---How many marks of `measure` are in the buffer, underlined or not.
---@param measure ai_polish.Measure
function Tentative:count(measure)
  if self.closed or not vim.api.nvim_buf_is_valid(self.bufnr) then
    return 0
  end
  return #vim.api.nvim_buf_get_extmarks(self.bufnr, self:ns_of(measure), 0, -1, {})
end

local function before(ar, ac, br, bc)
  return ar < br or (ar == br and ac < bc)
end

---Fixes that just arrived, in buffer positions, as Gemini streams them. Gemini writes the fixes
---of one request in text order, so with `scope` (where that request's text lies) a mark counts
---as passed only inside it: requests for other chunks run alongside and reach their own text.
---A rewrite into written style is no error, so it gives way only to written-style marks.
---@param fixes { row: integer, col: integer, end_row: integer, end_col: integer, category?: string }[]
---@param scope? { row: integer, col: integer, end_row: integer, end_col: integer }
function Tentative:reached(fixes, scope)
  if self.closed or #fixes == 0 or not vim.api.nvim_buf_is_valid(self.bufnr) then
    return
  end
  local rr, rc = fixes[1].row, fixes[1].col
  for _, f in ipairs(fixes) do
    if before(rr, rc, f.row, f.col) then
      rr, rc = f.row, f.col
    end
  end
  for _, measure in ipairs({ self.measure, OTHER[self.measure] }) do
    local ns = self:ns_of(measure)
    for _, m in ipairs(vim.api.nvim_buf_get_extmarks(self.bufnr, ns, 0, -1, { details = true })) do
      local id, row, col, d = m[1], m[2], m[3], m[4]
      local inside = not scope
        or (
          not before(row, col, scope.row, scope.col) and not before(scope.end_row, scope.end_col, d.end_row, d.end_col)
        )
      local passed = inside and not before(rr, rc, d.end_row, d.end_col)
      local landed = vim.iter(fixes):any(function(f)
        return (measure == "written" or f.category ~= "spoken")
          and before(row, col, f.end_row, f.end_col)
          and before(f.row, f.col, d.end_row, d.end_col)
      end)
      if passed or landed then
        vim.api.nvim_buf_del_extmark(self.bufnr, ns, id)
      end
    end
  end
end

---Start a check's marks, replacing those of an earlier check. `row0`/`col0` is where `content`
---starts in the buffer.
---@return AiPolishTentative
function M.start(bufnr, content, row0, col0)
  M.clear(bufnr)
  local t = setmetatable({
    bufnr = bufnr,
    content = content,
    row0 = row0,
    col0 = col0,
    tick = vim.api.nvim_buf_get_changedtick(bufnr),
    closed = false,
    measure = "errors",
  }, Tentative)
  active[bufnr] = t
  return t
end

---@return AiPolishTentative|nil
function M.get(bufnr)
  return active[bufnr]
end

---Ask Jev about `content` (Japanese only) and underline its marks as requests answer, replacing
---the marks of an earlier check. Uses the evaluation key only when it is available without
---prompting, like the automatic evaluation. With `written`, also asks the written-style measure,
---for a review that can show written style.
---@return AiPolishTentative|nil
function M.ask(bufnr, content, row0, col0, written)
  local config = require("ai-polish.config")
  local ev = config.options.evaluation
  if not ev.marks.enabled or not config.evaluation_available() then
    return nil
  end
  if require("ai-polish.jev_segment").language(content, ev.language) ~= "ja" then
    return nil
  end
  local key = config.evaluation_key()
  if not key then
    return nil
  end
  local t = M.start(bufnr, content, row0, col0)
  local opts = vim.tbl_extend("force", ev.marks, { measures = written and { "errors", "written" } or { "errors" } })
  t.job = require("ai-polish.jev_marks").ask(content, key, opts, function(found, measure)
    t:add(found, measure)
  end, function(totals)
    -- How many error marks Jev put once every request answered (Kotobae marksDone); a failed
    -- request counts none, as there.
    t.done, t.total = true, totals.errors
    if t.on_done and not t.closed then
      t.on_done(t.total)
    end
  end)
  return t
end

---Remove every mark of the buffer and stop asking for more.
function M.clear(bufnr)
  local t = active[bufnr]
  if t then
    t.closed = true
    active[bufnr] = nil
    if t.job then
      t.job.cancel()
    end
  end
  if vim.api.nvim_buf_is_valid(bufnr) then
    vim.api.nvim_buf_clear_namespace(bufnr, M.ns, 0, -1)
    vim.api.nvim_buf_clear_namespace(bufnr, M.held_ns, 0, -1)
  end
end

return M
