-- A review session: suggestions anchored to the buffer with extmarks.
-- Extmarks move with edits, so accepting one suggestion (or editing by hand) never
-- invalidates the positions of the others. Before applying, the anchored text is
-- compared with `before`; a mismatch means the spot was edited and the suggestion is stale.
local M = {}

M.ns = vim.api.nvim_create_namespace("ai-polish")

local SEVERITY_HL = {
  critical = "AiPolishCritical",
  warning = "AiPolishWarning",
  suggestion = "AiPolishSuggestion",
  info = "AiPolishInfo",
}

---@type table<integer, AiPolishSession>
local sessions = {}

---@class AiPolishSession
---@field bufnr integer
---@field items table[] suggestions under review, in position order
---@field held table[] rewrites into written style held back while written style is off, in position order
---@field written boolean whether the review shows written style (S); off for every new review
---@field index integer
---@field past table[] accepted steps, newest last
---@field future table[] undone steps, newest last
---@field changedtick integer|nil changedtick after the last accept, undo, or redo
local Session = {}
Session.__index = Session

local function hl_for(item, current)
  return current and "AiPolishCurrent" or (SEVERITY_HL[item.severity] or "AiPolishSuggestion")
end

-- A held rewrite keeps its extmark, so it moves with edits, but shows no underline.
-- Text inserted at either edge stays outside the span, so accepting a suggestion that touches
-- this one does not pull its replacement in (issue #48).
local function mark_opts(item, current, range, hidden)
  return {
    id = range and item.mark or nil,
    end_row = range and range[3] or item.end_row,
    end_col = range and range[4] or item.end_col,
    hl_group = not hidden and hl_for(item, current) or nil,
    right_gravity = true,
    end_right_gravity = false,
    invalidate = true,
    priority = current and 200 or 150,
  }
end

---@param bufnr integer
---@param items table[] each with row, col, end_row, end_col (0-based, end-exclusive) + suggestion fields
---@return AiPolishSession
function M.create(bufnr, items, evaluation)
  M.clear(bufnr)
  local self =
    setmetatable({ bufnr = bufnr, items = {}, held = {}, written = false, index = 1, past = {}, future = {} }, Session)
  if evaluation then
    self.evaluation = { whole = evaluation.whole }
    if not evaluation.whole then
      local r = evaluation.range
      self.evaluation.mark = vim.api.nvim_buf_set_extmark(bufnr, M.ns, r[1], r[2], {
        end_row = r[3],
        end_col = r[4],
        right_gravity = false,
        end_right_gravity = true,
      })
    end
  end
  for _, it in ipairs(items) do
    self:place(it)
  end
  sessions[bufnr] = self
  self:render()
  return self
end

local function earlier(a, b)
  return a[1] < b[1] or (a[1] == b[1] and a[2] < b[2])
end

local function is_rewrite(item)
  return item.category == "spoken"
end

local function index_of(list, item)
  for i, it in ipairs(list) do
    if it == item then
      return i
    end
  end
end

function Session:hidden(item)
  return is_rewrite(item) and not self.written
end

---Where an item is now: its extmark, or where it was placed when its text is gone.
function Session:pos(item)
  local row, col = self:range(item)
  if row then
    return { row, col }
  end
  return { item.row, item.col }
end

---Put an item in `list` by position.
function Session:insert(list, item)
  local at = self:pos(item)
  for i, other in ipairs(list) do
    if earlier(at, self:pos(other)) then
      return table.insert(list, i, item)
    end
  end
  list[#list + 1] = item
end

---Anchor a new suggestion and put it in the review, or with the held rewrites.
---@return boolean placed false when its position is no longer in the buffer
function Session:place(it)
  local hidden = self:hidden(it)
  -- Counted in the text sent when it came from a check (arrivals), else in the buffer now.
  local beside = it.beside or self:beside(it, it.row, it.col, it.end_row, it.end_col)
  local ok, id =
    pcall(vim.api.nvim_buf_set_extmark, self.bufnr, M.ns, it.row, it.col, mark_opts(it, false, nil, hidden))
  if ok then
    self:insert(hidden and self.held or self.items, vim.tbl_extend("force", it, { mark = id, beside = beside }))
  end
  return ok
end

---Add suggestions that arrived while Gemini is still writing. Each goes in by position, and the
---current suggestion stays current (Kotobae's insertArrivals keeps the active one by id).
---@param items table[] each with row, col, end_row, end_col
---@return integer added
function Session:add(items)
  local current = self.items[self.index]
  local added = 0
  for _, it in ipairs(items) do
    added = added + (self:place(it) and 1 or 0)
  end
  self.index = current and index_of(self.items, current) or 1
  -- Handling every suggestion so far ended the session; one arriving later brings it back.
  sessions[self.bufnr] = self
  self:render()
  return added
end

---@return AiPolishSession|nil
function M.get(bufnr)
  local s = sessions[bufnr]
  if s and vim.api.nvim_buf_is_valid(bufnr) and not s:empty() then
    return s
  end
end

function M.clear(bufnr)
  sessions[bufnr] = nil
  if vim.api.nvim_buf_is_valid(bufnr) then
    vim.api.nvim_buf_clear_namespace(bufnr, M.ns, 0, -1)
  end
end

---Current buffer range of an item, or nil when its text was deleted.
---@return integer|nil row, integer col, integer end_row, integer end_col
function Session:range(item)
  local m = vim.api.nvim_buf_get_extmark_by_id(self.bufnr, M.ns, item.mark, { details = true })
  if not m[1] or m[3].invalid then
    return nil
  end
  return m[1], m[2], m[3].end_row, m[3].end_col
end

function Session:current()
  return self.items[self.index]
end

---Nothing left to review, shown or held.
function Session:empty()
  return #self.items == 0 and #self.held == 0
end

function Session:render()
  for _, list in ipairs({ self.items, self.held }) do
    for i, it in ipairs(list) do
      local row, col, end_row, end_col = self:range(it)
      if row then
        local current = list == self.items and i == self.index
        local opts = mark_opts(it, current, { row, col, end_row, end_col }, list == self.held)
        vim.api.nvim_buf_set_extmark(self.bufnr, M.ns, row, col, opts)
      end
    end
  end
end

---Show the held rewrites into written style in the review, or hold them back again (S). The
---current suggestion stays current; when it is a rewrite being hidden, the next one is.
---@return boolean written
function Session:toggle_written()
  local current = self:current()
  self.written = not self.written
  if self.written then
    for _, it in ipairs(self.held) do
      self:insert(self.items, it)
    end
    self.held = {}
  else
    local shown = {}
    for _, it in ipairs(self.items) do
      if is_rewrite(it) then
        self:insert(self.held, it)
      else
        shown[#shown + 1] = it
      end
    end
    self.items = shown
  end
  self.index = current and index_of(self.items, current)
  if not self.index then
    -- With nothing shown before ("no issues", issue #51), the review starts at the first one.
    self.index = current and math.max(#self.items, 1) or 1
    local at = current and self:pos(current)
    for i, it in ipairs(self.items) do
      if at and not earlier(self:pos(it), at) then
        self.index = i
        break
      end
    end
  end
  self:render()
  return self.written
end

function Session:remove(i)
  local it = table.remove(self.items, i)
  pcall(vim.api.nvim_buf_del_extmark, self.bufnr, M.ns, it.mark)
  if self.index > #self.items then
    self.index = math.max(#self.items, 1)
  end
  if self:empty() then
    sessions[self.bufnr] = nil
  end
  self:render()
end

---The text `after` only adds at an edge of `before`, and whether at the right one. An added line
---break is left out: one is always there at the end or start of a line.
local function edge(before, after)
  local n = #before
  local added, right
  if #after > n and after:sub(1, n) == before then
    added, right = after:sub(n + 1), true
  elseif #after > n and after:sub(-n) == before then
    added, right = after:sub(1, #after - n), false
  end
  if added and not added:find("\n", 1, true) then
    return added, right
  end
end

---How many copies of `added` follow byte `at` of `s` (`right`), or end there.
local function run(s, at, added, right)
  local n, k = 0, #added
  while true do
    local from = right and at + n * k or at - (n + 1) * k
    if from < 0 or s:sub(from + 1, from + k) ~= added then
      return n
    end
    n = n + 1
  end
end

---For each candidate that only adds text at an edge, how many copies of that text lie beside the
---span: `left` is the text holding its start at byte `lcol`, `right` the one holding its end at
---`rcol`. Text typed at an edge stays outside the span, so one more copy than this at accept
---time was typed by hand; fewer than at first is not taken for typed, as the text was there.
---@return table<string, integer> count by candidate
function M.beside(before, after, left, lcol, right, rcol)
  local out = {}
  for _, a in ipairs(after) do
    local added, r = edge(before, a)
    if added then
      out[a] = r and run(right, rcol, added, true) or run(left, lcol, added, false)
    end
  end
  return out
end

---The counts of M.beside for an item where it is now, or nil when its text was deleted.
function Session:beside(item, row, col, end_row, end_col)
  if not row then
    row, col, end_row, end_col = self:range(item)
    if not row then
      return nil
    end
  end
  local left = vim.api.nvim_buf_get_lines(self.bufnr, row, row + 1, false)[1] or ""
  local right = end_row == row and left
    or (vim.api.nvim_buf_get_lines(self.bufnr, end_row, end_row + 1, false)[1] or "")
  return M.beside(item.before, item.after, left, col, right, end_col)
end

---Make an edit of the plugin's own, and count what it puts beside (or takes from beside) the other
---suggestions as there from the start: accepting 行く→にぎやかな所へ行く puts に after 会場, which
---会場→会場に does not take for typed. `skip` is the one being applied or put back.
function Session:edit(fn, skip)
  local was = {}
  for _, list in ipairs({ self.items, self.held }) do
    for _, it in ipairs(list) do
      if it ~= skip and it.beside and next(it.beside) then
        was[it] = self:beside(it)
      end
    end
  end
  fn()
  for it, counts in pairs(was) do
    local now = self:beside(it)
    if now then
      local moved = {}
      for a, c in pairs(it.beside) do
        moved[a] = c + (now[a] or 0) - (counts[a] or 0)
      end
      it.beside = moved
    end
  end
end

---Whether `after` only adds text at an edge of the item that the user typed there.
function Session:typed_already(item, after)
  local added = edge(item.before, after)
  local now = added and self:beside(item)
  return now ~= nil and now[after] > ((item.beside or {})[after] or 0)
end

---Replace the item's anchored text. Does not remove the item.
---@return boolean ok, string|nil err
function Session:apply(item, replacement)
  local row, col, end_row, end_col = self:range(item)
  if not row then
    return false, "the text of this suggestion was deleted"
  end
  local current = table.concat(vim.api.nvim_buf_get_text(self.bufnr, row, col, end_row, end_col, {}), "\n")
  if current ~= item.before or self:typed_already(item, replacement) then
    return false, "the text changed since proofreading"
  end
  if not vim.bo[self.bufnr].modifiable then
    return false, "buffer is not modifiable"
  end
  self:edit(function()
    vim.api.nvim_buf_set_text(self.bufnr, row, col, end_row, end_col, vim.split(replacement, "\n", { plain = true }))
  end, item)
  return true
end

---API edits made from another window get no undo sync, so consecutive accepts would
---collapse into one undo step. Re-setting 'undolevels' closes the current undo block.
function Session:undo_break()
  vim.api.nvim_buf_call(self.bufnr, function()
    vim.cmd("let &l:undolevels = &l:undolevels")
  end)
end

-- Track the proofreading target independently of the manual evaluation target.
-- A changed/deleted selection never silently becomes the entire document.
function Session:evaluate()
  if not self.evaluation then
    return
  end
  local opts = { bufnr = self.bufnr, whole = self.evaluation.whole, automatic = true }
  if not opts.whole then
    local m = vim.api.nvim_buf_get_extmark_by_id(self.bufnr, M.ns, self.evaluation.mark, { details = true })
    if not m[1] or (m[1] == m[3].end_row and m[2] == m[3].end_col) then
      return
    end
    opts.range = { m[1], m[2], m[3].end_row, m[3].end_col }
  end
  require("ai-polish.evaluation").evaluate(opts)
end

---Accept candidate `n` (default 1) of the current suggestion.
---@return boolean ok, string|nil err
function Session:accept(n)
  local item = self:current()
  if not item then
    return false, "no suggestion"
  end
  local replacement = item.after[n or 1]
  if not replacement then
    return false, "no such candidate"
  end
  self:undo_break()
  local index, range, seq = self.index, { self:range(item) }, self:seq()
  local ok, err = self:apply(item, replacement)
  -- A stale suggestion can never be applied; drop it either way.
  self:remove(self.index)
  if ok then
    local saved = vim.tbl_extend("force", item, { mark = false })
    self.past[#self.past + 1] = {
      item = saved,
      index = index,
      choice = n or 1,
      range = range,
      before = seq,
      after = self:seq(),
    }
    self.future = {}
    self.changedtick = self:tick()
    self:evaluate()
  end
  return ok, err
end

-- Edits joined into the accept's undo block leave seq_cur unchanged; changedtick does not.
function Session:tick()
  return vim.api.nvim_buf_get_changedtick(self.bufnr)
end

function Session:seq()
  return vim.api.nvim_buf_call(self.bufnr, function()
    return vim.fn.undotree().seq_cur
  end)
end

-- Jump to an exact undo state so a redo cannot follow another branch of the tree.
function Session:undo_to(seq)
  vim.api.nvim_buf_call(self.bufnr, function()
    vim.cmd("silent undo " .. seq)
  end)
end

---Undo the latest accept: restore its text and put the suggestion back in the review.
---Refuses when the buffer was edited since, because the undo would revert that edit too.
---@return boolean ok, integer|string choice_or_err candidate accepted, or why nothing happened
function Session:undo()
  local step = self.past[#self.past]
  if not step then
    return false, "nothing to undo"
  end
  if self:tick() ~= self.changedtick then
    return false, "the buffer changed since the suggestion was accepted"
  end
  self:edit(function()
    self:undo_to(step.before)
  end)
  self.changedtick = self:tick()
  local r = step.range
  local item = vim.tbl_extend("force", step.item, { row = r[1], col = r[2], end_row = r[3], end_col = r[4] })
  item.mark = vim.api.nvim_buf_set_extmark(self.bufnr, M.ns, r[1], r[2], mark_opts(item, false))
  step.restored = item
  table.remove(self.past)
  self.future[#self.future + 1] = step
  if self:hidden(item) then
    -- Written style was turned off since the rewrite was accepted: it is held again.
    self:insert(self.held, item)
  else
    self.index = math.min(step.index, #self.items + 1)
    table.insert(self.items, self.index, item)
  end
  sessions[self.bufnr] = self
  self:render()
  self:evaluate()
  return true, step.choice
end

---Redo the latest undone accept.
---@return boolean ok, string|nil err
function Session:redo()
  local step = self.future[#self.future]
  if not step then
    return false, "nothing to redo"
  end
  if self:tick() ~= self.changedtick then
    return false, "the buffer changed since the accept was undone"
  end
  self:edit(function()
    self:undo_to(step.after)
  end, step.restored)
  self.changedtick = self:tick()
  table.remove(self.future)
  self.past[#self.past + 1] = step
  local i = index_of(self.items, step.restored)
  if i then
    self.index = i
    self:remove(i)
  else
    self:drop(self.held, index_of(self.held, step.restored))
  end
  self:evaluate()
  return true
end

function Session:reject()
  if self:current() then
    self:remove(self.index)
  end
end

---Remove the item at `i` of a list other than the review (the held rewrites).
function Session:drop(list, i)
  if i then
    pcall(vim.api.nvim_buf_del_extmark, self.bufnr, M.ns, table.remove(list, i).mark)
  end
  if self:empty() then
    sessions[self.bufnr] = nil
  end
end

---End the review of every shown suggestion; held rewrites stay for S.
function Session:close_shown()
  if #self.held == 0 then
    M.clear(self.bufnr)
  else
    for _, it in ipairs(self.items) do
      pcall(vim.api.nvim_buf_del_extmark, self.bufnr, M.ns, it.mark)
    end
  end
  self.items, self.index = {}, 1
end

---Apply the first candidate of every shown suggestion as a single undo step.
---@return integer applied, integer skipped
function Session:accept_all()
  local applied, skipped = 0, 0
  self:undo_break()
  -- Bottom-up so an earlier replacement cannot shift a later one (extmarks cope anyway,
  -- but this also keeps each item's text check independent).
  for i = #self.items, 1, -1 do
    if applied > 0 then
      pcall(vim.cmd, "undojoin")
    end
    local ok = self:apply(self.items[i], self.items[i].after[1])
    if ok then
      applied = applied + 1
    else
      skipped = skipped + 1
    end
  end
  if applied > 0 then
    self:evaluate()
  end
  self:close_shown()
  return applied, skipped
end

function Session:reject_all()
  self:close_shown()
end

---Drop suggestions whose anchored text no longer matches (edited or deleted by hand).
---@return integer removed
function Session:prune()
  local removed = 0
  local function stale(it)
    local row, col, end_row, end_col = self:range(it)
    return not row
      or table.concat(vim.api.nvim_buf_get_text(self.bufnr, row, col, end_row, end_col, {}), "\n") ~= it.before
  end
  for i = #self.items, 1, -1 do
    if stale(self.items[i]) then
      pcall(vim.api.nvim_buf_del_extmark, self.bufnr, M.ns, table.remove(self.items, i).mark)
      if i < self.index then
        self.index = self.index - 1
      end
      removed = removed + 1
    end
  end
  for i = #self.held, 1, -1 do
    if stale(self.held[i]) then
      self:drop(self.held, i)
    end
  end
  self.index = math.min(math.max(self.index, 1), math.max(#self.items, 1))
  if self:empty() then
    sessions[self.bufnr] = nil
  end
  self:render()
  return removed
end

function Session:move(delta)
  if #self.items == 0 then
    return
  end
  self.index = (self.index - 1 + delta) % #self.items + 1
  self:render()
end

---Jump to the item at or after the cursor position.
function Session:focus_near(row, col)
  for i, it in ipairs(self.items) do
    local r, _, er, ec = self:range(it)
    if r and (er > row or (er == row and ec >= col)) then
      self.index = i
      self:render()
      return
    end
  end
end

return M
