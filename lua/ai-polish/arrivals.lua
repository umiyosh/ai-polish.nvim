--- Places Gemini's streamed suggestions in the buffer as they arrive, as Kotobae's main window
--- does (src/proofread/ui/arrivals.ts). Each fix is found in the text as it was sent, where
--- Gemini read it (numbered.place_span by unit numbers, text.locate by context), and moved
--- through the edits made since. One whose text was edited, or that could mean either of two
--- places, is dropped: the same words elsewhere in the text now are never taken for it. One
--- overlapping a suggestion that already arrived (even one handled since) is dropped too, and a
--- typo fix over units apart is reviewed one unit at a time (numbered.pieces); only those units
--- count as arrived, so a fix of the units left unchanged between them can still come.
local numbered = require("ai-polish.numbered")
local session = require("ai-polish.session")
local text = require("ai-polish.text")

local M = {}

M.ns = vim.api.nvim_create_namespace("ai-polish-arrivals")

---@class AiPolishArrivals
---@field bufnr integer
---@field chunks { extent: integer, offset: integer, size: integer, split?: table }[]
---@field sent string the text sent, with the rest of its first and last lines
---@field base integer where the text sent starts in `sent`
---@field origin integer the buffer byte offset of `sent` when it was sent
---@field edits { at: integer, old: integer, new: integer }[] buffer edits since, in bytes
---@field lost boolean the buffer was read again or unloaded: nothing is placed any more
---@field arrived integer[][] the ranges in `sent` of every suggestion placed so far, one per part
local Arrivals = {}
Arrivals.__index = Arrivals

-- One listener per buffer records each edit for every check of it still running.
local watching = {}

