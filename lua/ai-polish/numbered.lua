--- Numbered fixes, ported from Kotobae's gemini/numbered.rs: Gemini gets Japanese text with each
--- bunsetsu numbered (〔1〕, 〔2〕, …) and names a fix by the numbers of the bunsetsu it touches
--- plus the exact text it changes (`before`). Positions then come from the numbers instead of
--- quoted context, which halved Gemini's output in Kotobae, and a fix whose `before` is not inside
--- its numbers is dropped instead of replacing text Gemini never quoted. Only one or two characters
--- Gemini added to `before` are read past (`locate`).
---
--- Offsets are 0-based bytes into the text, end exclusive.
local M = {}

-- Context kept with a placed fix, so it can still be found after the buffer was edited.
local CONTEXT_CHARS = 10

-- The most characters Gemini is taken to have added to `before` by mistake (one in every case
-- seen, Kotobae #114). Longer runs are left to the rule that drops a fix it cannot place.
local ADDED_CHARS = 2

---@param text string
---@param split { units: ai_polish.Unit[] }
---@return string
function M.text(text, split)
  local out, cursor = {}, 0
  for i, u in ipairs(split.units) do
    out[#out + 1] = text:sub(cursor + 1, u.from)
    out[#out + 1] = ("〔%d〕"):format(i)
    out[#out + 1] = text:sub(u.from + 1, u.to)
    cursor = u.to
  end
  out[#out + 1] = text:sub(cursor + 1)
  return table.concat(out)
end

--- Gemini sometimes copies the 〔n〕 markers into `before`; they are not part of the text.
function M.strip_numbers(s)
  return (s:gsub("〔%d+〕", ""))
end

local MARKS = { ["。"] = true, ["、"] = true, ["！"] = true, ["？"] = true }

--- Gemini ends some fixes with a mark the text already has right after `before` (「すすん」→「。」
--- before an existing 「。」), and adopting one left the mark twice (Kotobae #76). Such a fix
--- takes that mark in, and alternatives without it keep it, so each one means what Gemini wrote.
local function take_following_mark(text, finish, after)
  local mark = text:sub(finish + 1):match("^[%z\1-\127\194-\253][\128-\191]*")
  if not mark or not MARKS[mark] then
    return finish, after
  end
  local ends = function(a)
    return a:sub(-#mark) == mark
  end
  if not vim.iter(after):any(ends) then
    return finish, after
  end
  return finish + #mark, vim.tbl_map(function(a)
    return ends(a) and a or a .. mark
  end, after)
end

---@param text string
---@param n integer characters
local function tail(text, n)
  local len = vim.fn.strchars(text)
  return len <= n and text or vim.fn.strcharpart(text, len - n)
end

---Byte offsets of the character boundaries in `s`, from 0 to `#s`.
local function bounds(s)
  local out = {}
  for at in s:gmatch("()[%z\1-\127\194-\253][\128-\191]*") do
    out[#out + 1] = at - 1
  end
  out[#out + 1] = #s
  return out
end

---The alternatives with `added` taken out where it follows `head`, each different result once.
local function without_added(after, head, added)
  local carried = head .. added
  local out, seen = {}, {}
  for _, a in ipairs(after) do
    if a:sub(1, #carried) == carried then
      a = head .. a:sub(#carried + 1)
    end
    if not seen[a] then
      seen[a] = true
      out[#out + 1] = a
    end
  end
  return out
end

---Where `before` lies in `span` (1-based), the text found there, and the alternatives that
---replace it.
---
---Gemini sometimes copies `before` with a character the text does not have: 「からですが、、」 for
---「からです、、」, and the duplicated comma it meant to fix was never shown (Kotobae #114). When
---taking at most `ADDED_CHARS` characters out of `before` leaves text inside the span, the fix is
---placed there. An alternative with the same characters at the same place loses them too: Gemini
---took them for part of the text, not for a change it meant. The others already read as the text
---after the fix (「からです、」「からです。」) and stay as written. A character written in place of
---another still names text that is not there, so that fix is dropped.
---
---Only characters with text of `before` on both sides are taken out, unlike Kotobae. Text on both
---sides that meets in the text shows the characters between were added; with nothing on one side,
---the rest being in the text does not tell an added character from a replaced one. 「確認した」
---for a text edited to 「承認した」 would otherwise become a fix of 「した」.
---
---Text found twice in the span, apart, could mean either, so the fix is dropped: 10 in A100B10.
---Overlapping finds are one run of the same marks, taken in whole (take_following_mark).
---Taking characters out in different ways can leave text found at different places too; found
---at one place, the fewest taken out say what Gemini copied.
local function locate(span, before, after)
  local at = span:find(before, 1, true)
  if at then
    if span:find(before, at + #before, true) then
      return nil
    end
    return at, before, after
  end
  if #after == 0 then
    return nil
  end
  local b, found = bounds(before), nil
  for len = 1, ADDED_CHARS do
    for k = 2, #b - 1 - len do
      local i, j = b[k], b[k + len]
      local kept = before:sub(1, i) .. before:sub(j + 1)
      at = span:find(kept, 1, true)
      if at and (span:find(kept, at + #kept, true) or (found and found[1] ~= at)) then
        return nil
      end
      found = found or at and { at, kept, without_added(after, before:sub(1, i), before:sub(i + 1, j)) }
    end
  end
  if found then
    return unpack(found)
  end
end

---Whether `raw` names units that exist among `count`.
function M.in_range(raw, count)
  return type(raw.from) == "number"
    and type(raw.to) == "number"
    and raw.from >= 1
    and raw.from <= raw.to
    and raw.to <= count
end

---Turn one of Gemini's answers into a suggestion positioned in `text`, or nil to drop it.
---@param raw { from: integer, to: integer, before: string, after: string[], category?: string, severity?: string, message?: string }
---@return table|nil suggestion with `start`/`finish`, `context_before`/`context_after`
function M.place(text, split, raw)
  local units = split.units
  if not M.in_range(raw, #units) then
    return nil
  end
  return M.place_span(text, units[raw.from].from, units[raw.to].to, raw)
end

---`raw` as the fix of bytes `start`..`finish` of `text` with `after`.
local function positioned(text, raw, start, finish, after)
  local s = vim.tbl_extend("force", raw, {
    before = text:sub(start + 1, finish),
    after = after,
    start = start,
    finish = finish,
    context_before = tail(text:sub(1, start), CONTEXT_CHARS),
    context_after = vim.fn.strcharpart(text:sub(finish + 1), 0, CONTEXT_CHARS),
  })
  s.from, s.to = nil, nil
  return s
end

---Place `raw` inside bytes `lo`..`hi` of `text`, where its units lie now. A streamed suggestion
---uses the current extent of its units, which have moved with edits made while it was coming.
function M.place_span(text, lo, hi, raw)
  local before = M.strip_numbers(raw.before or "")
  if before == "" then
    return nil
  end
  local at, after
  at, before, after = locate(text:sub(lo + 1, hi), before, raw.after or {})
  if not at then
    return nil
  end
  local start = lo + at - 1
  local finish
  finish, after = take_following_mark(text, start + #before, after)
  before = text:sub(start + 1, finish)
  after = vim.tbl_filter(function(a)
    return a ~= before
  end, after)
  if #after == 0 then
    return nil
  end
  return positioned(text, raw, start, finish, after)
end

local function chars(s)
  local out = {}
  for c in s:gmatch("[%z\1-\127\194-\253][\128-\191]*") do
    out[#out + 1] = c
  end
  return out
end

---For each character of `a`, the index of the character of `b` it is kept as, in a longest
---common subsequence; nil for a character that changes.
local function kept(a, b)
  local n, m, len = #a, #b, {}
  for i = n + 1, 1, -1 do
    len[i] = {}
    for j = m + 1, 1, -1 do
      if i > n or j > m then
        len[i][j] = 0
      elseif a[i] == b[j] then
        len[i][j] = len[i + 1][j + 1] + 1
      else
        len[i][j] = math.max(len[i + 1][j], len[i][j + 1])
      end
    end
  end
  local match, i, j = {}, 1, 1
  while i <= n and j <= m do
    if a[i] == b[j] then
      match[i], i, j = j, i + 1, j + 1
    elseif len[i + 1][j] >= len[i][j + 1] then
      i = i + 1
    else
      j = j + 1
    end
  end
  return match
end

---How many characters of a candidate go before a cut after character `p` of `before`, or nil when
---a change runs over the cut or text is inserted right on it, so no side can be told for it.
---@param match table<integer, integer> `kept` of `before` (`n` characters) and the candidate (`m`)
local function cut(match, n, m, p)
  local ia, ja, ib, jb = 0, 0, n + 1, m + 1
  for i = p, 1, -1 do
    if match[i] then
      ia, ja = i, match[i]
      break
    end
  end
  for i = p + 1, n do
    if match[i] then
      ib, jb = i, match[i]
      break
    end
  end
  if p == ia and p == ib - 1 then
    return jb == ja + 1 and ja or nil
  elseif p == ia then
    return ja
  elseif p == ib - 1 then
    return jb - 1
  end
  return nil
end

---What `a` takes out of `before` and puts in, without the characters they share at either end.
---@return string removed, string added
local function change(before, a)
  local x, y = chars(before), chars(a)
  local i, j = 1, 0
  while i <= #x and i <= #y and x[i] == y[i] do
    i = i + 1
  end
  while j <= #x - i and j <= #y - i and x[#x - j] == y[#y - j] do
    j = j + 1
  end
  return table.concat(x, "", i, #x - j), table.concat(y, "", i, #y - j)
end

---Whether a candidate puts in one phrase what it takes out of another (西…東→東…西): the phrases
---trade text, and either change alone breaks the sentence.
---@param changes { [1]: string, [2]: string }[][] per phrase, per candidate: removed and added
local function swapped(changes)
  for c = 1, #changes[1] do
    for i, phrase in ipairs(changes) do
      for k, other in ipairs(changes) do
        if i ~= k and phrase[c][2] ~= "" and phrase[c][2] == other[c][1] then
          return true
        end
      end
    end
  end
  return false
end

---A placed fix split where phrases meet, or `{ s }` as it is.
---
---A typo lies in one word, yet Gemini sometimes folds a rewording of the next phrase into a typo
---fix (正読に移行したいけど、→精読に移行したいけれど、, #46), and accepting it puts both in. Such
---a fix is split at every seam between phrases (`seams`, byte offsets in `text`) that no change of
---any candidate runs over, and each phrase it changes becomes a fix of its own. A change over a
---seam, or text inserted right on one, has no side to go to, so those phrases stay together.
---
---Each piece offers candidate n's part of the phrase as its candidate n, so accepting the first of
---every piece gives Gemini's first candidate. That holds only when every candidate changes every
---piece, each its own way; when one leaves a phrase as it is (精読に移行したいけど、 next to …けれど、),
---or two give a phrase the same part (木曜日 in 1日 木曜日 and 8日 木曜日), the fix stays whole.
---So does a swap, whose halves mean nothing alone. Other categories are left whole too: a grammar
---fix may need its parts together (雨なので、寒いから→雨で寒いので).
---@param seams integer[]
---@return table[]
function M.pieces(text, s, seams)
  if s.category ~= "typo" then
    return { s }
  end
  local b = bounds(s.before)
  local inside, cuts = {}, {}
  for p = 1, #b - 2 do
    inside[s.start + b[p + 1]] = p
  end
  for _, at in ipairs(seams) do
    if inside[at] then
      cuts[inside[at]] = true
    end
  end
  if next(cuts) == nil then
    return { s }
  end
  local from = chars(s.before)
  local alts = vim.tbl_map(function(a)
    local to = chars(a)
    local match, at = kept(from, to), { [0] = 0, [#from] = #to }
    for p in pairs(cuts) do
      at[p] = cut(match, #from, #to, p)
    end
    return { chars = to, at = at }
  end, s.after)
  for p in pairs(cuts) do
    if not vim.iter(alts):all(function(alt)
      return alt.at[p] ~= nil
    end) then
      cuts[p] = nil
    end
  end
  local edges = vim.tbl_keys(cuts)
  table.sort(edges)
  table.insert(edges, 1, 0)
  edges[#edges + 1] = #from
  local out, changes = {}, {}
  for k = 1, #edges - 1 do
    local p0, p1 = edges[k], edges[k + 1]
    local before = table.concat(from, "", p0 + 1, p1)
    local parts = vim.tbl_map(function(alt)
      return table.concat(alt.chars, "", alt.at[p0] + 1, alt.at[p1])
    end, alts)
    local kept_by = #vim.tbl_filter(function(a)
      return a == before
    end, parts)
    -- Two candidates sharing a part would give the piece fewer candidates than the fix, and
    -- candidate n of every piece would no longer be Gemini's candidate n.
    local seen, shared = {}, false
    for _, a in ipairs(parts) do
      shared, seen[a] = shared or seen[a] ~= nil, true
    end
    if kept_by == 0 and not shared then
      out[#out + 1] = positioned(text, s, s.start + b[p0 + 1], s.start + b[p1 + 1], parts)
      changes[#changes + 1] = vim.tbl_map(function(a)
        return { change(before, a) }
      end, parts)
    elseif kept_by < #parts then
      return { s }
    end
  end
  return (#out > 1 and not swapped(changes)) and out or { s }
end

---Byte offsets where units `from`..`to` of `split` meet.
local function seams(split, raw)
  local out = {}
  for n = raw.from, raw.to - 1 do
    out[#out + 1] = split.units[n].to
    out[#out + 1] = split.units[n + 1].from
  end
  return out
end

---@return table[] placed, integer dropped
function M.place_all(text, split, raws)
  local placed, dropped = {}, 0
  for _, raw in ipairs(raws) do
    local s = M.place(text, split, raw)
    if s then
      vim.list_extend(placed, M.pieces(text, s, seams(split, raw)))
    else
      dropped = dropped + 1
    end
  end
  return placed, dropped
end

return M
