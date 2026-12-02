-- Review popup: a focused floating window anchored to the current suggestion.
local config = require("ai-polish.config")
local locale = require("ai-polish.locale")

local M = {}

local ns = vim.api.nvim_create_namespace("ai-polish-popup")

---@type { win: integer, buf: integer, source_win: integer, session: AiPolishSession, candidate_rows: table<integer, integer> }|nil
local state

local function oneline(s)
  return (s:gsub("\n", "↵"))
end

-- Keys that do something when no suggestion is shown.
local SUMMARY = { written = true, close = true }

---S is always offered, as Kotobae's button is (issue #51).
---@param summary boolean no suggestion is shown
local function hint_line(keys, summary)
  local parts = {}
  local labels = {
    { "accept", "accept" },
    { "reject", "reject" },
    { "next", "next" },
    { "prev", "prev" },
    { "accept_all", "all" },
    { "undo", "undo" },
    { "redo", "redo" },
    { "written", "written" },
    { "close", "close" },
  }
  for _, l in ipairs(labels) do
    if keys[l[1]] and (not summary or SUMMARY[l[1]]) then
      parts[#parts + 1] = keys[l[1]] .. " " .. l[2]
    end
  end
  return table.concat(parts, "  ")
end

---What written style would add, or that it is on (issue #16); nil when Gemini wrote no rewrite.
local function written_note(session)
  if session.written then
    return locale.label("written_on")
  end
  if #session.held > 0 then
    return locale.label("written_held"):format(#session.held)
  end
end

---Build popup lines and highlight spans. With no suggestion shown, the popup says there is no
---issue and what S would add (Kotobae: 問題なし, issue #51). Exposed for tests.
---@return string[] lines, table[] highlights { row, col, end_col, group }, table<integer, integer> candidate_rows
function M.render_lines(session, width)
  local item = session:current()
  local lines, hls, rows = {}, {}, {}
  local function add(text, group)
    lines[#lines + 1] = text
    if group then
      hls[#hls + 1] = { #lines - 1, 0, #text, group }
    end
  end

  local note = written_note(session)
  local head = item and ("%s · %s"):format(locale.label(item.category), locale.label(item.severity))
    or (locale.label("no_issues") .. (note and " · " .. note or ""))
  -- "…" while Gemini is still writing: more suggestions may come (Kotobae: 受信中).
  local more = session.streaming and "…" or ""
  local count = item and ("%d/%d%s"):format(session.index, #session.items, more) or more
  if item and note then
    count = note .. "  " .. count
  end
  local pad = math.max(2, width - vim.fn.strdisplaywidth(head) - vim.fn.strdisplaywidth(count))
  add(head .. string.rep(" ", pad) .. count, "AiPolishTitle")
  local hint = hint_line(config.options.keymaps, not item)
  if not item then
    add("")
    add(hint, "AiPolishHint")
    return lines, hls, rows
  end
  if item.message ~= "" then
    for _, l in ipairs(vim.split(item.message, "\n", { plain = true })) do
      add(l)
    end
  end
  add("")
  add("- " .. oneline(item.before), "AiPolishDelete")
  for i, a in ipairs(item.after) do
    add(("%d " .. "%s"):format(i, oneline(a)), "AiPolishAdd")
    rows[#lines] = i
  end
  add("")
  add(hint, "AiPolishHint")
  return lines, hls, rows
end

---Where to put a popup of `total_height` screen rows for the suggestion at (row, col).
---It goes below the last screen row of the (possibly wrapped) line so the rest of the
---sentence stays visible, or above the line's first screen row when there is no room.
---Offsets are relative to the screen row of `bufpos`. Exposed for tests.
---@return { row: integer, anchor: "NW"|"SW" }
function M._placement(win, row, col, total_height)
  local buf = vim.api.nvim_win_get_buf(win)
  local line = vim.api.nvim_buf_get_lines(buf, row, row + 1, false)[1] or ""
  local pos = vim.fn.screenpos(win, row + 1, col + 1).row
  -- screenpos() returns 0 for positions outside the window; fall back to the suggestion row.
  local first = vim.fn.screenpos(win, row + 1, 1).row
  local last = vim.fn.screenpos(win, row + 1, math.max(#line, 1)).row
  first = first > 0 and first or pos
  last = last > 0 and last or pos

  local top = vim.fn.win_screenpos(win)[1]
  local bottom = top + vim.api.nvim_win_get_height(win) - 1
  local below = bottom - last
  local above = first - top
  if below >= total_height or below >= above then
    return { row = last - pos + 1, anchor = "NW" }
  end
  return { row = first - pos, anchor = "SW" }
end

function M.context()
  return M.is_open() and state or nil
end

function M.is_open()
  return state ~= nil and vim.api.nvim_win_is_valid(state.win)
end

function M.close()
  if not state then
    return
  end
  local s = state
  state = nil
  if vim.api.nvim_win_is_valid(s.win) then
    vim.api.nvim_win_close(s.win, true)
  end
  if vim.api.nvim_win_is_valid(s.source_win) then
    vim.api.nvim_set_current_win(s.source_win)
  end
end

local function notify(msg, level)
  vim.notify("ai-polish: " .. msg, level or vim.log.levels.INFO)
end

local open -- forward declaration

local function refresh(choice)
  if state then
    open(state.session, state.source_win, choice)
  end
end

---Redraw after a suggestion was accepted, rejected or redone. Handling the last one ends the
---review; a review that had nothing to handle stays open on "no issues" (issue #51).
local function handled(choice)
  local session = state.session
  if not session:empty() then
    return refresh(choice)
  end
  M.close()
  -- Every suggestion so far is handled but Gemini is still writing: the next one reopens the
  -- popup, as Kotobae shows the next arrival on its own.
  if session.streaming then
    session.waiting = true
  else
    notify("review finished")
  end
end

local function candidate_under_cursor()
  local row = vim.api.nvim_win_get_cursor(state.win)[1]
  return state.candidate_rows[row] or 1
end

local actions = {}

function actions.accept(n)
  local ok, err = state.session:accept(n or candidate_under_cursor())
  if not ok then
    notify("skipped: " .. err, vim.log.levels.WARN)
  end
  handled()
end

function actions.reject()
  state.session:reject()
  handled()
end

function actions.next()
  state.session:move(1)
  refresh()
end

function actions.prev()
  state.session:move(-1)
  refresh()
end

-- After A or X the popup goes, unless rewrites are still held for written style.
local function after_all(session, msg)
  notify(msg)
  if session:empty() then
    M.close()
    session.waiting = session.streaming
  else
    refresh()
  end
end

---Something S would show: a held rewrite, a Jev mark of written style, or Gemini still writing.
local function written_ahead(session)
  local marks = require("ai-polish.tentative").get(session.bufnr)
  return #session.held > 0 or session.streaming or (marks ~= nil and marks:count("written") > 0)
end

function actions.accept_all()
  local session = state.session
  local applied, skipped = session:accept_all()
  after_all(
    session,
    ("applied %d suggestion(s)%s"):format(applied, skipped > 0 and (", skipped %d stale"):format(skipped) or "")
  )
end

function actions.reject_all()
  local session = state.session
  session:reject_all()
  after_all(session, "dismissed all suggestions")
end

-- Show or hide the rewrites into written style for this review, and Jev's written-style marks
-- in place of its error marks (issue #16). With nothing to show, S says so (issue #51).
function actions.written()
  local session = state.session
  if not session.written and not written_ahead(session) then
    return notify(locale.label("written_none"))
  end
  local written = session:toggle_written()
  local marks = require("ai-polish.tentative").get(session.bufnr)
  if marks then
    marks:show(written and "written" or "errors")
  end
  refresh()
end

local function undo_redo(method)
  local ok, result = state.session[method](state.session)
  if not ok then
    notify(result, vim.log.levels.WARN)
    return
  end
  handled(type(result) == "number" and result or nil)
end

function actions.undo()
  undo_redo("undo")
end

function actions.redo()
  undo_redo("redo")
end

function actions.close()
  M.close()
end

local function set_keymaps(buf)
  local keys = config.options.keymaps
  local function map(lhs, fn, desc)
    if lhs then
      vim.keymap.set("n", lhs, fn, { buffer = buf, nowait = true, silent = true, desc = "ai-polish: " .. desc })
    end
  end
  map(keys.accept, function()
    actions.accept()
  end, "accept suggestion")
  map("<CR>", function()
    actions.accept()
  end, "accept candidate under cursor")
  map(keys.reject, actions.reject, "reject suggestion")
  map(keys.next, actions.next, "next suggestion")
  map(keys.prev, actions.prev, "previous suggestion")
  map(keys.accept_all, actions.accept_all, "accept all suggestions")
  map(keys.reject_all, actions.reject_all, "reject all suggestions")
  map(keys.undo, actions.undo, "undo the last accept")
  map(keys.redo, actions.redo, "redo the undone accept")
  map(keys.written, actions.written, "show or hide rewrites into written style")
  map(keys.close, actions.close, "close popup")
  map("<Esc>", actions.close, "close popup")
  for i = 1, 3 do
    map(tostring(i), function()
      actions.accept(i)
    end, "accept candidate " .. i)
  end
end

---@param session AiPolishSession
---@param source_win integer
---@param choice integer|nil candidate to put the cursor on (default 1)
open = function(session, source_win, choice)
  -- Suggestions whose text was edited away end the review; one that had none says "no issues".
  if session:prune() > 0 and session:empty() then
    M.close()
    notify("no suggestions left")
    return
  end
  local item = session:current()
  local row, col
  if item then
    row, col = session:range(item)
    vim.api.nvim_win_set_cursor(source_win, { row + 1, col })
  else
    -- Only rewrites are held: the popup says so where the user is.
    local cursor = vim.api.nvim_win_get_cursor(source_win)
    row, col = cursor[1] - 1, cursor[2]
  end

  local opts = config.options.ui
  local win_width = vim.api.nvim_win_get_width(source_win)
  local width = math.max(30, math.min(opts.max_width, win_width - 4))
  -- Measure the natural width first (title unpadded), then right-align the counter.
  local content_w = 0
  for _, l in ipairs((M.render_lines(session, 0))) do
    content_w = math.max(content_w, vim.fn.strdisplaywidth(l))
  end
  width = math.min(width, math.max(30, content_w))
  local lines, hls, rows = M.render_lines(session, width)

  local buf = state and vim.api.nvim_buf_is_valid(state.buf) and state.buf or vim.api.nvim_create_buf(false, true)
  vim.bo[buf].modifiable = true
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].filetype = "ai-polish"
  vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  for _, h in ipairs(hls) do
    vim.api.nvim_buf_set_extmark(buf, ns, h[1], h[2], { end_col = h[3], hl_group = h[4] })
  end

  -- Wrapped lines take more screen rows than buffer lines.
  local height = 0
  for _, l in ipairs(lines) do
    height = height + math.max(1, math.ceil(vim.fn.strdisplaywidth(l) / width))
  end

  local place = M._placement(source_win, row, col, height + 2)
  local win_cfg = {
    relative = "win",
    win = source_win,
    bufpos = { row, col },
    row = place.row,
    col = 0,
    anchor = place.anchor,
    width = width,
    height = height,
    style = "minimal",
    border = opts.border,
    title = " AI Polish ",
    title_pos = "left",
    zindex = 50,
  }

  local win
  if state and vim.api.nvim_win_is_valid(state.win) then
    win = state.win
    vim.api.nvim_win_set_config(win, win_cfg)
  else
    win = vim.api.nvim_open_win(buf, true, win_cfg)
    vim.wo[win].wrap = true
    vim.wo[win].cursorline = true
    vim.wo[win].winhighlight = "NormalFloat:AiPolishNormal,FloatBorder:AiPolishBorder"
    -- A global 'winblend' would let the text underneath bleed through the suggestion.
    vim.wo[win].winblend = opts.winblend
    set_keymaps(buf)
    vim.api.nvim_create_autocmd("WinLeave", {
      buffer = buf,
      once = true,
      callback = function()
        -- Leaving the popup (e.g. <C-w>w) closes it; the session stays for :AiPolish review.
        vim.schedule(function()
          if state and state.win == win then
            M.close()
          end
        end)
      end,
    })
  end

  state = { win = win, buf = buf, source_win = source_win, session = session, candidate_rows = rows }
  -- Put the cursor on the candidate so <CR> / accept picks it: the first, or the one an undo restored.
  for r, n in pairs(rows) do
    if n == (choice or 1) then
      vim.api.nvim_win_set_cursor(win, { r, 0 })
    end
  end
end

---@param session AiPolishSession
---@param source_win integer
function M.open(session, source_win)
  session.waiting = nil
  open(session, source_win)
end

---Redraw for suggestions that arrived while the popup shows `session`, keeping the candidate
---under the cursor.
function M.update(session)
  if M.is_open() and state.session == session then
    refresh(candidate_under_cursor())
  end
end

M._actions = actions

return M