local function watch(self)
  local checks = watching[self.bufnr]
  if checks then
    checks[self] = true
    return
  end
  checks = { [self] = true }
  local function lose()
    for a in pairs(checks) do
      a.lost = true
    end
  end
  local ok = vim.api.nvim_buf_attach(self.bufnr, false, {
    on_bytes = function(_, buf, _, _, _, at, _, _, old, _, _, new)
      if next(checks) == nil then
        watching[buf] = nil
        return true
      end
      for a in pairs(checks) do
        a.edits[#a.edits + 1] = { at = at, old = old, new = new }
      end
    end,
    on_reload = lose,
    on_detach = function(_, buf)
      lose()
      if watching[buf] == checks then
        watching[buf] = nil
      end
    end,
  })
  if ok then
    watching[self.bufnr] = checks
  else
    self.lost = true
  end
end

---Anchor the chunks of a check. `content` starts at (`row0`, `col0`) in the buffer.
---@param chunks { text: string, offset: integer, split?: { units: ai_polish.Unit[] } }[]
---@return AiPolishArrivals
function M.start(bufnr, chunks, content, row0, col0)
  local function pos(off)
    return text.pos_at(content, off, row0, col0)
  end
  -- What lay beside a fix when the text was sent tells what the user typed there since
  -- (session.beside), even across the edge of the selection or of a chunk.
  local row9, col9 = pos(#content)
  local head = vim.api.nvim_buf_get_text(bufnr, row0, 0, row0, col0, {})[1]
  local tail = (vim.api.nvim_buf_get_lines(bufnr, row9, row9 + 1, false)[1] or ""):sub(col9 + 1)
  local self = setmetatable({
    bufnr = bufnr,
    chunks = {},
    sent = head .. content .. tail,
    base = #head,
    origin = vim.api.nvim_buf_get_offset(bufnr, row0),
    edits = {},
    lost = false,
    arrived = {},
  }, Arrivals)
  for i, c in ipairs(chunks) do
    local r1, c1 = pos(c.offset)
    local r2, c2 = pos(c.offset + #c.text)
    -- Jev's marks are cleared up to where a chunk lies now (tentative.reached).
    local extent = vim.api.nvim_buf_set_extmark(bufnr, M.ns, r1, c1, {
      end_row = r2,
      end_col = c2,
      right_gravity = true,
      end_right_gravity = false,
      invalidate = true,
    })
    self.chunks[i] = { extent = extent, offset = c.offset, size = #c.text, split = c.split }
  end
  watch(self)
  return self
end

---Where chunk `i` lies now.
function Arrivals:scope(i)
  local m = vim.api.nvim_buf_get_extmark_by_id(self.bufnr, M.ns, self.chunks[i].extent, { details = true })
  if not m[1] or m[3].invalid then
    return nil
  end
  return { row = m[1], col = m[2], end_row = m[3].end_row, end_col = m[3].end_col }
end

---Bytes `a`..`b` of `sent` moved through the edits since, as buffer byte offsets, or nil when
---an edit reached inside them. Text typed right before them moves them; right after, not.
function Arrivals:now(a, b)
  a, b = self.origin + a, self.origin + b
  for _, e in ipairs(self.edits) do
    if e.at + e.old <= a then
      a, b = a + e.new - e.old, b + e.new - e.old
    elseif e.at < b then
      return nil
    end
  end
  return a, b
end

---Row and column of buffer byte offset `off`.
local function pos_of(bufnr, off)
  local lo, hi = 0, vim.api.nvim_buf_line_count(bufnr) - 1
  while lo < hi do
    local mid = math.floor((lo + hi + 1) / 2)
    if vim.api.nvim_buf_get_offset(bufnr, mid) <= off then
      lo = mid
    else
      hi = mid - 1
    end
  end
  return lo, off - vim.api.nvim_buf_get_offset(bufnr, lo)
end

---Where bytes `a`..`b` of `sent` are now, as a buffer byte offset, when they still read `before`.
function Arrivals:moved(a, b, before)
  local from, to = self:now(a, b)
  if not from then
    return nil
  end
  local r1, c1 = pos_of(self.bufnr, from)
  local r2, c2 = pos_of(self.bufnr, to)
  local ok, got = pcall(vim.api.nvim_buf_get_text, self.bufnr, r1, c1, r2, c2, {})
  return ok and table.concat(got, "\n") == before and from or nil
end

---Turn suggestions of chunk `i` into review items at their current buffer positions.
---@param raws table[] validated suggestions; numbered ones carry `from`/`to`
---@return table[] items with row, col, end_row, end_col, integer dropped
function Arrivals:place(i, raws)
  local chunk = self.chunks[i]
  local items, dropped = {}, 0
  if self.lost then
    return items, #raws
  end
  -- The chunk as sent: fixes are found in it, and their offsets are bytes of `sent` from `at`.
  local at = self.base + chunk.offset
  local sent = self.sent:sub(at + 1, at + chunk.size)
  local function taken(a, b)
    return vim.iter(self.arrived):any(function(r)
      return a < r[2] and r[1] < b
    end)
  end
  for _, raw in ipairs(raws) do
    local s, seams
    if chunk.split then
      local units = chunk.split.units
      s = numbered.in_range(raw, #units) and numbered.place_span(sent, units[raw.from].from, units[raw.to].to, raw)
      seams = {}
      for n = s and raw.from or 1, s and raw.to - 1 or 0 do
        vim.list_extend(seams, { units[n].to, units[n + 1].from })
      end
    else
      local a, b = text.locate(sent, raw)
      s = a and vim.tbl_extend("force", raw, { start = a, finish = b })
    end
    -- Only the text a fix changes is taken: the unchanged phrases between the parts of a split
    -- fix stay free for another fix. A fix is still dropped whole when any part of it overlaps a
    -- suggestion already placed, or was edited since.
    local pieces = s and (seams and numbered.pieces(sent, s, seams) or { s }) or {}
    local froms = vim.tbl_map(function(piece)
      local a, b = at + piece.start, at + piece.finish
      return not taken(a, b) and self:moved(a, b, piece.before) or false
    end, pieces)
    if s and not vim.list_contains(froms, false) then
      for k, piece in ipairs(pieces) do
        local was = at + piece.start
        self.arrived[#self.arrived + 1] = { was, at + piece.finish }
        local r1, c1 = pos_of(self.bufnr, froms[k])
        local r2, c2 = pos_of(self.bufnr, froms[k] + #piece.before)
        local item = vim.tbl_extend("force", piece, { row = r1, col = c1, end_row = r2, end_col = c2 })
        item.beside = session.beside(piece.before, piece.after, self.sent, was, self.sent, was + #piece.before)
        items[#items + 1] = item
      end
    else
      dropped = dropped + 1
    end
  end
  return items, dropped
end

function Arrivals:clear()
  local checks = watching[self.bufnr]
  if checks then
    checks[self] = nil
  end
  self.edits = {}
  if vim.api.nvim_buf_is_valid(self.bufnr) then
    vim.api.nvim_buf_clear_namespace(self.bufnr, M.ns, 0, -1)
  end
end

return M
